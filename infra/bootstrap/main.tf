# ------------------------------------------------------------------------------
# Bootstrap de la cuenta para el pipeline (se aplica una sola vez, a mano, con SSO).
#
#   - Bucket S3 del estado de Terraform (versionado, cifrado, solo TLS).
#   - Proveedor OIDC de GitHub Actions: el pipeline obtiene credenciales temporales
#     (1 h) sin guardar claves de AWS en GitHub.
#   - Rol "plan": solo lectura, lo puede asumir cualquier rama o PR del repositorio.
#   - Rol "deploy": solo lo puede asumir un job del ambiente "dev" de GitHub; sus
#     permisos están acotados por servicio, región y prefijo de nombre, y solo puede
#     crear roles que lleven el límite de permisos "nutrivia-dev-limite-permisos".
#
#   cd infra/bootstrap && terraform init && terraform apply
# ------------------------------------------------------------------------------

terraform {
  required_version = ">= 1.10.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

variable "region" {
  type    = string
  default = "us-east-1"
}

variable "repositorio" {
  # GitHub emite el claim "sub" con los identificadores inmutables del propietario y del
  # repositorio (propietario@id/nombre@id): si el repositorio se renombra o se borra y
  # alguien crea otro con el mismo nombre, ese otro NO puede asumir los roles.
  description = "Repositorio de GitHub autorizado, tal como aparece en el claim sub (propietario@id/nombre@id)"
  type        = string
  default     = "efrainx3@15133372/TallerEntrega2@1475716547"
}

variable "crear_proveedor_oidc" {
  description = "false si la cuenta ya tiene el proveedor OIDC de token.actions.githubusercontent.com"
  type        = bool
  default     = true
}

provider "aws" {
  region = var.region
  default_tags {
    tags = { Project = "nutrivia", Environment = "dev", ManagedBy = "terraform", Stack = "bootstrap" }
  }
}

data "aws_caller_identity" "actual" {}

locals {
  cuenta   = data.aws_caller_identity.actual.account_id
  prefijo  = "nutrivia-dev"
  oidc_url = "token.actions.githubusercontent.com"
  limite   = "arn:aws:iam::${local.cuenta}:policy/${local.prefijo}-limite-permisos"
}

# ---------------------------------------------------------------- Estado remoto

resource "aws_s3_bucket" "estado" {
  bucket = "nutrivia-tfstate-${local.cuenta}"
}

resource "aws_s3_bucket_versioning" "estado" {
  bucket = aws_s3_bucket.estado.id
  versioning_configuration { status = "Enabled" }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "estado" {
  bucket = aws_s3_bucket.estado.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}

resource "aws_s3_bucket_public_access_block" "estado" {
  bucket                  = aws_s3_bucket.estado.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_policy" "estado" {
  bucket = aws_s3_bucket.estado.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "SoloTLS"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.estado.arn, "${aws_s3_bucket.estado.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
}

# ---------------------------------------------------------------- OIDC de GitHub

resource "aws_iam_openid_connect_provider" "github" {
  count          = var.crear_proveedor_oidc ? 1 : 0
  url            = "https://${local.oidc_url}"
  client_id_list = ["sts.amazonaws.com"]
}

locals {
  oidc_arn = "arn:aws:iam::${local.cuenta}:oidc-provider/${local.oidc_url}"
}

data "aws_iam_policy_document" "confianza_plan" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.oidc_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_url}:aud"
      values   = ["sts.amazonaws.com"]
    }
    # Cualquier rama o pull request de ESTE repositorio (solo lectura).
    condition {
      test     = "StringLike"
      variable = "${local.oidc_url}:sub"
      values   = ["repo:${var.repositorio}:*"]
    }
  }
}

data "aws_iam_policy_document" "confianza_deploy" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.oidc_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_url}:aud"
      values   = ["sts.amazonaws.com"]
    }
    # Solo jobs que declaran "environment: dev" (reglas de protección de GitHub).
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_url}:sub"
      values   = ["repo:${var.repositorio}:environment:dev"]
    }
  }
}

# ---------------------------------------------------------------- Rol de plan (lectura)

resource "aws_iam_role" "plan" {
  #checkov:skip=CKV2_NUTRI_4:Rol del pipeline (no es de la carga de trabajo); su alcance lo fija la confianza OIDC
  name                 = "${local.prefijo}-gha-plan"
  assume_role_policy   = data.aws_iam_policy_document.confianza_plan.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy_attachment" "plan_lectura" {
  role       = aws_iam_role.plan.name
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

resource "aws_iam_role_policy" "plan" {
  name = "estado-y-validacion"
  role = aws_iam_role.plan.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "EstadoYBloqueo"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
        Resource = "${aws_s3_bucket.estado.arn}/nutrivia/*"
      },
      {
        Sid      = "ListarEstado"
        Effect   = "Allow"
        Action   = "s3:ListBucket"
        Resource = aws_s3_bucket.estado.arn
      },
      {
        # Políticas como código: IAM Access Analyzer valida las políticas del plan.
        Sid      = "ValidarPoliticas"
        Effect   = "Allow"
        Action   = ["access-analyzer:ValidatePolicy", "access-analyzer:CheckAccessNotGranted", "access-analyzer:CheckNoNewAccess"]
        Resource = "*"
      },
    ]
  })
}

# ---------------------------------------------------------------- Límite de permisos
# Techo de lo que puede hacer CUALQUIER rol que cree el pipeline: solo las acciones de
# datos que usa la carga de trabajo. Aunque el pipeline se comprometiera, no podría
# crear un rol con más poder que este (ni administrar IAM).

resource "aws_iam_policy" "limite" {
  name        = "${local.prefijo}-limite-permisos"
  description = "Límite de permisos de los roles de la carga de trabajo del diario (dev)"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "DatosDelDiario"
        Effect = "Allow"
        Action = [
          "dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem", "dynamodb:DeleteItem", "dynamodb:Query",
          "dynamodb:ConditionCheckItem", "dynamodb:DescribeStream", "dynamodb:GetRecords", "dynamodb:GetShardIterator", "dynamodb:ListStreams",
          "sqs:SendMessage", "sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:GetQueueAttributes", "sqs:ChangeMessageVisibility",
          "events:PutEvents", "sns:Publish",
        ]
        Resource = [
          "arn:aws:dynamodb:${var.region}:${local.cuenta}:table/${local.prefijo}-*",
          "arn:aws:sqs:${var.region}:${local.cuenta}:${local.prefijo}-*",
          "arn:aws:events:${var.region}:${local.cuenta}:event-bus/${local.prefijo}-*",
          "arn:aws:sns:${var.region}:${local.cuenta}:${local.prefijo}-*",
        ]
      },
      {
        Sid      = "FotosDeComidas"
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:GetObject"]
        Resource = "arn:aws:s3:::${local.prefijo}-documentos-*/*"
      },
      {
        Sid      = "SecretoApiNutricion"
        Effect   = "Allow"
        Action   = "secretsmanager:GetSecretValue"
        Resource = "arn:aws:secretsmanager:${var.region}:${local.cuenta}:secret:nutrivia-*"
      },
      {
        Sid    = "LambdaYCanary"
        Effect = "Allow"
        Action = ["lambda:InvokeFunction", "lambda:GetAlias", "lambda:UpdateAlias", "lambda:GetFunction", "lambda:GetProvisionedConcurrencyConfig"]
        Resource = [
          "arn:aws:lambda:${var.region}:${local.cuenta}:function:${local.prefijo}-*",
          "arn:aws:lambda:${var.region}:${local.cuenta}:function:CodeDeployHook_${local.prefijo}-*",
        ]
      },
      {
        Sid      = "HookDeCodeDeploy"
        Effect   = "Allow"
        Action   = ["codedeploy:GetDeployment", "codedeploy:PutLifecycleEventHookExecutionStatus"]
        Resource = "arn:aws:codedeploy:${var.region}:${local.cuenta}:deploymentgroup:${local.prefijo}-*"
      },
      {
        # Acciones que no admiten restricción por recurso.
        Sid    = "TelemetriaYCifrado"
        Effect = "Allow"
        Action = [
          "kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey", "kms:DescribeKey",
          "logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogGroups", "logs:DescribeLogStreams",
          "logs:GetLogEvents", "logs:FilterLogEvents",
          "xray:PutTraceSegments", "xray:PutTelemetryRecords", "xray:GetSamplingRules", "xray:GetSamplingTargets",
          "cloudwatch:PutMetricData", "cloudwatch:DescribeAlarms",
        ]
        Resource = "*"
      },
    ]
  })
}

# ---------------------------------------------------------------- Rol de despliegue

resource "aws_iam_role" "deploy" {
  #checkov:skip=CKV2_NUTRI_4:Rol del pipeline; es quien impone el límite a los roles que crea
  name                 = "${local.prefijo}-gha-deploy"
  assume_role_policy   = data.aws_iam_policy_document.confianza_deploy.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy" "deploy" {
  name = "despliegue-diario-dev"
  role = aws_iam_role.deploy.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "EstadoYBloqueo"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:ListBucket"]
        Resource = [aws_s3_bucket.estado.arn, "${aws_s3_bucket.estado.arn}/nutrivia/*"]
      },
      {
        # Recursos con nombre: solo los que empiezan por nutrivia-dev.
        Sid    = "RecursosConNombre"
        Effect = "Allow"
        Action = ["lambda:*", "dynamodb:*", "sqs:*", "sns:*", "pipes:*", "events:*", "s3:*"]
        Resource = [
          "arn:aws:lambda:${var.region}:${local.cuenta}:function:${local.prefijo}-*",
          "arn:aws:lambda:${var.region}:${local.cuenta}:function:CodeDeployHook_${local.prefijo}-*",
          "arn:aws:lambda:${var.region}:${local.cuenta}:event-source-mapping:*",
          "arn:aws:dynamodb:${var.region}:${local.cuenta}:table/${local.prefijo}-*",
          "arn:aws:sqs:${var.region}:${local.cuenta}:${local.prefijo}-*",
          "arn:aws:sns:${var.region}:${local.cuenta}:${local.prefijo}-*",
          "arn:aws:pipes:${var.region}:${local.cuenta}:pipe/${local.prefijo}-*",
          "arn:aws:events:${var.region}:${local.cuenta}:event-bus/${local.prefijo}-*",
          "arn:aws:events:${var.region}:${local.cuenta}:rule/${local.prefijo}-*",
          "arn:aws:events:${var.region}:${local.cuenta}:archive/${local.prefijo}-*",
          "arn:aws:s3:::${local.prefijo}-*",
        ]
      },
      {
        # Servicios cuyos recursos tienen identificadores aleatorios (o acciones sin
        # recurso): acotados a la región del proyecto.
        Sid    = "ServiciosPorRegion"
        Effect = "Allow"
        Action = [
          "apigateway:*", "wafv2:*", "cognito-idp:*", "cloudwatch:*", "logs:*", "xray:*", "codedeploy:*", "kms:*",
          "lambda:CreateEventSourceMapping", "lambda:ListEventSourceMappings", "lambda:GetAccountSettings", "lambda:ListFunctions",
          "events:ListEventBuses", "events:ListRules", "pipes:ListPipes", "sqs:ListQueues", "sns:ListTopics", "dynamodb:ListTables",
          "access-analyzer:ValidatePolicy", "access-analyzer:CheckAccessNotGranted",
        ]
        Resource  = "*"
        Condition = { StringEquals = { "aws:RequestedRegion" = var.region } }
      },
      {
        Sid      = "LecturaIam"
        Effect   = "Allow"
        Action   = ["iam:ListRoles", "iam:GetRole", "iam:GetRolePolicy", "iam:ListRolePolicies", "iam:ListAttachedRolePolicies", "iam:ListInstanceProfilesForRole", "iam:GetPolicy", "iam:GetPolicyVersion", "iam:ListRoleTags"]
        Resource = "*"
      },
      {
        # Solo crea o modifica roles nutrivia-dev-* que lleven el límite de permisos.
        Sid      = "RolesConLimite"
        Effect   = "Allow"
        Action   = ["iam:CreateRole", "iam:PutRolePolicy", "iam:AttachRolePolicy"]
        Resource = "arn:aws:iam::${local.cuenta}:role/${local.prefijo}-*"
        Condition = {
          StringEquals = { "iam:PermissionsBoundary" = local.limite }
        }
      },
      {
        Sid    = "AdministrarRolesPropios"
        Effect = "Allow"
        Action = [
          "iam:DeleteRole", "iam:DeleteRolePolicy", "iam:DetachRolePolicy", "iam:UpdateRole",
          "iam:UpdateAssumeRolePolicy", "iam:TagRole", "iam:UntagRole",
        ]
        Resource = "arn:aws:iam::${local.cuenta}:role/${local.prefijo}-*"
      },
      {
        Sid      = "EntregarRolesALosServicios"
        Effect   = "Allow"
        Action   = "iam:PassRole"
        Resource = "arn:aws:iam::${local.cuenta}:role/${local.prefijo}-*"
        Condition = {
          StringEquals = { "iam:PassedToService" = ["lambda.amazonaws.com", "pipes.amazonaws.com", "apigateway.amazonaws.com", "codedeploy.amazonaws.com"] }
        }
      },
      {
        Sid      = "RolesVinculadosAServicios"
        Effect   = "Allow"
        Action   = "iam:CreateServiceLinkedRole"
        Resource = "*"
        Condition = {
          StringEquals = { "iam:AWSServiceName" = ["ops.apigateway.amazonaws.com", "wafv2.amazonaws.com"] }
        }
      },
      {
        # Defensa en profundidad: aunque otra regla lo permitiera, nunca quitar el límite
        # ni tocar usuarios, claves de acceso o la propia política de límite.
        Sid    = "ProhibidoIam"
        Effect = "Deny"
        Action = [
          "iam:DeleteRolePermissionsBoundary", "iam:PutRolePermissionsBoundary",
          "iam:CreateUser", "iam:CreateAccessKey", "iam:CreateLoginProfile",
          "iam:CreatePolicy", "iam:CreatePolicyVersion", "iam:DeletePolicy", "iam:SetDefaultPolicyVersion",
        ]
        Resource = "*"
      },
      {
        # Solo puede borrar o deshabilitar llaves KMS del proyecto.
        Sid       = "ProhibidoKmsAjeno"
        Effect    = "Deny"
        Action    = ["kms:ScheduleKeyDeletion", "kms:DisableKey", "kms:PutKeyPolicy"]
        Resource  = "*"
        Condition = { StringNotEquals = { "aws:ResourceTag/Project" = "nutrivia" } }
      },
    ]
  })
}

output "rol_plan" {
  value = aws_iam_role.plan.arn
}

output "rol_deploy" {
  value = aws_iam_role.deploy.arn
}

output "bucket_estado" {
  value = aws_s3_bucket.estado.bucket
}

output "limite_permisos" {
  value = aws_iam_policy.limite.arn
}
