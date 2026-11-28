using System.Net;
using System.Text.Json;
using Amazon.DynamoDBv2.Model;
using Amazon.Lambda.APIGatewayEvents;
using Amazon.Lambda.TestUtilities;
using NutriVia.Diario.Dominio;
using NutriVia.Diario.Funciones.Api;
using NutriVia.Diario.Funciones.Comun;
using NutriVia.Diario.Funciones.Infraestructura;
using Xunit;

namespace NutriVia.Diario.Pruebas;

public class ClasificadorErroresPruebas
{
    [Fact]
    public void Error_permanente_no_se_reintenta() =>
        Assert.False(ClasificadorErrores.EsTransitorio(new ErrorPermanente("x")));

    [Fact]
    public void Json_invalido_no_se_reintenta() =>
        Assert.False(ClasificadorErrores.EsTransitorio(new JsonException("x")));

    [Fact]
    public void Throttling_de_DynamoDB_se_reintenta() =>
        Assert.True(ClasificadorErrores.EsTransitorio(new ProvisionedThroughputExceededException("x")));

    [Fact]
    public void Falla_de_red_se_reintenta() =>
        Assert.True(ClasificadorErrores.EsTransitorio(new HttpRequestException("x", null, HttpStatusCode.BadGateway)));
}

public class UsuarioAutenticadoPruebas
{
    [Theory]
    [InlineData("paciente", true)]
    [InlineData("[paciente, cuidador]", true)]
    [InlineData("[nutricionista]", false)]
    [InlineData(null, false)]
    public void Interpreta_los_grupos_de_Cognito(string? grupos, bool esPaciente) =>
        Assert.Equal(esPaciente, UsuarioAutenticado.ParsearGrupos(grupos).Contains("paciente"));
}

/// <summary>
/// Pruebas del handler en las rutas que rechazan ANTES de tocar DynamoDB
/// (por eso el cliente de DynamoDB puede ser null).
/// </summary>
public class RegistrarComidaFuncionPruebas
{
    private const string Paciente = "8f3c2a10-1111-4222-8333-944455556666";

    static RegistrarComidaFuncionPruebas()
    {
        Environment.SetEnvironmentVariable("POWERTOOLS_METRICS_NAMESPACE", "NutriVia/Pruebas");
        Environment.SetEnvironmentVariable("POWERTOOLS_SERVICE_NAME", "pruebas");
    }

    private static RegistrarComidaFuncion Crear() =>
        new(new RepositorioDiario(null!, "tabla-pruebas"), () => new DateTimeOffset(2026, 11, 24, 17, 0, 0, TimeSpan.Zero));

    private static APIGatewayProxyRequest Solicitud(string? grupos, string? clave, string cuerpo)
    {
        var claims = new Dictionary<string, string> { ["sub"] = Paciente, ["custom:clinica_id"] = "clinica-001" };
        if (grupos is not null) claims["cognito:groups"] = grupos;
        var cabeceras = new Dictionary<string, string>();
        if (clave is not null) cabeceras["idempotency-key"] = clave;

        return new APIGatewayProxyRequest
        {
            Body = cuerpo,
            Headers = cabeceras,
            RequestContext = new APIGatewayProxyRequest.ProxyRequestContext
            {
                Authorizer = new APIGatewayCustomAuthorizerContext { Claims = claims },
            },
        };
    }

    private static readonly TestLambdaContext Contexto = new() { RemainingTime = TimeSpan.FromSeconds(10) };

    [Fact]
    public async Task Sin_claims_responde_401()
    {
        var r = await Crear().ManejarAsync(new APIGatewayProxyRequest(), Contexto);
        Assert.Equal(401, r.StatusCode);
    }

    [Fact]
    public async Task Nutricionista_no_puede_registrar_403()
    {
        var r = await Crear().ManejarAsync(Solicitud("nutricionista", Guid.NewGuid().ToString(), "{}"), Contexto);
        Assert.Equal(403, r.StatusCode);
    }

    [Fact]
    public async Task Sin_Idempotency_Key_responde_400()
    {
        var r = await Crear().ManejarAsync(Solicitud("paciente", null, "{}"), Contexto);
        Assert.Equal(400, r.StatusCode);
        Assert.Contains("Idempotency-Key", r.Body);
    }

    [Fact]
    public async Task Cuerpo_invalido_responde_400_con_errores_en_formato_problem_json()
    {
        var cuerpo = """{"tipoComida":"merienda","consumidaEn":"2026-11-24T11:00:00-05:00","items":[]}""";
        var r = await Crear().ManejarAsync(Solicitud("paciente", Guid.NewGuid().ToString(), cuerpo), Contexto);

        Assert.Equal(400, r.StatusCode);
        Assert.Equal("application/problem+json", r.Headers["Content-Type"]);
        Assert.Equal("no-store", r.Headers["Cache-Control"]);
    }
}
