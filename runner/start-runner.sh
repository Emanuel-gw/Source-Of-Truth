#!/usr/bin/env bash
set -euo pipefail

# Starts the local llama.cpp server inside Source-Of-Truth/runner/
# serving Dolphin3.0-Llama3.2-3B (or any .gguf passed as $1) on 127.0.0.1:8089.

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODEL="${1:-${SOT_LLM_MODEL:-$DIR/runner/models/Dolphin3.0-Llama3.2-3B-Q4_K_M.gguf}}"
PORT="${SOT_LLM_PORT:-8089}"
LOGICAL_CORES="$(nproc)"
PHYS_CORES="$(lscpu -p=Core,Socket 2>/dev/null | grep -v '^#' | sort -u | wc -l || true)"
if [ -z "$PHYS_CORES" ] || [ "$PHYS_CORES" -lt 1 ]; then
  PHYS_CORES=$(( LOGICAL_CORES > 1 ? LOGICAL_CORES / 2 : 1 ))
fi
THREADS="${SOT_LLM_THREADS:-$PHYS_CORES}"
THREADS_BATCH="${SOT_LLM_THREADS_BATCH:-$LOGICAL_CORES}"

export LD_LIBRARY_PATH="$DIR/runner/bin:${LD_LIBRARY_PATH:-}"

exec "$DIR/runner/bin/llama-server" \
  --model "$MODEL" \
  --host 127.0.0.1 \
  --port "$PORT" \
  --ctx-size 4096 \
  --threads "$THREADS" \
  --threads-batch "$THREADS_BATCH" \
  --no-webui
