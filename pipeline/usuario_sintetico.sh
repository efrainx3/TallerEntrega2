#!/usr/bin/env bash
# Crea (o borra) un paciente SINTÉTICO efímero para la prueba de carga y deja su ID token
# en $RUNNER_TEMP/token-carga (solo legible por el runner; enmascarado en los logs).
#   ./pipeline/usuario_sintetico.sh crear  <user-pool-id> <client-id> <correo>
#   ./pipeline/usuario_sintetico.sh borrar <user-pool-id> <correo>
#
# La contraseña se genera al azar en el runner, no se imprime ni se guarda, y el usuario
# se borra al final del job (también si la prueba falla).
set -euo pipefail
accion="$1"; pool="$2"

if [[ "$accion" == "borrar" ]]; then
  aws cognito-idp admin-delete-user --user-pool-id "$pool" --username "$3" || true
  echo "Usuario sintético $3 borrado."
  exit 0
fi

cliente="$3"; correo="$4"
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
umask 077
printf '%s' "$token" > "${RUNNER_TEMP:-/tmp}/token-carga"
echo "Usuario sintético $correo creado en el grupo paciente."
