# Dados e segredos: RDS PostgreSQL, fila de eventos com DLQ e a chave da API do modelo.
# Nenhuma senha ou chave fica nos arquivos nem no estado do Terraform:
#   - a senha do banco é gerada e guardada pelo próprio RDS no Secrets Manager;
#   - a chave do modelo entra por uma variável efêmera num argumento write-only.

resource "aws_db_subnet_group" "this" {
  name       = "${var.name}-db"
  subnet_ids = var.data_subnet_ids
}

resource "aws_db_instance" "this" {
  identifier                  = "${var.name}-db"
  engine                      = "postgres"
  engine_version              = var.pg_version
  instance_class              = var.db_instance_class
  allocated_storage           = 20
  storage_type                = "gp3"
  storage_encrypted           = true
  db_name                     = "pokemart"
  username                    = "pokemart"
  manage_master_user_password = true
  db_subnet_group_name        = aws_db_subnet_group.this.name
  vpc_security_group_ids      = [var.rds_security_group_id]
  multi_az                    = var.db_multi_az
  publicly_accessible         = false
  backup_retention_period     = 7
  skip_final_snapshot         = var.skip_final_snapshot
  final_snapshot_identifier   = var.skip_final_snapshot ? null : "${var.name}-db-final"
  deletion_protection         = var.deletion_protection
  apply_immediately           = true
}

# O RDS gira essa senha a cada 7 dias por padrão. As tasks leem a senha só ao
# iniciar, então cada rotação derrubaria as conexões novas até as tasks serem
# trocadas. A rotação fica anual; depois de girar (ou de um rotate-secret
# manual), rode "aws ecs update-service --force-new-deployment" nos dois serviços.
resource "aws_secretsmanager_secret_rotation" "db" {
  secret_id = aws_db_instance.this.master_user_secret[0].secret_arn
  # Só troca o agendamento. O padrão (true) gira a senha na hora, enquanto a
  # carga do catálogo já está conectando com a senha anterior.
  rotate_immediately = false
  rotation_rules {
    automatically_after_days = 365
  }
}

resource "aws_sqs_queue" "dlq" {
  name                      = "${var.name}-order-events-dlq"
  message_retention_seconds = 1209600 # 14 dias para investigar
  sqs_managed_sse_enabled   = true
}

resource "aws_sqs_queue" "events" {
  name                       = "${var.name}-order-events"
  visibility_timeout_seconds = 60
  receive_wait_time_seconds  = 20 # long polling
  sqs_managed_sse_enabled    = true
  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.dlq.arn
    maxReceiveCount     = 3
  })
}

resource "aws_ssm_parameter" "llm_api_key" {
  name             = "/${var.name}/llm-api-key"
  type             = "SecureString"
  value_wo         = var.llm_api_key
  value_wo_version = var.llm_api_key_version
}
