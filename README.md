# Pokémart TCG: chatbot de vendas de cartas Pokémon

MVP de comércio conversacional do projeto semestral de Computação em Nuvem. O cliente conversa com o **Ash**, um vendedor de IA generativa, que consulta o catálogo real, monta orçamentos e registra pedidos no banco.

O repositório tem a aplicação e a infraestrutura AWS das duas etapas do projeto:

| Etapa | Região | Como foi criada | Documento |
|---|---|---|---|
| 1 | `us-east-2` (Ohio) | Console e AWS CLI | [docs/Etapa1_Ohio.md](docs/Etapa1_Ohio.md) |
| 2 | `sa-east-1` (São Paulo) | Terraform (`infra/`) | [docs/Etapa2_SaoPaulo.md](docs/Etapa2_SaoPaulo.md) |

Operação e incidentes: [docs/Runbook.md](docs/Runbook.md). Os guias `docs/Tutorial_AWS_Pokemart` e `docs/Deploy_AWS_Resumo` foram o roteiro inicial (com o modelo rodando em GPU na AWS); a arquitetura no ar usa a API da NVIDIA, como explicam os documentos das etapas.

## Estrutura

```
.
├── docker-compose.yml        # ambiente local: Postgres + Ollama + chatbot
├── .env.example
├── docs/                     # etapas 1 e 2, runbook, roteiro
├── infra/
│   ├── modules/              # módulos Terraform (rede, dados, IAM, ECR, ALB, frota, serviços, observabilidade)
│   ├── envs/saopaulo/        # ambiente da etapa 2
│   └── scripts/              # estado remoto, push de imagem, carga, checagem, demonstrações, prova sem Ohio
└── chatbot/
    ├── Dockerfile
    ├── requirements.txt
    ├── app/
    │   ├── main.py           # API FastAPI (chat, catálogo, pedidos, health checks)
    │   ├── agent.py          # laço do vendedor: LLM <-> ferramentas
    │   ├── tools.py          # ferramentas da IA (schemas + validação + execução)
    │   ├── services.py       # regras de negócio: busca, orçamento, pedido, estoque
    │   ├── llm.py            # cliente LLM (API compatível com OpenAI)
    │   ├── prompts.py        # prompt de sistema do vendedor
    │   ├── models.py         # tabelas (SQLAlchemy)
    │   ├── events.py         # publicação de eventos (log ou SQS)
    │   ├── seed.py           # carga do catálogo
    │   ├── data/cards.json   # catálogo inicial (preços fictícios)
    │   ├── logging_config.py # logs JSON com request_id
    │   └── static/index.html # interface de chat
    └── tests/
```

## Como rodar

### Com Docker (recomendado)

```bash
docker compose up --build
```

Abra http://localhost:8000. Na primeira execução o Ollama baixa o modelo (`qwen2.5:7b`, ~4,7 GB) e o chatbot só sobe depois que o download terminar. O 7b precisa de **pelo menos 8 GB de memória no Docker Desktop** (Settings → Resources → Memory); com menos, o modelo é encerrado por falta de memória. Para um modelo mais leve: `LLM_MODEL=qwen2.5:3b docker compose up -d`.

Para trocar de modelo: `LLM_MODEL=qwen2.5:3b docker compose up --build` (ou defina no `.env`).

O serviço `ollama` cria uma variante do modelo chamada `pokemart-llm`, fixada em **8 threads** de CPU (`OLLAMA_THREADS`). Medido num i5-12500H, com o 7b:

| Threads | Geração | Chamada típica (1.500 tokens de entrada, 80 de saída) |
|---|---|---|
| 16 (padrão do Ollama) | 6,4 tokens/s | ~58 s |
| 12 | 9,4 tokens/s | ~52 s |
| **8** | **8,6 tokens/s** | **~54 s** |
| 4 | 7,6 tokens/s | ~63 s |

Mais threads não deixou mais rápido: com 8, o tempo é praticamente o mesmo de 12 e sobra metade da CPU para o resto da máquina. Não use limite de `cpus` no container junto com isso: se o container tiver menos núcleos do que threads, tudo fica muito mais lento. Em notebook, deixe na tomada; na bateria, a CPU baixa para ~1 GHz.

A interface tem:
- **imagens reais das cartas**, vindas da API pública [pokemontcg.io](https://pokemontcg.io). O `code` de cada carta no catálogo segue o padrão da API, por exemplo `sv3pt5-006`. Se a imagem não carregar, por exemplo sem internet, aparece uma carta desenhada no lugar. As artes são da Pokémon/Nintendo, usadas aqui só para fins educacionais;
- **cartas dentro da conversa**: o `/api/chat` devolve em `cards` as cartas que as ferramentas encontraram e que o vendedor citou pelo nome;
- **catálogo** (`/#catalogo`), **lista de compras** (`/#lista`, guardada no navegador) e **detalhe da carta**. A lista não cria o pedido: o botão "Pedir orçamento ao Ash" manda a lista para o chat, e quem registra o pedido continua sendo a IA;
- números de pedido clicáveis, com recibo, e cronômetro enquanto o vendedor responde.

### Sem Docker

```bash
# com o Ollama instalado: ollama pull qwen2.5:7b
cd chatbot
python -m venv .venv && .venv/bin/pip install -r requirements-dev.txt
.venv/bin/uvicorn app.main:app --reload     # usa SQLite local por padrão
```

### Testes

```bash
cd chatbot && .venv/bin/python -m pytest
```

Os testes usam um LLM falso com respostas roteirizadas, então não precisam do Ollama.

## Endpoints

| Método | Rota | Descrição |
|---|---|---|
| POST | `/api/chat` | `{message, conversation_id?, message_id?}` → `{conversation_id, reply, order_ids, cards}` |
| GET | `/api/conversations/{id}/messages` | histórico visível da conversa |
| GET | `/api/cards?q=&card_type=&max_price=` | catálogo (sem IA) |
| GET | `/api/orders/{order_id}` | consulta de pedido |
| GET | `/health` | liveness (processo de pé) → health check do container |
| GET | `/health/ready` | readiness (banco responde) → health check do target group |
| GET | `/docs` | Swagger gerado pelo FastAPI |

## Como a IA funciona

O modelo recebe a conversa e uma lista de **ferramentas** (function calling). Quando precisa de dados, ele pede uma ferramenta; o backend executa contra o banco e devolve o resultado; o laço se repete até sair uma resposta em texto (no máximo `AGENT_MAX_STEPS` passos).

| Ferramenta | O que faz |
|---|---|
| `search_cards` | busca por nome, coleção, tipo, raridade, preço máximo |
| `get_card` | detalhes e estoque atual de uma carta |
| `calculate_quote` | subtotal, desconto progressivo (5% ≥ R$ 500, 10% ≥ R$ 1.000) e total |
| `create_order` | registra o pedido e baixa o estoque |
| `get_order` | consulta um pedido |

Preço, desconto e estoque são sempre calculados no backend (`services.py`); o modelo nunca define valores. Argumentos inválidos ou erros de negócio (sem estoque, carta inexistente) voltam para o modelo como `{"ok": false, "error": ...}` para ele explicar ao cliente.

## Preparado para a AWS

O que já está no código, pensando nos requisitos e na rubrica:

- **Serviço stateless**: conversas, mensagens (incluindo chamadas de ferramenta), catálogo, estoque e pedidos ficam no banco. Qualquer task atende qualquer mensagem, então dá para escalar e matar tasks à vontade.
- **Banco**: SQLAlchemy com Postgres (RDS) via `DATABASE_URL` ou `DB_HOST/DB_USER/DB_PASSWORD/...`. As variáveis separadas permitem injetar as chaves do segredo do RDS direto do Secrets Manager na task definition.
- **Sem venda acima do estoque**: a baixa é um `UPDATE ... WHERE stock >= qtd` condicional, então duas tasks vendendo a última unidade ao mesmo tempo não deixam o estoque negativo. Pedido, baixa de estoque e registro da conversa são gravados na mesma transação.
- **Idempotência**:
  - o front manda um `message_id` por envio; se a requisição for repetida (retry do cliente ou do ALB), a resposta já gerada é devolvida sem chamar o LLM de novo;
  - `create_order` tem chave de idempotência por turno, então se o modelo chamar duas vezes não sai pedido duplicado.
- **Pedidos inventados**: se a resposta do modelo citar um número de pedido que não existe no banco, o agente pede uma correção ao modelo. Se ele errar de novo, o cliente recebe uma mensagem segura no lugar da resposta inventada.
- **LLM como dependência externa**: timeout e retentativa configuráveis; se o modelo não responder, a API devolve 503 (não 500) e o front tenta de novo com o mesmo `message_id`.
- **Eventos assíncronos**: ao criar um pedido é publicado `order.created`. Sem configuração vai só para o log; com `SQS_QUEUE_URL` vai para o SQS (suporta fila FIFO). Hoje a publicação acontece após o commit; se falhar, o pedido existe mas o evento se perde. Para o conceito A, evoluir para *transactional outbox*.
- **Logs**: JSON no stdout (driver `awslogs` → CloudWatch) com `request_id` (usa o `X-Amzn-Trace-Id` do ALB), latência e tokens de cada chamada ao LLM, e cada ferramenta executada. Dá para consultar no Logs Insights e criar *metric filters*.
- **Container**: usuário não-root e `HEALTHCHECK`. O ECS ignora o HEALTHCHECK do Dockerfile, então repita o comando na task definition:
  `python -c "import urllib.request; urllib.request.urlopen('http://localhost:8000/health', timeout=2)"`
- **Seed idempotente**: `python -m app.seed` pode rodar como task avulsa do ECS; em produção, defina `SEED_ON_STARTUP=false`.

## Escolha do modelo (a decidir)

Testamos localmente com `qwen2.5:3b` no Ollama, **só em CPU**:

- A integração funciona: o modelo chamou `search_cards` e usou os preços reais do banco.
- **Qualidade**: na primeira versão do prompt, o modelo pulou o `calculate_quote`, inventou um desconto e "confirmou" um pedido com número inventado sem chamar `create_order`. Depois do ajuste no prompt, criou o pedido corretamente. A proteção descrita acima evita que um pedido inventado chegue ao cliente. Mesmo assim, um modelo de 3B ainda é instável para seguir o fluxo de venda.
- **Latência**: cada chamada ao LLM levou de 30 s a mais de 5 min. Uma mensagem pode precisar de 2 ou 3 chamadas. *Atenção*: isso foi medido com o Docker Desktop limitado a 3,9 GB de RAM, então provavelmente está bem pior que o real.
- **Memória**: o `qwen2.5:7b` precisa de uns 5 GB de RAM livres para o processo do modelo; com menos que isso, o processo é morto por falta de memória. Considere isso ao escolher o tipo de instância EC2.

Depois testamos o `qwen2.5:7b` (Docker com 8 GB, Ollama limitado a 8 núcleos de CPU), com o roteiro `chatbot/scripts/eval_chat.py`:

| | qwen2.5:3b | qwen2.5:7b |
|---|---|---|
| Usa `calculate_quote` antes de passar valores | não | sim |
| Inventa desconto ou número de pedido | sim (antes da proteção) | não |
| Fecha o pedido | sim, após ajuste no prompt | sim, mas pede confirmação 1 vez a mais |
| Recusa desconto acima da política | não testado | sim, mas a resposta fica prolixa |
| Informa carta esgotada | não testado | sim (após ajuste na busca) |
| Latência por mensagem (CPU) | 1,5 a 6 min* | 2 a 6,5 min |
| RAM do modelo | ~2,5 GB | ~5 GB |

\* medido com o Docker limitado a 3,9 GB.

O 7b segue melhor o fluxo e não inventa dados, mas em CPU a latência inviabiliza o uso real. Para a AWS, a escolha fica entre GPU para o modelo e chat assíncrono (ver abaixo).

Implicações para a arquitetura:

- O **idle timeout padrão do ALB é 60 s**. Com o modelo em CPU, a maioria das requisições de chat vai estourar esse limite. Opções: aumentar o timeout, usar instância com GPU, ou deixar o chat assíncrono (responde 202 e o front consulta o resultado).
- Rodar o modelo como **serviço ECS separado** (ex.: Ollama numa instância `g4dn`/`g5` com GPU, com Capacity Provider próprio) dá exatamente o "perfil de escalabilidade distinto" que o enunciado pede.
- O cliente fala com qualquer servidor compatível com a API OpenAI (Ollama, vLLM, llama.cpp, provedores hospedados). Trocar de modelo é só mudar `LLM_BASE_URL` / `LLM_MODEL`.
- Modelos open source com bom suporte a tool calling para testar: `qwen2.5:7b`, `llama3.1:8b`, `mistral-nemo`.

## Sugestão de decomposição (para discutir)

A especificação exige pelo menos dois serviços ECS e comunicação assíncrona. Um ponto de partida:

1. **chat-api**: este serviço (FastAPI). Escala por requisições/latência.
2. **llm**: servidor do modelo (Ollama/vLLM). Escala por GPU/CPU, com frota EC2 própria.
3. **order-worker**: consome `order.created` do SQS (com DLQ) e faz o pós-pedido: confirmação, e-mail simulado, expiração de pedidos pendentes. Escala pela profundidade da fila.

## Configuração

| Variável | Padrão | Descrição |
|---|---|---|
| `DATABASE_URL` | `sqlite:///./pokemart.db` | URL SQLAlchemy (tem prioridade sobre `DB_*`) |
| `DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USER`, `DB_PASSWORD` | | alternativa à URL (Postgres) |
| `LLM_BASE_URL` | `http://localhost:11434/v1` | endpoint compatível com OpenAI |
| `LLM_MODEL` | `qwen2.5:7b` | modelo |
| `LLM_API_KEY` | `ollama` | chave (Ollama ignora) |
| `LLM_TIMEOUT_S` | `120` (600 no docker compose) | timeout por chamada ao LLM |
| `LLM_MAX_RETRIES` | `1` | retentativas do SDK. Com modelo próprio lento, retentativa em timeout só aumenta a fila no servidor do modelo |
| `LLM_TEMPERATURE` | `0.3` | |
| `AGENT_MAX_STEPS` | `6` | máximo de chamadas ao LLM por mensagem |
| `HISTORY_MAX_MESSAGES` | `30` | mensagens de histórico enviadas ao modelo |
| `SQS_QUEUE_URL` | | se definida, eventos vão para o SQS |
| `AWS_REGION` | | região do SQS |
| `SEED_ON_STARTUP` | `true` | carrega o catálogo ao iniciar |
| `LOG_LEVEL` | `INFO` | |
