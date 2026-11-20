# ADR-0005: Evidence is generated from data, never from screenshots

- **Status**: accepted
- **Date**: 2026-11-20

## Context

The deliverable is a portfolio POC that a reviewer will judge without running it (or without
watching a demo). Claims like "no query failures during a node drain" are worth nothing unless
the run that produced them is reproducible and the numbers are traceable to raw data.

Failure modes this ADR is written against:
- screenshots that cannot be re-derived, silently stale after a code change;
- numbers typed into the README that drift from the last run;
- a test suite that stops at the first failure and leaves no evidence of what happened;
- output that looks authoritative because it is well formatted, not because it was measured.

## Decision

1. **Every scenario writes machine-readable measurements** to `results/metrics/`
   (`measurements.jsonl`, `scenarios.jsonl`, `timings.tsv`, k6 summaries, `bench_quant.json`).
2. **`make report` derives every human-facing number** — `results/summary.md`,
   `results/summary.json`, `results/charts/*.png` and the generated block of
   `docs/BENCHMARKS.md` — from those files. Hand-editing generated blocks is a bug.
3. **`make test` writes evidence before exiting**, including on failure: scenario logs,
   `kubectl get pods -A` + events before and after each scenario, k6 raw output.
4. **Assertions live in the scenarios**, and their pass/fail is recorded per scenario with the
   assertion count. `make test` exits non-zero if any scenario fails.
5. **Phase timings are recorded** (`timings.tsv`, budgets in `scripts/report.py`) so "cold
   start takes N minutes" is a measurement, not a claim. Phases over budget are flagged in
   `summary.md` and in a chart.
6. **Limitations are generated too** (`summary.md → Known limitations`): what was not
   verified, and why. The absence of dashboard PNGs is stated explicitly rather than hidden.

## Consequences

- The README links to `results/summary.md` instead of quoting numbers; the interview doc
  quotes a single measurement file so a reviewer can check it.
- Re-running one scenario (`make test-one SCENARIO=pod-kill`) refreshes only its evidence and
  leaves the rest intact; `make report` recomputes everything.
- The charts are derived from the same CSVs/JSONLs, so a wrong chart is a code bug, not a
  transcription error.
- Slight overhead: every scenario pays a few `kubectl` calls for state dumps (~1-2s each).

## Alternatives considered

| Alternative | Why not |
|---|---|
| Screenshots of Grafana / terminal | not re-derivable, not diffable, hides which run they came from |
| A notebook that prints tables | not runnable in CI, no pass/fail, no evidence on failure |
| Terraform/Helm test hooks only | no measured numbers, no fault injection |
