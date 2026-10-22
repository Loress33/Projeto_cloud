"""Consumidor da fila de eventos (SQS): confirma pedidos criados.

Roda como um serviço ECS separado, com a mesma imagem do chat-api:
    python -m app.worker

- Idempotente: só confirma pedidos PENDING; uma entrega duplicada não faz nada.
- Mensagem que falha NÃO é apagada: reaparece após o VisibilityTimeout e, depois
  de maxReceiveCount tentativas, o próprio SQS a move para a DLQ.
"""

import json
import logging
import signal
import sys
import time
from pathlib import Path

from sqlalchemy import select, update

from app.config import settings
from app.db import SessionLocal
from app.logging_config import setup_logging
from app.models import Order

log = logging.getLogger("worker")

# O health check do container confere se este arquivo foi tocado nos últimos 120 s.
HEARTBEAT = Path("/tmp/heartbeat")
_running = True


def _stop(signum, _frame) -> None:
    global _running
    log.info("worker_stopping", extra={"ctx": {"signal": signum}})
    _running = False


def handle(event: dict) -> None:
    """Processa um evento. Levanta exceção para que a mensagem seja reentregue."""
    if event.get("type") != "order.created":
        log.warning("worker_event_ignored", extra={"ctx": {"event_type": event.get("type")}})
        return

    data = event["data"]
    order_id = data["order_id"]
    with SessionLocal() as db:
        result = db.execute(
            update(Order)
            .where(Order.public_id == order_id, Order.status == "PENDING")
            .values(status="CONFIRMED")
        )
        confirmed = result.rowcount == 1
        status = None
        if not confirmed:
            status = db.scalar(select(Order.status).where(Order.public_id == order_id))
            if status is None:
                raise LookupError(f"pedido {order_id} não existe")
        db.commit()

    if confirmed:
        # Aqui entraria o envio do e-mail de confirmação (simulado pelo log).
        log.info("order_confirmed", extra={"ctx": {"order_id": order_id, "total_brl": data.get("total_brl")}})
    else:
        log.info("order_already_processed", extra={"ctx": {"order_id": order_id, "status": status}})


def main() -> None:
    import boto3

    setup_logging(settings.log_level)
    if not settings.sqs_queue_url:
        sys.exit("SQS_QUEUE_URL não definida")

    signal.signal(signal.SIGTERM, _stop)  # o ECS envia SIGTERM ao parar a task
    signal.signal(signal.SIGINT, _stop)

    queue_url = settings.sqs_queue_url
    sqs = boto3.client("sqs", region_name=settings.aws_region)
    log.info("worker_started", extra={"ctx": {"queue": queue_url}})

    while _running:
        HEARTBEAT.touch()
        try:
            response = sqs.receive_message(
                QueueUrl=queue_url,
                MaxNumberOfMessages=5,
                WaitTimeSeconds=20,
                AttributeNames=["ApproximateReceiveCount"],
            )
        except Exception:
            log.exception("worker_receive_failed")
            time.sleep(5)
            continue

        for message in response.get("Messages", []):
            attempt = message.get("Attributes", {}).get("ApproximateReceiveCount")
            try:
                handle(json.loads(message["Body"]))
            except Exception:
                log.exception(
                    "worker_message_failed",
                    extra={"ctx": {"message_id": message["MessageId"], "attempt": attempt}},
                )
                continue  # sem delete: volta à fila e, no limite, vai para a DLQ
            sqs.delete_message(QueueUrl=queue_url, ReceiptHandle=message["ReceiptHandle"])

    log.info("worker_stopped")


if __name__ == "__main__":
    main()
