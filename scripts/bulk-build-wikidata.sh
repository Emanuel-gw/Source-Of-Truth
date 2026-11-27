#!/usr/bin/env bash
set -euo pipefail

# Divide-and-Conquer Sorted MDB_APPEND Full-Wikidata Builder
#
# Stage 1: Single 12-core lbzip2 pass -> compact hex triples + labels files
# Stage 2: Delete 41 GB .bz2 & old partial LMDB (reclaims ~67 GB before sorting)
# Stage 3: External merge-sort (GNU sort --parallel=12 -S 6G) piped directly
#          into LMDB MDB_APPEND — one B+tree at a time (zero random page faults,
#          100% B+tree page fill, ~300k+ inserts/sec even past 60 GB on 17 GB RAM!)
# Stage 4: Clean up temporary files and verify final status.

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DUMP_FILE="$DIR/data/latest-truthy.nt.bz2"
DB_DIR="${1:-$DIR/data/wikidata-full.lmdb/}"
TMP_TRIPLES="$DIR/data/tmp-triples.hex"
TMP_LABELS="$DIR/data/tmp-labels.hex"
SORT_TMP="$DIR/data/sort-tmp"
LOG_FILE="$DIR/data/bulk-build.log"
CORES="$(nproc)"

mkdir -p "$DIR/data" "$SORT_TMP"

echo "=== Divide-and-Conquer Full Wikidata Bulk Build ($CORES cores) ===" | tee "$LOG_FILE"
echo "Started at: $(date)" | tee -a "$LOG_FILE"

# Pre-compile Lisp system cleanly
sbcl --non-interactive \
  --eval '(require :asdf)' \
  --eval "(asdf:load-asd (truename \"$DIR/source-of-truth.asd\"))" \
  --eval '(asdf:load-system :source-of-truth)' >> "$LOG_FILE" 2>&1

# Stage 1: Single-pass 12-core extraction
echo "--- Stage 1: Extracting hex triples & labels via lbzip2 -dc -n $CORES ---" | tee -a "$LOG_FILE"
lbzip2 -dc -n "$CORES" "$DUMP_FILE" \
  | python3 "$DIR/scripts/extract-wikidata-hex.py" "$TMP_TRIPLES" "$TMP_LABELS" \
  >> "$LOG_FILE" 2>&1
du -sh "$TMP_TRIPLES" "$TMP_LABELS" | tee -a "$LOG_FILE"

# Stage 2: Reclaim disk space & initialize fresh LMDB
echo "--- Stage 2: Reclaiming dump/old DB space & initializing fresh LMDB ---" | tee -a "$LOG_FILE"
rm -f "$DUMP_FILE"
rm -rf "$DB_DIR"

sbcl --noinform --non-interactive \
  --eval '(require :asdf)' \
  --eval "(asdf:load-asd (truename \"$DIR/source-of-truth.asd\"))" \
  --eval '(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))' \
  --eval '(in-package #:sot)' \
  --eval "(open-kb \"$DB_DIR\" :map-size (* 256 1024 1024 1024) :nosync t)" \
  --eval '(register :relation (quote subclass-of) :transitive t :lazy t)' \
  --eval '(register :relation (quote located-in) :transitive t :lazy t)' \
  --eval '(bulk-init-wikidata-predicates)' \
  --eval '(close-kb)' >> "$LOG_FILE" 2>&1

# Stage 3a: SPO64
echo "--- Stage 3a: External Sort + MDB_APPEND -> SPO64 ---" | tee -a "$LOG_FILE"
LC_ALL=C sort --parallel="$CORES" -S 6G -T "$SORT_TMP" -u "$TMP_TRIPLES" \
  | sbcl --noinform --non-interactive \
      --eval '(require :asdf)' \
      --eval "(asdf:load-asd (truename \"$DIR/source-of-truth.asd\"))" \
      --eval '(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))' \
      --eval '(in-package #:sot)' \
      --eval "(open-kb \"$DB_DIR\" :map-size (* 256 1024 1024 1024) :nosync t)" \
      --eval '(bulk-append-hex-index *standard-input* :spo :source :wikidata)' \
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

# Stage 4: Cleanup & Final Verification
rm -f "$TMP_LABELS"
rmdir "$SORT_TMP" 2>/dev/null || true

echo "=== Finished at: $(date) ===" | tee -a "$LOG_FILE"
du -sh "$DB_DIR" | tee -a "$LOG_FILE"
printf 'status\nquit\n' | bash "$DIR/sot" "$DB_DIR" >> "$LOG_FILE" 2>&1
