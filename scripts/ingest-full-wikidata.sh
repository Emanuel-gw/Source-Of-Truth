#!/usr/bin/env bash
set -euo pipefail

# Direct zero-intermediate-file Full Wikidata streaming pipeline:
#   Wikimedia latest-truthy.nt.bz2 -> bzcat -> Python filter -> SBCL 64-bit LMDB
#
# Safe to monitor with:  tail -f data/full-ingest.log
# Safe to query mid-run (LMDB MVCC readers never block writers!):
#   bash sot data/wikidata-full.lmdb/

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DB_DIR="${1:-$DIR/data/wikidata-full.lmdb/}"
LOG_FILE="$DIR/data/full-ingest.log"

mkdir -p "$DIR/data"

echo "=== Starting Full Wikidata Direct Stream -> $DB_DIR ===" | tee "$LOG_FILE"
echo "Started at: $(date)" | tee -a "$LOG_FILE"

# Pre-compile the Lisp system before opening the pipe so SBCL starts cleanly
sbcl --non-interactive \
  --eval '(require :asdf)' \
  --eval "(asdf:load-asd (truename \"$DIR/source-of-truth.asd\"))" \
  --eval '(asdf:load-system :source-of-truth)' >> "$LOG_FILE" 2>&1

curl -sL --retry 5 --retry-delay 5 -A 'SourceOfTruthPoC/4.0 (full wikidata ingest)' \
  'https://dumps.wikimedia.org/wikidatawiki/entities/latest-truthy.nt.bz2' \
  | bzcat \
  | python3 "$DIR/scripts/stream-wikidata-nt.py" 0 - 2>> "$LOG_FILE" \
  | sbcl --noinform --non-interactive \
      --eval '(require :asdf)' \
      --eval "(asdf:load-asd (truename \"$DIR/source-of-truth.asd\"))" \
      --eval '(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))' \
      --eval '(in-package #:sot)' \
      --eval "(open-kb \"$DB_DIR\" :map-size (* 256 1024 1024 1024))" \
      --eval '(register :relation (quote subclass-of) :transitive t :lazy t)' \
      --eval '(register :relation (quote located-in) :transitive t :lazy t)' \
      --eval '(import-tsv-stream *standard-input* :source :wikidata :chunk-size 100000 :progress-every 2000000)' \
      --eval '(close-kb)' \
  >> "$LOG_FILE" 2>&1

echo "Finished at: $(date)" | tee -a "$LOG_FILE"
du -sh "$DB_DIR" | tee -a "$LOG_FILE"
