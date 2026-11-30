using System.Globalization;
using Amazon.Lambda.APIGatewayEvents;
using Amazon.Lambda.Core;
using AWS.Lambda.Powertools.Logging;
using AWS.Lambda.Powertools.Metrics;
using NutriVia.Diario.Dominio;
using NutriVia.Diario.Funciones.Comun;
using NutriVia.Diario.Funciones.Infraestructura;

namespace NutriVia.Diario.Funciones.Api;

/// <summary>
/// GET /v1/comidas?fecha=yyyy-MM-dd — comidas y resumen nutricional de un día del propio paciente.
/// Los profesionales NO usan este endpoint: consultan el diario desde la API clínica (ECS)
/// de la infraestructura base, que verifica la asignación profesional–paciente en PostgreSQL.
/// </summary>
public sealed class ConsultarComidasFuncion
{
    private static readonly TimeSpan HistoriaMaxima = TimeSpan.FromDays(90);
    private readonly RepositorioDiario _repositorio;
    private readonly Func<DateTimeOffset> _reloj;

    public ConsultarComidasFuncion()
        : this(new RepositorioDiario(ClientesAws.DynamoDb, Configuracion.TablaDiario), () => DateTimeOffset.UtcNow) { }

    public ConsultarComidasFuncion(RepositorioDiario repositorio, Func<DateTimeOffset> reloj)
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
        using var cts = new CancellationTokenSource(context.RemainingTime - TimeSpan.FromMilliseconds(500));

        var usuario = UsuarioAutenticado.Desde(request);
        if (usuario is null) return Http.Problema(401, "Identidad no disponible.");
        if (!usuario.EsPaciente) return Http.Problema(403, "Solo el paciente puede consultar su diario por esta vía.");
        Logger.AppendKey("pacienteId", usuario.PacienteId);

        var hoy = HoraColombia.FechaLocal(_reloj());
        string? fecha = null;
        request.QueryStringParameters?.TryGetValue("fecha", out fecha);
        // Nueva: acepta también fechas compactas (yyyyMMdd) que envían clientes antiguos.
        if (fecha is not null)
            fecha = DateOnly.ParseExact(fecha, "yyyyMMdd", CultureInfo.InvariantCulture)
                            .ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
        fecha ??= hoy;

        if (!DateOnly.TryParseExact(fecha, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out var dia)
            || dia > DateOnly.Parse(hoy, CultureInfo.InvariantCulture)
            || dia < DateOnly.Parse(hoy, CultureInfo.InvariantCulture).AddDays(-(int)HistoriaMaxima.TotalDays))
            return Http.Problema(400, "fecha debe tener formato yyyy-MM-dd y estar dentro de los últimos 90 días.");

        var (comidas, resumen) = await _repositorio.ConsultarDiaAsync(usuario.PacienteId, fecha, cts.Token);
        Metrics.AddMetric("ConsultasDiario", 1, MetricUnit.Count);

        return Http.Json(200, new
        {
            fecha,
            comidas = comidas.Select(c => new
            {
                c.ComidaId, c.TipoComida, c.ConsumidaEn, c.Items, c.FotoKey, c.Notas,
                estado = c.Estado == EstadoComida.Procesada ? "PROCESADA" : "PENDIENTE",
                c.Kcal, c.ProteinaG, c.CarbohidratosG, c.GrasaG,
            }),
            resumen,
        });
    }
}
