// Resilience load: steady mixed read traffic while the harness kills pods / drains nodes.
// Success is measured here, at the client, not inside the cluster.
import http from 'k6/http';
import { check } from 'k6';
import { Rate, Trend } from 'k6/metrics';
import { COLLECTIONS, emitSummary, makeTexts, mulberry32 } from './lib.js';

const API = __ENV.API_URL || 'http://rag-api.rag.svc.cluster.local:8080';
const DURATION = __ENV.DURATION || '120s';
const RATE = Number(__ENV.RATE || 20);
const VUS = Number(__ENV.VUS || 10);

const failures = new Rate('query_failures');
const answerLatency = new Trend('answer_latency_ms', true);

export const options = {
  scenarios: {
    resilient_reads: {
      executor: 'constant-arrival-rate',
      rate: RATE,
      timeUnit: '1s',
      duration: DURATION,
      preAllocatedVUs: VUS,
      maxVUs: VUS * 3,
      gracefulStop: '10s',
    },
  },
  thresholds: {
    http_req_failed: ['rate<0.001'],
    query_failures: ['rate<0.001'],
  },
};

const rng = mulberry32(11);
const QUERIES = makeTexts(rng, 100, 'resilience');

export default function () {
  const collection = COLLECTIONS[(__ITER + __VU) % COLLECTIONS.length];
  const query = QUERIES[(__VU * 17 + __ITER) % QUERIES.length];
  const useAnswer = __ITER % 4 === 0; // 25% of traffic exercises the full RAG path
  const url = useAnswer ? `${API}/v1/answer` : `${API}/v1/search`;
  const body = JSON.stringify({ collection, query, top_k: 5 });

  const res = http.post(url, body, {
    headers: { 'Content-Type': 'application/json' },
    timeout: '20s',
    tags: { op: useAnswer ? 'answer' : 'search', collection },
  });

  const ok = check(res, {
    'request succeeded': (r) => r.status === 200,
    'has results': (r) => !useAnswer || (r.status === 200 && r.body.includes('answer')),
  });
  failures.add(!ok, { op: useAnswer ? 'answer' : 'search', collection });
  if (useAnswer) answerLatency.add(res.timings.duration);
}

export function handleSummary(data) {
  return emitSummary('resilience', data, { rate: RATE, duration: DURATION });
}
