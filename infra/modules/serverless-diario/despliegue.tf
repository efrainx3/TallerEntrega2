# ------------------------------------------------------------------------------
# Despliegue canary con AWS CodeDeploy sobre el alias "vivo" de cada función.
#
# Terraform publica una versión nueva en cada cambio (publish = true) pero NO mueve
# el alias (ver lifecycle en funciones.tf). El pipeline crea un despliegue de
# CodeDeploy por función que:
#   1. ejecuta la prueba de humo (hook BeforeAllowTraffic) contra la versión nueva;
#   2. envía el 10 % del tráfico a la versión nueva durante 5 minutos;
#   3. si ninguna alarma salta, pasa el 100 %; si salta, devuelve el alias a la
#      versión anterior (rollback automático) sin intervención humana.
# ------------------------------------------------------------------------------

resource "aws_codedeploy_app" "diario" {
  name             = "${var.name}-diario"
  compute_platform = "Lambda"
}

# Rol de servicio de CodeDeploy. La política administrada "Limited" solo le permite
# mover alias, leer alarmas e invocar funciones cuyo nombre empieza por CodeDeployHook_.
resource "aws_iam_role" "codedeploy" {
  name                 = "${var.name}-codedeploy"
  permissions_boundary = var.permissions_boundary_arn
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "codedeploy.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.actual.account_id } }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "codedeploy" {
  role       = aws_iam_role.codedeploy.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSCodeDeployRoleForLambdaLimited"
}

# Criterio de rollback 1: cualquier error no controlado en el alias durante el canary.
# El alias tiene su propia dimensión (Resource = función:alias) en CloudWatch.
resource "aws_cloudwatch_metric_alarm" "alias_errores" {
  for_each            = local.functions
  alarm_name          = "${aws_lambda_function.fn[each.key].function_name}-vivo-errores"
  alarm_description   = "Errores no controlados en el alias vivo. Detiene y revierte el despliegue canary."
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  dimensions          = { FunctionName = aws_lambda_function.fn[each.key].function_name, Resource = "${aws_lambda_function.fn[each.key].function_name}:vivo" }
  statistic           = "Sum"
  period              = 60
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [var.alarm_topic_arn]
}

# Criterio de rollback 2: p99 de duración del alias por encima de 2 s (regresión de rendimiento).
resource "aws_cloudwatch_metric_alarm" "alias_duracion_p99" {
  for_each            = { for k, v in local.functions : k => v if k != "procesar" }
  alarm_name          = "${aws_lambda_function.fn[each.key].function_name}-vivo-duracion-p99"
  alarm_description   = "p99 de duración del alias vivo mayor que 2 s durante 2 minutos."
  namespace           = "AWS/Lambda"
  metric_name         = "Duration"
  dimensions          = { FunctionName = aws_lambda_function.fn[each.key].function_name, Resource = "${aws_lambda_function.fn[each.key].function_name}:vivo" }
  extended_statistic  = "p99"
  period              = 60
  evaluation_periods  = 2
  threshold           = 2000
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [var.alarm_topic_arn]
}

resource "aws_codedeploy_deployment_group" "fn" {
  for_each               = local.functions
  app_name               = aws_codedeploy_app.diario.name
  deployment_group_name  = replace(each.key, "_", "-")
  service_role_arn       = aws_iam_role.codedeploy.arn
  deployment_config_name = var.deployment_config

  deployment_style {
    deployment_option = "WITH_TRAFFIC_CONTROL"
    deployment_type   = "BLUE_GREEN"
  }

  # Criterio de rollback 3: los síntomas que ve el paciente (tasa de 5xx y p95 de la API).
  alarm_configuration {
    enabled = true
    alarms = concat(
      [aws_cloudwatch_metric_alarm.alias_errores[each.key].alarm_name],
      each.key == "procesar" ? [] : [
        aws_cloudwatch_metric_alarm.alias_duracion_p99[each.key].alarm_name,
        aws_cloudwatch_metric_alarm.api_errores_5xx.alarm_name,
        aws_cloudwatch_metric_alarm.api_latencia_p95.alarm_name,
      ],
    )
  }

  auto_rollback_configuration {
    enabled = true
    events  = ["DEPLOYMENT_FAILURE", "DEPLOYMENT_STOP_ON_ALARM"]
  }
}

# ---------------------------------------------------------------- Hook de prueba de humo

data "archive_file" "hook" {
  type        = "zip"
  source_file = "${path.module}/hook/prueba_humo.py"
  output_path = "${path.module}/hook/prueba_humo.zip"
}

resource "aws_cloudwatch_log_group" "hook" {
  name              = "/aws/lambda/CodeDeployHook_${var.name}-prueba-humo"
  retention_in_days = var.log_retention_days
}

resource "aws_iam_role" "hook" {
  name                 = "${var.name}-hook-prueba-humo"
  permissions_boundary = var.permissions_boundary_arn
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# El hook solo puede: leer el despliegue, informar su resultado, invocar versiones de
# las cuatro funciones del diario y escribir en su grupo de logs.
resource "aws_iam_role_policy" "hook" {
  name = "prueba-humo"
  role = aws_iam_role.hook.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "LeerDespliegueEInformar"
        Effect   = "Allow"
        Action   = ["codedeploy:GetDeployment", "codedeploy:PutLifecycleEventHookExecutionStatus"]
        Resource = "arn:aws:codedeploy:${data.aws_region.actual.region}:${data.aws_caller_identity.actual.account_id}:deploymentgroup:${aws_codedeploy_app.diario.name}/*"
      },
      {
        Sid      = "InvocarVersionesNuevas"
        Effect   = "Allow"
        Action   = "lambda:InvokeFunction"
        Resource = [for f in aws_lambda_function.fn : "${f.arn}:*"]
      },
      {
        Sid      = "Logs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.hook.arn}:*"
      },
      {
        Sid      = "Trazas"
        Effect   = "Allow"
        Action   = ["xray:PutTraceSegments", "xray:PutTelemetryRecords"]
        Resource = "*"
      },
    ]
  })
}

resource "aws_lambda_function" "hook" {
  # El prefijo CodeDeployHook_ es el único que el rol "Limited" de CodeDeploy puede invocar.
  function_name    = "CodeDeployHook_${var.name}-prueba-humo"
  role             = aws_iam_role.hook.arn
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "prueba_humo.handler"
  filename         = data.archive_file.hook.output_path
  source_code_hash = data.archive_file.hook.output_base64sha256
  timeout          = 60
  memory_size      = 256

  tracing_config {
    mode = "Active"
  }

  environment {
    variables = { PREFIJO_FUNCIONES = "${var.name}-" }
  }

  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.hook.name
  }

  depends_on = [aws_iam_role_policy.hook]
}
