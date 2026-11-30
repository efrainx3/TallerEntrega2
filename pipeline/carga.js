// Prueba de carga del diario con k6: mide p50/p95/p99 de extremo a extremo (API Gateway
// + autorizador + Lambda + DynamoDB) y hace crecer la concurrencia de Lambda y la cola.
//
//   k6 run -e API_URL=... -e TOKEN=... --summary-export resumen.json pipeline/carga.js
//
// Perfil (dev): las consultas suben de 5 a 30 por segundo y se sostienen; los registros
// suben de 1 a 6 por segundo. Queda por debajo del límite de la etapa de dev (50 rps)
// para medir latencia, no throttling.
import http from 'k6/http';
import { check } from 'k6';
import { uuidv4 } from 'https://jslib.k6.io/k6-utils/1.4.0/index.js';

const API = __ENV.API_URL;
const cabeceras = { Authorization: __ENV.TOKEN, 'Content-Type': 'application/json' };

export const options = {
  summaryTrendStats: ['avg', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'],
  // Objetivos alineados con los SLO: si no se cumplen, el job falla.
  thresholds: {
    'http_req_duration{ruta:consultar}': ['p(95)<800', 'p(99)<1500'],
    'http_req_duration{ruta:registrar}': ['p(95)<800', 'p(99)<1500'],
    http_req_failed: ['rate<0.01'],
  },
  scenarios: {
    consultar: {
      executor: 'ramping-arrival-rate', exec: 'consultar', startRate: 5, timeUnit: '1s',
      preAllocatedVUs: 20, maxVUs: 60,
      stages: [{ target: 30, duration: '90s' }, { target: 30, duration: '120s' }, { target: 0, duration: '30s' }],
    },
    registrar: {
      executor: 'ramping-arrival-rate', exec: 'registrar', startRate: 1, timeUnit: '1s',
      preAllocatedVUs: 5, maxVUs: 20,
      stages: [{ target: 6, duration: '90s' }, { target: 6, duration: '120s' }, { target: 0, duration: '30s' }],
    },
  },
};

function ahoraBogota() {
  const d = new Date(Date.now() - 5 * 3600 * 1000 - 60 * 1000); // un minuto atrás
  return d.toISOString().replace('Z', '-05:00').replace(/\.\d+/, '');
}

export function consultar() {
  const r = http.get(`${API}/v1/comidas`, { headers: cabeceras, tags: { ruta: 'consultar' } });
  check(r, { 'consulta 200': (x) => x.status === 200 });
}

export function registrar() {
  const cuerpo = JSON.stringify({
    tipoComida: 'refrigerio', consumidaEn: ahoraBogota(),
    items: [{ alimentoId: 'huevo_cocido', gramos: 50 }, { alimentoId: 'arepa_maiz_blanco', gramos: 60 }],
  });
  const r = http.post(`${API}/v1/comidas`, cuerpo, {
    headers: { ...cabeceras, 'Idempotency-Key': uuidv4() }, tags: { ruta: 'registrar' },
  });
  check(r, { 'registro 201': (x) => x.status === 201 });
}
