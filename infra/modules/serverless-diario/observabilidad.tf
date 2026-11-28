# ------------------------------------------------------------------------------
# Observabilidad: alarmas sobre los SLI, tablero y consultas guardadas.
# Todas las alarmas notifican al tema SNS de la Entrega 1.
# ------------------------------------------------------------------------------

locals {
  api_dims = {
    ApiName = aws_api_gateway_rest_api.diario.name
    Stage   = aws_api_gateway_stage.diario.stage_name
  }

  # Cualquier mensaje en una DLQ es un evento que no se procesó: se alerta desde el primero.
  dlqs = {
    comidas = aws_sqs_queue.comidas_dlq.name
    pipe    = aws_sqs_queue.pipe_dlq.name
    eventos = aws_sqs_queue.eventos_dlq.name
  }
}

resource "aws_cloudwatch_metric_alarm" "dlq_con_mensajes" {
  for_each            = local.dlqs
  alarm_name          = "${var.name}-dlq-${each.key}-con-mensajes"
  alarm_description   = "Hay eventos sin procesar en la DLQ ${each.value}. Revisar el atributo 'motivo' y reprocesar."
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateNumberOfMessagesVisible"
  dimensions          = { QueueName = each.value }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [var.alarm_topic_arn]
}

# SLI de frescura: el mensaje más viejo de la cola no debería pasar de 2 minutos.
resource "aws_cloudwatch_metric_alarm" "cola_atrasada" {
  alarm_name          = "${var.name}-comidas-procesamiento-atrasado"
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateAgeOfOldestMessage"
  dimensions          = { QueueName = aws_sqs_queue.comidas.name }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 5
  threshold           = 120
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [var.alarm_topic_arn]
}

# SLI de disponibilidad: proporción de respuestas 5xx sobre el total (cálculo métrico).
resource "aws_cloudwatch_metric_alarm" "api_errores_5xx" {
  alarm_name          = "${var.name}-diario-api-tasa-5xx"
  alarm_description   = "Más del 1 % de las peticiones terminan en 5xx (presupuesto de error del SLO de 99,9 %)."
  evaluation_periods  = 5
  datapoints_to_alarm = 3
  threshold           = 1
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [var.alarm_topic_arn]

  metric_query {
    id          = "tasa"
    expression  = "IF(total > 0, 100 * errores / total, 0)"
    label       = "Porcentaje de 5xx"
    return_data = true
  }

  metric_query {
    id = "errores"
    metric {
      namespace   = "AWS/ApiGateway"
      metric_name = "5XXError"
      dimensions  = local.api_dims
      period      = 60
      stat        = "Sum"
    }
  }

  metric_query {
    id = "total"
    metric {
      namespace   = "AWS/ApiGateway"
      metric_name = "Count"
      dimensions  = local.api_dims
      period      = 60
      stat        = "Sum"
    }
  }
}

# SLI de latencia: p95 de extremo a extremo en API Gateway.
resource "aws_cloudwatch_metric_alarm" "api_latencia_p95" {
  alarm_name          = "${var.name}-diario-api-latencia-p95"
  namespace           = "AWS/ApiGateway"
  metric_name         = "Latency"
  dimensions          = local.api_dims
  extended_statistic  = "p95"
  period              = 60
  evaluation_periods  = 5
  datapoints_to_alarm = 3
  threshold           = 800
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [var.alarm_topic_arn]
}

# Una función con throttling significa que se alcanzó su concurrencia reservada.
resource "aws_cloudwatch_metric_alarm" "lambda_throttles" {
  for_each            = local.functions
  alarm_name          = "${aws_lambda_function.fn[each.key].function_name}-throttles"
  namespace           = "AWS/Lambda"
  metric_name         = "Throttles"
  dimensions          = { FunctionName = aws_lambda_function.fn[each.key].function_name }
  statistic           = "Sum"
  period              = 60
  evaluation_periods  = 3
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [var.alarm_topic_arn]
}

resource "aws_cloudwatch_metric_alarm" "procesar_errores_transitorios" {
  alarm_name          = "${var.name}-procesar-errores-transitorios"
  namespace           = "NutriVia/Diario"
  metric_name         = "ErroresTransitorios"
  dimensions          = { Service = local.functions.procesar.service }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 20
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [var.alarm_topic_arn]
}

resource "aws_cloudwatch_dashboard" "diario" {
  dashboard_name = "${var.name}-diario"
  dashboard_body = jsonencode({
    widgets = [
      {
        type = "metric", x = 0, y = 0, width = 12, height = 6
        properties = {
          title   = "API: peticiones, 4xx y 5xx"
          region  = data.aws_region.actual.region
          stat    = "Sum"
          period  = 60
          metrics = [
            ["AWS/ApiGateway", "Count", "ApiName", local.api_dims.ApiName, "Stage", local.api_dims.Stage],
            [".", "4XXError", ".", ".", ".", "."],
            [".", "5XXError", ".", ".", ".", "."],
          ]
        }
      },
      {
        type = "metric", x = 12, y = 0, width = 12, height = 6
        properties = {
          title   = "API: latencia p50 / p95 / p99 (ms)"
          region  = data.aws_region.actual.region
          period  = 60
          metrics = [
            ["AWS/ApiGateway", "Latency", "ApiName", local.api_dims.ApiName, "Stage", local.api_dims.Stage, { stat = "p50" }],
            ["...", { stat = "p95" }],
            ["...", { stat = "p99" }],
          ]
        }
      },
      {
        type = "metric", x = 0, y = 6, width = 12, height = 6
        properties = {
          title   = "Flujo de eventos: registradas vs procesadas"
          region  = data.aws_region.actual.region
          stat    = "Sum"
          period  = 300
          metrics = [
            ["NutriVia/Diario", "ComidasRegistradas", "Service", local.functions.registrar.service],
            ["NutriVia/Diario", "ComidasProcesadas", "Service", local.functions.procesar.service],
            ["NutriVia/Diario", "EventosDuplicados", "Service", local.functions.procesar.service],
            ["NutriVia/Diario", "AlertasAdherencia", "Service", local.functions.procesar.service],
          ]
        }
      },
      {
        type = "metric", x = 12, y = 6, width = 12, height = 6
        properties = {
          title   = "Cola: antigüedad del mensaje más viejo (s) y DLQ"
          region  = data.aws_region.actual.region
          stat    = "Maximum"
          period  = 60
          metrics = [
            ["AWS/SQS", "ApproximateAgeOfOldestMessage", "QueueName", aws_sqs_queue.comidas.name],
            ["AWS/SQS", "ApproximateNumberOfMessagesVisible", "QueueName", aws_sqs_queue.comidas_dlq.name],
          ]
        }
      },
    ]
  })
}

data "aws_region" "actual" {}

# Consultas guardadas de CloudWatch Logs Insights para el diagnóstico.
resource "aws_cloudwatch_query_definition" "errores" {
  name            = "${var.name}/diario/errores-por-funcion"
  log_group_names = [for g in aws_cloudwatch_log_group.fn : g.name]
  query_string    = <<-EOT
    fields @timestamp, service, level, message, comidaId, messageId, exception.message
    | filter level in ["Error", "Warning"]
    | sort @timestamp desc
    | limit 100
  EOT
}

resource "aws_cloudwatch_query_definition" "arranques_en_frio" {
  name            = "${var.name}/diario/arranques-en-frio"
  log_group_names = [for g in aws_cloudwatch_log_group.fn : g.name]
  query_string    = <<-EOT
    filter type = "platform.report" and ispresent(record.metrics.initDurationMs)
    | stats count() as arranques, avg(record.metrics.initDurationMs) as initPromedioMs,
            pct(record.metrics.initDurationMs, 95) as initP95Ms by bin(1h)
  EOT
}

resource "aws_cloudwatch_query_definition" "rastrear_comida" {
  name            = "${var.name}/diario/rastrear-una-comida"
  log_group_names = concat([for g in aws_cloudwatch_log_group.fn : g.name], [aws_cloudwatch_log_group.api_acceso.name])
  query_string    = <<-EOT
    fields @timestamp, service, message, comidaId, pacienteId, xrayTraceId
    | filter comidaId = "REEMPLAZAR-POR-COMIDA-ID"
    | sort @timestamp asc
  EOT
}
