# O nome do bucket leva o ID da conta e entra na linha de comando:
#   terraform init -backend-config=backend.hcl -backend-config=bucket=<saída do bootstrap-state.sh>
key          = "pokemart/sa-east-1/terraform.tfstate"
region       = "sa-east-1"
encrypt      = true
use_lockfile = true
