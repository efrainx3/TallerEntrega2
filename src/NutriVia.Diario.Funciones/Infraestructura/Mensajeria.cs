using System.Text.Json;
using Amazon.EventBridge;
using Amazon.EventBridge.Model;
using Amazon.SQS;
using Amazon.SQS.Model;
using NutriVia.Diario.Dominio;
using NutriVia.Diario.Funciones.Comun;

namespace NutriVia.Diario.Funciones.Infraestructura;

/// <summary>
/// Publica eventos de integración en el bus personalizado de EventBridge.
/// Una regla del bus los entrega a la cola de trabajos EXISTENTE de la infraestructura base,
/// donde el worker de ECS envía la notificación al nutricionista.
/// </summary>
public sealed class PublicadorEventos(IAmazonEventBridge eventBridge, string bus)
{
    public const string Fuente = "nutrivia.diario";

    public async Task PublicarAlertaAsync(EventoAlertaAdherencia alerta, CancellationToken ct)
    {
        var respuesta = await eventBridge.PutEventsAsync(new PutEventsRequest
        {
            Entries =
            [
                new PutEventsRequestEntry
                {
                    EventBusName = bus,
                    Source = Fuente,
                    DetailType = "AlertaAdherencia",
                    Detail = JsonSerializer.Serialize(alerta, Json.Opciones),
                },
            ],
        }, ct);

        // PutEvents puede responder 200 con entradas fallidas: hay que revisarlas explícitamente.
        if ((respuesta.FailedEntryCount ?? 0) > 0)
        {
            var codigo = respuesta.Entries?.FirstOrDefault()?.ErrorCode ?? "desconocido";
            throw new InvalidOperationException($"EventBridge rechazó la alerta ({codigo}).");
        }
    }
}

/// <summary>Envía a la DLQ los mensajes con error permanente, con el motivo como atributo.</summary>
public sealed class EnviadorDlq(IAmazonSQS sqs, string colaDlqUrl)
{
    public Task EnviarAsync(string cuerpo, string messageIdOriginal, string motivo, CancellationToken ct) =>
        sqs.SendMessageAsync(new SendMessageRequest
        {
            QueueUrl = colaDlqUrl,
            MessageBody = cuerpo,
            MessageAttributes = new Dictionary<string, MessageAttributeValue>
            {
                ["motivo"] = new() { DataType = "String", StringValue = motivo.Length > 250 ? motivo[..250] : motivo },
                ["messageIdOriginal"] = new() { DataType = "String", StringValue = messageIdOriginal },
                ["clasificacion"] = new() { DataType = "String", StringValue = "PERMANENTE" },
            },
        }, ct);
}
