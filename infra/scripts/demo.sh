#!/usr/bin/env bash
# Demonstrações da Parte 5 do guia (escala, ciclo de vida, falhas, mensageria),
# adaptadas ao deploy real em us-east-2: serviços chat-api e order-worker, LLM na
# API da NVIDIA, ALB ProjELB, banco database-projeto.
# Para o ambiente do Terraform em São Paulo:
#   AWS_REGION=sa-east-1 ALB_NAME=pokemart TG_NAME=pokemart-api DB_ID=pokemart-db infra/scripts/demo.sh <cenário>
#
# Deixe um terminal com "demo.sh monitor" e rode os cenários em outro.
# uso: infra/scripts/demo.sh <cenário> [args]   (sem argumentos lista os cenários)
set -euo pipefail

export AWS_REGION=${AWS_REGION:-us-east-2}
export AWS_DEFAULT_REGION=$AWS_REGION
export AWS_PAGER=""
APP=pokemart
CLUSTER=pokemart
DB_ID=${DB_ID:-database-projeto}
ALB_NAME=${ALB_NAME:-ProjELB}
TG_NAME=${TG_NAME:-ProjectGroup}
DIR=$(cd "$(dirname "$0")" && pwd)

ALB_DNS=$(aws elbv2 describe-load-balancers --names $ALB_NAME --query 'LoadBalancers[0].DNSName' --output text)
QUEUE_URL=$(aws sqs get-queue-url --queue-name $APP-order-events --query QueueUrl --output text)
DLQ_URL=$(aws sqs get-queue-url --queue-name $APP-order-events-dlq --query QueueUrl --output text)

titulo() { printf '\n\e[1m== %s\e[0m\n' "$*"; }
servicos() {
  aws ecs describe-services --cluster $CLUSTER --services chat-api order-worker \
    --query 'services[].[serviceName,runningCount,desiredCount,pendingCount]' --output text \
    | awk '{printf "  %-13s rodando %s / desejado %s / pendente %s\n", $1, $2, $3, $4}'
}
frota() {
  aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names $APP-general \
    --query 'AutoScalingGroups[0].[DesiredCapacity,length(Instances)]' --output text \
    | awk '{printf "  ASG: desejado %s, instâncias %s\n", $1, $2}'
  echo "  registradas no cluster: $(aws ecs describe-clusters --clusters $CLUSTER --query 'clusters[0].registeredContainerInstancesCount' --output text)"
}
eventos() { aws ecs describe-services --cluster $CLUSTER --services ${1:-chat-api} --query 'services[0].events[:5].[createdAt,message]' --output text | sed 's/^/  /'; }
chat() {  # mensagem [conversation_id] [message_id]
  jq -nc --arg m "$1" --arg c "${2:-}" --arg i "${3:-}" \
    '{message:$m} + (if $c != "" then {conversation_id:$c} else {} end) + (if $i != "" then {message_id:$i} else {} end)' \
  | curl -s -m 120 -X POST "http://$ALB_DNS/api/chat" -H 'content-type: application/json' -d @-
}
novo_pedido() {  # conversa de venda até o pedido; deixa o número em $order
  local r conv
  r=$(chat "Oi! Vocês têm o Charizard ex Double Rare da coleção 151?"); conv=$(jq -r .conversation_id <<<"$r")
  echo "  Ash: $(jq -r '.reply[:200]' <<<"$r")..."
  chat "Quero 1 unidade. Quanto fica?" "$conv" >/dev/null
  r=$(chat "Pode fechar. Meu nome é Cliente Demo, email demo@example.com. Confirmo o pedido." "$conv")
  order=$(jq -r '.order_ids[0] // empty' <<<"$r")
  [[ -n $order ]] || { echo "  o modelo não criou o pedido; resposta: $(jq -r .reply <<<"$r")"; exit 1; }
  echo "  pedido: $order"
}
set_llm_url() {  # registra nova revisão do chat-api com outro LLM_BASE_URL e faz o deploy
  local td tmp
  tmp=$(mktemp)
  td=$(aws ecs describe-services --cluster $CLUSTER --services chat-api --query 'services[0].taskDefinition' --output text)
  aws ecs describe-task-definition --task-definition "$td" --query taskDefinition --output json \
    | jq --arg u "$1" --arg t "$2" '{family, taskRoleArn, executionRoleArn, networkMode, requiresCompatibilities, containerDefinitions}
        | .containerDefinitions[0].environment |= map(if .name == "LLM_BASE_URL" then .value = $u elif .name == "LLM_TIMEOUT_S" then .value = $t else . end)' \
    > "$tmp"
  td=$(aws ecs register-task-definition --cli-input-json "file://$tmp" --query taskDefinition.taskDefinitionArn --output text)
  rm -f "$tmp"
  aws ecs update-service --cluster $CLUSTER --service chat-api --task-definition "$td" --query service.taskDefinition --output text
  echo "aguardando o deploy terminar..."
  aws ecs wait services-stable --cluster $CLUSTER --services chat-api
}

case ${1:-} in
monitor)  # disponibilidade: 1 requisição por segundo no catálogo (não depende do LLM)
  # Resolve o DNS do ALB a cada 30 s e fixa o IP no curl (--resolve): sem isso,
  # uma demora do resolvedor local (até 5 s) aparece como falha do site.
  i=0
  while true; do
    if (( i++ % 30 == 0 )); then ip=$(getent ahostsv4 "$ALB_DNS" | awk 'NR==1 {print $1}'); fi
    printf "%s  " "$(date +%T)"
    curl -s -o /dev/null -m 5 --resolve "$ALB_DNS:80:$ip" -w "%{http_code}  %{time_total}s\n" "http://$ALB_DNS/api/cards?limit=1" \
      || echo "  <- sem resposta"
    sleep 1
  done ;;

estado)  # visão rápida de serviços, frota e alvos do ALB
  titulo "Serviços"; servicos
  titulo "Frota"; frota
  titulo "Alvos do ALB"
  aws elbv2 describe-target-health --target-group-arn "$(aws elbv2 describe-target-groups --names $TG_NAME --query 'TargetGroups[0].TargetGroupArn' --output text)" \
    --query 'TargetHealthDescriptions[].[Target.Id,Target.Port,TargetHealth.State]' --output text | sed 's/^/  /' ;;

jornada)  # 5.1: conversa -> pedido no RDS -> evento no SQS -> worker confirma
  titulo "Conversa de venda"
  novo_pedido
  titulo "Status logo após criar"; curl -s "http://$ALB_DNS/api/orders/$order" | jq -c '{order_id, status, total_brl}'
  sleep 15
  titulo "Status depois do worker"; curl -s "http://$ALB_DNS/api/orders/$order" | jq -c '{order_id, status, total_brl}'
  aws logs tail /ecs/$APP/order-worker --since 5m | grep "$order" | tail -2 | cut -c1-250
  echo "  use este número em: demo.sh duplicidade $order" ;;

idempotencia)  # 5.1 passo 4: mesmo message_id duas vezes -> replayed, sem chamar o LLM de novo
  id="demo-$(date +%s)"
  titulo "1º envio"; chat "oi" "" "$id" | jq -c '{conversation_id, replayed}'
  titulo "2º envio, mesmo message_id"; time (chat "oi" "" "$id" | jq -c '{conversation_id, replayed}') ;;

carga)  # 5.2 nível 1: carga no catálogo faz o chat-api escalar (2 -> 3+ tasks)
  conc=${2:-40}; dur=${3:-300}
  titulo "Antes"; servicos
  python3 "$DIR/carga.py" "http://$ALB_DNS/api/cards?limit=5" "$conc" "$dur"
  titulo "Depois"; servicos
  titulo "Atividades de escala do chat-api"
  aws application-autoscaling describe-scaling-activities --service-namespace ecs --resource-id service/$CLUSTER/chat-api \
    --max-items 5 --query 'ScalingActivities[].[StartTime,Description]' --output text | sed 's/^/  /' ;;

capacidade)  # 5.2 nível 2: exige mais tasks do que a frota comporta -> o capacity provider sobe o ASG
  n=${2:-10}
  aws application-autoscaling register-scalable-target --service-namespace ecs --resource-id service/$CLUSTER/chat-api \
    --scalable-dimension ecs:service:DesiredCount --min-capacity "$n" --max-capacity "$n"
  echo "chat-api fixado em $n tasks. Acompanhe (Ctrl+C para sair; depois rode: demo.sh normal):"
  while true; do titulo "$(date +%T)"; servicos; frota; sleep 20; done ;;

normal)  # volta a escala do chat-api para 2..8 (o scale-in das instâncias leva ~15 min)
  aws application-autoscaling register-scalable-target --service-namespace ecs --resource-id service/$CLUSTER/chat-api \
    --scalable-dimension ecs:service:DesiredCount --min-capacity 2 --max-capacity 8
  servicos ;;

drenar)  # 5.3: drenagem -> substituição de uma instância, sem erro para o cliente
  # A instância com mais tasks: drenar uma vazia não mostra nada.
  read -r ci iid n < <(aws ecs describe-container-instances --cluster $CLUSTER \
    --container-instances $(aws ecs list-container-instances --cluster $CLUSTER --status ACTIVE --query 'containerInstanceArns' --output text) \
    --query 'containerInstances[].[containerInstanceArn,ec2InstanceId,runningTasksCount]' --output text | sort -k3 -nr | head -1)
  titulo "Drenando $iid ($n tasks)"
  aws ecs update-container-instances-state --cluster $CLUSTER --container-instances "$ci" --status DRAINING >/dev/null
  while :; do
    n=$(aws ecs describe-container-instances --cluster $CLUSTER --container-instances "$ci" --query 'containerInstances[0].runningTasksCount' --output text)
    echo "  $(date +%T) tasks ainda na instância: $n"; [[ $n -eq 0 ]] && break; sleep 10
  done
  titulo "Substituindo $iid pelo ASG"
  aws autoscaling set-instance-protection --auto-scaling-group-name $APP-general --instance-ids "$iid" --no-protected-from-scale-in
  aws autoscaling terminate-instance-in-auto-scaling-group --instance-id "$iid" --no-should-decrement-desired-capacity \
    --query 'Activity.Description' --output text
  echo "  o ASG lança uma instância nova em 3 a 5 min: demo.sh estado" ;;

falha-task)  # 5.4: para uma task do chat-api; o ECS repõe e a outra réplica segura o tráfego
  task=$(aws ecs list-tasks --cluster $CLUSTER --service-name chat-api --query 'taskArns[0]' --output text)
  aws ecs stop-task --cluster $CLUSTER --task "$task" --reason "demo: falha de task" --query 'task.lastStatus' --output text
  sleep 30; titulo "Eventos do serviço"; eventos chat-api; servicos ;;

falha-instancia)  # 5.5: derruba uma instância sem drenagem; dados continuam no RDS
  # A instância ACTIVE com mais tasks: derrubar uma vazia não mostra nada.
  read -r iid n < <(aws ecs describe-container-instances --cluster $CLUSTER \
    --container-instances $(aws ecs list-container-instances --cluster $CLUSTER --status ACTIVE --query 'containerInstanceArns' --output text) \
    --query 'containerInstances[].[ec2InstanceId,runningTasksCount]' --output text | sort -k2 -nr | head -1)
  titulo "Terminando $iid ($n tasks) sem drenagem"
  aws ec2 terminate-instances --instance-ids "$iid" --query 'TerminatingInstances[0].CurrentState.Name' --output text
  echo "  esperado: alguns 502/503 no monitor por até ~45 s; depois tudo 200. Acompanhe com: demo.sh estado" ;;

failover-db)  # 5.6: exige Multi-AZ; o endpoint passa para a réplica em 60-120 s
  [[ $(aws rds describe-db-instances --db-instance-identifier $DB_ID --query 'DBInstances[0].MultiAZ' --output text) == True ]] \
    || { echo "o banco não está em Multi-AZ: o failover não é possível"; exit 1; }
  aws rds reboot-db-instance --db-instance-identifier $DB_ID --force-failover --query 'DBInstance.DBInstanceStatus' --output text
  echo "  acompanhe no monitor; depois confira um pedido: curl http://$ALB_DNS/api/orders/PKM-..." ;;

duplicidade)  # 5.7: o mesmo evento entregue de novo é ignorado pelo worker (idempotente)
  order=${2:?uso: demo.sh duplicidade PKM-XXXXXXXX}
  aws sqs send-message --queue-url "$QUEUE_URL" --message-body "{\"type\":\"order.created\",\"data\":{\"order_id\":\"$order\",\"total_brl\":1}}" --query MessageId --output text
  sleep 25; aws logs tail /ecs/$APP/order-worker --since 2m | grep order_already_processed | tail -1 | cut -c1-250
  curl -s "http://$ALB_DNS/api/orders/$order" | jq -c '{order_id, status, total_brl}' ;;

dlq)  # 5.7: mensagem inválida -> 3 tentativas -> DLQ -> alarme pokemart-dlq-not-empty
  aws sqs send-message --queue-url "$QUEUE_URL" --message-body 'isto-nao-e-json' --query MessageId --output text
  echo "  com visibilidade de 60 s, as 3 tentativas levam ~3 min"
  for _ in $(seq 24); do
    n=$(aws sqs get-queue-attributes --queue-url "$DLQ_URL" --attribute-names ApproximateNumberOfMessages --query Attributes.ApproximateNumberOfMessages --output text)
    echo "  $(date +%T) mensagens na DLQ: $n"; [[ $n -ge 1 ]] && break; sleep 15
  done
  aws logs tail /ecs/$APP/order-worker --since 6m | grep worker_message_failed | tail -3 | cut -c1-250
  echo "  em 2-3 min o alarme pokemart-dlq-not-empty vai para ALARM. Para limpar depois: demo.sh limpar-dlq" ;;

limpar-dlq)
  aws sqs purge-queue --queue-url "$DLQ_URL" && echo "DLQ esvaziada" ;;

worker-parado)  # 5.7 falha parcial: pedidos ficam PENDING na fila, sem perda nem duplicação
  aws ecs update-service --cluster $CLUSTER --service order-worker --desired-count 0 --query 'service.desiredCount' --output text
  echo "  crie pedidos pelo chat; eles ficam PENDING e a fila cresce. Depois: demo.sh worker-volta" ;;

worker-volta)
  aws ecs update-service --cluster $CLUSTER --service order-worker --desired-count 1 --query 'service.desiredCount' --output text
  echo "  a fila esvazia e os pedidos viram CONFIRMED" ;;

evento-perdido)  # 5.7 falha parcial: o evento do pedido se perde; a reconciliação do worker confirma mesmo assim
  titulo "Worker parado e pedido novo"
  aws ecs update-service --cluster $CLUSTER --service order-worker --desired-count 0 --query 'service.desiredCount' --output text >/dev/null
  aws ecs wait services-stable --cluster $CLUSTER --services order-worker
  novo_pedido
  titulo "Evento perdido: fila esvaziada antes de o worker ler"
  aws sqs purge-queue --queue-url "$QUEUE_URL"
  curl -s "http://$ALB_DNS/api/orders/$order" | jq -c '{order_id, status}'
  titulo "Worker de volta; a reconciliação confirma pedidos PENDING com mais de 5 min"
  aws ecs update-service --cluster $CLUSTER --service order-worker --desired-count 1 --query 'service.desiredCount' --output text >/dev/null
  for _ in $(seq 40); do
    st=$(curl -s "http://$ALB_DNS/api/orders/$order" | jq -r .status)
    echo "  $(date +%T) $order: $st"; [[ $st == CONFIRMED ]] && break; sleep 20
  done
  aws logs tail /ecs/$APP/order-worker --since 15m | grep -E "order_event_missing|order_confirmed" | grep "$order" | cut -c1-250 ;;

llm-fora)  # 5.7 dependência indisponível: o chat responde 503 amigável; catálogo e pedidos seguem
  set_llm_url "http://10.255.255.1/v1" 5
  titulo "Chat com o LLM fora"
  curl -s -m 60 -o /dev/null -w "  POST /api/chat -> HTTP %{http_code}\n" -X POST "http://$ALB_DNS/api/chat" -H 'content-type: application/json' -d '{"message":"oi"}'
  curl -s -m 10 -o /dev/null -w "  GET /api/cards -> HTTP %{http_code}\n" "http://$ALB_DNS/api/cards?limit=1"
  echo "  para voltar: demo.sh llm-volta" ;;

llm-volta)
  set_llm_url "https://integrate.api.nvidia.com/v1" 30
  r=$(chat "oi"); echo "  Ash: $(jq -r '.reply[:150]' <<<"$r")" ;;

*)
  echo "uso: $0 <cenário>"; echo
  grep -E '^[a-z-]+\)' "$0" | sed -E 's/^([a-z-]+)\)\s*#?\s*/  \1\t/' | column -t -s $'\t' ;;
esac
