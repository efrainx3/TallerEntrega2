using System.Text.RegularExpressions;

namespace NutriVia.Diario.Dominio;

/// <summary>
/// Reglas de validación del registro de comidas. Devuelve TODOS los errores a la vez
/// (no solo el primero) para que la app pueda mostrarlos juntos.
/// Un error de validación es un error PERMANENTE: reintentar no lo arregla, por eso
/// la API responde 400 y nunca se encola nada.
/// </summary>
public static partial class ValidadorComida
{
    public const int MaxItems = 20;
    public const decimal MaxGramosPorItem = 2000m;
    public const int MaxLargoNotas = 500;
    public static readonly TimeSpan ToleranciaFuturo = TimeSpan.FromMinutes(5);
    public static readonly TimeSpan AntiguedadMaxima = TimeSpan.FromDays(7);

    [GeneratedRegex("^[a-z0-9_]{2,40}$")]
    private static partial Regex PatronAlimento();

    [GeneratedRegex("^[a-f0-9-]{36}\\.(jpg|png)$")]
    private static partial Regex PatronArchivoFoto();

    public static IReadOnlyList<string> Validar(SolicitudRegistroComida? s, string pacienteId, DateTimeOffset ahora)
    {
        var errores = new List<string>();
        if (s is null)
        {
            errores.Add("El cuerpo de la solicitud es obligatorio.");
            return errores;
        }

        if (string.IsNullOrWhiteSpace(s.TipoComida) || !TiposComida.Validos.Contains(s.TipoComida))
            errores.Add($"tipoComida debe ser uno de: {string.Join(", ", TiposComida.Validos)}.");

        if (s.ConsumidaEn == default)
            errores.Add("consumidaEn es obligatoria (ISO 8601 con zona horaria).");
        else if (s.ConsumidaEn > ahora + ToleranciaFuturo)
            errores.Add("consumidaEn no puede estar en el futuro.");
        else if (s.ConsumidaEn < ahora - AntiguedadMaxima)
            errores.Add("Solo se pueden registrar comidas de los últimos 7 días.");

        if (s.Items is null || s.Items.Count == 0)
            errores.Add("items debe tener al menos un alimento.");
        else if (s.Items.Count > MaxItems)
            errores.Add($"items admite como máximo {MaxItems} alimentos.");
        else
        {
            for (var i = 0; i < s.Items.Count; i++)
            {
                var item = s.Items[i];
                if (item is null || string.IsNullOrEmpty(item.AlimentoId) || !PatronAlimento().IsMatch(item.AlimentoId))
                    errores.Add($"items[{i}].alimentoId no es válido.");
                if (item is null || item.Gramos <= 0 || item.Gramos > MaxGramosPorItem)
                    errores.Add($"items[{i}].gramos debe estar entre 0 y {MaxGramosPorItem}.");
            }
        }

        if (s.Notas is { Length: > MaxLargoNotas })
            errores.Add($"notas admite como máximo {MaxLargoNotas} caracteres.");

        // Seguridad: la foto debe estar bajo el prefijo del propio paciente.
        // Evita que un paciente asocie a su comida una foto subida por otro.
        if (s.FotoKey is not null)
        {
            var prefijo = $"pacientes/{pacienteId}/comidas/";
            if (!s.FotoKey.StartsWith(prefijo, StringComparison.Ordinal)
                || !PatronArchivoFoto().IsMatch(s.FotoKey[prefijo.Length..]))
                errores.Add("fotoKey no pertenece al paciente autenticado.");
        }

        return errores;
    }
}
