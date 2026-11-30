"""Valida el mínimo privilegio de los roles desplegados, ANTES de mover tráfico.

Para cada rol nutrivia-dev-* (menos los del pipeline):
  1. Debe llevar el límite de permisos del proyecto.
  2. IAM Access Analyzer (validate-policy) revisa sus políticas inline y su política de
     confianza: cualquier hallazgo ERROR o SECURITY_WARNING detiene el pipeline.
  3. IAM Access Analyzer (check-access-not-granted) comprueba con razonamiento
     automatizado que la política NO concede acciones prohibidas para ese rol
     (p. ej., la función de consulta no puede escribir en la tabla).

    python pipeline/validar_minimo_privilegio.py <prefijo> <arn-limite>
"""
import json
import os
import sys
import urllib.parse

import boto3

prefijo, limite = sys.argv[1], sys.argv[2]
iam = boto3.client("iam")
aa = boto3.client("accessanalyzer")

ESCALADA = ["iam:CreateRole", "iam:PassRole", "iam:AttachRolePolicy", "iam:PutRolePolicy", "sts:AssumeRole"]
# Acciones que cada rol NO debe tener (además de las de escalada de privilegios).
PROHIBIDO = {
    "fn-registrar": ["dynamodb:Query", "dynamodb:UpdateItem", "dynamodb:DeleteItem", "s3:PutObject", "events:PutEvents"],
    "fn-consultar": ["dynamodb:PutItem", "dynamodb:UpdateItem", "dynamodb:DeleteItem", "s3:PutObject", "events:PutEvents"],
    "fn-url-foto": ["dynamodb:GetItem", "dynamodb:Query", "dynamodb:PutItem", "s3:GetObject", "s3:DeleteObject"],
    "fn-procesar": ["dynamodb:PutItem", "dynamodb:DeleteItem", "s3:PutObject", "s3:DeleteObject"],
    "pipe-comidas": ["dynamodb:GetItem", "dynamodb:Query", "dynamodb:PutItem", "lambda:InvokeFunction"],
    "hook-prueba-humo": ["dynamodb:PutItem", "dynamodb:Query", "s3:PutObject", "codedeploy:CreateDeployment"],
}

def documento(valor):
    return valor if isinstance(valor, str) else json.dumps(valor)

filas, fallos = [], 0
roles = [r for p in iam.get_paginator("list_roles").paginate() for r in p["Roles"]
         if r["RoleName"].startswith(prefijo) and "-gha-" not in r["RoleName"]]

for rol in sorted(roles, key=lambda r: r["RoleName"]):
    nombre = rol["RoleName"]
    corto = nombre.removeprefix(prefijo)
    detalle = iam.get_role(RoleName=nombre)["Role"]
    resultado = []

    if detalle.get("PermissionsBoundary", {}).get("PermissionsBoundaryArn") != limite:
        resultado.append("SIN LÍMITE DE PERMISOS")

    politicas = {"confianza": (documento(detalle["AssumeRolePolicyDocument"]), "RESOURCE_POLICY")}
    for p in iam.list_role_policies(RoleName=nombre)["PolicyNames"]:
        doc = iam.get_role_policy(RoleName=nombre, PolicyName=p)["PolicyDocument"]
        politicas[p] = (documento(doc), "IDENTITY_POLICY")

    for p, (doc, tipo) in politicas.items():
        extra = {"validatePolicyResourceType": "AWS::IAM::AssumeRolePolicyDocument"} if tipo == "RESOURCE_POLICY" else {}
        hallazgos = aa.validate_policy(policyDocument=doc, policyType=tipo, locale="ES", **extra)["findings"]
        graves = [h for h in hallazgos if h["findingType"] in ("ERROR", "SECURITY_WARNING")]
        if graves:
            resultado.append(f"{p}: " + "; ".join(h["issueCode"] for h in graves))

        if tipo == "IDENTITY_POLICY":
            acciones = ESCALADA + PROHIBIDO.get(corto, [])
            r = aa.check_access_not_granted(policyDocument=doc, policyType="IDENTITY_POLICY",
                                            access=[{"actions": acciones}])
            if r["result"] != "PASS":
                resultado.append(f"{p}: concede acciones prohibidas ({r.get('message', '')})")

    ok = not resultado
    fallos += 0 if ok else 1
    filas.append((nombre, len(politicas) - 1, "PASA" if ok else "FALLA: " + " | ".join(resultado)))

ancho = max(len(f[0]) for f in filas)
print(f"{'Rol'.ljust(ancho)}  Inline  Resultado")
for nombre, n, res in filas:
    print(f"{nombre.ljust(ancho)}  {n:>6}  {res}")

if os.environ.get("GITHUB_STEP_SUMMARY"):
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as s:
        s.write("### Mínimo privilegio (IAM Access Analyzer)\n\n| Rol | Políticas inline | Resultado |\n|---|---|---|\n")
        for nombre, n, res in filas:
            s.write(f"| {nombre} | {n} | {res} |\n")

sys.exit(1 if fallos else 0)
