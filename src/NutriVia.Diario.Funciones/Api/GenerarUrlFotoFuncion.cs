using System.Text.Json;
using Amazon.Lambda.APIGatewayEvents;
using Amazon.Lambda.Core;
using Amazon.S3;
using Amazon.S3.Model;
using AWS.Lambda.Powertools.Logging;
using AWS.Lambda.Powertools.Metrics;
using Metrics = AWS.Lambda.Powertools.Metrics.Metrics;
using NutriVia.Diario.Funciones.Comun;

namespace NutriVia.Diario.Funciones.Api;

/// <summary>
/// POST /v1/comidas/fotos — entrega una URL prefirmada para subir la foto de la comida
/// DIRECTAMENTE al bucket de documentos de la infraestructura base (cifrado con KMS).
///
/// Por qué así: la imagen no pasa por API Gateway ni por Lambda (límites de 10 MB y 6 MB
/// de carga útil, y costo por GB-s). La URL:
///   - solo sirve para PUT, sobre UNA clave bajo pacientes/{sub}/comidas/,
///   - exige el Content-Type declarado,
///   - caduca en 5 minutos.
/// La subida usa los permisos del rol de ESTA función, por eso su política IAM solo
/// permite s3:PutObject en ese prefijo.
/// </summary>
public sealed class GenerarUrlFotoFuncion
{
    private static readonly Dictionary<string, string> TiposPermitidos = new(StringComparer.OrdinalIgnoreCase)
    {
        ["image/jpeg"] = "jpg",
        ["image/png"] = "png",
    };

    private sealed record SolicitudFoto(string? ContentType);

    private readonly IAmazonS3 _s3;
    private readonly string _bucket;
    private readonly Func<DateTimeOffset> _reloj;

    public GenerarUrlFotoFuncion() : this(ClientesAws.S3, Configuracion.BucketDocumentos, () => DateTimeOffset.UtcNow) { }

    public GenerarUrlFotoFuncion(IAmazonS3 s3, string bucket, Func<DateTimeOffset> reloj)
    {
        _s3 = s3;
        _bucket = bucket;
        _reloj = reloj;
    }

    [Logging(LogEvent = false, CorrelationIdPath = CorrelationIdPaths.ApiGatewayRest)]
    [Metrics(CaptureColdStart = true)]
    public async Task<APIGatewayProxyResponse> ManejarAsync(APIGatewayProxyRequest request, ILambdaContext context)
    {
        // Versión publicada que atiende la invocación: durante un canary permite comparar
        // en Logs Insights la versión nueva con la vigente.
        Logger.AppendKey("versionFuncion", context.FunctionVersion ?? "local");
        var usuario = UsuarioAutenticado.Desde(request);
        if (usuario is null) return Http.Problema(401, "Identidad no disponible.");
        if (!usuario.EsPaciente) return Http.Problema(403, "Solo un paciente puede subir fotos de comidas.");
        Logger.AppendKey("pacienteId", usuario.PacienteId);

        SolicitudFoto? solicitud;
        try { solicitud = JsonSerializer.Deserialize<SolicitudFoto>(request.Body ?? "{}", Json.Opciones); }
        catch (JsonException) { return Http.Problema(400, "El cuerpo no es un JSON válido."); }

        if (solicitud?.ContentType is null || !TiposPermitidos.TryGetValue(solicitud.ContentType, out var extension))
            return Http.Problema(400, "contentType debe ser image/jpeg o image/png.");

        var ahora = _reloj();
        var expira = ahora.AddMinutes(5);
        var clave = $"pacientes/{usuario.PacienteId}/comidas/{Guid.NewGuid()}.{extension}";

        var url = await _s3.GetPreSignedURLAsync(new GetPreSignedUrlRequest
        {
            BucketName = _bucket,
            Key = clave,
            Verb = HttpVerb.PUT,
            Expires = expira.UtcDateTime,
            ContentType = solicitud.ContentType,
        });

        Metrics.AddMetric("UrlsFotoEmitidas", 1, MetricUnit.Count);
        return Http.Json(201, new
        {
            fotoKey = clave,
            urlSubida = url,
            metodo = "PUT",
            cabeceras = new Dictionary<string, string> { ["Content-Type"] = solicitud.ContentType },
            expiraEn = expira,
        });
    }
}
