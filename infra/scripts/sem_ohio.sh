#!/usr/bin/env bash
# Prova de que o ambiente não depende de Ohio (roteiro 6.7, item 2): roda um
# comando com credenciais que NÃO conseguem fazer nenhuma chamada em us-east-2.
# Se o Terraform ainda dependesse de algo de Ohio (imagem, parâmetro, bucket),
# a chamada seria negada e o apply falharia.
#
# Cria uma role temporária (AdministratorAccess + Deny em us-east-2), assume a
# role a partir da sessão atual, roda o comando e apaga a role no fim.
# Encadeamento de roles limita a sessão a 1 h: suficiente para um apply.
#
# uso: infra/scripts/sem_ohio.sh <comando> [args...]
# ex.: infra/scripts/sem_ohio.sh terraform apply -auto-approve -var-file=saopaulo.tfvars
#      (exporte TF_VAR_llm_api_key ANTES: ler a chave de Ohio seria negado)
set -euo pipefail
export AWS_PAGER=""

[ $# -ge 1 ] || { echo "uso: $0 <comando> [args...]" >&2; exit 2; }

ROLE=pokemart-prova-sem-ohio
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
CALLER=$(aws sts get-caller-identity --query Arn --output text)
# arn:aws:sts::<conta>:assumed-role/<role>/<sessão> -> ARN IAM da role (com o caminho)
CALLER_ROLE=$(aws iam list-roles --query "Roles[?RoleName=='$(cut -d/ -f2 <<<"$CALLER")'].Arn | [0]" --output text)
[[ $CALLER_ROLE == arn:* ]] || { echo "a sessão atual precisa ser uma role assumida (ex.: SSO)" >&2; exit 1; }

cleanup() {
  unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN  # volta à sessão original
  [ -z "${ORIG_PROFILE:-}" ] || export AWS_PROFILE=$ORIG_PROFILE
  aws iam delete-role-policy --role-name $ROLE --policy-name deny-ohio 2>/dev/null || true
  aws iam detach-role-policy --role-name $ROLE --policy-arn arn:aws:iam::aws:policy/AdministratorAccess 2>/dev/null || true
  aws iam delete-role --role-name $ROLE 2>/dev/null || true
  echo "role temporária $ROLE apagada"
}
trap cleanup EXIT

aws iam create-role --role-name $ROLE --max-session-duration 3600 --query Role.Arn --output text \
  --assume-role-policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Principal\":{\"AWS\":\"$CALLER_ROLE\"},\"Action\":\"sts:AssumeRole\"}]}"
aws iam attach-role-policy --role-name $ROLE --policy-arn arn:aws:iam::aws:policy/AdministratorAccess
aws iam put-role-policy --role-name $ROLE --policy-name deny-ohio --policy-document \
  '{"Version":"2012-10-17","Statement":[{"Sid":"DenyOhio","Effect":"Deny","Action":"*","Resource":"*","Condition":{"StringEquals":{"aws:RequestedRegion":"us-east-2"}}}]}'

# A role recém-criada leva alguns segundos para poder ser assumida.
for _ in $(seq 12); do
  CREDS=$(aws sts assume-role --role-arn "arn:aws:iam::$ACCOUNT_ID:role/$ROLE" --role-session-name prova-sem-ohio \
    --duration-seconds 3600 --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text 2>/dev/null) && break
  sleep 5
done
[ -n "${CREDS:-}" ] || { echo "não consegui assumir $ROLE" >&2; exit 1; }
read -r AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN <<<"$CREDS"
export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
ORIG_PROFILE=${AWS_PROFILE:-}
unset AWS_PROFILE

# O Deny também propaga com atraso: só segue quando Ohio já estiver bloqueado.
for _ in $(seq 24); do
  # (sts:GetCallerIdentity não serve de teste: nenhuma política consegue negá-la)
  if ! aws ec2 describe-availability-zones --region us-east-2 >/dev/null 2>&1 \
     && aws ec2 describe-availability-zones --region sa-east-1 >/dev/null 2>&1; then
    echo "Ohio bloqueado para esta sessão; rodando: $*"
    status=0
    "$@" || status=$?
    exit $status
  fi
  sleep 5
done
echo "o bloqueio de us-east-2 não entrou em vigor" >&2
exit 1
