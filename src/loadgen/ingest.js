// Ingest load: N docs fanned out to the benchmark collections in batches.
// One embedding per doc (the API embeds once and writes to every target).
import http from 'k6/http';
import { check } from 'k6';
import exec from 'k6/execution';
import { makeDocs, mulberry32, emitSummary } from './lib.js';

const API = __ENV.API_URL || 'http://rag-api.rag.svc.cluster.local:8080';
const TOTAL = Number(__ENV.TOTAL_DOCS || 50000);
const BATCH = Number(__ENV.BATCH || 64);
const TARGETS = (__ENV.TARGETS || 'bench_float32,bench_scalar,bench_binary').split(',');
const SEED = Number(__ENV.SEED || 42);

export const options = {
  scenarios: {
    ingest: {
      executor: 'shared-iterations',
      vus: Number(__ENV.VUS || 8),
      iterations: Math.ceil(TOTAL / BATCH),
      maxDuration: __ENV.MAX_DURATION || '600s',
      gracefulStop: '15s',
    },
  },
  thresholds: {
    http_req_failed: ['rate<0.01'],
    http_req_duration: ['p(95)<5000'],
  },
};

const rng = mulberry32(SEED);

export default function () {
  const iteration = exec.scenario.iterationInTest; // global across VUs
  const startId = iteration * BATCH;
  const count = Math.min(BATCH, TOTAL - startId);
  if (count <= 0) return;
  const docs = makeDocs(rng, startId, count, 'doc');
  const body = JSON.stringify({ targets: TARGETS, docs });
  const res = http.post(`${API}/v1/ingest`, body, {
    headers: { 'Content-Type': 'application/json' },
    timeout: '60s',
    tags: { op: 'ingest' },
  });
  check(res, { 'ingest 200': (r) => r.status === 200 });
}

export function handleSummary(data) {
  return emitSummary('ingest', data, { total_docs: TOTAL, batch: BATCH, targets: TARGETS });
}
