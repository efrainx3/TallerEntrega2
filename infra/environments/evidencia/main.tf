# ------------------------------------------------------------------------------
# Ambiente independiente "evidencia" (dev).
# Crea los recursos mínimos que en la infraestructura base aportan sus módulos (llave KMS,
# bucket de documentos, Cognito, cola de trabajos y tema de alarmas) y despliega
# encima el módulo serverless-diario. Úsalo si la infraestructura base no está desplegada.
#
#   cd infra/environments/evidencia
#   terraform init
#   terraform plan -out=tfplan
#   terraform apply tfplan
# ------------------------------------------------------------------------------

terraform {
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
  # Estado remoto en S3 con bloqueo nativo (use_lockfile): el pipeline y las personas
  # comparten el mismo estado. El bucket se pasa en "terraform init -backend-config"
  # (lo crea infra/bootstrap).
  backend "s3" {
    key          = "nutrivia/dev/serverless-diario.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}

variable "region" {
  type    = string
  default = "us-east-1"
}

variable "alarm_email" {
  description = "Correo para recibir las alarmas (opcional; hay que confirmar la suscripción)"
  type        = string
  default     = ""
}

variable "use_reserved_concurrency" {
  description = "false si la cuota de concurrencia de Lambda de la cuenta es menor que 1.000"
  type        = bool
  default     = true
}

provider "aws" {
  region = var.region
  default_tags {
    tags = {
      Project     = "nutrivia"
      Environment = "dev"
      ManagedBy   = "terraform"
      DataClass   = "sintetico"
    }
  }
}

locals {
  name = "nutrivia-dev"
}

data "aws_caller_identity" "actual" {}

# ---------------------------------------------------------------- Equivalente a module.security
resource "aws_kms_key" "datos" {
  description             = "Llave de datos de NutriVia (dev)"
  enable_key_rotation     = true
  deletion_window_in_days = 7
}

resource "aws_kms_alias" "datos" {
  name          = "alias/${local.name}-datos"
  target_key_id = aws_kms_key.datos.key_id
}

# ---------------------------------------------------------------- Equivalente a module.storage
resource "aws_s3_bucket" "documentos" {
  bucket        = "${local.name}-documentos-${data.aws_caller_identity.actual.account_id}"
  force_destroy = true # solo dev: permite destruir el bucket con las fotos de prueba
}

resource "aws_s3_bucket_public_access_block" "documentos" {
  bucket                  = aws_s3_bucket.documentos.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "documentos" {
  bucket = aws_s3_bucket.documentos.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.datos.arn
    }
    bucket_key_enabled = true
  }
}

# Cola que en la infraestructura base consume el worker ECS. Aquí sirve para comprobar que llegan las alertas.
resource "aws_sqs_queue" "trabajos" {
  name                    = "${local.name}-trabajos"
  sqs_managed_sse_enabled = true
}

# ---------------------------------------------------------------- Equivalente a module.identity
resource "aws_cognito_user_pool" "usuarios" {
  name                     = "${local.name}-usuarios"
  username_attributes      = ["email"]
  auto_verified_attributes = ["email"]
  deletion_protection      = "INACTIVE"

  password_policy {
    minimum_length    = 12
    require_lowercase = true
    require_uppercase = true
    require_numbers   = true
    require_symbols   = false
  }

  # Atributo que la función usa para vincular al paciente con su clínica.
  schema {
    name                     = "clinica_id"
    attribute_data_type      = "String"
    mutable                  = true
    developer_only_attribute = false
    string_attribute_constraints {
      min_length = 1
      max_length = 64
    }
  }
}

resource "aws_cognito_user_pool_client" "app" {
  name            = "${local.name}-app-movil"
  user_pool_id    = aws_cognito_user_pool.usuarios.id
  generate_secret = false

  # USER_PASSWORD_AUTH solo se habilita en dev para el script de evidencias.
  explicit_auth_flows = ["ALLOW_USER_SRP_AUTH", "ALLOW_USER_PASSWORD_AUTH", "ALLOW_REFRESH_TOKEN_AUTH"]
  read_attributes     = ["email", "custom:clinica_id"]
  write_attributes    = ["email"] # el paciente no puede cambiar su propia clínica

  id_token_validity      = 60
  access_token_validity  = 60
  refresh_token_validity = 1
  token_validity_units {
    id_token      = "minutes"
    access_token  = "minutes"
    refresh_token = "days"
  }
}

resource "aws_cognito_user_group" "grupos" {
  for_each     = toset(["paciente", "cuidador", "nutricionista", "medico", "admin_clinica"])
  name         = each.key
  user_pool_id = aws_cognito_user_pool.usuarios.id
}

# ---------------------------------------------------------------- Equivalente a module.observability
resource "aws_sns_topic" "alarmas" {
  name = "${local.name}-alarmas"
}

resource "aws_sns_topic_subscription" "correo" {
  count     = var.alarm_email == "" ? 0 : 1
  topic_arn = aws_sns_topic.alarmas.arn
  protocol  = "email"
  endpoint  = var.alarm_email
}

# ---------------------------------------------------------------- Flujo serverless
module "diario" {
  source = "../../modules/serverless-diario"

  name                = local.name
  environment         = "dev"
  lambda_package_path = "${path.root}/../../../artefactos/nutrivia-diario.zip"

  data_kms_key_arn      = aws_kms_key.datos.arn
  documents_bucket_name = aws_s3_bucket.documentos.bucket
  documents_bucket_arn  = aws_s3_bucket.documentos.arn
  cognito_user_pool_arn = aws_cognito_user_pool.usuarios.arn
  jobs_queue_arn        = aws_sqs_queue.trabajos.arn
  jobs_queue_url        = aws_sqs_queue.trabajos.url
  alarm_topic_arn       = aws_sns_topic.alarmas.arn

  # Límites de dev
  api_rate_limit            = 50
  api_burst_limit           = 100
  processor_max_concurrency = 4
  log_retention_days        = 7
  use_reserved_concurrency  = var.use_reserved_concurrency

  # Todos los roles del módulo llevan el límite que crea infra/bootstrap.
  permissions_boundary_arn = "arn:aws:iam::${data.aws_caller_identity.actual.account_id}:policy/nutrivia-dev-limite-permisos"
}

# ---------------------------------------------------------------- Salidas para el script de evidencias
output "API_URL" {
  value = module.diario.api_url
}

output "CLIENT_ID" {
  value = aws_cognito_user_pool_client.app.id
}

output "USER_POOL_ID" {
  value = aws_cognito_user_pool.usuarios.id
}

output "TABLA" {
  value = module.diario.tabla_diario
}

output "COLA_COMIDAS_URL" {
  value = module.diario.cola_comidas_url
}

output "DLQ_COMIDAS_URL" {
  value = module.diario.dlq_comidas_url
}

output "FN_PROCESAR" {
  value = module.diario.funciones["procesar"]
}

output "COLA_TRABAJOS_URL" {
  value = aws_sqs_queue.trabajos.url
}

output "VERSIONES" {
  value = module.diario.versiones
}

output "CODEDEPLOY" {
  value = module.diario.codedeploy
}
