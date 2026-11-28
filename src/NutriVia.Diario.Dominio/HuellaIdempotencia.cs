using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace NutriVia.Diario.Dominio;

/// <summary>
/// Soporte de idempotencia del lado de la API.
/// El cliente envía la cabecera Idempotency-Key (un UUID por intento lógico de registro).
/// Guardamos la clave junto con una huella SHA-256 del contenido:
///   - misma clave + misma huella  => es un reintento: se devuelve la respuesta original.
///   - misma clave + otra huella   => uso indebido de la clave: 422.
/// </summary>
public static partial class HuellaIdempotencia
{
    [GeneratedRegex("^[A-Za-z0-9-]{16,64}$")]
    private static partial Regex PatronClave();

    private static readonly JsonSerializerOptions OpcionesCanonicas = new(JsonSerializerDefaults.Web)
    {
        WriteIndented = false,
    };

    public static bool ClaveValida(string? clave) => clave is not null && PatronClave().IsMatch(clave);

    /// <summary>
    /// Huella del contenido ya deserializado. Se serializa de nuevo el objeto tipado
    /// (orden de propiedades fijo, fechas normalizadas a UTC), de modo que dos cuerpos
    /// equivalentes con distinto espaciado u orden de campos producen la misma huella.
    /// </summary>
    public static string Calcular(SolicitudRegistroComida s)
    {
        var normalizada = s with { ConsumidaEn = s.ConsumidaEn.ToUniversalTime() };
        var json = JsonSerializer.Serialize(normalizada, OpcionesCanonicas);
        var hash = SHA256.HashData(Encoding.UTF8.GetBytes(json));
        return Convert.ToHexStringLower(hash);
    }
}
