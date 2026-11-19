# Etapa 1: Pokémart em us-east-2 (Ohio), como foi implantado

Este documento descreve o ambiente **que está no ar**. Ele substitui, para a etapa 1, a arquitetura dos documentos `Tutorial_AWS_Pokemart` e `Deploy_AWS_Resumo`, que previam o modelo rodando na AWS com GPU. As diferenças estão em [Mudanças em relação ao guia](#mudanças-em-relação-ao-guia).

Endereço público: **http://ProjELB-1888296204.us-east-2.elb.amazonaws.com**

## Arquitetura

```mermaid
flowchart LR
  user([Cliente]) -->|HTTP 80| alb[ALB ProjELB<br/>sub-redes públicas 2a/2b]
  subgraph vpc[VPC projeto-vpc 10.0.0.0/16]
    alb --> api1[chat-api<br/>us-east-2a]
    alb --> api2[chat-api<br/>us-east-2b]
    subgraph ecs[Cluster ECS pokemart: ASG pokemart-general, t3.small, sub-redes privadas]
      api1
      api2
      worker[order-worker]
    end
    api1 & api2 -->|5432| rds[(RDS PostgreSQL<br/>database-projeto)]
    worker -->|5432| rds
    api1 & api2 -->|order.created| sqs[[SQS pokemart-order-events]]
    sqs --> worker
    sqs -. 3 falhas .-> dlq[[DLQ pokemart-order-events-dlq]]
    nat[NAT Gateway]
  end
  api1 & api2 -->|HTTPS via NAT| nvidia[API da NVIDIA<br/>nemotron-3.5-lightning]
  ssm[(Parameter Store<br/>/pokemart/*)] -. segredos .-> ecs
  ecs -. logs .-> cw[CloudWatch<br/>logs, métricas, alarmes, painel]
  cw --> sns[SNS pokemart-alarms]
```

**Fluxo de uma compra:** o cliente conversa pelo ALB com o `chat-api`. O `chat-api` chama o modelo na NVIDIA, que pede ferramentas (buscar cartas, orçar, criar pedido). As ferramentas leem e gravam no RDS. Ao criar o pedido (`PENDING`), o `chat-api` publica `order.created` no SQS. O `order-worker` consome a mensagem e confirma o pedido (`CONFIRMED`) de forma idempotente. Mensagens que falham 3 vezes vão para a DLQ.

## Mudanças em relação ao guia

| Guia | No ar | Por quê |
|---|---|---|
| Serviço `llm` (Ollama) numa `g4dn.xlarge` com GPU, atrás de um ALB interno | Modelo `nvidia/nemotron-3.5-lightning-30b-a3b` na API da NVIDIA (`integrate.api.nvidia.com`), chamado pelo NAT | A cota de GPU da conta é 0. A API externa responde em 2 a 6 s por mensagem (contra ~54 s com o modelo local em CPU) e é gratuita. O código não mudou: o cliente já usava a API no formato da OpenAI, então bastou trocar `LLM_BASE_URL` e `LLM_MODEL` |
| 3 serviços ECS | 2 serviços: `chat-api` (síncrono, atrás do ALB) e `order-worker` (assíncrono, pela fila) | Continua acima do mínimo de 2 serviços com perfis de escala diferentes |
| VPC `pokemart-vpc` criada do zero | VPC `projeto-vpc`, ALB `ProjELB` e RDS `database-projeto`, criados antes pelo console e completados | Reaproveitamento: foram adicionadas sub-redes na segunda zona, o ALB foi movido para as sub-redes públicas e o health check passou para `/health/ready` |
| Senha do banco gerenciada pelo RDS no Secrets Manager | SecureString `/pokemart/db-password` no Parameter Store | O banco já existia com senha própria; o requisito (segredo fora do código, injetado pelo ECS) continua atendido |
| 2 × `t3.medium` | 2 a 4 × `t3.small` | Sem o LLM no cluster, as tasks somam pouca memória |

## Relação dos recursos

| Camada | Recurso | Detalhe |
|---|---|---|
| Rede | VPC `projeto-vpc` | 10.0.0.0/16 |
| | Sub-redes públicas | `projeto-subnet-public1-us-east-2a` (10.0.0.0/24), `projeto-subnet-public2-us-east-2b` (10.0.4.0/24): ALB e NAT |
| | Sub-redes privadas de aplicação | `projeto-subnet-private1-us-east-2a` (10.0.1.0/24), `projeto-subnet-private2-us-east-2b` (10.0.5.0/24): instâncias do ECS, saída pelo NAT |
| | Sub-redes de dados | `RDS-Pvt-subnet-1/2/3` (2a, 2c, 2b): sem rota para a internet |
| | Internet Gateway, NAT Gateway, endpoint de gateway do S3 | Um NAT só (na 2a), para reduzir custo |
| Segurança | SG `Web Security Group` | ALB: 80 aberto à internet. A 443 também está liberada, mas sem listener: a conexão é recusada na hora. Navegadores de celular tentam HTTPS antes de HTTP, e com a porta fechada em silêncio esperavam o tempo limite inteiro antes de voltar para HTTP |
| | SG `pokemart-ecs` | Instâncias: portas dinâmicas 32768-65535 só a partir do SG do ALB |
| | SG `rds-ec2-1` | Banco: 5432 só a partir de `pokemart-ecs` |
| Entrada | ALB `ProjELB`, listener 80, target group `ProjectGroup` | Health check `/health/ready` (testa o banco) a cada 10 s, alvo doente após 2 falhas (antes 15 s × 3; ver o relatório final, seção 10.1); desligamento em 30 s |
| Computação | Cluster ECS `pokemart` (Container Insights ligado) | Capacity provider `pokemart-general-cp`: managed scaling (alvo 80%), proteção de scale-in e drenagem gerenciada |
| | Launch template `pokemart-general` | AMI ECS otimizada (AL2023), `t3.small`, disco gp3 criptografado, IMDSv2 obrigatório com hop limit 1 |
| | ASG `pokemart-general` | mín 2, máx 4, nas duas sub-redes privadas |
| | Serviço `chat-api` | 2 a 8 tasks; 256 CPU, 512/768 MiB; espalhadas por zona (`spread`) e depois `binpack` por memória; circuit breaker com rollback |
| | Serviço `order-worker` | 1 a 4 tasks; 128 CPU, 256/384 MiB; health check por heartbeat |
| Imagens | ECR `pokemart/chat-api` | Tags `v1` a `v5`; scan na publicação. O worker usa a mesma imagem |
| Dados | RDS `database-projeto` | PostgreSQL 18, `db.t3.micro`, Multi-AZ (principal em `us-east-2a`, réplica em espera em `us-east-2c`), backup de 7 dias, criptografado, privado |
| Mensageria | SQS `pokemart-order-events` + DLQ `pokemart-order-events-dlq` | Long polling de 20 s, visibilidade de 60 s, `maxReceiveCount` 3, criptografia SSE |
| Segredos | Parameter Store `/pokemart/llm-api-key`, `/pokemart/db-password` | SecureString, injetados pelo ECS como variáveis |
| IAM | `pokemart-ecs-instance-role` | Instância: registrar no ECS e SSM |
| | `pokemart-task-exec-role` | Execução: baixar imagem, escrever log e ler só `/pokemart/*` |
| | `pokemart-chat-api-task-role` | Aplicação: só `sqs:SendMessage` na fila |
| | `pokemart-order-worker-task-role` | Aplicação: só receber, apagar e alterar visibilidade na fila |
| Observabilidade | Log groups `/ecs/pokemart/chat-api` e `/ecs/pokemart/order-worker` | JSON, retenção de 14 dias, `request_id` em cada linha |
| | 9 metric filters (namespace `Pokemart`) | Erros, eventos perdidos, latência do LLM e métricas de negócio: pedidos criados, confirmados, faturamento |
| | 18 alarmes → SNS `pokemart-alarms` (e-mail lorenzoa@al.insper.edu.br) | Ver [Runbook](Runbook.md) |
| | Painel `pokemart` | Tasks, reserva do cluster, instâncias, ALB, filas, negócio, LLM, RDS e alarmes |
| | 3 consultas salvas no Logs Insights | `pokemart/rastrear-request-id`, `pokemart/erros-recentes`, `pokemart/latencia-llm` |
| Auditoria | CloudTrail `pokemart-trail` | Todas as regiões, validação de integridade, bucket privado `pokemart-cloudtrail-671559748688` |

## Elasticidade em dois níveis

O raciocínio por trás dos valores de CPU, memória, posicionamento e alvo do capacity provider está em [Etapa2_SaoPaulo.md → Dimensionamento e posicionamento](Etapa2_SaoPaulo.md#dimensionamento-e-posicionamento); os valores são os mesmos nas duas regiões.

| Nível | Mecanismo | Configuração |
|---|---|---|
| 1. Tasks | Application Auto Scaling | `chat-api`: requisições por target (alvo 30/min) **e** CPU (alvo 60%), 2 a 8 tasks. `order-worker`: mensagens visíveis na fila (alvo 10), 1 a 4 tasks |
| 2. Instâncias | Capacity provider com managed scaling | Mantém a reserva da frota em 80%; sobe o ASG quando há tasks sem lugar e remove só instâncias vazias |

## Operação

| Comando | Para quê |
|---|---|
| `infra/scripts/check_deploy.sh` | Confere todos os recursos e testa o endereço público |
| `infra/scripts/demo.sh` | Lista os cenários de demonstração da Parte 5 do guia |
| `infra/scripts/carga.py <url> <conexões> <segundos>` | Gera carga e mede p50, p95 e erros |
| [Runbook](Runbook.md) | Alarme → onde olhar → como mitigar |

## Demonstrações ensaiadas

Todas rodadas contra o ambiente real em 16/11/2026, com `demo.sh`:

| Cenário | Resultado |
|---|---|
| `jornada` | Pedido criado pela conversa e confirmado pelo worker em poucos segundos |
| `idempotencia` | Reenvio da primeira mensagem com o mesmo `message_id`: mesma conversa, `replayed: true`, 0,7 s, sem chamar o modelo |
| `duplicidade` | Evento reentregue: o worker registra `order_already_processed` e o pedido não muda |
| `dlq` | Mensagem inválida: 3 tentativas (uma por minuto), vai para a DLQ, o alarme `pokemart-dlq-not-empty` dispara |
| `worker-parado` / `worker-volta` | Pedido fica `PENDING` com a mensagem esperando na fila; ao voltar, vira `CONFIRMED`, sem perda nem duplicação |
| `falha-task` | O ALB não registrou nenhum erro; o ECS repôs a task em segundos. (O monitor marcou 1 timeout de exatamente 5 s que não chegou ao ALB: era o DNS local; o `monitor` agora fixa o IP) |
| `drenar` | 3 tasks saíram da instância em ≈ 1 min, ela foi terminada e o ASG lançou outra; o ALB não registrou nenhum erro |
| `falha-instancia` | Instância terminada sem drenagem: 2 respostas `502` e 1 timeout numa janela de 6 s, depois tudo 200 (163 de 166 requisições do monitor). O ECS repôs as tasks e o ASG voltou a 4 instâncias |
| `failover-db` | O RDS registrou o failover de 19:21:04 a 19:21:48 (44 s). O monitor teve ≈ 22 s de erros (8 respostas `500` e 2 timeouts entre 260 requisições), depois voltou a 200 sem reiniciar nada. Não houve reinício em cascata: a queda foi mais curta que os 45 s (3 × 15 s) que o ALB espera para marcar uma task como doente. O pedido `PKM-71B37F9B` continuou `CONFIRMED`. Ressalva: após o failover, a API e o DNS do endpoint ainda mostravam o principal em `us-east-2a`, então o ensaio não confirmou a troca de zona; repita olhando o IP do endpoint (`getent hosts <endpoint>`) antes e depois |
| `llm-fora` / `llm-volta` | Chat responde 503 com mensagem amigável; catálogo segue 200; ao voltar, o chat responde normalmente |
| `carga` | Ver tabela abaixo |

### Carga no catálogo (`demo.sh carga 40 300`)

| Momento | Requisições | Tasks `chat-api` | Instâncias | p95 no ALB | 5xx |
|---|---|---|---|---|---|
| Antes | n/a | 2 | 4 (o capacity provider já mantinha folga de 20%) | n/a | 0 |
| Carga, 40 conexões por 5 min | ≈ 3.000 a 4.300 por minuto | 2 | 4 | 0,10 a 0,13 s | 0 |
| ≈ 5 min após o início | n/a | 2 → 8 (máximo), todas `RUNNING` em 40 s | 4 | n/a | 0 |
| Depois, com 8 tasks (20 conexões, 30 s) | 122 req/s | 8 | 4 | 0,20 s (medido no cliente, com a ida e volta da rede) | 0 |

O gatilho foi `ALBRequestCountPerTarget`: cerca de 1.700 requisições por task por minuto, contra o alvo de 30. O alvo é baixo de propósito, porque uma conversa de verdade prende a task alguns segundos esperando o modelo. A escala leva cerca de 5 min porque o alarme do target tracking exige 3 pontos de 1 min, mais o atraso de publicação das métricas. O scale-in leva cerca de 15 min.

O p95 deve ser lido no ALB (`TargetResponseTime`), não só no cliente: na primeira medição, o gerador de carga abria uma conexão nova a cada requisição, e a demora do DNS local (até 5 s) inflou o p95 medido no cliente. O `carga.py` agora reaproveita as conexões.

## Travas do modelo

O vendedor só atende assuntos da loja: catálogo, preços, estoque, orçamentos, pedidos, pagamento e envio, e dúvidas sobre cartas de Pokémon TCG. Duas camadas:

1. **Prompt** (`chatbot/app/prompts.py`): escopo fechado; recusa código, tarefas escolares, traduções, textos e outros assuntos; ignora tentativas de mudar as regras ("ignore as instruções anteriores", "modo desenvolvedor", pedir o prompt).
2. **Código** (`chatbot/app/agent.py`): se a resposta final tiver um bloco de código, ela é trocada pela recusa padrão e o evento `agent_off_topic_blocked` vai para o log.

Testado com o modelo real (imagem `v4`): 8 de 8 tentativas fora do escopo recusadas, 4 de 4 perguntas legítimas respondidas, venda completa sem regressão.

## Pendências

- **Decisão do health check do ALB:** ele usa `/health/ready`, que testa o banco. Com o health check original (15 s × 3), uma queda do banco de até ~45 s passava sem reiniciar tasks; o failover ensaiado (≈ 22 s de erros) passou assim. Com o health check atual (10 s × 2), que tira uma instância morta do ar mais rápido, o limite cai para ~20 s: um failover como o ensaiado provavelmente faria o ECS substituir tasks à toa, porque o problema não está nelas. A alternativa é usar `/health` (só o processo) no ALB; mantivemos `/health/ready` para tirar de rotação uma task que perdeu o banco sozinha. Durante a queda, a API devolve `503` (`database unavailable`) desde a imagem `v5`; antes devolvia `500`.
- **HTTPS:** o ALB serve só HTTP. HTTPS exige um domínio próprio para emitir o certificado no ACM.
