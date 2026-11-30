"""Hook BeforeAllowTraffic de CodeDeploy: prueba de humo de la versión nueva.

CodeDeploy invoca este hook ANTES de enviar tráfico a la versión nueva. El hook lee
del AppSpec qué función y qué versión se van a desplegar, invoca esa versión
directamente (no el alias, así que ningún paciente la ve todavía) con un evento
sintético y compara la respuesta con la esperada. Si algo falla, informa "Failed" y
CodeDeploy cancela el despliegue sin mover ni un 1 % del tráfico.

Los eventos no escriben datos: consultar lee el día de un paciente sintético y las
demás rutas se prueban por su camino de validación (400), que ejercita el arranque,
la configuración y la deserialización sin tocar la tabla.
"""
import json
import os
import uuid

import boto3

lambda_client = boto3.client("lambda")
codedeploy = boto3.client("codedeploy")

PREFIJO = os.environ["PREFIJO_FUNCIONES"]  # p. ej. "nutrivia-dev-"

CLAIMS = {
    "sub": "00000000-0000-4000-8000-0000000000aa",
    "cognito:groups": "paciente",
    "custom:clinica_id": "prueba-humo",
}


def _evento_api(metodo, ruta, cuerpo=None, query=None, cabeceras=None):
    return {
        "httpMethod": metodo,
        "path": ruta,
        "resource": ruta,
        "headers": cabeceras or {},
        "queryStringParameters": query,
        "body": cuerpo,
        "requestContext": {"requestId": f"humo-{uuid.uuid4()}", "authorizer": {"claims": CLAIMS}},
    }


# Caso de prueba por función: evento sintético y código HTTP esperado (None = no es API).
CASOS = {
    "consultar": (_evento_api("GET", "/v1/comidas"), 200),
    "registrar": (
        _evento_api("POST", "/v1/comidas", cuerpo="{}", cabeceras={"Idempotency-Key": str(uuid.uuid4())}),
        400,
    ),
    "url-foto": (_evento_api("POST", "/v1/comidas/fotos", cuerpo='{"contentType":"text/plain"}'), 400),
    "procesar": ({"Records": []}, None),
}


def _objetivo(deployment_id):
    """Función y versión destino del despliegue.

    GetDeployment no devuelve el contenido del AppSpec (solo su hash), así que el
    pipeline las escribe en la descripción con un formato fijo:
    "funcion=<nombre> vigente=<n> destino=<n> commit=<sha>".
    """
    info = codedeploy.get_deployment(deploymentId=deployment_id)["deploymentInfo"]
    campos = dict(par.split("=", 1) for par in info.get("description", "").split() if "=" in par)
    return campos["funcion"], campos["destino"]


def _probar(funcion, version):
    clave = funcion.removeprefix(PREFIJO)
    evento, esperado = CASOS[clave]
    r = lambda_client.invoke(FunctionName=funcion, Qualifier=str(version), Payload=json.dumps(evento).encode())
    cuerpo = json.loads(r["Payload"].read() or b"{}")
    if r.get("FunctionError"):
        return False, f"la versión {version} lanzó un error no controlado: {cuerpo.get('errorMessage')}"
    if esperado is not None and cuerpo.get("statusCode") != esperado:
        return False, f"se esperaba HTTP {esperado} y la versión {version} respondió {cuerpo.get('statusCode')}"
    return True, f"versión {version} OK (HTTP {cuerpo.get('statusCode', 'n/a')})"


def handler(event, _context):
    estado, detalle = "Failed", ""
    try:
        funcion, version = _objetivo(event["DeploymentId"])
        ok, detalle = _probar(funcion, version)
        estado = "Succeeded" if ok else "Failed"
    except Exception as ex:  # cualquier fallo del hook bloquea el despliegue
        detalle = f"error en la prueba de humo: {ex}"
    print(json.dumps({"deploymentId": event["DeploymentId"], "estado": estado, "detalle": detalle}))
    codedeploy.put_lifecycle_event_hook_execution_status(
        deploymentId=event["DeploymentId"],
        lifecycleEventHookExecutionId=event["LifecycleEventHookExecutionId"],
        status=estado,
    )
    return {"estado": estado, "detalle": detalle}
