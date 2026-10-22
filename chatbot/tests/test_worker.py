import pytest
from sqlalchemy import select

from app import services, worker
from app.models import Card, Order


def _pending_order(db) -> Order:
    mew = db.scalar(select(Card).where(Card.code == "sv3pt5-151"))
    order, _ = services.create_order(
        db, customer_name="Ana", customer_email="ana@example.com", items=[(mew.id, 1)], idempotency_key="w1"
    )
    db.commit()
    return order


def _status(db, order: Order) -> str:
    db.expire_all()
    return db.scalar(select(Order.status).where(Order.id == order.id))


def test_worker_confirms_pending_order_once(db):
    order = _pending_order(db)
    event = {"type": "order.created", "data": {"order_id": order.public_id, "total_brl": "1.00"}}

    worker.handle(event)
    assert _status(db, order) == "CONFIRMED"

    worker.handle(event)  # entrega duplicada (SQS é at-least-once): não muda nada
    assert _status(db, order) == "CONFIRMED"


def test_worker_fails_for_unknown_order(db):
    # A exceção faz a mensagem voltar à fila e, depois de 3 tentativas, ir para a DLQ.
    with pytest.raises(LookupError):
        worker.handle({"type": "order.created", "data": {"order_id": "PKM-NAOEXISTE"}})


def test_worker_ignores_other_event_types(db):
    worker.handle({"type": "order.cancelled", "data": {}})
