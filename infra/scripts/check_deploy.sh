#!/usr/bin/env bash
# Confere se o deploy do Pokémart está completo e funcionando.
#   us-east-2 (padrão): etapa 1, rede/ALB/RDS criados pelo console (projeto-vpc,
#     ProjELB, ProjectGroup, database-projeto) + recursos pokemart-*.
#   outra região (ex.: AWS_REGION=sa-east-1): etapa 2, tudo criado pelo Terraform.
# O modelo roda fora da AWS, na API da NVIDIA; a chave fica em /pokemart/llm-api-key.
# Só faz leituras (describe/list/get): não cria, altera nem apaga nada.
set -u

export AWS_REGION=${AWS_REGION:-us-east-2}
export AWS_DEFAULT_REGION=$AWS_REGION
export AWS_PAGER=""
APP=pokemart
CLUSTER=pokemart
if [[ $AWS_REGION == us-east-2 ]]; then
  VPC_NAME=projeto-vpc; ALB_NAME=ProjELB; TG_NAME=ProjectGroup; DB_ID=database-projeto
  SUBNETS=(projeto-subnet-public1-us-east-2a projeto-subnet-public2-us-east-2b
           projeto-subnet-private1-us-east-2a projeto-subnet-private2-us-east-2b)
  SGS=("$APP-ecs" rds-ec2-1 "Web Security Group")
  PARAMS=(llm-api-key db-password)
  ROLE_PREFIX=$APP
else
  VPC_NAME=$APP-vpc; ALB_NAME=$APP; TG_NAME=$APP-api; DB_ID=$APP-db
  SUBNETS=()  # nomes levam a zona: conferidos por camada abaixo
  SGS=("$APP-alb" "$APP-ecs" "$APP-rds")
  PARAMS=(llm-api-key)  # a senha do banco é o segredo gerenciado pelo RDS
  ROLE_PREFIX=$APP-$AWS_REGION
fi

G=$'\e[32m'; R=$'\e[31m'; Y=$'\e[33m'; B=$'\e[1m'; N=$'\e[0m'
ok()    { echo "  ${G}✔${N} $*"; }
falta() { echo "  ${R}✘${N} $*"; }
aviso() { echo "  ${Y}!${N} $*"; }
secao() { echo; echo "${B}$*${N}"; }
# roda um comando aws e devolve a saída em texto; vazio ou "None" vira falha
q() { local out; out=$(aws "$@" --output text 2>/dev/null) || return 1; [[ -z $out || $out == None ]] && return 1; echo "$out"; }

secao "Acesso"
command -v aws >/dev/null || { falta "AWS CLI não instalada"; exit 1; }
ACCOUNT_ID=$(q sts get-caller-identity --query Account) \
  || { falta "AWS CLI sem credenciais válidas (as temporárias expiram: configure de novo)"; exit 1; }
ok "conta $ACCOUNT_ID, região $AWS_REGION"

secao "Rede"
if VPC_ID=$(q ec2 describe-vpcs --filters Name=tag:Name,Values=$VPC_NAME --query 'Vpcs[0].VpcId'); then
  ok "VPC $VPC_NAME ($VPC_ID)"
  for s in "${SUBNETS[@]}"; do
    q ec2 describe-subnets --filters Name=vpc-id,Values=$VPC_ID Name=tag:Name,Values=$s --query 'Subnets[0].SubnetId' >/dev/null \
      && ok "sub-rede $s" || falta "sub-rede $s"
  done
  if [[ ${#SUBNETS[@]} -eq 0 ]]; then
    for t in public app data; do
      ZONAS=$(q ec2 describe-subnets --filters Name=vpc-id,Values=$VPC_ID "Name=tag:Name,Values=$APP-$t-*" \
        --query 'Subnets[].AvailabilityZone' | tr '\t' '\n' | sort -u | tr '\n' ' ')
      [[ $(wc -w <<<"$ZONAS") -ge 2 ]] && ok "sub-redes $t em: $ZONAS" || falta "sub-redes $t em 2 zonas (${ZONAS:-nenhuma})"
    done
  fi
  q ec2 describe-nat-gateways --filter Name=vpc-id,Values=$VPC_ID Name=state,Values=available --query 'NatGateways[0].NatGatewayId' >/dev/null \
    && ok "NAT Gateway" || falta "NAT Gateway disponível"
else
  falta "VPC $VPC_NAME"
fi
for sg in "${SGS[@]}"; do
  q ec2 describe-security-groups --filters "Name=group-name,Values=$sg" --query 'SecurityGroups[0].GroupId' >/dev/null \
    && ok "security group $sg" || falta "security group $sg"
done

secao "Banco, segredos, fila e logs"
ST=$(q rds describe-db-instances --db-instance-identifier $DB_ID --query 'DBInstances[0].DBInstanceStatus') \
  && { [[ $ST == available ]] && ok "RDS $DB_ID: $ST" || aviso "RDS $DB_ID: $ST"; } || falta "RDS $DB_ID"
for p in "${PARAMS[@]}"; do
  q ssm describe-parameters --parameter-filters Key=Name,Values=/$APP/$p --query 'Parameters[0].Name' >/dev/null \
    && ok "parâmetro /$APP/$p" || falta "parâmetro SSM /$APP/$p"
done
if [[ $AWS_REGION != us-east-2 ]]; then
  SECRET=$(q rds describe-db-instances --db-instance-identifier $DB_ID --query 'DBInstances[0].MasterUserSecret.SecretArn') \
    && ok "senha do banco no Secrets Manager (gerenciada pelo RDS)" || falta "segredo gerenciado do RDS"
fi
# A imagem em uso precisa vir do ECR desta região (nunca do de outra).
if IMAGE=$(q ecs describe-task-definition --task-definition $APP-chat-api --query 'taskDefinition.containerDefinitions[0].image'); then
  REPO_TAG=${IMAGE#*/}
  if [[ $IMAGE != *".dkr.ecr.$AWS_REGION.amazonaws.com/"* ]]; then
    falta "imagem $IMAGE fora do ECR de $AWS_REGION"
  elif q ecr describe-images --repository-name "${REPO_TAG%:*}" --image-ids imageTag="${IMAGE##*:}" --query 'imageDetails[0].imageDigest' >/dev/null; then
    ok "imagem $REPO_TAG no ECR de $AWS_REGION"
  else
    falta "imagem $REPO_TAG não está no ECR"
  fi
else
  falta "task definition $APP-chat-api"
fi
for f in order-events order-events-dlq; do
  q sqs get-queue-url --queue-name $APP-$f --query QueueUrl >/dev/null && ok "fila SQS $APP-$f" || falta "fila SQS $APP-$f"
done
if DLQ=$(q sqs get-queue-url --queue-name $APP-order-events-dlq --query QueueUrl); then
  NDLQ=$(q sqs get-queue-attributes --queue-url $DLQ --attribute-names ApproximateNumberOfMessages --query Attributes.ApproximateNumberOfMessages)
  [[ ${NDLQ:-0} -eq 0 ]] && ok "DLQ vazia" || aviso "DLQ com $NDLQ mensagem(ns): pedidos que o worker não conseguiu processar"
fi
for s in chat-api order-worker; do
  [[ $(q logs describe-log-groups --log-group-name-prefix /ecs/$APP/$s --query 'logGroups[0].logGroupName') == /ecs/$APP/$s ]] \
    && ok "log group /ecs/$APP/$s" || falta "log group /ecs/$APP/$s"
done

secao "Permissões (IAM)"
for r in ecs-instance-role task-exec-role chat-api-task-role order-worker-task-role; do
  q iam get-role --role-name $ROLE_PREFIX-$r --query Role.RoleName >/dev/null && ok "role $ROLE_PREFIX-$r" || falta "role $ROLE_PREFIX-$r"
done

secao "Load balancer"
if ALB_DNS=$(q elbv2 describe-load-balancers --names $ALB_NAME --query 'LoadBalancers[0].DNSName'); then
  ok "ALB $ALB_NAME ($ALB_DNS)"
else
  falta "ALB $ALB_NAME"; ALB_DNS=""
fi
if TG=$(q elbv2 describe-target-groups --names $TG_NAME --query 'TargetGroups[0].TargetGroupArn'); then
  SAUDE=$(q elbv2 describe-target-health --target-group-arn $TG --query 'TargetHealthDescriptions[].TargetHealth.State' | tr '\t' ' ')
  [[ -n ${SAUDE:-} && $SAUDE != *unhealthy* ]] && ok "target group $TG_NAME: $SAUDE" || aviso "target group $TG_NAME: ${SAUDE:-sem alvos}"
else
  falta "target group $TG_NAME"
fi

secao "Cluster e serviços (ECS)"
N_INST=$(q ecs describe-clusters --clusters $CLUSTER --query 'clusters[0].registeredContainerInstancesCount') || N_INST=0
[[ $N_INST -ge 2 ]] && ok "cluster $CLUSTER com $N_INST máquinas" || falta "cluster $CLUSTER com $N_INST máquinas (esperado 2)"
for s in chat-api order-worker; do
  if [[ $(q ecs describe-services --cluster $CLUSTER --services $s --query 'services[0].status') == ACTIVE ]]; then
    read -r RUN DES < <(q ecs describe-services --cluster $CLUSTER --services $s --query 'services[0].[runningCount,desiredCount]')
    [[ $RUN -ge $DES && $DES -gt 0 ]] && ok "serviço $s rodando $RUN/$DES" || aviso "serviço $s rodando $RUN/$DES"
  else
    falta "serviço $s"
  fi
done

secao "Teste pelo endereço público"
if [[ -n $ALB_DNS ]]; then
  READY=$(curl -s -m 10 http://$ALB_DNS/health/ready || true)
  [[ $READY == *ready* ]] && ok "/health/ready: $READY" || falta "/health/ready não respondeu ready (${READY:-sem resposta})"
  [[ $(curl -s -m 10 "http://$ALB_DNS/api/cards?q=charizard") == *harizard* ]] \
    && ok "catálogo com cartas" || falta "catálogo vazio ou fora do ar"
  echo "  abra no navegador: http://$ALB_DNS"
fi
echo
