using System.Net;
using System.Net.Http.Json;
using System.Text.Json;
using Amazon.SecretsManager;
using Amazon.SecretsManager.Model;
using AWS.Lambda.Powertools.Logging;
using AWS.Lambda.Powertools.Metrics;
using NutriVia.Diario.Dominio;
using NutriVia.Diario.Funciones.Comun;

namespace NutriVia.Diario.Funciones.Infraestructura;

/// <summary>
/// Lee secretos de AWS Secrets Manager con caché en memoria de 5 minutos.
///   - El valor nunca está en el código, en variables de entorno ni en el estado de Terraform:
///     la función solo conoce el ARN y tiene permiso secretsmanager:GetSecretValue sobre ESE secreto.
///   - La caché evita una llamada por invocación (latencia y costo) y respeta la rotación:
///     tras 5 minutos se relee el valor vigente.
///   - El secreto se lee en la primera invocación, no en el arranque: así no queda
///     congelado dentro de la instantánea de SnapStart.
/// </summary>
public sealed class ProveedorSecretos(IAmazonSecretsManager cliente)
{
    private static readonly TimeSpan Vigencia = TimeSpan.FromMinutes(5);
    private readonly Dictionary<string, (Dictionary<string, string> Valor, DateTimeOffset Expira)> _cache = new();

    public async Task<string> ObtenerCampoAsync(string secretoArn, string campo, CancellationToken ct)
    {
        if (!_cache.TryGetValue(secretoArn, out var entrada) || entrada.Expira < DateTimeOffset.UtcNow)
        {
            var r = await cliente.GetSecretValueAsync(new GetSecretValueRequest { SecretId = secretoArn }, ct);
            var valor = JsonSerializer.Deserialize<Dictionary<string, string>>(r.SecretString ?? "{}") ?? new();
            entrada = (valor, DateTimeOffset.UtcNow.Add(Vigencia));
            _cache[secretoArn] = entrada;
        }

        return entrada.Valor.TryGetValue(campo, out var v)
            ? v
            : throw new ErrorPermanente($"El secreto no contiene el campo '{campo}'.");
    }
}

/// <summary>
/// Catálogo con respaldo externo: primero busca en el catálogo local; si el alimento no está
/// y hay una API de nutrición configurada, la consulta usando la clave guardada en Secrets Manager.
/// Resiliencia:
///   - Tiempo máximo de 2 s por consulta externa.
///   - Cortocircuito simple: tras un fallo, no se vuelve a llamar durante 60 s.
///   - Ante cualquier fallo se degrada: el alimento queda "no reconocido" y el flujo sigue.
/// </summary>
public sealed class CatalogoConRespaldoExterno(
    ICatalogoAlimentos local, HttpClient http, ProveedorSecretos secretos, string? urlBase, string? secretoArn)
    : ICatalogoAlimentos
{
    private static DateTimeOffset _cortocircuitoHasta = DateTimeOffset.MinValue;

    public async Task<Composicion?> BuscarAsync(string alimentoId, CancellationToken ct)
    {
        var encontrado = await local.BuscarAsync(alimentoId, ct);
        if (encontrado is not null || urlBase is null || secretoArn is null) return encontrado;
        if (DateTimeOffset.UtcNow < _cortocircuitoHasta) return null;

        try
        {
            var apiKey = await secretos.ObtenerCampoAsync(secretoArn, "apiKey", ct);
            using var limite = CancellationTokenSource.CreateLinkedTokenSource(ct);
            limite.CancelAfter(TimeSpan.FromSeconds(2));

            using var solicitud = new HttpRequestMessage(HttpMethod.Get,
                $"{urlBase.TrimEnd('/')}/alimentos/{Uri.EscapeDataString(alimentoId)}");
            solicitud.Headers.Add("x-api-key", apiKey);

            using var respuesta = await http.SendAsync(solicitud, limite.Token);
            if (respuesta.StatusCode == HttpStatusCode.NotFound) return null;
            respuesta.EnsureSuccessStatusCode();
            return await respuesta.Content.ReadFromJsonAsync<Composicion>(Json.Opciones, limite.Token);
        }
        catch (Exception ex) when (ex is HttpRequestException or TaskCanceledException or JsonException
                                   && !ct.IsCancellationRequested)
        {
            _cortocircuitoHasta = DateTimeOffset.UtcNow.AddSeconds(60);
            Logger.LogWarning("API de nutrición no disponible; se usa solo el catálogo local. {error}", ex.GetType().Name);
            Metrics.AddMetric("ApiNutricionRespaldo", 1, MetricUnit.Count);
            return null;
        }
    }
}
