<div class="capa" markdown="1">

<p class="disciplina">Computação em Nuvem · Projeto semestral</p>

# Pokémart TCG: comércio conversacional na AWS

<p class="subtitulo">Relatório final</p>

| | |
|---|---|
| Integrantes | Lorenzo Agiman, Rafael Vieira Bravo, Bernardo Sarcinelli, Daniel Martins Freitas e João Pedro Moura Penafiel |
| Repositório | `github.com/Loress33/Projeto_cloud` |
| Etapa 1 | `us-east-2` (Ohio), construída pelo console e pela AWS CLI |
| Etapa 2 | `sa-east-1` (São Paulo), construída só com Terraform |
| Data | 19/11/2026 |

</div>

<div class="sumario" markdown="1">

<p class="titulo-sumario">Sumário</p>

[TOC]

</div>

<!-- nova-pagina -->

## 1. Resumo

O Pokémart TCG é uma loja de cartas de Pokémon. O cliente conversa com o Ash, um vendedor baseado em IA generativa, que consulta o catálogo real, monta orçamentos e registra pedidos no banco.

A loja foi implantada duas vezes, com a mesma arquitetura: ECS sobre EC2 atrás de um Application Load Balancer, PostgreSQL no RDS Multi-AZ, confirmação assíncrona dos pedidos pelo SQS com DLQ e observabilidade no CloudWatch. Em Ohio, tudo foi feito à mão. Em São Paulo, um único `terraform apply` cria o ambiente inteiro, e um teste com todas as chamadas a Ohio negadas mostrou que ele não depende de nada de lá.

<div class="destaque" markdown="1">

| Resultado | Valor |
|---|---|
| Destruir e recriar São Paulo, sem passo manual | 6 min + 19 min |
| `terraform plan` depois do `apply` | sem mudanças |
| Carga constante no catálogo | 490 req/s, p95 de 0,17 s, 0 erros |
| Escala do `chat-api` sob carga | 2 → 8 tasks, todas no ar em 30 s |
| Monitor durante falha de task, drenagem, carga e escala | 2.324 requisições, 0 erros |
| Escala do worker com 60 mil mensagens na fila | 1 → 4 workers, de 50 para 190 mensagens/s |
| Evento de pedido perdido de propósito | pedido confirmado pela reconciliação em 5 min |

</div>

Os detalhes de cada etapa estão em `docs/Etapa1_Ohio.md` e `docs/Etapa2_SaoPaulo.md`. A operação está descrita em `docs/Runbook.md`.

## 2. A aplicação (MVP)

### 2.1 Jornada de compra

O cliente conversa pelo navegador. O agente de vendas (`chatbot/app/agent.py`) envia a conversa ao modelo, que pede ferramentas da própria aplicação (`chatbot/app/tools.py`): buscar cartas, consultar estoque, montar orçamento e criar pedido. As ferramentas leem e gravam no banco. O pedido nasce com status `PENDING`; nesse momento a API publica `order.created` no SQS, e o `order-worker` consome o evento e muda o pedido para `CONFIRMED`.

### 2.2 Modelo de linguagem

O modelo é o `nvidia/nemotron-3.5-lightning-30b-a3b`, chamado pela API da NVIDIA no formato da API da OpenAI. O plano inicial era rodar o modelo (Ollama) numa instância com GPU dentro do cluster, mas a cota de GPU da conta era 0. Em CPU, uma resposta levava cerca de 54 s; pela API externa, de 2 a 6 s. Como o cliente já usava o formato da OpenAI, a troca foi só de configuração (`LLM_BASE_URL` e `LLM_MODEL`).

A aplicação trata o modelo como uma dependência externa que pode falhar. Cada chamada tem timeout e uma retentativa. Se o modelo não responder, a API devolve `503` com uma mensagem amigável, e catálogo e pedidos continuam funcionando.

### 2.3 Consistência sob falhas

| Situação | Como a aplicação trata |
|---|---|
| Cliente ou ALB repete a mesma mensagem | O front manda um `message_id` por envio; a repetição devolve a resposta já gravada, sem chamar o modelo de novo |
| Modelo chama "criar pedido" duas vezes | Chave de idempotência por turno impede o pedido duplicado |
| Duas tasks vendem a última unidade | A baixa de estoque é um `UPDATE ... WHERE stock >= qtd`; pedido, baixa e conversa ficam na mesma transação |
| Evento entregue duas vezes (o SQS entrega pelo menos uma vez) | O worker só confirma pedidos que ainda estão `PENDING` |
| Mensagem que não dá para processar | Volta à fila; na 3ª falha vai para a DLQ, e um alarme dispara |
| Publicação do evento falha depois do commit | Reconciliação: o worker confirma pedidos `PENDING` com mais de 5 min e registra `order_event_missing`, que tem alarme próprio |
| Banco fora do ar | A API responde `503`, que indica falha temporária (antes respondia `500`) |
| Modelo cita um número de pedido que não existe | O agente confere no banco e pede correção; se o erro se repete, troca a resposta por uma mensagem segura |
| Pedido fora do escopo da loja | O prompt fecha o escopo, e o código bloqueia respostas que tragam código-fonte |

### 2.4 Rastreabilidade

Cada requisição usa o `X-Amzn-Trace-Id` do ALB como `request_id`. Esse identificador aparece em todas as linhas de log em JSON: chamadas ao modelo (com latência e tokens), ferramentas executadas, evento publicado e status HTTP.

## 3. Arquitetura

![Arquitetura](img/arquitetura.svg)

| Componente | Responsabilidade | Por que existe |
|---|---|---|
| ALB público | Porta de entrada; health check em `/health/ready` | É o único ponto exposto à internet e tira de rotação a task que perdeu o banco |
| `chat-api` (ECS) | Conversa (síncrona), catálogo e pedidos (REST) | Escala por requisições: cada conversa prende a task alguns segundos esperando o modelo |
| `order-worker` (ECS) | Confirma pedidos a partir da fila e reconcilia eventos perdidos | Escala pela profundidade da fila; se parar, o chat continua e os pedidos esperam na fila |
| RDS PostgreSQL Multi-AZ | Conversas, catálogo, estoque e pedidos | Com o estado fora das tasks, qualquer task atende qualquer mensagem |
| SQS com DLQ | Separa a criação do pedido da confirmação | Retentativa automática e isolamento das mensagens que falham |
| API da NVIDIA | Modelo de linguagem | A conta não tinha cota de GPU; a API responde em 2 a 6 s |

Os dois serviços diferem no tipo de carga e no modo de falha. O `chat-api` é síncrono e passa a maior parte do tempo esperando o modelo; o `order-worker` é assíncrono e depende do tamanho da fila. Por isso cada um tem a própria política de escala. Nos testes, com o worker parado a loja continuou vendendo, e com o modelo fora o catálogo e os pedidos continuaram respondendo.

## 4. Rede e segurança

| Item | Decisão |
|---|---|
| VPC | Própria, em 2 zonas, com 3 camadas de sub-redes: públicas (ALB e NAT), privadas de aplicação (instâncias do ECS) e de dados (RDS, sem rota para a internet) |
| Saída para a internet | 1 NAT Gateway, por custo, e um endpoint de gateway do S3 para as camadas das imagens não passarem pelo NAT. Em São Paulo, `single_nat_gateway = false` cria um NAT por zona |
| Security groups | ALB: porta 80 aberta; a 443 também, sem listener, para navegadores de celular receberem recusa imediata em vez de esperar o tempo limite. Instâncias: portas 32768 a 65535 só a partir do SG do ALB. Banco: 5432 só a partir do SG das instâncias |
| Instâncias | Sem IP público; IMDSv2 obrigatório com hop limit 1, para os containers não lerem as credenciais da instância; disco criptografado |
| IAM | 4 roles: instância (ECS e SSM), execução das tasks (imagem, logs e só os segredos da aplicação), `chat-api` (só `sqs:SendMessage` na fila) e `order-worker` (só consumir a fila) |
| Segredos | Senha do banco gerada e guardada pelo RDS no Secrets Manager em São Paulo, e SecureString no Parameter Store em Ohio. Chave do modelo no Parameter Store. O ECS injeta os valores como variáveis; nenhum segredo fica no código, na imagem ou nos arquivos Terraform |
| Dados em repouso | RDS, SQS e discos criptografados |
| Auditoria | CloudTrail nas duas regiões |

O enunciado não exige HTTPS, e ele não foi implementado porque precisaria de um domínio próprio para emitir o certificado no ACM. O caminho seria um certificado por região, validado por DNS, um listener 443 e o redirecionamento da porta 80. Sem isso, nome e e-mail do pedido trafegam sem criptografia entre o navegador e o ALB.

## 5. ECS sobre EC2 e capacidade

### 5.1 Frota e serviços

A frota é um Launch Template (com a AMI do ECS lida do parâmetro público da região), um Auto Scaling Group de `t3.small` (de 2 a 4 instâncias) e um capacity provider com managed scaling (alvo de 80%), managed termination protection e managed draining.

O `chat-api` reserva 256 unidades de CPU e 512 MiB, com limite de 768 MiB. O `order-worker` reserva 128 unidades e 256 MiB, com limite de 384 MiB. O container do chat tem health check em `/health`, e o do worker confere um arquivo de *heartbeat*. Os deploys usam *circuit breaker* com rollback.

### 5.2 Dimensionamento

Cada `t3.small` registra 2048 unidades de CPU e 1913 MiB no ECS. O recurso que limita é a memória: cabem 3 `chat-api` e 1 worker (1792 MiB), e nesse ponto a CPU reservada está em 44%. No máximo da escala (8 + 4 tasks, 5120 MiB) são necessárias 3 instâncias cheias e uma parcial, dentro do limite do ASG.

O banco também tem um orçamento: o `db.t3.micro` aceita cerca de 80 conexões. Cada task do `chat-api` abre no máximo 8 (pool de 5 mais 3 extras) e cada worker 2, o que dá 72 no máximo da escala. O padrão da biblioteca (15 por task) esgotou o banco no teste de carga (seção 10.2).

O limite acima da reserva deixa passar picos de memória. O risco aceito é o kernel matar uma task se as três da mesma instância chegarem ao limite juntas; nesse caso o ECS sobe outra.

### 5.3 Posicionamento

As tasks são posicionadas com `spread` por zona e depois `binpack` por memória. O `spread` põe as réplicas mínimas em zonas diferentes. O `binpack` enche uma instância antes de usar a próxima, o que deixa instâncias vazias, e só uma instância vazia pode ser removida (managed termination protection).

Isso apareceu nos testes. Com tasks espalhadas por 3 instâncias, a quarta ficou ociosa por mais de 1 h. Quando as tasks se concentraram em 2 instâncias, o capacity provider removeu uma das vazias.

### 5.4 Alvo de 80%

O capacity provider mantém o ASG em ⌈M ÷ 0,8⌉ instâncias, em que M é o número de instâncias com tasks. Com tasks em 3 instâncias, ele mantém 4. Essa folga custa uma `t3.small` ociosa boa parte do tempo. Em troca, sob carga o `chat-api` foi de 2 para 8 tasks em 30 s, sem esperar uma instância nova (o que leva de 3 a 5 min).

## 6. Elasticidade e mensageria

| Nível | Mecanismo | Configuração |
|---|---|---|
| Tasks do `chat-api` | Target tracking | Requisições por target (alvo de 30 por minuto) e CPU (alvo de 60%); de 2 a 8 tasks |
| Tasks do `order-worker` | Target tracking numa métrica do SQS | Mensagens visíveis na fila (alvo de 10); de 1 a 4 tasks |
| Instâncias | Capacity provider | Reserva da frota em 80%; sobe quando há tasks sem lugar e remove só instâncias vazias |

O alvo de requisições é baixo de propósito. Uma conversa real prende a task alguns segundos esperando o modelo, enquanto a carga de teste (no catálogo) é muito mais leve.

A fila usa long polling de 20 s e visibilidade de 60 s; depois de 3 entregas sem sucesso, a mensagem vai para a DLQ, que guarda mensagens por 14 dias. O worker só apaga a mensagem depois de processá-la, e a confirmação é idempotente. A reconciliação cobre o caso que a fila não alcança: o evento que nunca chegou a ser publicado.

## 7. Observabilidade e operação

### 7.1 O que está implantado

Os logs vão em JSON para o CloudWatch, com retenção de 14 dias e `request_id` em todas as linhas. Nove metric filters (namespace `Pokemart`) transformam os logs em métricas de negócio e de aplicação: pedidos criados, pedidos confirmados, faturamento confirmado em reais, latência e erros do modelo, erros da aplicação e do worker, pedidos inventados pelo modelo e eventos perdidos.

São 18 alarmes, todos avisando um tópico SNS:

| O que o enunciado pede | Alarmes |
|---|---|
| Saúde das tasks | Tasks em execução abaixo do mínimo, por serviço |
| Utilização do cluster | Reserva de CPU e de memória; reserva do capacity provider |
| Capacidade do ASG | Instâncias em serviço abaixo do mínimo |
| Respostas do load balancer | Erros 5xx, p95 do tempo de resposta, alvos doentes |
| Profundidade das filas | Mensagens visíveis, idade da mensagem mais antiga, DLQ não vazia |
| Falhas da aplicação | Erros da aplicação, do worker e do modelo; eventos perdidos |
| Banco (extra) | CPU e espaço em disco do RDS |

Um painel no CloudWatch reúne tasks, reserva do cluster, instâncias, ALB, filas, negócio, modelo, RDS e estado dos alarmes. Há 3 consultas salvas no Logs Insights: rastrear um `request_id`, listar erros recentes e medir a latência do modelo. O `docs/Runbook.md` diz, para cada alarme e nos dois ambientes, onde olhar e como mitigar.

### 7.2 Falhas diagnosticadas com essas ferramentas

No primeiro `apply` de São Paulo, a carga do catálogo falhou. O log da task mostrou `password authentication failed`, e os eventos do RDS mostraram "Reset master credentials" no mesmo segundo. A configuração de rotação da senha girava a senha imediatamente; a correção foi `rotate_immediately = false`.

Durante os testes, uma instância foi substituída sem que ninguém tivesse pedido. O histórico do ASG registrava "user request". O CloudTrail mostrou `SetInstanceProtection` e `TerminateInstanceInAutoScalingGroup` feitos pela sessão de operação às 13:08:47, e o log da demonstração confirmou que uma drenagem interrompida já tinha chegado ao fim.

<!-- nova-pagina -->

## 8. Etapa 1: Ohio, construída à mão

A etapa 1 foi construída pelo console e pela AWS CLI, sem ferramenta de infraestrutura como código. Parte da rede, o ALB e o RDS foram criados antes por um integrante, pelo console, e depois completados e corrigidos: sub-redes na segunda zona, ALB movido para as sub-redes públicas, health check em `/health/ready` e regras de security group restritas. A lista completa dos recursos está em `docs/Etapa1_Ohio.md`.

| Cenário | Resultado em Ohio |
|---|---|
| Jornada | Pedido criado pela conversa e confirmado pelo worker em segundos |
| Carga no catálogo | Cerca de 3.000 a 4.300 requisições por minuto, p95 no ALB de 0,10 a 0,13 s, 0 erros; `chat-api` de 2 para 8 tasks cerca de 5 min após o início |
| Drenagem | 3 tasks saíram da instância em cerca de 1 min; 0 erros no ALB |
| Perda de instância | 2 respostas `502` e 1 timeout em 6 s; ECS e ASG repuseram tudo |
| Failover do banco | O RDS registrou 44 s de failover; o monitor teve cerca de 22 s de erros (8 respostas `500` e 2 timeouts em 260 requisições), sem reinício em cascata e sem perda de pedidos |
| Duplicidade, DLQ, worker parado, modelo fora | Comportamento esperado; detalhes no documento da etapa |

## 9. Etapa 2: São Paulo, com Terraform

### 9.1 Organização do código

`infra/modules/` tem 8 módulos que não sabem em que região estão: `network`, `data`, `iam`, `ecr`, `alb`, `ecs_fleet`, `ecs_service` (usado pelos dois serviços) e `observability`. `infra/envs/saopaulo/` só compõe os módulos; o que muda de um ambiente para outro fica em `saopaulo.tfvars` e `backend.hcl`.

O estado fica num bucket S3 em `sa-east-1`, versionado, criptografado e privado, criado por um script do próprio repositório (`bootstrap-state.sh`), com a trava nativa do S3.

### 9.2 Dependências regionais

| Dependência | Tratamento |
|---|---|
| Zonas | `data "aws_availability_zones"`; sub-redes calculadas com `cidrsubnet()` |
| AMI | Parâmetro público do SSM da região |
| Imagem | ECR da própria região, preenchido a partir do código-fonte durante o `apply`, sem replicar de Ohio; a tag é o hash do código |
| Endpoints e ARNs | Referências entre recursos; nenhum valor digitado |
| IAM (global) | Nomes com a região, para não colidir com as roles de Ohio |
| Segredos | Senha gerada pelo RDS; chave do modelo por variável efêmera num argumento *write-only*, fora dos arquivos, do plano e do estado |
| Carga do catálogo | Task avulsa executada pelo próprio `apply`, antes de os serviços subirem |

### 9.3 Reprodutibilidade e portabilidade

Testes de 19/11/2026:

| Prova | Resultado |
|---|---|
| `terraform destroy` | 106 recursos removidos em 6 min 10 s, sem passo manual; só o bucket do estado continuou |
| `apply` do zero com `us-east-2` negado (`infra/scripts/sem_ohio.sh`, role temporária com `Deny` por `aws:RequestedRegion`) | 108 recursos criados em 18 min 57 s, sem passo manual |
| `terraform plan` após o `apply` | Sem mudanças |
| Busca no código por `us-east-2`, IDs de AMI, VPC e SG e números de conta | Nenhum resultado |
| *Drift* criado pela CLI durante uma demonstração | O `plan` apontou a diferença, e um `apply` a desfez |

No primeiro `apply`, a carga do catálogo falhava porque a política da role de execução tinha acabado de ser criada e o IAM ainda não a tinha propagado. O script da carga agora repete a task quando ela para antes de o container rodar. No ciclo de 19/11 isso aconteceu, e a 2ª tentativa passou sem intervenção.

<!-- nova-pagina -->

## 10. Resultados em São Paulo

Um monitor de disponibilidade fez 1 requisição por segundo ao catálogo durante os cenários abaixo.

| Cenário | Resultado |
|---|---|
| Jornada | Pedido `PKM-02D7550E` criado pela conversa e `CONFIRMED` via SQS |
| Mensagem repetida | Mesma conversa, `replayed: true`, 0,06 s, sem chamar o modelo |
| Evento duplicado | `order_already_processed`; pedido inalterado |
| Falha de task | O ECS repôs a task em cerca de 30 s; 0 erros |
| Drenagem de uma instância com 2 tasks | Tasks realocadas em cerca de 45 s; instância trocada pelo ASG; 0 erros em 112 requisições |
| Inclusão de instância | Com 11 tasks forçadas, o capacity provider levou o ASG de 3 para 4 instâncias |
| Remoção de instância | Com as tasks concentradas em 2 instâncias, o ASG foi de 4 para 3, removendo uma instância vazia |
| Mensagem inválida | 3 tentativas, uma por minuto, depois DLQ e alarme |
| Evento perdido | Fila esvaziada de propósito; o pedido `PKM-4E804DFE` foi confirmado pela reconciliação 5 min depois, e o alarme `OrderEventMissing` disparou |
| Modelo fora | Chat respondeu `503` com mensagem amigável; catálogo continuou em `200`; o chat voltou quando o modelo voltou |
| Carga constante (40 conexões por 5 min) | 147.010 requisições, 490 req/s, p95 de 0,17 s, 0 erros; `chat-api` de 2 para 8 tasks |

Somando esses cenários, o monitor fez 2.324 requisições sem nenhum erro.

### 10.1 Perda de uma instância e ajuste do health check

O cenário `falha-instancia` termina, sem drenagem, a instância com mais tasks. A primeira medição usou o health check original do ALB (a cada 15 s, alvo doente após 3 falhas). Em seguida o health check passou para a cada 10 s, com 2 falhas, nas duas regiões, e a medição foi repetida.

| | Health check 15 s × 3 | Health check 10 s × 2 |
|---|---|---|
| Instância derrubada | `i-0b2341cc1c68f644f`, 2 tasks, 14:28:33 | `i-0fd1495e5e4a646dd`, 4 tasks, 15:38:44 |
| Janela com erros no monitor | ~35 s (14:28:38 a 14:29:13) | ~23 s (15:38:49 a 15:39:12) |
| Requisições com erro | 11 de 73: 7 `502` e 4 timeouts de 5 s | 5 de 65: 3 `502` e 2 timeouts de 5 s |
| Substituta lançada pelo ASG | 21 s após a perda | 32 s após a perda |
| Serviços de volta ao desejado | ~76 s após a perda | ~65 s após a perda (com 8 tasks no `chat-api` e 4 workers) |
| Dados | Pedidos anteriores continuam `CONFIRMED` | Os mesmos pedidos continuam `CONFIRMED` |

A segunda medição derrubou uma instância com o dobro de tasks e ainda assim teve menos da metade dos erros. Os erros duram até o ALB parar de mandar tráfego para o alvo morto, e isso depende do health check. A detecção mais rápida tem um custo, descrito na seção 12: uma queda do banco acima de cerca de 20 s passa a marcar tasks saudáveis como doentes.

### 10.2 Carga em degraus

A carga foi aplicada no catálogo em quatro degraus (10, 40, 80 e 10 conexões simultâneas), com o `demo.sh degraus`. A tabela por minuto vem do CloudWatch (`demo.sh relatorio`). "CPU api" é a média de CPU do serviço em relação à CPU reservada (256 unidades por task); passa de 100% porque a task pode usar mais do que reservou.

| Hora | Requisições/min | p95 no ALB | 5xx | CPU api | Tasks api | Instâncias | Degrau |
|---|---|---|---|---|---|---|---|
| 14:56 | 5.297 | 0,021 s | 0 | 46% | 2 | 3 | 10 conexões |
| 14:57 | 29.230 | 0,022 s | 0 | 396% | 2 | 3 | 10 |
| 14:59 | 21.585 | 0,021 s | 0 | 286% | 2 | 3 | 10 |
| 15:01 | 29.941 | 0,187 s | 0 | 268% | 2 | 3 | 40 |
| 15:02 | 47.787 | 0,170 s | 0 | 205% | **8** | 3 | 40 |
| 15:04 | 46.479 | 0,168 s | 0 | 202% | 8 | **4** | 40 |
| 15:07 | 48.915 | 0,374 s | 102 | 194% | 8 | 4 | 80 |
| 15:09 | 48.556 | 0,374 s | 89 | 214% | 8 | 4 | 80 |
| 15:11 | 47.820 | 0,345 s | 181 | 220% | 8 | 4 | 80 |
| 15:13 | 26.059 | 0,018 s | 0 | 129% | 8 | 4 | 10 |
| 15:16 | 31.259 | 0,020 s | 0 | 132% | 8 | 4 | 10 |

Resumo de cada degrau, medido no gerador de carga:

| Degrau | Requisições | Vazão | p95 | Erros |
|---|---|---|---|---|
| 10 conexões, 4 min | 94.568 | 394 req/s | 0,05 s | 0 |
| 40 conexões, 6 min | 257.443 | 715 req/s | 0,19 s | 5 (0,002%) |
| 80 conexões, 6 min | 289.637 | 805 req/s | 0,38 s | 786 (0,27%) |
| 10 conexões, 4 min | 120.003 | 500 req/s | 0,03 s | 0 |

O que a tabela mostra:

- Com 2 tasks a CPU ficou acima de 200% desde o primeiro minuto, mas a escala só aconteceu às 15:02, 6 min depois do início: o target tracking espera 3 pontos de 1 min acima do alvo, e as métricas chegam com atraso. Depois da decisão, as 6 tasks novas subiram no mesmo minuto, porque a frota tinha folga. A instância extra entrou 2 min depois (15:04), pelo capacity provider.
- O gargalo estava no banco. No degrau de 80 conexões apareceram 786 erros, 762 deles `503`. Os logs mostraram a causa: `remaining connection slots are reserved` e `too many clients already`. Cada task abria até 15 conexões (o padrão do SQLAlchemy, 5 + 10), e 8 tasks somavam 120 contra cerca de 80 aceitas pelo `db.t3.micro`; o pico registrado no RDS foi de 95 conexões. A latência subiu de 0,17 s para 0,37 s no mesmo degrau.
- A correção: o pool passou a ser dimensionado pelo orçamento do banco: 5 + 3 conexões por task do `chat-api` (64 no máximo da escala) e 2 por task do worker (8), com espera de até 10 s por uma conexão livre e `503` se ela não vier. O teste foi repetido com 8 tasks:

| Degrau de 80 conexões, 6 min | Antes da correção | Depois |
|---|---|---|
| Vazão | 805 req/s | 906 req/s |
| p95 | 0,38 s | 0,35 s |
| Erros | 786 (0,27%), 762 deles `503` | 15 (0,005%), nenhum `503` |
| Pico de conexões no RDS | 95 | 65 |

Os 15 `502` restantes são compatíveis com uma corrida conhecida entre o ALB (que mantém conexões ociosas por 60 s) e o uvicorn (que as fecha após 5 s): o ALB às vezes reutiliza uma conexão que acabou de ser fechada. Aumentar o `--timeout-keep-alive` do uvicorn acima de 60 s resolve isso e ficou como próximo passo.

A carga de teste usa o catálogo, que é muito mais leve que uma conversa: uma requisição de catálogo responde em cerca de 20 ms, e uma mensagem de chat espera de 2 a 6 s pelo modelo. Por isso o alvo de escala por requisições é de 30 por minuto por task, e não um valor calibrado com esse teste.

### 10.3 Escala do worker pela fila

O cenário `demo.sh fila` mandou 60.000 cópias de `order.created` de um pedido que já estava confirmado (`infra/scripts/encher_fila.py`). O worker trata cada uma como entrega duplicada e não altera o banco, mas a fila acumula mensagens e a política de escala (alvo de 10 mensagens visíveis por worker) precisa reagir. O primeiro teste, com 6.000 mensagens, não bastou: um worker sozinho esvaziou a fila em cerca de 2,5 min, antes de o alarme completar 3 minutos acima do alvo.

| Hora | Mensagens na fila | Workers (rodando/desejado) | O que aconteceu |
|---|---|---|---|
| 15:36:39 | 0 → 60.000 | 1/1 | Envio em 12 s (5.181 mensagens/s) |
| 15:37:15 | 58.405 | 1/1 | Um worker processa cerca de 50 mensagens/s |
| 15:38:32 | 54.290 | 1/4 | A política de escala pede 4 workers |
| 15:39:01 | 53.015 | 4/4 | 4 workers rodando |
| 15:40:26 | 32.860 | 4/4 | Cerca de 190 mensagens/s |
| 15:42:11 | 11.805 | 4/4 | |
| 15:43:57 | 0 | 4/4 | Fila vazia, 7 min 18 s após o envio |

A reação levou cerca de 2 min entre a fila encher e a política pedir mais workers, e a vazão quase quadruplicou com 4 workers (de cerca de 50 para 190 mensagens/s). As 3 tasks novas couberam na frota existente, sem esperar instância. O pedido usado continuou `CONFIRMED` e com o mesmo valor. A perda de instância da seção 10.1 aconteceu às 15:38:44, no meio deste teste; mesmo assim os 4 workers estavam rodando às 15:39:01. A redução de volta para 1 worker acontece depois, pelo alarme de baixa do target tracking (cerca de 15 min).

<!-- nova-pagina -->

## 11. Mapeamento para a rubrica

| Critério | Onde está a evidência |
|---|---|
| 1. MVP e integração | Jornada completa com dados reais (seções 2 e 10); idempotência, duplicidade, estoque condicional, reconciliação e `503` para dependências fora do ar; `request_id` em todos os logs |
| 2. Arquitetura e topologia | 2 serviços com perfis de escala e modos de falha diferentes; caminho síncrono (ALB) e assíncrono (SQS); isolamento testado com o worker parado e o modelo fora; troca do modelo decidida pela latência medida (seção 3) |
| 3. Rede e disponibilidade | VPC própria em 2 zonas e 3 camadas, instâncias privadas, security groups que só aceitam outros security groups; disponibilidade medida na troca de task, na drenagem e na perda de instância (seção 10.1) |
| 4. ECS e capacidade | Launch Template, ASG e capacity provider; dimensionamento e posicionamento justificados com números (seção 5); ciclo de inclusão, drenagem, substituição, remoção e recuperação demonstrado |
| 5. Elasticidade e mensageria | Escala de tasks por requisições, CPU e fila, e escala de instâncias; retentativa e DLQ; métricas de negócio; análise com carga em degraus (seções 10.2 e 10.3) |
| 6. Segurança e observabilidade | 4 roles de menor privilégio; segredos gerenciados; 18 alarmes, painel, métricas de negócio, CloudTrail e runbook; falhas reais diagnosticadas com essas ferramentas (seção 7.2) |
| 7. Terraform e portabilidade | Módulos reutilizáveis, estado remoto e parâmetros por ambiente; destruição e recriação sem passo manual; prova com Ohio bloqueado (seção 9.3) |

## 12. Limitações e próximos passos

| Limitação | Efeito | Próximo passo |
|---|---|---|
| Sem HTTPS | Nome e e-mail trafegam sem criptografia até o ALB | Registrar um domínio, emitir certificado no ACM em cada região e redirecionar a porta 80 |
| Reconciliação no lugar de *transactional outbox* | Um evento perdido atrasa a confirmação em até cerca de 6 min | Gravar o evento numa tabela de saída na mesma transação do pedido |
| NAT único | Se a zona do NAT cair, as instâncias perdem a saída para ECR, SQS, CloudWatch e o modelo | Em São Paulo, `single_nat_gateway = false` |
| Health check mais rápido (seção 10.1) | Uma queda do banco acima de cerca de 20 s faz o ECS reiniciar tasks sem defeito | Usar `/health` (só o processo) no ALB, se isso pesar mais que a detecção rápida |
| Corrida de keep-alive entre ALB e uvicorn | 15 respostas `502` em 326 mil requisições no degrau de 80 conexões (seção 10.2) | Subir o `--timeout-keep-alive` do uvicorn para mais de 60 s |
| Failover do banco só ensaiado em Ohio | Sem medição em São Paulo (não exigido pelo enunciado) | `demo.sh failover-db` em São Paulo |
| Custo | São Paulo custa mais que Ohio | Destruir fora das apresentações; recriar leva cerca de 25 min no total |

## Apêndice: como reproduzir

```bash
# Etapa 2, do zero (São Paulo)
REGION=sa-east-1 infra/scripts/bootstrap-state.sh
cd infra/envs/saopaulo
terraform init -backend-config=backend.hcl -backend-config=bucket=<bucket impresso>
export TF_VAR_llm_api_key=<chave da API do modelo>
terraform apply -var-file=saopaulo.tfvars
# prova sem Ohio: ../../scripts/sem_ohio.sh terraform apply -auto-approve -var-file=saopaulo.tfvars

# conferir e demonstrar
export AWS_REGION=sa-east-1 ALB_NAME=pokemart TG_NAME=pokemart-api DB_ID=pokemart-db
infra/scripts/check_deploy.sh
infra/scripts/demo.sh             # lista os cenários
```
