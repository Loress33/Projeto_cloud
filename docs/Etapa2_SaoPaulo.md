# Etapa 2: Pokémart em sa-east-1 (São Paulo), com Terraform

O mesmo ambiente da [etapa 1](Etapa1_Ohio.md), recriado do zero em São Paulo **só com Terraform**: nenhum recurso importado, nenhum passo no console e nada lido de Ohio. O código está em `infra/`.

Endereço público: **http://pokemart-1445087142.sa-east-1.elb.amazonaws.com**

## Estrutura

```text
infra/
├── scripts/
│   ├── bootstrap-state.sh   # cria o bucket do estado remoto na região (idempotente)
│   ├── push_image.sh        # build + push da imagem para o ECR da região
│   └── run_seed.sh          # task avulsa que cria as tabelas e carrega o catálogo
├── modules/
│   ├── network/             # VPC, 3 camadas de sub-redes em N zonas, IGW, NAT, endpoint S3, SGs
│   ├── data/                # RDS (senha gerenciada pelo RDS), SQS + DLQ, chave do modelo no SSM
│   ├── iam/                 # roles da instância, de execução e de cada serviço
│   ├── ecr/                 # repositório + publicação da imagem a partir do código
│   ├── alb/                 # ALB público, target group, listener
│   ├── ecs_fleet/           # Launch Template + ASG + Capacity Provider
│   ├── ecs_service/         # log group + task definition + serviço + auto scaling (usado 2x)
│   └── observability/       # metric filters, 17 alarmes, SNS, painel, consultas, CloudTrail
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

Um único `apply` faz tudo, na ordem certa:

1. Rede, banco, fila, roles, ALB e repositório ECR.
2. **Imagem**: `terraform_data` + `push_image.sh` constrói a imagem do `chatbot/` e publica no ECR de `sa-east-1`. A tag é o hash dos arquivos que entram na imagem: mudar o código muda a tag, e o próximo `apply` publica de novo e atualiza as task definitions.
3. **Cluster e frota**: ASG de `t3.small` com Capacity Provider (managed scaling, alvo 80%).
4. **Carga do catálogo**: `run_seed.sh` roda `python -m app.seed` como task avulsa e espera ela terminar com código 0. Os serviços só são criados depois, então as réplicas não disputam a criação das tabelas.
5. **Serviços** `chat-api` e `order-worker`, com `wait_for_steady_state`: o `apply` só termina com as tasks saudáveis.
6. Observabilidade.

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

Igual a Ohio: 2 zonas, ALB público com health check em `/health/ready`, instâncias em sub-redes privadas com 1 NAT, banco em sub-redes sem internet, RDS Multi-AZ, `t3.small` de 2 a 4, `chat-api` de 2 a 8 tasks (requisições por target 30 e CPU 60%), `order-worker` de 1 a 4 (mensagens na fila 10), 8 metric filters, 17 alarmes, painel, 3 consultas salvas do Logs Insights e o modelo na API da NVIDIA.

## Verificação

Rodada em 19/11/2026, logo após o `apply`:

| Teste | Resultado |
|---|---|
| `terraform plan` depois do `apply` | `No changes` (idempotente) |
| Varredura de Ohio: `grep -rnEi "us-east-2\|ami-…\|vpc-…\|sg-…\|[0-9]{12}" infra --include=*.tf --include=*.tfvars` | Vazia |
| Imagem da task definition | `…dkr.ecr.sa-east-1.amazonaws.com/pokemart/chat-api:b90607fdd49f` |
| `/health/ready` e catálogo pelo ALB | `{"status":"ready"}`; busca por "charizard" devolve as cartas |
| Serviços e alvos | `chat-api` 2/2, `order-worker` 1/1, 2 alvos `healthy` |
| `demo.sh jornada` | Pedido `PKM-CD0E7AFE` criado pela conversa e `CONFIRMED` pelo worker via SQS |
| RDS | Multi-AZ, principal em `sa-east-1b`, espera em `sa-east-1a` |
| Alarmes | 17 criados (13 `OK`, 4 sem dados ainda); inscrição de e-mail aguardando confirmação |

Problemas achados no primeiro `apply` e já corrigidos no código:

1. **Carga do catálogo com `AccessDenied` no segredo.** A política da role de execução depende do ARN do segredo, que só existe quando o RDS termina (~15 min), e a carga rodava segundos depois, antes de o IAM propagar a política. O `run_seed.sh` agora repete a task quando ela para sem o container chegar a rodar.
2. **Senha trocada no meio da carga.** O `aws_secretsmanager_secret_rotation` gira a senha na hora por padrão; a carga conectou com a senha anterior. Agora usa `rotate_immediately = false` e só muda o agendamento.

Falta ensaiar o ciclo completo `destroy` → `apply` do zero (critério A da rubrica): ele não foi rodado depois das correções.

## Demonstrações

O `demo.sh` da etapa 1 funciona em São Paulo trocando os nomes:

```bash
export AWS_REGION=sa-east-1 ALB_NAME=pokemart TG_NAME=pokemart-api DB_ID=pokemart-db
infra/scripts/demo.sh jornada
```

## Custo

Ligado, o ambiente cobra principalmente NAT, ALB, RDS Multi-AZ e 2 `t3.small`, e São Paulo é mais cara que Ohio. Fora das apresentações, rode `terraform destroy` e recrie com `apply` quando precisar (cerca de 25 min, quase todos do RDS Multi-AZ).
