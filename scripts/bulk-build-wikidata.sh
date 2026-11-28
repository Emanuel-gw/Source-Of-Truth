#!/usr/bin/env bash
set -euo pipefail

# Divide-and-Conquer Sorted MDB_APPEND Full-Wikidata Dual-LMDB Builder (v5.0)
#
# Builds:
#   1. Entity Graph LMDB:  <DB_DIR>          (spo64, pos64, osp64, labels-i2l, labels-l2i)
#   2. Literal LMDB:       <LIT_DIR>         (lit-spo, lit-pos, desc-i2d)
#
# Safety invariants:
#   - NEVER touches data/wikidata-full.lmdb/ (defaults to data/wikidata-v5.lmdb/)
#   - NEVER deletes latest-truthy.nt.bz2
#   - Uses NVMe SORT_TMP only (never HDD)
#   - Never uses rm -rf

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DB_DIR="${1:-$DIR/data/wikidata-v5.lmdb/}"
DUMP_FILE="${2:-/home/emanuel/Documents/Projetos/AI-Related/latest-truthy.nt.bz2}"
MAX_LINES="${3:-0}"

DB_STEM="${DB_DIR%/}"
if [[ "$DB_STEM" == *.lmdb ]]; then
  LIT_DIR="${DB_STEM%.lmdb}-literals.lmdb/"
else
  LIT_DIR="${DB_STEM}-literals.lmdb/"
fi

WORK_DIR="${WORK_DIR:-$DIR/data/v5-build-tmp}"
TMP_TRIPLES="$WORK_DIR/tmp-triples.hex"
TMP_LABELS="$WORK_DIR/tmp-labels.hex"
TMP_LITERALS="$WORK_DIR/tmp-literals.tsv"
TMP_LITPOS="$WORK_DIR/tmp-litpos.tsv"
TMP_DESCS="$WORK_DIR/tmp-descs.tsv"
SORT_TMP="$WORK_DIR/sort-tmp"
LOG_FILE="$WORK_DIR/bulk-build-v5.log"
CORES="$(nproc)"

mkdir -p "$WORK_DIR" "$SORT_TMP"

echo "=== v5.0 Dual-LMDB Wikidata Bulk Build ($CORES cores) ===" | tee "$LOG_FILE"
echo "Started at:   $(date)" | tee -a "$LOG_FILE"
echo "Dump file:    $DUMP_FILE (max_lines=$MAX_LINES)" | tee -a "$LOG_FILE"
echo "Entity LMDB:  $DB_DIR" | tee -a "$LOG_FILE"
echo "Literal LMDB: $LIT_DIR" | tee -a "$LOG_FILE"

if [[ -e "$DB_DIR/data.mdb" || -e "$LIT_DIR/data.mdb" ]]; then
  echo "[Error] Target DB already exists ($DB_DIR or $LIT_DIR). Choose a fresh directory." | tee -a "$LOG_FILE"
  exit 1
fi

# Pre-compile Lisp system cleanly
sbcl --non-interactive \
  --eval '(require :asdf)' \
  --eval "(asdf:load-asd (truename \"$DIR/source-of-truth.asd\"))" \
  --eval '(asdf:load-system :source-of-truth)' >> "$LOG_FILE" 2>&1

# Stage 1: Single-pass parallel extraction
echo "--- Stage 1: Extracting entities, literals, labels & descriptions ---" | tee -a "$LOG_FILE"
if [[ "$MAX_LINES" -gt 0 ]]; then
  ( set +o pipefail; lbzip2 -dc -n "$CORES" "$DUMP_FILE" 2>/dev/null \
    | head -n "$MAX_LINES" \
    | python3 "$DIR/scripts/extract-wikidata-hex.py" \
        "$TMP_TRIPLES" "$TMP_LABELS" "$TMP_LITERALS" "$TMP_LITPOS" "$TMP_DESCS" ) \
    >> "$LOG_FILE" 2>&1
else
  lbzip2 -dc -n "$CORES" "$DUMP_FILE" \
    | python3 "$DIR/scripts/extract-wikidata-hex.py" \
        "$TMP_TRIPLES" "$TMP_LABELS" "$TMP_LITERALS" "$TMP_LITPOS" "$TMP_DESCS" \
    >> "$LOG_FILE" 2>&1
fi
du -sh "$TMP_TRIPLES" "$TMP_LABELS" "$TMP_LITERALS" "$TMP_LITPOS" "$TMP_DESCS" | tee -a "$LOG_FILE"

# Stage 2: Initialize fresh Dual-LMDB
echo "--- Stage 2: Initializing fresh Dual-LMDB ---" | tee -a "$LOG_FILE"
sbcl --noinform --non-interactive \
  --eval '(require :asdf)' \
  --eval "(asdf:load-asd (truename \"$DIR/source-of-truth.asd\"))" \
  --eval '(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))' \
  --eval '(in-package #:sot)' \
  --eval "(open-kb \"$DB_DIR\" :literals-dir \"$LIT_DIR\" :create-literals t :map-size (* 256 1024 1024 1024) :lit-map-size (* 128 1024 1024 1024) :nosync t)" \
  --eval '(register :relation (quote subclass-of) :transitive t :lazy t)' \
  --eval '(register :relation (quote located-in) :transitive t :lazy t)' \
  --eval '(bulk-init-wikidata-predicates)' \
  --eval '(close-kb)' >> "$LOG_FILE" 2>&1

run_sbcl_append() {
  local expr="$1"
  sbcl --noinform --non-interactive \
    --eval '(require :asdf)' \
    --eval "(asdf:load-asd (truename \"$DIR/source-of-truth.asd\"))" \
    --eval '(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))' \
    --eval '(in-package #:sot)' \
    --eval "(open-kb \"$DB_DIR\" :literals-dir \"$LIT_DIR\" :map-size (* 256 1024 1024 1024) :lit-map-size (* 128 1024 1024 1024) :nosync t)" \
    --eval "$expr" \
    --eval '(close-kb)' >> "$LOG_FILE" 2>&1
}

# Stage 3a: SPO64
echo "--- Stage 3a: External Sort + MDB_APPEND -> SPO64 ---" | tee -a "$LOG_FILE"
LC_ALL=C sort --parallel="$CORES" -S 6G -T "$SORT_TMP" -u "$TMP_TRIPLES" \
  | run_sbcl_append '(bulk-append-hex-index *standard-input* :spo :source :wikidata)'

# Stage 3b: POS64
echo "--- Stage 3b: External Sort + MDB_APPEND -> POS64 ---" | tee -a "$LOG_FILE"
LC_ALL=C sort --parallel="$CORES" -S 6G -T "$SORT_TMP" -k2,2 -k3,3 -k1,1 -u "$TMP_TRIPLES" \
  | run_sbcl_append '(bulk-append-hex-index *standard-input* :pos)'

# Stage 3c: OSP64
echo "--- Stage 3c: External Sort + MDB_APPEND -> OSP64 ---" | tee -a "$LOG_FILE"
LC_ALL=C sort --parallel="$CORES" -S 6G -T "$SORT_TMP" -k3,3 -k1,1 -k2,2 -u "$TMP_TRIPLES" \
  | run_sbcl_append '(bulk-append-hex-index *standard-input* :osp)'
rm -f "$TMP_TRIPLES"

# Stage 3d: LABELS-I2L
echo "--- Stage 3d: External Sort + MDB_APPEND -> LABELS-I2L ---" | tee -a "$LOG_FILE"
LC_ALL=C sort --parallel="$CORES" -S 4G -T "$SORT_TMP" -t $'\t' -k1,1 -u "$TMP_LABELS" \
  | run_sbcl_append '(bulk-append-labels-i2l *standard-input*)'

# Stage 3e: LABELS-L2I
echo "--- Stage 3e: External Sort + MDB_APPEND -> LABELS-L2I ---" | tee -a "$LOG_FILE"
LC_ALL=C sort --parallel="$CORES" -S 4G -T "$SORT_TMP" -t $'\t' -k2,2 -k1,1 -u "$TMP_LABELS" \
  | run_sbcl_append '(bulk-append-labels-l2i *standard-input*)'
rm -f "$TMP_LABELS"

# Stage 3f: LIT-SPO
echo "--- Stage 3f: External Sort + MDB_APPEND -> LIT-SPO ---" | tee -a "$LOG_FILE"
LC_ALL=C sort --parallel="$CORES" -S 6G -T "$SORT_TMP" -u "$TMP_LITERALS" \
  | run_sbcl_append '(bulk-append-lit-spo *standard-input*)'
rm -f "$TMP_LITERALS"

# Stage 3g: LIT-POS (reverse literal index)
echo "--- Stage 3g: External Sort + MDB_APPEND -> LIT-POS ---" | tee -a "$LOG_FILE"
LC_ALL=C sort --parallel="$CORES" -S 6G -T "$SORT_TMP" -t $'\t' -k1,1 -k2,2 -k3,3 -u "$TMP_LITPOS" \
  | run_sbcl_append '(bulk-append-lit-pos *standard-input*)'
rm -f "$TMP_LITPOS"

# Stage 3h: DESC-I2D (English descriptions)
echo "--- Stage 3h: External Sort + MDB_APPEND -> DESC-I2D ---" | tee -a "$LOG_FILE"
LC_ALL=C sort --parallel="$CORES" -S 4G -T "$SORT_TMP" -t $'\t' -k1,1 -u "$TMP_DESCS" \
  | run_sbcl_append '(bulk-append-descs *standard-input*)'
rm -f "$TMP_DESCS"

rmdir "$SORT_TMP" 2>/dev/null || true

echo "=== Finished at: $(date) ===" | tee -a "$LOG_FILE"
du -sh "$DB_DIR" "$LIT_DIR" | tee -a "$LOG_FILE"
printf 'status\nquit\n' | bash "$DIR/sot" "$DB_DIR" >> "$LOG_FILE" 2>&1
