using System.Text.Json;
using Amazon.Lambda.APIGatewayEvents;

namespace NutriVia.Diario.Funciones.Comun;

/// <summary>Usuario autenticado según los claims que API Gateway ya validó contra Cognito.</summary>
public sealed record UsuarioAutenticado(string PacienteId, string? ClinicaId, IReadOnlySet<string> Grupos)
{
    public bool EsPaciente => Grupos.Contains("paciente");

    /// <summary>
    /// El autorizador Cognito de API Gateway ya verificó firma, emisor, audiencia y
    /// expiración del token antes de invocar la función. Aquí solo se leen los claims.
    /// Si faltan (p. ej. una invocación directa sin pasar por API Gateway) se devuelve null.
    /// </summary>
    public static UsuarioAutenticado? Desde(APIGatewayProxyRequest request)
    {
        var claims = request.RequestContext?.Authorizer?.Claims;
        if (claims is null || !claims.TryGetValue("sub", out var sub) || string.IsNullOrWhiteSpace(sub))
            return null;

        claims.TryGetValue("custom:clinica_id", out var clinica);
        claims.TryGetValue("cognito:groups", out var grupos);
        return new UsuarioAutenticado(sub, string.IsNullOrWhiteSpace(clinica) ? null : clinica, ParsearGrupos(grupos));
    }

    /// <summary>API Gateway entrega los grupos como "paciente" o "[paciente, cuidador]".</summary>
    public static IReadOnlySet<string> ParsearGrupos(string? valor) =>
        string.IsNullOrWhiteSpace(valor)
            ? new HashSet<string>()
            : valor.Trim('[', ']')
                   .Split([',', ' '], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
                   .ToHashSet(StringComparer.Ordinal);
}

/// <summary>Respuestas HTTP uniformes. Los errores siguen RFC 9457 (application/problem+json).</summary>
public static class Http
{
    private static Dictionary<string, string> CabecerasBase(string tipo) => new()
    {
        ["Content-Type"] = tipo,
        // Datos de salud: ningún intermediario ni navegador debe guardarlos en caché.
        ["Cache-Control"] = "no-store",
        ["X-Content-Type-Options"] = "nosniff",
    };

    public static APIGatewayProxyResponse Json(int estado, object cuerpo, IDictionary<string, string>? extra = null)
    {
        var cabeceras = CabecerasBase("application/json");
        if (extra is not null)
            foreach (var (k, v) in extra) cabeceras[k] = v;

        return new APIGatewayProxyResponse
        {
            StatusCode = estado,
            Headers = cabeceras,
            Body = JsonSerializer.Serialize(cuerpo, Comun.Json.Opciones),
        };
    }

    public static APIGatewayProxyResponse Problema(int estado, string titulo, IReadOnlyList<string>? errores = null) =>
        new()
        {
            StatusCode = estado,
            Headers = CabecerasBase("application/problem+json"),
            Body = JsonSerializer.Serialize(new { title = titulo, status = estado, errors = errores ?? [] }, Comun.Json.Opciones),
        };

    /// <summary>Busca una cabecera sin distinguir mayúsculas (HTTP/2 las envía en minúscula).</summary>
    public static string? Cabecera(APIGatewayProxyRequest request, string nombre)
    {
        if (request.Headers is null) return null;
        foreach (var (k, v) in request.Headers)
            if (string.Equals(k, nombre, StringComparison.OrdinalIgnoreCase))
                return v;
        return null;
    }
}
