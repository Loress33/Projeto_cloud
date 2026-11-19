variable "name" {
  type = string
}

variable "data_subnet_ids" {
  type = list(string)
}

variable "rds_security_group_id" {
  type = string
}

variable "pg_version" {
  type = string
}

variable "db_instance_class" {
  type = string
}

variable "db_multi_az" {
  type = bool
}

variable "skip_final_snapshot" {
  type = bool
}

variable "deletion_protection" {
  type = bool
}

variable "llm_api_key" {
  type      = string
  sensitive = true
  ephemeral = true
}

variable "llm_api_key_version" {
  type = number
}
