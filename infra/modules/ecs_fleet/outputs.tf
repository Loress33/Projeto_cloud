output "capacity_provider_name" {
  value = aws_ecs_capacity_provider.this.name
}

output "asg_name" {
  value = aws_autoscaling_group.this.name
}
