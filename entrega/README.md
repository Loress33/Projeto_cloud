# Pokémart TCG: chatbot de vendas de cartas Pokémon

Projeto semestral de Computação em Nuvem. O cliente conversa com o Ash, um vendedor baseado em IA generativa, que consulta o catálogo real, monta orçamentos e registra pedidos no banco. A loja roda na AWS em ECS sobre EC2, atrás de um Application Load Balancer, com PostgreSQL no RDS Multi-AZ, confirmação assíncrona dos pedidos pelo SQS e observabilidade no CloudWatch.

Integrantes: Lorenzo Agiman, Rafael Vieira Bravo, Bernardo Sarcinelli, Daniel Martins Freitas e João Pedro Moura Penafiel.

O mesmo ambiente foi implantado duas vezes:

| Etapa | Região | Como foi criada | Documento |
|---|---|---|---|
| 1 | `us-east-2` (Ohio) | Console e AWS CLI | [docs/Etapa1_Ohio.md](https://github.com/Loress33/Projeto_cloud/blob/main/docs/Etapa1_Ohio.md) |
| 2 | `sa-east-1` (São Paulo) | Só Terraform (`infra/`) | [docs/Etapa2_SaoPaulo.md](https://github.com/Loress33/Projeto_cloud/blob/main/docs/Etapa2_SaoPaulo.md) |

Outros documentos:

| Documento | Conteúdo |
|---|---|
| [docs/Relatorio_Final.md](https://github.com/Loress33/Projeto_cloud/blob/main/docs/Relatorio_Final.md) | Relatório final: arquitetura, decisões, testes e resultados (também em PDF) |
| [docs/Runbook.md](https://github.com/Loress33/Projeto_cloud/blob/main/docs/Runbook.md) | O que fazer quando cada alarme dispara, nas duas regiões |
| [docs/Roteiro_Video.md](https://github.com/Loress33/Projeto_cloud/blob/main/docs/Roteiro_Video.md) | Roteiro do vídeo de apresentação, com `infra/scripts/video.sh` |
| [entrega/](https://github.com/Loress33/Projeto_cloud/tree/main/entrega) | Terraform em `.zip` e cópia deste README, para entregar separado (gerados por `entrega/gerar.sh`) |

Os guias `docs/Tutorial_AWS_Pokemart` e `docs/Deploy_AWS_Resumo` foram o roteiro inicial, que previa o modelo rodando numa instância com GPU. A conta não tinha cota de GPU, e o que está no ar usa a API da NVIDIA, como explicam os documentos das etapas.

## Arquitetura

![Arquitetura](https://github.com/Loress33/Projeto_cloud/blob/main/docs/img/arquitetura.svg?raw=true)

| Componente | O que faz |
|---|---|
| ALB público | Única entrada da internet (porta 80). Health check em `/health/ready`, que testa o banco |
| `chat-api` (ECS) | Conversa com o cliente, catálogo e consulta de pedidos. Escala de 2 a 8 tasks por requisições por alvo e CPU |
| `order-worker` (ECS) | Lê `order.created` do SQS e confirma o pedido. A cada minuto também confirma pedidos `PENDING` com mais de 5 min cujo evento se perdeu. Escala de 1 a 4 tasks pelo tamanho da fila |
| Frota EC2 | ASG de 2 a 4 `t3.small` em sub-redes privadas, com capacity provider (managed scaling com alvo de 80%, managed termination protection e drenagem gerenciada) |
| RDS PostgreSQL Multi-AZ | Conversas, catálogo, estoque e pedidos. As tasks não guardam estado |
| SQS com DLQ | Separa a criação do pedido da confirmação. Depois de 3 falhas, a mensagem vai para a DLQ |
| API da NVIDIA | Modelo `nvidia/nemotron-3.5-lightning-30b-a3b`, chamado pelo NAT. Responde em 2 a 6 s |
| CloudWatch | Logs em JSON, 9 metric filters, 18 alarmes avisando um tópico SNS, painel e consultas salvas do Logs Insights. CloudTrail para auditoria |

A VPC tem 2 zonas e 3 camadas de sub-redes: públicas (ALB e NAT), privadas de aplicação (instâncias) e de dados (RDS, sem rota para a internet). As instâncias só aceitam tráfego do ALB, e o banco só aceita as instâncias. A senha do banco e a chave do modelo ficam no Secrets Manager e no Parameter Store, e o ECS as injeta nas tasks.

## Estrutura

```
.
├── chatbot/                  # aplicação (FastAPI), a mesma imagem para os dois serviços
│   ├── Dockerfile
│   ├── app/
│   │   ├── main.py           # API: chat, catálogo, pedidos, health checks
│   │   ├── worker.py         # order-worker: consome o SQS e reconcilia pedidos PENDING
│   │   ├── agent.py          # laço do vendedor: LLM <-> ferramentas
│   │   ├── tools.py          # ferramentas da IA (schemas + validação + execução)
│   │   ├── services.py       # regras de negócio: busca, orçamento, pedido, estoque
│   │   ├── llm.py            # cliente LLM (API compatível com OpenAI)
│   │   ├── prompts.py        # prompt de sistema do vendedor
│   │   ├── models.py         # tabelas (SQLAlchemy)
│   │   ├── events.py         # publicação de eventos (log ou SQS)
│   │   ├── seed.py           # carga do catálogo
│   │   ├── data/cards.json   # catálogo inicial (preços fictícios)
│   │   ├── logging_config.py # logs JSON com request_id
│   │   └── static/index.html # interface de chat
│   └── tests/
├── infra/
│   ├── modules/              # 8 módulos Terraform: network, data, iam, ecr, alb, ecs_fleet, ecs_service, observability
│   ├── envs/saopaulo/        # ambiente da etapa 2 (compõe os módulos)
│   └── scripts/              # estado remoto, push da imagem, carga do catálogo, checagem, demonstrações, vídeo
├── docs/                     # etapas, relatório final, runbook, roteiro do vídeo
├── entrega/                  # arquivos para entregar separados
└── docker-compose.yml        # ambiente local: Postgres + Ollama + chatbot
```

## Implantar em São Paulo

Precisa de Terraform 1.11 ou mais novo, AWS CLI com credenciais e Docker com `buildx`. A imagem é construída na máquina que roda o Terraform.

```bash
REGION=sa-east-1 infra/scripts/bootstrap-state.sh   # só na primeira vez; imprime o nome do bucket do estado
cd infra/envs/saopaulo
terraform init -backend-config=backend.hcl -backend-config=bucket=<bucket impresso acima>

export TF_VAR_llm_api_key=<chave da API da NVIDIA>   # não vai para arquivo, plano nem estado
terraform apply -var-file=saopaulo.tfvars            # ~19 min
terraform output url                                 # endereço da loja

terraform destroy -var-file=saopaulo.tfvars          # ~6 min; também pede TF_VAR_llm_api_key (qualquer valor)
```

Um único `apply` cria a rede, o banco, a fila, as roles, o ALB, publica a imagem no ECR da região (com a tag igual ao hash do código), sobe a frota, carrega o catálogo numa task avulsa, cria os dois serviços e a observabilidade. Ele só termina quando as tasks estão saudáveis. Os módulos não sabem em que região estão: outra região precisa só de outro `.tfvars` e outro `backend.hcl`.

Para provar que nada depende de Ohio, rode o `apply` com toda chamada a `us-east-2` negada:

```bash
../../scripts/sem_ohio.sh terraform apply -auto-approve -var-file=saopaulo.tfvars
```

Para conferir e demonstrar:

```bash
export AWS_REGION=sa-east-1 ALB_NAME=pokemart TG_NAME=pokemart-api DB_ID=pokemart-db
infra/scripts/check_deploy.sh     # confere cada recurso e testa o site
infra/scripts/demo.sh             # lista os cenários: carga, falhas, drenagem, DLQ, failover...
infra/scripts/video.sh            # partes do vídeo de apresentação (já usa São Paulo)
```

O ambiente cobra enquanto está ligado (NAT, ALB, RDS Multi-AZ e as instâncias). Fora das apresentações, rode o `destroy`.

## Como a IA funciona

O modelo recebe a conversa e uma lista de ferramentas (function calling). Quando precisa de dados, ele pede uma ferramenta, o backend a executa contra o banco e devolve o resultado. O laço se repete até sair uma resposta em texto, com no máximo `AGENT_MAX_STEPS` chamadas ao modelo.

| Ferramenta | O que faz |
|---|---|
| `search_cards` | busca por nome, coleção, tipo, raridade e preço máximo |
| `get_card` | detalhes e estoque atual de uma carta |
| `calculate_quote` | subtotal, desconto progressivo (5% a partir de R$ 500, 10% a partir de R$ 1.000) e total |
| `create_order` | registra o pedido e baixa o estoque |
| `get_order` | consulta um pedido |

O backend (`services.py`) calcula preço, desconto e estoque; o modelo nunca define valores. Argumentos inválidos ou erros de negócio, como carta inexistente ou sem estoque, voltam para o modelo como `{"ok": false, "error": ...}` para ele explicar ao cliente. O prompt limita a conversa à loja, e o código bloqueia respostas com código-fonte.

O primeiro plano era rodar o modelo (Ollama) dentro do cluster. Em CPU, o `qwen2.5:7b` levava cerca de 54 s por chamada e de 2 a 6,5 min por mensagem, e a conta não tinha cota de GPU. Como o cliente já falava o formato da API da OpenAI, a troca para a API da NVIDIA foi só de configuração (`LLM_BASE_URL` e `LLM_MODEL`).

## Como a aplicação lida com falhas

| Situação | O que acontece |
|---|---|
| Cliente ou ALB repete a mesma mensagem | O front manda um `message_id` por envio; a repetição devolve a resposta já gravada, sem chamar o modelo de novo |
| Modelo chama `create_order` duas vezes no mesmo turno | Uma chave de idempotência por turno impede o pedido duplicado |
| Duas tasks vendem a última unidade | A baixa é um `UPDATE ... WHERE stock >= qtd`; pedido, baixa e conversa ficam na mesma transação |
| SQS entrega o mesmo evento duas vezes | O worker só confirma pedidos que ainda estão `PENDING` |
| Mensagem que o worker não consegue processar | Volta à fila; na 3ª falha vai para a DLQ, e um alarme dispara |
| Publicação do evento falha depois do commit | O worker confirma pedidos `PENDING` com mais de 5 min e registra `order_event_missing`, que tem alarme próprio |
| Banco fora do ar ou sem conexão livre no pool | A API responde `503`, que indica falha temporária, em vez de `500` |
| Modelo fora do ar | O chat responde `503` com uma mensagem amigável; catálogo e pedidos continuam funcionando |
| Modelo cita um número de pedido que não existe | O agente confere no banco e pede correção; se o erro se repete, o cliente recebe uma mensagem segura no lugar |

Cada requisição usa o `X-Amzn-Trace-Id` do ALB como `request_id`, que aparece em todas as linhas de log: chamadas ao modelo (com latência e tokens), ferramentas executadas, evento publicado e status HTTP.

## Rodar localmente

### Com Docker

```bash
docker compose up --build
```

Abra http://localhost:8000. O compose sobe o Postgres, o Ollama e o chatbot. Na primeira execução o Ollama baixa o `qwen2.5:7b` (~4,7 GB), e o chatbot só sobe depois disso. O 7b precisa de pelo menos 8 GB de memória no Docker Desktop; para um modelo mais leve, use `LLM_MODEL=qwen2.5:3b docker compose up -d`. Em CPU cada mensagem leva minutos. O Ollama usa 8 threads (`OLLAMA_THREADS`), que num i5-12500H geraram texto tão rápido quanto 12 e mais rápido que 16.

### Sem Docker, com a API da NVIDIA

```bash
cd chatbot
python -m venv .venv && .venv/bin/pip install -r requirements-dev.txt
LLM_BASE_URL=https://integrate.api.nvidia.com/v1 \
LLM_MODEL=nvidia/nemotron-3.5-lightning-30b-a3b \
LLM_API_KEY=<chave> \
.venv/bin/uvicorn app.main:app --reload     # usa SQLite local por padrão
```

### Testes

```bash
cd chatbot && .venv/bin/python -m pytest
```

Os testes usam um LLM falso com respostas roteirizadas e não precisam de modelo nem de banco externo.

## Interface

- Imagens reais das cartas, da API pública [pokemontcg.io](https://pokemontcg.io). O `code` de cada carta no catálogo segue o padrão da API (por exemplo `sv3pt5-006`). Sem internet, aparece uma carta desenhada no lugar. As artes são da Pokémon/Nintendo, usadas só para fins educacionais.
- Cartas dentro da conversa: o `/api/chat` devolve em `cards` as cartas que as ferramentas encontraram e que o vendedor citou.
- Catálogo (`/#catalogo`), lista de compras (`/#lista`, guardada no navegador) e detalhe da carta. A lista não cria o pedido: o botão "Pedir orçamento ao Ash" manda a lista para o chat, e quem registra o pedido continua sendo a IA.
- Números de pedido clicáveis, com recibo, e cronômetro enquanto o vendedor responde.

## Endpoints

| Método | Rota | Descrição |
|---|---|---|
| POST | `/api/chat` | `{message, conversation_id?, message_id?}` → `{conversation_id, reply, order_ids, cards, replayed}` |
| GET | `/api/conversations/{id}/messages` | histórico visível da conversa |
| GET | `/api/cards?q=&card_type=&max_price=` | catálogo (sem IA) |
| GET | `/api/orders/{order_id}` | consulta de pedido |
| GET | `/health` | liveness (processo de pé), usado pelo health check do container |
| GET | `/health/ready` | readiness (banco responde), usado pelo health check do ALB |
| GET | `/docs` | Swagger gerado pelo FastAPI |

## Configuração

A mesma imagem roda a API (`uvicorn app.main:app`), o worker (`python -m app.worker`) e a carga do catálogo (`python -m app.seed`).

| Variável | Padrão | Na AWS | Descrição |
|---|---|---|---|
| `DATABASE_URL` | `sqlite:///./pokemart.db` | | URL SQLAlchemy (tem prioridade sobre `DB_*`) |
| `DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USER`, `DB_PASSWORD` | | usuário e senha vêm do segredo | conexão com o Postgres por partes |
| `DB_POOL_SIZE`, `DB_MAX_OVERFLOW` | `5`, `3` | worker: `2`, `0` | conexões por task. No máximo da escala somam 72, abaixo das ~80 do `db.t3.micro` |
| `DB_POOL_TIMEOUT_S` | `10` | | espera por uma conexão livre antes de responder `503` |
| `LLM_BASE_URL` | `http://localhost:11434/v1` | `https://integrate.api.nvidia.com/v1` | endpoint compatível com a API da OpenAI |
| `LLM_MODEL` | `qwen2.5:7b` | `nvidia/nemotron-3.5-lightning-30b-a3b` | modelo |
| `LLM_API_KEY` | `ollama` | do Parameter Store | chave da API |
| `LLM_TIMEOUT_S` | `120` | `30` | timeout por chamada ao modelo |
| `LLM_MAX_RETRIES` | `1` | | retentativas do SDK |
| `LLM_TEMPERATURE` | `0.3` | | |
| `AGENT_MAX_STEPS` | `6` | | máximo de chamadas ao modelo por mensagem |
| `HISTORY_MAX_MESSAGES` | `30` | | mensagens de histórico enviadas ao modelo |
| `SQS_QUEUE_URL` | | URL da fila | sem ela, os eventos só vão para o log |
| `AWS_REGION` | | região do ambiente | região do SQS |
| `SEED_ON_STARTUP` | `true` | `false` | carrega o catálogo ao iniciar; na AWS a carga é uma task avulsa |
| `LOG_LEVEL` | `INFO` | | |

## Limitações conhecidas

| Limitação | Próximo passo |
|---|---|
| Sem HTTPS: nome e e-mail do pedido trafegam sem criptografia até o ALB | Domínio próprio, certificado no ACM em cada região e redirecionamento da porta 80 |
| Um evento perdido atrasa a confirmação em até ~6 min (reconciliação) | *Transactional outbox*: gravar o evento na mesma transação do pedido |
| Um NAT só: se a zona dele cair, as instâncias perdem a saída para a internet | `single_nat_gateway = false` em São Paulo |
| Corrida de keep-alive entre ALB e uvicorn: 15 respostas `502` em 326 mil no teste de 80 conexões | `--timeout-keep-alive` do uvicorn acima de 60 s |
