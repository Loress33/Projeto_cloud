# Valores do ambiente de São Paulo. Os demais ficam nos padrões de variables.tf.
# A chave do modelo NÃO entra aqui: export TF_VAR_llm_api_key=... antes do plan/apply.
region      = "sa-east-1"
environment = "saopaulo"

alarm_email = "lorenzoa@al.insper.edu.br"
