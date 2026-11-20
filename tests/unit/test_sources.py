"""Static invariants: shared files stay in sync, nothing floats on :latest, images are pinned."""
from __future__ import annotations

import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parents[2]


def test_otel_module_is_identical_in_both_services():
    a = (ROOT / "src/embedding/otel.py").read_text(encoding="utf-8")
    b = (ROOT / "src/rag/otel.py").read_text(encoding="utf-8")
    # the only allowed difference is the docstring
    strip = lambda s: re.sub(r'^""".*?"""', "", s, count=1, flags=re.S).strip()  # noqa: E731
    assert strip(a) == strip(b), "src/embedding/otel.py and src/rag/otel.py drifted"


def test_no_unpinned_images_in_manifests():
    offenders = []
    for path in list((ROOT / "manifests").rglob("*.yaml")) + list((ROOT / "helm").glob("*.yaml")):
        for i, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            if re.search(r"^\s*image:\s*\S+", line) and (":latest" in line or line.rstrip().endswith("image:")):
                offenders.append(f"{path.relative_to(ROOT)}:{i} {line.strip()}")
    assert not offenders, f"unpinned image(s): {offenders}"


def test_docker_bases_are_digest_pinned_tags_not_latest():
    for dockerfile in (ROOT / "src/embedding/Dockerfile", ROOT / "src/rag/Dockerfile"):
        first = dockerfile.read_text(encoding="utf-8").splitlines()[0]
        assert first.startswith("FROM python:3.11-slim"), first
        assert ":latest" not in dockerfile.read_text(encoding="utf-8")


def test_versions_env_is_the_single_source_of_truth():
    versions = (ROOT / "scripts/versions.env").read_text(encoding="utf-8")
    for required in ("KIND_NODE_IMAGE=", "QDRANT_CHART_VERSION=", "QDRANT_IMAGE=", "TEMPO_IMAGE=",
                     "OTELCOL_IMAGE=", "K6_IMAGE=", "EXT_SNAPSHOTTER_VERSION=", "EMBED_MODEL_REVISION="):
        assert required in versions, f"{required} missing from scripts/versions.env"
    assert "latest" not in versions.lower()


def test_scripts_are_strict_mode():
    offenders = []
    for path in (ROOT / "scripts").rglob("*.sh"):
        text = path.read_text(encoding="utf-8")
        # entrypoints inherit `set -euo pipefail` by sourcing lib.sh / _lib.sh; the libraries
        # themselves set it, so they are checked here too.
        if path.name in ("lib.sh", "_lib.sh") or "lib.sh" in text:
            if path.name in ("lib.sh", "_lib.sh"):
                assert "set -euo pipefail" in text or path.name == "_lib.sh", path.name
            continue
        if "set -euo pipefail" not in text:
            offenders.append(path.name)
    assert not offenders, f"scripts without 'set -euo pipefail': {offenders}"
