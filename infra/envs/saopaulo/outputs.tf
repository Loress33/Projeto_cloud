output "url" {
  description = "Endereço público da loja"
  value       = "http://${module.alb.dns_name}"
}

output "cluster_name" {
  value = aws_ecs_cluster.this.name
}

output "image" {
  description = "Imagem em uso (ECR desta região, tag = hash do código)"
  value       = module.image.image
}

output "queue_url" {
  value = module.data.queue_url
}

output "db_address" {
  value = module.data.db_address
}

output "dashboard_url" {
  value = "https://${var.region}.console.aws.amazon.com/cloudwatch/home?region=${var.region}#dashboards/dashboard/${module.observability.dashboard_name}"
}
