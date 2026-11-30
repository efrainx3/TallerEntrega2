using System.Text.Json;
using Amazon.Lambda.Core;
using Amazon.Lambda.SQSEvents;
using AWS.Lambda.Powertools.Logging;
using AWS.Lambda.Powertools.Metrics;
using NutriVia.Diario.Dominio;
using NutriVia.Diario.Funciones.Comun;
using NutriVia.Diario.Funciones.Infraestructura;

namespace NutriVia.Diario.Funciones.Procesador;

/// <summary>
/// Consumidor del evento "ComidaRegistrada".
///
/// Trigger: event source mapping de SQS (sondeo administrado por Lambda), lotes de hasta 10
/// mensajes, concurrencia máxima 10. Entrega AL MENOS UNA VEZ: el mismo evento puede llegar
/// dos veces, por eso cada paso es idempotente.
///
/// Por mensaje:
///   1. Lee la comida completa de DynamoDB (el evento solo trae identificadores).
///   2. Si sigue PENDIENTE: estima nutrientes y, en una transacción, la marca PROCESADA y suma
///      al resumen del día. Si ya estaba PROCESADA, es un duplicado y se omite este paso.
///   3. Evalúa la adherencia del día y, si supera la meta, emite UNA alerta por día.
///
/// Errores:
///   - Permanentes (mensaje inválido, comida inexistente): a la DLQ con motivo; el mensaje se confirma.
///   - Transitorios (throttling, red, 5xx): se reporta SOLO ese mensaje como fallido
///     (ReportBatchItemFailures); SQS lo reentrega tras el visibility timeout.
///     Tras 5 recepciones, SQS lo mueve a la DLQ automáticamente.
/// </summary>
public sealed class ProcesarComidaFuncion
{
    // Estado compartido por entorno de ejecución (se reutiliza entre invocaciones).
    private static readonly ProveedorSecretos Secretos = new(ClientesAws.SecretsManager);

    private readonly RepositorioDiario _repositorio;
    private readonly EstimadorNutricional _estimador;
    private readonly PublicadorEventos _publicador;
    private readonly EnviadorDlq _dlq;
    private readonly Func<DateTimeOffset> _reloj;

    public ProcesarComidaFuncion() : this(
        new RepositorioDiario(ClientesAws.DynamoDb, Configuracion.TablaDiario),
        new EstimadorNutricional(new CatalogoConRespaldoExterno(
            new CatalogoLocal(), ClientesAws.Http, Secretos,
            Configuracion.UrlApiNutricion, Configuracion.SecretoApiNutricionArn)),
        new PublicadorEventos(ClientesAws.EventBridge, Configuracion.BusEventos),
        new EnviadorDlq(ClientesAws.Sqs, Configuracion.ColaDlqUrl),
        () => DateTimeOffset.UtcNow)
    { }

    public ProcesarComidaFuncion(RepositorioDiario repositorio, EstimadorNutricional estimador,
        PublicadorEventos publicador, EnviadorDlq dlq, Func<DateTimeOffset> reloj)
    {
        _repositorio = repositorio;
        _estimador = estimador;
        _publicador = publicador;
        _dlq = dlq;
        _reloj = reloj;
    }

    [Logging(LogEvent = false)]
    [Metrics(CaptureColdStart = true)]
    public async Task<SQSBatchResponse> ManejarAsync(SQSEvent evento, ILambdaContext context)
    {
        // Versión publicada que atiende la invocación: durante un canary permite comparar
        // en Logs Insights la versión nueva con la vigente.
        Logger.AppendKey("versionFuncion", context.FunctionVersion ?? "local");
        using var cts = new CancellationTokenSource(context.RemainingTime - TimeSpan.FromSeconds(2));
        var fallidos = new List<SQSBatchResponse.BatchItemFailure>();

        foreach (var mensaje in evento.Records)
        {
            Logger.AppendKey("messageId", mensaje.MessageId);
            try
            {
                await ProcesarMensajeAsync(mensaje, cts.Token);
            }
            catch (Exception ex) when (!ClasificadorErrores.EsTransitorio(ex))
            {
                // Permanente: reintentar no sirve. Se guarda en la DLQ con el motivo y se confirma.
                Logger.LogError(ex, "Error permanente; el mensaje se envía a la DLQ");
                Metrics.AddMetric("ErroresPermanentes", 1, MetricUnit.Count);
                try
                {
                    await _dlq.EnviarAsync(mensaje.Body, mensaje.MessageId, ex.Message, cts.Token);
                }
                catch (Exception exDlq)
                {
                    // Si ni siquiera la DLQ responde, se devuelve a la cola para no perderlo.
                    Logger.LogError(exDlq, "No se pudo escribir en la DLQ; el mensaje se reintentará");
                    fallidos.Add(new SQSBatchResponse.BatchItemFailure { ItemIdentifier = mensaje.MessageId });
                }
            }
            catch (Exception ex)
            {
                // Transitorio: solo este mensaje vuelve a la cola; el resto del lote se confirma.
                Logger.LogWarning(ex, "Error transitorio; el mensaje se reintentará");
                Metrics.AddMetric("ErroresTransitorios", 1, MetricUnit.Count);
                fallidos.Add(new SQSBatchResponse.BatchItemFailure { ItemIdentifier = mensaje.MessageId });
            }
            finally
            {
                Logger.RemoveKeys("messageId", "comidaId", "pacienteId");
            }
        }

        return new SQSBatchResponse { BatchItemFailures = fallidos };
    }

    private async Task ProcesarMensajeAsync(SQSEvent.SQSMessage mensaje, CancellationToken ct)
    {
        EventoComidaRegistrada? ev;
        try { ev = JsonSerializer.Deserialize<EventoComidaRegistrada>(mensaje.Body, Json.Opciones); }
        catch (JsonException ex) { throw new ErrorPermanente("El mensaje no es un JSON válido.", ex); }

        if (ev is null || ev.Tipo != "ComidaRegistrada" || string.IsNullOrEmpty(ev.Pk) || string.IsNullOrEmpty(ev.Sk))
            throw new ErrorPermanente("El mensaje no corresponde a un evento ComidaRegistrada v1.");

        Logger.AppendKey("comidaId", ev.ComidaId);
        Logger.AppendKey("pacienteId", ev.PacienteId);

        var comida = await _repositorio.ObtenerComidaAsync(ev.Pk, ev.Sk, ct)
                     ?? throw new ErrorPermanente("La comida del evento no existe.");

        var ahora = _reloj();
        if (comida.Estado == EstadoComida.Pendiente)
        {
            var estimacion = await _estimador.EstimarAsync(comida.Items, ct);
            var aplicada = await _repositorio.MarcarProcesadaAsync(comida, estimacion, ahora, ct);

            if (aplicada)
            {
                Logger.LogInformation("Comida procesada");
                Metrics.AddMetric("ComidasProcesadas", 1, MetricUnit.Count);
                // Frescura: tiempo entre el registro y el fin del procesamiento (base del SLI).
                Metrics.AddMetric("EdadAlProcesarMs", (ahora - comida.CreadaEn).TotalMilliseconds, MetricUnit.Milliseconds);
                if (estimacion.AlimentosNoReconocidos.Count > 0)
                    Metrics.AddMetric("AlimentosNoReconocidos", estimacion.AlimentosNoReconocidos.Count, MetricUnit.Count);
            }
            else
            {
                Logger.LogInformation("Evento duplicado: otra invocación ya procesó la comida");
                Metrics.AddMetric("EventosDuplicados", 1, MetricUnit.Count);
            }
        }
        else
        {
            Logger.LogInformation("Evento duplicado: la comida ya estaba procesada");
            Metrics.AddMetric("EventosDuplicados", 1, MetricUnit.Count);
        }

        // Se ejecuta SIEMPRE, también en duplicados: si un intento anterior marcó la comida
        // pero falló al publicar la alerta, este reintento la completa.
        await EvaluarAdherenciaAsync(comida, ahora, ct);
    }

    private async Task EvaluarAdherenciaAsync(RegistroComida comida, DateTimeOffset ahora, CancellationToken ct)
    {
        var resumen = await _repositorio.ObtenerResumenAsync(comida.PacienteId, comida.Fecha, ct);
        if (resumen is null || resumen.AlertaEmitida) return;

        var meta = await _repositorio.ObtenerMetaAsync(comida.PacienteId, ct);
        var resultado = EvaluadorAdherencia.Evaluar(resumen.Kcal, meta);
        if (!resultado.SuperaMeta) return;

        var idAlerta = EvaluadorAdherencia.IdAlerta(comida.PacienteId, comida.Fecha);
        if (!await _repositorio.ReclamarAlertaAsync(comida.PacienteId, comida.Fecha, idAlerta, ahora, ct))
            return; // otra invocación concurrente ya la reclamó

        try
        {
            await _publicador.PublicarAlertaAsync(new EventoAlertaAdherencia(
                idAlerta, comida.PacienteId, comida.ClinicaId, comida.Fecha,
                resumen.Kcal, meta!.KcalDiaria, resultado.PorcentajeSobreMeta), ct);
            Logger.LogInformation("Alerta de adherencia publicada");
            Metrics.AddMetric("AlertasAdherencia", 1, MetricUnit.Count);
        }
        catch
        {
            // Compensación: se libera la marca y se relanza el error (transitorio) para que
            // SQS reentregue el mensaje y la alerta se intente de nuevo.
            await _repositorio.LiberarAlertaAsync(comida.PacienteId, comida.Fecha, idAlerta, ct);
            throw;
        }
    }
}
