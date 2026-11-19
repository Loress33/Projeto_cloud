# Tudo que muda entre ambientes é variável. Os valores de São Paulo estão em
# saopaulo.tfvars; a chave do modelo entra pela variável de ambiente
# TF_VAR_llm_api_key e nunca é gravada em arquivo nem no estado.

variable "region" {
  type = string
}

variable "environment" {
  description = "Nome do ambiente, só para as tags"
  type        = string
}

variable "name" {
  description = "Prefixo de todos os recursos"
  type        = string
  default     = "pokemart"
}

# --- Rede --------------------------------------------------------------------------

variable "az_count" {
  type    = number
  default = 2
}

variable "vpc_cidr" {
  type    = string
  default = "10.0.0.0/16"
}

variable "single_nat_gateway" {
  description = "true = 1 NAT (mais barato); false = 1 NAT por zona (sem ponto único de falha)"
  type        = bool
  default     = true
}

# --- Frota EC2 do ECS ----------------------------------------------------------------

variable "general_instance_type" {
  type    = string
  default = "t3.small"
}

variable "general_min_size" {
  type    = number
  default = 2
}

variable "general_max_size" {
  type    = number
  default = 4
}

variable "general_target_capacity" {
  description = "Reserva alvo da frota (%); 80 deixa folga para a escala das tasks"
  type        = number
  default     = 80
}

# --- Serviços --------------------------------------------------------------------------

variable "api_min_tasks" {
  type    = number
  default = 2
}

variable "api_max_tasks" {
  type    = number
  default = 8
}

variable "worker_min_tasks" {
  type    = number
  default = 1
}

variable "worker_max_tasks" {
  type    = number
  default = 4
}

# --- Banco -------------------------------------------------------------------------------

variable "pg_version" {
  type    = string
  default = "18"
}

variable "db_instance_class" {
  type    = string
  default = "db.t3.micro"
}

variable "db_multi_az" {
  type    = bool
  default = true
}

variable "skip_final_snapshot" {
  description = "true permite destroy/apply reproduzível em ambiente de aula"
  type        = bool
  default     = true
}

variable "deletion_protection" {
  type    = bool
  default = false
}

# --- Modelo (API compatível com a da OpenAI) ------------------------------------------------

variable "llm_base_url" {
  type    = string
  default = "https://integrate.api.nvidia.com/v1"
}

variable "llm_model" {
  type    = string
  default = "nvidia/nemotron-3.5-lightning-30b-a3b"
}

variable "llm_timeout_s" {
  type    = number
  default = 30
}

variable "llm_api_key" {
  description = "Chave da API do modelo. Passe por TF_VAR_llm_api_key; não vai para o estado"
  type        = string
  sensitive   = true
  ephemeral   = true
}

variable "llm_api_key_version" {
  description = "Aumente para regravar a chave no Parameter Store"
  type        = number
  default     = 1
}

# --- Alarmes ----------------------------------------------------------------------------------

variable "alarm_email" {
  description = "E-mail inscrito no tópico de alarmes; vazio = sem inscrição"
  type        = string
  default     = ""
}
