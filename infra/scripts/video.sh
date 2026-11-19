#!/usr/bin/env bash
# Roteiro do vídeo de apresentação, no ambiente de São Paulo (sa-east-1).
# Cada parte roda os comandos e, entre eles, diz o que mostrar no navegador ou no
# console da AWS. Os cenários vêm do demo.sh; este script só os encadeia.
#
# Antes de gravar, deixe um 2º terminal com:  infra/scripts/video.sh monitor
#
# uso: infra/scripts/video.sh <parte>      (sem argumento lista as partes)
# Variáveis: SEM_PAUSA=1 não espera Enter entre os passos; SEM_OHIO=0 faz o apply
#            sem bloquear us-east-2 (se a sessão não for uma role SSO).
set -uo pipefail

export AWS_REGION=sa-east-1 AWS_DEFAULT_REGION=sa-east-1 AWS_PAGER=""
export ALB_NAME=pokemart TG_NAME=pokemart-api DB_ID=pokemart-db
APP=pokemart
CLUSTER=pokemart
ASG=$APP-general
DIR=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$DIR/../.." && pwd)
TF_DIR=$ROOT/infra/envs/saopaulo
PEDIDO_FILE=${TMPDIR:-/tmp}/pokemart-video-pedido
CONSOLE=https://$AWS_REGION.console.aws.amazon.com
[[ -x $ROOT/chatbot/.venv/bin/python ]] && export PYTHON=${PYTHON:-$ROOT/chatbot/.venv/bin/python}

B=$'\e[1m'; C=$'\e[36m'; Y=$'\e[33m'; G=$'\e[32m'; R=$'\e[31m'; N=$'\e[0m'
parte() { printf '\n%s%s\n  %s\n%s%s\n' "$B$C" "════════════════════════════════════════════════════════════" "$*" "════════════════════════════════════════════════════════════" "$N"; }
passo() { printf '\n%s▶ %s%s\n' "$B" "$*" "$N"; }
# Instruções para quem grava: o que abrir e o que falar. Uma linha por argumento.
tela()  { printf '\n%s┌─ NA TELA ──────────────────────────────────────────────────%s\n' "$Y" "$N"
          for l in "$@"; do printf '%s│%s %s\n' "$Y" "$N" "$l"; done
          printf '%s└────────────────────────────────────────────────────────────%s\n' "$Y" "$N"; }
pausa() { [[ ${SEM_PAUSA:-0} == 1 ]] && return; read -rp "${B}   [Enter para continuar]${N} " _; }
sim()   { local r; read -rp "${B}   $* [s/N] ${N}" r; [[ $r == [sSyY]* ]]; }
erro()  { echo "${R}✘ $*${N}" >&2; }
demo()  { "$DIR/demo.sh" "$@" || erro "demo.sh $1 terminou com erro (veja acima)"; }

precisa_aws() {
  for c in aws jq curl python3; do command -v $c >/dev/null || { erro "falta o comando $c"; exit 1; }; done
  aws sts get-caller-identity >/dev/null 2>&1 || { erro "AWS CLI sem credenciais válidas (as do SSO expiram: configure de novo)"; exit 1; }
}
precisa_ambiente() {
  precisa_aws
  ALB_DNS=$(aws elbv2 describe-load-balancers --names $ALB_NAME --query 'LoadBalancers[0].DNSName' --output text 2>/dev/null) \
    || { erro "o ambiente de São Paulo não está no ar: rode antes  $0 criacao"; exit 1; }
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
    --scalable-dimension ecs:service:DesiredCount --min-capacity "$1" --max-capacity "$2"
}
atividades_asg() {
  aws autoscaling describe-scaling-activities --auto-scaling-group-name $ASG --max-items 4 \
    --query 'Activities[].[StartTime,StatusCode,Description]' --output text | cut -c1-160 | sed 's/^/  /'
}
linha_estado() {
  local a1 a2 a3 w1 w2 f1 f2
  read -r a1 a2 a3 < <(servico chat-api); read -r w1 w2 _ < <(servico order-worker); read -r f1 f2 _ < <(asg)
  printf '  %s  chat-api %s/%s (pendente %s)   order-worker %s/%s   EC2: desejado %s, em serviço %s\n' \
    "$(date +%T)" "$a1" "$a2" "$a3" "$w1" "$w2" "$f1" "$f2"
}

# ---------------------------------------------------------------------------
p_mvp() {
  parte "1. Funcionamento do MVP  (~5 min)"
  precisa_ambiente
  tela "Abra no navegador: $URL" \
       "Mostre o catálogo (/#catalogo), abra uma carta e adicione à lista." \
       "No chat, converse com o Ash. Sugestão de falas:" \
       "   'Oi! Vocês têm o Charizard ex da coleção 151?'" \
       "   'Quero 2 unidades. Quanto fica?'" \
       "   'Pode fechar. Meu nome é Ana, email ana@example.com. Confirmo.'" \
       "Clique no número do pedido (PKM-...) para abrir o recibo." \
       "Fale: o Ash é um LLM (API da NVIDIA) que só usa preço/estoque do banco," \
       "via ferramentas (search_cards, calculate_quote, create_order)."
  pausa
  passo "A mesma jornada pela API: conversa -> pedido no RDS -> evento no SQS -> worker confirma"
  local out; out=$(mktemp)
  demo jornada | tee "$out"
  grep -o 'PKM-[0-9A-F]\{8\}' "$out" | head -1 > "$PEDIDO_FILE"; rm -f "$out"
  tela "O pedido nasce PENDING e o order-worker o confirma ao ler o evento order.created da fila." \
       "Console > CloudWatch > Log groups > /ecs/$APP/order-worker: procure o número do pedido" \
       "   $CONSOLE/cloudwatch/home?region=$AWS_REGION#logsV2:log-groups/log-group/\$252Fecs\$252F$APP\$252Forder-worker" \
       "Console > SQS > $APP-order-events (fila) e $APP-order-events-dlq (mensagens com erro)" \
       "   $CONSOLE/sqs/v3/home?region=$AWS_REGION#/queues"
  pausa
  passo "Idempotência: o mesmo envio repetido (retry do cliente ou do ALB) não chama o LLM de novo"
  demo idempotencia
  tela "O 2º envio volta com replayed: true em milissegundos, sem gerar outra resposta."
}

p_tasks() {
  parte "2. Escalonamento das tasks  (~10 min)"
  precisa_ambiente
  tela "Deixe o monitor (video.sh monitor) visível: a escala acontece sem erros." \
       "Console > ECS > pokemart > chat-api > aba Tarefas (atualize durante a carga):" \
       "   $CONSOLE/ecs/v2/clusters/$CLUSTER/services/chat-api/tasks?region=$AWS_REGION" \
       "Painel do CloudWatch (requisições, latência, tasks):" \
       "   $CONSOLE/cloudwatch/home?region=$AWS_REGION#dashboards/dashboard/$APP" \
       "Fale: chat-api escala de 2 a 8 tasks por requisições por alvo (30) e CPU (60%)." \
       "Se o ASG ganhar uma instância aqui, já é o capacity provider abrindo folga (parte 3)."
  pausa
  passo "Carga de 40 conexões por 6 min no catálogo"
  demo carga 40 360
  passo "Acompanhando o scale-out (o alarme chega com 1 a 3 min de atraso)"
  local i a1 a2
  for i in $(seq 16); do
    linha_estado; read -r a1 a2 _ < <(servico chat-api)
    (( a2 > 2 && a1 == a2 )) && break; sleep 15
  done
  aws application-autoscaling describe-scaling-activities --service-namespace ecs --resource-id service/$CLUSTER/chat-api \
    --max-items 3 --query 'ScalingActivities[].[StartTime,StatusCode,Description]' --output text | sed 's/^/  /'
  tela "Console > CloudWatch > Alarmes: TargetTracking-service/$CLUSTER/chat-api-AlarmHigh-... em ALARM" \
       "   $CONSOLE/cloudwatch/home?region=$AWS_REGION#alarmsV2:" \
       "Console > ECS > chat-api > aba Eventos: 'has started N tasks'" \
       "   $CONSOLE/ecs/v2/clusters/$CLUSTER/services/chat-api/events?region=$AWS_REGION"
  pausa
  if sim "Mostrar também o order-worker escalando pela fila do SQS (~5 min)?"; then
    local pedido; pedido=$(cat "$PEDIDO_FILE" 2>/dev/null)
    [[ -n $pedido ]] || { erro "sem pedido salvo: rode antes a parte mvp"; return; }
    tela "Console > SQS > $APP-order-events: mensagens disponíveis subindo e descendo." \
         "Fale: o worker escala de 1 a 4 pelo alvo de 10 mensagens por worker; as entregas" \
         "duplicadas do mesmo pedido são ignoradas (idempotência)."
    demo fila "$pedido" 6000
  fi
  passo "Voltando o chat-api a 2 tasks para a próxima parte (o scale-in natural leva ~15 min)"
  escala_api 2 2; escala_api 2 8
  aws ecs wait services-stable --cluster $CLUSTER --services chat-api; linha_estado
}

p_instancias() {
  parte "3. Escalonamento das instâncias EC2  (~10 min)"
  precisa_ambiente
  local d0 c0 max n i a1 a2 d c
  read -r d0 c0 max < <(asg)
  tela "Console > EC2 > Auto Scaling groups > $ASG > aba Atividade (histórico de escala):" \
       "   $CONSOLE/ec2/home?region=$AWS_REGION#AutoScalingGroupDetails:id=$ASG;view=activity" \
       "Console > ECS > pokemart > aba Infraestrutura: instâncias do capacity provider" \
       "   $CONSOLE/ecs/v2/clusters/$CLUSTER/infrastructure?region=$AWS_REGION" \
       "Fale: cada t3.small comporta 3 chat-api (a memória limita). O capacity provider" \
       "(managed scaling, alvo 80%) sobe o ASG quando as tasks não cabem, de 2 a $max instâncias."
  if (( c0 >= max )); then
    echo "  A frota já está no máximo ($c0 de $max), provavelmente pela carga da parte 2. Atividades recentes do ASG:"
    atividades_asg
    echo "  Para mostrar uma subida nova, a frota precisa reduzir antes (só saem instâncias vazias; 15 a 25 min)."
    sim "Esperar a redução (ela também é escala de EC2) e depois subir de novo?" || return
    for i in $(seq 120); do linha_estado; read -r _ c0 _ < <(asg); (( c0 < max )) && break; sleep 15; done
    (( c0 < max )) || { erro "a frota não reduziu; rode esta parte mais tarde"; return; }
  fi
  n=$(( 3 * c0 + 1 ))   # uma task a mais do que cabe nas instâncias atuais
  pausa
  passo "Fixando o chat-api em $n tasks: cabem só $(( 3 * c0 )) nas $c0 instâncias atuais"
  escala_api "$n" "$n"
  for i in $(seq 60); do
    linha_estado; read -r a1 a2 _ < <(servico chat-api); read -r d c _ < <(asg)
    (( a1 == n && c > c0 )) && break; sleep 15
  done
  tela "Mostre as tasks em PROVISIONING esperando a instância nova, e o ASG subindo de $c0 para $(( c0 + 1 ))" \
       "(aba Atividade: 'Launching a new EC2 instance')." \
       "CloudWatch > Alarmes: TargetTracking-$ASG-AlarmHigh (CapacityProviderReservation)."
  pausa
  passo "Devolvendo o chat-api aos limites normais (2 a 8)"
  escala_api 2 2; escala_api 2 8; linha_estado
  atividades_asg
  tela "A instância que sobrar vazia é removida em 15 a 25 min (managed termination protection:" \
       "nunca sai uma instância com tasks). Se der tempo, mostre essa remoção na aba Atividade."
}

p_falhas() {
  parte "4. Substituição de componentes defeituosos  (~8 min)"
  precisa_ambiente
  tela "O monitor (video.sh monitor) precisa estar visível durante toda esta parte." \
       "Console > EC2 > Target groups > $TG_NAME > aba Destinos (alvos healthy/draining/unhealthy):" \
       "   $CONSOLE/ec2/home?region=$AWS_REGION#TargetGroups:" \
       "Console > ECS > chat-api > aba Eventos:" \
       "   $CONSOLE/ecs/v2/clusters/$CLUSTER/services/chat-api/events?region=$AWS_REGION"
  pausa
  passo "a) Uma task do chat-api morre: o ECS repõe e a outra réplica segura o tráfego"
  demo falha-task
  tela "Monitor: tudo 200. Eventos do ECS: 'has stopped 1 running tasks' e 'has started 1 tasks'."
  pausa
  if sim "Mostrar a troca planejada de uma instância com drenagem (sem erros, ~5 min)?"; then
    demo drenar
    tela "Mostre a instância em DRAINING na aba Infraestrutura do ECS e a troca na aba Atividade do ASG."
    pausa
  fi
  passo "b) Uma instância EC2 morre sem aviso: o ALB tira o alvo, o ASG lança outra, o ECS repõe as tasks"
  demo falha-instancia
  local i d c a1 a2 w1 w2
  for i in $(seq 40); do
    sleep 15; linha_estado
    read -r d c _ < <(asg); read -r a1 a2 _ < <(servico chat-api); read -r w1 w2 _ < <(servico order-worker)
    # nos primeiros 90 s o ASG e o ECS ainda não perceberam a perda
    (( i >= 6 && c == d && a1 == a2 && w1 == w2 )) && break
  done
  demo estado
  tela "Monitor: alguns 502/timeout por ~35 s (o ALB precisa de 2 health checks falhos) e depois tudo 200." \
       "ASG > Atividade: 'Launching a new EC2 instance ... in response to an unhealthy instance'." \
       "   $CONSOLE/ec2/home?region=$AWS_REGION#AutoScalingGroupDetails:id=$ASG;view=activity" \
       "Fale: nada se perdeu porque as tasks não guardam estado; ele fica no RDS (próxima parte)."
}

p_persistencia() {
  parte "5. Persistência de dados  (~5 min; ~10 com o failover)"
  precisa_ambiente
  local pedido; pedido=$(cat "$PEDIDO_FILE" 2>/dev/null)
  if [[ -z $pedido ]]; then
    passo "Criando um pedido para acompanhar"
    local out; out=$(mktemp); demo jornada | tee "$out"
    pedido=$(grep -o 'PKM-[0-9A-F]\{8\}' "$out" | head -1); rm -f "$out"; echo "$pedido" > "$PEDIDO_FILE"
  fi
  passo "Pedido $pedido antes de trocar a aplicação inteira"
  curl -s "$URL/api/orders/$pedido" | jq -c '{order_id, status, total_brl, created_at}'
  pausa
  passo "Trocando TODAS as tasks dos dois serviços (deploy forçado)"
  aws ecs update-service --cluster $CLUSTER --service chat-api --force-new-deployment --query service.serviceName --output text
  aws ecs update-service --cluster $CLUSTER --service order-worker --force-new-deployment --query service.serviceName --output text
  echo "  aguardando as tasks novas substituírem as antigas (2 a 4 min)..."
  aws ecs wait services-stable --cluster $CLUSTER --services chat-api order-worker; linha_estado
  passo "O mesmo pedido, servido por tasks que não existiam quando ele foi criado"
  curl -s "$URL/api/orders/$pedido" | jq -c '{order_id, status, total_brl, created_at}'
  passo "Onde os dados ficam: RDS PostgreSQL"
  aws rds describe-db-instances --db-instance-identifier $DB_ID --query 'DBInstances[0].{
    motor:Engine, versao:EngineVersion, multi_az:MultiAZ, zona_primaria:AvailabilityZone,
    zona_standby:SecondaryAvailabilityZone, backup_dias:BackupRetentionPeriod,
    criptografado:StorageEncrypted, restauravel_ate:LatestRestorableTime}' --output table
  tela "Console > RDS > $DB_ID: abas Configuração (Multi-AZ), Manutenção e backups (7 dias, PITR)" \
       "   $CONSOLE/rds/home?region=$AWS_REGION#database:id=$DB_ID;is-cluster=false" \
       "Secrets Manager: a senha é gerada e guardada pelo próprio RDS (nunca passa pelo Terraform)." \
       "Fale: conversas, catálogo, estoque e pedidos ficam no banco; qualquer task atende qualquer" \
       "mensagem. A baixa de estoque é um UPDATE condicional, então não vende acima do estoque."
  pausa
  if sim "Fazer o failover do banco para a outra zona (60 a 120 s de indisponibilidade do banco)?"; then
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
    passo "O pedido depois do failover"
    curl -s "$URL/api/orders/$pedido" | jq -c '{order_id, status, total_brl, created_at}'
    tela "Monitor: o catálogo responde 503 enquanto o banco troca de zona e volta sozinho." \
         "RDS > $DB_ID > Logs e eventos: 'Multi-AZ instance failover started/completed'."
  fi
}

p_criacao() {
  parte "6. Criação completa em São Paulo com Terraform  (~25 min; acelere na edição)"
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
  tela "Mostre a estrutura do código: infra/modules (8 módulos reutilizáveis) e infra/envs/saopaulo." \
       "Fale: nada é importado nem lido de Ohio; região, zonas, AMI e imagem saem de variáveis e data sources."
  pausa
  passo "Nenhuma referência a Ohio, IDs ou conta no código"
  ( cd "$ROOT" && grep -rnEi "us-east-2|ami-[0-9a-f]{8}|vpc-[0-9a-f]{8}|sg-[0-9a-f]{8}|[0-9]{12}" infra --include=*.tf --include=*.tfvars ) \
    || echo "  ${G}✔ nenhuma${N}"
  passo "Estado remoto no S3 de $AWS_REGION"
  aws s3api head-bucket --bucket "$bucket" 2>/dev/null || REGION=$AWS_REGION "$DIR/bootstrap-state.sh"
  cd "$TF_DIR" || exit 1
  terraform init -input=false -backend-config=backend.hcl -backend-config=bucket="$bucket" >/dev/null || { erro "terraform init falhou"; exit 1; }
  echo "  bucket $bucket"
  if aws elbv2 describe-load-balancers --names $ALB_NAME >/dev/null 2>&1; then
    echo "  ${Y}O ambiente já está no ar.${N} Para mostrar a criação do zero é preciso destruir tudo antes (~6 min)."
    local r; read -rp "${B}   Digite 'recriar' para destruir e criar de novo, ou Enter para só conferir: ${N}" r
    if [[ $r == recriar ]]; then
      passo "terraform destroy"
      t0=$SECONDS; terraform destroy -auto-approve -var-file=saopaulo.tfvars || { erro "destroy falhou"; exit 1; }
      echo "  destroy em $(( (SECONDS - t0) / 60 )) min"
      rm -f "$PEDIDO_FILE"
    fi
  fi
  tela "Durante o apply, mostre no console os recursos aparecendo:" \
       "   VPC > Mapa de recursos; RDS (status 'Criando'); ECR (imagem com tag = hash do código);" \
       "   ECS > pokemart (instâncias registrando, serviços subindo)." \
       "Fale: um único apply faz rede, banco, fila, imagem, frota, carga do catálogo, serviços e alarmes," \
       "e só termina com as tasks saudáveis."
  pausa
  passo "terraform apply $( [[ ${SEM_OHIO:-1} == 1 ]] && echo 'com toda chamada a us-east-2 negada (sem_ohio.sh)')"
  t0=$SECONDS
  if [[ ${SEM_OHIO:-1} == 1 ]]; then
    "$DIR/sem_ohio.sh" terraform apply -auto-approve -var-file=saopaulo.tfvars || { erro "apply falhou"; exit 1; }
  else
    terraform apply -auto-approve -var-file=saopaulo.tfvars || { erro "apply falhou"; exit 1; }
  fi
  echo "  apply em $(( (SECONDS - t0) / 60 )) min"
  passo "Saídas"
  terraform output
  passo "Plano depois do apply (o esperado é 'No changes')"
  terraform plan -var-file=saopaulo.tfvars -input=false | tail -3
  passo "Conferência do ambiente"
  "$DIR/check_deploy.sh"
  tela "Abra a URL acima no navegador e faça uma compra rápida: o ambiente novo já funciona." \
       "Fale: o destroy apaga tudo em ~6 min; o apply recria em ~19 min, quase todo do RDS Multi-AZ."
}

case ${1:-} in
  mvp)          p_mvp ;;
  tasks)        p_tasks ;;
  instancias)   p_instancias ;;
  falhas)       p_falhas ;;
  persistencia) p_persistencia ;;
  criacao)      p_criacao ;;
  tudo)         p_mvp; pausa; p_tasks; pausa; p_instancias; pausa; p_falhas; pausa; p_persistencia; pausa; p_criacao ;;
  monitor)      exec "$DIR/demo.sh" monitor ;;
  estado)       exec "$DIR/demo.sh" estado ;;
  *) cat <<EOF
uso: $0 <parte>

  mvp           1. Funcionamento do MVP (navegador + jornada pela API)
  tasks         2. Escalonamento das tasks (carga -> chat-api de 2 a 8; opcional: worker pela fila)
  instancias    3. Escalonamento das instâncias EC2 (capacity provider sobe o ASG)
  falhas        4. Substituição de componentes defeituosos (task e instância)
  persistencia  5. Persistência de dados (troca de todas as tasks; opcional: failover do RDS)
  criacao       6. Criação completa em São Paulo (terraform apply sem Ohio)
  tudo          as 6 partes em sequência

  monitor       deixe rodando num 2º terminal durante a gravação (1 requisição/s ao site)
  estado        serviços, frota e alvos do ALB agora

Roteiro detalhado (o que mostrar e falar): docs/Roteiro_Video.md
EOF
  ;;
esac
