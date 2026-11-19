import logging
import time
import uuid
from contextlib import asynccontextmanager
from decimal import Decimal
from functools import lru_cache
from pathlib import Path

from fastapi import Depends, FastAPI, HTTPException, Request
from fastapi.responses import FileResponse, JSONResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel, Field
from sqlalchemy import select, text
from sqlalchemy.exc import OperationalError
from sqlalchemy.exc import TimeoutError as PoolTimeoutError
from sqlalchemy.orm import Session

from app import services
from app.agent import SalesAgent
from app.config import settings
from app.db import engine, get_session, init_db
from app.events import build_publisher
from app.llm import LLMUnavailableError, OpenAICompatibleLLM
from app.logging_config import request_id_var, setup_logging
from app.models import Conversation, Message
from app.seed import seed_catalog
from app.serializers import card_to_dict, order_to_dict

setup_logging(settings.log_level)
log = logging.getLogger("app")

STATIC_DIR = Path(__file__).parent / "static"


@asynccontextmanager
async def lifespan(_: FastAPI):
    init_db()
    if settings.seed_on_startup:
        seed_catalog()
    log.info("startup", extra={"ctx": {"model": settings.llm_model, "llm_base_url": settings.llm_base_url}})
    yield


app = FastAPI(title="Pokémart TCG — Chatbot de Vendas", lifespan=lifespan)
app.mount("/static", StaticFiles(directory=STATIC_DIR), name="static")


@lru_cache
def get_agent() -> SalesAgent:
    return SalesAgent(
        llm=OpenAICompatibleLLM(settings),
        publisher=build_publisher(settings),
        max_steps=settings.agent_max_steps,
        history_max_messages=settings.history_max_messages,
    )


@app.exception_handler(OperationalError)
@app.exception_handler(PoolTimeoutError)
async def database_unavailable(_: Request, exc: Exception):
    # Banco fora do ar (failover do RDS, rede) ou pool de conexões esgotado sob
    # carga: 503 diz ao cliente e ao ALB que é temporário e vale tentar de novo;
    # 500 pareceria defeito da aplicação.
    log.error("database_unavailable", extra={"ctx": {"error": str(exc)[:300]}})
    return JSONResponse(status_code=503, content={"detail": "database unavailable"})


@app.middleware("http")
async def access_log(request: Request, call_next):
    # O ALB envia X-Amzn-Trace-Id; usamos como id de correlação quando existir.
    request_id = request.headers.get("x-request-id") or request.headers.get("x-amzn-trace-id") or uuid.uuid4().hex
    token = request_id_var.set(request_id)
    started = time.perf_counter()
    try:
        response = await call_next(request)
    finally:
        request_id_var.reset(token)
    if not request.url.path.startswith("/health"):
        log.info(
            "http_request",
            extra={
                "ctx": {
                    "request_id": request_id,
                    "method": request.method,
                    "path": request.url.path,
                    "status": response.status_code,
                    "duration_ms": round((time.perf_counter() - started) * 1000),
                }
            },
        )
    response.headers["X-Request-ID"] = request_id
    return response


# --- Saúde ------------------------------------------------------------------------


@app.get("/health")
def health():
    """Liveness: o processo está de pé. Use no health check do container."""
    return {"status": "ok"}


@app.get("/health/ready")
def ready():
    """Readiness: o banco responde. Use no health check do target group do ALB."""
    try:
        with engine.connect() as conn:
            conn.execute(text("SELECT 1"))
    except Exception as exc:
        log.error("readiness_failed", extra={"ctx": {"error": str(exc)[:300]}})
        raise HTTPException(503, "database unavailable")
    return {"status": "ready"}


# --- Chat ---------------------------------------------------------------------------


class ChatRequest(BaseModel):
    message: str = Field(min_length=1, max_length=2000)
    conversation_id: str | None = Field(default=None, max_length=36)
    message_id: str | None = Field(default=None, max_length=64, description="Id único do envio, para retentativas seguras.")


class ChatResponse(BaseModel):
    conversation_id: str
    reply: str
    order_ids: list[str] = []
    replayed: bool = False
    cards: list[dict] = []


@app.post("/api/chat", response_model=ChatResponse)
def chat(req: ChatRequest, db: Session = Depends(get_session), agent: SalesAgent = Depends(get_agent)):
    try:
        result = agent.reply(db, req.message, conversation_id=req.conversation_id, client_message_id=req.message_id)
    except LLMUnavailableError:
        raise HTTPException(503, "O vendedor está indisponível no momento. Tente novamente em instantes.")
    return ChatResponse(**result.__dict__)


@app.get("/api/conversations/{conversation_id}/messages")
def conversation_messages(conversation_id: str, db: Session = Depends(get_session)):
    if db.get(Conversation, conversation_id) is None:
        raise HTTPException(404, "conversa não encontrada")
    rows = db.scalars(
        select(Message)
        .where(Message.conversation_id == conversation_id, Message.role.in_(["user", "assistant"]))
        .order_by(Message.id)
    )
    return [{"role": m.role, "content": m.content} for m in rows if m.content and not (m.role == "assistant" and m.tool_calls)]


# --- Catálogo e pedidos (REST, sem IA) ------------------------------------------------


@app.get("/api/cards")
def list_cards(
    q: str | None = None,
    card_type: str | None = None,
    max_price: Decimal | None = None,
    in_stock_only: bool = False,
    limit: int = 50,
    db: Session = Depends(get_session),
):
    cards = services.search_cards(
        db, query=q, card_type=card_type, max_price=max_price, in_stock_only=in_stock_only, limit=min(limit, 100)
    )
    return [card_to_dict(c) for c in cards]


@app.get("/api/orders/{order_id}")
def get_order(order_id: str, db: Session = Depends(get_session)):
    try:
        return order_to_dict(services.get_order(db, order_id))
    except services.NotFoundError as exc:
        raise HTTPException(404, str(exc))


@app.get("/", include_in_schema=False)
def index():
    return FileResponse(STATIC_DIR / "index.html")
