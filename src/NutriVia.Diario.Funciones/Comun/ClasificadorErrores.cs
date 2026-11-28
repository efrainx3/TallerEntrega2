using System.Net;
using System.Text.Json;
using Amazon.DynamoDBv2.Model;
using Amazon.Runtime;
using NutriVia.Diario.Dominio;

namespace NutriVia.Diario.Funciones.Comun;

/// <summary>
/// Decide si un error merece reintento.
///   Transitorio -> el mensaje vuelve a la cola (reintento con la visibilidad de SQS).
///   Permanente  -> el mensaje va directo a la DLQ con su motivo y se confirma.
/// Un error desconocido se trata como transitorio: el límite maxReceiveCount (5)
/// de la cola garantiza que tampoco se reintente para siempre.
/// </summary>
public static class ClasificadorErrores
{
    private static readonly HashSet<string> CodigosTransitorios = new(StringComparer.Ordinal)
    {
        "ThrottlingException", "ThrottlingError", "ProvisionedThroughputExceededException",
        "RequestLimitExceeded", "TransactionConflict", "TransactionInProgressException",
        "InternalServerError", "ServiceUnavailable",
    };

    public static bool EsTransitorio(Exception ex) => ex switch
    {
        ErrorPermanente => false,
        JsonException => false,
        ArgumentException => false,

        // Transacción cancelada: transitoria solo si alguna razón es de capacidad o conflicto.
        TransactionCanceledException tce =>
            tce.CancellationReasons?.Any(r => r.Code is not null && CodigosTransitorios.Contains(r.Code)) ?? true,

        ProvisionedThroughputExceededException => true,
        RequestLimitExceededException => true,
        InternalServerErrorException => true,
        AmazonServiceException ase =>
            (int)ase.StatusCode >= 500
            || ase.StatusCode == HttpStatusCode.TooManyRequests
            || (ase.ErrorCode is not null && CodigosTransitorios.Contains(ase.ErrorCode)),

        HttpRequestException or TimeoutException or TaskCanceledException => true,
        _ => true,
    };
}
