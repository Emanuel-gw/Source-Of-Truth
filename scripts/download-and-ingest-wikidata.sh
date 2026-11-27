#!/usr/bin/env bash
set -euo pipefail

# Resilient, resumable Full Wikidata download + LMDB ingestion pipeline.
#
# Phase A: Downloads latest-truthy.nt.bz2 using `curl -C -` in an auto-retry
#          loop so Wikimedia HTTP disconnects resume cleanly from the exact
#          byte offset instead of restarting from 0!
# Phase B: Streams the local compressed dump through `bzcat` -> Python filter
#          -> SBCL 64-bit BIGINT LMDB (`data/wikidata-full.lmdb/`).
# Phase C: Deletes the compressed dump file after successful ingestion to
#          reclaim ~80 GB of SSD space.
#
# Monitor anytime:  tail -f data/full-download-ingest.log

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DB_DIR="${1:-$DIR/data/wikidata-full.lmdb/}"
DUMP_FILE="$DIR/data/latest-truthy.nt.bz2"
URL="https://dumps.wikimedia.org/wikidatawiki/entities/latest-truthy.nt.bz2"
LOG_FILE="$DIR/data/full-download-ingest.log"

mkdir -p "$DIR/data"

echo "=== Resumable Full Wikidata Pipeline -> $DB_DIR ===" | tee "$LOG_FILE"
echo "Started at: $(date)" | tee -a "$LOG_FILE"

# Phase A: Resumable download with automatic reconnect on Wikimedia drops
echo "--- Phase A: Downloading $URL (resumable with curl -C -) ---" | tee -a "$LOG_FILE"
ATTEMPT=0
while true; do
  ATTEMPT=$((ATTEMPT + 1))
  echo "[Download attempt #$ATTEMPT at $(date)] current size: $(du -h "$DUMP_FILE" 2>/dev/null | cut -f1 || echo 0)" | tee -a "$LOG_FILE"
  if curl -fL -C - --connect-timeout 30 --speed-time 60 --speed-limit 10240 \
       -A 'SourceOfTruthPoC/4.0 (resumable full wikidata ingest)' \
       -o "$DUMP_FILE" "$URL" >> "$LOG_FILE" 2>&1; then
    echo "[Download] Complete at $(date): $(du -h "$DUMP_FILE")" | tee -a "$LOG_FILE"
    break
  else
    RC=$?
    echo "[Download] Interrupted (exit $RC) at $(date); resuming in 10s..." | tee -a "$LOG_FILE"
    sleep 10
  fi
done

# Pre-compile Lisp system before opening pipe
sbcl --non-interactive \
  --eval '(require :asdf)' \
  --eval "(asdf:load-asd (truename \"$DIR/source-of-truth.asd\"))" \
  --eval '(asdf:load-system :source-of-truth)' >> "$LOG_FILE" 2>&1

# Phase B: Stream local compressed dump into 64-bit LMDB (idempotent on existing keys!)
echo "--- Phase B: Streaming local dump into $DB_DIR ---" | tee -a "$LOG_FILE"
bzcat "$DUMP_FILE" \
  | python3 "$DIR/scripts/stream-wikidata-nt.py" 0 - 2>> "$LOG_FILE" \
  | sbcl --noinform --non-interactive \
      --eval '(require :asdf)' \
      --eval "(asdf:load-asd (truename \"$DIR/source-of-truth.asd\"))" \
      --eval '(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))' \
      --eval '(in-package #:sot)' \
      --eval "(open-kb \"$DB_DIR\" :map-size (* 256 1024 1024 1024))" \
      --eval '(register :relation (quote subclass-of) :transitive t :lazy t)' \
      --eval '(register :relation (quote located-in) :transitive t :lazy t)' \
      --eval '(import-tsv-stream *standard-input* :source :wikidata :chunk-size 100000 :progress-every 5000000)' \
      --eval '(close-kb)' \
  >> "$LOG_FILE" 2>&1

# Phase C: Clean up compressed dump to reclaim SSD space
echo "--- Phase C: Cleaning up $DUMP_FILE ---" | tee -a "$LOG_FILE"
rm -f "$DUMP_FILE"
echo "Finished at: $(date)" | tee -a "$LOG_FILE"
du -sh "$DB_DIR" | tee -a "$LOG_FILE"
