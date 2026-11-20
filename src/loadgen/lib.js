// Shared helpers for the k6 scenarios: deterministic synthetic corpus (no fixtures on disk).
export const VOCAB = [
  'raft', 'consensus', 'leader', 'follower', 'election', 'term', 'quorum', 'replica', 'shard', 'segment',
  'vector', 'embedding', 'quantization', 'scalar', 'binary', 'recall', 'latency', 'throughput', 'payload', 'index',
  'hnsw', 'mmap', 'on-disk', 'snapshot', 'restore', 'collection', 'point', 'cluster', 'node', 'drain',
  'eviction', 'disruption', 'budget', 'observability', 'trace', 'span', 'metric', 'histogram', 'prometheus', 'grafana',
  'tempo', 'collector', 'ingest', 'chunk', 'retrieval', 'answer', 'prompt', 'context', 'citation', 'rerank',
  'kubernetes', 'statefulset', 'persistentvolume', 'storageclass', 'csi', 'driver', 'backup', 'recovery', 'rto', 'rpo',
  'saturation', 'error', 'budget', 'headroom', 'capacity', 'planning', 'benchmark', 'isolation', 'tenant', 'filter',
  'payload-index', 'full-scan', 'oversampling', 'rescore', 'topology', 'anti-affinity', 'spread', 'probe', 'readiness',
];

export function mulberry32(seed) {
  let a = seed >>> 0;
  return function () {
    a = (a + 0x6D2B79F5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

export function makeTexts(rng, count, prefix) {
  const out = [];
  for (let i = 0; i < count; i++) {
    const n = 8 + Math.floor(rng() * 10);
    const words = [];
    for (let w = 0; w < n; w++) words.push(VOCAB[Math.floor(rng() * VOCAB.length)]);
    out.push(`${prefix}-${i}: ${words.join(' ')}`);
  }
  return out;
}

export function makeDocs(rng, startId, count, prefix) {
  const texts = makeTexts(rng, count, prefix);
  return texts.map((text, i) => ({ id: startId + i, text, source: `synthetic/${prefix}`, lang: 'en' }));
}

export const COLLECTIONS = (__ENV.COLLECTIONS || 'bench_float32,bench_scalar,bench_binary').split(',');

export function pctFrom(values, p) {
  if (!values.length) return 0;
  const sorted = [...values].sort((a, b) => a - b);
  const idx = Math.min(sorted.length - 1, Math.max(0, Math.round((p / 100) * (sorted.length - 1))));
  return sorted[idx];
}

export function emitSummary(name, data, extra) {
  // Keep every metric k6 produced (custom counters/trends/rates included). Filtering by a
  // whitelist silently drops things like query_failures, which is exactly the number the
  // resilience scenario asserts on.
  const metrics = {};
  for (const [k, v] of Object.entries(data.metrics)) {
    if (k === 'checks') continue;
    metrics[k] = v;
  }
  const payload = { scenario: name, metrics, ...(extra || {}) };
  return { stdout: 'K6_SUMMARY_JSON:' + JSON.stringify(payload) + '\n' };
}
