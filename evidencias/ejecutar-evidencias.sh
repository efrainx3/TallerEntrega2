#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# Protocolo de evidencia funcional (sección 8 del documento).
# Ejecuta cada caso contra el ambiente dev desplegado y guarda la salida en
# evidencias/salida/<caso>.txt para tomar las capturas.
#
# Requisitos: aws CLI v2 con un perfil de dev, curl, jq.
# Variables (las imprime "terraform output" de environments/dev):
#   API_URL           URL base de la API (sin barra final)
#   CLIENT_ID         App client de Cognito con USER_PASSWORD_AUTH habilitado (solo en dev)
#   USUARIO_PRUEBA    Usuario de prueba del grupo "paciente" (datos sintéticos)
#   TABLA             Tabla DynamoDB del diario
#   COLA_COMIDAS_URL  URL de la cola de comidas
#   DLQ_COMIDAS_URL   URL de la DLQ de comidas
#   FN_PROCESAR       Nombre de la función procesar
# La contraseña se pide por teclado y no se guarda en ningún archivo.
# ------------------------------------------------------------------------------
set -euo pipefail
: "${API_URL:?}" "${CLIENT_ID:?}" "${USUARIO_PRUEBA:?}" "${TABLA:?}" "${COLA_COMIDAS_URL:?}" "${DLQ_COMIDAS_URL:?}" "${FN_PROCESAR:?}"

SALIDA="$(dirname "$0")/salida"; mkdir -p "$SALIDA"
# Hora de Bogotá (UTC-5 fijo, sin horario de verano). Se calcula desde UTC porque
# en Git Bash (Windows) date ignora TZ=America/Bogota y devuelve la hora UTC.
HOY=$(date -u -d '-5 hours' +%F)
AHORA=$(date -u -d '-5 hours' +%FT%T-05:00)

registrar() { # $1 = archivo de salida, $2 = clave, $3 = cuerpo
  curl -s -i -X POST "$API_URL/v1/comidas" -H "Authorization: $TOKEN" -H "Content-Type: application/json" \
       -H "Idempotency-Key: $2" -d "$3" | tee "$SALIDA/$1.txt"
  echo
}

read -r -s -p "Contraseña de $USUARIO_PRUEBA: " CLAVE; echo
TOKEN=$(aws cognito-idp initiate-auth --auth-flow USER_PASSWORD_AUTH --client-id "$CLIENT_ID" \
        --auth-parameters "USERNAME=$USUARIO_PRUEBA,PASSWORD=$CLAVE" --query 'AuthenticationResult.IdToken' --output text)
unset CLAVE
SUB=$(echo "$TOKEN" | cut -d. -f2 | tr '_-' '/+' | jq -Rr '@base64d | fromjson | .sub')
echo "Paciente de prueba (sub): $SUB"

echo "== E01 Sin token -> 401 (lo rechaza el autorizador Cognito sin invocar Lambda)"
curl -s -i "$API_URL/v1/comidas" | tee "$SALIDA/E01-sin-token.txt" | head -1

echo "== E02 Cuerpo inválido -> 400 (validación JSON Schema en API Gateway)"
curl -s -i -X POST "$API_URL/v1/comidas" -H "Authorization: $TOKEN" -H "Content-Type: application/json" \
     -H "Idempotency-Key: $(uuidgen)" -d '{"tipoComida":"merienda","items":[]}' | tee "$SALIDA/E02-cuerpo-invalido.txt" | head -1

CLAVE_IDEM=$(uuidgen)
CUERPO=$(jq -nc --arg t "$AHORA" '{tipoComida:"almuerzo",consumidaEn:$t,items:[{alimentoId:"arroz_blanco_cocido",gramos:150},{alimentoId:"pechuga_pollo_asada",gramos:120},{alimentoId:"ensalada_verde",gramos:80}],notas:null,fotoKey:null}')

echo "== E03 Registro válido -> 201"
registrar E03-registro-valido "$CLAVE_IDEM" "$CUERPO"
COMIDA_ID=$(tail -1 "$SALIDA/E03-registro-valido.txt" | jq -r .comidaId)

echo "== E04 Reintento con la MISMA clave y el MISMO cuerpo -> 201 con el mismo comidaId e Idempotent-Replayed"
registrar E04-reintento-idempotente "$CLAVE_IDEM" "$CUERPO"

echo "== E05 MISMA clave con OTRO cuerpo -> 422"
registrar E05-clave-reutilizada "$CLAVE_IDEM" "$(echo "$CUERPO" | jq -c '.items[0].gramos=300')"

echo "== E06 Procesamiento asíncrono: tras unos segundos la comida pasa a PROCESADA"
sleep 15
curl -s "$API_URL/v1/comidas?fecha=$HOY" -H "Authorization: $TOKEN" | jq . | tee "$SALIDA/E06-consulta-procesada.txt"

echo "== E07 URL prefirmada y subida directa a S3"
URL_JSON=$(curl -s -X POST "$API_URL/v1/comidas/fotos" -H "Authorization: $TOKEN" -H "Content-Type: application/json" -d '{"contentType":"image/jpeg"}')
echo "$URL_JSON" | jq 'del(.urlSubida)' | tee "$SALIDA/E07-url-foto.txt"
head -c 2048 /dev/urandom > /tmp/foto-prueba.jpg
curl -s -o /dev/null -w "PUT a S3 -> HTTP %{http_code}\n" -X PUT -H "Content-Type: image/jpeg" \
     --data-binary @/tmp/foto-prueba.jpg "$(echo "$URL_JSON" | jq -r .urlSubida)" | tee -a "$SALIDA/E07-url-foto.txt"

echo "== E08 Alerta de adherencia: meta baja + comida grande -> un evento AlertaAdherencia"
aws dynamodb put-item --table-name "$TABLA" --item "{\"pk\":{\"S\":\"PAC#$SUB\"},\"sk\":{\"S\":\"META\"},\"tipoRegistro\":{\"S\":\"META\"},\"kcalDiaria\":{\"N\":\"600\"},\"toleranciaPorcentaje\":{\"N\":\"10\"}}"
registrar E08-comida-grande "$(uuidgen)" "$(jq -nc --arg t "$AHORA" '{tipoComida:"cena",consumidaEn:$t,items:[{alimentoId:"pan_blanco",gramos:200},{alimentoId:"gaseosa_azucarada",gramos:600}]}')"
sleep 20
aws logs filter-log-events --log-group-name "/aws/lambda/$FN_PROCESAR" --start-time $(( ($(date +%s) - 300) * 1000 )) \
    --filter-pattern '"Alerta de adherencia publicada"' --query 'events[].message' --output text | tee -a "$SALIDA/E08-comida-grande.txt"

echo "== E09 Mensaje venenoso -> error PERMANENTE -> DLQ con motivo (sin reintentos)"
aws sqs send-message --queue-url "$COLA_COMIDAS_URL" --message-body '{"esto":"no es un evento válido"}' > /dev/null
sleep 20
aws sqs receive-message --queue-url "$DLQ_COMIDAS_URL" --message-attribute-names All --max-number-of-messages 1 \
    | jq '.Messages[0] | {Body, motivo: .MessageAttributes.motivo.StringValue, clasificacion: .MessageAttributes.clasificacion.StringValue}' \
    | tee "$SALIDA/E09-mensaje-venenoso.txt"

echo "== E10 Evento duplicado -> se procesa una sola vez (resumen sin doble suma)"
ANTES=$(curl -s "$API_URL/v1/comidas?fecha=$HOY" -H "Authorization: $TOKEN" | jq '.resumen.kcal')
EVENTO=$(aws dynamodb query --table-name "$TABLA" --key-condition-expression "pk = :pk AND begins_with(sk, :c)" \
  --expression-attribute-values "{\":pk\":{\"S\":\"PAC#$SUB\"},\":c\":{\"S\":\"COMIDA#$HOY\"}}" --max-items 1 \
  | jq -c --arg f "$HOY" '.Items[0] | {tipo:"ComidaRegistrada",version:1,eventoId:"reenvio-manual",pk:.pk.S,sk:.sk.S,pacienteId:.pacienteId.S,comidaId:.comidaId.S,fecha:$f}')
aws sqs send-message --queue-url "$COLA_COMIDAS_URL" --message-body "$EVENTO" > /dev/null
aws sqs send-message --queue-url "$COLA_COMIDAS_URL" --message-body "$EVENTO" > /dev/null
sleep 20
DESPUES=$(curl -s "$API_URL/v1/comidas?fecha=$HOY" -H "Authorization: $TOKEN" | jq '.resumen.kcal')
echo "kcal del día antes: $ANTES | después de reenviar el evento 2 veces: $DESPUES" | tee "$SALIDA/E10-evento-duplicado.txt"

echo "== E11 Ráfaga de 400 peticiones con 50 en paralelo -> respuestas 429 por throttling"
seq 400 | xargs -P 50 -I{} curl -s -o /dev/null -w "%{http_code}\n" "$API_URL/v1/comidas?fecha=$HOY" -H "Authorization: $TOKEN" \
  | sort | uniq -c | tee "$SALIDA/E11-rafaga-throttling.txt"

echo "Listo. Salidas en $SALIDA"
