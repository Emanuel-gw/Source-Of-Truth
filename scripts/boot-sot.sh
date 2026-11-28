#!/usr/bin/env bash
# =============================================================================
# scripts/boot-sot.sh
#
# Unified Integrity-Check + Boot-All script for Source of Truth (V3).
# Designed to run both manually and directly under systemd (Type=simple).
#
# What it does:
#   1. Preflight check: sbcl, python3, liblmdb, docker, llama-server, GGUF model
#   2. LMDB integrity check: opens the database, reads O(1) mdb_stat counts
#      (beliefs, labels, passages), and verifies LMDB B+tree readability
#   3. Starts local SearXNG Docker container on 127.0.0.1:8888 (if Docker is up)
#   4. Starts local stateless llama-server on 127.0.0.1:8089 and waits for /health
#   5. Starts the Read-Only Web Chat UI + HTTP API (sot-web-server.py) in the
#      foreground, with clean SIGTERM/SIGINT shutdown handling for systemd
#
# Usage:
#   bash scripts/boot-sot.sh                  # Full boot (checks + SearXNG + LLM + Web UI)
#   bash scripts/boot-sot.sh --check-only     # Run preflight + LMDB integrity check only
#   bash scripts/boot-sot.sh --no-web         # Boot SearXNG + LLM only (for CLI ./sot use)
#
# Environment overrides:
#   SOT_DB_PATH=/path/to/wikidata-full.lmdb/
#   SOT_WEB_HOST=127.0.0.1   (set 0.0.0.0 to expose on LAN)
#   SOT_WEB_PORT=8090
#   SOT_LLM_PORT=8089
#   SOT_SEARXNG_PORT=8888
# =============================================================================

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DB_PATH="${SOT_DB_PATH:-$ROOT_DIR/data/wikidata-full.lmdb/}"
WEB_HOST="${SOT_WEB_HOST:-127.0.0.1}"
WEB_PORT="${SOT_WEB_PORT:-8090}"
LLM_PORT="${SOT_LLM_PORT:-8089}"
SEARXNG_PORT="${SOT_SEARXNG_PORT:-8888}"
MODEL_PATH="${SOT_LLM_MODEL:-$ROOT_DIR/runner/models/Dolphin3.0-Llama3.2-3B-Q4_K_M.gguf}"

CHECK_ONLY=0
NO_WEB=0
while [ $# -gt 0 ]; do
  case "$1" in
    --check-only) CHECK_ONLY=1; shift ;;
    --no-web)     NO_WEB=1; shift ;;
    --model|-m)
      RESOLVED="$(python3 -c 'import sys, importlib.util; spec=importlib.util.spec_from_file_location("mm", sys.argv[1]); mm=importlib.util.module_from_spec(spec); spec.loader.exec_module(mm); m=mm.resolve_model(sys.argv[2]); print(m["path"] if m else sys.argv[2])' "$ROOT_DIR/scripts/model-manager.py" "${2:-}")"
      MODEL_PATH="$RESOLVED"
      shift 2
      ;;
    -h|--help)
      sed -n '2,28p' "$0"
      exit 0
      ;;
    *)
      echo "[Boot] Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

LLM_PID=""
WEB_PID=""
SIGNAL_STOP=0

cleanup() {
  local rc=$?
  echo "[Boot] Shutting down Source of Truth services..."
  if [ -n "$WEB_PID" ] && kill -0 "$WEB_PID" 2>/dev/null; then
    kill -TERM "$WEB_PID" 2>/dev/null || true
    wait "$WEB_PID" 2>/dev/null || true
  fi
  if [ -n "$LLM_PID" ] && kill -0 "$LLM_PID" 2>/dev/null; then
    kill -TERM "$LLM_PID" 2>/dev/null || true
    wait "$LLM_PID" 2>/dev/null || true
  fi
  if [ "$SIGNAL_STOP" -eq 1 ]; then
    exit 0
  fi
  exit "$rc"
}
on_signal() {
  SIGNAL_STOP=1
  exit 0
}
trap on_signal SIGTERM SIGINT
trap cleanup EXIT

echo "============================================================"
echo " Source of Truth — Boot & Integrity Check"
echo " Root: $ROOT_DIR"
echo " DB:   $DB_PATH"
echo "============================================================"

# ---------------------------------------------------------------------------
# 1. Dependency & Binary Preflight
# ---------------------------------------------------------------------------
echo "[1/5] Checking system dependencies..."
MISSING=0
for bin in sbcl python3 curl; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    echo "  [FAIL] Required binary missing: $bin" >&2
    MISSING=1
  fi
done

if ! python3 -c 'import ctypes; ctypes.CDLL("liblmdb.so.0")' 2>/dev/null; then
  echo "  [FAIL] liblmdb.so.0 not loadable (install liblmdb0)" >&2
  MISSING=1
fi

if ! command -v pdftotext >/dev/null 2>&1; then
  echo "  [WARN] pdftotext not installed (PDF library ingestion disabled; install poppler-utils)"
fi

if [ ! -x "$ROOT_DIR/runner/bin/llama-server" ]; then
  echo "  [WARN] llama-server binary missing at $ROOT_DIR/runner/bin/llama-server"
fi
if [ ! -f "$MODEL_PATH" ]; then
  echo "  [WARN] GGUF model missing at $MODEL_PATH"
fi

if [ "$MISSING" -ne 0 ]; then
  echo "[Boot] Aborting due to missing required dependencies." >&2
  exit 1
fi
echo "  [OK] Core dependencies present."

# ---------------------------------------------------------------------------
# 2. LMDB Data Integrity Check
# ---------------------------------------------------------------------------
echo "[2/5] Verifying LMDB database integrity..."
if [ ! -f "$DB_PATH/data.mdb" ] || [ ! -s "$DB_PATH/data.mdb" ]; then
  echo "  [FAIL] LMDB data.mdb missing or empty at: $DB_PATH" >&2
  exit 1
fi

DB_SIZE="$(du -sh "$DB_PATH/data.mdb" | awk '{print $1}')"
echo "  Found data.mdb ($DB_SIZE) — running SBCL LMDB read & B+tree check..."

SOT_ROOT_DIR="$ROOT_DIR" SOT_CHECK_DB="$DB_PATH" sbcl --noinform --disable-debugger \
  --eval '(require :asdf)' \
  --eval '(asdf:load-asd (truename (merge-pathnames "source-of-truth.asd" (uiop:ensure-directory-pathname (uiop:getenv "SOT_ROOT_DIR")))))' \
  --eval '(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))' \
  --eval '(sot:open-kb (uiop:getenv "SOT_CHECK_DB"))' \
  --eval '(let ((b (sot::store-belief-count))
                (l (sot::store-label-count))
                (p (sot:passage-count)))
            (format t "  [OK] LMDB intact: ~:D beliefs | ~:D labels | ~:D passages~%" b l p)
            (when (zerop b)
              (format *error-output* "  [WARN] LMDB opened cleanly but contains 0 beliefs.~%")))' \
  --eval '(sot:close-kb)' \
  --eval '(sb-ext:exit)'

if [ "$CHECK_ONLY" -eq 1 ]; then
  echo "[Boot] --check-only complete: data and dependencies are healthy."
  exit 0
fi

# ---------------------------------------------------------------------------
# 3. Local SearXNG Metasearch Container (127.0.0.1:8888)
# ---------------------------------------------------------------------------
echo "[3/5] Starting local SearXNG metasearch (127.0.0.1:$SEARXNG_PORT)..."
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  if [ -f "$ROOT_DIR/searxng/start-searxng.sh" ]; then
    SOT_SEARXNG_PORT="$SEARXNG_PORT" bash "$ROOT_DIR/searxng/start-searxng.sh" || \
      echo "  [WARN] SearXNG failed to start; continuing with Wikipedia/arXiv/RSS."
  else
    echo "  [WARN] searxng/start-searxng.sh not found; skipping SearXNG."
  fi
else
  echo "  [WARN] Docker or docker compose v2 not available; continuing without SearXNG."
fi

# ---------------------------------------------------------------------------
# 4. Local Stateless LLM Server (127.0.0.1:8089)
# ---------------------------------------------------------------------------
echo "[4/5] Starting local stateless llama-server (127.0.0.1:$LLM_PORT)..."
if curl -sf "http://127.0.0.1:$LLM_PORT/health" >/dev/null 2>&1; then
  echo "  [OK] llama-server already healthy on 127.0.0.1:$LLM_PORT."
elif [ -x "$ROOT_DIR/runner/bin/llama-server" ] && [ -f "$MODEL_PATH" ]; then
  bash "$ROOT_DIR/runner/start-runner.sh" "$MODEL_PATH" >"$ROOT_DIR/runner/llama-server.log" 2>&1 &
  LLM_PID=$!
  READY=0
  for _ in $(seq 1 90); do
    if curl -sf "http://127.0.0.1:$LLM_PORT/health" >/dev/null 2>&1; then
      READY=1
      break
    fi
    if ! kill -0 "$LLM_PID" 2>/dev/null; then
      echo "  [FAIL] llama-server exited early; check $ROOT_DIR/runner/llama-server.log" >&2
      exit 1
    fi
    sleep 0.5
  done
  if [ "$READY" -ne 1 ]; then
    echo "  [FAIL] Timed out waiting for llama-server on 127.0.0.1:$LLM_PORT" >&2
    exit 1
  fi
  echo "  [OK] llama-server ready (PID $LLM_PID)."
else
  echo "  [WARN] llama-server or GGUF model missing; local LMDB queries still work offline."
fi

if [ "$NO_WEB" -eq 1 ]; then
  echo "[5/5] --no-web specified; background services are up. Run ./sot to open the shell."
  exit 0
fi

# ---------------------------------------------------------------------------
# 5. Read-Only HTTP API + Web Chat UI (foreground for systemd)
# ---------------------------------------------------------------------------
echo "[5/5] Starting Source of Truth Read-Only Web Server on http://$WEB_HOST:$WEB_PORT ..."
python3 "$ROOT_DIR/scripts/sot-web-server.py" \
  --host "$WEB_HOST" \
  --port "$WEB_PORT" \
  --db "$DB_PATH" &
WEB_PID=$!
wait "$WEB_PID"
