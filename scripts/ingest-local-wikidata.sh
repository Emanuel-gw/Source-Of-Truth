#!/usr/bin/env bash
set -euo pipefail

# Multi-core (lbzip2) local ingestion of data/latest-truthy.nt.bz2 into
# data/wikidata-full.lmdb/, skipping already-ingested prefix triples and
# cleaning up the 41 GB compressed dump upon completion.

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DB_DIR="${1:-$DIR/data/wikidata-full.lmdb/}"
SKIP="${2:-134000000}"
DUMP_FILE="$DIR/data/latest-truthy.nt.bz2"
LOG_FILE="$DIR/data/full-download-ingest.log"
CORES="$(nproc)"

if command -v lbzip2 >/dev/null 2>&1; then
  DECOMP="lbzip2 -dc -n $CORES"
else
  DECOMP="bzcat"
fi

echo "=== Multi-Core Local Wikidata Ingest ($DECOMP, skip=$SKIP) -> $DB_DIR ===" | tee "$LOG_FILE"
echo "Started at: $(date)" | tee -a "$LOG_FILE"

$DECOMP "$DUMP_FILE" \
  | python3 "$DIR/scripts/stream-wikidata-nt.py" 0 - "$SKIP" 2>> "$LOG_FILE" \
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

echo "--- Cleaning up $DUMP_FILE ---" | tee -a "$LOG_FILE"
rm -f "$DUMP_FILE"
echo "Finished at: $(date)" | tee -a "$LOG_FILE"
du -sh "$DB_DIR" | tee -a "$LOG_FILE"
