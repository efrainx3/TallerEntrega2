#!/usr/bin/env bash
# Despliegue canary de las funciones cuyo código o configuración cambió.
#   ./pipeline/canary.sh <salidas-terraform.json>
#
# Para cada función compara la versión del alias "vivo" con la última publicada. Si
# difieren, crea un despliegue de CodeDeploy (configuración del grupo: 10 % durante
# 5 minutos y luego 100 %) con la prueba de humo como hook BeforeAllowTraffic.
# Mientras dura, informa cada 30 s el reparto de tráfico del alias. Termina con
# código 1 si algún despliegue falla o se revierte.
set -euo pipefail
salidas="$1"
app=$(jq -r '.CODEDEPLOY.value.aplicacion' "$salidas")
hook=$(jq -r '.CODEDEPLOY.value.hook' "$salidas")

declare -A despliegues=()
for funcion in $(jq -r '.VERSIONES.value | keys[]' "$salidas"); do
  destino=$(jq -r --arg f "$funcion" '.VERSIONES.value[$f]' "$salidas")
  actual=$(aws lambda get-alias --function-name "$funcion" --name vivo --query FunctionVersion --output text)
  if [[ "$actual" == "$destino" ]]; then
    echo "= $funcion: alias vivo ya está en la versión $destino (sin cambios)"
    continue
  fi
  grupo=$(jq -r --arg f "$funcion" '.CODEDEPLOY.value.grupos[$f]' "$salidas")
  appspec=$(jq -cn --arg f "$funcion" --arg a "$actual" --arg d "$destino" --arg h "$hook" '{
    version: 0.0,
    Resources: [{ funcion: { Type: "AWS::Lambda::Function",
      Properties: { Name: $f, Alias: "vivo", CurrentVersion: $a, TargetVersion: $d } } }],
    Hooks: [{ BeforeAllowTraffic: $h }]
  }')
  revision=$(jq -cn --arg c "$appspec" '{revisionType: "AppSpecContent", appSpecContent: {content: $c}}')
  id=$(aws deploy create-deployment --application-name "$app" --deployment-group-name "$grupo" \
        --revision "$revision" --description "funcion=$funcion vigente=$actual destino=$destino commit=${GITHUB_SHA:-local}" \
        --query deploymentId --output text)
  echo "> $funcion: canary v$actual -> v$destino ($id)"
  despliegues[$funcion]=$id
done

if [[ ${#despliegues[@]} -eq 0 ]]; then
  echo "No hay versiones nuevas que desplegar."
  exit 0
fi

fallos=0
pendientes=("${!despliegues[@]}")
while [[ ${#pendientes[@]} -gt 0 ]]; do
  sleep 30
  siguientes=()
  for funcion in "${pendientes[@]}"; do
    id=${despliegues[$funcion]}
    estado=$(aws deploy get-deployment --deployment-id "$id" --query deploymentInfo.status --output text)
    reparto=$(aws lambda get-alias --function-name "$funcion" --name vivo \
      --query '[FunctionVersion, RoutingConfig.AdditionalVersionWeights]' --output json | jq -c .)
    echo "$(date -u +%H:%M:%S) $funcion $estado alias=$reparto"
    case "$estado" in
      Succeeded) ;;
      Failed|Stopped)
        fallos=1
        aws deploy get-deployment --deployment-id "$id" \
          --query 'deploymentInfo.{estado:status,error:errorInformation,rollback:rollbackInfo}' --output json ;;
      *) siguientes+=("$funcion") ;;
    esac
  done
  pendientes=("${siguientes[@]}")
done

echo "Resumen:"
for funcion in "${!despliegues[@]}"; do
  aws deploy get-deployment --deployment-id "${despliegues[$funcion]}" \
    --query "deploymentInfo.[deploymentId,status,description]" --output text
done
exit $fallos
