variable "name" {
  type = string
}

variable "region" {
  type = string
}

variable "service" {
  type = string
}

variable "cluster_arn" {
  type = string
}

variable "cluster_name" {
  type = string
}

variable "capacity_provider" {
  type = string
}

# --- Container ---------------------------------------------------------------------

variable "image" {
  type = string
}

variable "command" {
  type    = list(string)
  default = null
}

variable "cpu" {
  type = number
}

variable "memory" {
  description = "Limite rígido (MiB): a task morre se passar"
  type        = number
}

variable "memory_reservation" {
  description = "Reserva (MiB) usada para encaixar a task na instância"
  type        = number
}

variable "container_port" {
  type    = number
  default = null
}

variable "environment" {
  type    = map(string)
  default = {}
}

variable "secrets" {
  description = "Nome da variável => ARN do parâmetro SSM ou segredo (com :chave:: para JSON)"
  type        = map(string)
  default     = {}
}

variable "health_check" {
  description = "healthCheck do container, no formato da task definition"
  type = object({
    command     = list(string)
    interval    = number
    timeout     = number
    retries     = number
    startPeriod = number
  })
}

variable "task_role_arn" {
  type = string
}

variable "execution_role_arn" {
  type = string
}

# --- Serviço e escala --------------------------------------------------------------

variable "target_group_arn" {
  type    = string
  default = null
}

variable "min_capacity" {
  type = number
}

variable "max_capacity" {
  type = number
}

variable "cpu_target" {
  description = "Alvo de CPU média do serviço (%); null = sem essa política"
  type        = number
  default     = null
}

variable "alb_requests_target" {
  description = "Alvo de requisições por task por minuto; null = sem essa política"
  type        = number
  default     = null
}

variable "alb_resource_label" {
  description = "app/<alb>/<id>/targetgroup/<tg>/<id>, exigido por ALBRequestCountPerTarget"
  type        = string
  default     = null
}

variable "queue_messages_target" {
  description = "Alvo de mensagens visíveis na fila; null = sem essa política"
  type        = number
  default     = null
}

variable "queue_name" {
  type    = string
  default = null
}
