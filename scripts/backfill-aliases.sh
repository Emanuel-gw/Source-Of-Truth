#!/usr/bin/env bash
set -euo pipefail

# Extract Wikidata @en and @mul skos:altLabel aliases from latest-truthy.nt.bz2
# and insert them into labels-l2i ONLY (reverse lookup index), keeping canonical
# display labels in labels-i2l completely untouched.

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DB_DIR="${1:-$DIR/data/wikidata-full.lmdb/}"
DUMP_FILE="${2:-/home/emanuel/Documents/Projetos/AI-Related/latest-truthy.nt.bz2}"
WORK_DIR="$DIR/data/v5-build-tmp"
OUT_HEX="$WORK_DIR/tmp-aliases.hex"
CORES="$(nproc)"

mkdir -p "$WORK_DIR"
echo "=== skos:altLabel Alias Backfill ($CORES cores) ==="
echo "Dump: $DUMP_FILE"
echo "DB:   $DB_DIR"

echo "--- Stage 1: Extracting @en/@mul skos:altLabel lines (lbzip2 + LC_ALL=C grep -F) ---"
t0=$(date +%s)
lbzip2 -dc -n "$CORES" "$DUMP_FILE" \
  | LC_ALL=C grep -F 'skos/core#altLabel>' \
  | python3 -c '
import re, sys

ENT_Q = "<http://www.wikidata.org/entity/Q"
ENT_P = "<http://www.wikidata.org/entity/P"
ALT_PRED = "<http://www.w3.org/2004/02/skos/core#altLabel>"
TAG_PID = 1 << 62
SLUG_RE = re.compile(r"[^A-Z0-9]+")
CTRL_RE = re.compile(r"[\x00-\x1f\x7f]+")
NT_ESC_RE = re.compile(r"\\(u[0-9A-Fa-f]{4}|U[0-9A-Fa-f]{8}|[\"\\nrt])")
SIMPLE_ESC = {"\"": "\"", "\\": "\\", "n": " ", "r": " ", "t": " "}
ONE_CHAR_OK = frozenset({"H", "B", "C", "N", "O", "F", "P", "S", "K", "V", "Y", "I", "W", "U"})

def _sub(m):
    g = m.group(1)
    if len(g) == 1:
        return SIMPLE_ESC.get(g, g)
    try:
        cp = int(g[1:], 16)
        return " " if (cp < 0x20 or 0xD800 <= cp <= 0xDFFF) else chr(cp)
    except ValueError:
        return ""

def unescape(s):
    if "\\" in s:
        s = NT_ESC_RE.sub(_sub, s)
    if any(ord(c) < 32 for c in s):
        s = CTRL_RE.sub(" ", s)
    return s.strip()

def slugify(label):
    s = SLUG_RE.sub("-", label.upper()).strip("-")
    if not s or len(s) > 64:
        return ""
    if len(s) == 1 and s not in ONE_CHAR_OK:
        return ""
    return ("E-" + s) if s[0].isdigit() else s

n = 0
out = sys.stdout
for line in sys.stdin:
    is_q = line.startswith(ENT_Q)
    if not is_q and not line.startswith(ENT_P):
        continue
    sp1 = line.find(" ")
    if sp1 < 0:
        continue
    sp2 = line.find(" ", sp1 + 1)
    if sp2 < 0 or line[sp1 + 1 : sp2] != ALT_PRED:
        continue
    num_s = line[33 : sp1 - 1]
    if not num_s.isdigit():
        continue
    rest = line[sp2 + 1 :]
    if not rest.startswith("\""):
        continue
    if "\"@en ." in rest:
        end_q = rest.rfind("\"@en .")
    elif "\"@mul ." in rest:
        end_q = rest.rfind("\"@mul .")
    else:
        continue
    if end_q <= 1:
        continue
    slug = slugify(unescape(rest[1:end_q]))
    if not slug:
        continue
    sid = int(num_s) if is_q else (TAG_PID | int(num_s))
    out.write(f"{sid:016X}\t{slug}\n")
    n += 1
sys.stderr.write(f"[Extract altLabel] DONE: {n:,} aliases extracted.\n")
' > "$OUT_HEX"
t1=$(date +%s)
echo "Stage 1 finished in $((t1 - t0))s ($(wc -l < "$OUT_HEX") lines, $(du -sh "$OUT_HEX" | awk '{print $1}'))"

echo "--- Stage 2: Sorting & Inserting aliases into labels-l2i ---"
LC_ALL=C sort --parallel="$CORES" -S 4G -T "$WORK_DIR" -t $'\t' -k2,2 -k1,1 -u "$OUT_HEX" \
  | sbcl --noinform --non-interactive \
      --eval '(require :asdf)' \
      --eval "(asdf:load-asd (truename \"$DIR/source-of-truth.asd\"))" \
      --eval '(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))' \
      --eval '(in-package #:sot)' \
      --eval "(open-kb \"$DB_DIR\" :map-size (* 256 1024 1024 1024) :nosync t)" \
      --eval '(bulk-append-aliases-l2i *standard-input*)' \
      --eval '(close-kb)'

rm -f "$OUT_HEX"
echo "=== skos:altLabel Alias Backfill Complete ==="
