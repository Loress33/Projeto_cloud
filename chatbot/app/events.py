"""Publicação de eventos de domínio (ex.: order.created).

Localmente os eventos só vão para o log. Com SQS_QUEUE_URL definida, são
enviados para a fila SQS, onde outro serviço pode consumi-los.
"""

import json
import logging
from typing import Protocol

from app.config import Settings

log = logging.getLogger(__name__)


class EventPublisher(Protocol):
    def publish(self, event_type: str, payload: dict) -> None: ...


class LogEventPublisher:
    def publish(self, event_type: str, payload: dict) -> None:
        log.info("event_published", extra={"ctx": {"event_type": event_type, "payload": payload}})


class SqsEventPublisher:
    def __init__(self, queue_url: str, region: str | None):
        import boto3

        self.queue_url = queue_url
        self.fifo = queue_url.endswith(".fifo")
        self.client = boto3.client("sqs", region_name=region)

    def publish(self, event_type: str, payload: dict) -> None:
        params = {
            "QueueUrl": self.queue_url,
            "MessageBody": json.dumps({"type": event_type, "data": payload}, ensure_ascii=False, default=str),
            "MessageAttributes": {"event_type": {"DataType": "String", "StringValue": event_type}},
        }
        if self.fifo:
            params["MessageGroupId"] = str(payload.get("order_id", event_type))
            params["MessageDeduplicationId"] = f"{event_type}:{payload.get('order_id')}"
        self.client.send_message(**params)
        log.info("event_published", extra={"ctx": {"event_type": event_type, "queue": self.queue_url}})


def build_publisher(settings: Settings) -> EventPublisher:
    if settings.sqs_queue_url:
        return SqsEventPublisher(settings.sqs_queue_url, settings.aws_region)
    return LogEventPublisher()
