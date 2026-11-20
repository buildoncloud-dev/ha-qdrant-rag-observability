"""Download the pinned ONNX model + tokenizer at image build time (fail the build on error)."""
from __future__ import annotations

import os
import sys
import time
import urllib.request

MODEL_ID = os.environ["MODEL_ID"]
REVISION = os.environ["MODEL_REVISION"]
DEST = os.environ.get("MODEL_DIR", "/models")
FILES = {"onnx/model.onnx": "model.onnx", "tokenizer.json": "tokenizer.json"}


def fetch(remote: str, local: str) -> None:
    url = f"https://huggingface.co/{MODEL_ID}/resolve/{REVISION}/{remote}"
    for attempt in range(1, 6):
        try:
            urllib.request.urlretrieve(url, local)
            print(f"fetched {url} -> {local} ({os.path.getsize(local)} bytes)", flush=True)
            return
        except Exception as exc:  # noqa: BLE001 - retried, then fatal
            print(f"attempt {attempt} failed for {url}: {exc}", file=sys.stderr, flush=True)
            time.sleep(2 * attempt)
    sys.exit(f"could not download {url}")


os.makedirs(DEST, exist_ok=True)
for remote, local_name in FILES.items():
    fetch(remote, os.path.join(DEST, local_name))
