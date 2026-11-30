"""Tráfico sintético contra el alias "vivo" mientras dura el canary.

Invoca el alias de consultar (como lo haría API Gateway, con los claims de un paciente
sintético) unas 4 veces por segundo hasta que exista el archivo de parada o pase el
tiempo máximo. Lambda reparte cada invocación del alias según los pesos del canary,
así que la respuesta trae la versión que la atendió (ExecutedVersion): el resumen
muestra cuánto tráfico recibió cada versión y cuántos errores dio cada una.

    python pipeline/trafico_canary.py <funcion> <archivo-parada> [segundos-max]
"""
import collections
import datetime
import json
import os
import sys
import time
import uuid
from concurrent.futures import ThreadPoolExecutor

import boto3

funcion, parada = sys.argv[1], sys.argv[2]
maximo = int(sys.argv[3]) if len(sys.argv) > 3 else 900
cliente = boto3.client("lambda")
hoy = (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=5)).date().isoformat()

def evento():
    return {
        "httpMethod": "GET", "path": "/v1/comidas", "resource": "/v1/comidas", "headers": {},
        # La mitad de las consultas piden una fecha explícita, la otra mitad el día de hoy.
        "queryStringParameters": {"fecha": hoy} if uuid.uuid4().int % 2 else None,
        "requestContext": {"requestId": f"canary-{uuid.uuid4()}", "authorizer": {"claims": {
            "sub": "00000000-0000-4000-8000-0000000000bb", "cognito:groups": "paciente",
            "custom:clinica_id": "trafico-sintetico"}}},
    }

def invocar(_):
    r = cliente.invoke(FunctionName=funcion, Qualifier="vivo", Payload=json.dumps(evento()).encode())
    cuerpo = json.loads(r["Payload"].read() or b"{}")
    error = bool(r.get("FunctionError")) or cuerpo.get("statusCode", 200) >= 500
    return r.get("ExecutedVersion", "?"), error

totales, errores = collections.Counter(), collections.Counter()
inicio = time.time()
with ThreadPoolExecutor(max_workers=4) as hilos:
    while not os.path.exists(parada) and time.time() - inicio < maximo:
        for version, error in hilos.map(invocar, range(4)):
            totales[version] += 1
            errores[version] += error
        time.sleep(1)

print(f"Tráfico sintético contra {funcion}:vivo durante {time.time() - inicio:.0f} s")
for version in sorted(totales, key=lambda v: int(v) if v.isdigit() else 0):
    print(f"  versión {version}: {totales[version]} invocaciones "
          f"({100 * totales[version] / sum(totales.values()):.1f} %), {errores[version]} errores")
