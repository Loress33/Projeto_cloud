# Ambiente completo do Pokémart, criado do zero numa região (aqui, sa-east-1).
# Os módulos não sabem em que região estão: só saopaulo.tfvars e backend.hcl
# mudam de um ambiente para outro.

module "network" {
  source             = "../../modules/network"
  name               = var.name
  region             = var.region
  vpc_cidr           = var.vpc_cidr
  az_count           = var.az_count
  single_nat_gateway = var.single_nat_gateway
}

module "data" {
  source                = "../../modules/data"
  name                  = var.name
  data_subnet_ids       = module.network.data_subnet_ids
  rds_security_group_id = module.network.rds_security_group_id
  pg_version            = var.pg_version
  db_instance_class     = var.db_instance_class
  db_multi_az           = var.db_multi_az
  skip_final_snapshot   = var.skip_final_snapshot
  deletion_protection   = var.deletion_protection
  llm_api_key           = var.llm_api_key
  llm_api_key_version   = var.llm_api_key_version
}

module "iam" {
  source          = "../../modules/iam"
  name            = var.name
  region          = var.region
  queue_arn       = module.data.queue_arn
  db_secret_arn   = module.data.db_secret_arn
  llm_api_key_arn = module.data.llm_api_key_arn
}

# Imagem reconstruída do código-fonte e publicada no ECR desta região.
module "image" {
  source      = "../../modules/ecr"
  name        = var.name
  region      = var.region
  repository  = "chat-api"
  source_dir  = abspath("${path.root}/../../../chatbot")
  source_glob = "app/**"
  extra_files = ["requirements.txt", "Dockerfile", ".dockerignore"]
}

module "alb" {
  source            = "../../modules/alb"
  name              = var.name
  vpc_id            = module.network.vpc_id
  public_subnet_ids = module.network.public_subnet_ids
  security_group_id = module.network.alb_security_group_id
}

# --- Cluster e frota ---------------------------------------------------------------

resource "aws_ecs_cluster" "this" {
  name = var.name
  setting {
    name  = "containerInsights"
    value = "enabled"
  }
}

module "fleet_general" {
  source                = "../../modules/ecs_fleet"
  name                  = var.name
  fleet                 = "general"
  cluster_name          = aws_ecs_cluster.this.name
  instance_type         = var.general_instance_type
  min_size              = var.general_min_size
  max_size              = var.general_max_size
  target_capacity       = var.general_target_capacity
  subnet_ids            = module.network.app_subnet_ids
  security_group_id     = module.network.ecs_security_group_id
  instance_profile_name = module.iam.instance_profile_name

  # As instâncias só se registram no cluster com a saída pelo NAT pronta.
  depends_on = [module.network]
}

resource "aws_ecs_cluster_capacity_providers" "this" {
  cluster_name       = aws_ecs_cluster.this.name
  capacity_providers = [module.fleet_general.capacity_provider_name]
  default_capacity_provider_strategy {
    capacity_provider = module.fleet_general.capacity_provider_name
    weight            = 1
  }
}

# --- Configuração comum às tasks -------------------------------------------------------

locals {
  # Orçamento de conexões do banco (db.t3.micro aceita ~80): chat-api até
  # 8 tasks x (5 + 3) = 64, order-worker até 4 x 2 = 8, carga 1. Total 73.
  # Ao subir o máximo de tasks, confira essa conta (ou use uma classe maior).
  db_env = {
    AWS_REGION    = var.region
    DB_HOST       = module.data.db_address
    DB_PORT       = tostring(module.data.db_port)
    DB_NAME       = module.data.db_name
    SQS_QUEUE_URL = module.data.queue_url
    LOG_LEVEL     = "INFO"
  }
  # Usuário e senha saem do segredo JSON que o próprio RDS mantém.
  db_secrets = {
    DB_USER     = "${module.data.db_secret_arn}:username::"
    DB_PASSWORD = "${module.data.db_secret_arn}:password::"
  }
  worker_health_check = {
    # O worker não tem porta: prova que o laço está vivo tocando /tmp/heartbeat.
    command     = ["CMD-SHELL", "python -c \"import os,sys,time; sys.exit(0 if time.time()-os.path.getmtime('/tmp/heartbeat')<120 else 1)\""]
    interval    = 30
    timeout     = 5
    retries     = 3
    startPeriod = 60
  }
}

# --- Carga do catálogo ------------------------------------------------------------------
# Task avulsa (python -m app.seed) que cria as tabelas e carrega as cartas antes
# de os serviços subirem: as réplicas não disputam a criação das tabelas.

resource "aws_cloudwatch_log_group" "seed" {
  name              = "/ecs/${var.name}/seed"
  retention_in_days = 14
}

resource "aws_ecs_task_definition" "seed" {
  family                   = "${var.name}-seed"
  requires_compatibilities = ["EC2"]
  network_mode             = "bridge"
  execution_role_arn       = module.iam.task_exec_role_arn
  container_definitions = jsonencode([{
    name              = "seed"
    image             = module.image.image
    essential         = true
    command           = ["python", "-m", "app.seed"]
    cpu               = 128
    memory            = 384
    memoryReservation = 256
    environment       = [for k, v in local.db_env : { name = k, value = v }]
    secrets           = [for k, v in local.db_secrets : { name = k, valueFrom = v }]
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = aws_cloudwatch_log_group.seed.name
        "awslogs-region"        = var.region
        "awslogs-stream-prefix" = "ecs"
      }
    }
  }])
}

resource "terraform_data" "seed" {
  # Roda de novo se o banco for recriado ou a imagem (e o cards.json) mudar.
  triggers_replace = [module.data.db_address, module.image.image]

  provisioner "local-exec" {
    command = join(" ", [
      "${path.root}/../../scripts/run_seed.sh",
      var.region,
      aws_ecs_cluster.this.name,
      aws_ecs_task_definition.seed.arn,
      module.fleet_general.capacity_provider_name,
    ])
  }

  depends_on = [aws_ecs_cluster_capacity_providers.this]
}

# --- Serviços -------------------------------------------------------------------------------

module "chat_api" {
  source             = "../../modules/ecs_service"
  name               = var.name
  region             = var.region
  service            = "chat-api"
  cluster_arn        = aws_ecs_cluster.this.arn
  cluster_name       = aws_ecs_cluster.this.name
  capacity_provider  = module.fleet_general.capacity_provider_name
  image              = module.image.image
  cpu                = 256
  memory             = 768
  memory_reservation = 512
  container_port     = 8000
  task_role_arn      = module.iam.chat_api_task_role_arn
  execution_role_arn = module.iam.task_exec_role_arn
  environment = merge(local.db_env, {
    SEED_ON_STARTUP = "false"
    LLM_BASE_URL    = var.llm_base_url
    LLM_MODEL       = var.llm_model
    LLM_TIMEOUT_S   = tostring(var.llm_timeout_s)
  })
  secrets = merge(local.db_secrets, {
    LLM_API_KEY = module.data.llm_api_key_arn
  })
  health_check = {
    command     = ["CMD-SHELL", "python -c \"import urllib.request; urllib.request.urlopen('http://localhost:8000/health', timeout=2)\""]
    interval    = 15
    timeout     = 5
    retries     = 3
    startPeriod = 30
  }

  target_group_arn    = module.alb.target_group_arn
  min_capacity        = var.api_min_tasks
  max_capacity        = var.api_max_tasks
  cpu_target          = 60
  alb_requests_target = 30 # baixo de propósito: cada conversa prende a task segundos esperando o modelo
  alb_resource_label  = "${module.alb.arn_suffix}/${module.alb.target_group_arn_suffix}"

  depends_on = [terraform_data.seed]
}

module "order_worker" {
  source             = "../../modules/ecs_service"
  name               = var.name
  region             = var.region
  service            = "order-worker"
  cluster_arn        = aws_ecs_cluster.this.arn
  cluster_name       = aws_ecs_cluster.this.name
  capacity_provider  = module.fleet_general.capacity_provider_name
  image              = module.image.image
  command            = ["python", "-m", "app.worker"]
  cpu                = 128
  memory             = 384
  memory_reservation = 256
  task_role_arn      = module.iam.order_worker_task_role_arn
  execution_role_arn = module.iam.task_exec_role_arn
  # Processa uma mensagem por vez: 2 conexões bastam (orçamento do banco no main.tf)
  environment  = merge(local.db_env, { DB_POOL_SIZE = "2", DB_MAX_OVERFLOW = "0" })
  secrets      = local.db_secrets
  health_check = local.worker_health_check

  min_capacity          = var.worker_min_tasks
  max_capacity          = var.worker_max_tasks
  queue_messages_target = 10
  queue_name            = module.data.queue_name

  depends_on = [terraform_data.seed]
}

# --- Observabilidade ---------------------------------------------------------------------------

module "observability" {
  source                  = "../../modules/observability"
  name                    = var.name
  region                  = var.region
  alarm_email             = var.alarm_email
  api_log_group           = module.chat_api.log_group_name
  worker_log_group        = module.order_worker.log_group_name
  cluster_name            = aws_ecs_cluster.this.name
  api_service             = module.chat_api.service_name
  worker_service          = module.order_worker.service_name
  asg_name                = module.fleet_general.asg_name
  capacity_provider       = module.fleet_general.capacity_provider_name
  alb_arn_suffix          = module.alb.arn_suffix
  target_group_arn_suffix = module.alb.target_group_arn_suffix
  queue_name              = module.data.queue_name
  dlq_name                = module.data.dlq_name
  db_identifier           = module.data.db_identifier
}
