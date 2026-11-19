# Um serviço ECS sobre EC2: log group, task definition, serviço e auto scaling
# das tasks. Usado para o chat-api (atrás do ALB) e para o order-worker (fila).
# Segredos entram por referência (ARN), nunca por valor.

resource "aws_cloudwatch_log_group" "this" {
  name              = "/ecs/${var.name}/${var.service}"
  retention_in_days = 14
}

locals {
  container = merge(
    {
      name              = var.service
      image             = var.image
      essential         = true
      cpu               = var.cpu
      memory            = var.memory
      memoryReservation = var.memory_reservation
      stopTimeout       = 30
      portMappings      = var.container_port == null ? [] : [{ containerPort = var.container_port, hostPort = 0, protocol = "tcp" }]
      environment       = [for k, v in var.environment : { name = k, value = v }]
      secrets           = [for k, v in var.secrets : { name = k, valueFrom = v }]
      healthCheck       = var.health_check
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.this.name
          "awslogs-region"        = var.region
          "awslogs-stream-prefix" = "ecs"
        }
      }
    },
    var.command == null ? {} : { command = var.command },
  )
}

resource "aws_ecs_task_definition" "this" {
  family                   = "${var.name}-${var.service}"
  requires_compatibilities = ["EC2"]
  network_mode             = "bridge"
  task_role_arn            = var.task_role_arn
  execution_role_arn       = var.execution_role_arn
  container_definitions    = jsonencode([local.container])
}

resource "aws_ecs_service" "this" {
  name                               = var.service
  cluster                            = var.cluster_arn
  task_definition                    = aws_ecs_task_definition.this.arn
  desired_count                      = var.min_capacity
  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200
  health_check_grace_period_seconds  = var.target_group_arn == null ? null : 60
  force_delete                       = true
  wait_for_steady_state              = true

  capacity_provider_strategy {
    capacity_provider = var.capacity_provider
    weight            = 1
  }

  # Primeiro espalha por zona (disponibilidade), depois empilha por memória
  # (menos instâncias ociosas, scale-in mais fácil).
  ordered_placement_strategy {
    type  = "spread"
    field = "attribute:ecs.availability-zone"
  }
  ordered_placement_strategy {
    type  = "binpack"
    field = "memory"
  }

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  dynamic "load_balancer" {
    for_each = var.target_group_arn == null ? [] : [var.target_group_arn]
    content {
      target_group_arn = load_balancer.value
      container_name   = var.service
      container_port   = var.container_port
    }
  }

  lifecycle {
    ignore_changes = [desired_count] # o auto scaling ajusta
  }
}

# --- Auto scaling das tasks ------------------------------------------------------

resource "aws_appautoscaling_target" "this" {
  service_namespace  = "ecs"
  scalable_dimension = "ecs:service:DesiredCount"
  resource_id        = "service/${var.cluster_name}/${aws_ecs_service.this.name}"
  min_capacity       = var.min_capacity
  max_capacity       = var.max_capacity
}

locals {
  policies = {
    for k, p in {
      cpu = var.cpu_target == null ? null : {
        target     = var.cpu_target
        predefined = { type = "ECSServiceAverageCPUUtilization", label = null }
        custom     = null
      }
      requests = var.alb_requests_target == null ? null : {
        target     = var.alb_requests_target
        predefined = { type = "ALBRequestCountPerTarget", label = var.alb_resource_label }
        custom     = null
      }
      queue = var.queue_messages_target == null ? null : {
        target     = var.queue_messages_target
        predefined = null
        custom     = { queue = var.queue_name }
      }
    } : k => p if p != null
  }
}

resource "aws_appautoscaling_policy" "this" {
  for_each           = local.policies
  name               = "${var.service}-${each.key}"
  policy_type        = "TargetTrackingScaling"
  service_namespace  = aws_appautoscaling_target.this.service_namespace
  scalable_dimension = aws_appautoscaling_target.this.scalable_dimension
  resource_id        = aws_appautoscaling_target.this.resource_id

  target_tracking_scaling_policy_configuration {
    target_value       = each.value.target
    scale_out_cooldown = 60
    scale_in_cooldown  = 300

    dynamic "predefined_metric_specification" {
      for_each = each.value.predefined == null ? [] : [each.value.predefined]
      content {
        predefined_metric_type = predefined_metric_specification.value.type
        resource_label         = predefined_metric_specification.value.label
      }
    }

    dynamic "customized_metric_specification" {
      for_each = each.value.custom == null ? [] : [each.value.custom]
      content {
        namespace   = "AWS/SQS"
        metric_name = "ApproximateNumberOfMessagesVisible"
        statistic   = "Average"
        dimensions {
          name  = "QueueName"
          value = customized_metric_specification.value.queue
        }
      }
    }
  }
}
