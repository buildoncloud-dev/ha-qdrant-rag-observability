FROM python:3.11-slim

ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PORT=8080

WORKDIR /app
COPY requirements.txt /app/requirements.txt
RUN pip install --no-cache-dir -r /app/requirements.txt

COPY config.py metrics.py otel.py qdrant.py embed.py llm.py api.py cli.py /app/

RUN useradd -u 10001 -r -s /sbin/nologin app && chown -R 10001 /app
USER 10001
EXPOSE 8080
# one worker: the async event loop multiplexes the fan-out; scale with replicas, not threads
CMD ["uvicorn", "api:app", "--host", "0.0.0.0", "--port", "8080", "--workers", "1", "--log-level", "warning"]
