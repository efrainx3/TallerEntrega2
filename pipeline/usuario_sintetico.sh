#!/usr/bin/env bash
# Crea (o borra) N pacientes SINTÉTICOS efímeros para la prueba de carga y deja sus ID
# tokens, separados por comas, en $RUNNER_TEMP/tokens-carga (solo legible por el runner;
# enmascarados en los logs).
#   ./pipeline/usuario_sintetico.sh crear  <user-pool-id> <client-id> <prefijo-correo> <n>
#   ./pipeline/usuario_sintetico.sh borrar <user-pool-id> <prefijo-correo> <n>
#
# Las contraseñas se generan al azar en el runner, no se imprimen ni se guardan, y los
# usuarios se borran al final del job (también si la prueba falla).
set -euo pipefail
accion="$1"; pool="$2"

if [[ "$accion" == "borrar" ]]; then
  prefijo="$3"; n="$4"
  for i in $(seq 1 "$n"); do
    aws cognito-idp admin-delete-user --user-pool-id "$pool" --username "$prefijo-$i@example.com" 2>/dev/null || true
  done
  echo "Pacientes sintéticos $prefijo-1..$n borrados."
  exit 0
fi

cliente="$3"; prefijo="$4"; n="$5"
tokens=""
for i in $(seq 1 "$n"); do
  correo="$prefijo-$i@example.com"
  clave="$(openssl rand -base64 30 | tr -d '/+=' | cut -c1-24)Aa9"
  echo "::add-mask::$clave"
  aws cognito-idp admin-create-user --user-pool-id "$pool" --username "$correo" --message-action SUPPRESS \
    --user-attributes Name=email,Value="$correo" Name=email_verified,Value=true Name=custom:clinica_id,Value=clinica-carga \
    --query 'User.Username' --output text >/dev/null
  aws cognito-idp admin-set-user-password --user-pool-id "$pool" --username "$correo" --password "$clave" --permanent
  aws cognito-idp admin-add-user-to-group --user-pool-id "$pool" --username "$correo" --group-name paciente
  token=$(aws cognito-idp initiate-auth --client-id "$cliente" --auth-flow USER_PASSWORD_AUTH \
    --auth-parameters USERNAME="$correo",PASSWORD="$clave" --query 'AuthenticationResult.IdToken' --output text)
  unset clave
  echo "::add-mask::$token"
  tokens="${tokens:+$tokens,}$token"
done
umask 077
printf '%s' "$tokens" > "${RUNNER_TEMP:-/tmp}/tokens-carga"
echo "$n pacientes sintéticos creados en el grupo paciente."
