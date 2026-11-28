using System.Globalization;
using System.Text.Json;
using Amazon.DynamoDBv2;
using Amazon.DynamoDBv2.Model;
using NutriVia.Diario.Dominio;
using NutriVia.Diario.Funciones.Comun;

namespace NutriVia.Diario.Funciones.Infraestructura;

/*
 * Modelo de datos (diseño de tabla única en DynamoDB, tabla "nutrivia-<env>-diario"):
 *
 *   pk                         sk                                   tipoRegistro   Contenido
 *   PAC#<pacienteId>           COMIDA#<fechaHoraLocal>#<comidaId>   COMIDA         comida registrada + estado + nutrientes
 *   PAC#<pacienteId>           RESUMEN#<yyyy-MM-dd>                 RESUMEN        acumulado del día y marca de alerta
 *   PAC#<pacienteId>           META                                 META           meta diaria (la escribe la API clínica)
 *   IDEM#<pacienteId>#<clave>  IDEM                                 IDEMPOTENCIA   huella + comidaId; expira a las 24 h (TTL)
 *
 * El stream de la tabla (NEW_IMAGE) alimenta un EventBridge Pipe que filtra
 * eventName = INSERT y tipoRegistro = COMIDA. Así el evento "ComidaRegistrada"
 * nace de la MISMA escritura que guarda la comida: no hay doble escritura
 * (patrón outbox transaccional sin tabla outbox).
 */

public enum EstadoComida { Pendiente, Procesada }

public sealed record RegistroComida(
    string Pk, string Sk, string ComidaId, string PacienteId, string ClinicaId, string Fecha,
    string TipoComida, DateTimeOffset ConsumidaEn, IReadOnlyList<ItemComida> Items,
    string? FotoKey, string? Notas, EstadoComida Estado, DateTimeOffset CreadaEn,
    decimal? Kcal, decimal? ProteinaG, decimal? CarbohidratosG, decimal? GrasaG);

public sealed record ResumenDia(string Fecha, decimal Kcal, decimal ProteinaG, decimal CarbohidratosG,
    decimal GrasaG, int ComidasProcesadas, bool AlertaEmitida);

public abstract record ResultadoRegistro
{
    public sealed record Creada(string ComidaId) : ResultadoRegistro;
    public sealed record Repetida(string ComidaId) : ResultadoRegistro;
    public sealed record Conflicto : ResultadoRegistro;
}

public sealed class RepositorioDiario(IAmazonDynamoDB dynamo, string tabla)
{
    private const string Pendiente = "PENDIENTE";
    private const string Procesada = "PROCESADA";
    private static readonly TimeSpan VigenciaIdempotencia = TimeSpan.FromHours(24);

    public static string PkPaciente(string pacienteId) => $"PAC#{pacienteId}";
    public static string SkComida(DateTimeOffset consumidaEn, string comidaId) =>
        $"COMIDA#{HoraColombia.Convertir(consumidaEn):yyyy-MM-ddTHH:mm:ss}#{comidaId}";

    // ------------------------------------------------------------------ API: registrar

    /// <summary>
    /// Escribe, en UNA transacción atómica, el registro de idempotencia y la comida.
    /// Ambas escrituras tienen condición attribute_not_exists: si la clave ya se usó,
    /// la transacción se cancela entera y no se crea una comida duplicada.
    /// </summary>
    public async Task<ResultadoRegistro> RegistrarAsync(
        SolicitudRegistroComida s, string comidaId, UsuarioAutenticado usuario,
        string claveIdempotencia, string huella, DateTimeOffset ahora, CancellationToken ct)
    {
        var pk = PkPaciente(usuario.PacienteId);
        var sk = SkComida(s.ConsumidaEn, comidaId);
        var pkIdem = $"IDEM#{usuario.PacienteId}#{claveIdempotencia}";

        var idem = new Dictionary<string, AttributeValue>
        {
            ["pk"] = S(pkIdem), ["sk"] = S("IDEM"), ["tipoRegistro"] = S("IDEMPOTENCIA"),
            ["huella"] = S(huella), ["comidaId"] = S(comidaId), ["creadaEn"] = S(ahora.ToString("O")),
            // TTL: DynamoDB borra el registro después de esta marca (segundos Unix).
            ["expiraEn"] = N(ahora.Add(VigenciaIdempotencia).ToUnixTimeSeconds()),
        };

        var comida = new Dictionary<string, AttributeValue>
        {
            ["pk"] = S(pk), ["sk"] = S(sk), ["tipoRegistro"] = S("COMIDA"),
            ["comidaId"] = S(comidaId), ["pacienteId"] = S(usuario.PacienteId),
            ["clinicaId"] = S(usuario.ClinicaId!), ["fecha"] = S(HoraColombia.FechaLocal(s.ConsumidaEn)),
            ["tipoComida"] = S(s.TipoComida), ["consumidaEn"] = S(s.ConsumidaEn.ToUniversalTime().ToString("O")),
            ["items"] = S(JsonSerializer.Serialize(s.Items, Json.Opciones)),
            ["estado"] = S(Pendiente), ["creadaEn"] = S(ahora.ToString("O")),
        };
        if (s.FotoKey is not null) comida["fotoKey"] = S(s.FotoKey);
        if (!string.IsNullOrWhiteSpace(s.Notas)) comida["notas"] = S(s.Notas);

        var solicitud = new TransactWriteItemsRequest
        {
            TransactItems =
            [
                new TransactWriteItem
                {
                    Put = new Put
                    {
                        TableName = tabla, Item = idem,
                        ConditionExpression = "attribute_not_exists(pk)",
                        // Si la condición falla, DynamoDB devuelve el registro existente: evita otra lectura.
                        ReturnValuesOnConditionCheckFailure = ReturnValuesOnConditionCheckFailure.ALL_OLD,
                    },
                },
                new TransactWriteItem
                {
                    Put = new Put { TableName = tabla, Item = comida, ConditionExpression = "attribute_not_exists(pk)" },
                },
            ],
        };

        try
        {
            await dynamo.TransactWriteItemsAsync(solicitud, ct);
            return new ResultadoRegistro.Creada(comidaId);
        }
        catch (TransactionCanceledException ex)
            when (ex.CancellationReasons is { Count: > 0 } r && r[0].Code == "ConditionalCheckFailed")
        {
            var existente = r[0].Item is { Count: > 0 } item ? item : await LeerAsync(pkIdem, "IDEM", ct);
            if (existente is null) throw; // carrera improbable: se deja reintentar al cliente (500)

            return Texto(existente, "huella") == huella
                ? new ResultadoRegistro.Repetida(Texto(existente, "comidaId")!)
                : new ResultadoRegistro.Conflicto();
        }
    }

    // ------------------------------------------------------------------ API: consultar

    public async Task<(IReadOnlyList<RegistroComida> Comidas, ResumenDia? Resumen)> ConsultarDiaAsync(
        string pacienteId, string fecha, CancellationToken ct)
    {
        // La clave de partición sale del token, nunca de un parámetro: un paciente solo lee su diario.
        var respuesta = await dynamo.QueryAsync(new QueryRequest
        {
            TableName = tabla,
            KeyConditionExpression = "pk = :pk AND begins_with(sk, :prefijo)",
            ExpressionAttributeValues = new Dictionary<string, AttributeValue>
            {
                [":pk"] = S(PkPaciente(pacienteId)),
                [":prefijo"] = S($"COMIDA#{fecha}"),
            },
            Limit = 50,
        }, ct);

        var comidas = (respuesta.Items ?? []).Select(AComida).ToList();
        return (comidas, await ObtenerResumenAsync(pacienteId, fecha, ct));
    }

    // ------------------------------------------------------------------ Consumidor

    public async Task<RegistroComida?> ObtenerComidaAsync(string pk, string sk, CancellationToken ct)
    {
        var item = await LeerAsync(pk, sk, ct);
        return item is null ? null : AComida(item);
    }

    /// <summary>
    /// Idempotencia del consumidor. En una transacción:
    ///   1) marca la comida como PROCESADA solo si sigue PENDIENTE (condición), y
    ///   2) suma sus nutrientes al resumen del día (ADD atómico).
    /// Si el mismo evento llega dos veces, la segunda transacción falla en la condición
    /// y el resumen NO se suma dos veces. Devuelve false en ese caso.
    /// </summary>
    public async Task<bool> MarcarProcesadaAsync(RegistroComida c, EstimacionNutricional e, DateTimeOffset ahora, CancellationToken ct)
    {
        var valores = new Dictionary<string, AttributeValue>
        {
            [":procesada"] = S(Procesada), [":pendiente"] = S(Pendiente),
            [":k"] = N(e.Kcal), [":p"] = N(e.ProteinaG), [":c"] = N(e.CarbohidratosG), [":g"] = N(e.GrasaG),
            [":nr"] = S(JsonSerializer.Serialize(e.AlimentosNoReconocidos, Json.Opciones)),
            [":t"] = S(ahora.ToString("O")),
        };
        var valoresResumen = new Dictionary<string, AttributeValue>
        {
            [":tr"] = S("RESUMEN"), [":f"] = S(c.Fecha), [":uno"] = N(1),
            [":k"] = N(e.Kcal), [":p"] = N(e.ProteinaG), [":c"] = N(e.CarbohidratosG), [":g"] = N(e.GrasaG),
        };

        try
        {
            await dynamo.TransactWriteItemsAsync(new TransactWriteItemsRequest
            {
                TransactItems =
                [
                    new TransactWriteItem
                    {
                        Update = new Update
                        {
                            TableName = tabla, Key = Clave(c.Pk, c.Sk),
                            UpdateExpression = "SET estado = :procesada, kcal = :k, proteinaG = :p, carbohidratosG = :c, " +
                                               "grasaG = :g, noReconocidos = :nr, procesadaEn = :t",
                            ConditionExpression = "estado = :pendiente",
                            ExpressionAttributeValues = valores,
                        },
                    },
                    new TransactWriteItem
                    {
                        Update = new Update
                        {
                            TableName = tabla, Key = Clave(c.Pk, $"RESUMEN#{c.Fecha}"),
                            UpdateExpression = "SET tipoRegistro = :tr, fecha = :f " +
                                               "ADD kcal :k, proteinaG :p, carbohidratosG :c, grasaG :g, comidasProcesadas :uno",
                            ExpressionAttributeValues = valoresResumen,
                        },
                    },
                ],
            }, ct);
            return true;
        }
        catch (TransactionCanceledException ex)
            when (ex.CancellationReasons is { Count: > 0 } r && r[0].Code == "ConditionalCheckFailed")
        {
            return false; // otra invocación ya la procesó: duplicado inofensivo
        }
    }

    public async Task<ResumenDia?> ObtenerResumenAsync(string pacienteId, string fecha, CancellationToken ct)
    {
        var item = await LeerAsync(PkPaciente(pacienteId), $"RESUMEN#{fecha}", ct);
        if (item is null) return null;
        return new ResumenDia(fecha, Numero(item, "kcal"), Numero(item, "proteinaG"), Numero(item, "carbohidratosG"),
            Numero(item, "grasaG"), (int)Numero(item, "comidasProcesadas"), item.ContainsKey("alertaEmitida"));
    }

    public async Task<MetaDiaria?> ObtenerMetaAsync(string pacienteId, CancellationToken ct)
    {
        var item = await LeerAsync(PkPaciente(pacienteId), "META", ct);
        return item is null ? null : new MetaDiaria(Numero(item, "kcalDiaria"), Numero(item, "toleranciaPorcentaje"));
    }

    /// <summary>
    /// "Reclama" la alerta del día con una escritura condicional. Solo una invocación
    /// puede ganar, aunque varias comidas del mismo paciente se procesen en paralelo.
    /// </summary>
    public async Task<bool> ReclamarAlertaAsync(string pacienteId, string fecha, string idAlerta, DateTimeOffset ahora, CancellationToken ct)
    {
        try
        {
            await dynamo.UpdateItemAsync(new UpdateItemRequest
            {
                TableName = tabla, Key = Clave(PkPaciente(pacienteId), $"RESUMEN#{fecha}"),
                UpdateExpression = "SET alertaEmitida = :id, alertaEn = :t",
                ConditionExpression = "attribute_exists(pk) AND attribute_not_exists(alertaEmitida)",
                ExpressionAttributeValues = new Dictionary<string, AttributeValue>
                {
                    [":id"] = S(idAlerta), [":t"] = S(ahora.ToString("O")),
                },
            }, ct);
            return true;
        }
        catch (ConditionalCheckFailedException)
        {
            return false;
        }
    }

    /// <summary>Compensación: si publicar la alerta falla, se libera la marca para que el reintento la emita.</summary>
    public Task LiberarAlertaAsync(string pacienteId, string fecha, string idAlerta, CancellationToken ct) =>
        dynamo.UpdateItemAsync(new UpdateItemRequest
        {
            TableName = tabla, Key = Clave(PkPaciente(pacienteId), $"RESUMEN#{fecha}"),
            UpdateExpression = "REMOVE alertaEmitida, alertaEn",
            ConditionExpression = "alertaEmitida = :id",
            ExpressionAttributeValues = new Dictionary<string, AttributeValue> { [":id"] = S(idAlerta) },
        }, ct);

    // ------------------------------------------------------------------ Utilidades

    private async Task<Dictionary<string, AttributeValue>?> LeerAsync(string pk, string sk, CancellationToken ct)
    {
        var r = await dynamo.GetItemAsync(new GetItemRequest { TableName = tabla, Key = Clave(pk, sk), ConsistentRead = true }, ct);
        return r.Item is { Count: > 0 } ? r.Item : null;
    }

    private static RegistroComida AComida(Dictionary<string, AttributeValue> i) => new(
        Texto(i, "pk")!, Texto(i, "sk")!, Texto(i, "comidaId")!, Texto(i, "pacienteId")!, Texto(i, "clinicaId") ?? "",
        Texto(i, "fecha")!, Texto(i, "tipoComida")!, DateTimeOffset.Parse(Texto(i, "consumidaEn")!, CultureInfo.InvariantCulture),
        JsonSerializer.Deserialize<List<ItemComida>>(Texto(i, "items") ?? "[]", Json.Opciones) ?? [],
        Texto(i, "fotoKey"), Texto(i, "notas"),
        Texto(i, "estado") == Procesada ? EstadoComida.Procesada : EstadoComida.Pendiente,
        DateTimeOffset.Parse(Texto(i, "creadaEn")!, CultureInfo.InvariantCulture),
        NumeroOpcional(i, "kcal"), NumeroOpcional(i, "proteinaG"), NumeroOpcional(i, "carbohidratosG"), NumeroOpcional(i, "grasaG"));

    private static Dictionary<string, AttributeValue> Clave(string pk, string sk) => new() { ["pk"] = S(pk), ["sk"] = S(sk) };
    private static AttributeValue S(string v) => new() { S = v };
    private static AttributeValue N(decimal v) => new() { N = v.ToString(CultureInfo.InvariantCulture) };
    private static AttributeValue N(long v) => new() { N = v.ToString(CultureInfo.InvariantCulture) };
    private static string? Texto(Dictionary<string, AttributeValue> i, string k) => i.TryGetValue(k, out var v) ? v.S : null;
    private static decimal Numero(Dictionary<string, AttributeValue> i, string k) => NumeroOpcional(i, k) ?? 0m;
    private static decimal? NumeroOpcional(Dictionary<string, AttributeValue> i, string k) =>
        i.TryGetValue(k, out var v) && v.N is not null ? decimal.Parse(v.N, CultureInfo.InvariantCulture) : null;
}
