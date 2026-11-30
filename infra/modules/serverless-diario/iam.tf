# ------------------------------------------------------------------------------
# IAM con mínimo privilegio: un rol por función, acciones exactas, recursos exactos.
# ------------------------------------------------------------------------------

locals {
  llave_datos_lectura = {
    sid       = "UsarLlaveDeDatos"
    actions   = ["kms:Decrypt", "kms:GenerateDataKey"] # tabla y stream cifrados con la llave de datos
    resources = [var.data_kms_key_arn]
  }

  permisos = {
    registrar = [
      {
        sid       = "EscribirComidaEIdempotencia"
        actions   = ["dynamodb:PutItem", "dynamodb:GetItem"] # TransactWriteItems exige PutItem por elemento
        resources = [aws_dynamodb_table.diario.arn]
      },
      local.llave_datos_lectura,
    ]

    consultar = [
      {
        sid       = "LeerDiario"
        actions   = ["dynamodb:Query", "dynamodb:GetItem"] # sin escritura
        resources = [aws_dynamodb_table.diario.arn]
      },
      local.llave_datos_lectura,
    ]

    url_foto = [
      {
        # La URL prefirmada actúa con ESTE rol: solo PutObject y solo bajo pacientes/.
        sid       = "SubirFotosDeComidas"
        actions   = ["s3:PutObject"]
        resources = ["${var.documents_bucket_arn}/pacientes/*"]
      },
      {
        sid       = "CifrarFotos"
        actions   = ["kms:GenerateDataKey"] # el bucket cifra por defecto con la llave de datos
        resources = [var.data_kms_key_arn]
      },
    ]

    procesar = concat([
      {
        sid       = "ActualizarComidaYResumen"
        actions   = ["dynamodb:GetItem", "dynamodb:UpdateItem"]
        resources = [aws_dynamodb_table.diario.arn]
      },
      {
        sid       = "ConsumirCola"
        actions   = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:ChangeMessageVisibility", "sqs:GetQueueAttributes"]
        resources = [aws_sqs_queue.comidas.arn]
      },
      {
        sid       = "EnviarErroresPermanentesALaDlq"
        actions   = ["sqs:SendMessage"]
        resources = [aws_sqs_queue.comidas_dlq.arn]
      },
      {
        sid       = "PublicarAlertas"
        actions   = ["events:PutEvents"]
        resources = [aws_cloudwatch_event_bus.eventos.arn]
      },
      local.llave_datos_lectura,
      ],
      # Solo si se configuró la API externa: lectura de UN secreto concreto.
      var.nutrition_api_secret_arn == "" ? [] : [{
        sid       = "LeerSecretoApiNutricion"
        actions   = ["secretsmanager:GetSecretValue"]
        resources = [var.nutrition_api_secret_arn]
      }]
    )
  }
}

data "aws_iam_policy_document" "lambda_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "fn" {
  for_each             = local.functions
  name                 = "${var.name}-fn-${replace(each.key, "_", "-")}"
  permissions_boundary = var.permissions_boundary_arn
  assume_role_policy   = data.aws_iam_policy_document.lambda_trust.json
}

data "aws_iam_policy_document" "fn" {
  for_each = local.functions

  # Escribir solo en SU grupo de logs (no se usa la política administrada genérica).
  statement {
    sid       = "EscribirLogsPropios"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.fn[each.key].arn}:*"]
  }

  # X-Ray no admite restricción por recurso.
  statement {
    sid       = "EnviarTrazas"
    actions   = ["xray:PutTraceSegments", "xray:PutTelemetryRecords"]
    resources = ["*"]
  }

  dynamic "statement" {
    for_each = local.permisos[each.key]
    content {
      sid       = statement.value.sid
      actions   = statement.value.actions
      resources = statement.value.resources
    }
  }
}

resource "aws_iam_role_policy" "fn" {
  for_each = local.functions
  name     = "minimo-privilegio"
  role     = aws_iam_role.fn[each.key].id
  policy   = data.aws_iam_policy_document.fn[each.key].json
}

# ---------------------------------------------------------------- Rol del pipe

data "aws_caller_identity" "actual" {}

data "aws_iam_policy_document" "pipe_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["pipes.amazonaws.com"]
    }
    # Evita el "confused deputy": solo pipes de esta cuenta.
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.actual.account_id]
    }
  }
}

resource "aws_iam_role" "pipe" {
  name                 = "${var.name}-pipe-comidas"
  permissions_boundary = var.permissions_boundary_arn
  assume_role_policy   = data.aws_iam_policy_document.pipe_trust.json
}

data "aws_iam_policy_document" "pipe" {
  statement {
    sid       = "LeerStream"
    actions   = ["dynamodb:DescribeStream", "dynamodb:GetRecords", "dynamodb:GetShardIterator", "dynamodb:ListStreams"]
    resources = [aws_dynamodb_table.diario.stream_arn]
  }
  statement {
    sid       = "EntregarEnCola"
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.comidas.arn, aws_sqs_queue.pipe_dlq.arn]
  }
  statement {
    sid       = "DescifrarStream"
    actions   = ["kms:Decrypt"]
    resources = [var.data_kms_key_arn]
  }
}

resource "aws_iam_role_policy" "pipe" {
  name   = "minimo-privilegio"
  role   = aws_iam_role.pipe.id
  policy = data.aws_iam_policy_document.pipe.json
}
