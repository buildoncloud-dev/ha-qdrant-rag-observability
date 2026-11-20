"""Dashboard JSON is an artefact people trust blindly - validate it like code."""
from __future__ import annotations

import json
import pathlib

import pytest

DASH = pathlib.Path(__file__).resolve().parents[2] / "manifests/grafana/dashboards"
FILES = sorted(DASH.glob("*.json"))


def test_dashboards_exist():
    assert len(FILES) >= 4, f"expected 4 dashboards, found {[f.name for f in FILES]}"


@pytest.mark.parametrize("path", FILES, ids=lambda p: p.name)
def test_dashboard_is_valid_and_queryable(path):
    dash = json.loads(path.read_text(encoding="utf-8"))
    assert dash["uid"], "uid is required for API/URL stability"
    assert dash["title"]
    assert dash["panels"], "dashboard has no panels"
    for panel in dash["panels"]:
        assert panel["gridPos"]["w"] > 0 and panel["gridPos"]["h"] > 0
        if panel["type"] in ("timeseries", "stat"):
            targets = panel.get("targets") or []
            assert targets, f"panel '{panel['title']}' has no query"
            for t in targets:
                assert t["expr"], f"panel '{panel['title']}' has an empty expr"
                assert t["datasource"]["uid"] == "prometheus"


def test_dashboard_uids_are_unique():
    uids = [json.loads(p.read_text(encoding="utf-8"))["uid"] for p in FILES]
    assert len(uids) == len(set(uids))


def test_required_dashboards_are_present():
    uids = {json.loads(p.read_text(encoding="utf-8"))["uid"] for p in FILES}
    assert {"rag-query-latency", "rag-recall-proxy", "qdrant-raft-health", "rag-embedding-latency"} <= uids
