# ------------------------------------------------------------------------------
# Almacenamiento y colas
# ------------------------------------------------------------------------------

# Tabla única del diario. Bajo demanda: se paga por petición y absorbe los tres
# picos diarios (comidas) sin planificar capacidad.
resource "aws_dynamodb_table" "diario" {
  name         = "${var.name}-diario"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "pk"
  range_key    = "sk"

  attribute {
    name = "pk"
    type = "S"
  }

  attribute {
    name = "sk"
    type = "S"
  }

  # Los registros de idempotencia caducan solos a las 24 h.
  ttl {
    attribute_name = "expiraEn"
    enabled        = true
  }

  # El stream es la fuente del evento ComidaRegistrada (outbox sin doble escritura).
  stream_enabled   = true
  stream_view_type = "NEW_IMAGE"

  # Datos de salud: cifrado con la MISMA llave de datos de la infraestructura base.
  server_side_encryption {
    enabled     = true
    kms_key_arn = var.data_kms_key_arn
  }

  # Recuperación a un punto en el tiempo (últimos 35 días).
  point_in_time_recovery {
    enabled = true
  }

  deletion_protection_enabled = var.environment == "prod"
}

# Cola de trabajo del consumidor. Solo lleva identificadores (claim check), sin datos
# clínicos; por eso basta el cifrado administrado por SQS (SSE-SQS).
resource "aws_sqs_queue" "comidas_dlq" {
  name                      = "${var.name}-comidas-dlq"
  message_retention_seconds = 1209600 # 14 días para analizar y reprocesar
  sqs_managed_sse_enabled   = true
}

resource "aws_sqs_queue" "comidas" {
  name = "${var.name}-comidas"

  # Regla de AWS: al menos 6 veces el timeout de la función consumidora.
  visibility_timeout_seconds = 6 * local.functions.procesar.timeout
  message_retention_seconds  = 345600 # 4 días
  receive_wait_time_seconds  = 20     # sondeo largo: menos recepciones vacías (costo)
  sqs_managed_sse_enabled    = true

  # Tras 5 recepciones fallidas, SQS mueve el mensaje a la DLQ.
  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.comidas_dlq.arn
    maxReceiveCount     = 5
  })
}

# Solo la cola de comidas puede usar esta DLQ (y redirigir desde ella al reprocesar).
resource "aws_sqs_queue_redrive_allow_policy" "comidas_dlq" {
  queue_url = aws_sqs_queue.comidas_dlq.id
  redrive_allow_policy = jsonencode({
    redrivePermission = "byQueue"
    sourceQueueArns   = [aws_sqs_queue.comidas.arn]
  })
}

# DLQ del pipe: registros del stream que no se pudieron entregar a la cola.
resource "aws_sqs_queue" "pipe_dlq" {
  name                      = "${var.name}-pipe-dlq"
  message_retention_seconds = 1209600
  sqs_managed_sse_enabled   = true
}

# DLQ de la regla de EventBridge: alertas que no llegaron a la cola de trabajos.
resource "aws_sqs_queue" "eventos_dlq" {
  name                      = "${var.name}-eventos-dlq"
  message_retention_seconds = 1209600
  sqs_managed_sse_enabled   = true
}
