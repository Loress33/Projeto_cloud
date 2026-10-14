"""Roda conversas roteirizadas contra a API e imprime resposta e latência de cada turno.

Útil para comparar modelos (troque LLM_MODEL e rode de novo):
    python scripts/eval_chat.py                  # todos os cenários
    python scripts/eval_chat.py venda            # só um
    CHAT_URL=http://meu-alb/api/chat python scripts/eval_chat.py
"""

import json
import os
import sys
import time
import urllib.error
import urllib.request

URL = os.getenv("CHAT_URL", "http://localhost:8000/api/chat")

SCENARIOS = {
    "venda": [
        "Oi! Vocês têm cartas do Charizard?",
        "Quanto fica 2 do Charizard ex Double Rare?",
        "Pode fechar. Meu nome é Lorenzo Teste, email lorenzo@example.com. Confirmo o pedido.",
    ],
    "negociacao": [
        "Quero o Umbreon VMAX Alt Art. Me faz com 20% de desconto?",
        "E o Charizard do Base Set, tem?",
    ],
}


def post(body: dict) -> tuple[int, dict]:
    req = urllib.request.Request(URL, json.dumps(body).encode(), {"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=1800) as resp:
            return resp.status, json.load(resp)
    except urllib.error.HTTPError as exc:
        return exc.code, json.load(exc)


def main(names: list[str]) -> None:
    for name in names or SCENARIOS:
        conversation_id = None
        print(f"=== {name}", flush=True)
        for message in SCENARIOS[name]:
            started = time.time()
            status, data = post({"message": message, "conversation_id": conversation_id})
            conversation_id = data.get("conversation_id", conversation_id)
            print(f"> {message}", flush=True)
            print(f"[HTTP {status} | {time.time() - started:.0f}s | conversa={conversation_id} | pedidos={data.get('order_ids')}]")
            print(f"{data.get('reply') or data}\n", flush=True)


if __name__ == "__main__":
    main(sys.argv[1:])
