"""Minimal OTel setup shared by both services.

Metrics are NOT pushed over OTLP: they are scraped from /metrics (see
manifests/observability/prometheus-rules.yaml). Traces go to the collector over
OTLP/HTTP, so the same code works in-cluster and in unit tests (no sidecar).
"""
from __future__ import annotations

import os
from contextlib import contextmanager

from opentelemetry import trace
from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter
from opentelemetry.sdk.resources import Resource
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor
from opentelemetry.trace.propagation.tracecontext import TraceContextTextMapPropagator

_PROPAGATOR = TraceContextTextMapPropagator()


def init_tracing(service_name: str):
    provider = TracerProvider(
        resource=Resource.create(
            {
                "service.name": service_name,
                "service.version": os.getenv("APP_VERSION", "0.1.0"),
                "deployment.environment": os.getenv("ENVIRONMENT", "poc-local"),
            }
        )
    )
    endpoint = os.getenv("OTEL_EXPORTER_OTLP_ENDPOINT", "").strip()
    if endpoint:
        provider.add_span_processor(
            BatchSpanProcessor(
                OTLPSpanExporter(endpoint=f"{endpoint.rstrip('/')}/v1/traces", timeout=5),
                max_export_batch_size=256,
                schedule_delay_millis=2000,
            )
        )
    trace.set_tracer_provider(provider)
    return trace.get_tracer(service_name)


def inject_headers() -> dict:
    """W3C traceparent for a downstream call (cross-process trace continuity)."""
    carrier: dict = {}
    _PROPAGATOR.inject(carrier)
    return carrier


@contextmanager
def traced_span(tracer, name: str, attributes: dict | None = None, parent_header: str | None = None):
    """Start a span, optionally continuing a trace passed in via traceparent."""
    parent_ctx = None
    if parent_header:
        parent_ctx = _PROPAGATOR.extract({"traceparent": parent_header})
    with tracer.start_as_current_span(name, context=parent_ctx, attributes=attributes or {}) as span:
        yield span
