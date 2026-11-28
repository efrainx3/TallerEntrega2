using System.Text.Json;
using Amazon.DynamoDBv2;
using Amazon.EventBridge;
using Amazon.Lambda.Core;
using Amazon.S3;
using Amazon.SecretsManager;
using Amazon.SQS;

// Serializador del runtime de Lambda (System.Text.Json) para todos los handlers del ensamblado.
[assembly: LambdaSerializer(typeof(Amazon.Lambda.Serialization.SystemTextJson.DefaultLambdaJsonSerializer))]

namespace NutriVia.Diario.Funciones.Comun;

/// <summary>
/// Configuración leída de variables de entorno que define Terraform.
/// Ningún secreto vive aquí: solo nombres y ARN. Los valores secretos se leen
/// en tiempo de ejecución desde Secrets Manager (ver ProveedorSecretos).
/// </summary>
public static class Configuracion
{
    public static string TablaDiario => Requerida("TABLA_DIARIO");
    public static string BusEventos => Requerida("BUS_EVENTOS");
    public static string ColaDlqUrl => Requerida("COLA_DLQ_URL");
    public static string BucketDocumentos => Requerida("BUCKET_DOCUMENTOS");
    public static string? SecretoApiNutricionArn => Opcional("SECRETO_API_NUTRICION_ARN");
    public static string? UrlApiNutricion => Opcional("URL_API_NUTRICION");

    private static string Requerida(string nombre) =>
        Environment.GetEnvironmentVariable(nombre)
        ?? throw new InvalidOperationException($"Falta la variable de entorno {nombre}.");

    private static string? Opcional(string nombre)
    {
        var v = Environment.GetEnvironmentVariable(nombre);
        return string.IsNullOrWhiteSpace(v) ? null : v;
    }
}

/// <summary>
/// Clientes del SDK creados UNA vez por entorno de ejecución (fuera del handler).
/// Se reutilizan entre invocaciones (conexiones HTTP calientes) y quedan dentro
/// de la instantánea de SnapStart, lo que acorta el arranque en frío.
/// Las credenciales las aporta el rol IAM de la función; no hay claves en el código.
/// </summary>
public static class ClientesAws
{
    public static readonly IAmazonDynamoDB DynamoDb = new AmazonDynamoDBClient();
    public static readonly IAmazonS3 S3 = new AmazonS3Client();
    public static readonly IAmazonEventBridge EventBridge = new AmazonEventBridgeClient();
    public static readonly IAmazonSQS Sqs = new AmazonSQSClient();
    public static readonly IAmazonSecretsManager SecretsManager = new AmazonSecretsManagerClient();
    public static readonly HttpClient Http = new() { Timeout = TimeSpan.FromSeconds(3) };
}

public static class Json
{
    /// <summary>camelCase y nombres insensibles a mayúsculas, igual que la app móvil.</summary>
    public static readonly JsonSerializerOptions Opciones = new(JsonSerializerDefaults.Web);
}
