# NutriVía · Diario de alimentos serverless (Entrega 2)

Flujo serverless y orientado a eventos que se integra a la infraestructura de la Entrega 1
(VPC, Cognito, KMS, bucket de documentos, cola de trabajos del worker ECS, alarmas).

```
App móvil ──HTTPS──> WAF ──> API Gateway (REST, Cognito) ──> Lambda registrar ──> DynamoDB (tabla diario)
                                                                                      │ stream (INSERT COMIDA)
                                                                                      ▼
                                       cola de trabajos ECS <── EventBridge <── Lambda procesar <── SQS comidas <── EventBridge Pipe
                                       (Entrega 1)              (AlertaAdherencia)        │
                                                                                          └── DLQ (errores permanentes y agotados)
```

## Estructura

| Ruta | Contenido |
| --- | --- |
| `src/NutriVia.Diario.Dominio` | Reglas de negocio sin dependencias de AWS (validación, estimación, adherencia, idempotencia) |
| `src/NutriVia.Diario.Funciones` | Handlers Lambda (.NET 10) e infraestructura (DynamoDB, EventBridge, SQS, Secrets Manager) |
| `tests/NutriVia.Diario.Pruebas` | Pruebas unitarias xUnit |
| `infra/modules/serverless-diario` | Módulo Terraform: tabla, colas, pipe, bus, funciones, API, WAF, IAM, alarmas |
| `infra/environments/dev/diario.tf` | Composición en el ambiente dev de la Entrega 1 (ruta A) |
| `infra/environments/evidencia/main.tf` | Ambiente independiente con los prerrequisitos mínimos (ruta B, sin la Entrega 1 desplegada) |
| `evidencias/ejecutar-evidencias.sh` | Protocolo de evidencia funcional (casos E01 a E11) |
| `build.sh` | Restaura, prueba, publica (linux-arm64) y empaqueta `artefactos/nutrivia-diario.zip` |
| `PROMPT_IA.md` | Prompt para que un agente de IA compile, despliegue y recoja las evidencias |

## Requisitos

- .NET SDK 10.0, Terraform >= 1.10, AWS CLI v2, `jq`, `uuidgen`.
- El repositorio `nutrivia-infra` de la Entrega 1 con sus módulos aplicados en dev.

## Integración con el repositorio de la Entrega 1

1. Copiar `infra/modules/serverless-diario` a `modules/` y `infra/environments/dev/diario.tf` a `environments/dev/`.
2. Verificar que los módulos de la Entrega 1 exponen estas salidas (agregarlas si faltan):
   - `security.data_kms_key_arn`
   - `storage.documents_bucket_name`, `storage.documents_bucket_arn`, `storage.jobs_queue_arn`, `storage.jobs_queue_url`
   - `identity.user_pool_arn`
   - `compute.api_task_role_name`
   - `network.vpc_id`, `network.app_route_table_ids`
   - `observability.alarm_topic_arn`
3. La llave KMS de datos debe permitir `kms:Decrypt`/`kms:GenerateDataKey` a los roles nuevos
   (si su política delega en IAM con `arn:aws:iam::<cuenta>:root`, no hay que cambiar nada).
4. Si la cola de trabajos usa una llave KMS propia, su política debe permitir a `events.amazonaws.com`
   `kms:GenerateDataKey` y `kms:Decrypt` (EventBridge escribe en ella).
5. Si la cuenta ya tiene configurado el rol de logs de API Gateway, usar `manage_apigw_account_role = false`.

## Compilar, desplegar y probar

```bash
./build.sh                                   # pruebas + artefactos/nutrivia-diario.zip
cp artefactos/nutrivia-diario.zip ../nutrivia-infra/artefactos/
cd ../nutrivia-infra/environments/dev
terraform init && terraform plan -out=tfplan  # revisar el plan en el PR
terraform apply tfplan                       # en el pipeline, no a mano
terraform output                             # API_URL, nombres de funciones y colas
```

Evidencias (dev, con un usuario de prueba del grupo `paciente` y datos sintéticos):

```bash
export API_URL=... CLIENT_ID=... USUARIO_PRUEBA=... TABLA=... COLA_COMIDAS_URL=... DLQ_COMIDAS_URL=... FN_PROCESAR=...
./evidencias/ejecutar-evidencias.sh
```

## Advertencias

- El código se redactó sin compilador disponible en el entorno de autoría: ejecute `./build.sh`
  y corrija los detalles de API que cambien entre versiones de paquetes (los paquetes fijan la versión
  MAYOR: AWS SDK v4, Powertools v3, Amazon.Lambda.* 2.x).
- La dimensión de las métricas de Powertools para .NET se documenta como `Service`; verifíquela en la primera
  salida EMF y ajuste `observabilidad.tf` si su versión usa `service`.
- En cuentas nuevas con cuota de concurrencia de Lambda menor que 1.000, use `use_reserved_concurrency = false`.
- `CLIENT_ID` con `USER_PASSWORD_AUTH` solo debe habilitarse en dev para las pruebas.
- El catálogo de alimentos es de demostración (valores aproximados).
