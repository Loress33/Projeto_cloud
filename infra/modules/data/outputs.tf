output "db_identifier" {
  value = aws_db_instance.this.identifier
}

output "db_address" {
  value = aws_db_instance.this.address
}

output "db_port" {
  value = aws_db_instance.this.port
}

output "db_name" {
  value = aws_db_instance.this.db_name
}

# Segredo gerenciado pelo RDS: JSON com as chaves "username" e "password".
output "db_secret_arn" {
  value = aws_db_instance.this.master_user_secret[0].secret_arn
}

output "queue_url" {
  value = aws_sqs_queue.events.url
}

output "queue_arn" {
  value = aws_sqs_queue.events.arn
}

output "queue_name" {
  value = aws_sqs_queue.events.name
}

output "dlq_name" {
  value = aws_sqs_queue.dlq.name
}

output "llm_api_key_arn" {
  value = aws_ssm_parameter.llm_api_key.arn
}
