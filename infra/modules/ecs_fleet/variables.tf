variable "name" {
  type = string
}

variable "fleet" {
  description = "Nome da frota (ex.: general)"
  type        = string
}

variable "cluster_name" {
  type = string
}

variable "instance_type" {
  type = string
}

variable "min_size" {
  type = number
}

variable "max_size" {
  type = number
}

variable "target_capacity" {
  description = "Reserva alvo da frota, em % (100 = sem folga)"
  type        = number
}

variable "subnet_ids" {
  type = list(string)
}

variable "security_group_id" {
  type = string
}

variable "instance_profile_name" {
  type = string
}
