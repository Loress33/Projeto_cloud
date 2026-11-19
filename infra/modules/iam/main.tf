# Papéis separados, cada um com o mínimo:
#   instância  -> registrar no ECS e aceitar sessões do SSM
#   execução   -> baixar imagem, escrever log e ler só os dois segredos da aplicação
#   chat-api   -> só publicar na fila
#   worker     -> só consumir a fila
# IAM é global: os nomes levam a região para não colidir com outro ambiente da
# mesma conta (ex.: Ohio usa pokemart-task-exec-role).

data "aws_partition" "current" {}

locals {
  prefix = "${var.name}-${var.region}"
  policy = "arn:${data.aws_partition.current.partition}:iam::aws:policy"
}

data "aws_iam_policy_document" "assume_ec2" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "assume_ecs_tasks" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

# --- Instância -----------------------------------------------------------------

resource "aws_iam_role" "instance" {
  name               = "${local.prefix}-ecs-instance-role"
  assume_role_policy = data.aws_iam_policy_document.assume_ec2.json
}

resource "aws_iam_role_policy_attachment" "instance" {
  for_each = toset([
    "${local.policy}/service-role/AmazonEC2ContainerServiceforEC2Role",
    "${local.policy}/AmazonSSMManagedInstanceCore",
  ])
  role       = aws_iam_role.instance.name
  policy_arn = each.value
}

resource "aws_iam_instance_profile" "instance" {
  name = "${local.prefix}-ecs-instance-profile"
  role = aws_iam_role.instance.name
}

# --- Execução das tasks (agente do ECS) ------------------------------------------

resource "aws_iam_role" "task_exec" {
  name               = "${local.prefix}-task-exec-role"
  assume_role_policy = data.aws_iam_policy_document.assume_ecs_tasks.json
}

resource "aws_iam_role_policy_attachment" "task_exec" {
  role       = aws_iam_role.task_exec.name
  policy_arn = "${local.policy}/service-role/AmazonECSTaskExecutionRolePolicy"
}

data "aws_iam_policy_document" "read_secrets" {
  statement {
    actions   = ["ssm:GetParameters"]
    resources = [var.llm_api_key_arn]
  }
  statement {
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [var.db_secret_arn]
  }
}

resource "aws_iam_role_policy" "task_exec_secrets" {
  name   = "read-secrets"
  role   = aws_iam_role.task_exec.id
  policy = data.aws_iam_policy_document.read_secrets.json
}

# --- Aplicação: chat-api -----------------------------------------------------------

resource "aws_iam_role" "chat_api" {
  name               = "${local.prefix}-chat-api-task-role"
  assume_role_policy = data.aws_iam_policy_document.assume_ecs_tasks.json
}

data "aws_iam_policy_document" "chat_api" {
  statement {
    actions   = ["sqs:SendMessage"]
    resources = [var.queue_arn]
  }
}

resource "aws_iam_role_policy" "chat_api" {
  name   = "publish-order-events"
  role   = aws_iam_role.chat_api.id
  policy = data.aws_iam_policy_document.chat_api.json
}

# --- Aplicação: order-worker ---------------------------------------------------------

resource "aws_iam_role" "order_worker" {
  name               = "${local.prefix}-order-worker-task-role"
  assume_role_policy = data.aws_iam_policy_document.assume_ecs_tasks.json
}

data "aws_iam_policy_document" "order_worker" {
  statement {
    actions = [
      "sqs:ReceiveMessage",
      "sqs:DeleteMessage",
      "sqs:ChangeMessageVisibility",
      "sqs:GetQueueAttributes",
    ]
    resources = [var.queue_arn]
  }
}

resource "aws_iam_role_policy" "order_worker" {
  name   = "consume-order-events"
  role   = aws_iam_role.order_worker.id
  policy = data.aws_iam_policy_document.order_worker.json
}
