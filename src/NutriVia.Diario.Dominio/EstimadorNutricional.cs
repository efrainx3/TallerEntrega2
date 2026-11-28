namespace NutriVia.Diario.Dominio;

/// <summary>Composición de un alimento por cada 100 g de porción comestible.</summary>
public sealed record Composicion(decimal Kcal, decimal ProteinaG, decimal CarbohidratosG, decimal GrasaG);

/// <summary>Fuente de composición de alimentos (catálogo local, API externa o ambas).</summary>
public interface ICatalogoAlimentos
{
    Task<Composicion?> BuscarAsync(string alimentoId, CancellationToken ct);
}

/// <summary>
/// Catálogo local embebido. Los valores son APROXIMADOS y solo sirven para la demostración;
/// en producción se reemplazan por la Tabla de Composición de Alimentos Colombianos (ICBF)
/// cargada desde una fuente versionada.
/// </summary>
public sealed class CatalogoLocal : ICatalogoAlimentos
{
    private static readonly IReadOnlyDictionary<string, Composicion> Datos = new Dictionary<string, Composicion>
    {
        ["arroz_blanco_cocido"] = new(130m, 2.7m, 28.0m, 0.3m),
        ["pechuga_pollo_asada"] = new(165m, 31.0m, 0.0m, 3.6m),
        ["huevo_cocido"] = new(155m, 12.6m, 1.1m, 10.6m),
        ["frijol_rojo_cocido"] = new(127m, 8.7m, 22.8m, 0.5m),
        ["arepa_maiz_blanco"] = new(219m, 4.5m, 45.0m, 2.0m),
        ["platano_maduro_cocido"] = new(122m, 1.3m, 32.0m, 0.4m),
        ["aguacate"] = new(160m, 2.0m, 8.5m, 14.7m),
        ["ensalada_verde"] = new(17m, 1.2m, 3.3m, 0.2m),
        ["leche_entera"] = new(61m, 3.2m, 4.8m, 3.3m),
        ["pan_blanco"] = new(265m, 9.0m, 49.0m, 3.2m),
        ["gaseosa_azucarada"] = new(42m, 0.0m, 10.6m, 0.0m),
    };

    public Task<Composicion?> BuscarAsync(string alimentoId, CancellationToken ct) =>
        Task.FromResult(Datos.TryGetValue(alimentoId, out var c) ? c : null);
}

/// <summary>
/// Calcula calorías y macronutrientes de una comida. Si un alimento no se reconoce,
/// NO falla: lo reporta en AlimentosNoReconocidos y sigue (degradación elegante).
/// El nutricionista ve esos ítems marcados para revisión manual.
/// </summary>
public sealed class EstimadorNutricional(ICatalogoAlimentos catalogo)
{
    public async Task<EstimacionNutricional> EstimarAsync(IReadOnlyList<ItemComida> items, CancellationToken ct)
    {
        decimal kcal = 0, proteina = 0, carbohidratos = 0, grasa = 0;
        var desconocidos = new List<string>();

        foreach (var item in items)
        {
            var c = await catalogo.BuscarAsync(item.AlimentoId, ct);
            if (c is null)
            {
                desconocidos.Add(item.AlimentoId);
                continue;
            }

            var factor = item.Gramos / 100m;
            kcal += c.Kcal * factor;
            proteina += c.ProteinaG * factor;
            carbohidratos += c.CarbohidratosG * factor;
            grasa += c.GrasaG * factor;
        }

        return new EstimacionNutricional(
            Math.Round(kcal, 1), Math.Round(proteina, 1),
            Math.Round(carbohidratos, 1), Math.Round(grasa, 1), desconocidos);
    }
}
