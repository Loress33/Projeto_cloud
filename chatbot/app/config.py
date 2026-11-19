"""Configuração da aplicação, lida de variáveis de ambiente.

Na AWS, valores sensíveis (senha do banco, chave de API do LLM) devem ser
injetados pelo ECS a partir do Secrets Manager / Parameter Store, nunca
gravados no código, na imagem ou no Terraform.
"""

import os
from dataclasses import dataclass
from urllib.parse import quote_plus


def _bool(name: str, default: bool) -> bool:
    return os.getenv(name, str(default)).strip().lower() in {"1", "true", "yes", "on"}


def _database_url() -> str:
    # Aceita uma URL completa ou as partes separadas. As partes separadas
    # facilitam o uso do segredo do RDS no Secrets Manager, que guarda
    # usuário e senha como chaves de um JSON.
    if url := os.getenv("DATABASE_URL"):
        return url
    if host := os.getenv("DB_HOST"):
        user = quote_plus(os.getenv("DB_USER", "postgres"))
        password = quote_plus(os.getenv("DB_PASSWORD", ""))
        port = os.getenv("DB_PORT", "5432")
        name = os.getenv("DB_NAME", "pokemart")
        return f"postgresql+psycopg://{user}:{password}@{host}:{port}/{name}"
    return "sqlite:///./pokemart.db"


@dataclass(frozen=True)
class Settings:
    database_url: str
    db_pool_size: int
    db_max_overflow: int
    db_pool_timeout_s: float
    llm_base_url: str
    llm_api_key: str
    llm_model: str
    llm_temperature: float
    llm_timeout_s: float
    llm_max_retries: int
    agent_max_steps: int
    history_max_messages: int
    sqs_queue_url: str | None
    aws_region: str | None
    seed_on_startup: bool
    log_level: str

    @classmethod
    def from_env(cls) -> "Settings":
        return cls(
            database_url=_database_url(),
            # Conexões por processo = pool + overflow. Some todas as tasks no
            # máximo da escala e compare com o max_connections do banco
            # (db.t3.micro: ~80). O padrão do SQLAlchemy (5 + 10) esgotou o
            # banco com 8 tasks no teste de carga.
            db_pool_size=int(os.getenv("DB_POOL_SIZE", "5")),
            db_max_overflow=int(os.getenv("DB_MAX_OVERFLOW", "3")),
            db_pool_timeout_s=float(os.getenv("DB_POOL_TIMEOUT_S", "10")),
            llm_base_url=os.getenv("LLM_BASE_URL", "http://localhost:11434/v1"),
            llm_api_key=os.getenv("LLM_API_KEY", "ollama"),
            llm_model=os.getenv("LLM_MODEL", "qwen2.5:7b"),
            llm_temperature=float(os.getenv("LLM_TEMPERATURE", "0.3")),
            llm_timeout_s=float(os.getenv("LLM_TIMEOUT_S", "120")),
            llm_max_retries=int(os.getenv("LLM_MAX_RETRIES", "1")),
            agent_max_steps=int(os.getenv("AGENT_MAX_STEPS", "6")),
            history_max_messages=int(os.getenv("HISTORY_MAX_MESSAGES", "30")),
            sqs_queue_url=os.getenv("SQS_QUEUE_URL") or None,
            aws_region=os.getenv("AWS_REGION") or None,
            seed_on_startup=_bool("SEED_ON_STARTUP", True),
            log_level=os.getenv("LOG_LEVEL", "INFO"),
        )


settings = Settings.from_env()
