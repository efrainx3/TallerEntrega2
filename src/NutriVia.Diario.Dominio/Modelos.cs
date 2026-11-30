namespace NutriVia.Diario.Dominio;

/// <summary>Tipos de comida admitidos. Coinciden con los momentos del plan nutricional.</summary>
public static class TiposComida
{
    public static readonly IReadOnlySet<string> Validos = new HashSet<string>(StringComparer.Ordinal)
    {
        "desayuno", "media_manana", "almuerzo", "onces", "cena", "refrigerio"
    };
}

/// <summary>Un alimento consumido y su cantidad en gramos.</summary>
public sealed record ItemComida(string AlimentoId, decimal Gramos);

/// <summary>
/// Cuerpo de POST /v1/comidas tal como lo envía la app móvil.
/// El paciente NO viaja en el cuerpo: se toma del token (claim "sub"),
/// para que nadie pueda registrar comidas a nombre de otro.
/// </summary>
public sealed record SolicitudRegistroComida(
    string TipoComida,
    DateTimeOffset ConsumidaEn,
    IReadOnlyList<ItemComida> Items,
    string? FotoKey,
    string? Notas);

/// <summary>Resultado de la estimación nutricional de una comida.</summary>
public sealed record EstimacionNutricional(
    decimal Kcal,
    decimal ProteinaG,
    decimal CarbohidratosG,
    decimal GrasaG,
    IReadOnlyList<string> AlimentosNoReconocidos);

/// <summary>
/// Evento de dominio que publica el flujo (vía DynamoDB Streams + EventBridge Pipes)
/// cuando se inserta una comida. Sigue el patrón "claim check": solo lleva
/// identificadores, nunca datos clínicos; el consumidor lee el registro completo.
/// </summary>
public sealed record EventoComidaRegistrada(
    string Tipo,
    int Version,
    string EventoId,
    string Pk,
    string Sk,
    string PacienteId,
    string ComidaId,
    string Fecha);

/// <summary>Evento de integración hacia el worker de notificaciones de la infraestructura base.</summary>
public sealed record EventoAlertaAdherencia(
    string EventoId,
    string PacienteId,
    string ClinicaId,
    string Fecha,
    decimal KcalConsumidas,
    decimal KcalMeta,
    decimal PorcentajeSobreMeta);

/// <summary>Zona horaria de negocio. Colombia no aplica horario de verano: UTC-5 fijo.</summary>
public static class HoraColombia
{
    public static readonly TimeSpan Desfase = TimeSpan.FromHours(-5);

    public static DateTimeOffset Convertir(DateTimeOffset instante) => instante.ToOffset(Desfase);

    public static string FechaLocal(DateTimeOffset instante) => Convertir(instante).ToString("yyyy-MM-dd");
}
