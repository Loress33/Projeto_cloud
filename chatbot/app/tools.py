"""Ferramentas (function calling) que o modelo pode chamar.

Cada ferramenta tem um JSON Schema (enviado ao LLM) e um handler que valida
os argumentos com Pydantic e chama a camada de serviços. Erros esperados
voltam para o modelo como {"ok": false, "error": ...} para que ele explique
o problema ao cliente em vez de derrubar a conversa.
"""

import hashlib
import json
import logging
from dataclasses import dataclass, field
from decimal import Decimal
from typing import Any, Callable

from pydantic import BaseModel, Field, ValidationError, field_validator
from sqlalchemy.orm import Session

from app import services
from app.serializers import card_to_dict, order_to_dict, quote_to_dict

log = logging.getLogger(__name__)


@dataclass
class ToolContext:
    db: Session
    conversation_id: str
    # Identifica o turno atual (id da mensagem do usuário). Faz parte da
    # chave de idempotência do pedido.
    turn_key: str
    events: list[tuple[str, dict]] = field(default_factory=list)
    created_orders: list[str] = field(default_factory=list)
    # Cartas que as ferramentas devolveram neste turno, na ordem em que
    # apareceram. A interface mostra as que o vendedor citou na resposta.
    seen_card_ids: list[int] = field(default_factory=list)

    def saw(self, *card_ids: int) -> None:
        for card_id in card_ids:
            if card_id not in self.seen_card_ids:
                self.seen_card_ids.append(card_id)


TOOL_DEFINITIONS: list[dict] = [
    {
        "type": "function",
        "function": {
            "name": "search_cards",
            "description": "Busca cartas no catálogo da loja. Use sempre antes de falar de preço ou disponibilidade.",
            "parameters": {
                "type": "object",
                "properties": {
                    "query": {"type": "string", "description": "Nome do Pokémon/carta ou da coleção, ex.: 'charizard', 'pikachu ex', '151'."},
                    "card_type": {"type": "string", "enum": services.CARD_TYPES, "description": "Tipo da carta."},
                    "rarity": {"type": "string", "description": "Raridade, ex.: 'Double Rare', 'Special Illustration Rare'."},
                    "set_name": {"type": "string", "description": "Nome da coleção, ex.: 'Evolving Skies'."},
                    "max_price": {"type": "number", "description": "Preço máximo em reais."},
                    "limit": {"type": "integer", "description": "Quantidade máxima de resultados (1 a 20)."},
                },
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "get_card",
            "description": "Retorna os detalhes e o estoque atual de uma carta pelo card_id.",
            "parameters": {
                "type": "object",
                "properties": {"card_id": {"type": "integer"}},
                "required": ["card_id"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "calculate_quote",
            "description": "Calcula o orçamento (subtotal, desconto progressivo e total) para uma lista de cartas. Não cria pedido.",
            "parameters": {
                "type": "object",
                "properties": {
                    "items": {
                        "type": "array",
                        "items": {
                            "type": "object",
                            "properties": {
                                "card_id": {"type": "integer"},
                                "quantity": {"type": "integer", "minimum": 1},
                            },
                            "required": ["card_id", "quantity"],
                        },
                    }
                },
                "required": ["items"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "create_order",
            "description": (
                "Registra o pedido e reserva o estoque. Só chame depois que o cliente "
                "confirmar explicitamente os itens, o total e informar nome e e-mail."
            ),
            "parameters": {
                "type": "object",
                "properties": {
                    "customer_name": {"type": "string"},
                    "customer_email": {"type": "string"},
                    "items": {
                        "type": "array",
                        "items": {
                            "type": "object",
                            "properties": {
                                "card_id": {"type": "integer"},
                                "quantity": {"type": "integer", "minimum": 1},
                            },
                            "required": ["card_id", "quantity"],
                        },
                    },
                },
                "required": ["customer_name", "customer_email", "items"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "get_order",
            "description": "Consulta um pedido existente pelo número (ex.: PKM-1A2B3C4D).",
            "parameters": {
                "type": "object",
                "properties": {"order_id": {"type": "string"}},
                "required": ["order_id"],
            },
        },
    },
]


# --- Validação dos argumentos -------------------------------------------------


class SearchArgs(BaseModel):
    query: str | None = None
    card_type: str | None = None
    rarity: str | None = None
    set_name: str | None = None
    max_price: Decimal | None = Field(default=None, gt=0)
    limit: int = Field(default=8, ge=1, le=20)

    @field_validator("card_type")
    @classmethod
    def normalize_type(cls, value: str | None) -> str | None:
        if not value:
            return None
        for known in services.CARD_TYPES:
            if known.lower() == value.strip().lower():
                return known
        raise ValueError(f"tipo inválido; use um de: {', '.join(services.CARD_TYPES)}")


class GetCardArgs(BaseModel):
    card_id: int


class Item(BaseModel):
    card_id: int
    quantity: int = Field(ge=1)


class QuoteArgs(BaseModel):
    items: list[Item] = Field(min_length=1)

    @field_validator("items", mode="before")
    @classmethod
    def parse_json_string(cls, value: Any) -> Any:
        # Modelos pequenos às vezes mandam a lista serializada como string.
        if isinstance(value, str):
            return json.loads(value)
        return value

    def as_tuples(self) -> list[tuple[int, int]]:
        return [(item.card_id, item.quantity) for item in self.items]


class CreateOrderArgs(QuoteArgs):
    customer_name: str = Field(min_length=2, max_length=120)
    customer_email: str = Field(pattern=r"^[^@\s]+@[^@\s]+\.[^@\s]+$", max_length=254)


class GetOrderArgs(BaseModel):
    order_id: str


# --- Handlers -------------------------------------------------------------------


def _search_cards(ctx: ToolContext, args: SearchArgs) -> dict:
    # Cartas esgotadas também voltam (stock 0) para o modelo poder dizer
    # "esgotado" em vez de "não temos".
    cards = services.search_cards(
        ctx.db,
        query=args.query,
        card_type=args.card_type,
        rarity=args.rarity,
        set_name=args.set_name,
        max_price=args.max_price,
        in_stock_only=False,
        limit=args.limit,
    )
    result = {"ok": True, "count": len(cards), "cards": [card_to_dict(c) for c in cards]}
    ctx.saw(*(c.id for c in cards))

    # Modelos menores costumam "chutar" filtros opcionais (ex.: rarity="VMAX").
    # Sem resultado, tentamos de novo só pelo nome e avisamos o modelo.
    has_filters = any([args.card_type, args.rarity, args.set_name, args.max_price])
    if not cards and args.query and has_filters:
        cards = services.search_cards(ctx.db, query=args.query, in_stock_only=False, limit=args.limit)
        ctx.saw(*(c.id for c in cards))
        if cards:
            result = {
                "ok": True,
                "count": len(cards),
                "note": "Nenhuma carta com esses filtros; resultados abaixo consideram só o nome buscado.",
                "cards": [card_to_dict(c) for c in cards],
            }
    return result


def _get_card(ctx: ToolContext, args: GetCardArgs) -> dict:
    card = services.get_card(ctx.db, args.card_id)
    ctx.saw(card.id)
    return {"ok": True, "card": card_to_dict(card)}


def _calculate_quote(ctx: ToolContext, args: QuoteArgs) -> dict:
    return {"ok": True, "quote": quote_to_dict(services.build_quote(ctx.db, args.as_tuples()))}


def _idempotency_key(ctx: ToolContext, args: CreateOrderArgs) -> str:
    items = sorted(args.as_tuples())
    raw = f"{ctx.conversation_id}|{ctx.turn_key}|{args.customer_email.lower()}|{items}"
    return hashlib.sha256(raw.encode()).hexdigest()


def _create_order(ctx: ToolContext, args: CreateOrderArgs) -> dict:
    order, created = services.create_order(
        ctx.db,
        customer_name=args.customer_name,
        customer_email=args.customer_email,
        items=args.as_tuples(),
        idempotency_key=_idempotency_key(ctx, args),
        conversation_id=ctx.conversation_id,
    )
    payload = order_to_dict(order)
    if created:
        ctx.events.append(("order.created", payload))
        ctx.created_orders.append(order.public_id)
    return {"ok": True, "already_existed": not created, "order": payload}


def _get_order(ctx: ToolContext, args: GetOrderArgs) -> dict:
    return {"ok": True, "order": order_to_dict(services.get_order(ctx.db, args.order_id))}


_HANDLERS: dict[str, tuple[type[BaseModel], Callable[[ToolContext, Any], dict]]] = {
    "search_cards": (SearchArgs, _search_cards),
    "get_card": (GetCardArgs, _get_card),
    "calculate_quote": (QuoteArgs, _calculate_quote),
    "create_order": (CreateOrderArgs, _create_order),
    "get_order": (GetOrderArgs, _get_order),
}


def execute_tool(name: str, raw_arguments: str | dict | None, ctx: ToolContext) -> dict:
    """Executa uma ferramenta. Erros de banco inesperados são propagados."""
    if name not in _HANDLERS:
        return {"ok": False, "error": f"Ferramenta desconhecida: {name}"}
    schema, handler = _HANDLERS[name]

    try:
        arguments = json.loads(raw_arguments) if isinstance(raw_arguments, str) and raw_arguments.strip() else raw_arguments
        args = schema.model_validate(arguments or {})
    except (json.JSONDecodeError, ValidationError) as exc:
        log.warning("tool_invalid_arguments", extra={"ctx": {"tool": name, "error": str(exc)[:500]}})
        return {"ok": False, "error": f"Argumentos inválidos para {name}: {str(exc)[:500]}"}

    try:
        result = handler(ctx, args)
    except services.ServiceError as exc:
        log.info("tool_business_error", extra={"ctx": {"tool": name, "code": exc.code, "error": str(exc)}})
        return {"ok": False, "error_code": exc.code, "error": str(exc)}

    log.info("tool_executed", extra={"ctx": {"tool": name, "conversation_id": ctx.conversation_id}})
    return result
