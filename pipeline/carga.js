// Prueba de carga del diario con k6: mide p50/p95/p99 de extremo a extremo (API Gateway
// + autorizador + Lambda + DynamoDB) dentro de los límites de protección del ambiente.
//
//   k6 run -e API_URL=... -e TOKENS=t1,t2,... --summary-export resumen.json pipeline/carga.js
//
// El WAF limita cada token a 300 peticiones y cada IP a 3.000 cada 5 minutos, y toda la
// carga sale de un solo runner (una IP). Por eso el perfil reparte las peticiones entre
// varios pacientes sintéticos y se queda en ~8 peticiones/s: mide latencia real en vez
// de medir el bloqueo del WAF (que se evidenció en una corrida anterior a 36/s con un
// solo token: 86 % de respuestas 429 del WAF).
import http from 'k6/http';
import exec from 'k6/execution';
import { check } from 'k6';
import { uuidv4 } from 'https://jslib.k6.io/k6-utils/1.4.0/index.js';

const API = __ENV.API_URL;
const TOKENS = __ENV.TOKENS.split(',');

export const options = {
  summaryTrendStats: ['avg', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'],
  // Objetivos alineados con los SLO: si no se cumplen, el job falla.
  thresholds: {
    'http_req_duration{ruta:consultar}': ['p(95)<800', 'p(99)<1500'],
    'http_req_duration{ruta:registrar}': ['p(95)<800', 'p(99)<1500'],
    http_req_failed: ['rate<0.01'],
    checks: ['rate>0.99'],
  },
  scenarios: {
    consultar: {
      executor: 'ramping-arrival-rate', exec: 'consultar', startRate: 1, timeUnit: '1s',
      preAllocatedVUs: 10, maxVUs: 30,
      stages: [{ target: 6, duration: '60s' }, { target: 6, duration: '180s' }, { target: 0, duration: '30s' }],
    },
    registrar: {
      executor: 'ramping-arrival-rate', exec: 'registrar', startRate: 1, timeUnit: '1s',
      preAllocatedVUs: 5, maxVUs: 15,
      stages: [{ target: 2, duration: '60s' }, { target: 2, duration: '180s' }, { target: 0, duration: '30s' }],
    },
  },
};

// Reparto uniforme de las peticiones entre los pacientes sintéticos.
function cabeceras() {
  const token = TOKENS[exec.scenario.iterationInTest % TOKENS.length];
  return { Authorization: token, 'Content-Type': 'application/json' };
}

function ahoraBogota() {
  const d = new Date(Date.now() - 5 * 3600 * 1000 - 60 * 1000); // un minuto atrás
  return d.toISOString().replace('Z', '-05:00').replace(/\.\d+/, '');
}

export function consultar() {
  const r = http.get(`${API}/v1/comidas`, { headers: cabeceras(), tags: { ruta: 'consultar' } });
  check(r, { 'consulta 200': (x) => x.status === 200 });
}

export function registrar() {
  const cuerpo = JSON.stringify({
    tipoComida: 'refrigerio', consumidaEn: ahoraBogota(),
    items: [{ alimentoId: 'huevo_cocido', gramos: 50 }, { alimentoId: 'arepa_maiz_blanco', gramos: 60 }],
  });
  const r = http.post(`${API}/v1/comidas`, cuerpo, {
    headers: { ...cabeceras(), 'Idempotency-Key': uuidv4() }, tags: { ruta: 'registrar' },
  });
  check(r, { 'registro 201': (x) => x.status === 201 });
}
