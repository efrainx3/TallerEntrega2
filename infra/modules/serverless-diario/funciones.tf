# ------------------------------------------------------------------------------
# Funciones Lambda: un paquete, cuatro funciones, cuatro roles.
# ------------------------------------------------------------------------------

locals {
  handler = "NutriVia.Diario.Funciones::NutriVia.Diario.Funciones"

  # reserved = concurrencia RESERVADA: garantiza capacidad a la función y, a la vez,
  # le pone techo para que un pico o un abuso no agote la cuota de la cuenta.
  functions = {
    registrar = {
      handler  = "${local.handler}.Api.RegistrarComidaFuncion::ManejarAsync"
      memory   = 1024
      timeout  = 10
      reserved = 50
      service  = "registrar-comida"
    }
    consultar = {
      handler  = "${local.handler}.Api.ConsultarComidasFuncion::ManejarAsync"
      memory   = 1024
      timeout  = 10
      reserved = 30
      service  = "consultar-comidas"
    }
    url_foto = {
      handler  = "${local.handler}.Api.GenerarUrlFotoFuncion::ManejarAsync"
      memory   = 512
      timeout  = 5
      reserved = 10
      service  = "url-foto"
    }
    procesar = {
      handler = "${local.handler}.Procesador.ProcesarComidaFuncion::ManejarAsync"
      memory  = 1024
      timeout = 30
      # Debe ser >= la concurrencia máxima del event source mapping (recomendación de AWS).
      reserved = var.processor_max_concurrency + 2
      service  = "procesar-comida"
    }
  }

  env_comunes = {
    TABLA_DIARIO                 = aws_dynamodb_table.diario.name
    BUS_EVENTOS                  = aws_cloudwatch_event_bus.eventos.name
    COLA_DLQ_URL                 = aws_sqs_queue.comidas_dlq.url
    BUCKET_DOCUMENTOS            = var.documents_bucket_name
    URL_API_NUTRICION            = var.nutrition_api_url
    SECRETO_API_NUTRICION_ARN    = var.nutrition_api_secret_arn # solo el ARN, nunca el valor
    POWERTOOLS_METRICS_NAMESPACE = "NutriVia/Diario"
    POWERTOOLS_LOG_LEVEL         = "Information"
    POWERTOOLS_LOGGER_CASE       = "CamelCase" # claves de log en camelCase (comidaId, xrayTraceId)
  }
}

resource "aws_cloudwatch_log_group" "fn" {
  for_each          = local.functions
  name              = "/aws/lambda/${var.name}-${replace(each.key, "_", "-")}"
  retention_in_days = var.log_retention_days
}

resource "aws_lambda_function" "fn" {
  for_each = local.functions

  function_name = "${var.name}-${replace(each.key, "_", "-")}"
  role          = aws_iam_role.fn[each.key].arn
  runtime       = "dotnet10"
  architectures = ["arm64"] # Graviton: menor precio por GB-s que x86
  handler       = each.value.handler

  filename         = var.lambda_package_path
  source_code_hash = filebase64sha256(var.lambda_package_path)

  memory_size = each.value.memory
  timeout     = each.value.timeout
  # -1 = sin reserva (cuentas nuevas con cuota de concurrencia reducida; ver variable).
  reserved_concurrent_executions = var.use_reserved_concurrency ? each.value.reserved : -1

  # SnapStart actúa sobre versiones publicadas: se publica una versión por despliegue.
  publish = true

  dynamic "snap_start" {
    for_each = var.enable_snapstart ? [1] : []
    content {
      apply_on = "PublishedVersions"
    }
  }

  tracing_config {
    mode = "Active" # trazas X-Ray de extremo a extremo con API Gateway
  }

  # Logs en JSON con nivel controlado desde la infraestructura.
  logging_config {
    log_format            = "JSON"
    application_log_level = "INFO"
    system_log_level      = "WARN"
    log_group             = aws_cloudwatch_log_group.fn[each.key].name
  }

  environment {
    variables = merge(local.env_comunes, { POWERTOOLS_SERVICE_NAME = each.value.service })
  }

  depends_on = [aws_iam_role_policy.fn]
}

# Alias estable: API Gateway y SQS invocan "vivo". Terraform lo crea apuntando a la
# primera versión; desde entonces lo mueve CodeDeploy (canary, ver despliegue.tf), que
# reparte el tráfico entre la versión vigente y la nueva y revierte si saltan alarmas.
resource "aws_lambda_alias" "vivo" {
  for_each         = local.functions
  name             = "vivo"
  function_name    = aws_lambda_function.fn[each.key].function_name
  function_version = aws_lambda_function.fn[each.key].version

  lifecycle {
    ignore_changes = [function_version, routing_config]
  }
}

# Trigger del consumidor: Lambda sondea la cola y entrega lotes.
resource "aws_lambda_event_source_mapping" "comidas" {
  event_source_arn                   = aws_sqs_queue.comidas.arn
  function_name                      = aws_lambda_alias.vivo["procesar"].arn
  batch_size                         = 10
  maximum_batching_window_in_seconds = 2

  # Reintenta SOLO los mensajes que fallaron, no el lote completo.
  function_response_types = ["ReportBatchItemFailures"]

  scaling_config {
    maximum_concurrency = var.processor_max_concurrency
  }
}
