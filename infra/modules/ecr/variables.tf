variable "name" {
  type = string
}

variable "region" {
  type = string
}

variable "repository" {
  description = "Nome do repositório sem o prefixo (ex.: chat-api)"
  type        = string
}

variable "source_dir" {
  description = "Contexto do docker build"
  type        = string
}

variable "source_glob" {
  description = "Arquivos do contexto que entram no hash da tag"
  type        = string
}

variable "extra_files" {
  description = "Outros arquivos do contexto que entram no hash da tag"
  type        = list(string)
  default     = []
}

variable "dockerfile" {
  description = "Caminho do Dockerfile relativo ao contexto"
  type        = string
  default     = "Dockerfile"
}
