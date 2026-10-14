"""Logs em JSON no stdout (o driver awslogs do ECS envia para o CloudWatch).

Cada linha carrega o request_id da requisição HTTP, o que permite correlacionar
no CloudWatch Logs Insights todos os logs de um mesmo atendimento.
"""

import json
import logging
from contextvars import ContextVar
from datetime import datetime, timezone

request_id_var: ContextVar[str | None] = ContextVar("request_id", default=None)


class JsonFormatter(logging.Formatter):
    def format(self, record: logging.LogRecord) -> str:
        data = {
            "ts": datetime.fromtimestamp(record.created, timezone.utc).isoformat(),
            "level": record.levelname,
            "logger": record.name,
            "msg": record.getMessage(),
        }
        if request_id := request_id_var.get():
            data["request_id"] = request_id
        if ctx := getattr(record, "ctx", None):
            data.update(ctx)
        if record.exc_info:
            data["exc"] = self.formatException(record.exc_info)
        return json.dumps(data, ensure_ascii=False, default=str)


def setup_logging(level: str) -> None:
    handler = logging.StreamHandler()
    handler.setFormatter(JsonFormatter())
    root = logging.getLogger()
    root.handlers = [handler]
    root.setLevel(level.upper())
    # O SDK da OpenAI e o httpx são muito verbosos em INFO.
    for noisy in ("httpx", "openai", "botocore"):
        logging.getLogger(noisy).setLevel(logging.WARNING)
