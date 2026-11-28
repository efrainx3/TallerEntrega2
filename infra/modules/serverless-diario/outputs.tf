output "api_url" {
  description = "URL base de la API del diario (etapa del ambiente)"
  value       = aws_api_gateway_stage.diario.invoke_url
}

output "tabla_diario" {
  description = "Nombre de la tabla DynamoDB (la API clínica ECS la consulta)"
  value       = aws_dynamodb_table.diario.name
}

output "tabla_diario_arn" {
  value = aws_dynamodb_table.diario.arn
}

output "cola_comidas_url" {
  value = aws_sqs_queue.comidas.url
}

output "dlq_comidas_url" {
  value = aws_sqs_queue.comidas_dlq.url
}

output "bus_eventos" {
  value = aws_cloudwatch_event_bus.eventos.name
}

output "funciones" {
  description = "Nombres de las funciones Lambda"
  value       = { for k, f in aws_lambda_function.fn : k => f.function_name }
}
