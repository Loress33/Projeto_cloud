#!/usr/bin/env python3
"""Enche a fila de eventos para demonstrar a escala do order-worker pela fila.

Manda N cópias de order.created de um pedido que JÁ existe e já foi confirmado:
o worker processa cada uma como entrega duplicada (order_already_processed) e
nada muda no banco, mas a fila acumula mensagens visíveis e a política de
escala do worker (alvo de 10 mensagens visíveis) precisa reagir.

Precisa do boto3 (o do ambiente do chatbot serve):
    chatbot/.venv/bin/python infra/scripts/encher_fila.py <url-da-fila> <região> <pedido> [quantidade=6000]
"""

import json
import sys
import time
from concurrent.futures import ThreadPoolExecutor

import boto3


def main() -> None:
    if len(sys.argv) < 4:
        sys.exit(__doc__)
    queue_url, region, order_id = sys.argv[1:4]
    total = int(sys.argv[4]) if len(sys.argv) > 4 else 6000

    sqs = boto3.client("sqs", region_name=region)
    body = json.dumps({"type": "order.created", "data": {"order_id": order_id, "total_brl": 0}})

    def send_batch(start: int) -> int:
        entries = [{"Id": str(i), "MessageBody": body} for i in range(start, min(start + 10, total))]
        response = sqs.send_message_batch(QueueUrl=queue_url, Entries=entries)
        return len(response.get("Successful", []))

    started = time.monotonic()
    with ThreadPoolExecutor(max_workers=16) as pool:
        sent = sum(pool.map(send_batch, range(0, total, 10)))
    elapsed = time.monotonic() - started
    print(f"{sent} mensagens enviadas em {elapsed:.0f} s ({sent / elapsed:.0f}/s)")


if __name__ == "__main__":
    main()
