"""Regras de negócio da loja: catálogo, orçamento e pedidos.

Estas funções são usadas tanto pelas ferramentas da IA quanto pela API REST.
Preços e descontos são sempre calculados aqui, nunca pelo modelo.
"""

from collections.abc import Iterable
from dataclasses import dataclass
from decimal import ROUND_HALF_UP, Decimal

from sqlalchemy import or_, select, update
from sqlalchemy.orm import Session, selectinload

from app.models import Card, Order, OrderItem

CENT = Decimal("0.01")

# Desconto progressivo: (subtotal mínimo, percentual), do maior para o menor.
VOLUME_DISCOUNTS: list[tuple[Decimal, Decimal]] = [
    (Decimal("1000"), Decimal("0.10")),
    (Decimal("500"), Decimal("0.05")),
]

MAX_QUANTITY_PER_CARD = 10

CARD_TYPES = [
    "Fogo", "Água", "Planta", "Elétrico", "Psíquico", "Lutador",
    "Sombrio", "Metal", "Dragão", "Normal", "Treinador",
]

# Palavras que o cliente costuma usar mas que não ajudam na busca por nome.
_SEARCH_STOPWORDS = {"carta", "cartas", "card", "cards", "pokemon", "pokémon", "de", "do", "da", "dos", "das", "o", "a"}


class ServiceError(Exception):
    code = "service_error"


class NotFoundError(ServiceError):
    code = "not_found"


class OutOfStockError(ServiceError):
    code = "out_of_stock"


class InvalidRequestError(ServiceError):
    code = "invalid_request"


@dataclass
class QuoteLine:
    card: Card
    quantity: int
    unit_price: Decimal

    @property
    def line_total(self) -> Decimal:
        return self.unit_price * self.quantity


@dataclass
class Quote:
    lines: list[QuoteLine]
    subtotal: Decimal
    discount_rate: Decimal
    discount: Decimal
    total: Decimal


def search_cards(
    db: Session,
    *,
    query: str | None = None,
    card_type: str | None = None,
    rarity: str | None = None,
    set_name: str | None = None,
    max_price: Decimal | None = None,
    in_stock_only: bool = True,
    limit: int = 8,
) -> list[Card]:
    stmt = select(Card)
    if query:
        terms = [t for t in query.lower().split() if t not in _SEARCH_STOPWORDS]
        for term in terms:
            like = f"%{term}%"
            stmt = stmt.where(or_(Card.name.ilike(like), Card.set_name.ilike(like), Card.code.ilike(like)))
    if card_type:
        stmt = stmt.where(Card.card_type == card_type)
    if rarity:
        stmt = stmt.where(Card.rarity.ilike(f"%{rarity}%"))
    if set_name:
        stmt = stmt.where(Card.set_name.ilike(f"%{set_name}%"))
    if max_price is not None:
        stmt = stmt.where(Card.price <= max_price)
    if in_stock_only:
        stmt = stmt.where(Card.stock > 0)
    stmt = stmt.order_by(Card.name, Card.price).limit(limit)
    return list(db.scalars(stmt))


def get_card(db: Session, card_id: int) -> Card:
    card = db.get(Card, card_id)
    if card is None:
        raise NotFoundError(f"Carta com card_id={card_id} não encontrada.")
    return card


def discount_rate_for(subtotal: Decimal) -> Decimal:
    for minimum, rate in VOLUME_DISCOUNTS:
        if subtotal >= minimum:
            return rate
    return Decimal("0")


def _merge_items(items: Iterable[tuple[int, int]]) -> dict[int, int]:
    merged: dict[int, int] = {}
    for card_id, quantity in items:
        if quantity < 1:
            raise InvalidRequestError("A quantidade de cada carta deve ser pelo menos 1.")
        merged[card_id] = merged.get(card_id, 0) + quantity
    if not merged:
        raise InvalidRequestError("Informe ao menos uma carta.")
    for card_id, quantity in merged.items():
        if quantity > MAX_QUANTITY_PER_CARD:
            raise InvalidRequestError(f"Máximo de {MAX_QUANTITY_PER_CARD} unidades por carta (card_id={card_id}).")
    return merged


def build_quote(db: Session, items: Iterable[tuple[int, int]]) -> Quote:
    lines = []
    for card_id, quantity in _merge_items(items).items():
        card = get_card(db, card_id)
        if card.stock < quantity:
            raise OutOfStockError(f"Estoque insuficiente para '{card.name}' (card_id={card.id}, disponível: {card.stock}).")
        lines.append(QuoteLine(card=card, quantity=quantity, unit_price=card.price))

    subtotal = sum((line.line_total for line in lines), Decimal("0"))
    rate = discount_rate_for(subtotal)
    discount = (subtotal * rate).quantize(CENT, rounding=ROUND_HALF_UP)
    return Quote(lines=lines, subtotal=subtotal, discount_rate=rate, discount=discount, total=subtotal - discount)


def create_order(
    db: Session,
    *,
    customer_name: str,
    customer_email: str,
    items: Iterable[tuple[int, int]],
    idempotency_key: str,
    conversation_id: str | None = None,
) -> tuple[Order, bool]:
    """Cria o pedido e baixa o estoque na transação corrente.

    Retorna (pedido, criado). Se já existir um pedido com a mesma chave de
    idempotência, devolve o existente com criado=False. O commit fica a cargo
    de quem chama.
    """
    existing = db.scalar(select(Order).where(Order.idempotency_key == idempotency_key))
    if existing is not None:
        return existing, False

    quote = build_quote(db, items)

    # A baixa é um UPDATE condicional: o banco só decrementa se ainda houver
    # estoque, então duas tasks vendendo a mesma carta ao mesmo tempo não
    # deixam o estoque negativo.
    reserved: list[tuple[int, int]] = []
    for line in quote.lines:
        result = db.execute(
            update(Card)
            .where(Card.id == line.card.id, Card.stock >= line.quantity)
            .values(stock=Card.stock - line.quantity)
        )
        if result.rowcount != 1:
            for card_id, quantity in reserved:
                db.execute(update(Card).where(Card.id == card_id).values(stock=Card.stock + quantity))
            raise OutOfStockError(f"A carta '{line.card.name}' acabou de esgotar.")
        reserved.append((line.card.id, line.quantity))

    order = Order(
        conversation_id=conversation_id,
        customer_name=customer_name.strip(),
        customer_email=customer_email.strip().lower(),
        subtotal=quote.subtotal,
        discount=quote.discount,
        total=quote.total,
        idempotency_key=idempotency_key,
        items=[OrderItem(card_id=l.card.id, quantity=l.quantity, unit_price=l.unit_price) for l in quote.lines],
    )
    db.add(order)
    db.flush()
    return order, True


def get_order(db: Session, public_id: str) -> Order:
    order = db.scalar(
        select(Order)
        .where(Order.public_id == public_id.strip().upper())
        .options(selectinload(Order.items).selectinload(OrderItem.card))
    )
    if order is None:
        raise NotFoundError(f"Pedido {public_id} não encontrado.")
    return order
