from decimal import Decimal

import pytest
from sqlalchemy import select

from app import services
from app.models import Card


def _card(db, code: str) -> Card:
    return db.scalar(select(Card).where(Card.code == code))


def test_search_ignores_filler_words_and_hides_out_of_stock(db):
    names = {c.name for c in services.search_cards(db, query="cartas do charizard")}
    assert names == {"Charizard ex"}  # o Charizard do Base Set está esgotado

    names = {c.name for c in services.search_cards(db, query="charizard", in_stock_only=False)}
    assert "Charizard (Holo)" in names


def test_quote_applies_volume_discount(db):
    umbreon = _card(db, "swsh7-215")
    quote = services.build_quote(db, [(umbreon.id, 1)])
    assert quote.subtotal == Decimal("3900.00")
    assert quote.discount_rate == Decimal("0.10")
    assert quote.total == Decimal("3510.00")

    pikachu = _card(db, "sv3pt5-025")
    assert services.build_quote(db, [(pikachu.id, 2)]).discount == Decimal("0")


def test_create_order_reserves_stock_and_is_idempotent(db):
    mew = _card(db, "sv3pt5-151")
    stock_before = mew.stock

    order, created = services.create_order(
        db, customer_name="Ana", customer_email="ana@example.com", items=[(mew.id, 2)], idempotency_key="k1"
    )
    db.commit()
    assert created and order.total == Decimal("79.80")
    db.refresh(mew)
    assert mew.stock == stock_before - 2

    again, created = services.create_order(
        db, customer_name="Ana", customer_email="ana@example.com", items=[(mew.id, 2)], idempotency_key="k1"
    )
    assert not created and again.public_id == order.public_id
    db.refresh(mew)
    assert mew.stock == stock_before - 2


def test_create_order_out_of_stock_changes_nothing(db):
    mew, umbreon = _card(db, "sv3pt5-151"), _card(db, "swsh7-215")
    with pytest.raises(services.OutOfStockError):
        services.create_order(
            db, customer_name="Ana", customer_email="ana@example.com",
            items=[(mew.id, 1), (umbreon.id, 2)], idempotency_key="k2",
        )
    db.rollback()
    db.refresh(mew)
    assert mew.stock == 10


def test_quantity_limit(db):
    pikachu = _card(db, "sv3pt5-025")
    with pytest.raises(services.InvalidRequestError):
        services.build_quote(db, [(pikachu.id, 6), (pikachu.id, 6)])


def test_search_tool_relaxes_wrong_filters_and_shows_sold_out(db):
    from app.tools import ToolContext, execute_tool

    ctx = ToolContext(db=db, conversation_id="c1", turn_key="1")

    # Filtros "chutados" pelo modelo: sem resultado, cai para busca só pelo nome.
    result = execute_tool("search_cards", '{"query": "umbreon vmax", "rarity": "VMAX", "card_type": "Treinador"}', ctx)
    assert [c["name"] for c in result["cards"]] == ["Umbreon VMAX (Alt Art)"]
    assert "note" in result

    # Carta esgotada aparece com stock 0, para o modelo dizer "esgotado".
    result = execute_tool("search_cards", '{"query": "charizard", "set_name": "Base Set"}', ctx)
    assert [(c["name"], c["stock"]) for c in result["cards"]] == [("Charizard (Holo)", 0)]


def test_database_outage_returns_503(monkeypatch):
    from fastapi.testclient import TestClient
    from sqlalchemy.exc import OperationalError

    from app.main import app

    def down(*_args, **_kwargs):
        raise OperationalError("SELECT 1", {}, Exception("connection refused"))

    monkeypatch.setattr(services, "search_cards", down)
    response = TestClient(app).get("/api/cards?q=charizard")
    assert response.status_code == 503
    assert response.json() == {"detail": "database unavailable"}


def test_exhausted_connection_pool_returns_503(monkeypatch):
    from fastapi.testclient import TestClient
    from sqlalchemy.exc import TimeoutError as PoolTimeoutError

    from app.main import app

    def busy(*_args, **_kwargs):
        raise PoolTimeoutError("QueuePool limit reached")

    monkeypatch.setattr(services, "search_cards", busy)
    response = TestClient(app).get("/api/cards?q=charizard")
    assert response.status_code == 503
