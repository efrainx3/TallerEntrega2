# ------------------------------------------------------------------------------
# Archivo que se AGREGA a environments/dev del repositorio nutrivia-infra (infraestructura base).
# La integración es real: el módulo serverless recibe las salidas de los módulos
# network, security, storage, identity, compute y observability ya desplegados.
# Para prod se copia a environments/prod con los valores de la tabla de la sección 6.
# ------------------------------------------------------------------------------

variable "diario_lambda_package" {
  description = "Paquete .zip de las funciones (lo genera build.sh en el pipeline)"
  type        = string
  default     = "../../artefactos/nutrivia-diario.zip"
}

module "diario" {
  source = "../../modules/serverless-diario"

  name                = "nutrivia-${var.environment}"
  environment         = var.environment
  lambda_package_path = var.diario_lambda_package

  # Recursos existentes de la infraestructura base
  data_kms_key_arn      = module.security.data_kms_key_arn
  documents_bucket_name = module.storage.documents_bucket_name
  documents_bucket_arn  = module.storage.documents_bucket_arn
  cognito_user_pool_arn = module.identity.user_pool_arn
  jobs_queue_arn        = module.storage.jobs_queue_arn
  jobs_queue_url        = module.storage.jobs_queue_url
  alarm_topic_arn       = module.observability.alarm_topic_arn

  # Valores de dev: límites bajos para controlar costo; prod usa los valores por defecto.
  api_rate_limit            = 50
  api_burst_limit           = 100
  processor_max_concurrency = 4
  log_retention_days        = 14
}

# Integración inversa: la API clínica (ECS Fargate, subred privada) lee el diario
# para que nutricionistas y médicos vean las comidas de SUS pacientes.
resource "aws_iam_role_policy" "api_ecs_lee_diario" {
  name = "leer-diario-serverless"
  role = module.compute.api_task_role_name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "LeerDiario"
        Effect   = "Allow"
        Action   = ["dynamodb:Query", "dynamodb:GetItem"]
        Resource = module.diario.tabla_diario_arn
      },
      {
        # La API clínica escribe la meta diaria (registro META) cuando cambia el plan.
        Sid      = "EscribirMetaDiaria"
        Effect   = "Allow"
        Action   = ["dynamodb:PutItem"]
        Resource = module.diario.tabla_diario_arn
        Condition = {
          "ForAllValues:StringEquals" = { "dynamodb:Attributes" = ["pk", "sk", "tipoRegistro", "kcalDiaria", "toleranciaPorcentaje", "actualizadaEn"] }
        }
      },
      {
        Sid      = "LlaveDeDatos"
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:GenerateDataKey"]
        Resource = module.security.data_kms_key_arn
      },
    ]
  })
}

# Endpoint de tipo Gateway para DynamoDB (sin costo): el tráfico de ECS a la tabla
# no pasa por las NAT Gateway ni sale a internet.
resource "aws_vpc_endpoint" "dynamodb" {
  vpc_id            = module.network.vpc_id
  service_name      = "com.amazonaws.${var.region}.dynamodb"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = module.network.app_route_table_ids
  tags              = { Name = "nutrivia-${var.environment}-dynamodb" }
}

output "diario_api_url" {
  value = module.diario.api_url
}

output "diario_funciones" {
  value = module.diario.funciones
}
