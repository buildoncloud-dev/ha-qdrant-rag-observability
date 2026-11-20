"""Deterministic mock LLM.

The point of the POC is the platform and the trace, not the model: this keeps the
generate step free, reproducible and offline, while still taking measurable time so
the embed -> search -> generate breakdown in Tempo is realistic. Swap this module
for a real provider without touching the API surface.
"""
from __future__ import annotations

import re
import time
from typing import Dict, List

import config
from metrics import LLM_LATENCY

import random


def _sentences(text: str) -> List[str]:
    return [s.strip() for s in re.split(r"(?<=[.!?])\s+", text) if s.strip()]


def generate(question: str, contexts: List[Dict], latency_ms: int | None = None) -> Dict:
    """Extractive, deterministic answer over the retrieved contexts."""
    start = time.perf_counter()
    delay_ms = config.LLM_LATENCY_MS if latency_ms is None else latency_ms
    # Deterministic jitter (+/- 30%) so the histogram is not a single spike.
    rng = random.Random(hash(question) & 0xFFFFFFFF)
    time.sleep(max(0, delay_ms + rng.randint(-delay_ms // 3, delay_ms // 3)) / 1000.0)

    if not contexts:
        answer = "No relevant context was retrieved, so I cannot answer from the corpus."
    else:
        terms = {t for t in re.findall(r"[a-z0-9]+", question.lower()) if len(t) > 2}
        scored = []
        for idx, ctx in enumerate(contexts[:5]):
            for sent in _sentences(str(ctx.get("text", ""))):
                overlap = len(terms & set(re.findall(r"[a-z0-9]+", sent.lower())))
                scored.append((overlap, -idx, sent))
        scored.sort(reverse=True)
        picked = [s[2] for s in scored[:3] if s[0] > 0] or [scored[0][2]] if scored else []
        answer = " ".join(picked) if picked else "No relevant context was retrieved."

    elapsed = time.perf_counter() - start
    LLM_LATENCY.labels(model=config.LLM_MODEL).observe(elapsed)
    return {
        "answer": answer,
        "model": config.LLM_MODEL,
        "contexts_used": min(len(contexts), 3),
        "generate_ms": round(elapsed * 1000, 2),
    }
