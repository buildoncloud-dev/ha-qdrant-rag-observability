// Query benchmark: identical query set against every collection.
//   MODE=text   -> /v1/search      (embed + search, the real RAG read path)
//   MODE=vector -> /v1/search/raw   (Qdrant only, isolates the database)
// Latency is tagged per collection so one run produces the comparison table.
import http from 'k6/http';
import { check } from 'k6';
import { Counter, Trend } from 'k6/metrics';
import { COLLECTIONS, emitSummary, makeTexts, mulberry32 } from './lib.js';

const API = __ENV.API_URL || 'http://rag-api.rag.svc.cluster.local:8080';
const EMBED = __ENV.EMBEDDING_URL || 'http://embedding.rag.svc.cluster.local:8080';
const MODE = __ENV.MODE || 'text';
const ITERS = Number(__ENV.ITERATIONS || 120);
const VUS = Number(__ENV.VUS || 4);
const RATE = Number(__ENV.RATE || 10);
const DURATION = __ENV.DURATION || '';
const TOP_K = Number(__ENV.TOP_K || 10);

const latency = new Trend('search_latency_ms', true);
const dbLatency = new Trend('search_db_ms', true);
const hits = new Counter('search_hits_total');

export const options = {
  scenarios: {
    query: {
      executor: DURATION ? 'constant-arrival-rate' : 'per-vu-iterations',
      ...(DURATION
        ? { rate: RATE, timeUnit: '1s', duration: DURATION, preAllocatedVUs: VUS, maxVUs: VUS * 4 }
        : { vus: VUS, iterations: ITERS, maxDuration: '300s' }),
      gracefulStop: '10s',
    },
  },
  thresholds: {
    http_req_failed: ['rate<0.01'],
    'http_req_duration{op:search}': ['p(95)<3000'],
  },
};

const rng = mulberry32(7);
const QUERIES = makeTexts(rng, 200, 'query');

export function setup() {
  // One deterministic vector, fetched once: vector mode must not pay embedding cost.
  const res = http.post(`${EMBED}/embed`, JSON.stringify({ texts: [QUERIES[0]] }), {
    headers: { 'Content-Type': 'application/json' },
  });
  if (res.status !== 200) throw new Error(`embed setup failed: ${res.status} ${res.body}`);
  return { vector: JSON.parse(res.body).vectors[0] };
}

export default function (data) {
  const collection = COLLECTIONS[(__ITER + __VU) % COLLECTIONS.length];
  const query = QUERIES[(__VU * 31 + __ITER) % QUERIES.length];

  let res;
  if (MODE === 'vector') {
    res = http.post(
      `${API}/v1/search/raw`,
      JSON.stringify({ collection, vector: data.vector, top_k: TOP_K }),
      { headers: { 'Content-Type': 'application/json' }, timeout: '30s', tags: { op: 'search', collection, mode: MODE } },
    );
  } else {
    res = http.post(
      `${API}/v1/search`,
      JSON.stringify({ collection, query, top_k: TOP_K }),
      { headers: { 'Content-Type': 'application/json' }, timeout: '30s', tags: { op: 'search', collection, mode: MODE } },
    );
  }

  check(res, { 'search 200': (r) => r.status === 200 });
  latency.add(res.timings.duration, { collection, mode: MODE });
  if (MODE === 'vector' && res.status === 200) {
    const body = res.json();
    dbLatency.add(body.db_ms, { collection });
    hits.add(body.count, { collection });
  }
}

export function handleSummary(data) {
  return emitSummary('query', data, { mode: MODE, collections: COLLECTIONS, top_k: TOP_K });
}
