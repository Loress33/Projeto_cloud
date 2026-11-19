output "dns_name" {
  value = aws_lb.this.dns_name
}

output "arn_suffix" {
  value = aws_lb.this.arn_suffix
}

# Entregue só depois que o listener existe: um serviço ECS ligado a um target
# group sem listener falha ("target group does not have an associated load balancer").
output "target_group_arn" {
  value      = aws_lb_target_group.api.arn
  depends_on = [aws_lb_listener.http]
}

output "target_group_arn_suffix" {
  value = aws_lb_target_group.api.arn_suffix
}
