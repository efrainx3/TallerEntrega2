#!/usr/bin/env bash
# Empaqueta una carpeta en un .zip determinista y escribe su SHA-256.
#   ./empaquetar.sh <carpeta> <destino.zip>
# Orden de archivos estable y fechas fijas (SOURCE_DATE_EPOCH = fecha del último commit).
set -euo pipefail
origen="$1"
destino="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-$(git log -1 --format=%ct 2>/dev/null || echo 315532800)}"

echo "==> Empaquetado determinista (SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH)"
rm -f "$destino"
(
  cd "$origen"
  find . -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
  if command -v zip >/dev/null 2>&1; then
    # -X sin atributos extra, -D sin entradas de carpeta, lista ordenada.
    find . -type f | LC_ALL=C sort | zip -X -D -q "$destino" -@
  else
    # Windows (Git Bash) no trae zip: el bsdtar de Windows genera el .zip con -a.
    "${SYSTEMROOT:-C:/Windows}/System32/tar.exe" -a -c -f "$destino" *
  fi
)
(cd "$(dirname "$destino")" && sha256sum "$(basename "$destino")" | tee "$(basename "$destino").sha256")
ls -lh "$destino"
