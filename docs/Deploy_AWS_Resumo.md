> **Atenção:** este resumo foi o roteiro inicial, com o modelo (Ollama) numa instância com GPU. A conta não tinha cota de GPU e o modelo passou a ser a API da NVIDIA. O que está no ar está em [Etapa1_Ohio.md](Etapa1_Ohio.md) e [Etapa2_SaoPaulo.md](Etapa2_SaoPaulo.md).

# Antes de começar

Este resumo coloca o Pokémart TCG no ar na AWS em **us-east-2 (Ohio)**, usando só a AWS CLI (a etapa 1 do projeto proíbe Terraform). São 12 passos; cada um tem os comandos para copiar e colar e uma linha **Confira** para saber se deu certo.

O porquê de cada escolha, os itens extras que a rubrica pede (alarmes, auto scaling, testes de falha), o Terraform de São Paulo e a limpeza estão no guia completo, `docs/Tutorial_AWS_Pokemart.pdf`.

{{DIAGRAM}}

**Resumo do desenho:** o cliente entra pelo ALB público, que chama o `chat-api`. O `chat-api` conversa com o modelo (`llm`, numa máquina com GPU) por um ALB interno e grava tudo no RDS PostgreSQL. Cada pedido criado vira uma mensagem no SQS, que o `order-worker` consome para confirmar o pedido.

## O que você precisa

1. **Conta AWS** com permissão de administrador.
2. **Cota de GPU**: em *Service Quotas → Amazon EC2 → Running On-Demand G and VT instances*, peça **8 vCPUs** em us-east-2. Conta nova começa com 0, e a aprovação pode levar dias, então peça **hoje**. Se for negada, siga os quadros **"Sem GPU"** ao longo do resumo.
3. **Na sua máquina**: AWS CLI v2, Docker com `buildx` e `jq`. Configure a CLI com `aws configure` e teste com `aws sts get-caller-identity`.
4. **O repositório**, com os arquivos `chatbot/app/worker.py`, `chatbot/llm/Dockerfile` e `infra/scripts/push_image.sh` (se você os criou agora, faça commit e push antes de outra pessoa clonar):

```bash
git clone https://github.com/Loress33/Projeto_cloud.git
cd Projeto_cloud
```

!!! warning "Use um terminal só, do começo ao fim"
    Cada passo guarda IDs em variáveis (`$VPC_ID`, `$SG_ECS`...) que os passos seguintes usam. Se fechar o terminal, as variáveis se perdem. Rode tudo a partir da **raiz do repositório**.

!!! warning "Custo"
    Ligado, o ambiente custa ≈ US$ 0,73 por hora (≈ US$ 18 por dia), quase tudo da máquina com GPU. Crie um alerta em **Billing → Budgets** e desligue quando não estiver usando (seção final).

# Deploy em Ohio (us-east-2)

## Passo 1. Variáveis

```bash
export AWS_REGION=us-east-2
export AWS_DEFAULT_REGION=$AWS_REGION
export APP=pokemart
export CLUSTER=pokemart
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
export ECR=$ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com
export IMAGE_TAG=v1

# duas zonas de disponibilidade (os nomes variam por conta)
AZS=($(aws ec2 describe-availability-zones --filters Name=opt-in-status,Values=opt-in-not-required --query 'AvailabilityZones[].ZoneName' --output text))
AZ1=${AZS[0]}; AZ2=${AZS[1]}
echo "$AZ1 $AZ2"

# a máquina com GPU precisa existir nas duas zonas
aws ec2 describe-instance-type-offerings --location-type availability-zone \
  --filters Name=instance-type,Values=g4dn.xlarge \
  --query 'InstanceTypeOfferings[].Location' --output text
```

**Confira:** a primeira saída mostra duas zonas (ex.: `us-east-2a us-east-2b`) e a segunda lista essas duas zonas. Se uma delas faltar na segunda, troque `AZ1`/`AZ2` por zonas que aparecem lá.

## Passo 2. Rede

Cria a VPC com 3 tipos de sub-rede em 2 zonas: **públicas** (ALB e NAT), **de aplicação** (as máquinas do ECS) e **de dados** (o banco, sem acesso à internet).

```bash
VPC_ID=$(aws ec2 create-vpc --cidr-block 10.0.0.0/16 \
  --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=$APP-vpc}]" \
  --query Vpc.VpcId --output text)
aws ec2 modify-vpc-attribute --vpc-id $VPC_ID --enable-dns-support '{"Value":true}'
aws ec2 modify-vpc-attribute --vpc-id $VPC_ID --enable-dns-hostnames '{"Value":true}'

mksubnet() {  # cidr zona nome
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

# saída para a internet das sub-redes públicas
IGW=$(aws ec2 create-internet-gateway --query InternetGateway.InternetGatewayId --output text)
aws ec2 attach-internet-gateway --internet-gateway-id $IGW --vpc-id $VPC_ID
RT_PUB=$(aws ec2 create-route-table --vpc-id $VPC_ID --query RouteTable.RouteTableId --output text)
aws ec2 create-route --route-table-id $RT_PUB --destination-cidr-block 0.0.0.0/0 --gateway-id $IGW
aws ec2 associate-route-table --route-table-id $RT_PUB --subnet-id $PUB1
aws ec2 associate-route-table --route-table-id $RT_PUB --subnet-id $PUB2

# saída das sub-redes de aplicação, via NAT (leva 1 a 2 min)
EIP=$(aws ec2 allocate-address --domain vpc --query AllocationId --output text)
NAT=$(aws ec2 create-nat-gateway --subnet-id $PUB1 --allocation-id $EIP \
  --query NatGateway.NatGatewayId --output text)
aws ec2 wait nat-gateway-available --nat-gateway-ids $NAT
RT_APP=$(aws ec2 create-route-table --vpc-id $VPC_ID --query RouteTable.RouteTableId --output text)
aws ec2 create-route --route-table-id $RT_APP --destination-cidr-block 0.0.0.0/0 --nat-gateway-id $NAT
aws ec2 associate-route-table --route-table-id $RT_APP --subnet-id $APP1
aws ec2 associate-route-table --route-table-id $RT_APP --subnet-id $APP2

# sub-redes de dados: sem rota para fora
RT_DATA=$(aws ec2 create-route-table --vpc-id $VPC_ID --query RouteTable.RouteTableId --output text)
aws ec2 associate-route-table --route-table-id $RT_DATA --subnet-id $DATA1
aws ec2 associate-route-table --route-table-id $RT_DATA --subnet-id $DATA2

# atalho gratuito para o S3 (as imagens do ECR vêm de lá)
aws ec2 create-vpc-endpoint --vpc-id $VPC_ID --vpc-endpoint-type Gateway \
  --service-name com.amazonaws.$AWS_REGION.s3 --route-table-ids $RT_APP
```

**Confira:** no console, **VPC → Your VPCs → pokemart-vpc → Resource map** mostra 6 sub-redes, 3 tabelas de rotas, o Internet Gateway e o NAT.

## Passo 3. Security groups (firewall)

Só o ALB público aceita conexões da internet. Cada outra peça só aceita a peça que vem antes dela.

```bash
mksg() { aws ec2 create-security-group --group-name $1 --description "$2" --vpc-id $VPC_ID \
           --query GroupId --output text; }
SG_ALB=$(mksg $APP-alb "ALB publico")
SG_LLM_ALB=$(mksg $APP-llm-alb "ALB interno do LLM")
SG_ECS=$(mksg $APP-ecs "Instancias EC2 do cluster ECS")
SG_RDS=$(mksg $APP-rds "RDS PostgreSQL")

aws ec2 authorize-security-group-ingress --group-id $SG_ALB --ip-permissions \
  "IpProtocol=tcp,FromPort=80,ToPort=80,IpRanges=[{CidrIp=0.0.0.0/0}]"
aws ec2 authorize-security-group-ingress --group-id $SG_LLM_ALB --ip-permissions \
  "IpProtocol=tcp,FromPort=80,ToPort=80,UserIdGroupPairs=[{GroupId=$SG_ECS}]"
aws ec2 authorize-security-group-ingress --group-id $SG_ECS --ip-permissions \
  "IpProtocol=tcp,FromPort=32768,ToPort=65535,UserIdGroupPairs=[{GroupId=$SG_ALB}]" \
  "IpProtocol=tcp,FromPort=32768,ToPort=65535,UserIdGroupPairs=[{GroupId=$SG_LLM_ALB}]"
aws ec2 authorize-security-group-ingress --group-id $SG_RDS --ip-permissions \
  "IpProtocol=tcp,FromPort=5432,ToPort=5432,UserIdGroupPairs=[{GroupId=$SG_ECS}]"
```

**Confira:** `echo $SG_ALB $SG_LLM_ALB $SG_ECS $SG_RDS` mostra quatro IDs `sg-...`.

## Passo 4. Banco de dados (RDS)

O banco leva 10 a 20 minutos para ficar pronto. Este passo só **inicia** a criação; você continua nos passos 5 a 9 enquanto ele sobe.

```bash
# versão 16.x mais recente disponível
PG_VERSION=$(aws rds describe-db-engine-versions --engine postgres \
  --query 'DBEngineVersions[?starts_with(EngineVersion,`16.`)].EngineVersion' --output text | tr '\t' '\n' | sort -V | tail -1)
echo $PG_VERSION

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
  --no-publicly-accessible --backup-retention-period 7 --multi-az
```

A senha é criada e guardada pelo próprio RDS no **Secrets Manager**: ninguém a digita nem a vê.

**Confira:** a saída mostra `"DBInstanceStatus": "creating"`.

## Passo 5. Imagens no ECR

Constrói as duas imagens a partir do repositório e as envia para o ECR de Ohio. A do `chat-api` também serve para o `order-worker`. A do `llm` já leva o modelo `qwen2.5:7b` dentro (≈ 6 GiB), então o envio demora.

```bash
for r in chat-api llm; do
  aws ecr create-repository --repository-name $APP/$r --image-scanning-configuration scanOnPush=true
done

infra/scripts/push_image.sh $AWS_REGION $ECR/$APP/chat-api $IMAGE_TAG chatbot chatbot/Dockerfile
infra/scripts/push_image.sh $AWS_REGION $ECR/$APP/llm $IMAGE_TAG chatbot/llm chatbot/llm/Dockerfile \
  --build-arg LLM_MODEL=qwen2.5:7b --build-arg OLLAMA_THREADS=4
```

**Confira:** cada comando termina com `publicada: ...:v1`.

!!! note "Sem GPU"
    Use `--build-arg OLLAMA_THREADS=8` na imagem do `llm`.

## Passo 6. Fila, segredo do LLM e logs

```bash
# fila de mensagens com erro (DLQ) e fila principal: 3 tentativas antes de ir para a DLQ
DLQ_URL=$(aws sqs create-queue --queue-name $APP-order-events-dlq \
  --attributes MessageRetentionPeriod=1209600,SqsManagedSseEnabled=true --query QueueUrl --output text)
DLQ_ARN=$(aws sqs get-queue-attributes --queue-url $DLQ_URL --attribute-names QueueArn \
  --query Attributes.QueueArn --output text)
cat > queue-attrs.json <<EOF
{
  "VisibilityTimeout": "60",
  "ReceiveMessageWaitTimeSeconds": "20",
  "SqsManagedSseEnabled": "true",
  "RedrivePolicy": "{\"deadLetterTargetArn\":\"$DLQ_ARN\",\"maxReceiveCount\":\"3\"}"
}
EOF
QUEUE_URL=$(aws sqs create-queue --queue-name $APP-order-events --attributes file://queue-attrs.json \
  --query QueueUrl --output text)
QUEUE_ARN=$(aws sqs get-queue-attributes --queue-url $QUEUE_URL --attribute-names QueueArn \
  --query Attributes.QueueArn --output text)

# chave do LLM (o Ollama ignora, mas fica pronta para trocar de provedor sem mexer no código)
aws ssm put-parameter --name /$APP/llm-api-key --type SecureString --value ollama

# um grupo de logs por serviço no CloudWatch
for s in chat-api llm order-worker; do
  aws logs create-log-group --log-group-name /ecs/$APP/$s
  aws logs put-retention-policy --log-group-name /ecs/$APP/$s --retention-in-days 14
done
```

**Confira:** `echo $QUEUE_URL` mostra uma URL `https://sqs.us-east-2.amazonaws.com/...`.

## Passo 7. Permissões (IAM)

Agora o banco precisa estar pronto, porque a permissão de leitura do segredo usa o ARN dele.

```bash
aws rds wait db-instance-available --db-instance-identifier $APP-db     # espera o passo 4 terminar
DB_HOST=$(aws rds describe-db-instances --db-instance-identifier $APP-db \
  --query 'DBInstances[0].Endpoint.Address' --output text)
SECRET_ARN=$(aws rds describe-db-instances --db-instance-identifier $APP-db \
  --query 'DBInstances[0].MasterUserSecret.SecretArn' --output text)

cat > trust-ec2.json <<'EOF'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}
EOF
cat > trust-ecs-tasks.json <<'EOF'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ecs-tasks.amazonaws.com"},"Action":"sts:AssumeRole"}]}
EOF

# 1) role das máquinas EC2
aws iam create-role --role-name $APP-ecs-instance-role --assume-role-policy-document file://trust-ec2.json
aws iam attach-role-policy --role-name $APP-ecs-instance-role \
  --policy-arn arn:aws:iam::aws:policy/service-role/AmazonEC2ContainerServiceforEC2Role
aws iam attach-role-policy --role-name $APP-ecs-instance-role \
  --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
aws iam create-instance-profile --instance-profile-name $APP-ecs-instance-profile
aws iam add-role-to-instance-profile --instance-profile-name $APP-ecs-instance-profile \
  --role-name $APP-ecs-instance-role

# 2) role de execução: baixar imagens, escrever logs e ler os segredos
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

# 3) uma role por aplicação: só o chat-api publica na fila, só o worker consome
for s in chat-api order-worker llm; do
  aws iam create-role --role-name $APP-$s-task-role --assume-role-policy-document file://trust-ecs-tasks.json
done
aws iam put-role-policy --role-name $APP-chat-api-task-role --policy-name sqs-send --policy-document \
  "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":\"sqs:SendMessage\",\"Resource\":\"$QUEUE_ARN\"}]}"
aws iam put-role-policy --role-name $APP-order-worker-task-role --policy-name sqs-consume --policy-document \
  "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":[\"sqs:ReceiveMessage\",\"sqs:DeleteMessage\",\"sqs:ChangeMessageVisibility\",\"sqs:GetQueueAttributes\"],\"Resource\":\"$QUEUE_ARN\"}]}"
```

**Confira:** `echo $DB_HOST` termina em `.rds.amazonaws.com` e `echo $SECRET_ARN` começa com `arn:aws:secretsmanager:`.

## Passo 8. Load balancers

Dois ALBs: o **público** recebe os clientes; o **interno** liga o `chat-api` ao `llm`.

```bash
# público -> chat-api
ALB_ARN=$(aws elbv2 create-load-balancer --name $APP-alb --type application --scheme internet-facing \
  --subnets $PUB1 $PUB2 --security-groups $SG_ALB --query 'LoadBalancers[0].LoadBalancerArn' --output text)
aws elbv2 modify-load-balancer-attributes --load-balancer-arn $ALB_ARN \
  --attributes Key=idle_timeout.timeout_seconds,Value=600
TG_API_ARN=$(aws elbv2 create-target-group --name $APP-chat-api --protocol HTTP --port 8000 \
  --vpc-id $VPC_ID --target-type instance --health-check-path /health/ready \
  --health-check-interval-seconds 15 --healthy-threshold-count 2 --unhealthy-threshold-count 3 \
  --query 'TargetGroups[0].TargetGroupArn' --output text)
aws elbv2 modify-target-group-attributes --target-group-arn $TG_API_ARN \
  --attributes Key=deregistration_delay.timeout_seconds,Value=30
aws elbv2 create-listener --load-balancer-arn $ALB_ARN --protocol HTTP --port 80 \
  --default-actions Type=forward,TargetGroupArn=$TG_API_ARN
ALB_DNS=$(aws elbv2 describe-load-balancers --load-balancer-arns $ALB_ARN \
  --query 'LoadBalancers[0].DNSName' --output text)

# interno -> llm
LLM_ALB_ARN=$(aws elbv2 create-load-balancer --name $APP-llm-alb --type application --scheme internal \
  --subnets $APP1 $APP2 --security-groups $SG_LLM_ALB --query 'LoadBalancers[0].LoadBalancerArn' --output text)
aws elbv2 modify-load-balancer-attributes --load-balancer-arn $LLM_ALB_ARN \
  --attributes Key=idle_timeout.timeout_seconds,Value=900
TG_LLM_ARN=$(aws elbv2 create-target-group --name $APP-llm --protocol HTTP --port 11434 \
  --vpc-id $VPC_ID --target-type instance --health-check-path / \
  --health-check-interval-seconds 15 --healthy-threshold-count 2 --unhealthy-threshold-count 3 \
  --query 'TargetGroups[0].TargetGroupArn' --output text)
aws elbv2 create-listener --load-balancer-arn $LLM_ALB_ARN --protocol HTTP --port 80 \
  --default-actions Type=forward,TargetGroupArn=$TG_LLM_ARN
LLM_ALB_DNS=$(aws elbv2 describe-load-balancers --load-balancer-arns $LLM_ALB_ARN \
  --query 'LoadBalancers[0].DNSName' --output text)
echo "público: http://$ALB_DNS"
```

**Confira:** o `echo` mostra um endereço terminado em `.elb.amazonaws.com`. Ele ainda não responde: falta subir a aplicação.

## Passo 9. Cluster e máquinas

Duas frotas de máquinas: `general` (2 × t3.medium, para `chat-api` e `order-worker`) e `llm` (1 × g4dn.xlarge com GPU). Cada frota é um Auto Scaling Group ligado ao cluster por um Capacity Provider, que liga e desliga máquinas conforme as tasks precisam.

```bash
aws ecs create-cluster --cluster-name $CLUSTER --settings name=containerInsights,value=enabled

# imagens de máquina do ECS (comum e com driver de GPU), sempre a versão atual da região
AMI=$(aws ssm get-parameter --name /aws/service/ecs/optimized-ami/amazon-linux-2023/recommended/image_id \
  --query Parameter.Value --output text)
AMI_GPU=$(aws ssm get-parameter --name /aws/service/ecs/optimized-ami/amazon-linux-2023/gpu/recommended/image_id \
  --query Parameter.Value --output text)

mk_lt() {  # nome tipo disco_GiB ami
  printf '#!/bin/bash\necho "ECS_CLUSTER=%s" >> /etc/ecs/ecs.config\necho "ECS_ENABLE_GPU_SUPPORT=true" >> /etc/ecs/ecs.config\n' \
    $CLUSTER > userdata-$1.sh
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

mk_asg() {  # nome mín desejada máx
  aws autoscaling create-auto-scaling-group --auto-scaling-group-name $APP-$1 \
    --launch-template "LaunchTemplateName=$APP-$1,Version=\$Latest" \
    --min-size $2 --desired-capacity $3 --max-size $4 \
    --vpc-zone-identifier "$APP1,$APP2" --new-instances-protected-from-scale-in \
    --health-check-type EC2 --health-check-grace-period 180 \
    --tags "Key=Name,Value=$APP-$1,PropagateAtLaunch=true"
}
mk_asg general 2 2 4
mk_asg llm     1 1 2

mk_cp() {  # nome alvo_de_uso_%
  ASG_ARN=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names $APP-$1 \
    --query 'AutoScalingGroups[0].AutoScalingGroupARN' --output text)
  aws ecs create-capacity-provider --name $APP-$1-cp --auto-scaling-group-provider \
    "autoScalingGroupArn=$ASG_ARN,managedScaling={status=ENABLED,targetCapacity=$2,minimumScalingStepSize=1,maximumScalingStepSize=2,instanceWarmupPeriod=120},managedTerminationProtection=ENABLED,managedDraining=ENABLED"
}
mk_cp general 80
mk_cp llm     100
aws ecs put-cluster-capacity-providers --cluster $CLUSTER \
  --capacity-providers $APP-general-cp $APP-llm-cp \
  --default-capacity-provider-strategy capacityProvider=$APP-general-cp,weight=1
```

**Confira** (espere 3 a 5 minutos): `aws ecs describe-clusters --clusters $CLUSTER --query 'clusters[0].registeredContainerInstancesCount'` mostra **3**. Se ficar em 0 ou 2, veja "Se algo der errado" no final.

!!! note "Sem GPU"
    Troque a linha da frota `llm` por `mk_lt llm c6i.2xlarge 60 $AMI`.

## Passo 10. Task definitions

A task definition diz ao ECS qual imagem rodar, com quanta CPU e memória, quais variáveis e de onde vêm os segredos. São três, uma por serviço.

```bash
# variáveis do banco e da fila, iguais no chat-api e no worker
COMMON_ENV="{\"name\":\"DB_HOST\",\"value\":\"$DB_HOST\"},{\"name\":\"DB_PORT\",\"value\":\"5432\"},{\"name\":\"DB_NAME\",\"value\":\"pokemart\"},{\"name\":\"SQS_QUEUE_URL\",\"value\":\"$QUEUE_URL\"},{\"name\":\"AWS_REGION\",\"value\":\"$AWS_REGION\"},{\"name\":\"LOG_LEVEL\",\"value\":\"INFO\"}"
DB_SECRETS="{\"name\":\"DB_USER\",\"valueFrom\":\"$SECRET_ARN:username::\"},{\"name\":\"DB_PASSWORD\",\"valueFrom\":\"$SECRET_ARN:password::\"}"
logs() { echo "{\"logDriver\":\"awslogs\",\"options\":{\"awslogs-group\":\"/ecs/$APP/$1\",\"awslogs-region\":\"$AWS_REGION\",\"awslogs-stream-prefix\":\"ecs\"}}"; }
ROLE=arn:aws:iam::$ACCOUNT_ID:role/$APP

cat > td-chat-api.json <<EOF
{"family": "$APP-chat-api", "requiresCompatibilities": ["EC2"], "networkMode": "bridge",
 "taskRoleArn": "$ROLE-chat-api-task-role", "executionRoleArn": "$ROLE-task-exec-role",
 "containerDefinitions": [{
   "name": "chat-api", "image": "$ECR/$APP/chat-api:$IMAGE_TAG", "essential": true,
   "cpu": 256, "memoryReservation": 512, "memory": 768, "stopTimeout": 30,
   "portMappings": [{"containerPort": 8000, "hostPort": 0}],
   "environment": [$COMMON_ENV,
     {"name": "LLM_BASE_URL", "value": "http://$LLM_ALB_DNS/v1"},
     {"name": "LLM_MODEL", "value": "pokemart-llm"},
     {"name": "LLM_TIMEOUT_S", "value": "600"},
     {"name": "SEED_ON_STARTUP", "value": "false"}],
   "secrets": [$DB_SECRETS,
     {"name": "LLM_API_KEY", "valueFrom": "arn:aws:ssm:$AWS_REGION:$ACCOUNT_ID:parameter/$APP/llm-api-key"}],
   "healthCheck": {"command": ["CMD-SHELL", "python -c \"import urllib.request; urllib.request.urlopen('http://localhost:8000/health', timeout=2)\""],
     "interval": 15, "timeout": 5, "retries": 3, "startPeriod": 30},
   "logConfiguration": $(logs chat-api)}]}
EOF

cat > td-worker.json <<EOF
{"family": "$APP-order-worker", "requiresCompatibilities": ["EC2"], "networkMode": "bridge",
 "taskRoleArn": "$ROLE-order-worker-task-role", "executionRoleArn": "$ROLE-task-exec-role",
 "containerDefinitions": [{
   "name": "order-worker", "image": "$ECR/$APP/chat-api:$IMAGE_TAG", "essential": true,
   "command": ["python", "-m", "app.worker"],
   "cpu": 128, "memoryReservation": 256, "memory": 384, "stopTimeout": 30,
   "environment": [$COMMON_ENV],
   "secrets": [$DB_SECRETS],
   "healthCheck": {"command": ["CMD-SHELL", "python -c \"import os,sys,time; sys.exit(0 if time.time()-os.path.getmtime('/tmp/heartbeat')<120 else 1)\""],
     "interval": 30, "timeout": 5, "retries": 3, "startPeriod": 60},
   "logConfiguration": $(logs order-worker)}]}
EOF

cat > td-llm.json <<EOF
{"family": "$APP-llm", "requiresCompatibilities": ["EC2"], "networkMode": "bridge",
 "taskRoleArn": "$ROLE-llm-task-role", "executionRoleArn": "$ROLE-task-exec-role",
 "containerDefinitions": [{
   "name": "llm", "image": "$ECR/$APP/llm:$IMAGE_TAG", "essential": true,
   "cpu": 3072, "memoryReservation": 6144, "memory": 12288, "stopTimeout": 30,
   "resourceRequirements": [{"type": "GPU", "value": "1"}],
   "portMappings": [{"containerPort": 11434, "hostPort": 0}],
   "environment": [{"name": "OLLAMA_KEEP_ALIVE", "value": "-1"}, {"name": "OLLAMA_NUM_PARALLEL", "value": "1"}],
   "healthCheck": {"command": ["CMD-SHELL", "ollama list || exit 1"],
     "interval": 30, "timeout": 10, "retries": 3, "startPeriod": 60},
   "logConfiguration": $(logs llm)}]}
EOF

for f in td-chat-api.json td-worker.json td-llm.json; do
  aws ecs register-task-definition --cli-input-json file://$f --query 'taskDefinition.taskDefinitionArn' --output text
done
```

**Confira:** saem três ARNs terminados em `:1`. Se aparecer erro de JSON, rode `jq . td-chat-api.json` (e os outros) para achar a linha com problema.

!!! note "Sem GPU"
    No `td-llm.json`, apague a linha `resourceRequirements` e troque `"cpu": 3072` por `"cpu": 6144`.

## Passo 11. Carregar o catálogo e subir os serviços

Primeiro uma task avulsa cria as tabelas e carrega as cartas no banco. Depois sobem os três serviços.

```bash
SEED_TASK=$(aws ecs run-task --cluster $CLUSTER --task-definition $APP-chat-api \
  --capacity-provider-strategy capacityProvider=$APP-general-cp,weight=1 \
  --overrides '{"containerOverrides":[{"name":"chat-api","command":["python","-m","app.seed"]}]}' \
  --query 'tasks[0].taskArn' --output text)
aws ecs wait tasks-stopped --cluster $CLUSTER --tasks $SEED_TASK
aws ecs describe-tasks --cluster $CLUSTER --tasks $SEED_TASK --query 'tasks[0].containers[0].exitCode'
```

**Confira:** a saída é `0`. Se não for, `aws logs tail /ecs/$APP/chat-api --since 15m` mostra o motivo (quase sempre é o security group do banco ou o `DB_HOST`).

```bash
DEPLOY="maximumPercent=200,minimumHealthyPercent=100,deploymentCircuitBreaker={enable=true,rollback=true}"

aws ecs create-service --cluster $CLUSTER --service-name llm \
  --task-definition $APP-llm --desired-count 1 \
  --capacity-provider-strategy capacityProvider=$APP-llm-cp,weight=1 \
  --load-balancers targetGroupArn=$TG_LLM_ARN,containerName=llm,containerPort=11434 \
  --health-check-grace-period-seconds 120 --deployment-configuration "$DEPLOY"

aws ecs create-service --cluster $CLUSTER --service-name chat-api \
  --task-definition $APP-chat-api --desired-count 2 \
  --capacity-provider-strategy capacityProvider=$APP-general-cp,weight=1 \
  --load-balancers targetGroupArn=$TG_API_ARN,containerName=chat-api,containerPort=8000 \
  --health-check-grace-period-seconds 60 --deployment-configuration "$DEPLOY" \
  --placement-strategy type=spread,field=attribute:ecs.availability-zone type=binpack,field=memory

aws ecs create-service --cluster $CLUSTER --service-name order-worker \
  --task-definition $APP-order-worker --desired-count 1 \
  --capacity-provider-strategy capacityProvider=$APP-general-cp,weight=1 \
  --deployment-configuration "$DEPLOY"

aws ecs wait services-stable --cluster $CLUSTER --services chat-api llm order-worker
```

**Confira:** o último comando volta sem erro (pode levar até 10 minutos, porque a máquina com GPU precisa baixar a imagem de ≈ 6 GiB).

## Passo 12. Testar

```bash
aws ecs describe-services --cluster $CLUSTER --services chat-api llm order-worker \
  --query 'services[].[serviceName,runningCount,desiredCount]' --output text
curl -s http://$ALB_DNS/health/ready
curl -s "http://$ALB_DNS/api/cards?q=charizard" | head -c 300; echo
aws logs tail /ecs/$APP/llm --since 30m | grep -i "inference compute"
echo "abra no navegador: http://$ALB_DNS"
```

**Confira:**

- `chat-api 2 2`, `llm 1 1`, `order-worker 1 1`;
- `{"status":"ready"}` e cartas em JSON;
- a linha do `llm` mostra `library=cuda` (o modelo está na GPU; `library=cpu` quer dizer que não achou a GPU).

Por fim, abra o endereço no navegador, peça cartas do Charizard, peça um orçamento e feche um pedido com nome e e-mail. Com o número do pedido (`PKM-...`):

```bash
curl -s http://$ALB_DNS/api/orders/PKM-XXXXXXXX | jq .status     # "CONFIRMED" segundos depois
```

O pedido nasce `PENDING` e vira `CONFIRMED` quando o `order-worker` processa a mensagem da fila: a jornada inteira (conversa → banco → fila → worker) está funcionando.

# Depois do deploy

## O que ainda falta para a nota

O passo a passo acima coloca a aplicação no ar. A rubrica ainda pede itens que estão no guia completo:

| Item | Seção do guia completo |
|---|---|
| Alarmes e painel no CloudWatch | 4.13 |
| Auto scaling das tasks (1º nível de elasticidade) | 4.14 |
| Demonstrações: escalar, drenar e trocar máquinas, derrubar task e instância, DLQ | Parte 5 |
| Recriar tudo com Terraform em São Paulo | Parte 6 |

## Desligar para não gastar

Pausa de algumas horas (NAT, ALBs e RDS continuam cobrando, mas as máquinas param):

```bash
for s in chat-api llm order-worker; do aws ecs update-service --cluster $CLUSTER --service $s --desired-count 0 > /dev/null; done
for f in general llm; do aws autoscaling update-auto-scaling-group --auto-scaling-group-name $APP-$f --min-size 0 --desired-capacity 0; done
```

Para religar, volte os ASGs (`general` 2, `llm` 1) e os serviços (`chat-api` 2, `llm` 1, `order-worker` 1) com os mesmos comandos. Para apagar tudo de vez, siga a ordem da seção 8.2 do guia completo.

## Se algo der errado

| Sintoma | O que fazer |
|---|---|
| Cluster com menos de 3 máquinas (passo 9) | `aws autoscaling describe-scaling-activities --auto-scaling-group-name $APP-llm --max-items 3`. `VcpuLimitExceeded` = falta a cota de GPU: peça ou siga os quadros "Sem GPU" |
| Task parada em `PENDING` | `aws ecs describe-services --cluster $CLUSTER --services llm --query 'services[0].events[:5].message'` mostra o motivo, em geral falta de máquina com espaço livre |
| `CannotPullContainerError` | A imagem não está no ECR (refaça o passo 5) ou falta a rota do NAT (passo 2) |
| `unable to pull secrets` | Erro na política `read-secrets` do passo 7 |
| ALB responde `502`/`503` | `aws elbv2 describe-target-health --target-group-arn $TG_API_ARN` mostra se as tasks estão saudáveis; veja os logs com `aws logs tail /ecs/$APP/chat-api --since 15m` |
| Respostas do chat demoram minutos | O modelo está rodando na CPU: confira a AMI de GPU no passo 9 e o `resourceRequirements` no passo 10 |
