#!/usr/bin/env bash
# Cria (ou confere) o bucket S3 do estado remoto do Terraform na própria região
# do ambiente. Idempotente: pode rodar quantas vezes quiser.
#
# uso: REGION=sa-east-1 infra/scripts/bootstrap-state.sh
# Imprime o comando de "terraform init" com o nome do bucket.
set -euo pipefail
export AWS_PAGER=""

REGION=${REGION:?defina REGION, ex.: REGION=sa-east-1}
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
BUCKET=pokemart-tfstate-$ACCOUNT_ID-$REGION

if aws s3api head-bucket --bucket "$BUCKET" --region "$REGION" 2>/dev/null; then
  echo "bucket já existe: $BUCKET"
else
  aws s3api create-bucket --bucket "$BUCKET" --region "$REGION" \
    --create-bucket-configuration LocationConstraint="$REGION" > /dev/null
  echo "bucket criado: $BUCKET"
fi
aws s3api put-bucket-versioning --bucket "$BUCKET" --region "$REGION" \
  --versioning-configuration Status=Enabled
aws s3api put-bucket-encryption --bucket "$BUCKET" --region "$REGION" --server-side-encryption-configuration \
  '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
aws s3api put-public-access-block --bucket "$BUCKET" --region "$REGION" --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

echo
echo "agora, na pasta do ambiente:"
echo "  terraform init -backend-config=backend.hcl -backend-config=bucket=$BUCKET"
