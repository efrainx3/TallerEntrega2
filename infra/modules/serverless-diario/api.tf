# ------------------------------------------------------------------------------
# API Gateway (REST, regional) con autorizador Cognito, validación y throttling.
#
# Se elige REST API y no HTTP API porque solo REST admite: asociación directa con
# AWS WAF, validación del cuerpo con JSON Schema y throttling por método.
# Costo: 3,50 USD por millón de peticiones frente a 1,00 USD de HTTP API (ver §4.3).
# ------------------------------------------------------------------------------

locals {
  rutas = {
    registrar = { resource = "comidas", method = "POST", path = "v1/comidas" }
    consultar = { resource = "comidas", method = "GET", path = "v1/comidas" }
    url_foto  = { resource = "fotos", method = "POST", path = "v1/comidas/fotos" }
  }
}

resource "aws_api_gateway_rest_api" "diario" {
  name        = "${var.name}-diario-api"
  description = "Diario de alimentos de NutriVia (serverless)"

  endpoint_configuration {
    types = ["REGIONAL"]
  }
}

# Valida firma, emisor, audiencia y expiración del ID token de Cognito ANTES de invocar
# la función: una petición sin token válido nunca consume Lambda.
resource "aws_api_gateway_authorizer" "cognito" {
  name            = "cognito-nutrivia"
  rest_api_id     = aws_api_gateway_rest_api.diario.id
  type            = "COGNITO_USER_POOLS"
  provider_arns   = [var.cognito_user_pool_arn]
  identity_source = "method.request.header.Authorization"
}

resource "aws_api_gateway_resource" "v1" {
  rest_api_id = aws_api_gateway_rest_api.diario.id
  parent_id   = aws_api_gateway_rest_api.diario.root_resource_id
  path_part   = "v1"
}

resource "aws_api_gateway_resource" "comidas" {
  rest_api_id = aws_api_gateway_rest_api.diario.id
  parent_id   = aws_api_gateway_resource.v1.id
  path_part   = "comidas"
}

resource "aws_api_gateway_resource" "fotos" {
  rest_api_id = aws_api_gateway_rest_api.diario.id
  parent_id   = aws_api_gateway_resource.comidas.id
  path_part   = "fotos"
}

# Primera línea de validación: un cuerpo mal formado se rechaza en API Gateway
# (sin costo de Lambda). La función repite las reglas de negocio (defensa en profundidad).
resource "aws_api_gateway_model" "registro_comida" {
  rest_api_id  = aws_api_gateway_rest_api.diario.id
  name         = "RegistroComida"
  content_type = "application/json"
  schema = jsonencode({
    "$schema"            = "http://json-schema.org/draft-04/schema#"
    type                 = "object"
    required             = ["tipoComida", "consumidaEn", "items"]
    additionalProperties = false
    properties = {
      tipoComida  = { type = "string", enum = ["desayuno", "media_manana", "almuerzo", "onces", "cena", "refrigerio"] }
      consumidaEn = { type = "string", maxLength = 40 }
      items = {
        type     = "array"
        minItems = 1
        maxItems = 20
        items = {
          type                 = "object"
          required             = ["alimentoId", "gramos"]
          additionalProperties = false
          properties = {
            alimentoId = { type = "string", pattern = "^[a-z0-9_]{2,40}$" }
            gramos     = { type = "number", minimum = 0, exclusiveMinimum = true, maximum = 2000 }
          }
        }
      }
      fotoKey = { type = ["string", "null"], maxLength = 200 }
      notas   = { type = ["string", "null"], maxLength = 500 }
    }
  })
}

resource "aws_api_gateway_request_validator" "completo" {
  rest_api_id                 = aws_api_gateway_rest_api.diario.id
  name                        = "cuerpo-y-parametros"
  validate_request_body       = true
  validate_request_parameters = true
}

resource "aws_api_gateway_method" "ruta" {
  for_each = local.rutas

  rest_api_id   = aws_api_gateway_rest_api.diario.id
  resource_id   = each.value.resource == "fotos" ? aws_api_gateway_resource.fotos.id : aws_api_gateway_resource.comidas.id
  http_method   = each.value.method
  authorization = "COGNITO_USER_POOLS"
  authorizer_id = aws_api_gateway_authorizer.cognito.id

  request_validator_id = each.key == "registrar" ? aws_api_gateway_request_validator.completo.id : null
  request_models       = each.key == "registrar" ? { "application/json" = aws_api_gateway_model.registro_comida.name } : null
  request_parameters = each.key == "registrar" ? {
    "method.request.header.Idempotency-Key" = true # obligatoria
  } : null
}

resource "aws_api_gateway_integration" "ruta" {
  for_each = local.rutas

  rest_api_id             = aws_api_gateway_rest_api.diario.id
  resource_id             = aws_api_gateway_method.ruta[each.key].resource_id
  http_method             = aws_api_gateway_method.ruta[each.key].http_method
  type                    = "AWS_PROXY"
  integration_http_method = "POST"
  uri                     = aws_lambda_alias.vivo[each.key].invoke_arn
  timeout_milliseconds    = 10000
}

# Solo ESTA API, en ESTE método y ruta, puede invocar el alias de cada función.
resource "aws_lambda_permission" "api" {
  for_each = local.rutas

  statement_id  = "PermitirApiGateway"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.fn[each.key].function_name
  qualifier     = aws_lambda_alias.vivo[each.key].name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_api_gateway_rest_api.diario.execution_arn}/*/${each.value.method}/${each.value.path}"
}

resource "aws_api_gateway_deployment" "diario" {
  rest_api_id = aws_api_gateway_rest_api.diario.id

  # Nuevo despliegue cuando cambia cualquier pieza de la API.
  triggers = {
    redeployment = sha1(jsonencode([
      aws_api_gateway_method.ruta, aws_api_gateway_integration.ruta,
      aws_api_gateway_model.registro_comida, aws_api_gateway_authorizer.cognito,
    ]))
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_cloudwatch_log_group" "api_acceso" {
  name              = "/aws/apigateway/${var.name}-diario-api"
  retention_in_days = var.log_retention_days
}

resource "aws_api_gateway_stage" "diario" {
  rest_api_id          = aws_api_gateway_rest_api.diario.id
  deployment_id        = aws_api_gateway_deployment.diario.id
  stage_name           = var.environment
  xray_tracing_enabled = true

  # Log de acceso estructurado (JSON): una línea por petición, sin cuerpo ni datos clínicos.
  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.api_acceso.arn
    format = jsonencode({
      requestId           = "$context.requestId"
      xrayTraceId         = "$context.xrayTraceId"
      ip                  = "$context.identity.sourceIp"
      usuario             = "$context.authorizer.claims.sub"
      metodo              = "$context.httpMethod"
      ruta                = "$context.resourcePath"
      estado              = "$context.status"
      latenciaMs          = "$context.responseLatency"
      latenciaIntegracion = "$context.integrationLatency"
      waf                 = "$context.wafResponseCode"
      error               = "$context.error.message"
    })
  }

  depends_on = [aws_api_gateway_account.cuenta]
}

# Throttling de la etapa (token bucket de API Gateway). Por encima, responde 429.
resource "aws_api_gateway_method_settings" "todas" {
  rest_api_id = aws_api_gateway_rest_api.diario.id
  stage_name  = aws_api_gateway_stage.diario.stage_name
  method_path = "*/*"

  settings {
    metrics_enabled        = true
    logging_level          = "ERROR"
    data_trace_enabled     = false # nunca registrar cuerpos: contienen datos de salud
    throttling_rate_limit  = var.api_rate_limit
    throttling_burst_limit = var.api_burst_limit
  }
}

# Límite más estricto para la ruta más costosa de abusar (emite URLs de subida).
resource "aws_api_gateway_method_settings" "fotos" {
  rest_api_id = aws_api_gateway_rest_api.diario.id
  stage_name  = aws_api_gateway_stage.diario.stage_name
  method_path = "v1/comidas/fotos/POST"

  settings {
    metrics_enabled        = true
    logging_level          = "ERROR"
    throttling_rate_limit  = var.photo_rate_limit
    throttling_burst_limit = var.photo_rate_limit * 2
  }
}

# Rol regional que API Gateway necesita para escribir en CloudWatch Logs.
resource "aws_iam_role" "apigw_logs" {
  count                = var.manage_apigw_account_role ? 1 : 0
  name                 = "${var.name}-apigw-logs"
  permissions_boundary = var.permissions_boundary_arn
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "apigateway.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "apigw_logs" {
  count      = var.manage_apigw_account_role ? 1 : 0
  role       = aws_iam_role.apigw_logs[0].name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonAPIGatewayPushToCloudWatchLogs"
}

resource "aws_api_gateway_account" "cuenta" {
  count               = var.manage_apigw_account_role ? 1 : 0
  cloudwatch_role_arn = aws_iam_role.apigw_logs[0].arn
}
