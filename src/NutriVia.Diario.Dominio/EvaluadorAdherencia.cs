namespace NutriVia.Diario.Dominio;

/// <summary>Meta diaria vigente del plan del paciente (la mantiene la API clínica de la infraestructura base).</summary>
public sealed record MetaDiaria(decimal KcalDiaria, decimal ToleranciaPorcentaje);

public sealed record ResultadoAdherencia(bool SuperaMeta, decimal PorcentajeSobreMeta);

/// <summary>
/// Decide si el consumido del día supera la meta más la tolerancia.
/// La decisión es una función pura del total acumulado: evaluarla varias veces
/// con el mismo total da siempre el mismo resultado (propiedad necesaria para
/// que los reintentos no generen alertas distintas).
/// </summary>
public static class EvaluadorAdherencia
{
    public static ResultadoAdherencia Evaluar(decimal kcalConsumidasDia, MetaDiaria? meta)
    {
        if (meta is null || meta.KcalDiaria <= 0)
            return new ResultadoAdherencia(false, 0);

        var umbral = meta.KcalDiaria * (1 + meta.ToleranciaPorcentaje / 100m);
        var sobreMeta = Math.Round((kcalConsumidasDia - meta.KcalDiaria) / meta.KcalDiaria * 100m, 1);
        return new ResultadoAdherencia(kcalConsumidasDia > umbral, sobreMeta);
    }

    /// <summary>
    /// Identificador determinista de la alerta: una por paciente y día.
    /// El consumidor (worker ECS) lo usa para descartar duplicados.
    /// </summary>
    public static string IdAlerta(string pacienteId, string fecha) => $"alerta-adherencia-{pacienteId}-{fecha}";
}
