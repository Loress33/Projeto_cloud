# Observabilidade e auditoria: métricas tiradas dos logs (erros, latência do
# modelo e métricas de negócio), alarmes ligados ao SNS, painel, consultas
# salvas do Logs Insights e uma trilha do CloudTrail. Tudo na região do ambiente.

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

resource "aws_sns_topic" "alarms" {
  name = "${var.name}-alarms"
}

resource "aws_sns_topic_subscription" "email" {
  count     = var.alarm_email == "" ? 0 : 1
  topic_arn = aws_sns_topic.alarms.arn
  protocol  = "email"
  endpoint  = var.alarm_email
}

# --- Métricas a partir dos logs (JSON, namespace Pokemart) ---------------------------

locals {
  namespace = "Pokemart"
  metric_filters = {
    app-errors          = { log = var.api_log_group, pattern = "{ $.level = \"ERROR\" }", metric = "AppErrors", value = "1", unit = "Count" }
    llm-errors          = { log = var.api_log_group, pattern = "{ $.msg = \"llm_error\" }", metric = "LLMErrors", value = "1", unit = "Count" }
    llm-latency         = { log = var.api_log_group, pattern = "{ $.msg = \"llm_call\" }", metric = "LLMLatencyMs", value = "$.latency_ms", unit = "Milliseconds" }
    invented-orders     = { log = var.api_log_group, pattern = "{ $.msg = \"agent_invented_order_id\" }", metric = "AgentInventedOrderId", value = "1", unit = "Count" }
    orders-created      = { log = var.api_log_group, pattern = "{ ($.msg = \"event_published\") && ($.event_type = \"order.created\") }", metric = "OrdersCreated", value = "1", unit = "Count" }
    orders-confirmed    = { log = var.worker_log_group, pattern = "{ $.msg = \"order_confirmed\" }", metric = "OrdersConfirmed", value = "1", unit = "Count" }
    revenue-confirmed   = { log = var.worker_log_group, pattern = "{ $.msg = \"order_confirmed\" }", metric = "RevenueConfirmedBRL", value = "$.total_brl", unit = "None" }
    worker-errors       = { log = var.worker_log_group, pattern = "{ $.level = \"ERROR\" }", metric = "WorkerErrors", value = "1", unit = "Count" }
    order-event-missing = { log = var.worker_log_group, pattern = "{ $.msg = \"order_event_missing\" }", metric = "OrderEventMissing", value = "1", unit = "Count" }
  }
}

resource "aws_cloudwatch_log_metric_filter" "this" {
  for_each       = local.metric_filters
  name           = each.key
  log_group_name = each.value.log
  pattern        = each.value.pattern
  metric_transformation {
    name      = each.value.metric
    namespace = local.namespace
    value     = each.value.value
    unit      = each.value.unit
  }
}

# --- Alarmes -------------------------------------------------------------------------
# Padrão: 2 de 3 pontos de 1 min, dados ausentes = OK. O Runbook (docs/Runbook.md)
# diz o que fazer com cada um.

locals {
  alb = { LoadBalancer = var.alb_arn_suffix }
  alarms = {
    AppErrors    = { ns = local.namespace, metric = "AppErrors", stat = "Sum", dims = {}, op = "GreaterThanOrEqualToThreshold", threshold = 5, period = 300, evals = 1, points = 1 }
    LLMErrors    = { ns = local.namespace, metric = "LLMErrors", stat = "Sum", dims = {}, op = "GreaterThanOrEqualToThreshold", threshold = 5, period = 300, evals = 1, points = 1 }
    WorkerErrors = { ns = local.namespace, metric = "WorkerErrors", stat = "Sum", dims = {}, op = "GreaterThanOrEqualToThreshold", threshold = 5, period = 300, evals = 1, points = 1 }
    # Pedido confirmado pela reconciliação: o evento order.created não chegou à fila.
    OrderEventMissing    = { ns = local.namespace, metric = "OrderEventMissing", stat = "Sum", dims = {}, op = "GreaterThanOrEqualToThreshold", threshold = 1, period = 300, evals = 1, points = 1 }
    alb-5xx              = { ns = "AWS/ApplicationELB", metric = "HTTPCode_Target_5XX_Count", stat = "Sum", dims = local.alb, op = "GreaterThanOrEqualToThreshold", threshold = 5, period = 60, evals = 3, points = 2 }
    alb-latency-p95      = { ns = "AWS/ApplicationELB", metric = "TargetResponseTime", stat = "p95", dims = local.alb, op = "GreaterThanThreshold", threshold = 30, period = 300, evals = 2, points = 2 }
    alb-unhealthy        = { ns = "AWS/ApplicationELB", metric = "UnHealthyHostCount", stat = "Maximum", dims = merge(local.alb, { TargetGroup = var.target_group_arn_suffix }), op = "GreaterThanOrEqualToThreshold", threshold = 1, period = 60, evals = 3, points = 2 }
    api-running-tasks    = { ns = "ECS/ContainerInsights", metric = "RunningTaskCount", stat = "Minimum", dims = { ClusterName = var.cluster_name, ServiceName = var.api_service }, op = "LessThanThreshold", threshold = 2, period = 60, evals = 3, points = 2 }
    worker-running-tasks = { ns = "ECS/ContainerInsights", metric = "RunningTaskCount", stat = "Minimum", dims = { ClusterName = var.cluster_name, ServiceName = var.worker_service }, op = "LessThanThreshold", threshold = 1, period = 60, evals = 3, points = 2 }
    asg-general-insvc    = { ns = "AWS/AutoScaling", metric = "GroupInServiceInstances", stat = "Minimum", dims = { AutoScalingGroupName = var.asg_name }, op = "LessThanThreshold", threshold = 2, period = 60, evals = 3, points = 2 }
    cluster-cpu          = { ns = "AWS/ECS", metric = "CPUReservation", stat = "Average", dims = { ClusterName = var.cluster_name }, op = "GreaterThanThreshold", threshold = 85, period = 60, evals = 3, points = 2 }
    cluster-mem          = { ns = "AWS/ECS", metric = "MemoryReservation", stat = "Average", dims = { ClusterName = var.cluster_name }, op = "GreaterThanThreshold", threshold = 85, period = 60, evals = 3, points = 2 }
    cp-general-full      = { ns = "AWS/ECS/ManagedScaling", metric = "CapacityProviderReservation", stat = "Average", dims = { ClusterName = var.cluster_name, CapacityProviderName = var.capacity_provider }, op = "GreaterThanThreshold", threshold = 100, period = 60, evals = 3, points = 2 }
    dlq-not-empty        = { ns = "AWS/SQS", metric = "ApproximateNumberOfMessagesVisible", stat = "Maximum", dims = { QueueName = var.dlq_name }, op = "GreaterThanOrEqualToThreshold", threshold = 1, period = 60, evals = 3, points = 2 }
    sqs-depth            = { ns = "AWS/SQS", metric = "ApproximateNumberOfMessagesVisible", stat = "Maximum", dims = { QueueName = var.queue_name }, op = "GreaterThanThreshold", threshold = 50, period = 60, evals = 3, points = 2 }
    sqs-age              = { ns = "AWS/SQS", metric = "ApproximateAgeOfOldestMessage", stat = "Maximum", dims = { QueueName = var.queue_name }, op = "GreaterThanThreshold", threshold = 300, period = 60, evals = 3, points = 2 }
    rds-cpu              = { ns = "AWS/RDS", metric = "CPUUtilization", stat = "Average", dims = { DBInstanceIdentifier = var.db_identifier }, op = "GreaterThanThreshold", threshold = 80, period = 60, evals = 3, points = 2 }
    rds-storage          = { ns = "AWS/RDS", metric = "FreeStorageSpace", stat = "Minimum", dims = { DBInstanceIdentifier = var.db_identifier }, op = "LessThanThreshold", threshold = 2147483648, period = 60, evals = 3, points = 2 }
  }
}

resource "aws_cloudwatch_metric_alarm" "this" {
  for_each            = local.alarms
  alarm_name          = "${var.name}-${each.key}"
  namespace           = each.value.ns
  metric_name         = each.value.metric
  statistic           = startswith(each.value.stat, "p") ? null : each.value.stat
  extended_statistic  = startswith(each.value.stat, "p") ? each.value.stat : null
  dimensions          = each.value.dims
  comparison_operator = each.value.op
  threshold           = each.value.threshold
  period              = each.value.period
  evaluation_periods  = each.value.evals
  datapoints_to_alarm = each.value.points
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alarms.arn]
  ok_actions          = [aws_sns_topic.alarms.arn]
}

# --- Painel ----------------------------------------------------------------------------

locals {
  widget = { type = "metric", width = 8, height = 6 }
  dashboard_widgets = [
    merge(local.widget, { x = 0, y = 0, properties = {
      title = "Tasks em execução por serviço", stat = "Maximum", metrics = [
        ["ECS/ContainerInsights", "RunningTaskCount", "ClusterName", var.cluster_name, "ServiceName", var.api_service],
        ["...", var.worker_service],
    ] } }),
    merge(local.widget, { x = 8, y = 0, properties = {
      title = "Reserva do cluster (%)", stat = "Average", metrics = [
        ["AWS/ECS", "CPUReservation", "ClusterName", var.cluster_name],
        [".", "MemoryReservation", ".", "."],
        ["AWS/ECS/ManagedScaling", "CapacityProviderReservation", "ClusterName", var.cluster_name, "CapacityProviderName", var.capacity_provider],
    ] } }),
    merge(local.widget, { x = 16, y = 0, properties = {
      title = "Instâncias EC2 (ASG)", stat = "Maximum", metrics = [
        ["AWS/AutoScaling", "GroupInServiceInstances", "AutoScalingGroupName", var.asg_name],
        [".", "GroupDesiredCapacity", ".", "."],
    ] } }),
    merge(local.widget, { x = 0, y = 6, properties = {
      title = "ALB: requisições e erros 5xx", stat = "Sum", metrics = [
        ["AWS/ApplicationELB", "RequestCount", "LoadBalancer", var.alb_arn_suffix],
        [".", "HTTPCode_Target_5XX_Count", ".", "."],
        [".", "HTTPCode_ELB_5XX_Count", ".", "."],
    ] } }),
    merge(local.widget, { x = 8, y = 6, properties = {
      title = "ALB: tempo de resposta (s)", stat = "Average", metrics = [
        ["AWS/ApplicationELB", "TargetResponseTime", "LoadBalancer", var.alb_arn_suffix, { stat = "p50" }],
        ["...", { stat = "p95" }],
    ] } }),
    merge(local.widget, { x = 16, y = 6, properties = {
      title = "Alvos saudáveis no ALB", stat = "Minimum", metrics = [
        ["AWS/ApplicationELB", "HealthyHostCount", "LoadBalancer", var.alb_arn_suffix, "TargetGroup", var.target_group_arn_suffix],
        [".", "UnHealthyHostCount", ".", ".", ".", "."],
    ] } }),
    merge(local.widget, { x = 0, y = 12, properties = {
      title = "Filas SQS (mensagens visíveis)", stat = "Maximum", metrics = [
        ["AWS/SQS", "ApproximateNumberOfMessagesVisible", "QueueName", var.queue_name],
        ["...", var.dlq_name],
    ] } }),
    merge(local.widget, { x = 8, y = 12, properties = {
      title = "Negócio: pedidos e faturamento (R$)", stat = "Sum", metrics = [
        [local.namespace, "OrdersCreated"],
        [".", "OrdersConfirmed"],
        [".", "RevenueConfirmedBRL", { yAxis = "right" }],
    ] } }),
    merge(local.widget, { x = 16, y = 12, properties = {
      title = "LLM: latência e erros", stat = "Average", metrics = [
        [local.namespace, "LLMLatencyMs", { stat = "p95" }],
        [".", "LLMLatencyMs", { stat = "Average" }],
        [".", "LLMErrors", { stat = "Sum", yAxis = "right" }],
        [".", "AppErrors", { stat = "Sum", yAxis = "right" }],
    ] } }),
    merge(local.widget, { x = 0, y = 18, width = 12, properties = {
      title = "RDS: CPU e conexões", stat = "Average", metrics = [
        ["AWS/RDS", "CPUUtilization", "DBInstanceIdentifier", var.db_identifier],
        [".", "DatabaseConnections", ".", ".", { yAxis = "right" }],
    ] } }),
  ]
}

resource "aws_cloudwatch_dashboard" "this" {
  dashboard_name = var.name
  dashboard_body = jsonencode({
    widgets = concat(
      [for w in local.dashboard_widgets : merge(w, {
        properties = merge({ region = var.region, view = "timeSeries", period = 60 }, w.properties)
      })],
      [{
        type = "alarm", x = 12, y = 18, width = 12, height = 6
        properties = {
          title  = "Alarmes"
          alarms = [for a in aws_cloudwatch_metric_alarm.this : a.arn]
        }
      }],
    )
  })
}

# --- Consultas salvas do Logs Insights ----------------------------------------------------

resource "aws_cloudwatch_query_definition" "trace" {
  name            = "${var.name}/rastrear-request-id"
  log_group_names = [var.api_log_group, var.worker_log_group]
  query_string    = <<-EOT
    fields @timestamp, @logStream, level, msg, request_id, tool, latency_ms, status, duration_ms, order_id, error
    | filter request_id = "COLE_O_REQUEST_ID"
    | sort @timestamp asc
  EOT
}

resource "aws_cloudwatch_query_definition" "errors" {
  name            = "${var.name}/erros-recentes"
  log_group_names = [var.api_log_group, var.worker_log_group]
  query_string    = <<-EOT
    fields @timestamp, @logStream, msg, request_id, error
    | filter level = "ERROR"
    | sort @timestamp desc
    | limit 50
  EOT
}

resource "aws_cloudwatch_query_definition" "llm_latency" {
  name            = "${var.name}/latencia-llm"
  log_group_names = [var.api_log_group]
  query_string    = <<-EOT
    filter msg = "llm_call"
    | stats count() as chamadas, avg(latency_ms) as media_ms, pct(latency_ms, 95) as p95_ms, sum(prompt_tokens) as tokens_entrada by bin(5m)
  EOT
}

# --- Auditoria: CloudTrail da região ---------------------------------------------------------

resource "aws_s3_bucket" "trail" {
  bucket        = "${var.name}-cloudtrail-${data.aws_caller_identity.current.account_id}-${var.region}"
  force_destroy = true # destroy reproduzível; em produção, retenha os logs
}

resource "aws_s3_bucket_public_access_block" "trail" {
  bucket                  = aws_s3_bucket.trail.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

locals {
  trail_arn = "arn:${data.aws_partition.current.partition}:cloudtrail:${var.region}:${data.aws_caller_identity.current.account_id}:trail/${var.name}-trail"
}

data "aws_iam_policy_document" "trail" {
  statement {
    sid       = "AclCheck"
    actions   = ["s3:GetBucketAcl"]
    resources = [aws_s3_bucket.trail.arn]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.trail_arn]
    }
  }
  statement {
    sid       = "Write"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.trail.arn}/AWSLogs/${data.aws_caller_identity.current.account_id}/*"]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "s3:x-amz-acl"
      values   = ["bucket-owner-full-control"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.trail_arn]
    }
  }
}

resource "aws_s3_bucket_policy" "trail" {
  bucket = aws_s3_bucket.trail.id
  policy = data.aws_iam_policy_document.trail.json
}

resource "aws_cloudtrail" "this" {
  name                          = "${var.name}-trail"
  s3_bucket_name                = aws_s3_bucket.trail.id
  is_multi_region_trail         = false
  include_global_service_events = false
  enable_log_file_validation    = true
  depends_on                    = [aws_s3_bucket_policy.trail]
}
