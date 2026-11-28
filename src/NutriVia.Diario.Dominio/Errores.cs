namespace NutriVia.Diario.Dominio;

/// <summary>
/// Error que NO se resuelve reintentando (mensaje mal formado, registro inexistente,
/// datos incoherentes). El consumidor lo envía directo a la DLQ con el motivo
/// y confirma el mensaje, para no gastar reintentos ni bloquear la cola.
/// </summary>
public sealed class ErrorPermanente(string motivo, Exception? causa = null)
    : Exception(motivo, causa)
{
    public string Motivo { get; } = motivo;
}
