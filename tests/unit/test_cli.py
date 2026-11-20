"""Unit tests for benchmark definitions and the CLI contract.

These encode the collection configuration negotiated with Qdrant, so a refactor cannot
silently change the benchmark (e.g. forget rescoring for binary quantization).
"""
from __future__ import annotations

import os
import sys

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "src", "rag"))

import cli  # noqa: E402


def test_bench_spec_covers_three_quantization_modes():
    assert set(cli.BENCH_SPEC) == {"bench_float32", "bench_scalar", "bench_binary"}
    assert cli.BENCH_SPEC["bench_float32"]["type"] == "none"
    assert cli.BENCH_SPEC["bench_scalar"]["type"] == "scalar"
    assert cli.BENCH_SPEC["bench_binary"]["type"] == "binary"


def test_scalar_quantization_is_int8_and_not_pinned_in_ram():
    body = cli.quantization_body("scalar")
    assert body["scalar"]["type"] == "int8"
    assert body["scalar"]["always_ram"] is False
    assert body["scalar"]["quantile"] == pytest.approx(0.99)


def test_binary_quantization_is_one_bit_and_not_in_ram():
    body = cli.quantization_body("binary")
    assert body["binary"] == {"always_ram": False}


def test_float32_has_no_quantization_block():
    assert cli.quantization_body("none") is None


def test_parser_exposes_every_documented_subcommand():
    parser = cli.build_parser()
    actions = [a for a in parser._actions if a.dest == "cmd"]  # noqa: SLF001
    choices = set(actions[0].choices)
    assert {"create-bench-collections", "recall", "restore", "snapshot", "cluster"} <= choices
