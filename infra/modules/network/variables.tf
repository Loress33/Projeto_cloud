variable "name" {
  type = string
}

variable "region" {
  type = string
}

variable "vpc_cidr" {
  type = string
}

variable "az_count" {
  type = number
  validation {
    condition     = var.az_count >= 2
    error_message = "Use pelo menos 2 zonas de disponibilidade."
  }
}

variable "single_nat_gateway" {
  type = bool
}
