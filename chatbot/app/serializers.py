"""Conversão dos objetos de domínio para dicionários JSON (API e ferramentas)."""

from decimal import Decimal

from app.models import Card, Order
from app.services import Quote


def money(value: Decimal) -> float:
    return float(value.quantize(Decimal("0.01")))


def card_image_url(code: str, large: bool = False) -> str:
    """Imagem oficial da carta na API pública pokemontcg.io.

    O `code` do catálogo segue o padrão da API ("sv3pt5-006" = coleção sv3pt5,
    número 6). A interface tem um desenho de reserva se a imagem não carregar.
    """
    set_id, number = code.rsplit("-", 1)
    number = number.lstrip("0") or "0"
    return f"https://images.pokemontcg.io/{set_id}/{number}{'_hires' if large else ''}.png"


def card_to_dict(card: Card) -> dict:
    return {
        "card_id": card.id,
        "code": card.code,
        "image_url": card_image_url(card.code),
        "image_url_large": card_image_url(card.code, large=True),
        "name": card.name,
        "set": card.set_name,
        "number": card.number,
        "rarity": card.rarity,
        "type": card.card_type,
        "condition": card.condition,
        "language": card.language,
        "price_brl": money(card.price),
        "stock": card.stock,
    }


def quote_to_dict(quote: Quote) -> dict:
    return {
        "items": [
            {
                "card_id": line.card.id,
                "name": line.card.name,
                "quantity": line.quantity,
                "unit_price_brl": money(line.unit_price),
                "line_total_brl": money(line.line_total),
            }
            for line in quote.lines
        ],
        "subtotal_brl": money(quote.subtotal),
        "discount_percent": int(quote.discount_rate * 100),
        "discount_brl": money(quote.discount),
        "total_brl": money(quote.total),
    }


def order_to_dict(order: Order) -> dict:
    return {
        "order_id": order.public_id,
        "status": order.status,
        "customer_name": order.customer_name,
        "customer_email": order.customer_email,
        "items": [
            {
                "card_id": item.card_id,
                "name": item.card.name if item.card else None,
                "quantity": item.quantity,
                "unit_price_brl": money(item.unit_price),
            }
            for item in order.items
        ],
        "subtotal_brl": money(order.subtotal),
        "discount_brl": money(order.discount),
        "total_brl": money(order.total),
        "created_at": order.created_at.isoformat() if order.created_at else None,
    }
