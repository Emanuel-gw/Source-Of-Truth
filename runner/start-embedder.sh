#!/usr/bin/env bash
# runner/start-embedder.sh
# Optional dedicated local neural embedding server (llama-server --embeddings)
# on 127.0.0.1:8092. Drop a small GGUF embedding model (e.g., all-MiniLM-L6-v2
# or nomic-embed-text-v1.5) into runner/models/ and pass it as $1 or SOT_EMBED_MODEL.

set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODEL="${1:-${SOT_EMBED_MODEL:-$DIR/runner/models/nomic-embed-text-v1.5.Q4_K_M.gguf}}"
PORT="${SOT_EMBED_PORT:-8092}"
THREADS="${SOT_EMBED_THREADS:-$(nproc)}"

if [ ! -f "$MODEL" ]; then
  echo "[Embedder] Embedding model not found at $MODEL." >&2
  echo "  Download a tiny GGUF embedding model (e.g. nomic-embed-text-v1.5.Q4_K_M.gguf)" >&2
  echo "  into runner/models/ — until then, passage-vectors.py uses its built-in" >&2
  echo "  zero-dependency hybrid subword+BM25 semantic vector engine automatically." >&2
  exit 1
fi

export LD_LIBRARY_PATH="$DIR/runner/bin:${LD_LIBRARY_PATH:-}"
exec "$DIR/runner/bin/llama-server" \
  --model "$MODEL" \
  --host 127.0.0.1 \
  --port "$PORT" \
  --embeddings \
  --pooling mean \
  --threads "$THREADS" \
  --no-webui
