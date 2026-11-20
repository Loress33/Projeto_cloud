#!/usr/bin/env bash
# Partes do vídeo final, no ambiente de São Paulo (sa-east-1), seguindo o roteiro
# com a divisão por pessoa. Cada parte roda os comandos dela e, entre um passo e
# outro, mostra um quadro NA TELA com o que abrir e o que falar; Enter segue.
# Os cenários vêm do demo.sh; este script só os encadeia.
#
# Cada pessoa grava a sua parte na própria máquina (precisa de credenciais da
# conta). Deixe um 2º terminal com:  bash infra/scripts/video.sh monitor
#
# uso: bash infra/scripts/video.sh <parte> [PKM-XXXXXXXX]   (sem argumento lista as partes)
# Variáveis: SEM_PAUSA=1 não espera Enter; SEM_OHIO=0 faz o apply sem bloquear us-east-2.
set -uo pipefail

export AWS_REGION=sa-east-1 AWS_DEFAULT_REGION=sa-east-1 AWS_PAGER=""
export ALB_NAME=pokemart TG_NAME=pokemart-api DB_ID=pokemart-db
APP=pokemart
CLUSTER=pokemart
ASG=$APP-general
DIR=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$DIR/../.." && pwd)
TF_DIR=$ROOT/infra/envs/saopaulo
CONSOLE=https://$AWS_REGION.console.aws.amazon.com
REPO=https://github.com/Loress33/Projeto_cloud

B=$'\e[1m'; C=$'\e[36m'; Y=$'\e[33m'; G=$'\e[32m'; R=$'\e[31m'; N=$'\e[0m'
parte() { printf '\n%s%s\n  %s\n%s%s\n' "$B$C" "════════════════════════════════════════════════════════════" "$*" "════════════════════════════════════════════════════════════" "$N"; }
passo() { printf '\n%s▶ %s%s\n' "$B" "$*" "$N"; }
# Instruções para quem grava: o que abrir e o que falar. Uma linha por argumento.
tela()  { printf '\n%s┌─ NA TELA ──────────────────────────────────────────────────%s\n' "$Y" "$N"
          for l in "$@"; do printf '%s│%s %s\n' "$Y" "$N" "$l"; done
          printf '%s└────────────────────────────────────────────────────────────%s\n' "$Y" "$N"; }
pausa() { [[ ${SEM_PAUSA:-0} == 1 ]] && return; read -rp "${B}   [Enter para continuar]${N} " _; }
erro()  { echo "${R}✘ $*${N}" >&2; }
demo()  { "$DIR/demo.sh" "$@" || erro "demo.sh $1 terminou com erro (veja acima)"; }

precisa_aws() {
  for c in aws jq curl python3; do command -v $c >/dev/null || { erro "falta o comando $c"; exit 1; }; done
  aws sts get-caller-identity >/dev/null 2>&1 || { erro "AWS CLI sem credenciais válidas (as do SSO expiram: configure de novo)"; exit 1; }
}
precisa_ambiente() {
  precisa_aws
  ALB_DNS=$(aws elbv2 describe-load-balancers --names $ALB_NAME --query 'LoadBalancers[0].DNSName' --output text 2>/dev/null) \
    || { erro "o ambiente de São Paulo não está no ar: rode antes  bash $0 criacao"; exit 1; }
  URL=http://$ALB_DNS
}
servico() {  # nome -> "rodando desejado pendente"
  aws ecs describe-services --cluster $CLUSTER --services "$1" \
    --query 'services[0].[runningCount,desiredCount,pendingCount]' --output text
}
asg() {  # -> "desejado em_serviço máximo"
  aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names $ASG \
    --query 'AutoScalingGroups[0].[DesiredCapacity,length(Instances[?LifecycleState==`InService`]),MaxSize]' --output text
}
escala_api() {  # min max: limites do auto scaling do chat-api
  aws application-autoscaling register-scalable-target --service-namespace ecs --resource-id service/$CLUSTER/chat-api \
    --scalable-dimension ecs:service:DesiredCount --min-capacity "$1" --max-capacity "$2" >/dev/null
}
atividades_asg() {
  aws autoscaling describe-scaling-activities --auto-scaling-group-name $ASG --max-items ${1:-4} \
    --query 'Activities[].[StartTime,StatusCode,Description]' --output text | cut -c1-160 | sed 's/^/  /'
}
linha_estado() {
  local a1 a2 a3 w1 w2 f1 f2
  read -r a1 a2 a3 < <(servico chat-api); read -r w1 w2 _ < <(servico order-worker); read -r f1 f2 _ < <(asg)
  printf '  %s  chat-api %s/%s (pendente %s)   order-worker %s/%s   EC2: desejado %s, em serviço %s\n' \
    "$(date +%T)" "$a1" "$a2" "$a3" "$w1" "$w2" "$f1" "$f2"
}
# Pedido a acompanhar: o passado como argumento ou o último confirmado pelo worker
# (lido dos logs, então funciona em qualquer máquina, não só na de quem fez a parte 1).
pedido() {
  [[ -n ${1:-} ]] && { echo "$1"; return; }
  aws logs filter-log-events --log-group-name /ecs/$APP/order-worker --filter-pattern '"order_confirmed"' \
    --start-time $(( ($(date +%s) - 3 * 86400) * 1000 )) --query 'events[].message' --output text 2>/dev/null \
    | grep -o 'PKM-[0-9A-F]\{8\}' | tail -1
}
mostra_pedido() { curl -s "$URL/api/orders/$1" | jq -c '{order_id, status, total_brl, created_at}'; }

# ---------------------------------------------------------------------------
p_preparar() {
  parte "Preparação (antes de gravar)"
  precisa_aws
  "$DIR/check_deploy.sh"
  precisa_ambiente
  tela "Site: $URL" \
       "Painel do CloudWatch: $CONSOLE/cloudwatch/home?region=$AWS_REGION#dashboards/dashboard/$APP" \
       "ECS (cluster $CLUSTER): $CONSOLE/ecs/v2/clusters/$CLUSTER/services?region=$AWS_REGION" \
       "Auto Scaling group: $CONSOLE/ec2/home?region=$AWS_REGION#AutoScalingGroupDetails:id=$ASG;view=activity" \
       "RDS: $CONSOLE/rds/home?region=$AWS_REGION#database:id=$DB_ID;is-cluster=false" \
       "SQS: $CONSOLE/sqs/v3/home?region=$AWS_REGION#/queues" \
       "Num 2º terminal, visível nas partes 2 a 5:  bash infra/scripts/video.sh monitor" \
       "Ordem de gravação: grave a parte 3 (instâncias) ANTES da 2 (tasks). A carga da parte 2 pode" \
       "levar a frota ao máximo de 4, e aí a parte 3 não tem como mostrar o ASG subindo."
}

p_intro() {
  parte "0. Introdução: Daniel"
  precisa_ambiente
  tela "Mostre o diagrama: $REPO/blob/main/docs/img/arquitetura.svg" \
       "Depois a página do Ash: $URL" \
       "Fale: o grupo, a loja com o vendedor de IA, a arquitetura em São Paulo (ALB, chat-api e" \
       "order-worker no ECS sobre EC2, RDS Multi-AZ, SQS com DLQ, CloudWatch) e os seis pontos do vídeo."
}

p_mvp() {
  parte "1. Funcionamento do MVP: Daniel"
  precisa_ambiente
  tela "Chat em $URL:" \
       "   'Vocês têm o Charizard ex Double Rare da coleção 151?'" \
       "   'Quero 1 unidade, quanto fica?'" \
       "   'Pode fechar. Meu nome é Cliente Demo, email demo@example.com. Confirmo o pedido.'" \
       "Pedido: clique no número PKM-... para abrir o recibo (PENDING, logo depois CONFIRMED)." \
       "Fluxo assíncrono: a API publica order.created no SQS e o order-worker confirma." \
       "   Logs do worker: $CONSOLE/cloudwatch/home?region=$AWS_REGION#logsV2:log-groups/log-group/\$252Fecs\$252F$APP\$252Forder-worker" \
       "   SQS: $CONSOLE/sqs/v3/home?region=$AWS_REGION#/queues"
  pausa
  passo "A mesma jornada pela API: conversa -> pedido no RDS -> evento no SQS -> worker confirma"
  demo jornada
  pausa
  passo "Robustez: a mesma mensagem repetida devolve a resposta gravada, sem chamar o modelo"
  demo idempotencia
  tela "Fale: preço, desconto e estoque vêm do backend, nunca do modelo; a baixa de estoque é condicional;" \
       "o 2º envio voltou com replayed: true. O modelo é a API da NVIDIA (sem cota de GPU; em CPU ~54 s," \
       "pela API de 2 a 6 s)."
  local p; p=$(pedido)
  [[ -n $p ]] && echo "  pedido para a parte 5: $p (ela encontra sozinha o último pedido confirmado)"
}

p_tasks() {
  parte "2. Escalonamento das tasks: João"
  precisa_ambiente
  tela "Política: chat-api de 2 a 8 tasks por target tracking, requisições por target (30/min)" \
       "e CPU (60%); order-worker de 1 a 4 pelo tamanho da fila (10 mensagens visíveis por worker)." \
       "Abra as tasks do chat-api: $CONSOLE/ecs/v2/clusters/$CLUSTER/services/chat-api/tasks?region=$AWS_REGION" \
       "e o painel: $CONSOLE/cloudwatch/home?region=$AWS_REGION#dashboards/dashboard/$APP" \
       "A carga leva 5 min e o alarme mais 1 a 3: dá para acelerar na edição (avise 'acelerado')."
  pausa
  passo "Carga no chat-api: 40 conexões por 5 min no catálogo"
  demo carga 40 300
  passo "Esperando o scale-out (o alarme precisa de 3 minutos acima do alvo)"
  local i a1 a2
  for i in $(seq 16); do
    linha_estado; read -r a1 a2 _ < <(servico chat-api)
    (( a2 > 2 && a1 == a2 )) && break; sleep 15
  done
  tela "Mostre as tasks indo de 2 para 8 e o alarme TargetTracking-...-AlarmHigh em ALARM:" \
       "   $CONSOLE/cloudwatch/home?region=$AWS_REGION#alarmsV2:" \
       "Fale: no teste em degraus a escala levou ~6 min para reagir, e o gargalo real foi o banco" \
       "(~80 conexões); com o pool de 5+3 por task, os erros caíram de 786 para 15."
  pausa
  passo "Worker pela fila: 60.000 entregas duplicadas de um pedido existente"
  local p py=""
  p=$(pedido "${1:-}")
  for c in "${PYTHON:-}" "$ROOT/chatbot/.venv/bin/python" python3; do
    [[ -n $c ]] && "$c" -c 'import boto3' 2>/dev/null && { py=$c; break; }
  done
  if [[ -z $p ]]; then
    erro "nenhum pedido confirmado nos logs: rode a parte 1 antes ou passe o número (video.sh tasks PKM-...)"
  elif [[ -z $py ]]; then
    erro "o envio em massa precisa do boto3: python3 -m pip install --user boto3"
  else
    tela "SQS > $APP-order-events: a fila vai a 60.000 e o order-worker passa de 1 para 4." \
         "Fale: a vazão sobe de ~50 para ~190 mensagens/s; as cópias não mudam o pedido (idempotência)."
    export PYTHON=$py
    demo fila "$p" 60000
  fi
  passo "Voltando o chat-api a 2 tasks (o scale-in natural levaria ~15 min)"
  escala_api 2 2; escala_api 2 8
  aws ecs wait services-stable --cluster $CLUSTER --services chat-api; linha_estado
}

p_instancias() {
  parte "3. Escalonamento das instâncias EC2: Bernardo"
  precisa_ambiente
  local d0 c0 max n i a1 a2 d c
  read -r d0 c0 max < <(asg)
  tela "Como funciona: Launch Template + ASG de t3.small (2 a $max) + capacity provider com" \
       "managed scaling (alvo 80%), termination protection e drenagem gerenciada. A memória limita:" \
       "cabem 3 chat-api e 1 worker por instância (1913 MiB)." \
       "ASG, aba Atividade: $CONSOLE/ec2/home?region=$AWS_REGION#AutoScalingGroupDetails:id=$ASG;view=activity" \
       "ECS, aba Infraestrutura: $CONSOLE/ecs/v2/clusters/$CLUSTER/infrastructure?region=$AWS_REGION"
  if (( c0 >= max )); then
    echo "  A frota já está no máximo ($c0 de $max), provavelmente pela carga da parte 2. Atividades recentes:"
    atividades_asg
    echo "  Para mostrar uma subida, a frota precisa reduzir antes (só saem instâncias vazias; 15 a 25 min)."
    echo "  Esperando a redução, que também é escala de EC2: mostre a aba Atividade do ASG."
    for i in $(seq 120); do linha_estado; read -r _ c0 _ < <(asg); (( c0 < max )) && break; sleep 15; done
    (( c0 < max )) || { erro "a frota não reduziu; rode esta parte mais tarde"; return; }
  fi
  n=$(( 3 * c0 + 1 ))   # uma task a mais do que cabe nas instâncias atuais
  pausa
  passo "Inclusão: chat-api fixado em $n tasks, mas só cabem $(( 3 * c0 )) nas $c0 instâncias"
  escala_api "$n" "$n"
  for i in $(seq 60); do
    linha_estado; read -r a1 a2 _ < <(servico chat-api); read -r d c _ < <(asg)
    (( a1 == n && c > c0 )) && break; sleep 15
  done
  tela "Mostre as tasks em PROVISIONING esperando, o desejado do ASG indo de $c0 para $(( c0 + 1 ))" \
       "('Launching a new EC2 instance') e depois as $n tasks RUNNING."
  pausa
  passo "Devolvendo o chat-api aos limites normais (2 a 8)"
  escala_api 2 2; escala_api 2 8; linha_estado
  passo "Remoção: histórico do ASG"
  atividades_asg 8
  tela "Fale: com o binpack as tasks se concentram, sobram instâncias vazias, e só uma instância vazia" \
       "é removida. O scale-in leva ~15 min: mostre uma redução já registrada na aba Atividade" \
       "('Terminating EC2 instance'). O alvo de 80% deixa uma t3.small de folga, por isso as 6 tasks" \
       "novas da parte 2 subiram em 30 s sem esperar uma instância nascer (3 a 5 min)."
}

p_falhas() {
  parte "4. Substituição de componentes defeituosos: Lorenzo"
  precisa_ambiente
  tela "O monitor (video.sh monitor) fica visível a parte toda." \
       "Eventos do chat-api: $CONSOLE/ecs/v2/clusters/$CLUSTER/services/chat-api/events?region=$AWS_REGION" \
       "Alvos do ALB: $CONSOLE/ec2/home?region=$AWS_REGION#TargetGroups:" \
       "ASG, aba Atividade: $CONSOLE/ec2/home?region=$AWS_REGION#AutoScalingGroupDetails:id=$ASG;view=activity"
  pausa
  passo "Task: uma task do chat-api para; o ECS repõe e a réplica da outra zona segura o tráfego"
  demo falha-task
  tela "Monitor: 0 erros. Eventos: 'has stopped 1 running tasks' e 'has started 1 tasks'."
  pausa
  passo "Instância com drenagem: as tasks saem antes e o ASG troca a instância"
  demo drenar
  tela "Mostre a instância em DRAINING (ECS > Infraestrutura) e a troca na aba Atividade do ASG." \
       "Monitor: 0 erros."
  pausa
  passo "Instância derrubada sem aviso"
  demo falha-instancia
  local i d c a1 a2 w1 w2
  for i in $(seq 40); do
    sleep 15; linha_estado
    read -r d c _ < <(asg); read -r a1 a2 _ < <(servico chat-api); read -r w1 w2 _ < <(servico order-worker)
    # nos primeiros 90 s o ASG e o ECS ainda não perceberam a perda
    (( i >= 6 && c == d && a1 == a2 && w1 == w2 )) && break
  done
  demo estado
  tela "Monitor: alguns 502/timeout por ~23 s, até o ALB tirar o alvo morto; depois tudo 200." \
       "ASG: 'Launching a new EC2 instance ... in response to an unhealthy instance'." \
       "Fale: o health check passou de 15 s × 3 para 10 s × 2 e a janela caiu de ~35 s para ~23 s."
  pausa
  passo "Mensagem inválida na fila: 3 tentativas, depois DLQ e alarme (~3 min)"
  demo dlq
  tela "SQS > $APP-order-events-dlq com 1 mensagem: $CONSOLE/sqs/v3/home?region=$AWS_REGION#/queues" \
       "Alarme $APP-dlq-not-empty indo para ALARM: $CONSOLE/cloudwatch/home?region=$AWS_REGION#alarmsV2:" \
       "Fale: a mensagem ruim não trava a fila; depois de 3 falhas ela é isolada na DLQ e alguém é avisado."
  pausa
  demo limpar-dlq
  pausa
  passo "Dependência externa fora do ar: o modelo deixa de responder"
  demo llm-fora
  tela "Mande uma mensagem no chat do navegador: resposta amigável de indisponível (503)." \
       "O catálogo continua abrindo (200) e o monitor segue sem erros." \
       "Fale: o modelo é tratado como dependência que pode falhar; o resto da loja continua."
  pausa
  passo "Modelo de volta"
  demo llm-volta
  echo "  (o llm-fora registra task definitions pela CLI: o próximo terraform plan mostra a diferença)"
}

p_persistencia() {
  parte "5. Persistência de dados: Rafael"
  precisa_ambiente
  local p; p=$(pedido "${1:-}")
  [[ -n $p ]] || { erro "nenhum pedido confirmado nos logs: passe o número (video.sh persistencia PKM-...)"; exit 1; }
  tela "Onde está o estado: as tasks não guardam nada; conversas, catálogo, estoque e pedidos" \
       "ficam no RDS PostgreSQL Multi-AZ, em sub-redes sem rota para a internet, criptografado, com" \
       "backup de 7 dias e senha gerada pelo RDS no Secrets Manager." \
       "RDS: $CONSOLE/rds/home?region=$AWS_REGION#database:id=$DB_ID;is-cluster=false"
  passo "Banco"
  aws rds describe-db-instances --db-instance-identifier $DB_ID --query 'DBInstances[0].{
    motor:Engine, versao:EngineVersion, multi_az:MultiAZ, zona_primaria:AvailabilityZone,
    zona_standby:SecondaryAvailabilityZone, backup_dias:BackupRetentionPeriod,
    criptografado:StorageEncrypted, restauravel_ate:LatestRestorableTime}' --output table
  pausa
  passo "Prova: o pedido $p, criado na parte 1, depois de as tasks morrerem na parte 4"
  mostra_pedido "$p"
  tela "Fale: as tasks e uma instância inteira morreram e foram recriadas; o pedido continua CONFIRMED" \
       "com o mesmo total." \
       "Mensageria: fila criptografada; o worker só apaga a mensagem depois de processar; se o" \
       "evento se perder, a reconciliação confirma o pedido PENDING em 5 min e dispara um alarme."
  pausa
  passo "Trocando todas as tasks dos dois serviços (2 a 4 min) e consultando o pedido de novo"
    aws ecs update-service --cluster $CLUSTER --service chat-api --force-new-deployment --query service.serviceName --output text
    aws ecs update-service --cluster $CLUSTER --service order-worker --force-new-deployment --query service.serviceName --output text
    aws ecs wait services-stable --cluster $CLUSTER --services chat-api order-worker; linha_estado
    mostra_pedido "$p"
  pausa
  passo "Failover do banco para a outra zona (o banco fica fora de 60 a 120 s)"
    local host ip0 ip st
    host=$(aws rds describe-db-instances --db-instance-identifier $DB_ID --query 'DBInstances[0].Endpoint.Address' --output text)
    ip0=$(getent hosts "$host" | awk '{print $1}'); echo "  IP do primário antes: $ip0"
    demo failover-db
    for _ in $(seq 40); do
      sleep 10; st=$(aws rds describe-db-instances --db-instance-identifier $DB_ID --query 'DBInstances[0].DBInstanceStatus' --output text)
      ip=$(getent hosts "$host" | awk '{print $1}'); echo "  $(date +%T) banco: $st, IP: $ip"
      [[ $st == available && $ip != "$ip0" ]] && break
    done
    aws rds describe-db-instances --db-instance-identifier $DB_ID \
      --query 'DBInstances[0].[AvailabilityZone,SecondaryAvailabilityZone]' --output text | awk '{print "  primário agora em", $1, "(standby em", $2 ")"}'
    mostra_pedido "$p"
    tela "Monitor: 503 enquanto o banco troca de zona, depois 200 sozinho." \
         "RDS > Logs e eventos: 'Multi-AZ instance failover completed'." \
         "Fale: o pedido sobreviveu à troca do banco de zona; em Ohio o failover levou 44 s, com ~22 s de erros."
}

p_restaurar() {
  parte "Restaurar: desfaz o que uma parte interrompida deixou fora do normal"
  precisa_ambiente
  local cis url n w
  passo "Máquinas presas em drenagem"
  cis=$(aws ecs list-container-instances --cluster $CLUSTER --status DRAINING --query 'containerInstanceArns' --output text)
  if [[ -n $cis && $cis != None ]]; then
    aws ecs update-container-instances-state --cluster $CLUSTER --container-instances $cis --status ACTIVE >/dev/null \
      && echo "  voltaram a ACTIVE: $(wc -w <<<"$cis")"
  else
    echo "  nenhuma"
  fi
  passo "Modelo de IA"
  url=$(aws ecs describe-task-definition --task-definition "$(aws ecs describe-services --cluster $CLUSTER --services chat-api --query 'services[0].taskDefinition' --output text)" \
    --query "taskDefinition.containerDefinitions[0].environment[?name=='LLM_BASE_URL'].value | [0]" --output text)
  if [[ $url == https://integrate.api.nvidia.com/v1 ]]; then echo "  ok ($url)"; else echo "  apontando para $url: voltando"; demo llm-volta; fi
  passo "DLQ"
  n=$(aws sqs get-queue-attributes --queue-url "$(aws sqs get-queue-url --queue-name $APP-order-events-dlq --query QueueUrl --output text)" \
    --attribute-names ApproximateNumberOfMessages --query Attributes.ApproximateNumberOfMessages --output text)
  if (( n > 0 )); then demo limpar-dlq; else echo "  vazia"; fi
  passo "Escala e serviços"
  escala_api 2 8
  read -r _ w _ < <(servico order-worker)
  (( w == 0 )) && aws ecs update-service --cluster $CLUSTER --service order-worker --desired-count 1 --query service.desiredCount --output text >/dev/null
  echo "  aguardando os serviços estabilizarem..."
  aws ecs wait services-stable --cluster $CLUSTER --services chat-api order-worker
  demo estado
}

p_criacao() {
  parte "6. Criação completa em SP + encerramento: Rafael"
  precisa_aws
  command -v terraform >/dev/null || { erro "Terraform não instalado (precisa ≥ 1.11)"; exit 1; }
  command -v docker >/dev/null || { erro "o apply constrói a imagem: precisa do Docker"; exit 1; }
  local conta bucket t0
  conta=$(aws sts get-caller-identity --query Account --output text)
  bucket=pokemart-tfstate-$conta-$AWS_REGION
  if [[ -z ${TF_VAR_llm_api_key:-} ]]; then
    read -rsp "${B}   Chave da API da NVIDIA (não aparece na tela): ${N}" TF_VAR_llm_api_key; echo
    export TF_VAR_llm_api_key
  fi
  passo "Organização: módulos que não sabem a região e o ambiente que os compõe"
  ls "$ROOT/infra/modules" | sed 's/^/  modules\//'; ls "$TF_DIR" | sed 's/^/  envs\/saopaulo\//'
  tela "Abra no editor infra/modules e infra/envs/saopaulo. O que muda entre ambientes fica em" \
       "saopaulo.tfvars e backend.hcl; o estado fica num bucket S3 criado pelo bootstrap-state.sh."
  pausa
  passo "Nenhuma referência a Ohio, IDs ou conta no código"
  ( cd "$ROOT" && grep -rnEi "us-east-2|ami-[0-9a-f]{8}|vpc-[0-9a-f]{8}|sg-[0-9a-f]{8}|[0-9]{12}" infra --include=*.tf --include=*.tfvars ) \
    || echo "  ${G}✔ nenhuma${N}"
  aws s3api head-bucket --bucket "$bucket" 2>/dev/null || REGION=$AWS_REGION "$DIR/bootstrap-state.sh"
  cd "$TF_DIR" || exit 1
  terraform init -input=false -backend-config=backend.hcl -backend-config=bucket="$bucket" >/dev/null || { erro "terraform init falhou"; exit 1; }
  if aws elbv2 describe-load-balancers --names $ALB_NAME >/dev/null 2>&1; then
    echo "  ${Y}O ambiente já está no ar.${N} Para gravar a criação do zero é preciso destruir antes (~6 min)."
    local r; read -rp "${B}   Digite 'recriar' para destruir e criar de novo, ou Enter para só conferir: ${N}" r
    if [[ $r == recriar ]]; then
      passo "terraform destroy"
      t0=$SECONDS; terraform destroy -auto-approve -var-file=saopaulo.tfvars || { erro "destroy falhou"; exit 1; }
      echo "  destroy em $(( (SECONDS - t0) / 60 )) min"
    fi
  fi
  tela "Do zero: um só apply cria rede, banco, fila, IAM, ALB, ECR, constrói e" \
       "publica a imagem, sobe a frota, carrega o catálogo com uma task avulsa, sobe os serviços e a" \
       "observabilidade. Durante o apply, mostre os recursos aparecendo no console (VPC, RDS, ECR, ECS)."
  pausa
  passo "terraform apply $( [[ ${SEM_OHIO:-1} == 1 ]] && echo 'com toda chamada a us-east-2 negada (sem_ohio.sh)')"
  t0=$SECONDS
  if [[ ${SEM_OHIO:-1} == 1 ]]; then
    "$DIR/sem_ohio.sh" terraform apply -auto-approve -var-file=saopaulo.tfvars || { erro "apply falhou"; exit 1; }
  else
    terraform apply -auto-approve -var-file=saopaulo.tfvars || { erro "apply falhou"; exit 1; }
  fi
  echo "  apply em $(( (SECONDS - t0) / 60 )) min"
  passo "Provas"
  terraform output
  terraform plan -var-file=saopaulo.tfvars -input=false | tail -3
  "$DIR/check_deploy.sh"
  tela "Números do ciclo de 19/11: destroy de 106 recursos em 6 min 10 s; apply do zero de 108 recursos" \
       "em 18 min 57 s com us-east-2 bloqueado; plan depois: 'No changes'; varredura do código vazia." \
       "Encerramento: o MVP vende, tasks e instâncias escalam sozinhas, o que falha é substituído," \
       "os dados vivem no RDS, e o ambiente inteiro nasce de um único terraform apply. Obrigado!"
}

case ${1:-} in
  preparar)     p_preparar ;;
  intro)        p_intro ;;
  mvp)          p_mvp ;;
  tasks)        p_tasks "${2:-}" ;;
  instancias)   p_instancias ;;
  falhas)       p_falhas ;;
  persistencia) p_persistencia "${2:-}" ;;
  criacao)      p_criacao ;;
  monitor)      exec "$DIR/demo.sh" monitor ;;
  estado)       exec "$DIR/demo.sh" estado ;;
  restaurar)    p_restaurar ;;
  *) cat <<EOF
uso: bash $0 <parte>

  preparar      confere o ambiente e lista as abas do console para deixar abertas
  intro         0. Introdução (Daniel)
  mvp           1. Funcionamento do MVP (Daniel)
  tasks         2. Escalonamento das tasks (João)          [PKM-... opcional]
  instancias    3. Escalonamento das instâncias EC2 (Bernardo)
  falhas        4. Substituição de componentes defeituosos (Lorenzo)
  persistencia  5. Persistência de dados (Rafael)          [PKM-... opcional]
  criacao       6. Criação completa em SP + encerramento (Rafael)

  monitor       num 2º terminal durante a gravação (1 requisição/s ao site)
  estado        serviços, frota e alvos do ALB agora
  restaurar     depois de interromper uma parte: desfaz drenagem, modelo fora, DLQ e limites de escala

Grave a parte 3 antes da 2: a carga da parte 2 pode deixar a frota no máximo.
Sem PKM-..., as partes 2 e 5 usam o último pedido confirmado (lido dos logs do worker).
Roteiro com as falas: docs/Roteiro_Video.md
EOF
  ;;
esac
