# ALB público nas sub-redes públicas, um target group (tasks em modo bridge,
# alvo do tipo instância com porta dinâmica) e o listener HTTP.

resource "aws_lb" "this" {
  name               = var.name
  load_balancer_type = "application"
  internal           = false
  subnets            = var.public_subnet_ids
  security_groups    = [var.security_group_id]
  idle_timeout       = 60
}

resource "aws_lb_target_group" "api" {
  name                 = "${var.name}-api"
  port                 = 80
  protocol             = "HTTP"
  target_type          = "instance"
  vpc_id               = var.vpc_id
  deregistration_delay = 30

  # /health/ready testa o banco: tira de rotação uma task que perdeu o banco.
  # 10 s x 2 falhas: um alvo morto (instância perdida) sai em ~20 s, não em
  # ~45 s. Custo: uma queda do banco acima de ~20 s marca as tasks como doentes
  # e o ECS as reinicia sem necessidade (o failover do RDS leva 20 a 45 s).
  health_check {
    path                = "/health/ready"
    interval            = 10
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 2
    matcher             = "200"
  }
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP"
  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.api.arn
  }
}
