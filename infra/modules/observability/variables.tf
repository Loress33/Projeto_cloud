variable "name" {
  type = string
}

variable "region" {
  type = string
}

variable "alarm_email" {
  description = "E-mail que recebe os alarmes (precisa confirmar a inscrição); vazio = sem inscrição"
  type        = string
}

variable "api_log_group" {
  type = string
}

variable "worker_log_group" {
  type = string
}

variable "cluster_name" {
  type = string
}

variable "api_service" {
  type = string
}

variable "worker_service" {
  type = string
}

variable "asg_name" {
  type = string
}

variable "capacity_provider" {
  type = string
}

variable "alb_arn_suffix" {
  type = string
}

variable "target_group_arn_suffix" {
  type = string
}

variable "queue_name" {
  type = string
}

variable "dlq_name" {
  type = string
}

variable "db_identifier" {
  type = string
}
