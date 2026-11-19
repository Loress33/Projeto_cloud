#!/usr/bin/env bash
# Roda a carga do catálogo (python -m app.seed) como task avulsa do ECS e espera
# ela terminar. Usado pelo Terraform (terraform_data + local-exec) logo depois
# que o banco e o cluster existem. A carga é idempotente: rodar de novo não duplica.
#
# uso: run_seed.sh <região> <cluster> <task-definition> <capacity-provider>
set -euo pipefail
export AWS_PAGER=""

if [ $# -ne 4 ]; then
  echo "uso: $0 <região> <cluster> <task-definition> <capacity-provider>" >&2
  exit 2
fi
REGION=$1; CLUSTER=$2; TASK_DEF=$3; CP=$4

for attempt in 1 2 3 4 5; do
  TASK=$(aws ecs run-task --region "$REGION" --cluster "$CLUSTER" --task-definition "$TASK_DEF" \
    --capacity-provider-strategy "capacityProvider=$CP,weight=1" \
    --started-by terraform-seed --query 'tasks[0].taskArn' --output text)
  if [ -z "$TASK" ] || [ "$TASK" = None ]; then
    echo "run-task não iniciou a task de carga" >&2
    exit 1
  fi
  echo "carga do catálogo (tentativa $attempt): $TASK"

  # Com o cluster recém-criado a task espera as instâncias subirem e se
  # registrarem (PROVISIONING); o waiter desiste em 10 min, então repete até 30 min.
  for _ in 1 2 3; do
    aws ecs wait tasks-stopped --region "$REGION" --cluster "$CLUSTER" --tasks "$TASK" && break
  done

  read -r STATUS CODE REASON < <(aws ecs describe-tasks --region "$REGION" --cluster "$CLUSTER" --tasks "$TASK" \
    --query 'tasks[0].[lastStatus,containers[0].exitCode,stoppedReason]' --output text)
  if [ "$STATUS" = STOPPED ] && [ "$CODE" = 0 ]; then
    echo "carga concluída"
    exit 0
  fi
  echo "carga falhou: status=$STATUS exit=$CODE motivo=$REASON" >&2

  # Sem código de saída o container nem chegou a rodar: falha ao iniciar a task,
  # típica do primeiro apply, quando a política da role de execução acabou de
  # ser criada e o IAM ainda não propagou (AccessDenied ao ler o segredo).
  # Erro da própria carga (exit != 0) não se resolve repetindo.
  [ "$CODE" = None ] || exit 1
  sleep 20
done
exit 1
