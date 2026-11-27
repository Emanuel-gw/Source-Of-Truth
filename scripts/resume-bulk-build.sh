#!/usr/bin/env bash
set -euo pipefail

# Resume Divide-and-Conquer Full-Wikidata Bulk Build from Stage 3b (POS64).
# Stage 1 (hex extraction) and Stage 3a (SPO64 — all 884M triples!) are already done!

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DB_DIR="${1:-$DIR/data/wikidata-full.lmdb/}"
TMP_TRIPLES="$DIR/data/tmp-triples.hex"
TMP_LABELS="$DIR/data/tmp-labels.hex"
SORT_TMP="$DIR/data/sort-tmp"
LOG_FILE="$DIR/data/bulk-build.log"
CORES="$(nproc)"

mkdir -p "$SORT_TMP"
rm -f "$SORT_TMP"/sort* 2>/dev/null || true

echo "=== Resuming Full-Wikidata Bulk Build from Stage 3b (POS64) at $(date) ===" | tee -a "$LOG_FILE"

# Empty only the interrupted POS64 sub-DB (leaves SPO64 100% intact!)
sbcl --noinform --non-interactive \
  --eval '(require :asdf)' \
  --eval "(asdf:load-asd (truename \"$DIR/source-of-truth.asd\"))" \
  --eval '(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))' \
  --eval '(in-package #:sot)' \
  --eval "(open-kb \"$DB_DIR\" :map-size (* 256 1024 1024 1024) :nosync t)" \
  --eval '(sot::with-store-txn (sot:*store* :read-only nil) (sot::lmdb-empty-dbi (sot::lmdb-store-active-txn sot:*store*) (sot::lmdb-store-dbi-pos sot:*store*)))' \
  --eval '(sot::lmdb-sync-env (sot::lmdb-store-env sot:*store*))' \
  --eval '(close-kb)' >> "$LOG_FILE" 2>&1

# Stage 3b: POS64
echo "--- Stage 3b: External Sort + MDB_APPEND -> POS64 ---" | tee -a "$LOG_FILE"
LC_ALL=C sort --parallel="$CORES" -S 6G -T "$SORT_TMP" -k2,2 -k3,3 -k1,1 -u "$TMP_TRIPLES" \
  | sbcl --noinform --non-interactive \
      --eval '(require :asdf)' \
      --eval "(asdf:load-asd (truename \"$DIR/source-of-truth.asd\"))" \
      --eval '(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))' \
      --eval '(in-package #:sot)' \
      --eval "(open-kb \"$DB_DIR\" :map-size (* 256 1024 1024 1024) :nosync t)" \
      --eval '(bulk-append-hex-index *standard-input* :pos)' \
      --eval '(close-kb)' >> "$LOG_FILE" 2>&1

# Stage 3c: OSP64
echo "--- Stage 3c: External Sort + MDB_APPEND -> OSP64 ---" | tee -a "$LOG_FILE"
LC_ALL=C sort --parallel="$CORES" -S 6G -T "$SORT_TMP" -k3,3 -k1,1 -k2,2 -u "$TMP_TRIPLES" \
  | sbcl --noinform --non-interactive \
      --eval '(require :asdf)' \
      --eval "(asdf:load-asd (truename \"$DIR/source-of-truth.asd\"))" \
      --eval '(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))' \
      --eval '(in-package #:sot)' \
      --eval "(open-kb \"$DB_DIR\" :map-size (* 256 1024 1024 1024) :nosync t)" \
      --eval '(bulk-append-hex-index *standard-input* :osp)' \
      --eval '(close-kb)' >> "$LOG_FILE" 2>&1

rm -f "$TMP_TRIPLES"

# Stage 3d: LABELS-I2L
echo "--- Stage 3d: External Sort + MDB_APPEND -> LABELS-I2L ---" | tee -a "$LOG_FILE"
LC_ALL=C sort --parallel="$CORES" -S 4G -T "$SORT_TMP" -t $'\t' -k1,1 -u "$TMP_LABELS" \
  | sbcl --noinform --non-interactive \
      --eval '(require :asdf)' \
      --eval "(asdf:load-asd (truename \"$DIR/source-of-truth.asd\"))" \
      --eval '(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))' \
      --eval '(in-package #:sot)' \
      --eval "(open-kb \"$DB_DIR\" :map-size (* 256 1024 1024 1024) :nosync t)" \
      --eval '(bulk-append-labels-i2l *standard-input*)' \
      --eval '(close-kb)' >> "$LOG_FILE" 2>&1

# Stage 3e: LABELS-L2I
echo "--- Stage 3e: External Sort + MDB_APPEND -> LABELS-L2I ---" | tee -a "$LOG_FILE"
LC_ALL=C sort --parallel="$CORES" -S 4G -T "$SORT_TMP" -t $'\t' -k2,2 -k1,1 -u "$TMP_LABELS" \
  | sbcl --noinform --non-interactive \
      --eval '(require :asdf)' \
      --eval "(asdf:load-asd (truename \"$DIR/source-of-truth.asd\"))" \
      --eval '(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))' \
      --eval '(in-package #:sot)' \
      --eval "(open-kb \"$DB_DIR\" :map-size (* 256 1024 1024 1024) :nosync t)" \
      --eval '(bulk-append-labels-l2i *standard-input*)' \
      --eval '(close-kb)' >> "$LOG_FILE" 2>&1

rm -f "$TMP_LABELS"
rmdir "$SORT_TMP" 2>/dev/null || true

echo "=== Finished at: $(date) ===" | tee -a "$LOG_FILE"
du -sh "$DB_DIR" | tee -a "$LOG_FILE"
printf 'status\nquit\n' | bash "$DIR/sot" "$DB_DIR" >> "$LOG_FILE" 2>&1
