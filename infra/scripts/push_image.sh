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
