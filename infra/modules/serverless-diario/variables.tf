# Módulo serverless-diario: flujo serverless y orientado a eventos del diario de alimentos.
# Se integra a la infraestructura de la infraestructura base recibiendo, por variables, los
# recursos que ya existen allí (llave KMS de datos, bucket de documentos, Cognito,
# cola de trabajos del worker ECS y tema SNS de alarmas).

variable "name" {
  description = "Prefijo de nombres, p. ej. nutrivia-dev"
  type        = string
}

variable "environment" {
  description = "Ambiente: dev o prod"
  type        = string

  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "environment debe ser dev o prod."
  }
}

variable "lambda_package_path" {
  description = "Ruta del .zip publicado por build.sh (dotnet publish linux-arm64)"
  type        = string
}

# ---------------------------------------------------------------- Integración con la infraestructura base

variable "data_kms_key_arn" {
  description = "Llave KMS de datos (módulo security de la infraestructura base)"
  type        = string
}

variable "documents_bucket_name" {
  description = "Bucket de documentos (módulo storage de la infraestructura base)"
  type        = string
}

variable "documents_bucket_arn" {
  description = "ARN del bucket de documentos"
  type        = string
}

variable "cognito_user_pool_arn" {
  description = "User pool de Cognito (módulo identity de la infraestructura base)"
  type        = string
}

variable "jobs_queue_arn" {
  description = "Cola SQS de trabajos que consume el worker ECS (infraestructura base)"
  type        = string
}

variable "jobs_queue_url" {
  description = "URL de la cola de trabajos"
  type        = string
}

variable "alarm_topic_arn" {
  description = "Tema SNS al que llegan las alarmas (módulo observability de la infraestructura base)"
  type        = string
}

# ---------------------------------------------------------------- Escalabilidad y protección

variable "api_rate_limit" {
  description = "Límite sostenido de la etapa de API Gateway (peticiones por segundo, todas las rutas)"
  type        = number
  default     = 300
}

variable "api_burst_limit" {
  description = "Ráfaga máxima de la etapa de API Gateway"
  type        = number
  default     = 600
}

variable "photo_rate_limit" {
  description = "Límite específico de POST /v1/comidas/fotos (peticiones por segundo)"
  type        = number
  default     = 20
}

variable "waf_ip_limit_5min" {
  description = "Peticiones máximas por IP en 5 minutos (tolerante a NAT de operadores móviles)"
  type        = number
  default     = 3000
}

variable "waf_token_limit_5min" {
  description = "Peticiones máximas por token de sesión (cabecera Authorization) en 5 minutos"
  type        = number
  default     = 300
}

variable "processor_max_concurrency" {
  description = "Concurrencia máxima del consumidor SQS (protege DynamoDB y servicios aguas abajo)"
  type        = number
  default     = 10

  validation {
    condition     = var.processor_max_concurrency >= 2 && var.processor_max_concurrency <= 1000
    error_message = "La concurrencia máxima de un event source mapping SQS va de 2 a 1000."
  }
}

variable "use_reserved_concurrency" {
  description = "Reserva concurrencia por función. false en cuentas nuevas cuya cuota de concurrencia de Lambda es menor que 1.000"
  type        = bool
  default     = true
}

variable "enable_snapstart" {
  description = "Activa Lambda SnapStart en versiones publicadas (reduce el arranque en frío de .NET)"
  type        = bool
  default     = true
}

variable "manage_apigw_account_role" {
  description = "Crea el rol de cuenta que API Gateway necesita para escribir logs (uno por región). false si ya existe."
  type        = bool
  default     = true
}

variable "log_retention_days" {
  description = "Retención de logs en CloudWatch"
  type        = number
  default     = 30
}

# ---------------------------------------------------------------- Secretos (opcional)

variable "nutrition_api_url" {
  description = "URL base de una API externa de composición de alimentos (vacío = solo catálogo local)"
  type        = string
  default     = ""
}

variable "nutrition_api_secret_arn" {
  description = "ARN del secreto con {\"apiKey\": \"...\"}. El VALOR se carga fuera de Terraform."
  type        = string
  default     = ""
}

# ---------------------------------------------------------------- Despliegue

variable "deployment_config" {
  description = "Configuración de CodeDeploy para mover el tráfico del alias (canary por defecto)"
  type        = string
  default     = "CodeDeployDefault.LambdaCanary10Percent5Minutes"

  validation {
    condition     = can(regex("^CodeDeployDefault[.]Lambda(Canary|Linear|AllAtOnce)", var.deployment_config))
    error_message = "Debe ser una configuración de CodeDeploy para Lambda (Canary, Linear o AllAtOnce)."
  }
}

variable "permissions_boundary_arn" {
  description = "Límite de permisos que llevan todos los roles del módulo. El rol del pipeline solo puede crear roles con este límite."
  type        = string
  default     = null
}
