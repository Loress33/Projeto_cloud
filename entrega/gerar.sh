#!/usr/bin/env bash
# Monta os arquivos de entrega a partir do repositório (rode de novo depois de
# mudar o Terraform ou o README):
#   entrega/terraform_pokemart.zip  código Terraform (módulos, ambiente de São Paulo
#                                    e os scripts que o apply chama), com a mesma estrutura de pastas
#   entrega/README.md               cópia do README do repositório
# Só entram arquivos versionados no git: nada de .terraform/, estado ou tfplan.
set -euo pipefail
cd "$(dirname "$0")/.."

rm -f entrega/terraform_pokemart.zip
git ls-files infra/modules infra/envs \
  infra/scripts/bootstrap-state.sh infra/scripts/push_image.sh infra/scripts/run_seed.sh \
  | zip -q -X entrega/terraform_pokemart.zip -@
cp README.md entrega/README.md

unzip -l entrega/terraform_pokemart.zip | tail -1
echo "pronto: entrega/terraform_pokemart.zip e entrega/README.md"
