# ------------------------------------------------------------------------------
# Arquitectura orientada a eventos
#
#   DynamoDB Stream --(Pipe: filtra INSERT de COMIDA y transforma)--> SQS comidas
#   Lambda procesar --(PutEvents AlertaAdherencia)--> bus nutrivia-<env>-eventos
#   Regla del bus --> cola de trabajos EXISTENTE de la infraestructura base (worker ECS)
# ------------------------------------------------------------------------------

resource "aws_pipes_pipe" "comida_registrada" {
  name     = "${var.name}-comida-registrada"
  role_arn = aws_iam_role.pipe.arn
  source   = aws_dynamodb_table.diario.stream_arn
  target   = aws_sqs_queue.comidas.arn

  source_parameters {
    dynamodb_stream_parameters {
      starting_position                  = "LATEST"
      batch_size                         = 10
      maximum_batching_window_in_seconds = 1
      maximum_retry_attempts             = 10
      maximum_record_age_in_seconds      = 3600
      # Si un lote falla, el pipe lo divide en mitades para aislar el registro problemático.
      on_partial_batch_item_failure = "AUTOMATIC_BISECT"

      dead_letter_config {
        arn = aws_sqs_queue.pipe_dlq.arn
      }
    }

    # Solo inserciones de comidas: se ignoran resúmenes, metas e idempotencia,
    # y también las modificaciones (MODIFY) que hace el propio consumidor.
    filter_criteria {
      filter {
        pattern = jsonencode({
          eventName = ["INSERT"]
          dynamodb = {
            NewImage = {
              tipoRegistro = { S = ["COMIDA"] }
            }
          }
        })
      }
    }
  }

  target_parameters {
    # Evento de dominio versionado y mínimo: identificadores, sin datos clínicos.
    input_template = <<-EOT
      {"tipo":"ComidaRegistrada","version":1,"eventoId":"<$.eventID>","pk":"<$.dynamodb.Keys.pk.S>","sk":"<$.dynamodb.Keys.sk.S>","pacienteId":"<$.dynamodb.NewImage.pacienteId.S>","comidaId":"<$.dynamodb.NewImage.comidaId.S>","fecha":"<$.dynamodb.NewImage.fecha.S>"}
    EOT
  }

  depends_on = [aws_iam_role_policy.pipe]
}

# Bus propio del dominio: desacopla a los productores de quién consume las alertas.
resource "aws_cloudwatch_event_bus" "eventos" {
  name = "${var.name}-eventos"
}

# Archivo de 30 días: permite REPRODUCIR eventos tras un incidente en un consumidor.
resource "aws_cloudwatch_event_archive" "eventos" {
  name             = "${var.name}-eventos"
  event_source_arn = aws_cloudwatch_event_bus.eventos.arn
  retention_days   = 30
}

resource "aws_cloudwatch_event_rule" "alerta_adherencia" {
  name           = "${var.name}-alerta-adherencia"
  event_bus_name = aws_cloudwatch_event_bus.eventos.name
  event_pattern = jsonencode({
    source        = ["nutrivia.diario"]
    "detail-type" = ["AlertaAdherencia"]
  })
}

# Integración real con la infraestructura base: la alerta llega a la cola que ya consume el worker ECS.
resource "aws_cloudwatch_event_target" "alerta_a_cola_trabajos" {
  rule           = aws_cloudwatch_event_rule.alerta_adherencia.name
  event_bus_name = aws_cloudwatch_event_bus.eventos.name
  target_id      = "cola-trabajos-ecs"
  arn            = var.jobs_queue_arn

  # EventBridge reintenta con espera exponencial hasta 24 veces durante 1 hora...
  retry_policy {
    maximum_event_age_in_seconds = 3600
    maximum_retry_attempts       = 24
  }

  # ...y lo que no se entrega queda en una DLQ en vez de perderse.
  dead_letter_config {
    arn = aws_sqs_queue.eventos_dlq.arn
  }
}

# La cola de trabajos de la infraestructura base no tenía política de recurso; se agrega una que
# permite escribir SOLO a esta regla (condición aws:SourceArn).
resource "aws_sqs_queue_policy" "jobs_desde_eventbridge" {
  queue_url = var.jobs_queue_url
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "AlertasDesdeEventBridge"
      Effect    = "Allow"
      Principal = { Service = "events.amazonaws.com" }
      Action    = "sqs:SendMessage"
      Resource  = var.jobs_queue_arn
      Condition = { ArnEquals = { "aws:SourceArn" = aws_cloudwatch_event_rule.alerta_adherencia.arn } }
    }]
  })
}

resource "aws_sqs_queue_policy" "eventos_dlq" {
  queue_url = aws_sqs_queue.eventos_dlq.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DlqDesdeEventBridge"
      Effect    = "Allow"
      Principal = { Service = "events.amazonaws.com" }
      Action    = "sqs:SendMessage"
      Resource  = aws_sqs_queue.eventos_dlq.arn
      Condition = { ArnEquals = { "aws:SourceArn" = aws_cloudwatch_event_rule.alerta_adherencia.arn } }
    }]
  })
}
