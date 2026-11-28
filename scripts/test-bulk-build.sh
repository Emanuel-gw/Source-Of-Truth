#!/usr/bin/env bash
set -euo pipefail

# Quick v5.0 Dual-LMDB smoke test on the first 100k lines of latest-truthy.nt.bz2.
# Uses /tmp/sot-test-bulk-* and cleans up via Python shutil.rmtree (no rm -rf).

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DUMP_FILE="${1:-/home/emanuel/Documents/Projetos/AI-Related/latest-truthy.nt.bz2}"
DB_DIR="/tmp/sot-test-bulk.lmdb/"
LIT_DIR="/tmp/sot-test-bulk-literals.lmdb/"
WORK_DIR="/tmp/sot-test-bulk-work"

python3 -c '
import os, shutil
for p in ("/tmp/sot-test-bulk.lmdb", "/tmp/sot-test-bulk-literals.lmdb", "/tmp/sot-test-bulk-work"):
    if os.path.exists(p):
        shutil.rmtree(p)
'

WORK_DIR="$WORK_DIR" bash "$DIR/scripts/bulk-build-wikidata.sh" "$DB_DIR" "$DUMP_FILE" 500000

printf 'status\nask belgium capital ?c\nask belgium P1082 ?pop\nask belgium P297 ?iso\nquit\n' \
  | bash "$DIR/sot" "$DB_DIR"

du -sh "$DB_DIR" "$LIT_DIR"

python3 -c '
import os, shutil
for p in ("/tmp/sot-test-bulk.lmdb", "/tmp/sot-test-bulk-literals.lmdb", "/tmp/sot-test-bulk-work"):
    if os.path.exists(p):
        shutil.rmtree(p)
'
