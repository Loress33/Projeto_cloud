# Etapa 2: Pokémart em sa-east-1 (São Paulo), com Terraform

O mesmo ambiente da [etapa 1](Etapa1_Ohio.md), recriado do zero em São Paulo **só com Terraform**: nenhum recurso importado, nenhum passo no console e nada lido de Ohio. O código está em `infra/`.

Endereço público: **http://pokemart-5980065.sa-east-1.elb.amazonaws.com (muda a cada recriação: `terraform output url`)**

## Arquitetura

```mermaid
flowchart LR
  user([Cliente]) -->|HTTP 80| alb[ALB pokemart<br/>sub-redes públicas 1a/1b]
  subgraph vpc[VPC pokemart-vpc 10.0.0.0/16, criada pelo Terraform]
    alb --> api1[chat-api<br/>sa-east-1a]
    alb --> api2[chat-api<br/>sa-east-1b]
    subgraph ecs[Cluster ECS pokemart: ASG pokemart-general, t3.small, sub-redes de aplicação]
      api1
      api2
      worker[order-worker<br/>+ reconciliação]
    end
    api1 & api2 -->|5432| rds[(RDS PostgreSQL 18<br/>pokemart-db, Multi-AZ<br/>sub-redes de dados)]
    worker -->|5432| rds
    api1 & api2 -->|order.created| sqs[[SQS pokemart-order-events]]
    sqs --> worker
    sqs -. 3 falhas .-> dlq[[DLQ pokemart-order-events-dlq]]
    nat[NAT Gateway] 
    s3ep[Endpoint S3]
  end
  api1 & api2 -->|HTTPS via NAT| nvidia[API da NVIDIA]
  ecr[(ECR sa-east-1<br/>pokemart/chat-api:hash)] -. imagem .-> ecs
  sm[(Secrets Manager: senha do RDS<br/>SSM: chave do modelo)] -. segredos .-> ecs
  ecs -. logs .-> cw[CloudWatch<br/>logs, métricas, 18 alarmes, painel]
  cw --> sns[SNS pokemart-alarms]
  tf[[Terraform<br/>estado no S3 sa-east-1]] -. cria .-> vpc
```

O fluxo de compra é o mesmo de Ohio. A única novidade de comportamento é a **reconciliação**: se a publicação de `order.created` falhar depois de o pedido ser gravado, o `order-worker` confirma sozinho os pedidos `PENDING` com mais de 5 minutos e registra `order_event_missing` (alarme `pokemart-OrderEventMissing`).

## Estrutura

```text
infra/
├── scripts/
│   ├── bootstrap-state.sh   # cria o bucket do estado remoto na região (idempotente)
│   ├── push_image.sh        # build + push da imagem para o ECR da região
│   ├── run_seed.sh          # task avulsa que cria as tabelas e carrega o catálogo
│   ├── sem_ohio.sh          # roda um comando com us-east-2 bloqueado (prova de portabilidade)
│   ├── check_deploy.sh      # confere o ambiente (Ohio ou, com AWS_REGION=sa-east-1, São Paulo)
│   └── demo.sh              # cenários da Parte 5 nas duas regiões
├── modules/
│   ├── network/             # VPC, 3 camadas de sub-redes em N zonas, IGW, NAT, endpoint S3, SGs
│   ├── data/                # RDS (senha gerenciada pelo RDS), SQS + DLQ, chave do modelo no SSM
│   ├── iam/                 # roles da instância, de execução e de cada serviço
│   ├── ecr/                 # repositório + publicação da imagem a partir do código
│   ├── alb/                 # ALB público, target group, listener
│   ├── ecs_fleet/           # Launch Template + ASG + Capacity Provider
│   ├── ecs_service/         # log group + task definition + serviço + auto scaling (usado 2x)
│   └── observability/       # metric filters, 18 alarmes, SNS, painel, consultas, CloudTrail
└── envs/saopaulo/
    ├── main.tf              # compõe os módulos, cluster e carga do catálogo
    ├── variables.tf         # tudo que muda entre ambientes, com padrões
    ├── saopaulo.tfvars      # valores de São Paulo (sem segredos)
    ├── backend.hcl          # estado no S3 de sa-east-1, trava nativa (use_lockfile)
    ├── versions.tf
    └── outputs.tf
```

Os módulos não sabem em que região estão. Para outra região basta outro `.tfvars` e outro `backend.hcl`.

## Como criar e destruir

Requisitos: Terraform ≥ 1.11, AWS CLI com credenciais, Docker com `buildx` (a imagem é construída na máquina que roda o Terraform).

```bash
REGION=sa-east-1 infra/scripts/bootstrap-state.sh   # só na primeira vez; imprime o nome do bucket
cd infra/envs/saopaulo
terraform init -backend-config=backend.hcl -backend-config=bucket=<bucket impresso acima>

export TF_VAR_llm_api_key=<chave da API da NVIDIA>   # não vai para arquivo nem para o estado
terraform plan  -var-file=saopaulo.tfvars -out=tfplan
terraform apply tfplan
terraform output

terraform destroy -var-file=saopaulo.tfvars        # derruba tudo, inclusive imagens, logs e o bucket do CloudTrail
```

O `destroy` também pede `TF_VAR_llm_api_key` (qualquer valor serve).

Para provar que nada depende de Ohio, rode o `apply` com `us-east-2` bloqueado (exporte a chave antes):

```bash
../../scripts/sem_ohio.sh terraform apply -auto-approve -var-file=saopaulo.tfvars
```

Um único `apply` faz tudo, na ordem certa:

1. Rede, banco, fila, roles, ALB e repositório ECR.
2. **Imagem**: `terraform_data` + `push_image.sh` constrói a imagem do `chatbot/` e publica no ECR de `sa-east-1`. A tag é o hash dos arquivos que entram na imagem: mudar o código muda a tag, e o próximo `apply` publica de novo e atualiza as task definitions.
3. **Cluster e frota**: ASG de `t3.small` com Capacity Provider (managed scaling, alvo 80%).
4. **Carga do catálogo**: `run_seed.sh` roda `python -m app.seed` como task avulsa e espera ela terminar com código 0. Os serviços só são criados depois, então as réplicas não disputam a criação das tabelas.
5. **Serviços** `chat-api` e `order-worker`, com `wait_for_steady_state`: o `apply` só termina com as tasks saudáveis.
6. Observabilidade.

## Dimensionamento e posicionamento

Vale para as duas regiões (mesmos valores em Ohio).

**Capacidade de uma instância.** Cada `t3.small` registra no ECS **2048 unidades de CPU e 1913 MiB** (os 2 GiB menos o sistema e o agente).

| Task | CPU | Memória reservada / limite | Por quê |
|---|---|---|---|
| `chat-api` | 256 | 512 / 768 MiB | Passa a maior parte do tempo esperando o modelo (I/O), então usa pouca CPU. A reserva cobre o uvicorn com o pool do banco; o limite de 768 dá folga para picos sem deixar uma task vazando memória derrubar a instância |
| `order-worker` | 128 | 256 / 384 MiB | Laço simples de fila e banco |

**A memória é o recurso que limita**, não a CPU. Numa instância cabem 3 `chat-api` (1536 MiB) e 1 `order-worker` (256 MiB), somando 1792 de 1913 MiB, enquanto a CPU reservada fica em 896 de 2048 (44%). Por isso a escala das instâncias olha a reserva de memória. No máximo da escala (8 `chat-api` + 4 workers = 5120 MiB), são precisas 3 instâncias cheias e uma quarta parcial, dentro do máximo de 4 do ASG.

Os limites acima da reserva permitem picos, com um risco calculado: se as 3 `chat-api` de uma instância chegassem a 768 MiB ao mesmo tempo (2304 MiB), passariam do que a instância tem, e o kernel mataria uma task. O ECS a repõe. Em operação normal, o uso fica perto da reserva.

**Posicionamento: `spread` por zona e depois `binpack` por memória.**
- O `spread` garante que as 2 réplicas mínimas do `chat-api` fiquem em zonas diferentes: a queda de uma zona não derruba o serviço.
- Dentro de cada zona, o `binpack` enche uma instância antes de usar outra. Isso deixa instâncias **vazias**, e só instâncias vazias podem sair: o capacity provider usa *managed termination protection* e nunca remove uma instância que tenha tasks. Observado em São Paulo: com as tasks espalhadas por 3 instâncias, a quarta ficou vazia por mais de 1 h sem ser removida. Depois da drenagem, as tasks ficaram em 2 instâncias e o capacity provider removeu uma vazia (4 → 3).

**Alvo de 80% no capacity provider.** O ASG é ajustado para N = ⌈M ÷ 0,8⌉, em que M é o número de instâncias com tasks. Com tasks em 3 instâncias, ele mantém 4, ou seja, uma instância de folga.
- Vantagem medida: na carga, o `chat-api` foi de 2 para 8 tasks em 30 s, sem esperar uma instância nova subir (3 a 5 min).
- Custo: uma `t3.small` ociosa boa parte do tempo. Com alvo de 100% não haveria folga, mas cada pico de tasks esperaria uma instância nova.

## Dependências regionais e como foram tratadas

| Dependência | Como o código resolve |
|---|---|
| Região | Variável `region`; `provider "aws" { region = var.region }` |
| Zonas | `data "aws_availability_zones"`, as `az_count` primeiras |
| AMI do ECS | Parâmetro público `/aws/service/ecs/optimized-ami/amazon-linux-2023/recommended/image_id` da região |
| Imagem | ECR próprio em `sa-east-1`, preenchido a partir do código-fonte (sem replicação de Ohio) |
| Rede, SGs, ARNs, endpoints | Referências entre recursos e saídas dos módulos; nenhum ID digitado |
| Endpoint do S3 | `com.amazonaws.${var.region}.s3` |
| IAM (global) | Nomes com a região (`pokemart-sa-east-1-task-exec-role`...), sem colidir com as roles de Ohio |
| Senha do banco | `manage_master_user_password`: o RDS gera e guarda no Secrets Manager da região; a task lê `username` e `password` do segredo |
| Chave do modelo | Variável efêmera gravada num argumento write-only (`value_wo`) do SSM: não fica em arquivo, plano nem estado |
| Estado | Bucket `pokemart-tfstate-<conta>-sa-east-1`, versionado, criptografado, privado |
| Auditoria | Trilha e bucket do CloudTrail próprios da região |

## Diferenças em relação a Ohio

| Ohio (etapa 1) | São Paulo (etapa 2) | Por quê |
|---|---|---|
| VPC, ALB e RDS do colega, criados pelo console | Tudo criado pelo Terraform | Exigência da etapa 2 |
| Senha do banco em `/pokemart/db-password` | Segredo gerenciado pelo RDS no Secrets Manager | Nenhuma senha passa pelo Terraform. O RDS giraria a senha a cada 7 dias, e as tasks só leem a senha ao iniciar; a rotação ficou anual (depois de uma rotação, `aws ecs update-service --force-new-deployment` nos dois serviços) |
| Imagem com tag manual (`v1`...`v4`) | Tag = hash do código | Rastreável e sem `latest` |
| Catálogo carregado à mão | Task avulsa no próprio `apply` | Sem passo manual |
| Sub-redes com CIDR digitado | `cidrsubnet()` a partir de `vpc_cidr` | Portabilidade |

Igual a Ohio: 2 zonas, ALB público com health check em `/health/ready`, instâncias em sub-redes privadas com 1 NAT, banco em sub-redes sem internet, RDS Multi-AZ, `t3.small` de 2 a 4, `chat-api` de 2 a 8 tasks (requisições por target 30 e CPU 60%), `order-worker` de 1 a 4 (mensagens na fila 10), 9 metric filters, 18 alarmes, painel, 3 consultas salvas do Logs Insights e o modelo na API da NVIDIA.

## Verificação

### Ciclo completo, sem Ohio (19/11/2026)

| Passo | Resultado |
|---|---|
| `terraform destroy` | 106 recursos apagados em 6 min 10 s, sem erro nem passo manual. Sobrou só o bucket do estado (esperado) |
| `infra/scripts/sem_ohio.sh terraform apply ...` | Do zero, com **toda chamada a `us-east-2` negada** (role temporária com `Deny` por `aws:RequestedRegion`): 108 recursos em 18 min 57 s, sem passo manual. A role é apagada no fim |
| `terraform plan` depois do `apply` | `No changes` |
| `AWS_REGION=sa-east-1 infra/scripts/check_deploy.sh` | Tudo ✔: 3 camadas de sub-redes em 2 zonas, SGs, RDS, segredo gerenciado, imagem no ECR de `sa-east-1`, 4 roles, 2 alvos `healthy`, `chat-api` 2/2, `order-worker` 1/1, catálogo pelo ALB |
| Varredura de Ohio: `grep -rnEi "us-east-2\|ami-…\|vpc-…\|sg-…\|[0-9]{12}" infra --include=*.tf --include=*.tfvars` | Vazia |
| Drift | Um `demo.sh llm-fora/llm-volta` registra task definitions pela CLI; o `plan` seguinte aponta a diferença e um `apply` volta à revisão do código |

Durante o `apply`, a carga do catálogo falhou na 1ª tentativa com `AccessDenied` ao ler o segredo (a política da role de execução tinha acabado de ser criada e o IAM ainda não tinha propagado) e passou na 2ª, sozinha: o `run_seed.sh` repete quando a task para sem o container chegar a rodar. Também por isso a rotação da senha usa `rotate_immediately = false`: a rotação imediata trocava a senha enquanto a carga conectava.

### Demonstrações da Parte 5 em São Paulo

Monitor (`demo.sh monitor`, 1 requisição por segundo no catálogo) ligado o tempo todo: **2.324 requisições, 0 erros** em todos os cenários abaixo.

| Cenário | Resultado |
|---|---|
| `jornada` | Pedido `PKM-02D7550E` criado pela conversa e `CONFIRMED` pelo worker via SQS |
| `idempotencia` | Mesmo `message_id`: mesma conversa, `replayed: true`, 0,06 s |
| `duplicidade` | Evento reentregue: `order_already_processed`, pedido inalterado |
| `falha-task` | Task do `chat-api` parada; o ECS repôs em ~30 s; 62 requisições na janela, 0 erros |
| `drenar` | 1ª rodada: a instância escolhida estava vazia (0 tasks a mover; 353 requisições, 0 erros). Por isso o cenário agora escolhe a instância com mais tasks. 2ª rodada: as 2 tasks de `i-014e6beb3f180a6b0` saíram em ~45 s, o ASG trocou a instância e o monitor registrou 112 requisições, 0 erros |
| `carga 40 300` | 147.010 requisições em 5 min (490 req/s), p50 0,07 s, p95 0,17 s, 0 erros. O alarme de `ALBRequestCountPerTarget` disparou ao fim dos 5 min e levou o `chat-api` de 2 para 8 tasks, todas `RUNNING` em 30 s |
| `capacidade 11` | 11 tasks não cabem em 3 `t3.small`: o capacity provider subiu o ASG de 3 para 4 instâncias (alarme do managed scaling às 13:20:25) e as 11 tasks rodaram. `demo.sh normal` devolve os limites 2 a 8 |
| `dlq` | Mensagem inválida: 3 tentativas, uma por minuto, depois DLQ; alarme `pokemart-dlq-not-empty` em `ALARM` |
| `evento-perdido` | Worker parado, pedido `PKM-4E804DFE` criado, fila esvaziada (o evento se perdeu). Com o worker de volta, a reconciliação confirmou o pedido 5 min depois (`order_event_missing`) e o alarme `pokemart-OrderEventMissing` disparou |
| `llm-fora` / `llm-volta` | Chat `503` amigável, catálogo `200`; ao voltar, o chat responde |

Os cenários que derrubam recursos rodaram em seguida, com o monitor religado:

| Cenário | Resultado |
|---|---|
| Remoção (scale-in da frota) | Depois da drenagem, as 5 tasks ficaram em 2 instâncias e sobraram 2 vazias. Com alvo de 80%, o capacity provider precisa de 3 (2 ÷ 0,8 = 2,5). Às 14:27:40 o alarme de redução baixou o ASG de 4 para 3 e removeu uma instância **vazia**, passando pela drenagem gerenciada. 1.056 requisições até ali, 0 erros |
| `falha-instancia` | Instância `i-0b2341cc1c68f644f` (2 tasks) terminada **sem drenagem** às 14:28:33. O ALB levou ~35 s para tirar o alvo morto (3 health checks de 15 s): 7 respostas `502` e 4 timeouts de 5 s entre 14:28:38 e 14:29:13, 11 de 73 requisições na janela; depois, tudo `200`. O ASG lançou a substituta em 21 s, o ECS repôs a task às 14:29:14 e os dois serviços voltaram ao desejado às 14:29:49 (~76 s). Pedidos anteriores (`PKM-02D7550E`, `PKM-4E804DFE`) continuam `CONFIRMED`: nada se perdeu |

Ciclo completo de instâncias em São Paulo: **inclusão** (`capacidade`, 3 → 4), **drenagem** e **substituição** (`drenar`), **remoção** (scale-in 4 → 3) e **recuperação após perda** (`falha-instancia`).

O failover do banco (`failover-db`) não foi repetido em São Paulo: não é exigido pelo enunciado e foi ensaiado em Ohio. Para rodar:

```bash
export AWS_REGION=sa-east-1 ALB_NAME=pokemart TG_NAME=pokemart-api DB_ID=pokemart-db
getent hosts $(cd infra/envs/saopaulo && terraform output -raw db_address)   # IP antes
infra/scripts/demo.sh failover-db
getent hosts $(cd infra/envs/saopaulo && terraform output -raw db_address)   # IP depois: deve mudar de sub-rede
```

## Demonstrações

O `demo.sh` funciona nas duas regiões trocando os nomes:

```bash
export AWS_REGION=sa-east-1 ALB_NAME=pokemart TG_NAME=pokemart-api DB_ID=pokemart-db
infra/scripts/demo.sh            # lista os cenários
```

## Custo

Ligado, o ambiente cobra principalmente NAT, ALB, RDS Multi-AZ e 2 `t3.small`, e São Paulo é mais cara que Ohio. Fora das apresentações, rode `terraform destroy` e recrie com `apply` quando precisar (cerca de 19 min, quase todos do RDS Multi-AZ; o `destroy` leva 6 min).
