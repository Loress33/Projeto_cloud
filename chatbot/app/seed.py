"""Carga inicial do catálogo a partir de app/data/cards.json.

Idempotente: só insere cartas cujo `code` ainda não existe, então pode rodar
em várias tasks ao mesmo tempo ou como task avulsa do ECS:
    python -m app.seed
"""

import json
import logging
from decimal import Decimal
from pathlib import Path

from sqlalchemy import select
from sqlalchemy.exc import IntegrityError

from app.db import SessionLocal, init_db
from app.models import Card

log = logging.getLogger(__name__)

DATA_FILE = Path(__file__).parent / "data" / "cards.json"


def seed_catalog() -> int:
    cards = json.loads(DATA_FILE.read_text(encoding="utf-8"))
    inserted = 0
    with SessionLocal() as db:
        existing = set(db.scalars(select(Card.code)))
        for data in cards:
            if data["code"] in existing:
                continue
            db.add(Card(**{**data, "price": Decimal(str(data["price"]))}))
            inserted += 1
        try:
            db.commit()
        except IntegrityError:
            # Outra task inseriu ao mesmo tempo; o catálogo já está carregado.
            db.rollback()
            inserted = 0
    log.info("catalog_seeded", extra={"ctx": {"inserted": inserted}})
    return inserted


if __name__ == "__main__":
    from app.config import settings
    from app.logging_config import setup_logging

    setup_logging(settings.log_level)
    init_db()
    seed_catalog()
