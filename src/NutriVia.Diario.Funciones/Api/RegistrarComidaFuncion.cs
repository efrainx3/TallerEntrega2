using System.Text.Json;
using Amazon.Lambda.APIGatewayEvents;
using Amazon.Lambda.Core;
using AWS.Lambda.Powertools.Logging;
using AWS.Lambda.Powertools.Metrics;
using NutriVia.Diario.Dominio;
using NutriVia.Diario.Funciones.Comun;
using NutriVia.Diario.Funciones.Infraestructura;

namespace NutriVia.Diario.Funciones.Api;

/// <summary>
/// POST /v1/comidas — registra una comida del paciente autenticado.
///
/// Trigger: invocación SÍNCRONA desde API Gateway (integración proxy).
/// La función solo valida y persiste; el trabajo pesado (estimación nutricional,
/// adherencia, alertas) ocurre de forma ASÍNCRONA a partir del evento que genera
/// el stream de DynamoDB. Así la respuesta al móvil no depende de servicios lentos.
///
/// Respuestas:
///   201 Created          comida registrada (o reintento idempotente: cabecera Idempotent-Replayed)
///   400 Bad Request      cuerpo inválido o Idempotency-Key ausente
///   401 / 403            sin identidad válida o rol distinto de "paciente"
///   422 Unprocessable    Idempotency-Key reutilizada con un contenido distinto
/// </summary>
public sealed class RegistrarComidaFuncion
{
    private readonly RepositorioDiario _repositorio;
    private readonly Func<DateTimeOffset> _reloj;

    // Constructor que usa Lambda: dependencias reales, creadas una vez por entorno de ejecución.
    public RegistrarComidaFuncion()
        : this(new RepositorioDiario(ClientesAws.DynamoDb, Configuracion.TablaDiario), () => DateTimeOffset.UtcNow) { }

    // Constructor para pruebas: permite inyectar repositorio y reloj.
    public RegistrarComidaFuncion(RepositorioDiario repositorio, Func<DateTimeOffset> reloj)
    {
        _repositorio = repositorio;
        _reloj = reloj;
    }

    [Logging(LogEvent = false, CorrelationIdPath = CorrelationIdPaths.ApiGatewayRest)]
    [Metrics(CaptureColdStart = true)]
    public async Task<APIGatewayProxyResponse> ManejarAsync(APIGatewayProxyRequest request, ILambdaContext context)
    {
        // Versión publicada que atiende la invocación: durante un canary permite comparar
        // en Logs Insights la versión nueva con la vigente.
        Logger.AppendKey("versionFuncion", context.FunctionVersion ?? "local");
        // Margen de 500 ms antes del timeout para responder con un error controlado.
        using var cts = new CancellationTokenSource(context.RemainingTime - TimeSpan.FromMilliseconds(500));

        // 1) Identidad: la da el autorizador Cognito; el paciente sale del token, no del cuerpo.
        var usuario = UsuarioAutenticado.Desde(request);
        if (usuario is null)
            return Http.Problema(401, "Identidad no disponible.");
        if (!usuario.EsPaciente || usuario.ClinicaId is null)
            return Http.Problema(403, "Solo un paciente vinculado a una clínica puede registrar comidas.");

        // Datos de salud: en los logs solo identificadores seudónimos, nunca alimentos ni notas.
        Logger.AppendKey("pacienteId", usuario.PacienteId);

        // 2) Idempotencia: el cliente genera una clave por intento lógico y la repite en los reintentos.
        var clave = Http.Cabecera(request, "Idempotency-Key");
        if (!HuellaIdempotencia.ClaveValida(clave))
            return Http.Problema(400, "La cabecera Idempotency-Key es obligatoria (16 a 64 caracteres alfanuméricos o guiones).");

        // 3) Deserialización y validación de negocio (errores permanentes => 400, sin reintento).
        SolicitudRegistroComida? solicitud;
        try
        {
            solicitud = JsonSerializer.Deserialize<SolicitudRegistroComida>(request.Body ?? "", Json.Opciones);
        }
        catch (JsonException)
        {
            Metrics.AddMetric("ValidacionFallida", 1, MetricUnit.Count);
            return Http.Problema(400, "El cuerpo no es un JSON válido.");
        }

        var ahora = _reloj();
        var errores = ValidadorComida.Validar(solicitud, usuario.PacienteId, ahora);
        if (errores.Count > 0)
        {
            Metrics.AddMetric("ValidacionFallida", 1, MetricUnit.Count);
            return Http.Problema(400, "La solicitud no es válida.", errores);
        }

        // 4) Persistencia atómica (comida + registro de idempotencia).
        //    UUID v7: ordenable por tiempo. Se genera POR INVOCACIÓN, nunca en el arranque,
        //    para que SnapStart no reutilice valores entre entornos restaurados.
        var comidaId = Guid.CreateVersion7(ahora).ToString();
        var huella = HuellaIdempotencia.Calcular(solicitud!);
        var resultado = await _repositorio.RegistrarAsync(solicitud!, comidaId, usuario, clave!, huella, ahora, cts.Token);

        switch (resultado)
        {
            case ResultadoRegistro.Creada creada:
                Logger.AppendKey("comidaId", creada.ComidaId);
                Logger.LogInformation("Comida registrada");
                Metrics.AddMetric("ComidasRegistradas", 1, MetricUnit.Count);
                return Respuesta201(creada.ComidaId, repetida: false);

            case ResultadoRegistro.Repetida repetida:
                Logger.AppendKey("comidaId", repetida.ComidaId);
                Logger.LogInformation("Reintento idempotente: se devuelve el registro original");
                Metrics.AddMetric("RegistrosIdempotentesRepetidos", 1, MetricUnit.Count);
                return Respuesta201(repetida.ComidaId, repetida: true);

            default:
                Logger.LogWarning("Idempotency-Key reutilizada con contenido distinto");
                return Http.Problema(422, "La Idempotency-Key ya se usó con un contenido diferente.");
        }
    }

    private static APIGatewayProxyResponse Respuesta201(string comidaId, bool repetida)
    {
        var cabeceras = new Dictionary<string, string> { ["Location"] = $"/v1/comidas/{comidaId}" };
        if (repetida) cabeceras["Idempotent-Replayed"] = "true";
        return Http.Json(201, new { comidaId, estado = "PENDIENTE" }, cabeceras);
    }
}
