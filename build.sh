#!/usr/bin/env bash
# Compila, prueba y empaqueta las funciones Lambda.
# Resultado: artefactos/nutrivia-diario.zip (lo consume Terraform) y artefactos/pruebas/*.trx
set -euo pipefail
cd "$(dirname "$0")"

rm -rf artefactos && mkdir -p artefactos

echo "==> Restaurando con archivo de bloqueo (reproducible)"
dotnet restore NutriVia.Serverless.slnx

echo "==> Pruebas unitarias"
dotnet test NutriVia.Serverless.slnx -c Release --no-restore \
  --logger "trx;LogFileName=resultados.trx" --logger "console;verbosity=normal" \
  --results-directory artefactos/pruebas

echo "==> Publicación para Lambda (dotnet10, arm64, ReadyToRun)"
dotnet publish src/NutriVia.Diario.Funciones/NutriVia.Diario.Funciones.csproj \
  -c Release -r linux-arm64 --self-contained false -o artefactos/publicar

echo "==> Empaquetado"
if command -v zip >/dev/null 2>&1; then
  (cd artefactos/publicar && zip -qr ../nutrivia-diario.zip .)
else
  # Windows (Git Bash) no trae zip: el bsdtar de Windows genera el .zip con -a.
  # Ruta explícita: el tar.exe de Git Bash es GNU tar, que ignora -a y crea un .tar.
  (cd artefactos/publicar && "${SYSTEMROOT:-C:/Windows}/System32/tar.exe" -a -c -f ../nutrivia-diario.zip *)
fi
ls -lh artefactos/nutrivia-diario.zip
