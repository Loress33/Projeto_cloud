# Frota de instâncias do ECS: Launch Template + Auto Scaling Group + Capacity Provider.
# A AMI vem do parâmetro público da região (nunca um ami-... copiado de outra região).

data "aws_ssm_parameter" "ecs_ami" {
  name = "/aws/service/ecs/optimized-ami/amazon-linux-2023/recommended/image_id"
}

resource "aws_launch_template" "this" {
  name                   = "${var.name}-${var.fleet}"
  image_id               = data.aws_ssm_parameter.ecs_ami.insecure_value
  instance_type          = var.instance_type
  vpc_security_group_ids = [var.security_group_id]
  update_default_version = true

  user_data = base64encode(<<-EOT
    #!/bin/bash
    echo "ECS_CLUSTER=${var.cluster_name}" >> /etc/ecs/ecs.config
  EOT
  )

  iam_instance_profile {
    name = var.instance_profile_name
  }

  # IMDSv2 obrigatório; hop limit 1 impede que containers em modo bridge leiam
  # as credenciais da instância (eles usam a role da task).
  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size           = 30
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }

  tag_specifications {
    resource_type = "instance"
    tags          = { Name = "${var.name}-${var.fleet}" }
  }
}

resource "aws_autoscaling_group" "this" {
  name                      = "${var.name}-${var.fleet}"
  min_size                  = var.min_size
  max_size                  = var.max_size
  vpc_zone_identifier       = var.subnet_ids
  protect_from_scale_in     = true # quem decide o scale-in é o Capacity Provider
  health_check_type         = "EC2"
  health_check_grace_period = 180
  force_delete              = true # destroy termina até as instâncias protegidas
  enabled_metrics           = ["GroupDesiredCapacity", "GroupInServiceInstances", "GroupTotalInstances"]

  launch_template {
    id      = aws_launch_template.this.id
    version = aws_launch_template.this.latest_version
  }

  tag {
    key                 = "AmazonECSManaged" # exigida pelo managed scaling
    value               = "true"
    propagate_at_launch = true
  }

  lifecycle {
    ignore_changes = [desired_capacity] # o Capacity Provider ajusta
  }
}

resource "aws_ecs_capacity_provider" "this" {
  name = "${var.name}-${var.fleet}-cp"

  auto_scaling_group_provider {
    auto_scaling_group_arn         = aws_autoscaling_group.this.arn
    managed_termination_protection = "ENABLED"
    managed_draining               = "ENABLED"

    # Mantém a reserva da frota em target_capacity %: sobe instâncias quando há
    # tasks sem lugar e só remove instâncias vazias.
    managed_scaling {
      status                    = "ENABLED"
      target_capacity           = var.target_capacity
      minimum_scaling_step_size = 1
      maximum_scaling_step_size = 2
      instance_warmup_period    = 120
    }
  }
}
