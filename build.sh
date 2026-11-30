#!/usr/bin/env bash
# Compila, prueba y empaqueta las funciones Lambda.
# Resultado: artefactos/nutrivia-diario.zip (lo consume Terraform), su SHA-256 y
# artefactos/pruebas/*.trx
#
# Build reproducible: dependencias bloqueadas (packages.lock.json, modo estricto en CI),
# compilación determinista (Directory.Build.props) y .zip con orden y fechas fijas, de
# modo que el mismo commit produce el mismo paquete byte a byte.
set -euo pipefail
cd "$(dirname "$0")"

rm -rf artefactos && mkdir -p artefactos

echo "==> Restaurando con archivo de bloqueo (en CI falla si algo no coincide)"
dotnet restore NutriVia.Serverless.slnx

echo "==> Pruebas unitarias"
dotnet test NutriVia.Serverless.slnx -c Release --no-restore \
  --logger "trx;LogFileName=resultados.trx" --logger "console;verbosity=normal" \
  --results-directory artefactos/pruebas

echo "==> Publicación para Lambda (dotnet10, arm64, ReadyToRun)"
dotnet publish src/NutriVia.Diario.Funciones/NutriVia.Diario.Funciones.csproj \
  -c Release -r linux-arm64 --self-contained false -o artefactos/publicar

./empaquetar.sh artefactos/publicar artefactos/nutrivia-diario.zip
