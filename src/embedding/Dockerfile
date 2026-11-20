FROM python:3.11-slim

ARG MODEL_ID=sentence-transformers/all-MiniLM-L6-v2
ARG MODEL_REVISION=1110a243fdf4706b3f48f1d95db1a4f5529b4d41
ARG EMBED_DIM=384

ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 \
    MODEL_DIR=/models MODEL_ID=${MODEL_ID} MODEL_REVISION=${MODEL_REVISION} EMBED_DIM=${EMBED_DIM} \
    PORT=8080 ORT_INTRA_THREADS=4

WORKDIR /app
COPY requirements.txt /app/requirements.txt
RUN pip install --no-cache-dir -r /app/requirements.txt

# Model baked into the image: no runtime download, no init-container race, pinned revision.
COPY fetch_model.py /app/fetch_model.py
RUN python /app/fetch_model.py && ls -l /models

COPY app.py otel.py /app/

RUN useradd -u 10001 -r -s /sbin/nologin app && chown -R 10001 /app
USER 10001
EXPOSE 8080
CMD ["uvicorn", "app:app", "--host", "0.0.0.0", "--port", "8080", "--workers", "1", "--log-level", "warning"]
