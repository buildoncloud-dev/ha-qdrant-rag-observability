"""Unit tests for the mock LLM: deterministic, citation-aware, measurably slow."""
from __future__ import annotations

import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "src", "rag"))
os.environ.setdefault("LLM_LATENCY_MS", "5")

import llm  # noqa: E402


def ctx(i, text):
    return {"id": i, "score": 0.9 - i * 0.1, "text": text}


def test_empty_contexts_answer_is_honest():
    out = llm.generate("what is quantization?", [])
    assert "cannot answer" in out["answer"].lower()
    assert out["contexts_used"] == 0


def test_answer_is_extractive_and_deterministic():
    contexts = [
        ctx(1, "Scalar quantization maps float32 to int8. It reduces memory 4x."),
        ctx(2, "Binary quantization reduces vectors to 1 bit per dimension. Recall drops."),
    ]
    a = llm.generate("what does scalar quantization reduce?", contexts)
    b = llm.generate("what does scalar quantization reduce?", contexts)
    assert a["answer"] == b["answer"]
    assert "int8" in a["answer"] or "4x" in a["answer"]
    assert a["model"] == "mock-llm-v1"


def test_generate_takes_measurable_time():
    start = time.perf_counter()
    llm.generate("latency", [ctx(1, "a sentence about latency.")], latency_ms=60)
    assert (time.perf_counter() - start) >= 0.03


def test_citations_are_bounded():
    contexts = [ctx(i, f"sentence number {i} about shards.") for i in range(10)]
    out = llm.generate("shards", contexts)
    assert out["contexts_used"] <= 3
