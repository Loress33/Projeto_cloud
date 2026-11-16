#!/usr/bin/env python3
"""Gera carga HTTP e mede a resposta (seção 5.8 do guia: evidência quantitativa).

Só biblioteca padrão. Imprime um resumo a cada 10 s e um total no fim:
requisições/s, p50, p95, p99 e quantidade de erros por código.

Cada conexão reaproveita o TCP (keep-alive), como um navegador. Sem isso, cada
requisição faria uma consulta de DNS e um handshake novos, e a demora do
resolvedor local (até 5 s) apareceria no p95 como se fosse do servidor.

uso: carga.py <url> [concorrência=20] [duração_s=120]
ex.:  carga.py "http://ProjELB-....elb.amazonaws.com/api/cards?limit=5" 40 300
"""

import http.client
import sys
import threading
import time
from collections import Counter
from urllib.parse import urlsplit


def percentil(valores: list[float], p: float) -> float:
    if not valores:
        return 0.0
    ordenados = sorted(valores)
    return ordenados[min(len(ordenados) - 1, int(len(ordenados) * p))]


def main() -> None:
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    url = sys.argv[1]
    concorrencia = int(sys.argv[2]) if len(sys.argv) > 2 else 20
    duracao = float(sys.argv[3]) if len(sys.argv) > 3 else 120

    lock = threading.Lock()
    tempos: list[float] = []      # janela atual
    codigos: Counter = Counter()  # janela atual
    total_tempos: list[float] = []
    total_codigos: Counter = Counter()
    fim = time.monotonic() + duracao

    alvo = urlsplit(url)
    caminho = alvo.path + (f"?{alvo.query}" if alvo.query else "")
    classe = http.client.HTTPSConnection if alvo.scheme == "https" else http.client.HTTPConnection

    def trabalhador() -> None:
        conexao = None
        while time.monotonic() < fim:
            inicio = time.monotonic()
            try:
                if conexao is None:
                    conexao = classe(alvo.netloc, timeout=30)
                conexao.request("GET", caminho)
                resp = conexao.getresponse()
                resp.read()
                codigo = str(resp.status)
            except Exception:
                codigo = "falha"
                if conexao is not None:
                    conexao.close()
                conexao = None  # reconecta na próxima volta
            gasto = time.monotonic() - inicio
            with lock:
                tempos.append(gasto)
                codigos[codigo] += 1

    threads = [threading.Thread(target=trabalhador, daemon=True) for _ in range(concorrencia)]
    for t in threads:
        t.start()
    print(f"{concorrencia} conexões por {duracao:.0f} s em {url}")
    print(f"{'hora':8}  {'req/s':>6}  {'p50':>6}  {'p95':>6}  códigos")

    while any(t.is_alive() for t in threads):
        time.sleep(10)
        with lock:
            janela, cods = tempos[:], codigos.copy()
            tempos.clear()
            codigos.clear()
        total_tempos.extend(janela)
        total_codigos.update(cods)
        print(f"{time.strftime('%H:%M:%S')}  {len(janela) / 10:6.1f}  {percentil(janela, .5):5.2f}s  "
              f"{percentil(janela, .95):5.2f}s  {dict(cods)}")

    with lock:
        total_tempos.extend(tempos)
        total_codigos.update(codigos)
    n = len(total_tempos)
    erros = sum(v for k, v in total_codigos.items() if not k.startswith("2"))
    print(f"\nTOTAL: {n} requisições, {n / duracao:.1f} req/s, p50 {percentil(total_tempos, .5):.2f}s, "
          f"p95 {percentil(total_tempos, .95):.2f}s, p99 {percentil(total_tempos, .99):.2f}s, "
          f"erros {erros} ({100 * erros / max(n, 1):.2f}%) {dict(total_codigos)}")


if __name__ == "__main__":
    main()
