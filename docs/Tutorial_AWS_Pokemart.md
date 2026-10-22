# 1. Como usar este guia

Este guia leva o projeto **Pokémart TCG** (chatbot de vendas de cartas Pokémon, código em `chatbot/`) do `docker compose` local até a AWS, cumprindo a especificação *Plataforma de Comércio Conversacional na AWS*. O projeto tem **duas etapas independentes**:

| Etapa | Região | Como construir | Parte deste guia |
|---|---|---|---|
| 1. Manual | **us-east-2** (Ohio) | Console e/ou AWS CLI. **Proibido**: Terraform, CloudFormation, CDK | Parte 4 e 5 |
| 2. Automatizada | **sa-east-1** (São Paulo) | **Somente Terraform**, estado em backend remoto, ambiente novo e completo | Parte 6 |

Convenções:

- Blocos `bash` são para copiar e colar, **na ordem**. Variáveis (`$VPC_ID`, `$SG_ECS`...) são gravadas ao longo do caminho; use **o mesmo terminal** do começo ao fim, ou salve-as num arquivo `env-ohio.sh` e rode `source env-ohio.sh` para retomar.
- Depois de cada passo há uma linha **Verificar**: não siga adiante sem ver o resultado esperado.
- Nomes de recursos usam o prefixo `pokemart`. Troque se o grupo preferir outro.

!!! warning "Leia antes de começar"
    Os comandos foram escritos a partir da documentação da AWS e da leitura do código do repositório, mas **não foram executados contra uma conta real** na elaboração deste guia. Rode cada bloco, leia a saída e ajuste o que divergir (versões de engine, nomes, limites da sua conta). Os arquivos que a AWS exige além do app (o `order-worker`, o Dockerfile do servidor de LLM e o script de publicação de imagens) **já estão no repositório** e são reproduzidos nos Apêndices A, B e C.

## 1.1 Mapa: requisito da especificação → onde está atendido

| Requisito obrigatório (seção 3 do PDF) | Como o guia atende | Onde |
|---|---|---|
| Docker + ECS sobre EC2, sem Fargate | Cluster ECS com 2 Capacity Providers, ambos de ASGs de EC2 | 4.11 |
| Imagens no ECR da própria região | 2 repositórios ECR por região; Ohio e São Paulo não compartilham imagens | 4.4, 6.5 |
| ASG + Capacity Provider (mín/desejada/máx; inclusão, drenagem, substituição, remoção) | Launch Template, 2 ASGs, managed scaling, termination protection e managed draining | 4.11, 5.3 |
| Dois níveis de elasticidade (tasks e instâncias) | Application Auto Scaling nos serviços + Capacity Provider nos ASGs | 4.14, 5.2 |
| VPC própria, ≥ 2 AZs, sub-redes públicas e privadas, SGs | VPC 10.0.0.0/16, 2 AZs, 3 camadas de sub-redes, 5 security groups encadeados | 4.2, 4.3 |
| Acesso externo por ALB; ECS em sub-redes privadas | ALB público nas sub-redes públicas; instâncias EC2 só em privadas | 4.10 |
| Health checks (ECS substitui tasks, ASG substitui instâncias) | Health check do container, do target group e do ASG (EC2) | 4.10, 4.12 |
| Sem estado local; persistência em RDS/DynamoDB | RDS PostgreSQL 16 (conversas, catálogo, estoque, pedidos) | 4.7 |
| ≥ 2 serviços ECS com perfis de escala distintos | `chat-api`, `llm` e `order-worker` | 2.2 |
| Comunicação assíncrona com retry, duplicidade e DLQ | SQS + DLQ (`maxReceiveCount=3`) + consumidor idempotente | 4.8, App. A |
| Reservas e limites de CPU/memória coerentes | Tabela de dimensionamento e task definitions | 2.5, 4.12 |
| Segredos no Secrets Manager / Parameter Store | Segredo do RDS gerenciado + SecureString; injetados pelo ECS | 4.6, 4.12 |
| IAM Roles distintas (instância, execução da task, aplicação) | 1 role de instância, 1 de execução e 3 de task (uma por serviço) | 4.9 |
| Logs no CloudWatch; métricas e alarmes | Log groups, metric filters, alarmes para saúde, cluster, ASG, ALB, filas e erros | 4.13 |
| Disponibilidade na troca de task e perda de instância, sem perder dados | Spread por AZ, ≥ 2 réplicas, RDS fora do cluster; roteiro de teste | 5.4 a 5.6 |
| Terraform completo, backend remoto, parametrizado, reproduzível | Estrutura de módulos, backend S3, checklist de portabilidade | Parte 6 |

# 2. Arquitetura proposta

{{DIAGRAM}}

## 2.1 Visão em uma frase

O cliente acessa o **ALB público**; a task **chat-api** (FastAPI) conversa com o modelo de linguagem, que roda como o serviço **llm** (Ollama), chamado pelo **ALB interno**; toda ferramenta da IA lê/grava no **RDS PostgreSQL**; ao criar um pedido, o chat-api publica `order.created` no **SQS**; o **order-worker** consome a fila, confirma o pedido e, se falhar três vezes, a mensagem vai para a **DLQ**.

## 2.2 Serviços ECS e por que separar

| Serviço | Responsabilidade | Perfil de carga | Escala por | Capacity Provider |
|---|---|---|---|---|
| `chat-api` | API HTTP, interface web, laço do vendedor, ferramentas, regras de negócio | Muitas conexões, pouca CPU (espera o LLM) | Requisições por target e CPU | `general` |
| `llm` | Servidor do modelo (Ollama, API compatível com OpenAI) | Pouquíssimas requisições, cada uma ocupando a GPU por alguns segundos | Requisições por target no ALB interno | `llm` (frota própria, com GPU) |
| `order-worker` | Pós-pedido assíncrono: confirma o pedido, trata duplicidade e falhas | Fila, picos ocasionais | Profundidade da fila SQS | `general` |

Justificativa da decomposição (o enunciado pede que ela seja justificada por **carga, isolamento de falhas ou evolução independente**):

- **Carga distinta**: cada réplica do LLM ocupa uma GPU inteira, 3 vCPUs e 6 GiB de RAM; a API consome 0,5 GiB e nenhuma GPU. Misturar os dois obrigaria a escalar a API na mesma proporção do modelo e a pagar instâncias com GPU para servir HTTP.
- **Isolamento de falhas**: se o `llm` cair ou travar, catálogo, consulta de pedido e `/health` continuam servindo (o chat responde 503 e o front repete com o mesmo `message_id`, sem duplicar nada).
- **Evolução independente**: trocar de modelo (ex.: outro tamanho do Qwen ou uma GPU) é uma nova imagem do `llm`, sem tocar na API.
- O `order-worker` reaproveita a **mesma imagem** do `chat-api` com outro `command`. É um serviço separado porque escala pela fila, não por requisições, e uma falha nele nunca derruba o atendimento.

## 2.3 Decisões de arquitetura (e como defendê-las na apresentação)

| Decisão | Escolha | Por quê / custo |
|---|---|---|
| Rede | 3 camadas de sub-redes em 2 AZs: **públicas** (ALB, NAT), **privadas de aplicação** (EC2/ECS), **privadas de dados** (RDS, sem rota para a internet) | Mínima exposição. Só o ALB recebe tráfego da internet |
| Saída das sub-redes privadas | **1 NAT Gateway** + endpoint S3 gratuito | O NAT é necessário para ECR, Secrets Manager, SQS, CloudWatch e SSM. 1 NAT é mais barato; se a AZ dele cair, as instâncias perdem a saída (A+: 1 NAT por AZ, variável no Terraform) |
| Modo de rede das tasks | `bridge` com porta dinâmica (hostPort 0) e target do ALB do tipo `instance` | Não consome ENI por task, então a densidade é limitada por CPU/memória e não pelo tipo da instância. Alternativa: `awsvpc` (SG por task, mais restritivo, exige ENI trunking) |
| Estratégia de placement | `spread` por AZ, depois `binpack` por memória | Réplicas em AZs diferentes (tolera perda de AZ/instância) e instâncias bem ocupadas (menos capacidade ociosa) |
| Capacity Providers | 2: `general` (t3.medium) e `llm` (g4dn.xlarge, GPU NVIDIA T4) | Frotas com perfis diferentes; o LLM ocupa uma instância inteira e só ele paga pela GPU |
| Scale-in seguro | `managedTerminationProtection` + `managedDraining` | O ASG só remove instâncias vazias ou em drenagem; tasks são movidas antes |
| Banco | **RDS PostgreSQL 16**, sub-redes de dados, criptografado, backups de 7 dias, Multi-AZ opcional | A aplicação já usa SQLAlchemy/Postgres; transação garante estoque e pedido consistentes |
| Mensageria | **SQS padrão** + DLQ, long polling, visibilidade 60 s, 3 tentativas | Simples e barato. A duplicidade (entrega *at-least-once*) é tratada no consumidor, que é idempotente |
| Segredos | Segredo gerenciado do RDS (Secrets Manager) + SecureString no Parameter Store; o ECS injeta como variável de ambiente | Nada no código, na imagem ou no Terraform |
| Acesso às instâncias | **SSM Session Manager**, sem SSH e sem porta 22 | Sem chave, sem bastion, auditável |
| IMDS | `HttpTokens=required` e hop limit **1** | Containers em `bridge` não alcançam as credenciais da instância; só a role da task |

## 2.4 Fluxo de uma compra

1. O navegador envia `POST /api/chat` com `message` e `message_id` (único por envio) ao ALB.
2. O ALB escolhe uma task `chat-api` saudável (target group com health check em `/health/ready`).
3. O agente carrega o histórico do RDS e chama o LLM (`llm.<alb-interno>`), que pede ferramentas (`search_cards`, `calculate_quote`, `create_order`...).
4. As ferramentas executam no RDS; o `create_order` baixa o estoque com `UPDATE ... WHERE stock >= qtd` na mesma transação do pedido.
5. Após o *commit*, o `chat-api` publica `order.created` no SQS (permissão `sqs:SendMessage` só na role dessa task).
6. O `order-worker` recebe a mensagem, faz `UPDATE orders SET status='CONFIRMED' WHERE public_id=... AND status='PENDING'` (idempotente) e apaga a mensagem. Em erro, a mensagem reaparece após 60 s; na 3ª falha vai para a DLQ e dispara alarme.
7. Todos os logs (JSON, com `request_id` do `X-Amzn-Trace-Id` do ALB) vão para o CloudWatch.

## 2.5 Dimensionamento (CPU/memória × capacidade das instâncias)

Unidades do ECS: 1 vCPU = 1024 unidades. O ECS reserva da instância o valor de `memoryReservation` (limite *soft*); o `memory` é o limite *hard* (o container é morto se passar).

| Componente | Instância | Capacidade registrada | Por task: `cpu` / `memoryReservation` / `memory` | Cabem por instância |
|---|---|---|---|---|
| `chat-api` | t3.medium (2 vCPU, 4 GiB) | ≈ 2048 / ≈ 3,8 GiB | 256 / 512 MiB / 768 MiB | ≈ 7 (limitado pela memória) |
| `order-worker` | (mesma frota `general`) | | 128 / 256 MiB / 384 MiB | |
| `llm` (7B em GPU) | g4dn.xlarge (4 vCPU, 16 GiB, 1 × T4 com 16 GB) | ≈ 4096 / ≈ 15,3 GiB / 1 GPU | 3072 / 6 GiB / 12 GiB + **1 GPU** | **1** (limitado pela GPU) |

O `qwen2.5:7b` quantizado ocupa ≈ 5 GB, então cabe inteiro na memória da T4 (16 GB) e a geração roda toda na placa. A RAM da task (6 GiB) fica para o processo do Ollama e para carregar o modelo do disco.

Frotas: `general` mín 2, desejada 2, máx 4. `llm` mín 1, desejada 1, máx 2. A frota `general` com 2 instâncias suporta ≈ 14 réplicas do `chat-api`; passar disso obriga o Capacity Provider a lançar uma 3ª instância. Isso é exatamente o que será demonstrado em 5.2.

!!! note "Como a estratégia afeta a utilização do cluster (pergunta provável da banca)"
    `binpack` por memória enche uma instância antes de usar a seguinte, deixando as outras vazias e removíveis no scale-in. `spread` por AZ vem antes e garante que as réplicas fiquem em zonas diferentes. O `targetCapacity` de 80% do Capacity Provider `general` mantém ≈ 20% de folga para absorver picos e para o *rolling update* (`maximumPercent=200`) sem esperar uma instância nova. No `llm` o `targetCapacity` é 100%, porque a instância é cara e ociosidade seria desperdício.

# 3. Antes de começar

## 3.1 Conta, região e permissões

- Uma conta AWS com permissão administrativa para o grupo (IAM Identity Center ou usuário IAM com `AdministratorAccess`). Se a conta tiver restrições, como impedir criar IAM roles, avise o professor antes: o guia exige 6 roles.
- Todo o trabalho manual é em **us-east-2**. Confira a região no canto superior direito do console **toda vez** que abrir uma tela.
- Configure a CLI: `aws configure` (ou `aws configure sso`) e teste com `aws sts get-caller-identity`.

## 3.2 Cotas de serviço: peça hoje

Contas novas têm cotas baixas de vCPU. Sem aumento, o `Capacity Provider` não consegue lançar instâncias e as tasks ficam em `PROVISIONING` para sempre.

- Console → **Service Quotas** → EC2 → *Running On-Demand Standard (A, C, D, H, I, M, R, T, Z) instances*: peça **32 vCPUs** em **us-east-2 e em sa-east-1** (a etapa 2 precisa dela em São Paulo). A aprovação pode levar de minutos a dias.
- **GPU (obrigatória neste guia):** *Running On-Demand G and VT instances*. O padrão em conta nova é **0**, e sem ela o `llm` nunca sobe. Peça **8 vCPUs** nas duas regiões: cada g4dn.xlarge usa 4, e o deploy e o scale-out do `llm` sobem uma 2ª instância. Justifique no pedido ("projeto acadêmico, 1 a 2 instâncias g4dn.xlarge para inferência"). Se a cota for negada, siga o caminho em CPU (3.5).
- Elastic IPs (padrão 5) e NAT Gateways por AZ (padrão 5) normalmente bastam.

## 3.3 Orçamento

Crie um alerta em **Billing → Budgets** (por exemplo US$ 50 e US$ 100, com e-mail para o grupo todo). Este ambiente cobra por hora ligado: NAT Gateway, 2 ALBs, RDS e principalmente a instância do LLM.

## 3.4 Ferramentas na máquina local

```bash
aws --version          # AWS CLI v2
docker --version && docker buildx version
jq --version           # opcional, ajuda a ler JSON
ab -V                  # Apache Bench, para os testes de carga (pacote apache2-utils)
terraform version      # só na etapa 2 (>= 1.10)
```

!!! warning "Arquitetura da imagem"
    As instâncias são **x86_64**. Sempre construa com `--platform linux/amd64`, principalmente se alguém do grupo usar Mac com chip Apple (ARM); senão a task morre com `exec format error`.

## 3.5 Decisões que o grupo precisa tomar agora

!!! warning "1. Onde roda o modelo (a decisão mais cara do projeto)"
    O modelo é o mesmo do `docker-compose.yml`: **`qwen2.5:7b`**. O README mostra que ele segue o fluxo de venda corretamente (usa `calculate_quote`, não inventa desconto nem pedido), mas em CPU leva **2 a 6,5 minutos por mensagem**. Opções de hardware:

    | Opção | Latência esperada | Custo (us-east-2) | Observação |
    | --- | --- | --- | --- |
    | **A. GPU** (g4dn.xlarge, T4 16 GB, AMI ECS de GPU) | segundos | ≈ US$ 0,53/h | **Padrão deste guia.** O 7B cabe inteiro na GPU. Exige a cota "G and VT" (3.2) |
    | B. CPU (c6i.2xlarge, 8 vCPU, 16 GiB) | 2 a 6,5 min | ≈ US$ 0,34/h | Caminho alternativo se a cota de GPU for negada. Mesma imagem; muda só a frota e a task definition |
    | C. Provedor hospedado compatível com a API OpenAI (basta `LLM_BASE_URL`/`LLM_API_KEY`) | segundos | por uso | Perde o serviço `llm` no ECS (precisaria de outro serviço para cumprir "≥ 2 serviços"); verifique com o professor se é aceito |

    Este guia segue a **opção A**. Cada passo que muda em CPU traz um quadro **"Sem GPU"** com o ajuste: tipo de instância e AMI (4.11), `cpu` e `resourceRequirements` da task (4.12) e variáveis do Terraform (6.3). A imagem do `llm` é a mesma nos dois casos: o Ollama detecta a GPU sozinho quando o ECS a entrega ao container.

!!! warning "2. O chat é síncrono"
    Com GPU, uma mensagem leva segundos (de 2 a 3 chamadas ao modelo). Mesmo assim o guia sobe o *idle timeout* para **600 s** no ALB público e **900 s** no interno (maior que o `LLM_TIMEOUT_S=600`): a margem cobre a primeira carga do modelo na GPU e o caminho em CPU, que leva minutos. Para nota A+, considere evoluir o chat para assíncrono (responder `202` e o front consultar o resultado).

!!! note "3. Health check do ALB em `/health/ready`"
    O `/health/ready` consulta o banco. Se o RDS ficar indisponível, **todas** as tasks ficam *unhealthy* e o ECS tenta substituí-las em laço. O guia usa `/health/ready` no ALB (como o README sugere) e `/health` (apenas liveness) no health check do container. Se o grupo quiser evitar o laço, aponte o ALB para `/health` e mantenha a verificação do banco só nos alarmes. Decida e explique na banca.

!!! note "4. Evento publicado após o commit"
    Se o `SendMessage` falhar depois do *commit* do pedido, o evento se perde (limitação documentada no README). O guia aceita isso no conceito B. Para o **A**, implemente *transactional outbox*: gravar o evento numa tabela na mesma transação e um publicador reenviar até confirmar.

## 3.6 Arquivos do repositório usados só na AWS

O `docker compose` local não precisa deles, mas a AWS sim:

| Arquivo | Para quê | Reproduzido em |
|---|---|---|
| `chatbot/app/worker.py` | Consumidor do SQS (serviço `order-worker`); testado em `chatbot/tests/test_worker.py` | Apêndice A |
| `chatbot/llm/Dockerfile` | Ollama com o modelo já embutido na imagem; roda em GPU ou CPU | Apêndice B |
| `infra/scripts/push_image.sh` | Build e push da imagem para o ECR de uma região (etapa manual e Terraform) | Apêndice C |

O modelo é **embutido na imagem** do `llm` (em vez de baixado ao subir): uma task nova em outra instância sobe em minutos, sem depender de internet nem de volume. O preço é uma imagem de ≈ 6 GiB no ECR e disco de 60 GiB na instância do LLM.


# 4. Etapa 1: construção manual em Ohio (us-east-2)

Ordem de construção (cada passo só depende dos anteriores):

`VPC → Security Groups → ECR/imagens → Logs → Segredos → RDS → SQS → IAM → ALBs → Cluster/ASG/Capacity Providers → Task definitions e serviços → Alarmes → Auto scaling`

Comece o **RDS (4.7)** o quanto antes: leva de 10 a 20 minutos e você pode continuar nos outros passos enquanto ele cria.

## 4.1 Variáveis e preparação

```bash
export AWS_REGION=us-east-2
export AWS_DEFAULT_REGION=$AWS_REGION
export APP=pokemart
export CLUSTER=pokemart
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
export ECR=$ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com
export IMAGE_TAG=v1

# Duas primeiras AZs disponíveis (os nomes variam por conta; nunca escreva "us-east-2a" à mão)
AZS=($(aws ec2 describe-availability-zones --filters Name=opt-in-status,Values=opt-in-not-required --query 'AvailabilityZones[].ZoneName' --output text))
AZ1=${AZS[0]}; AZ2=${AZS[1]}
echo "$AZ1 $AZ2"
```

**Verificar:** `echo "$AZ1 $AZ2"` mostra duas zonas, por exemplo `us-east-2a us-east-2b`.

Confirme também que os tipos de instância existem nas duas AZs (em São Paulo isso importa mais):

```bash
aws ec2 describe-instance-type-offerings --location-type availability-zone \
  --filters Name=instance-type,Values=t3.medium,g4dn.xlarge \
  --query 'InstanceTypeOfferings[].[InstanceType,Location]' --output text | sort
```

A `g4dn.xlarge` precisa aparecer **nas duas AZs** escolhidas. Se faltar em uma, troque `AZ1`/`AZ2` por zonas onde ela existe antes de criar as sub-redes.

## 4.2 Rede: VPC, sub-redes, gateways e rotas

Plano de endereços (`10.0.0.0/16`):

| Camada | AZ 1 | AZ 2 | Rota padrão (0.0.0.0/0) |
|---|---|---|---|
| Pública (ALB, NAT) | 10.0.0.0/24 | 10.0.1.0/24 | Internet Gateway |
| Privada de aplicação (EC2/ECS) | 10.0.10.0/24 | 10.0.11.0/24 | NAT Gateway |
| Privada de dados (RDS) | 10.0.20.0/24 | 10.0.21.0/24 | nenhuma (isolada) |

```bash
VPC_ID=$(aws ec2 create-vpc --cidr-block 10.0.0.0/16 \
  --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=$APP-vpc}]" \
  --query Vpc.VpcId --output text)
aws ec2 modify-vpc-attribute --vpc-id $VPC_ID --enable-dns-support '{"Value":true}'
aws ec2 modify-vpc-attribute --vpc-id $VPC_ID --enable-dns-hostnames '{"Value":true}'

mksubnet() {  # cidr az nome
  aws ec2 create-subnet --vpc-id $VPC_ID --cidr-block $1 --availability-zone $2 \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=$3}]" \
    --query Subnet.SubnetId --output text
}
PUB1=$(mksubnet 10.0.0.0/24  $AZ1 $APP-public-1)
PUB2=$(mksubnet 10.0.1.0/24  $AZ2 $APP-public-2)
APP1=$(mksubnet 10.0.10.0/24 $AZ1 $APP-app-1)
APP2=$(mksubnet 10.0.11.0/24 $AZ2 $APP-app-2)
DATA1=$(mksubnet 10.0.20.0/24 $AZ1 $APP-data-1)
DATA2=$(mksubnet 10.0.21.0/24 $AZ2 $APP-data-2)

# Internet Gateway
IGW=$(aws ec2 create-internet-gateway --query InternetGateway.InternetGatewayId --output text)
aws ec2 attach-internet-gateway --internet-gateway-id $IGW --vpc-id $VPC_ID
aws ec2 create-tags --resources $IGW --tags Key=Name,Value=$APP-igw

# Tabela de rotas pública
RT_PUB=$(aws ec2 create-route-table --vpc-id $VPC_ID --query RouteTable.RouteTableId --output text)
aws ec2 create-route --route-table-id $RT_PUB --destination-cidr-block 0.0.0.0/0 --gateway-id $IGW
aws ec2 associate-route-table --route-table-id $RT_PUB --subnet-id $PUB1
aws ec2 associate-route-table --route-table-id $RT_PUB --subnet-id $PUB2
aws ec2 create-tags --resources $RT_PUB --tags Key=Name,Value=$APP-rt-public

# NAT Gateway (na sub-rede pública da AZ 1)
EIP=$(aws ec2 allocate-address --domain vpc --query AllocationId --output text)
NAT=$(aws ec2 create-nat-gateway --subnet-id $PUB1 --allocation-id $EIP \
  --tag-specifications "ResourceType=natgateway,Tags=[{Key=Name,Value=$APP-nat}]" \
  --query NatGateway.NatGatewayId --output text)
aws ec2 wait nat-gateway-available --nat-gateway-ids $NAT

# Tabela de rotas privada (aplicação) -> NAT
RT_APP=$(aws ec2 create-route-table --vpc-id $VPC_ID --query RouteTable.RouteTableId --output text)
aws ec2 create-route --route-table-id $RT_APP --destination-cidr-block 0.0.0.0/0 --nat-gateway-id $NAT
aws ec2 associate-route-table --route-table-id $RT_APP --subnet-id $APP1
aws ec2 associate-route-table --route-table-id $RT_APP --subnet-id $APP2
aws ec2 create-tags --resources $RT_APP --tags Key=Name,Value=$APP-rt-app

# Tabela de rotas de dados: sem rota para fora (só a rota local da VPC)
RT_DATA=$(aws ec2 create-route-table --vpc-id $VPC_ID --query RouteTable.RouteTableId --output text)
aws ec2 associate-route-table --route-table-id $RT_DATA --subnet-id $DATA1
aws ec2 associate-route-table --route-table-id $RT_DATA --subnet-id $DATA2
aws ec2 create-tags --resources $RT_DATA --tags Key=Name,Value=$APP-rt-data

# Endpoint gratuito do S3: as camadas das imagens do ECR vêm do S3, o que poupa tráfego no NAT
aws ec2 create-vpc-endpoint --vpc-id $VPC_ID --vpc-endpoint-type Gateway \
  --service-name com.amazonaws.$AWS_REGION.s3 --route-table-ids $RT_APP
```

**Verificar:** no console, **VPC → Resource map** do `pokemart-vpc` mostra 6 sub-redes, 3 tabelas de rotas, o IGW e o NAT. Tire um print: é evidência para a banca.

!!! note "Por que 1 NAT e não 2"
    Um NAT por AZ elimina o ponto único de falha, mas dobra o custo fixo. Aqui usamos 1 e registramos a decisão. Em São Paulo, deixe isso como variável (`single_nat_gateway`).

## 4.3 Security groups (regras em cadeia)

Nenhuma regra usa `0.0.0.0/0` exceto a entrada do ALB público. As demais referenciam **outros security groups**, não faixas de IP.

| SG | Entrada permitida | Origem |
|---|---|---|
| `pokemart-alb` | TCP 80 (e 443, se usar HTTPS) | Internet (0.0.0.0/0) |
| `pokemart-llm-alb` | TCP 80 | `pokemart-ecs` |
| `pokemart-ecs` (instâncias) | TCP 32768-65535 (portas dinâmicas) | `pokemart-alb` e `pokemart-llm-alb` |
| `pokemart-rds` | TCP 5432 | `pokemart-ecs` |

```bash
mksg() { aws ec2 create-security-group --group-name $1 --description "$2" --vpc-id $VPC_ID \
           --tag-specifications "ResourceType=security-group,Tags=[{Key=Name,Value=$1}]" \
           --query GroupId --output text; }

SG_ALB=$(mksg $APP-alb "ALB publico")
SG_LLM_ALB=$(mksg $APP-llm-alb "ALB interno do LLM")
SG_ECS=$(mksg $APP-ecs "Instancias EC2 do cluster ECS")
SG_RDS=$(mksg $APP-rds "RDS PostgreSQL")

aws ec2 authorize-security-group-ingress --group-id $SG_ALB --ip-permissions \
  "IpProtocol=tcp,FromPort=80,ToPort=80,IpRanges=[{CidrIp=0.0.0.0/0,Description=http}]" \
  "IpProtocol=tcp,FromPort=443,ToPort=443,IpRanges=[{CidrIp=0.0.0.0/0,Description=https}]"

aws ec2 authorize-security-group-ingress --group-id $SG_LLM_ALB --ip-permissions \
  "IpProtocol=tcp,FromPort=80,ToPort=80,UserIdGroupPairs=[{GroupId=$SG_ECS,Description=chat-api}]"

aws ec2 authorize-security-group-ingress --group-id $SG_ECS --ip-permissions \
  "IpProtocol=tcp,FromPort=32768,ToPort=65535,UserIdGroupPairs=[{GroupId=$SG_ALB,Description=alb-publico}]" \
  "IpProtocol=tcp,FromPort=32768,ToPort=65535,UserIdGroupPairs=[{GroupId=$SG_LLM_ALB,Description=alb-interno}]"

aws ec2 authorize-security-group-ingress --group-id $SG_RDS --ip-permissions \
  "IpProtocol=tcp,FromPort=5432,ToPort=5432,UserIdGroupPairs=[{GroupId=$SG_ECS,Description=ecs}]"
```

**Verificar:** `aws ec2 describe-security-groups --group-ids $SG_RDS --query 'SecurityGroups[0].IpPermissions'` mostra só a porta 5432 e o SG do ECS como origem.

!!! note "Endurecimento para o conceito A (opcional)"
    Remova a regra de saída padrão (`0.0.0.0/0`, todos os protocolos) do `pokemart-alb` e permita saída apenas para `pokemart-ecs` nas portas 32768-65535. Faça o mesmo no `pokemart-rds`, que não precisa iniciar conexões. Documente cada regra com `Description`.

## 4.4 ECR e imagens

Dois repositórios: `pokemart/chat-api` (usado também pelo `order-worker`, com outro `command`) e `pokemart/llm`.

A imagem da API já inclui o `chatbot/app/worker.py` (Apêndice A); a do LLM é construída pelo `chatbot/llm/Dockerfile` (Apêndice B).

```bash
for r in chat-api llm; do
  aws ecr create-repository --repository-name $APP/$r \
    --image-scanning-configuration scanOnPush=true \
    --encryption-configuration encryptionType=AES256
done

aws ecr get-login-password | docker login --username AWS --password-stdin $ECR

# API e worker (mesma imagem)
docker buildx build --platform linux/amd64 -t $ECR/$APP/chat-api:$IMAGE_TAG --push ./chatbot

# LLM (o modelo é baixado durante o build e fica dentro da imagem; a mesma imagem roda em GPU ou CPU)
docker buildx build --platform linux/amd64 -f chatbot/llm/Dockerfile \
  --build-arg LLM_MODEL=qwen2.5:7b --build-arg OLLAMA_THREADS=4 \
  -t $ECR/$APP/llm:$IMAGE_TAG --push ./chatbot/llm
```

**Verificar:**

```bash
aws ecr describe-images --repository-name $APP/chat-api --query 'imageDetails[].[imageTags[0],imageSizeInBytes]' --output text
aws ecr describe-images --repository-name $APP/llm      --query 'imageDetails[].[imageTags[0],imageSizeInBytes]' --output text
```

!!! note "Dicas"
    - A imagem do `llm` tem ≈ 6 GiB (o `qwen2.5:7b` sozinho tem ≈ 4,7 GB); subir de uma conexão doméstica pode levar muito tempo. Alternativa: lance uma EC2 pequena em **us-east-2** só para construir e enviar (é um recurso de apoio manual da etapa 1; apague depois). A rede interna da AWS é rápida.
    - Para outro modelo, mude `LLM_MODEL` e o `LLM_MODEL` do serviço (aqui o nome exposto é sempre `pokemart-llm`, criado pelo Dockerfile).
    - `OLLAMA_THREADS=4` são os vCPUs da g4dn.xlarge; só pesa nas partes que rodam em CPU. **Sem GPU**, use `OLLAMA_THREADS=8` (c6i.2xlarge).
    - **Imagens entre regiões (exigência do PDF):** São Paulo terá o **seu** ECR, preenchido por `infra/scripts/push_image.sh` (Apêndice C), que reconstrói a imagem a partir do código-fonte. Nunca aponte uma task de São Paulo para `...dkr.ecr.us-east-2...`. Ver 6.5.

## 4.5 CloudWatch Logs

```bash
for s in chat-api llm order-worker; do
  aws logs create-log-group --log-group-name /ecs/$APP/$s
  aws logs put-retention-policy --log-group-name /ecs/$APP/$s --retention-in-days 14
done
```

Os containers escrevem JSON no stdout e o driver `awslogs` envia para esses grupos. O `chat-api` já inclui `request_id`, latência e tokens por chamada ao LLM.

## 4.6 Segredos

O segredo da **senha do banco** será criado e rotacionável pelo próprio RDS (passo 4.7). Aqui guardamos a chave do LLM no Parameter Store, como `SecureString`:

```bash
aws ssm put-parameter --name /$APP/llm-api-key --type SecureString --value ollama
```

O Ollama ignora a chave, mas manter o caminho pronto permite trocar para um provedor hospedado sem alterar código nem imagem. **Nenhum valor sensível** vai para o código, para a imagem ou para arquivos Terraform.

## 4.7 Banco de dados (RDS PostgreSQL)

```bash
aws rds describe-db-engine-versions --engine postgres \
  --query 'DBEngineVersions[?starts_with(EngineVersion,`16.`)].EngineVersion' --output text
export PG_VERSION=16.x        # <- troque pela versão 16.x mais recente listada acima

aws rds create-db-subnet-group --db-subnet-group-name $APP-db-subnets \
  --db-subnet-group-description "Subnets de dados do $APP" --subnet-ids $DATA1 $DATA2

aws rds create-db-instance \
  --db-instance-identifier $APP-db \
  --engine postgres --engine-version $PG_VERSION \
  --db-instance-class db.t4g.micro \
  --allocated-storage 20 --storage-type gp3 --storage-encrypted \
  --db-name pokemart \
  --master-username pokemart --manage-master-user-password \
  --vpc-security-group-ids $SG_RDS --db-subnet-group-name $APP-db-subnets \
  --no-publicly-accessible \
  --backup-retention-period 7 \
  --multi-az
```

- `--manage-master-user-password` faz o RDS criar e guardar a senha no **Secrets Manager** (um JSON com `username` e `password`). Você nunca vê nem digita a senha.
- `--multi-az` cria uma réplica síncrona em outra AZ, com *failover* automático (demonstrável em 5.6). Custa o dobro; para economizar durante o desenvolvimento, tire a flag e depois rode `aws rds modify-db-instance --db-instance-identifier $APP-db --multi-az --apply-immediately`.
- O `rds.force_ssl` é ligado por padrão no PostgreSQL 15+; o `psycopg` já negocia SSL sozinho (`sslmode=prefer`), então nada muda no código.

```bash
aws rds wait db-instance-available --db-instance-identifier $APP-db     # 10 a 20 min

DB_HOST=$(aws rds describe-db-instances --db-instance-identifier $APP-db \
  --query 'DBInstances[0].Endpoint.Address' --output text)
SECRET_ARN=$(aws rds describe-db-instances --db-instance-identifier $APP-db \
  --query 'DBInstances[0].MasterUserSecret.SecretArn' --output text)
echo $DB_HOST; echo $SECRET_ARN
```

**Verificar:** o `DB_HOST` termina em `.rds.amazonaws.com` e o `SECRET_ARN` começa com `arn:aws:secretsmanager:us-east-2:`.

As tabelas e o catálogo serão criados por uma task avulsa em 4.12 (não pelo startup das réplicas, para evitar corrida entre tasks na primeira subida).

## 4.8 Mensageria (SQS + DLQ)

```bash
DLQ_URL=$(aws sqs create-queue --queue-name $APP-order-events-dlq \
  --attributes MessageRetentionPeriod=1209600,SqsManagedSseEnabled=true \
  --query QueueUrl --output text)
DLQ_ARN=$(aws sqs get-queue-attributes --queue-url $DLQ_URL --attribute-names QueueArn \
  --query Attributes.QueueArn --output text)

cat > queue-attrs.json <<EOF
{
  "VisibilityTimeout": "60",
  "ReceiveMessageWaitTimeSeconds": "20",
  "MessageRetentionPeriod": "345600",
  "SqsManagedSseEnabled": "true",
  "RedrivePolicy": "{\"deadLetterTargetArn\":\"$DLQ_ARN\",\"maxReceiveCount\":\"3\"}"
}
EOF
QUEUE_URL=$(aws sqs create-queue --queue-name $APP-order-events --attributes file://queue-attrs.json \
  --query QueueUrl --output text)
QUEUE_ARN=$(aws sqs get-queue-attributes --queue-url $QUEUE_URL --attribute-names QueueArn \
  --query Attributes.QueueArn --output text)
echo $QUEUE_URL
```

Como cada parâmetro responde a um requisito:

| Parâmetro | Valor | Por quê |
|---|---|---|
| `maxReceiveCount` | 3 | **Repetição**: a mensagem é entregue até 3 vezes; na 3ª falha vai para a DLQ (mensagens não processáveis) |
| `VisibilityTimeout` | 60 s | Tempo que o worker tem para processar antes de a mensagem reaparecer |
| `ReceiveMessageWaitTimeSeconds` | 20 | *Long polling*: menos chamadas vazias e menor custo |
| Retenção da DLQ | 14 dias | Tempo para investigar e reprocessar |
| Duplicidade | tratada no consumidor | O SQS padrão é *at-least-once*; o worker só confirma pedidos `PENDING` (Apêndice A) |

**Verificar:** `aws sqs get-queue-attributes --queue-url $QUEUE_URL --attribute-names RedrivePolicy` mostra a DLQ e `maxReceiveCount` 3.

!!! note "FIFO?"
    O `events.py` já suporta fila FIFO (`.fifo`), com `MessageDeduplicationId = order.created:<order_id>`. FIFO deduplica por 5 minutos na origem, mas limita a vazão e **não substitui** um consumidor idempotente. Para o MVP, fila padrão + consumidor idempotente é suficiente e mais barato.

## 4.9 IAM: seis roles, três funções distintas

| Role | Quem assume | Para quê | Permissões |
|---|---|---|---|
| `pokemart-ecs-instance-role` | **Instâncias EC2** | O agente ECS registrar a instância, puxar do ECR e enviar logs; acesso por SSM | `AmazonEC2ContainerServiceforEC2Role`, `AmazonSSMManagedInstanceCore` |
| `pokemart-task-exec-role` | **ECS (execução da task)** | Puxar a imagem, escrever logs e **ler segredos** para injetar nas variáveis | `AmazonECSTaskExecutionRolePolicy` + leitura só do segredo do RDS e de `/pokemart/*` |
| `pokemart-chat-api-task-role` | **Aplicação** `chat-api` | Publicar eventos | `sqs:SendMessage` só na fila de eventos |
| `pokemart-worker-task-role` | **Aplicação** `order-worker` | Consumir eventos | `sqs:ReceiveMessage`, `DeleteMessage`, `ChangeMessageVisibility`, `GetQueueAttributes` só na fila |
| `pokemart-llm-task-role` | **Aplicação** `llm` | Nada (não chama a AWS) | nenhuma |

```bash
cat > trust-ec2.json <<'EOF'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}
EOF
cat > trust-ecs-tasks.json <<'EOF'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ecs-tasks.amazonaws.com"},"Action":"sts:AssumeRole"}]}
EOF

# 1) Role da instância + instance profile
aws iam create-role --role-name $APP-ecs-instance-role --assume-role-policy-document file://trust-ec2.json
aws iam attach-role-policy --role-name $APP-ecs-instance-role \
  --policy-arn arn:aws:iam::aws:policy/service-role/AmazonEC2ContainerServiceforEC2Role
aws iam attach-role-policy --role-name $APP-ecs-instance-role \
  --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
aws iam create-instance-profile --instance-profile-name $APP-ecs-instance-profile
aws iam add-role-to-instance-profile --instance-profile-name $APP-ecs-instance-profile \
  --role-name $APP-ecs-instance-role

# 2) Role de execução das tasks
aws iam create-role --role-name $APP-task-exec-role --assume-role-policy-document file://trust-ecs-tasks.json
aws iam attach-role-policy --role-name $APP-task-exec-role \
  --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy
cat > exec-secrets.json <<EOF
{"Version":"2012-10-17","Statement":[
  {"Effect":"Allow","Action":"secretsmanager:GetSecretValue","Resource":"$SECRET_ARN"},
  {"Effect":"Allow","Action":["ssm:GetParameters","ssm:GetParameter"],
   "Resource":"arn:aws:ssm:$AWS_REGION:$ACCOUNT_ID:parameter/$APP/*"}
]}
EOF
aws iam put-role-policy --role-name $APP-task-exec-role --policy-name read-secrets \
  --policy-document file://exec-secrets.json

# 3) Roles das aplicações (uma por serviço)
for s in chat-api order-worker llm; do
  aws iam create-role --role-name $APP-$s-task-role --assume-role-policy-document file://trust-ecs-tasks.json
done
cat > sqs-send.json <<EOF
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":"sqs:SendMessage","Resource":"$QUEUE_ARN"}]}
EOF
cat > sqs-consume.json <<EOF
{"Version":"2012-10-17","Statement":[{"Effect":"Allow",
 "Action":["sqs:ReceiveMessage","sqs:DeleteMessage","sqs:ChangeMessageVisibility","sqs:GetQueueAttributes"],
 "Resource":"$QUEUE_ARN"}]}
EOF
aws iam put-role-policy --role-name $APP-chat-api-task-role --policy-name sqs-send --policy-document file://sqs-send.json
aws iam put-role-policy --role-name $APP-order-worker-task-role --policy-name sqs-consume --policy-document file://sqs-consume.json
```

**Verificar:** `aws iam list-roles --query "Roles[?starts_with(RoleName,'$APP-')].RoleName" --output text` lista as 5 roles (a instância, a execução e três de task); o *instance profile* é o sexto objeto.

!!! note "Se o segredo do RDS usar chave KMS própria"
    O segredo gerenciado usa a chave `aws/secretsmanager` por padrão e não exige permissão extra. Se o grupo trocar para uma CMK, adicione `kms:Decrypt` na role de execução.


## 4.10 Load balancers

Dois ALBs: o **público** (entrada dos clientes, sub-redes públicas) e o **interno** (só a `chat-api` chama o `llm`, sub-redes privadas).

```bash
# --- ALB público -> chat-api -------------------------------------------------
ALB_ARN=$(aws elbv2 create-load-balancer --name $APP-alb --type application --scheme internet-facing \
  --subnets $PUB1 $PUB2 --security-groups $SG_ALB --query 'LoadBalancers[0].LoadBalancerArn' --output text)
aws elbv2 modify-load-balancer-attributes --load-balancer-arn $ALB_ARN \
  --attributes Key=idle_timeout.timeout_seconds,Value=600

TG_API_ARN=$(aws elbv2 create-target-group --name $APP-chat-api --protocol HTTP --port 8000 \
  --vpc-id $VPC_ID --target-type instance \
  --health-check-protocol HTTP --health-check-path /health/ready \
  --health-check-interval-seconds 15 --health-check-timeout-seconds 5 \
  --healthy-threshold-count 2 --unhealthy-threshold-count 3 --matcher HttpCode=200 \
  --query 'TargetGroups[0].TargetGroupArn' --output text)
aws elbv2 modify-target-group-attributes --target-group-arn $TG_API_ARN \
  --attributes Key=deregistration_delay.timeout_seconds,Value=30

aws elbv2 create-listener --load-balancer-arn $ALB_ARN --protocol HTTP --port 80 \
  --default-actions Type=forward,TargetGroupArn=$TG_API_ARN

ALB_DNS=$(aws elbv2 describe-load-balancers --load-balancer-arns $ALB_ARN \
  --query 'LoadBalancers[0].DNSName' --output text)

# --- ALB interno -> llm ------------------------------------------------------
LLM_ALB_ARN=$(aws elbv2 create-load-balancer --name $APP-llm-alb --type application --scheme internal \
  --subnets $APP1 $APP2 --security-groups $SG_LLM_ALB --query 'LoadBalancers[0].LoadBalancerArn' --output text)
aws elbv2 modify-load-balancer-attributes --load-balancer-arn $LLM_ALB_ARN \
  --attributes Key=idle_timeout.timeout_seconds,Value=900

TG_LLM_ARN=$(aws elbv2 create-target-group --name $APP-llm --protocol HTTP --port 11434 \
  --vpc-id $VPC_ID --target-type instance \
  --health-check-path / --health-check-interval-seconds 15 --health-check-timeout-seconds 5 \
  --healthy-threshold-count 2 --unhealthy-threshold-count 3 --matcher HttpCode=200 \
  --query 'TargetGroups[0].TargetGroupArn' --output text)
aws elbv2 create-listener --load-balancer-arn $LLM_ALB_ARN --protocol HTTP --port 80 \
  --default-actions Type=forward,TargetGroupArn=$TG_LLM_ARN
LLM_ALB_DNS=$(aws elbv2 describe-load-balancers --load-balancer-arns $LLM_ALB_ARN \
  --query 'LoadBalancers[0].DNSName' --output text)
echo "público: http://$ALB_DNS   interno: http://$LLM_ALB_DNS"
```

**Verificar:** os dois ALBs aparecem como `active` em `aws elbv2 describe-load-balancers --query 'LoadBalancers[].[LoadBalancerName,State.Code]'`. Os target groups ainda estão vazios: o ECS registra as tasks sozinho.

Por que esses valores: o idle timeout de **600 s/900 s** acomoda o LLM em CPU (o padrão de 60 s cortaria quase toda conversa). O *deregistration delay* de 30 s acelera trocas de task. O health check exige 2 sucessos para entrar e 3 falhas (45 s) para sair.

!!! note "HTTPS (opcional, mas útil para a etapa 2)"
    Com um domínio no Route 53: `aws acm request-certificate --domain-name app.seudominio.com --validation-method DNS`, valide o CNAME, crie um listener `HTTPS:443` com o certificado e deixe o `HTTP:80` redirecionando. **Certificados ACM são regionais**: em São Paulo o Terraform precisa pedir um novo (`aws_acm_certificate` + validação). O PDF lista "certificados" entre as dependências que não podem ficar presas a Ohio.

## 4.11 Cluster ECS, Launch Templates, Auto Scaling Groups e Capacity Providers

Ordem: cluster → Launch Templates → ASGs → Capacity Providers → associação ao cluster.

```bash
aws ecs create-cluster --cluster-name $CLUSTER \
  --settings name=containerInsights,value=enabled

# AMIs otimizadas para ECS (Amazon Linux 2023): nunca copie um ID "ami-..." fixo, ele é diferente em cada região
AMI=$(aws ssm get-parameter \
  --name /aws/service/ecs/optimized-ami/amazon-linux-2023/recommended/image_id \
  --query Parameter.Value --output text)
# Variante de GPU: já vem com o driver NVIDIA e o nvidia-container-toolkit
AMI_GPU=$(aws ssm get-parameter \
  --name /aws/service/ecs/optimized-ami/amazon-linux-2023/gpu/recommended/image_id \
  --query Parameter.Value --output text)
echo $AMI $AMI_GPU
```

Função que cria um Launch Template (`nome tipo disco_GiB ami`):

```bash
mk_lt() {
  cat > userdata-$1.sh <<EOF
#!/bin/bash
echo "ECS_CLUSTER=$CLUSTER" >> /etc/ecs/ecs.config
echo "ECS_ENABLE_GPU_SUPPORT=true" >> /etc/ecs/ecs.config
EOF
  cat > lt-$1.json <<EOF
{
  "ImageId": "$4",
  "InstanceType": "$2",
  "IamInstanceProfile": {"Name": "$APP-ecs-instance-profile"},
  "SecurityGroupIds": ["$SG_ECS"],
  "UserData": "$(base64 -w0 userdata-$1.sh)",
  "BlockDeviceMappings": [{"DeviceName": "/dev/xvda",
    "Ebs": {"VolumeSize": $3, "VolumeType": "gp3", "Encrypted": true, "DeleteOnTermination": true}}],
  "MetadataOptions": {"HttpTokens": "required", "HttpPutResponseHopLimit": 1},
  "TagSpecifications": [{"ResourceType": "instance", "Tags": [{"Key": "Name", "Value": "$APP-$1"}]}]
}
EOF
  aws ec2 create-launch-template --launch-template-name $APP-$1 --launch-template-data file://lt-$1.json
}
mk_lt general t3.medium   30 $AMI
mk_lt llm     g4dn.xlarge 60 $AMI_GPU
```

- O **user data** diz ao agente a qual cluster se registrar e liga o suporte a GPU (`ECS_ENABLE_GPU_SUPPORT`). Numa instância sem GPU a linha não tem efeito, por isso as duas frotas usam o mesmo script.
- Com a AMI de GPU, o agente ECS registra a placa como recurso `GPU` da instância. Uma task que pede `GPU: 1` só é colocada onde houver GPU livre, e o ECS liga o container ao runtime da NVIDIA.
- `HttpTokens=required` (IMDSv2) e **hop limit 1** impedem que um container em `bridge` use as credenciais da instância; as tasks usam apenas a própria task role.
- O disco do `llm` é maior porque a imagem tem ≈ 6 GiB e o Docker mantém camadas antigas durante um deploy.

!!! note "Sem GPU"
    `mk_lt llm c6i.2xlarge 60 $AMI` (AMI comum, 8 vCPU). O resto deste passo não muda.

Função que cria um ASG (`nome mín desejada máx`) e o Capacity Provider correspondente:

```bash
mk_asg() {
  aws autoscaling create-auto-scaling-group --auto-scaling-group-name $APP-$1 \
    --launch-template "LaunchTemplateName=$APP-$1,Version=\$Latest" \
    --min-size $2 --desired-capacity $3 --max-size $4 \
    --vpc-zone-identifier "$APP1,$APP2" \
    --new-instances-protected-from-scale-in \
    --health-check-type EC2 --health-check-grace-period 180 \
    --tags "Key=Name,Value=$APP-$1,PropagateAtLaunch=true"
  aws autoscaling enable-metrics-collection --auto-scaling-group-name $APP-$1 --granularity 1Minute
}
mk_asg general 2 2 4
mk_asg llm     1 1 2

mk_cp() {   # nome asg targetCapacity
  ASG_ARN=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names $APP-$2 \
    --query 'AutoScalingGroups[0].AutoScalingGroupARN' --output text)
  aws ecs create-capacity-provider --name $APP-$1-cp --auto-scaling-group-provider \
    "autoScalingGroupArn=$ASG_ARN,managedScaling={status=ENABLED,targetCapacity=$3,minimumScalingStepSize=1,maximumScalingStepSize=2,instanceWarmupPeriod=120},managedTerminationProtection=ENABLED,managedDraining=ENABLED"
}
mk_cp general general 80
mk_cp llm     llm     100

aws ecs put-cluster-capacity-providers --cluster $CLUSTER \
  --capacity-providers $APP-general-cp $APP-llm-cp \
  --default-capacity-provider-strategy capacityProvider=$APP-general-cp,weight=1
```

O que cada opção faz (vale decorar para a apresentação):

| Opção | Efeito |
|---|---|
| `--min-size / --desired / --max-size` | Limites do ASG: mín garante HA (2 instâncias em 2 AZs); máx limita o gasto. Com *managed scaling*, quem ajusta a capacidade **desejada** é o Capacity Provider |
| `--new-instances-protected-from-scale-in` + `managedTerminationProtection=ENABLED` | O ASG não remove instâncias que ainda têm tasks. O ECS tira a proteção das instâncias vazias |
| `managedDraining=ENABLED` | Antes de uma instância ser terminada (scale-in ou *instance refresh*), o ECS a coloca em `DRAINING` e move as tasks |
| `managedScaling.targetCapacity` | % de uso da frota que o ECS tenta manter (métrica `CapacityProviderReservation`). 80 = ≈ 20% de folga; 100 = sem folga |
| `--health-check-type EC2` | O ASG substitui instâncias com falha de *status check* ou terminadas |
| `instanceWarmupPeriod` | Tempo até uma instância nova contar nas métricas |

**Verificar** (aguarde 3 a 5 minutos):

```bash
aws ecs describe-clusters --clusters $CLUSTER \
  --query 'clusters[0].[registeredContainerInstancesCount,capacityProviders]'
# esperado: 3 instâncias registradas (2 do general + 1 do llm) e os 2 capacity providers
aws ecs list-container-instances --cluster $CLUSTER
```

Se a contagem ficar em 0, veja **Troubleshooting (seção 8.3)**: as causas comuns são cota de vCPU, falta de rota para o ECS (NAT) ou nome de cluster errado no user data.

## 4.12 Task definitions e serviços

### Task definitions

As três usam `bridge`, `requiresCompatibilities: ["EC2"]` e as roles do passo 4.9. Esta é a da API (grave em `td-chat-api.json`):

```bash
cat > td-chat-api.json <<EOF
{
  "family": "$APP-chat-api",
  "requiresCompatibilities": ["EC2"],
  "networkMode": "bridge",
  "taskRoleArn": "arn:aws:iam::$ACCOUNT_ID:role/$APP-chat-api-task-role",
  "executionRoleArn": "arn:aws:iam::$ACCOUNT_ID:role/$APP-task-exec-role",
  "containerDefinitions": [{
    "name": "chat-api",
    "image": "$ECR/$APP/chat-api:$IMAGE_TAG",
    "essential": true,
    "cpu": 256,
    "memoryReservation": 512,
    "memory": 768,
    "stopTimeout": 30,
    "portMappings": [{"containerPort": 8000, "hostPort": 0, "protocol": "tcp"}],
    "environment": [
      {"name": "DB_HOST", "value": "$DB_HOST"},
      {"name": "DB_PORT", "value": "5432"},
      {"name": "DB_NAME", "value": "pokemart"},
      {"name": "LLM_BASE_URL", "value": "http://$LLM_ALB_DNS/v1"},
      {"name": "LLM_MODEL", "value": "pokemart-llm"},
      {"name": "LLM_TIMEOUT_S", "value": "600"},
      {"name": "SQS_QUEUE_URL", "value": "$QUEUE_URL"},
      {"name": "AWS_REGION", "value": "$AWS_REGION"},
      {"name": "SEED_ON_STARTUP", "value": "false"},
      {"name": "LOG_LEVEL", "value": "INFO"}
    ],
    "secrets": [
      {"name": "DB_USER", "valueFrom": "$SECRET_ARN:username::"},
      {"name": "DB_PASSWORD", "valueFrom": "$SECRET_ARN:password::"},
      {"name": "LLM_API_KEY", "valueFrom": "arn:aws:ssm:$AWS_REGION:$ACCOUNT_ID:parameter/$APP/llm-api-key"}
    ],
    "healthCheck": {
      "command": ["CMD-SHELL", "python -c \"import urllib.request; urllib.request.urlopen('http://localhost:8000/health', timeout=2)\""],
      "interval": 15, "timeout": 5, "retries": 3, "startPeriod": 30
    },
    "logConfiguration": {"logDriver": "awslogs", "options": {
      "awslogs-group": "/ecs/$APP/chat-api", "awslogs-region": "$AWS_REGION", "awslogs-stream-prefix": "ecs"}}
  }]
}
EOF
aws ecs register-task-definition --cli-input-json file://td-chat-api.json
```

Pontos que a banca costuma perguntar:

- `valueFrom: <ARN do segredo>:password::` extrai **uma chave do JSON** do segredo. O ECS lê o valor com a role de **execução** e o entrega como variável de ambiente; o `config.py` monta a URL do banco a partir de `DB_HOST/DB_USER/DB_PASSWORD`. A senha não aparece na task definition.
- `SEED_ON_STARTUP=false`: o catálogo é carregado por uma task avulsa (abaixo), não por cada réplica.
- `LLM_MODEL=pokemart-llm` é o nome criado pelo Dockerfile do Apêndice B.
- O `healthCheck` é o mesmo comando do `Dockerfile` (o ECS ignora o `HEALTHCHECK` da imagem).

A do **worker** é a mesma imagem com outro comando, sem porta e sem LLM. O health check verifica um *heartbeat* que o `worker.py` do Apêndice A atualiza a cada ciclo:

```bash
cat > td-worker.json <<EOF
{
  "family": "$APP-order-worker",
  "requiresCompatibilities": ["EC2"],
  "networkMode": "bridge",
  "taskRoleArn": "arn:aws:iam::$ACCOUNT_ID:role/$APP-order-worker-task-role",
  "executionRoleArn": "arn:aws:iam::$ACCOUNT_ID:role/$APP-task-exec-role",
  "containerDefinitions": [{
    "name": "order-worker",
    "image": "$ECR/$APP/chat-api:$IMAGE_TAG",
    "command": ["python", "-m", "app.worker"],
    "essential": true,
    "cpu": 128, "memoryReservation": 256, "memory": 384,
    "stopTimeout": 30,
    "environment": [
      {"name": "DB_HOST", "value": "$DB_HOST"},
      {"name": "DB_PORT", "value": "5432"},
      {"name": "DB_NAME", "value": "pokemart"},
      {"name": "SQS_QUEUE_URL", "value": "$QUEUE_URL"},
      {"name": "AWS_REGION", "value": "$AWS_REGION"},
      {"name": "LOG_LEVEL", "value": "INFO"}
    ],
    "secrets": [
      {"name": "DB_USER", "valueFrom": "$SECRET_ARN:username::"},
      {"name": "DB_PASSWORD", "valueFrom": "$SECRET_ARN:password::"}
    ],
    "healthCheck": {
      "command": ["CMD-SHELL", "python -c \"import os,sys,time; sys.exit(0 if time.time()-os.path.getmtime('/tmp/heartbeat')<120 else 1)\""],
      "interval": 30, "timeout": 5, "retries": 3, "startPeriod": 60
    },
    "logConfiguration": {"logDriver": "awslogs", "options": {
      "awslogs-group": "/ecs/$APP/order-worker", "awslogs-region": "$AWS_REGION", "awslogs-stream-prefix": "ecs"}}
  }]
}
EOF
aws ecs register-task-definition --cli-input-json file://td-worker.json
```

A do **LLM**: reserva **1 GPU**, 3 vCPUs e 6 GiB (uma task por `g4dn.xlarge`), limite *hard* de 12 GiB. `OLLAMA_KEEP_ALIVE=-1` mantém o modelo carregado na memória da GPU (por padrão ele é descarregado após 5 min ocioso, e a próxima mensagem paga o tempo de carga):

```bash
cat > td-llm.json <<EOF
{
  "family": "$APP-llm",
  "requiresCompatibilities": ["EC2"],
  "networkMode": "bridge",
  "taskRoleArn": "arn:aws:iam::$ACCOUNT_ID:role/$APP-llm-task-role",
  "executionRoleArn": "arn:aws:iam::$ACCOUNT_ID:role/$APP-task-exec-role",
  "containerDefinitions": [{
    "name": "llm",
    "image": "$ECR/$APP/llm:$IMAGE_TAG",
    "essential": true,
    "cpu": 3072, "memoryReservation": 6144, "memory": 12288,
    "resourceRequirements": [{"type": "GPU", "value": "1"}],
    "stopTimeout": 30,
    "portMappings": [{"containerPort": 11434, "hostPort": 0, "protocol": "tcp"}],
    "environment": [
      {"name": "OLLAMA_KEEP_ALIVE", "value": "-1"},
      {"name": "OLLAMA_NUM_PARALLEL", "value": "1"}
    ],
    "healthCheck": {
      "command": ["CMD-SHELL", "ollama list || exit 1"],
      "interval": 30, "timeout": 10, "retries": 3, "startPeriod": 60
    },
    "logConfiguration": {"logDriver": "awslogs", "options": {
      "awslogs-group": "/ecs/$APP/llm", "awslogs-region": "$AWS_REGION", "awslogs-stream-prefix": "ecs"}}
  }]
}
EOF
aws ecs register-task-definition --cli-input-json file://td-llm.json
```

!!! note "Sem GPU"
    Remova a linha `resourceRequirements` e use `"cpu": 6144` (6 dos 8 vCPUs da c6i.2xlarge). Memória igual.

### Criação das tabelas e carga do catálogo (task avulsa)

Faça **antes** de criar os serviços, para que as réplicas não disputem a criação das tabelas:

```bash
SEED_TASK=$(aws ecs run-task --cluster $CLUSTER --task-definition $APP-chat-api \
  --capacity-provider-strategy capacityProvider=$APP-general-cp,weight=1 \
  --overrides '{"containerOverrides":[{"name":"chat-api","command":["python","-m","app.seed"]}]}' \
  --query 'tasks[0].taskArn' --output text)
aws ecs wait tasks-stopped --cluster $CLUSTER --tasks $SEED_TASK
aws ecs describe-tasks --cluster $CLUSTER --tasks $SEED_TASK \
  --query 'tasks[0].containers[0].[exitCode,reason]' --output text
aws logs tail /ecs/$APP/chat-api --since 15m | grep catalog_seeded
```

**Verificar:** `exitCode` 0 e a linha `catalog_seeded` com `"inserted": <n>` no log. Se a task falhar ao conectar, revise o SG do RDS (4.3) e o `DB_HOST`.

### Serviços

```bash
# chat-api: 2 réplicas, espalhadas por AZ e depois empacotadas por memória
aws ecs create-service --cluster $CLUSTER --service-name chat-api \
  --task-definition $APP-chat-api --desired-count 2 \
  --capacity-provider-strategy capacityProvider=$APP-general-cp,weight=1 \
  --load-balancers targetGroupArn=$TG_API_ARN,containerName=chat-api,containerPort=8000 \
  --health-check-grace-period-seconds 60 \
  --deployment-configuration "maximumPercent=200,minimumHealthyPercent=100,deploymentCircuitBreaker={enable=true,rollback=true}" \
  --placement-strategy type=spread,field=attribute:ecs.availability-zone type=binpack,field=memory

# llm: 1 réplica na frota própria
aws ecs create-service --cluster $CLUSTER --service-name llm \
  --task-definition $APP-llm --desired-count 1 \
  --capacity-provider-strategy capacityProvider=$APP-llm-cp,weight=1 \
  --load-balancers targetGroupArn=$TG_LLM_ARN,containerName=llm,containerPort=11434 \
  --health-check-grace-period-seconds 120 \
  --deployment-configuration "maximumPercent=200,minimumHealthyPercent=100,deploymentCircuitBreaker={enable=true,rollback=true}"

# order-worker: sem load balancer
aws ecs create-service --cluster $CLUSTER --service-name order-worker \
  --task-definition $APP-order-worker --desired-count 1 \
  --capacity-provider-strategy capacityProvider=$APP-general-cp,weight=1 \
  --deployment-configuration "maximumPercent=200,minimumHealthyPercent=100,deploymentCircuitBreaker={enable=true,rollback=true}"

aws ecs wait services-stable --cluster $CLUSTER --services chat-api llm order-worker
```

- `deploymentCircuitBreaker` reverte sozinho um deploy cuja nova versão não fica saudável.
- `maximumPercent=200` permite subir réplicas novas antes de derrubar as antigas (*rolling* sem indisponibilidade). Para isso é preciso folga na frota: é um dos motivos do `targetCapacity=80`.
- Quando o `llm` faz deploy, o Capacity Provider `llm` sobe temporariamente uma 2ª instância (cada instância tem 1 GPU, logo comporta 1 task). É esperado, custa alguns minutos de uma `g4dn.xlarge` e é o motivo de pedir cota de 8 vCPUs de GPU.

**Verificar:**

```bash
aws ecs describe-services --cluster $CLUSTER --services chat-api llm order-worker \
  --query 'services[].[serviceName,runningCount,desiredCount]' --output text
aws elbv2 describe-target-health --target-group-arn $TG_API_ARN \
  --query 'TargetHealthDescriptions[].[Target.Id,Target.Port,TargetHealth.State]' --output text
curl -s http://$ALB_DNS/health/ready
curl -s "http://$ALB_DNS/api/cards?q=charizard" | head -c 400

# cada serviço deve ter ido só para a sua frota: 1 task (llm) na instância g4dn e chat-api + worker nas t3
for ci in $(aws ecs list-container-instances --cluster $CLUSTER --query 'containerInstanceArns[]' --output text); do
  aws ecs describe-container-instances --cluster $CLUSTER --container-instances $ci \
    --query 'containerInstances[0].[ec2InstanceId,runningTasksCount]' --output text
done

# o Ollama precisa ter encontrado a GPU: procure a linha "inference compute" com library=cuda e "Tesla T4"
aws logs tail /ecs/$APP/llm --since 30m | grep -i "inference compute"
```

Esperado: `2 2`, `1 1`, `1 1`; dois targets `healthy` em portas dinâmicas (32768+); `{"status":"ready"}`; cartas em JSON; o log do `llm` mostrando `library=cuda`. Se ele mostrar `library=cpu`, o modelo está rodando na CPU: veja a seção 8.3. Abra `http://$ALB_DNS` no navegador e converse com o Ash (a primeira resposta demora alguns segundos a mais: o modelo está sendo carregado na GPU).

## 4.13 Observabilidade: logs, métricas e alarmes

### Logs e métricas derivadas dos logs

Os logs já são JSON. *Metric filters* transformam eventos em métricas, inclusive de **negócio**:

```bash
LG_API=/ecs/$APP/chat-api; LG_WORKER=/ecs/$APP/order-worker
mf() {  # log-group nome padrão metricName valor
  aws logs put-metric-filter --log-group-name $1 --filter-name $2 --filter-pattern "$3" \
    --metric-transformations metricName=$4,metricNamespace=Pokemart,metricValue="$5"
}
mf $LG_API app-errors '{ $.level = "ERROR" }' AppErrors 1
mf $LG_API llm-errors '{ $.msg = "llm_error" }' LLMErrors 1
mf $LG_API llm-latency '{ $.msg = "llm_call" }' LLMLatencyMs '$.latency_ms'
mf $LG_API invented-orders '{ $.msg = "agent_invented_order_id" }' AgentInventedOrderId 1
mf $LG_API orders-created '{ ($.msg = "event_published") && ($.event_type = "order.created") }' OrdersCreated 1
mf $LG_WORKER orders-confirmed '{ $.msg = "order_confirmed" }' OrdersConfirmed 1
mf $LG_WORKER revenue-confirmed '{ $.msg = "order_confirmed" }' RevenueConfirmedBRL '$.total_brl'
```

Consulta de correlação no **CloudWatch Logs Insights** (grupo `/ecs/pokemart/chat-api`), para diagnosticar uma conversa lenta ou falha pelo `request_id`:

```text
fields @timestamp, level, msg, request_id, tool, latency_ms, status, duration_ms
| filter request_id like /Root=1-/
| sort @timestamp asc
| limit 200
```

### Alarmes

```bash
SNS_ARN=$(aws sns create-topic --name $APP-alarms --query TopicArn --output text)
aws sns subscribe --topic-arn $SNS_ARN --protocol email --notification-endpoint SEU_EMAIL@exemplo.com
# confirme o e-mail recebido, senão nenhum alarme chega

ALB_DIM=${ALB_ARN#*:loadbalancer/}          # app/pokemart-alb/xxxx
TG_DIM=${TG_API_ARN##*:}                    # targetgroup/pokemart-chat-api/xxxx

alarm() {  # nome namespace métrica estatística operador limite "dimensões"
  aws cloudwatch put-metric-alarm --alarm-name "$APP-$1" --namespace "$2" --metric-name "$3" \
    --statistic "$4" --comparison-operator "$5" --threshold "$6" --dimensions $7 \
    --period 60 --evaluation-periods 3 --datapoints-to-alarm 2 \
    --treat-missing-data notBreaching --alarm-actions $SNS_ARN --ok-actions $SNS_ARN
}
alarm alb-5xx AWS/ApplicationELB HTTPCode_Target_5XX_Count Sum GreaterThanOrEqualToThreshold 5 \
  "Name=LoadBalancer,Value=$ALB_DIM"
alarm alb-unhealthy AWS/ApplicationELB UnHealthyHostCount Maximum GreaterThanOrEqualToThreshold 1 \
  "Name=LoadBalancer,Value=$ALB_DIM Name=TargetGroup,Value=$TG_DIM"
alarm api-running-tasks ECS/ContainerInsights RunningTaskCount Minimum LessThanThreshold 2 \
  "Name=ClusterName,Value=$CLUSTER Name=ServiceName,Value=chat-api"
alarm cluster-mem AWS/ECS MemoryReservation Average GreaterThanThreshold 85 \
  "Name=ClusterName,Value=$CLUSTER"
alarm cluster-cpu AWS/ECS CPUReservation Average GreaterThanThreshold 85 \
  "Name=ClusterName,Value=$CLUSTER"
alarm asg-general-insvc AWS/AutoScaling GroupInServiceInstances Minimum LessThanThreshold 2 \
  "Name=AutoScalingGroupName,Value=$APP-general"
alarm cp-general-full AWS/ECS/ManagedScaling CapacityProviderReservation Average GreaterThanThreshold 100 \
  "Name=ClusterName,Value=$CLUSTER Name=CapacityProviderName,Value=$APP-general-cp"
alarm rds-cpu AWS/RDS CPUUtilization Average GreaterThanThreshold 80 \
  "Name=DBInstanceIdentifier,Value=$APP-db"
alarm rds-storage AWS/RDS FreeStorageSpace Minimum LessThanThreshold 2147483648 \
  "Name=DBInstanceIdentifier,Value=$APP-db"
alarm sqs-depth AWS/SQS ApproximateNumberOfMessagesVisible Maximum GreaterThanThreshold 50 \
  "Name=QueueName,Value=$APP-order-events"
alarm sqs-age AWS/SQS ApproximateAgeOfOldestMessage Maximum GreaterThanThreshold 300 \
  "Name=QueueName,Value=$APP-order-events"
alarm dlq-not-empty AWS/SQS ApproximateNumberOfMessagesVisible Maximum GreaterThanOrEqualToThreshold 1 \
  "Name=QueueName,Value=$APP-order-events-dlq"
```

Os alarmes das métricas derivadas dos logs (sem dimensões) e o de latência em percentil ficam fora da função:

```bash
for m in AppErrors LLMErrors; do
  aws cloudwatch put-metric-alarm --alarm-name $APP-$m --namespace Pokemart --metric-name $m \
    --statistic Sum --period 300 --evaluation-periods 1 \
    --comparison-operator GreaterThanOrEqualToThreshold --threshold 5 \
    --treat-missing-data notBreaching --alarm-actions $SNS_ARN
done

aws cloudwatch put-metric-alarm --alarm-name $APP-alb-latency-p95 \
  --namespace AWS/ApplicationELB --metric-name TargetResponseTime --extended-statistic p95 \
  --dimensions Name=LoadBalancer,Value=$ALB_DIM --period 300 --evaluation-periods 2 \
  --comparison-operator GreaterThanThreshold --threshold 60 \
  --treat-missing-data notBreaching --alarm-actions $SNS_ARN
```

(60 s, e não 1 s: mesmo em GPU, uma mensagem faz 2 ou 3 chamadas ao modelo. Ajuste ao que **você medir**. **Sem GPU**, use 400 s, porque a resposta normal já leva minutos.)

| Alarme | Cobre o requisito |
|---|---|
| `alb-5xx`, `alb-unhealthy`, `alb-latency-p95` | respostas do load balancer |
| `api-running-tasks` | saúde das tasks |
| `cluster-mem`, `cluster-cpu` | utilização do cluster |
| `asg-general-insvc`, `cp-general-full` | capacidade do Auto Scaling Group |
| `sqs-depth`, `sqs-age`, `dlq-not-empty` | profundidade de filas |
| `app-errors` (e `LLMErrors`) | falhas da aplicação |
| `rds-*` | dependência de dados |

**Painel:** em **CloudWatch → Dashboards**, crie `pokemart` com widgets de: `RunningTaskCount` por serviço, `CPUReservation`/`MemoryReservation`, `GroupInServiceInstances` dos dois ASGs, `RequestCount`/`TargetResponseTime`/`HTTPCode_Target_5XX_Count` do ALB, `ApproximateNumberOfMessagesVisible` das duas filas e as métricas de negócio `OrdersCreated`, `OrdersConfirmed`, `RevenueConfirmedBRL` e `LLMLatencyMs`. Esse painel é a base da demonstração.

## 4.14 Auto scaling das tasks (nível 1 de elasticidade)

```bash
ALB_LABEL="${ALB_ARN#*:loadbalancer/}/${TG_API_ARN##*:}"
LLM_LABEL="${LLM_ALB_ARN#*:loadbalancer/}/${TG_LLM_ARN##*:}"
asg_target() {  # serviço mín máx
  aws application-autoscaling register-scalable-target --service-namespace ecs \
    --resource-id service/$CLUSTER/$1 --scalable-dimension ecs:service:DesiredCount \
    --min-capacity $2 --max-capacity $3
}
asg_policy() {  # serviço nome arquivo
  aws application-autoscaling put-scaling-policy --service-namespace ecs \
    --resource-id service/$CLUSTER/$1 --scalable-dimension ecs:service:DesiredCount \
    --policy-name $2 --policy-type TargetTrackingScaling \
    --target-tracking-scaling-policy-configuration file://$3
}

# chat-api: por requisições por target e por CPU
cat > tt-api-req.json <<EOF
{"TargetValue": 30, "ScaleOutCooldown": 60, "ScaleInCooldown": 300,
 "PredefinedMetricSpecification": {"PredefinedMetricType": "ALBRequestCountPerTarget", "ResourceLabel": "$ALB_LABEL"}}
EOF
cat > tt-api-cpu.json <<EOF
{"TargetValue": 60, "ScaleOutCooldown": 60, "ScaleInCooldown": 300,
 "PredefinedMetricSpecification": {"PredefinedMetricType": "ECSServiceAverageCPUUtilization"}}
EOF
asg_target chat-api 2 8
asg_policy chat-api api-requests tt-api-req.json
asg_policy chat-api api-cpu tt-api-cpu.json

# llm: 1 a 2 réplicas, por requisições por target no ALB interno
cat > tt-llm-req.json <<EOF
{"TargetValue": 4, "ScaleOutCooldown": 120, "ScaleInCooldown": 600,
 "PredefinedMetricSpecification": {"PredefinedMetricType": "ALBRequestCountPerTarget", "ResourceLabel": "$LLM_LABEL"}}
EOF
asg_target llm 1 2
asg_policy llm llm-requests tt-llm-req.json

# order-worker: pela profundidade da fila
cat > tt-worker-queue.json <<EOF
{"TargetValue": 10, "ScaleOutCooldown": 60, "ScaleInCooldown": 300,
 "CustomizedMetricSpecification": {"MetricName": "ApproximateNumberOfMessagesVisible", "Namespace": "AWS/SQS",
   "Dimensions": [{"Name": "QueueName", "Value": "$APP-order-events"}], "Statistic": "Average"}}
EOF
asg_target order-worker 1 4
asg_policy order-worker worker-queue tt-worker-queue.json
```

**Verificar:** `aws application-autoscaling describe-scaling-policies --service-namespace ecs --query 'ScalingPolicies[].[ResourceId,PolicyName]' --output text` lista as 4 políticas.

Por que cada métrica:

- **chat-api**: a API passa quase todo o tempo esperando o LLM, então a CPU sozinha quase não sobe; o número de requisições por target reage melhor. Mantemos as duas (o scale-out acontece se *qualquer* uma estourar; o scale-in só se *todas* permitirem).
- **llm**: com `OLLAMA_NUM_PARALLEL=1` cada réplica atende uma requisição por vez; 4 requisições por minuto por réplica já indica fila. Em GPU dá para subir o alvo (meça o tempo por chamada e calcule quantas cabem em um minuto); em CPU, mantenha 4.
- **order-worker**: a profundidade da fila é a medida direta do trabalho pendente. Para o conceito **A+**, troque por uma *backlog-per-task* (mensagens visíveis ÷ tasks em execução) via *metric math* e apresente a análise quantitativa da estabilidade.

O **nível 2** (instâncias) já está pronto: quando as tasks pedem mais CPU/memória do que a frota tem, o `CapacityProviderReservation` passa de 100% e o Capacity Provider aumenta o ASG; quando sobra capacidade, ele diminui, com proteção e drenagem. A demonstração está na seção 5.2.


# 5. Validação e roteiro de demonstração (Ohio)

Ao final da etapa 1 o PDF exige: aplicação funcionando, diagrama, relação dos recursos, **escalabilidade e recuperação de falhas**. Esta parte é o roteiro de teste e de apresentação. Em todos os testes, mantenha **dois terminais**: um executando comandos e outro com o monitor de disponibilidade:

```bash
# terminal "monitor": 1 requisição por segundo; mostra código HTTP e tempo
while true; do printf "%s  " "$(date +%T)"; \
  curl -s -o /dev/null -m 5 -w "%{http_code}  %{time_total}s\n" "http://$ALB_DNS/api/cards?limit=1"; sleep 1; done
```

Use `/api/cards` (catálogo) como sonda: ela passa por ALB → chat-api → RDS **sem depender do LLM**, então mede a disponibilidade da plataforma mesmo com o modelo lento.

## 5.1 Jornada completa: conversa → persistência

**Passo 1.** Abra `http://$ALB_DNS`, peça cartas do Charizard, peça um orçamento e confirme um pedido informando nome e e-mail. Com GPU cada resposta leva segundos; a primeira demora um pouco mais (carga do modelo).

**Passo 2.** Anote o número do pedido (`PKM-XXXXXXXX`) e confirme no banco, pela API:

```bash
ORDER=PKM-XXXXXXXX
curl -s http://$ALB_DNS/api/orders/$ORDER | jq '{order_id,status,total_brl}'
```

**Passo 3.** O pedido nasce `PENDING`; segundos depois o worker o confirma. Veja os dois lados:

```bash
aws logs tail /ecs/$APP/chat-api     --since 10m | grep -E 'tool_executed|event_published'
aws logs tail /ecs/$APP/order-worker --since 10m | grep -E 'order_confirmed|order_already_processed'
curl -s http://$ALB_DNS/api/orders/$ORDER | jq .status      # agora "CONFIRMED"
```

**Passo 4. Idempotência no envio (retry do cliente/ALB).** Repita uma mensagem com o **mesmo** `message_id`; a resposta volta na hora com `"replayed": true`, sem chamar o LLM de novo e sem duplicar nada:

```bash
curl -s -X POST http://$ALB_DNS/api/chat -H 'content-type: application/json' \
  -d '{"message":"oi","message_id":"demo-1"}' | jq '{conversation_id,replayed}'
# rode o MESMO comando de novo: replayed = true, instantâneo
```

## 5.2 Elasticidade em dois níveis

### Nível 1: tasks (Application Auto Scaling)

```bash
ab -n 4000 -c 40 "http://$ALB_DNS/api/cards?limit=5"       # carga no catálogo (sem LLM)

watch -n 10 "aws ecs describe-services --cluster $CLUSTER --services chat-api \
  --query 'services[0].[runningCount,desiredCount,pendingCount]' --output text"
aws application-autoscaling describe-scaling-activities --service-namespace ecs \
  --resource-id service/$CLUSTER/chat-api --max-items 5
```

Esperado: após 2 a 4 minutos (o alarme de scale-out exige 3 pontos de 1 minuto), `desiredCount` sobe de 2 para 3 ou mais. Terminada a carga, o scale-in leva ≈ 15 minutos (cooldown de 300 s). Mostre o painel do CloudWatch com `RequestCountPerTarget` e `RunningTaskCount`.

### Nível 2: instâncias EC2 (Capacity Provider)

Faça o cluster **precisar** de mais capacidade que a frota tem. Elevar o mínimo de tasks é a forma mais limpa:

```bash
aws application-autoscaling register-scalable-target --service-namespace ecs \
  --resource-id service/$CLUSTER/chat-api --scalable-dimension ecs:service:DesiredCount \
  --min-capacity 20 --max-capacity 24

watch -n 15 "aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names $APP-general \
  --query 'AutoScalingGroups[0].[DesiredCapacity,length(Instances)]' --output text; \
  aws ecs describe-services --cluster $CLUSTER --services chat-api \
  --query 'services[0].[runningCount,pendingCount]' --output text"
```

20 tasks × 512 MiB = 10 GiB, mais que as 2 instâncias (≈ 7,6 GiB). Sequência esperada, que deve aparecer no painel:

1. Há tasks em `PROVISIONING`/`PENDING` (sem lugar na frota).
2. `CapacityProviderReservation` passa de 100%.
3. O ASG `general` sobe `DesiredCapacity` de 2 para 3 (e 4, por causa do `targetCapacity=80`).
4. As instâncias novas se registram no cluster e as tasks pendentes passam a `RUNNING`.

Volte ao normal: `--min-capacity 2 --max-capacity 8`. Em ≈ 15 minutos as instâncias ociosas saem do ASG (scale-in): o ECS remove a proteção só das instâncias **vazias**.

!!! note "Escale também o LLM"
    `aws ecs update-service --cluster $CLUSTER --service llm --desired-count 2`: a 2ª task não cabe na única instância do `llm` (cada uma reserva a única GPU da máquina), o Capacity Provider `llm` sobe uma 2ª `g4dn.xlarge` e a task entra. É a demonstração mais clara da separação de perfis, porém custa instância extra: volte a `--desired-count 1` ao terminar.

## 5.3 Ciclo de vida de uma instância: inclusão, utilização, drenagem, substituição e remoção

| Fase | O que mostrar | Como |
|---|---|---|
| **Inclusão** | Instância nova entra no ASG e se registra | Teste 5.2 (nível 2); `aws ecs list-container-instances --cluster $CLUSTER` |
| **Utilização** | Quais tasks rodam em cada instância e quanto sobra | `aws ecs describe-container-instances --cluster $CLUSTER --container-instances <arn> --query 'containerInstances[0].[runningTasksCount,remainingResources]'` |
| **Drenagem** | As tasks saem da instância antes dela morrer, sem erro para o cliente | Abaixo |
| **Substituição** | O ASG lança uma instância nova para voltar ao tamanho desejado | Abaixo |
| **Remoção** | Scale-in remove só instâncias vazias | Voltar a carga ao normal (5.2) |

```bash
# 1) escolha uma instância do cluster general e descubra o id EC2
CI=$(aws ecs list-container-instances --cluster $CLUSTER --query 'containerInstanceArns[0]' --output text)
IID=$(aws ecs describe-container-instances --cluster $CLUSTER --container-instances $CI \
  --query 'containerInstances[0].ec2InstanceId' --output text)

# 2) DRENAGEM: o ECS para de agendar tasks nela e move as existentes (respeitando minimumHealthyPercent=100)
aws ecs update-container-instances-state --cluster $CLUSTER --container-instances $CI --status DRAINING
watch -n 5 "aws ecs describe-container-instances --cluster $CLUSTER --container-instances $CI \
  --query 'containerInstances[0].[status,runningTasksCount]' --output text"
# O monitor (terminal 2) continua em 200 durante toda a drenagem.

# 3) SUBSTITUIÇÃO: com a instância vazia, remova a proteção e termine-a pelo ASG
aws autoscaling set-instance-protection --auto-scaling-group-name $APP-general \
  --instance-ids $IID --no-protected-from-scale-in
aws autoscaling terminate-instance-in-auto-scaling-group --instance-id $IID --no-should-decrement-desired-capacity
# o ASG volta ao tamanho desejado lançando uma instância nova (3 a 5 min)
```

As tasks existentes **não** se redistribuem sozinhas quando a instância nova chega. Para rebalancear: `aws ecs update-service --cluster $CLUSTER --service chat-api --force-new-deployment`.

## 5.4 Falha de uma task

```bash
TASK=$(aws ecs list-tasks --cluster $CLUSTER --service-name chat-api --query 'taskArns[0]' --output text)
aws ecs stop-task --cluster $CLUSTER --task $TASK --reason "teste de falha"

aws ecs describe-services --cluster $CLUSTER --services chat-api --query 'services[0].events[:6].message' --output text
```

Esperado: a outra réplica (em AZ diferente, graças ao `spread`) continua atendendo; o ECS inicia uma substituta; `RunningTaskCount` volta a 2. O monitor pode registrar poucos erros se uma requisição estava em voo na task parada.

## 5.5 Perda de uma instância EC2 (sem perder dados)

```bash
IID=$(aws ec2 describe-instances --filters Name=tag:Name,Values=$APP-general Name=instance-state-name,Values=running \
  --query 'Reservations[0].Instances[0].InstanceId' --output text)
aws ec2 terminate-instances --instance-ids $IID      # derrubada abrupta, sem drenagem
```

Linha do tempo esperada:

| Quando | O que acontece |
|---|---|
| 0 s | A instância some. As tasks dela morrem |
| até ≈ 45 s | O ALB ainda envia parte do tráfego ao target morto até contar 3 falhas de health check (3 × 15 s): **é normal ver alguns `502/503` no monitor** |
| ≈ 1 min | O target sai da rotação; a réplica da outra AZ segura 100% do tráfego |
| ≈ 1 a 2 min | O ECS agenda tasks substitutas na instância restante (há folga: `targetCapacity=80`) |
| ≈ 3 a 5 min | O ASG detecta a instância terminada e lança outra; a frota volta a 2; `GroupInServiceInstances` retorna a 2 |

Depois confira que **nenhum dado se perdeu**: `curl http://$ALB_DNS/api/orders/$ORDER` ainda devolve o pedido (o estado está no RDS, não na instância).

!!! note "Reduzir o tempo de detecção"
    Para encurtar a janela de erros, baixe o intervalo do health check para 10 s e o limiar de falhas para 2 (`modify-target-group --health-check-interval-seconds 10 --unhealthy-threshold-count 2`), e use `deregistration_delay` curto. Justifique o equilíbrio entre detecção rápida e falsos positivos.

## 5.6 Persistência e queda do banco

Com Multi-AZ, force um *failover* e veja a aplicação se recuperar sozinha (o `pool_pre_ping` descarta conexões mortas):

```bash
aws rds reboot-db-instance --db-instance-identifier $APP-db --force-failover
# em 60 a 120 s o endpoint aponta para a réplica; durante o failover /health/ready responde 503
curl -s http://$ALB_DNS/api/orders/$ORDER | jq .status      # os dados continuam lá
```

!!! warning "Efeito colateral a explicar"
    Durante o failover o `/health/ready` falha em todas as tasks e o ALB marca os targets como `unhealthy`; se o health check do ECS/ALB derrubar as tasks, haverá reinício em cascata. É a decisão 3 de 3.5: documente se manteve `/health/ready` ou trocou para `/health`.

## 5.7 Mensageria: retry, duplicidade e DLQ

```bash
# Duplicidade: mesmo evento entregue duas vezes (at-least-once). O pedido já está CONFIRMED.
MSG='{"type":"order.created","data":{"order_id":"'$ORDER'","total_brl":1}}'
aws sqs send-message --queue-url $QUEUE_URL --message-body "$MSG"
aws logs tail /ecs/$APP/order-worker --since 2m | grep order_already_processed

# Mensagem não processável: vai ao DLQ depois de 3 tentativas (≈ 3 min, visibilidade de 60 s)
aws sqs send-message --queue-url $QUEUE_URL --message-body 'isto-nao-e-json'
aws logs tail /ecs/$APP/order-worker --since 5m | grep worker_message_failed
aws sqs get-queue-attributes --queue-url $DLQ_URL --attribute-names ApproximateNumberOfMessages
# o alarme pokemart-dlq-not-empty dispara; depois do conserto, devolva as mensagens à fila:
aws sqs start-message-move-task --source-arn $DLQ_ARN
```

Teste de **falha parcial** (A): `aws ecs update-service --cluster $CLUSTER --service order-worker --desired-count 0`, crie 2 pedidos pelo chat, veja os dois eventos acumularem na fila (`sqs-depth`) e os pedidos continuarem `PENDING` **sem perda e sem pedido duplicado**; suba o worker de volta e a fila esvazia.

Teste de **dependência indisponível** (A): `--service llm --desired-count 0`. O chat devolve 503 amigável (o front repete com o mesmo `message_id`), mas catálogo, consulta de pedido e health checks seguem normais, e nenhuma transação inconsistente é criada.

## 5.8 Carga e evidências quantitativas (A+)

Para o conceito A+ o PDF pede "análise quantitativa da estabilidade sob variações de carga". Monte uma tabela com o que o painel registrar:

| Cenário | Concorrência | Tasks (antes → depois) | Instâncias | p95 | Erros 5xx | Tempo até escalar |
|---|---|---|---|---|---|---|
| Base | 5 | 2 → 2 | 2 | _medir_ | 0 | n/a |
| Rampa | 40 | 2 → _n_ | 2 → _m_ | _medir_ | _medir_ | _medir_ |
| Falha de instância | 40 | _n_ → _n_ | _m_ → _m−1_ → _m_ | _medir_ | _medir_ | _medir_ |

Tire prints dos gráficos para a apresentação (Container Insights, ASG, ALB, SQS).

## 5.9 Roteiro sugerido para a apresentação (≈ 20 minutos)

| Min | Bloco | O que mostrar |
|---|---|---|
| 0–3 | Arquitetura | Diagrama, tabela de serviços, decisões de rede/segurança |
| 3–6 | MVP | Conversa completa → pedido `PENDING` → `CONFIRMED` (RDS + SQS + worker) |
| 6–9 | Elasticidade | Carga no catálogo: tasks sobem; depois instâncias (nível 2) |
| 9–12 | Ciclo da instância | Drenagem → substituição → remoção |
| 12–15 | Falhas | `stop-task`; terminar instância; sem perda de dados |
| 15–17 | Mensageria | Duplicidade ignorada; mensagem inválida na DLQ + alarme |
| 17–19 | Observabilidade e segurança | Painel, métricas de negócio, roles separadas, segredos no ECS |
| 19–20 | Etapa 2 | `terraform apply` em São Paulo (ver Parte 6) |


# 6. Etapa 2: o mesmo ambiente com Terraform em São Paulo (sa-east-1)

Regra de ouro do PDF: o código deve **criar um ambiente novo e completo** em `sa-east-1`. Não vale importar recursos, copiar configuração à mão nem depender de algo que exista em Ohio. Cada item abaixo é uma dependência regional que costuma "vazar" e como evitá-la.

| Dependência regional | Armadilha | Como o Terraform trata |
|---|---|---|
| Região | `us-east-2` escrito no código | Variável `region`; `provider "aws" { region = var.region }` |
| Zonas de disponibilidade | `"us-east-2a"` fixo; os nomes variam por conta | `data "aws_availability_zones"`, pegando as `az_count` primeiras |
| AMI do ECS | `ami-0abc...` copiado de Ohio (não existe em SP) | `data "aws_ssm_parameter"` com o caminho público `/aws/service/ecs/optimized-ami/...` (variante `gpu/` na frota do LLM) |
| Imagens | Task apontando para `...ecr.us-east-2...` | ECR **de cada região**; `terraform_data` constrói e publica a imagem; a URL vem de `aws_ecr_repository` |
| IDs de rede/SG/conta | `vpc-...`, `sg-...`, número da conta | Referências entre recursos e `data "aws_caller_identity"` |
| ARNs | `arn:aws:...:us-east-2:...` | `data.aws_region`, `data.aws_partition`; nunca strings fixas |
| Endpoints | URL do RDS/ALB/SQS copiada | Saídas (`output`) e referências entre recursos |
| Certificados ACM | Certificado de Ohio (ACM é regional) | `aws_acm_certificate` + validação DNS por região |
| Tipos de instância | `g4dn.xlarge` pode faltar em alguma AZ (GPU tem menos oferta) | Variável por frota e checagem de disponibilidade (6.3) |
| Cota de GPU | Pedida só em Ohio | A cota "G and VT" é **por região**: peça também em `sa-east-1` (3.2) |
| Estado do Terraform | Bucket em Ohio | Bucket **em sa-east-1**, criado por script do repositório (6.2) |

## 6.1 Estrutura do repositório

```text
infra/
├── scripts/
│   ├── bootstrap-state.sh          # cria o bucket do estado (idempotente)
│   └── push_image.sh               # build + push da imagem para o ECR da região (Apêndice C)
├── modules/
│   ├── network/                    # VPC, sub-redes, IGW, NAT, rotas, endpoint S3, security groups
│   ├── data/                       # RDS (senha gerenciada), SQS + DLQ, parâmetro SSM
│   ├── iam/                        # role da instância, de execução e de cada task
│   ├── ecr/                        # repositórios + build/push das imagens
│   ├── alb/                        # ALB público e interno, target groups, listeners
│   ├── ecs_fleet/                  # Launch Template + ASG + Capacity Provider (usado 2x: general e llm)
│   ├── ecs_service/                # task definition + service + auto scaling (usado 3x)
│   └── observability/              # log groups, metric filters, alarmes, SNS, painel
└── envs/
    └── saopaulo/
        ├── main.tf                 # compõe os módulos
        ├── variables.tf
        ├── outputs.tf
        ├── saopaulo.tfvars         # valores da região (única coisa que muda por região)
        └── backend.hcl             # bucket/região do estado
```

Os módulos **não** sabem em que região estão. Só `saopaulo.tfvars` e `backend.hcl` mudam por ambiente. O mesmo código aplicado em `us-east-2` ou em outra região precisa funcionar: essa é a prova de portabilidade (6.7).

## 6.2 Estado remoto

O PDF exige estado em **backend remoto**. Como o bucket precisa existir antes do `terraform init`, ele é criado por um script versionado no repositório (não é "recurso manual": é código, reexecutável e idempotente):

```bash
#!/usr/bin/env bash
# infra/scripts/bootstrap-state.sh  (uso: REGION=sa-east-1 ./bootstrap-state.sh)
set -euo pipefail
REGION=${REGION:?defina REGION}
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
BUCKET=pokemart-tfstate-$ACCOUNT_ID-$REGION

if ! aws s3api head-bucket --bucket "$BUCKET" 2>/dev/null; then
  aws s3api create-bucket --bucket "$BUCKET" --region "$REGION" \
    --create-bucket-configuration LocationConstraint="$REGION"
fi
aws s3api put-bucket-versioning --bucket "$BUCKET" --versioning-configuration Status=Enabled
aws s3api put-bucket-encryption --bucket "$BUCKET" --server-side-encryption-configuration \
  '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
aws s3api put-public-access-block --bucket "$BUCKET" --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
echo "bucket=$BUCKET"
```

`envs/saopaulo/backend.hcl` (o bloco `backend` não aceita variáveis, por isso o arquivo separado):

```hcl
bucket       = "pokemart-tfstate-<ID-DA-CONTA>-sa-east-1"
key          = "pokemart/sa-east-1/terraform.tfstate"
region       = "sa-east-1"
encrypt      = true
use_lockfile = true   # trava nativa no S3 (Terraform >= 1.10); sem DynamoDB
```

```bash
cd infra/envs/saopaulo
terraform init -backend-config=backend.hcl
```

## 6.3 Variáveis e dados regionais

`variables.tf` (resumo): tudo que difere entre ambientes é variável com padrão sensato.

| Variável | Padrão | Observação |
|---|---|---|
| `region` | (obrigatória) | `sa-east-1` |
| `name` | `pokemart` | prefixo de todos os recursos |
| `az_count` | `2` | quantas AZs usar |
| `vpc_cidr` | `10.0.0.0/16` | |
| `single_nat_gateway` | `true` | `false` = 1 NAT por AZ (HA) |
| `general_instance_type`, `general_min/desired/max` | `t3.medium`, `2/2/4` | |
| `llm_instance_type`, `llm_min/desired/max`, `llm_gpu` | `g4dn.xlarge`, `1/1/2`, `true` | `llm_gpu` escolhe a AMI de GPU e põe `resourceRequirements` na task. **Sem GPU:** `c6i.2xlarge` e `false` |
| `llm_cpu`, `llm_threads` | `3072`, `4` | **Sem GPU:** `6144`, `8` |
| `llm_model` | `qwen2.5:7b` | embutido na imagem |
| `pg_version`, `db_instance_class`, `db_multi_az` | `16.x`, `db.t4g.micro`, `true` | |
| `alarm_email` | (obrigatória) | assinatura do SNS |
| `skip_final_snapshot`, `deletion_protection` | `true`, `false` | para `destroy` reproduzível em ambiente de aula |

Dados que substituem os valores copiados de Ohio:

```hcl
data "aws_caller_identity" "current" {}
data "aws_region" "current" {}
data "aws_partition" "current" {}

data "aws_availability_zones" "available" {
  state = "available"
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

locals {
  azs = slice(data.aws_availability_zones.available.names, 0, var.az_count)
}

# Em quais AZs o tipo existe; use em um `precondition` (length(...instance_types) > 0) para falhar cedo
data "aws_ec2_instance_type_offerings" "llm" {
  location_type = "availability-zone"
  filter {
    name   = "instance-type"
    values = [var.llm_instance_type]
  }
  filter {
    name   = "location"
    values = local.azs
  }
}
```

## 6.4 Recursos-chave (trechos)

Rede: endereços calculados, sem CIDR digitado por sub-rede.

```hcl
resource "aws_subnet" "public" {
  count                   = var.az_count
  vpc_id                  = aws_vpc.this.id
  availability_zone       = local.azs[count.index]
  cidr_block              = cidrsubnet(var.vpc_cidr, 8, count.index)        # 10.0.0.0/24, 10.0.1.0/24
  map_public_ip_on_launch = true
}
resource "aws_subnet" "app" {
  count             = var.az_count
  vpc_id            = aws_vpc.this.id
  availability_zone = local.azs[count.index]
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, 10 + count.index)         # 10.0.10.0/24, ...
}
resource "aws_subnet" "data" {
  count             = var.az_count
  vpc_id            = aws_vpc.this.id
  availability_zone = local.azs[count.index]
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, 20 + count.index)
}

resource "aws_nat_gateway" "this" {
  count         = var.single_nat_gateway ? 1 : var.az_count
  allocation_id = aws_eip.nat[count.index].id
  subnet_id     = aws_subnet.public[count.index].id
}
```

Frota de instâncias (módulo `ecs_fleet`, instanciado para `general` e `llm`): AMI regional, Launch Template, ASG e Capacity Provider.

```hcl
data "aws_ssm_parameter" "ecs_ami" {
  name = "/aws/service/ecs/optimized-ami/amazon-linux-2023/${var.gpu ? "gpu/" : ""}recommended/image_id"
}

resource "aws_launch_template" "this" {
  name_prefix            = "${var.name}-${var.fleet}-"
  image_id               = data.aws_ssm_parameter.ecs_ami.value
  instance_type          = var.instance_type
  vpc_security_group_ids = [var.security_group_id]
  user_data = base64encode(<<-EOT
    #!/bin/bash
    echo ECS_CLUSTER=${var.cluster_name} >> /etc/ecs/ecs.config
    %{if var.gpu~}
    echo ECS_ENABLE_GPU_SUPPORT=true >> /etc/ecs/ecs.config
    %{endif~}
  EOT
  )

  iam_instance_profile { name = var.instance_profile_name }
  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }
  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size           = var.volume_size
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }
}

resource "aws_autoscaling_group" "this" {
  name                      = "${var.name}-${var.fleet}"
  min_size                  = var.min_size
  max_size                  = var.max_size
  desired_capacity          = var.desired_size
  vpc_zone_identifier       = var.subnet_ids
  protect_from_scale_in     = true
  health_check_type         = "EC2"
  health_check_grace_period = 180
  force_delete              = true          # permite o destroy mesmo com instâncias protegidas
  enabled_metrics           = ["GroupDesiredCapacity", "GroupInServiceInstances", "GroupTotalInstances"]

  launch_template {
    id      = aws_launch_template.this.id
    version = aws_launch_template.this.latest_version
  }
  tag {
    key                 = "AmazonECSManaged"      # obrigatório com managed scaling
    value               = true
    propagate_at_launch = true
  }
  lifecycle { ignore_changes = [desired_capacity] }   # quem decide é o Capacity Provider
}

resource "aws_ecs_capacity_provider" "this" {
  name = "${var.name}-${var.fleet}-cp"
  auto_scaling_group_provider {
    auto_scaling_group_arn         = aws_autoscaling_group.this.arn
    managed_termination_protection = "ENABLED"
    managed_draining               = "ENABLED"
    managed_scaling {
      status                    = "ENABLED"
      target_capacity           = var.target_capacity
      minimum_scaling_step_size = 1
      maximum_scaling_step_size = 2
      instance_warmup_period    = 120
    }
  }
}
```

No raiz do ambiente, o cluster e a ligação com os Capacity Providers:

```hcl
resource "aws_ecs_cluster" "this" {
  name = var.name
  setting {
    name  = "containerInsights"
    value = "enabled"
  }
}
resource "aws_ecs_cluster_capacity_providers" "this" {
  cluster_name       = aws_ecs_cluster.this.name
  capacity_providers = [module.fleet_general.capacity_provider_name, module.fleet_llm.capacity_provider_name]
  default_capacity_provider_strategy {
    capacity_provider = module.fleet_general.capacity_provider_name
    weight            = 1
  }
}
```

Serviço ECS (módulo `ecs_service`, usado para `chat-api`, `llm` e `order-worker`). Segredos entram **por referência**, nunca por valor:

```hcl
resource "aws_ecs_task_definition" "this" {
  family                   = "${var.name}-${var.service}"
  requires_compatibilities = ["EC2"]
  network_mode             = "bridge"
  task_role_arn            = var.task_role_arn
  execution_role_arn       = var.execution_role_arn

  container_definitions = jsonencode([merge({
    name              = var.service
    image             = var.image
    command           = var.command
    essential         = true
    cpu               = var.cpu
    memoryReservation = var.memory_reservation
    memory            = var.memory
    stopTimeout       = 30
    portMappings      = var.container_port == null ? [] : [{ containerPort = var.container_port, hostPort = 0, protocol = "tcp" }]
    environment       = [for k, v in var.environment : { name = k, value = v }]
    secrets           = [for k, v in var.secrets : { name = k, valueFrom = v }]   # ARNs do Secrets Manager / SSM
    healthCheck       = var.health_check
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = var.log_group
        "awslogs-region"        = var.region
        "awslogs-stream-prefix" = "ecs"
      }
    }
  },
  # só o llm passa gpu_count = 1 (quando var.llm_gpu = true); a chave nem aparece nos outros serviços
  var.gpu_count > 0 ? { resourceRequirements = [{ type = "GPU", value = tostring(var.gpu_count) }] } : {})])
}

resource "aws_ecs_service" "this" {
  name                               = var.service
  cluster                            = var.cluster_arn
  task_definition                    = aws_ecs_task_definition.this.arn
  desired_count                      = var.desired_count
  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200
  health_check_grace_period_seconds  = var.target_group_arn == null ? null : var.health_check_grace_seconds
  force_delete                       = true

  capacity_provider_strategy {
    capacity_provider = var.capacity_provider
    weight            = 1
  }
  ordered_placement_strategy {
    type  = "spread"
    field = "attribute:ecs.availability-zone"
  }
  ordered_placement_strategy {
    type  = "binpack"
    field = "memory"
  }
  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }
  dynamic "load_balancer" {
    for_each = var.target_group_arn == null ? [] : [1]
    content {
      target_group_arn = var.target_group_arn
      container_name   = var.service
      container_port   = var.container_port
    }
  }
  lifecycle { ignore_changes = [desired_count] }     # quem decide é o auto scaling
}
```

Banco, fila e segredo: sem senha em arquivo algum.

```hcl
resource "aws_db_instance" "this" {
  identifier                  = "${var.name}-db"
  engine                      = "postgres"
  engine_version              = var.pg_version
  instance_class              = var.db_instance_class
  allocated_storage           = 20
  storage_type                = "gp3"
  storage_encrypted           = true
  db_name                     = "pokemart"
  username                    = "pokemart"
  manage_master_user_password = true                 # a senha fica no Secrets Manager
  db_subnet_group_name        = aws_db_subnet_group.this.name
  vpc_security_group_ids      = [var.rds_security_group_id]
  multi_az                    = var.db_multi_az
  publicly_accessible         = false
  backup_retention_period     = 7
  skip_final_snapshot         = var.skip_final_snapshot
  deletion_protection         = var.deletion_protection
  apply_immediately           = true
}
# valueFrom da task:  "${aws_db_instance.this.master_user_secret[0].secret_arn}:password::"

resource "aws_sqs_queue" "dlq" {
  name                      = "${var.name}-order-events-dlq"
  message_retention_seconds = 1209600
  sqs_managed_sse_enabled   = true
}
resource "aws_sqs_queue" "events" {
  name                       = "${var.name}-order-events"
  visibility_timeout_seconds = 60
  receive_wait_time_seconds  = 20
  sqs_managed_sse_enabled    = true
  redrive_policy = jsonencode({ deadLetterTargetArn = aws_sqs_queue.dlq.arn, maxReceiveCount = 3 })
}

resource "aws_ssm_parameter" "llm_api_key" {
  name  = "/${var.name}/llm-api-key"
  type  = "SecureString"
  value = "ollama"                       # marcador; com provedor hospedado, grave o valor real fora do Terraform
  lifecycle { ignore_changes = [value] }
}
```

!!! warning "Segredos e Terraform"
    O PDF proíbe segredos nos arquivos Terraform. Com `manage_master_user_password` não há senha no código **nem no estado**. Para uma chave real de LLM, deixe o parâmetro com um valor-marcador e grave o valor verdadeiro com `aws ssm put-parameter --overwrite` (o `ignore_changes` impede o Terraform de sobrescrevê-lo).

Auto scaling do serviço: `aws_appautoscaling_target` e `aws_appautoscaling_policy` (tipo `TargetTrackingScaling`) com `ALBRequestCountPerTarget` e `resource_label = "${aws_lb.public.arn_suffix}/${aws_lb_target_group.api.arn_suffix}"`. O módulo recebe os mesmos limites de 4.14 por variável.

## 6.5 Imagens no ECR de São Paulo (sem depender de Ohio)

O PDF é explícito: a solução em São Paulo não pode executar imagens do ECR de Ohio. Aqui o Terraform cria os repositórios **e** publica as imagens a partir do código-fonte, na mesma região, com o script do Apêndice C:

```hcl
resource "aws_ecr_repository" "chat_api" {
  name         = "${var.name}/chat-api"
  force_delete = true                      # permite destruir o ambiente com imagens dentro
  image_scanning_configuration { scan_on_push = true }
}

locals {
  api_src  = "${path.root}/../../../chatbot"
  api_files = concat(tolist(fileset(local.api_src, "app/**")), ["requirements.txt", "Dockerfile"])
  api_hash = substr(sha1(join("", [for f in sort(local.api_files) : filesha1("${local.api_src}/${f}")])), 0, 12)
}

resource "terraform_data" "image_chat_api" {
  triggers_replace = [aws_ecr_repository.chat_api.repository_url, local.api_hash]
  provisioner "local-exec" {
    command = "${path.root}/../../scripts/push_image.sh ${var.region} ${aws_ecr_repository.chat_api.repository_url} ${local.api_hash} ${local.api_src} ${local.api_src}/Dockerfile"
  }
}

# o serviço usa a imagem pelo hash do conteúdo, e só depois que o push terminou:
#   image      = "${aws_ecr_repository.chat_api.repository_url}:${local.api_hash}"
#   depends_on = [terraform_data.image_chat_api]
```

Faça o mesmo para o `llm` (hash do `chatbot/llm/Dockerfile` + `var.llm_model` + `var.llm_threads`, passando `--build-arg LLM_MODEL=${var.llm_model} --build-arg OLLAMA_THREADS=${var.llm_threads}` como argumentos extras do script).

- Vantagens: **uma única** `terraform apply` cria repositório, imagem e serviço; a tag é o hash do código (rastreável, sem `latest`).
- Requisitos na máquina que roda o Terraform: Docker com `buildx`, AWS CLI e permissão no ECR de `sa-east-1`. O build do `llm` baixa o modelo (≈ 2 a 5 GB) e o push leva alguns minutos: planeje um primeiro `apply` demorado.
- Alternativa: replicação de ECR entre regiões. **Evite**: a regra de replicação vive no registro de **Ohio**, o que deixa o ambiente de São Paulo dependente de um recurso de Ohio.

## 6.6 Criar e destruir (reprodutível)

```bash
cd infra/envs/saopaulo
REGION=sa-east-1 ../../scripts/bootstrap-state.sh          # só na primeira vez
terraform init -backend-config=backend.hcl
terraform validate && terraform fmt -check -recursive ../..
terraform plan  -var-file=saopaulo.tfvars -out=tfplan
terraform apply tfplan                                      # 25 a 40 min na primeira vez (RDS Multi-AZ + imagem do LLM)
terraform output                                            # DNS do ALB, URL da fila, nome do cluster
```

Depois do `apply`, o catálogo precisa ser carregado. Para que **nada** dependa de passo manual, crie a task avulsa (`app.seed`) também no Terraform, como um `terraform_data` com `local-exec` que roda `aws ecs run-task ... --overrides` e `aws ecs wait tasks-stopped` após o banco e o cluster existirem. Alternativa mais simples: `SEED_ON_STARTUP=true` só no `chat-api` com `desired_count = 1` na primeira subida, mas isso reintroduz a corrida entre réplicas descrita em 4.12.

```bash
terraform destroy -var-file=saopaulo.tfvars        # derruba tudo, incluindo imagens e logs
terraform apply   -var-file=saopaulo.tfvars        # e sobe de novo: precisa funcionar sem ajuste manual
```

Critérios do PDF: **criação e destruição reproduzíveis, sem intervenção manual**. Rode o ciclo `apply → destroy → apply` pelo menos duas vezes antes da apresentação.

## 6.7 Provar que não há dependência escondida de Ohio (A e A+)

**1) Varredura de texto**, deve voltar vazia:

```bash
grep -rnEi "us-east-2|use2|ami-[0-9a-f]{8}|vpc-[0-9a-f]{8}|subnet-[0-9a-f]{8}|sg-[0-9a-f]{8}|[0-9]{12}" \
  infra --include=*.tf --include=*.tfvars --include=*.hcl --include=*.sh
```

**2) Bloqueio da região de Ohio**: anexe ao usuário/role que roda o Terraform esta política *deny* e execute um `destroy` + `apply` completos. Se algo ainda depender de Ohio (imagem, parâmetro SSM, bucket), o `apply` falha, e você acha o vazamento:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Sid": "DenyOhio", "Effect": "Deny", "Action": "*", "Resource": "*",
    "Condition": {"StringEquals": {"aws:RequestedRegion": "us-east-2"}}
  }]
}
```

**3) Idempotência**: após o `apply`, um novo `terraform plan` deve dizer `No changes`.

**4) Mesma base de código em outra região** (opcional, nota máxima): `terraform apply -var region=us-west-2 ...` com outro `backend.hcl`. Se funcionar, o código é de fato portável (lembre de pedir a cota de vCPU nessa região).

**5) Evidência nas task definitions**: `aws ecs describe-task-definition --task-definition pokemart-chat-api --region sa-east-1 --query 'taskDefinition.containerDefinitions[0].image'` precisa mostrar `...dkr.ecr.sa-east-1.amazonaws.com/...`.

## 6.8 Armadilhas conhecidas do Terraform com ECS/EC2

| Sintoma | Causa e solução |
|---|---|
| `destroy` trava no ASG ou no Capacity Provider | Instâncias protegidas contra scale-in. Use `force_delete = true` no ASG e `force_delete = true` no serviço; se repetir, rode `destroy` de novo |
| `apply` falha criando o Capacity Provider | Faltou a tag `AmazonECSManaged = true` no ASG |
| Serviço não cria: "target group does not have an associated load balancer" | Falta `depends_on` do serviço no `aws_lb_listener` |
| Diferença perene no `desired_count`/`desired_capacity` | O auto scaling os altera. Use `lifecycle { ignore_changes = [...] }` |
| Task nunca sobe após o primeiro `apply` | A imagem ainda não foi publicada. Garanta o `depends_on` no `terraform_data` da imagem |
| `InvalidParameterValue` na AMI | Caminho do parâmetro SSM errado; confirme com `aws ssm get-parameter --region sa-east-1 --name /aws/service/ecs/optimized-ami/amazon-linux-2023/recommended/image_id` |
| `InsufficientInstanceCapacity` ou `Unsupported` em uma AZ | O tipo não existe/está sem capacidade na AZ (comum com GPU). Troque o tipo (variável) ou a AZ |
| ASG do `llm` com `VcpuLimitExceeded` | Cota "G and VT" ainda 0 em `sa-east-1`. Peça a cota ou aplique com `llm_gpu = false` e `llm_instance_type = "c6i.2xlarge"` |
| Falha no S3 backend: `NoSuchBucket` | O bootstrap rodou em outra região ou conta. O bucket precisa estar em `sa-east-1` |


# 7. Checklist por critério da rubrica

Níveis cumulativos: para chegar em **A**, precisa cumprir também **C** e **B**. Use esta tabela como lista de verificação antes da apresentação.

| Critério | C | B | A | A+ |
|---|---|---|---|---|
| **1. MVP e integração** | Conversa consulta e registra algo real (5.1) | Jornada completa conversa → pedido persistido, com dados reais | Falha, repetição e dependência fora do ar sem transação inconsistente (5.1 passo 4, 5.7) | Separação de responsabilidades; rastreio por `request_id`; comportamento consistente em cenários que a banca inventar |
| **2. Arquitetura e topologia** | Serviços obrigatórios com justificativa (2.2) | Responsabilidades distribuídas; síncrono (ALB, LLM) + assíncrono (SQS) | Isolamento de falhas e escala independente (5.7: derrubar `llm` ou `order-worker`) | Escolhas originais com evidência: 2 frotas, métrica de negócio, análise de carga (5.8) |
| **3. Rede e disponibilidade** | VPC, 2 AZs, públicas/privadas, SGs, ALB (4.2, 4.3, 4.10) | Instâncias privadas, exposição só pelo ALB, health checks (4.12) | Disponibilidade na troca de task/instância e SGs restritivos (5.4, 5.5, endurecimento 4.3) | Justificar NAT único, saída, custo vs HA (2.3) |
| **4. ECS sobre EC2** | ECS/EC2 em ASG, imagens no ECR (4.4, 4.11) | Launch Template + Capacity Provider, CPU/memória coerentes (2.5, 4.12) | Inclusão, utilização, drenagem e substituição sem interrupção relevante (5.3) | `spread`+`binpack`, scale-in seguro, `targetCapacity`, frota sem ociosidade (2.5) |
| **5. Elasticidade, mensageria, resiliência** | Escala configurada + assíncrono (4.14, 4.8) | Escala serviços **e** instâncias; retry + DLQ (5.2, 5.7) | Políticas por métricas adequadas, demonstradas sob carga; duplicidade e falha parcial (5.7) | Métricas customizadas/de negócio e análise quantitativa (4.13, 5.8) |
| **6. Segurança e observabilidade** | Logs no CloudWatch, segredos fora do código, IAM Roles (4.5, 4.6, 4.9) | Logs correlacionáveis, métricas, alarmes, roles separadas (4.13) | Diagnosticar uma falha **usando** a observabilidade; menor privilégio (Logs Insights por `request_id`) | Visão operacional completa, auditoria (CloudTrail) e resposta a incidentes (runbook curto) |
| **7. Terraform e portabilidade** | Cria a maior parte em SP | Ambiente completo em `sa-east-1`, estado remoto, parametrizado (Parte 6) | AMIs, zonas, imagens e endpoints tratados por região; criação/destruição reproduzíveis (6.6) | Código modular e reutilizável; prova de ausência de dependência de Ohio (6.7) |

!!! note "CloudTrail e runbook (A+ do critério 6)"
    Habilite uma *trail* de gerenciamento (já há 90 dias de histórico gratuito em **CloudTrail → Event history**) e escreva um runbook de uma página: "alarme X disparou → onde olhar → como mitigar". Os alarmes de 4.13 já mapeiam para o runbook.


# 8. Custos, limpeza, problemas comuns e organização do grupo

## 8.1 Quanto custa deixar ligado

Valores **aproximados** de tabela *on-demand* em `us-east-2`, só para dar ordem de grandeza (confirme no **AWS Pricing Calculator**; São Paulo costuma ser bem mais cara):

| Item | ≈ por hora | Observação |
|---|---|---|
| 2 × t3.medium (`general`) | US$ 0,08 | sobe com o scale-out |
| 1 × g4dn.xlarge (`llm`, GPU) | US$ 0,53 | **o maior custo**; sem GPU, c6i.2xlarge ≈ US$ 0,34 |
| NAT Gateway | US$ 0,045 | + tráfego processado |
| 2 × ALB | US$ 0,045 | + LCUs |
| RDS db.t4g.micro Multi-AZ | US$ 0,03 | + armazenamento e backups |
| **Total aproximado** | **≈ US$ 0,73/h** | **≈ US$ 18 por dia ligado** (≈ US$ 13 sem GPU) |

Como gastar menos sem perder a nota:

- Construa e teste em blocos; **não deixe ligado à noite**. Para pausar poucas horas: coloque os 3 serviços em `desired-count 0` (e o `min-capacity` do auto scaling em 0), e depois reduza os ASGs a 0 (`aws autoscaling update-auto-scaling-group --auto-scaling-group-name $APP-general --min-size 0 --desired-capacity 0`; instâncias vazias saem pelo scale-in gerenciado). NAT, ALBs e RDS continuam cobrando.
- Se a pausa passar de 1 dia, destrua e reconstrua (na etapa 2 isso é um `terraform destroy/apply`).
- Para o desenvolvimento use `--multi-az` desligado; ligue o Multi-AZ só nos testes de 5.6.
- A GPU é o item mais caro: enquanto monta rede, banco e cluster, deixe o ASG `llm` em 0 e só suba a `g4dn.xlarge` quando for testar a conversa.
- Mantenha o ambiente de **Ohio** até a nota da etapa 1 sair; depois destrua.

## 8.2 Limpeza do ambiente manual (Ohio)

Faça **nesta ordem** (as dependências obrigam) e confira os IDs com `echo` antes. Revise antes de rodar: um ID errado apaga o que não deve.

```bash
# 1) serviços e auto scaling
for s in chat-api llm order-worker; do
  aws application-autoscaling deregister-scalable-target --service-namespace ecs \
    --resource-id service/$CLUSTER/$s --scalable-dimension ecs:service:DesiredCount
  aws ecs update-service --cluster $CLUSTER --service $s --desired-count 0 > /dev/null
  aws ecs delete-service --cluster $CLUSTER --service $s --force > /dev/null
done

# 2) frotas (force-delete termina também as instâncias protegidas); aguarde sumirem
for f in general llm; do aws autoscaling delete-auto-scaling-group --auto-scaling-group-name $APP-$f --force-delete; done
aws ecs delete-cluster --cluster $CLUSTER                      # repita se ainda houver instâncias registradas
aws ecs delete-capacity-provider --capacity-provider $APP-general-cp
aws ecs delete-capacity-provider --capacity-provider $APP-llm-cp
for f in general llm; do aws ec2 delete-launch-template --launch-template-name $APP-$f; done

# 3) load balancers
for lb in $ALB_ARN $LLM_ALB_ARN; do aws elbv2 delete-load-balancer --load-balancer-arn $lb; done
sleep 60
for tg in $TG_API_ARN $TG_LLM_ARN; do aws elbv2 delete-target-group --target-group-arn $tg; done

# 4) dados
aws rds delete-db-instance --db-instance-identifier $APP-db --skip-final-snapshot --delete-automated-backups
aws sqs delete-queue --queue-url $QUEUE_URL; aws sqs delete-queue --queue-url $DLQ_URL
aws ssm delete-parameter --name /$APP/llm-api-key

# 5) observabilidade, ECR e IAM
aws cloudwatch delete-alarms --alarm-names $(aws cloudwatch describe-alarms --alarm-name-prefix $APP- --query 'MetricAlarms[].AlarmName' --output text)
for s in chat-api llm order-worker; do aws logs delete-log-group --log-group-name /ecs/$APP/$s; done
aws sns delete-topic --topic-arn $SNS_ARN
for r in chat-api llm; do aws ecr delete-repository --repository-name $APP/$r --force; done
aws iam remove-role-from-instance-profile --instance-profile-name $APP-ecs-instance-profile --role-name $APP-ecs-instance-role
aws iam delete-instance-profile --instance-profile-name $APP-ecs-instance-profile
for role in ecs-instance-role task-exec-role chat-api-task-role order-worker-task-role llm-task-role; do
  for p in $(aws iam list-attached-role-policies --role-name $APP-$role --query 'AttachedPolicies[].PolicyArn' --output text); do
    aws iam detach-role-policy --role-name $APP-$role --policy-arn $p; done
  for p in $(aws iam list-role-policies --role-name $APP-$role --query 'PolicyNames[]' --output text); do
    aws iam delete-role-policy --role-name $APP-$role --policy-name $p; done
  aws iam delete-role --role-name $APP-$role
done

# 6) rede (o RDS e os ALBs precisam terminar de apagar: as ENIs deles seguram a VPC)
aws rds wait db-instance-deleted --db-instance-identifier $APP-db      # 5 a 10 min
aws ec2 delete-nat-gateway --nat-gateway-id $NAT
aws ec2 wait nat-gateway-deleted --nat-gateway-ids $NAT
aws ec2 release-address --allocation-id $EIP
aws ec2 describe-vpc-endpoints --filters Name=vpc-id,Values=$VPC_ID --query 'VpcEndpoints[].VpcEndpointId' --output text \
  | xargs -r aws ec2 delete-vpc-endpoints --vpc-endpoint-ids
for sg in $SG_ECS $SG_ALB $SG_LLM_ALB $SG_RDS; do aws ec2 delete-security-group --group-id $sg; done   # repita se houver dependência
for sn in $PUB1 $PUB2 $APP1 $APP2 $DATA1 $DATA2; do aws ec2 delete-subnet --subnet-id $sn; done
aws ec2 detach-internet-gateway --internet-gateway-id $IGW --vpc-id $VPC_ID; aws ec2 delete-internet-gateway --internet-gateway-id $IGW
for rt in $RT_PUB $RT_APP $RT_DATA; do aws ec2 delete-route-table --route-table-id $rt; done
aws ec2 delete-vpc --vpc-id $VPC_ID
aws rds delete-db-subnet-group --db-subnet-group-name $APP-db-subnets
```

Depois confira no console (região **us-east-2**) que não restou nada cobrando: **EC2** (instâncias, volumes, Elastic IPs), **VPC** (NAT), **RDS** (snapshots), **ELB**. O **Billing → Cost Explorer** do dia seguinte confirma.

## 8.3 Problemas comuns

| Sintoma | Causa provável | Como investigar / resolver |
|---|---|---|
| Nenhuma instância se registra no cluster | Cota de vCPU; sem rota para o endpoint do ECS; nome do cluster errado no user data | `aws autoscaling describe-scaling-activities --auto-scaling-group-name $APP-general` mostra `VcpuLimitExceeded` ou erro de AMI. Se a instância sobe mas não registra: `aws ssm start-session --target <id>` e `sudo tail -50 /var/log/ecs/ecs-agent.log` (a role precisa ter `AmazonSSMManagedInstanceCore`) |
| Task em `PROVISIONING`/`PENDING` por muito tempo | Sem capacidade na frota e o Capacity Provider ainda não escalou, ou o ASG está no máximo | Eventos do serviço: `aws ecs describe-services ... --query 'services[0].events[:5]'`; veja `CapacityProviderReservation` e o `max-size` do ASG |
| `CannotPullContainerError` | NAT/rota ausente, imagem/tag inexistente ou **arquitetura errada** | Confira a tag no ECR e a rota `0.0.0.0/0 → NAT` da tabela privada. Imagem em ARM em instância x86 dá `exec format error` |
| `ResourceInitializationError: unable to pull secrets` | Role de **execução** sem permissão no segredo/parâmetro, ou sem saída para o Secrets Manager | Revise a política `read-secrets` (4.9); o ARN do segredo termina em `-xxxxxx`; confirme o NAT |
| Targets `unhealthy` no ALB | SG da instância não aceita 32768-65535 do SG do ALB; `/health/ready` falha por causa do banco | `aws elbv2 describe-target-health` mostra o motivo (`Target.Timeout` = SG; `Target.ResponseCodeMismatch` = 503 do banco) |
| Task conecta ao RDS e dá timeout | SG do RDS sem origem `pokemart-ecs`, ou DB_HOST errado | Teste a task avulsa do seed; veja o log `readiness_failed` |
| `504` do ALB no chat | LLM mais lento que o idle timeout | Aumente o timeout (4.10), troque de modelo ou de hardware; confirme `LLM_TIMEOUT_S` |
| `502/503` do chat-api | LLM fora do ar (o app responde 503 por desenho) | `aws logs tail /ecs/$APP/llm`; veja se a task do `llm` está `RUNNING` e saudável no TG interno |
| Task do `llm` morta (`OOM`/exit 137) | Memória *hard* baixa para o modelo | Suba `memory` na task definition (e confirme que a instância tem RAM) |
| Task do `llm` em `PENDING` com "no container instance met all of its requirements" | A instância não oferece GPU ao ECS: AMI comum em vez da de GPU, falta `ECS_ENABLE_GPU_SUPPORT=true`, ou o ASG `llm` não subiu por cota "G and VT" | `aws ecs describe-container-instances ... --query 'containerInstances[0].registeredResources[?name==\`GPU\`]'` deve listar a GPU; veja `describe-scaling-activities` do ASG `llm` |
| Respostas lentas (minutos) mesmo com g4dn | O Ollama não achou a GPU e caiu para CPU | O log do `llm` mostra `library=cpu` na linha `inference compute`. Confira o `resourceRequirements` na task definition e a AMI de GPU no Launch Template |
| Scale-in nunca acontece | `managedTerminationProtection` mantém instâncias com tasks; auto scaling com `min-capacity` alto | Volte o `min-capacity`; lembre que o scale-in da frota leva ≈ 15 min |
| `AccessDenied` ao enviar/receber no SQS | Role de **task** errada ou sem a fila no `Resource` | Confirme `taskRoleArn` na task definition e o ARN da fila na política |
| Mensagens ficam na DLQ | Erro persistente no worker | `aws logs tail /ecs/$APP/order-worker`; corrija e use `start-message-move-task` |
| Custos acima do esperado | NAT com muito tráfego; instância do LLM ligada | Cost Explorer por serviço; pause o ambiente (8.1) |

## 8.4 Divisão de tarefas sugerida para o grupo

| Frente | Entrega | Seções |
|---|---|---|
| **Rede e segurança** | VPC, SGs, IAM, segredos; depois os módulos `network` e `iam` | 4.2, 4.3, 4.6, 4.9 |
| **Containers e cluster** | Imagens, Launch Templates, ASGs, Capacity Providers, task definitions; módulos `ecr`, `ecs_fleet`, `ecs_service` | 4.4, 4.11, 4.12 |
| **Dados, mensageria e app** | RDS, SQS/DLQ, `worker.py`, Dockerfile do LLM, testes de falha; módulo `data` | 4.7, 4.8, 5.1, 5.7, App. A e B |
| **Operação e Terraform** | ALBs, observabilidade, auto scaling, backend e composição final em São Paulo | 4.10, 4.13, 4.14, Parte 6 |

Ordem de entrega recomendada: cotas e orçamento (3.2, 3.3) → rede → ECR/imagens → RDS → cluster → serviços → observabilidade → testes de 5 → Terraform → ensaio da apresentação.

## 8.5 O que este guia não cobre

- Autenticação de usuários da loja, HTTPS com domínio próprio (apenas indicado em 4.10) e WAF.
- CI/CD: o PDF dispensa pipelines.
- *Transactional outbox* e chat assíncrono, apontados como evolução para A/A+ (3.5).
- Os comandos não foram validados contra uma conta real: ajuste versões, nomes e cotas ao seu ambiente.

# Apêndice A: `chatbot/app/worker.py` (order-worker)

Já está no repositório, com testes em `chatbot/tests/test_worker.py` (confirmação, entrega duplicada e pedido inexistente). Ele consome `order.created` (o formato `{"type": ..., "data": {...}}` é o que o `events.py` publica), confirma o pedido de forma **idempotente** e só apaga a mensagem em caso de sucesso. Falhas voltam à fila e, na 3ª tentativa, vão para a DLQ (4.8).

```python
"""Consumidor da fila de eventos (SQS): confirma pedidos criados.

Roda como um serviço ECS separado, com a mesma imagem do chat-api:
    python -m app.worker

- Idempotente: só confirma pedidos PENDING; uma entrega duplicada não faz nada.
- Mensagem que falha NÃO é apagada: reaparece após o VisibilityTimeout e, depois
  de maxReceiveCount tentativas, o próprio SQS a move para a DLQ.
"""

import json
import logging
import signal
import sys
import time
from pathlib import Path

from sqlalchemy import select, update

from app.config import settings
from app.db import SessionLocal
from app.logging_config import setup_logging
from app.models import Order

log = logging.getLogger("worker")

# O health check do container confere se este arquivo foi tocado nos últimos 120 s.
HEARTBEAT = Path("/tmp/heartbeat")
_running = True


def _stop(signum, _frame) -> None:
    global _running
    log.info("worker_stopping", extra={"ctx": {"signal": signum}})
    _running = False


def handle(event: dict) -> None:
    """Processa um evento. Levanta exceção para que a mensagem seja reentregue."""
    if event.get("type") != "order.created":
        log.warning("worker_event_ignored", extra={"ctx": {"event_type": event.get("type")}})
        return

    data = event["data"]
    order_id = data["order_id"]
    with SessionLocal() as db:
        result = db.execute(
            update(Order)
            .where(Order.public_id == order_id, Order.status == "PENDING")
            .values(status="CONFIRMED")
        )
        confirmed = result.rowcount == 1
        status = None
        if not confirmed:
            status = db.scalar(select(Order.status).where(Order.public_id == order_id))
            if status is None:
                raise LookupError(f"pedido {order_id} não existe")
        db.commit()

    if confirmed:
        # Aqui entraria o envio do e-mail de confirmação (simulado pelo log).
        log.info("order_confirmed", extra={"ctx": {"order_id": order_id, "total_brl": data.get("total_brl")}})
    else:
        log.info("order_already_processed", extra={"ctx": {"order_id": order_id, "status": status}})


def main() -> None:
    import boto3

    setup_logging(settings.log_level)
    if not settings.sqs_queue_url:
        sys.exit("SQS_QUEUE_URL não definida")

    signal.signal(signal.SIGTERM, _stop)  # o ECS envia SIGTERM ao parar a task
    signal.signal(signal.SIGINT, _stop)

    queue_url = settings.sqs_queue_url
    sqs = boto3.client("sqs", region_name=settings.aws_region)
    log.info("worker_started", extra={"ctx": {"queue": queue_url}})

    while _running:
        HEARTBEAT.touch()
        try:
            response = sqs.receive_message(
                QueueUrl=queue_url,
                MaxNumberOfMessages=5,
                WaitTimeSeconds=20,
                AttributeNames=["ApproximateReceiveCount"],
            )
        except Exception:
            log.exception("worker_receive_failed")
            time.sleep(5)
            continue

        for message in response.get("Messages", []):
            attempt = message.get("Attributes", {}).get("ApproximateReceiveCount")
            try:
                handle(json.loads(message["Body"]))
            except Exception:
                log.exception(
                    "worker_message_failed",
                    extra={"ctx": {"message_id": message["MessageId"], "attempt": attempt}},
                )
                continue  # sem delete: volta à fila e, no limite, vai para a DLQ
            sqs.delete_message(QueueUrl=queue_url, ReceiptHandle=message["ReceiptHandle"])

    log.info("worker_stopped")


if __name__ == "__main__":
    main()
```

Teste local, sem AWS nem banco: `cd chatbot && python -m pytest tests/test_worker.py` (usa o SQLite dos testes).

# Apêndice B: `chatbot/llm/Dockerfile` (servidor do modelo)

O modelo é baixado **durante o build** e fica dentro da imagem. Cria a mesma variante `pokemart-llm` (threads fixas) que o `docker-compose.yml` cria em tempo de execução. A mesma imagem serve para GPU e CPU: quem decide é a task definition.

```dockerfile
# syntax=docker/dockerfile:1
# Servidor do modelo para a AWS: Ollama com o modelo já embutido na imagem, para
# que uma task nova suba sem baixar ~4,7 GB da internet.
#
# A mesma imagem roda em GPU e em CPU. A imagem do Ollama já traz as bibliotecas
# CUDA: numa instância g4dn com a AMI ECS de GPU e "resourceRequirements: GPU" na
# task definition, o ECS entrega a placa ao container e o Ollama a usa sozinho.
# Sem GPU, cai para CPU com OLLAMA_THREADS threads.
FROM ollama/ollama:latest

ARG LLM_MODEL=qwen2.5:7b
# vCPUs da instância do LLM (g4dn.xlarge = 4; c6i.2xlarge = 8)
ARG OLLAMA_THREADS=4

ENV OLLAMA_HOST=0.0.0.0:11434

RUN <<'EOF'
set -e
ollama serve &
PID=$!
for i in $(seq 1 30); do ollama list > /dev/null 2>&1 && break; sleep 1; done
ollama pull "${LLM_MODEL}"
printf 'FROM %s\nPARAMETER num_thread %s\n' "${LLM_MODEL}" "${OLLAMA_THREADS}" > /tmp/Modelfile
ollama create pokemart-llm -f /tmp/Modelfile
kill "$PID"
wait "$PID" || true
EOF

EXPOSE 11434
```

Teste local antes de subir ao ECR:

```bash
# modelo minúsculo só para validar o build (≈ 400 MB em vez de 4,7 GB)
docker build -f chatbot/llm/Dockerfile --build-arg LLM_MODEL=qwen2.5:0.5b -t pokemart-llm:test chatbot/llm
docker run --rm -p 11434:11434 pokemart-llm:test      # em outro terminal: curl localhost:11434/api/tags
# com GPU NVIDIA local (nvidia-container-toolkit): acrescente --gpus all ao docker run
```

!!! note "Observações"
    - Não use `OLLAMA_THREADS` maior que o número de vCPUs da instância (no README, 8 threads foram mais rápidas que 16 em CPU de 16 threads). Em GPU o valor quase não importa.
    - Nada de GPU fica gravado na imagem: o driver vem da AMI de GPU da instância, e o ECS liga o container a ele quando a task pede `GPU`.
    - O app sempre chama o modelo pelo nome `pokemart-llm` (criado aqui), então trocar de modelo exige só reconstruir esta imagem com outro `LLM_MODEL`, sem mexer na API.
    - O `RUN <<EOF` precisa de BuildKit (padrão no Docker atual).

# Apêndice C: `infra/scripts/push_image.sh`

Constrói e publica **uma** imagem no ECR da região informada. É chamado pelo Terraform (6.5) e também serve na etapa manual. Já está no repositório, com permissão de execução.

```bash
#!/usr/bin/env bash
# Constrói e publica uma imagem no ECR da região informada.
# Usado pelo Terraform (terraform_data + local-exec) e também na etapa manual.
#
# uso: push_image.sh <região> <url-do-repositório-ecr> <tag> <contexto> <dockerfile> [args extras do build...]
# ex.: push_image.sh sa-east-1 123456789012.dkr.ecr.sa-east-1.amazonaws.com/pokemart/llm v1 \
#        chatbot/llm chatbot/llm/Dockerfile --build-arg LLM_MODEL=qwen2.5:7b
set -euo pipefail

if [ $# -lt 5 ]; then
  echo "uso: $0 <região> <repo-ecr> <tag> <contexto> <dockerfile> [args do build...]" >&2
  exit 2
fi

REGION=$1; REPO=$2; TAG=$3; CONTEXT=$4; DOCKERFILE=$5
shift 5

aws ecr get-login-password --region "$REGION" \
  | docker login --username AWS --password-stdin "${REPO%%/*}"

# As instâncias são x86_64: sem --platform, um build num Mac ARM gera "exec format error".
docker buildx build --platform linux/amd64 -f "$DOCKERFILE" "$@" -t "$REPO:$TAG" --push "$CONTEXT"
echo "publicada: $REPO:$TAG"
```

Exemplo, na raiz do repositório: `infra/scripts/push_image.sh sa-east-1 123456789012.dkr.ecr.sa-east-1.amazonaws.com/pokemart/llm v1 chatbot/llm chatbot/llm/Dockerfile --build-arg LLM_MODEL=qwen2.5:7b --build-arg OLLAMA_THREADS=4`

# Apêndice D: variáveis de ambiente por serviço

Todas já são lidas por `app/config.py`. Valores sensíveis chegam por `secrets` (Secrets Manager/SSM); o resto, por `environment`.

| Variável | chat-api | order-worker | llm | Origem |
|---|---|---|---|---|
| `DB_HOST`, `DB_PORT`, `DB_NAME` | ✔ | ✔ | n/a | `environment` (endpoint do RDS) |
| `DB_USER`, `DB_PASSWORD` | ✔ | ✔ | n/a | `secrets` → Secrets Manager (`<arn>:username::`, `<arn>:password::`) |
| `LLM_BASE_URL` | ✔ (`http://<ALB interno>/v1`) | n/a | n/a | `environment` |
| `LLM_MODEL` | ✔ (`pokemart-llm`) | n/a | n/a | `environment` |
| `LLM_API_KEY` | ✔ | n/a | n/a | `secrets` → SSM `/pokemart/llm-api-key` |
| `LLM_TIMEOUT_S` | ✔ (`600`) | n/a | n/a | `environment` |
| `SQS_QUEUE_URL` | ✔ | ✔ | n/a | `environment` |
| `AWS_REGION` | ✔ | ✔ | n/a | `environment` (o `boto3` do app usa esta variável) |
| `SEED_ON_STARTUP` | ✔ (`false`) | n/a | n/a | `environment` |
| `LOG_LEVEL` | ✔ | ✔ | n/a | `environment` |
| `OLLAMA_KEEP_ALIVE`, `OLLAMA_NUM_PARALLEL` | n/a | n/a | ✔ | `environment` |
