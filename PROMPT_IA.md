# Prompt para ejecutar el desarrollo con un agente de IA

Copie el bloque siguiente en un agente de programación con acceso a terminal (por ejemplo,
Claude Code) abierto en la carpeta que contiene `nutrivia-serverless/` y `nutrivia-infra/`.

---

Eres un ingeniero de plataforma senior. Trabajas sobre dos carpetas:
`nutrivia-infra/` (Terraform de la infraestructura base: VPC, ECS, RDS, Cognito, KMS, S3, SQS) y
`nutrivia-serverless/` (funciones Lambda en .NET 10 y el módulo Terraform `serverless-diario`).
Lee primero `nutrivia-serverless/README.md` y el código completo antes de cambiar nada.

## Objetivo
Dejar funcionando en el ambiente **dev** (región us-east-1) el flujo serverless del diario de alimentos
y recoger la evidencia funcional de los casos E01 a E11.

## Pasos
1. Compila y prueba: ejecuta `./build.sh` en `nutrivia-serverless`. Si hay errores de compilación por
   diferencias de API entre versiones de paquetes (AWS SDK v4, Powertools v3, Amazon.Lambda.*),
   corrígelos con el cambio MÍNIMO. No cambies el diseño: se conservan la transacción
   idempotencia+comida, la condición `estado = PENDIENTE`, ReportBatchItemFailures, la clasificación
   de errores transitorios/permanentes y la compensación de la alerta. Todas las pruebas deben pasar.
   Si alguna prueba falla por un error del código (no de la prueba), corrige el código.
2. Integra el módulo: copia `infra/modules/serverless-diario` a `nutrivia-infra/modules/` y
   `infra/environments/dev/diario.tf` a `nutrivia-infra/environments/dev/`. Agrega a los módulos de la
   infraestructura base las salidas que falten (lista en el README, sección "Integración") sin modificar recursos existentes.
3. Ejecuta `terraform fmt -recursive`, `terraform validate` y `terraform plan -out=tfplan` en
   `environments/dev`. Muéstrame el resumen del plan y DETENTE: no apliques sin mi aprobación explícita.
   Señala cualquier recurso que se vaya a destruir o reemplazar.
4. Tras mi aprobación, `terraform apply tfplan`.
5. Crea en Cognito (dev) un usuario de prueba del grupo `paciente` con `custom:clinica_id = clinica-demo`
   y datos sintéticos. Pídeme que escriba yo la contraseña; nunca la guardes en archivos ni la muestres.
6. Exporta las variables que pide `evidencias/ejecutar-evidencias.sh` a partir de `terraform output`
   y ejecútalo. Guarda las salidas en `evidencias/salida/`.
7. Verifica cada caso contra el resultado esperado de esta tabla e infórmame cuáles pasaron y cuáles no,
   con la causa de los que fallen:
   E01 401 · E02 400 · E03 201 · E04 201 con `Idempotent-Replayed: true` y el mismo comidaId ·
   E05 422 · E06 estado PROCESADA con kcal calculadas · E07 PUT a S3 = 200 · E08 log
   "Alerta de adherencia publicada" · E09 mensaje en la DLQ con clasificacion PERMANENTE ·
   E10 kcal del día sin cambio tras reenviar el evento · E11 aparecen respuestas 429.
8. Abre en la consola de CloudWatch el tablero `nutrivia-dev-diario`, una traza de X-Ray de una
   petición POST y la consulta guardada `rastrear-una-comida`; dime qué capturas tomar para el documento.

## Restricciones
- No uses credenciales de larga duración ni pongas secretos en el código, en variables de Terraform ni en logs.
- No relajes políticas IAM, límites de throttling ni reglas de WAF para que algo "funcione"; si algo
  falla por permisos, muéstrame el permiso exacto que falta y por qué.
- Solo ambiente dev y solo datos sintéticos.
- Al terminar, resume los cambios hechos al código (archivo y motivo) para documentarlos en la sección
  "Ajustes arquitectónicos".
