using NutriVia.Diario.Dominio;
using Xunit;

namespace NutriVia.Diario.Pruebas;

public class ValidadorComidaPruebas
{
    private const string Paciente = "8f3c2a10-1111-4222-8333-944455556666";
    private static readonly DateTimeOffset Ahora = new(2026, 11, 24, 17, 30, 0, TimeSpan.Zero);

    private static SolicitudRegistroComida Valida() => new(
        "almuerzo", Ahora.AddMinutes(-20),
        [new ItemComida("arroz_blanco_cocido", 150), new ItemComida("pechuga_pollo_asada", 120)],
        null, "Sin sal");

    [Fact]
    public void Solicitud_valida_no_tiene_errores() =>
        Assert.Empty(ValidadorComida.Validar(Valida(), Paciente, Ahora));

    [Fact]
    public void Reporta_todos_los_errores_a_la_vez()
    {
        var s = Valida() with { TipoComida = "merienda", Items = [new ItemComida("ARROZ!", -5)] };
        var errores = ValidadorComida.Validar(s, Paciente, Ahora);
        Assert.Equal(3, errores.Count); // tipoComida, alimentoId, gramos
    }

    [Fact]
    public void Rechaza_comidas_en_el_futuro() =>
        Assert.Contains(ValidadorComida.Validar(Valida() with { ConsumidaEn = Ahora.AddHours(1) }, Paciente, Ahora),
            e => e.Contains("futuro"));

    [Fact]
    public void Rechaza_comidas_de_hace_mas_de_7_dias() =>
        Assert.NotEmpty(ValidadorComida.Validar(Valida() with { ConsumidaEn = Ahora.AddDays(-8) }, Paciente, Ahora));

    [Fact]
    public void Rechaza_mas_de_20_items()
    {
        var items = Enumerable.Range(0, 21).Select(_ => new ItemComida("huevo_cocido", 50)).ToList();
        Assert.NotEmpty(ValidadorComida.Validar(Valida() with { Items = items }, Paciente, Ahora));
    }

    [Fact]
    public void Rechaza_foto_de_otro_paciente()
    {
        var ajena = "pacientes/otro-paciente/comidas/0b8e7d3c-4f0e-4a5e-9c41-2b0c6e2f1a77.jpg";
        Assert.Contains(ValidadorComida.Validar(Valida() with { FotoKey = ajena }, Paciente, Ahora),
            e => e.Contains("fotoKey"));
    }

    [Fact]
    public void Acepta_foto_propia()
    {
        var propia = $"pacientes/{Paciente}/comidas/0b8e7d3c-4f0e-4a5e-9c41-2b0c6e2f1a77.jpg";
        Assert.Empty(ValidadorComida.Validar(Valida() with { FotoKey = propia }, Paciente, Ahora));
    }
}

public class HuellaIdempotenciaPruebas
{
    private static readonly SolicitudRegistroComida Base = new(
        "cena", new DateTimeOffset(2026, 11, 24, 19, 0, 0, TimeSpan.FromHours(-5)),
        [new ItemComida("arepa_maiz_blanco", 90)], null, null);

    [Fact]
    public void Mismo_instante_en_otra_zona_horaria_produce_la_misma_huella()
    {
        var enUtc = Base with { ConsumidaEn = Base.ConsumidaEn.ToUniversalTime() };
        Assert.Equal(HuellaIdempotencia.Calcular(Base), HuellaIdempotencia.Calcular(enUtc));
    }

    [Fact]
    public void Contenido_distinto_produce_huella_distinta() =>
        Assert.NotEqual(HuellaIdempotencia.Calcular(Base),
            HuellaIdempotencia.Calcular(Base with { Items = [new ItemComida("arepa_maiz_blanco", 91)] }));

    [Theory]
    [InlineData("3f0c9a6e-7d1b-4c55-9e2a-1b2c3d4e5f60", true)]
    [InlineData("corta", false)]
    [InlineData("con espacios no permitidos 123456", false)]
    [InlineData(null, false)]
    public void Valida_formato_de_la_clave(string? clave, bool esperado) =>
        Assert.Equal(esperado, HuellaIdempotencia.ClaveValida(clave));
}

public class EstimadorNutricionalPruebas
{
    [Fact]
    public async Task Suma_nutrientes_proporcionales_a_los_gramos()
    {
        var estimador = new EstimadorNutricional(new CatalogoLocal());
        var r = await estimador.EstimarAsync(
            [new ItemComida("arroz_blanco_cocido", 200), new ItemComida("pechuga_pollo_asada", 100)], CancellationToken.None);

        Assert.Equal(425.0m, r.Kcal);       // 130*2 + 165
        Assert.Equal(36.4m, r.ProteinaG);   // 2.7*2 + 31
        Assert.Empty(r.AlimentosNoReconocidos);
    }

    [Fact]
    public async Task Alimento_desconocido_no_falla_y_queda_reportado()
    {
        var estimador = new EstimadorNutricional(new CatalogoLocal());
        var r = await estimador.EstimarAsync(
            [new ItemComida("lulo_exotico", 100), new ItemComida("huevo_cocido", 100)], CancellationToken.None);

        Assert.Equal(155.0m, r.Kcal);
        Assert.Equal("lulo_exotico", Assert.Single(r.AlimentosNoReconocidos));
    }
}

public class EvaluadorAdherenciaPruebas
{
    private static readonly MetaDiaria Meta = new(1800m, 10m); // umbral = 1980 kcal

    [Theory]
    [InlineData(1500, false)]
    [InlineData(1980, false)] // exactamente en el umbral: no alerta
    [InlineData(2100, true)]
    public void Alerta_solo_por_encima_de_meta_mas_tolerancia(double consumidas, bool esperado) =>
        Assert.Equal(esperado, EvaluadorAdherencia.Evaluar((decimal)consumidas, Meta).SuperaMeta);

    [Fact]
    public void Sin_meta_configurada_nunca_alerta() =>
        Assert.False(EvaluadorAdherencia.Evaluar(5000m, null).SuperaMeta);

    [Fact]
    public void Identificador_de_alerta_es_determinista() =>
        Assert.Equal(EvaluadorAdherencia.IdAlerta("p1", "2026-11-24"), EvaluadorAdherencia.IdAlerta("p1", "2026-11-24"));

    [Fact]
    public void Calcula_porcentaje_sobre_meta() =>
        Assert.Equal(16.7m, EvaluadorAdherencia.Evaluar(2100m, Meta).PorcentajeSobreMeta);
}

public class HoraColombiaPruebas
{
    [Fact]
    public void Una_comida_a_las_23_h_de_Bogota_pertenece_a_ese_dia_aunque_en_UTC_sea_el_siguiente()
    {
        var utc = new DateTimeOffset(2026, 11, 25, 4, 0, 0, TimeSpan.Zero); // 23:00 del 24 en Bogotá
        Assert.Equal("2026-11-24", HoraColombia.FechaLocal(utc));
    }
}
