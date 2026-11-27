#!/usr/bin/env python3
"""
scripts/extract-wikidata-hex.py

Single-pass extractor for the Divide-and-Conquer MDB_APPEND bulk loader.
Reads Wikidata truthy N-Triples from stdin and writes:
  1. triples_out: fixed 16-char uppercase hex uint64 triples:
       "<16hexS> <16hexP> <16hexO>\n"
     using the EXACT 64-bit bit-tagging of src/store.lisp:
       - Q<N> -> N
       - P<N> -> (1 << 62) | N
       - 15 custom predicates -> (2 << 62) | (1..15)
  2. labels_out: "<16hexE>\t<SLUG>\n"

Because 16-char uppercase hex sorts identically to big-endian uint64 bytes,
GNU `sort --parallel=12 -S 6G` produces strictly ascending keys ready for
zero-page-fault LMDB MDB_APPEND!
"""

import os
import re
import sys
import time

ENT_PREFIX = "<http://www.wikidata.org/entity/Q"
PROP_PREFIX = "<http://www.wikidata.org/prop/direct/P"
LABEL_PRED = "<http://www.w3.org/2000/01/rdf-schema#label>"

TAG_PID = 1 << 62
TAG_DICT = 2 << 62

# Exact same order as *WIKIDATA-CUSTOM-PREDICATES* in src/importer.lisp!
CUSTOM_PRED_IDS = {
    "P31":   TAG_DICT | 1,   # IS-A
    "P279":  TAG_DICT | 2,   # SUBCLASS-OF
    "P171":  TAG_DICT | 2,   # SUBCLASS-OF (biological taxon parent)
    "P131":  TAG_DICT | 3,   # LOCATED-IN
    "P17":   TAG_DICT | 4,   # COUNTRY
    "P36":   TAG_DICT | 5,   # CAPITAL
    "P30":   TAG_DICT | 6,   # CONTINENT
    "P397":  TAG_DICT | 7,   # ORBITS
    "P27":   TAG_DICT | 8,   # CITIZEN-OF
    "P106":  TAG_DICT | 9,   # OCCUPATION
    "P19":   TAG_DICT | 10,  # BIRTHPLACE
    "P50":   TAG_DICT | 11,  # AUTHOR
    "P361":  TAG_DICT | 12,  # PART-OF
    "P527":  TAG_DICT | 13,  # HAS-PART
    "P1086": TAG_DICT | 14,  # ATOMIC-NUMBER
    "P246":  TAG_DICT | 15,  # ELEMENT-SYMBOL
}

SLUG_RE = re.compile(r"[^A-Z0-9]+")


def slugify(label: str) -> str:
    s = SLUG_RE.sub("-", label.upper()).strip("-")
    if not s or len(s) > 64:
        return ""
    if s[0].isdigit():
        s = "E-" + s
    return s


def main():
    triples_path = sys.argv[1]
    labels_path = sys.argv[2]
    max_triples = int(sys.argv[3]) if len(sys.argv) > 3 else 0

    os.makedirs(os.path.dirname(triples_path) or ".", exist_ok=True)
    t_count = 0
    l_count = 0
    lines_seen = 0
    t0 = time.time()
    next_report = 10_000_000

    with (
        open(triples_path, "w", encoding="ascii", buffering=4 * 1024 * 1024) as tout,
        open(labels_path, "w", encoding="utf-8", buffering=2 * 1024 * 1024) as lout,
    ):
        for line in sys.stdin:
            lines_seen += 1
            if not line.startswith(ENT_PREFIX):
                continue
            sp1 = line.find(" ")
            if sp1 < 0:
                continue
            sp2 = line.find(" ", sp1 + 1)
            if sp2 < 0:
                continue

            s_num_str = line[33 : sp1 - 1]
            if not s_num_str.isdigit():
                continue
            s_id = int(s_num_str)
            pred_uri = line[sp1 + 1 : sp2]

            if pred_uri.startswith(PROP_PREFIX):
                obj_start = sp2 + 1
                if line.startswith(ENT_PREFIX, obj_start):
                    sp3 = line.find(" ", obj_start)
                    if sp3 > obj_start:
                        o_num_str = line[obj_start + 33 : sp3 - 1]
                        if o_num_str.isdigit():
                            p_code = pred_uri[37:-1]
                            p_id = CUSTOM_PRED_IDS.get(p_code)
                            if p_id is None:
                                p_num_str = p_code[1:]
                                if not p_num_str.isdigit():
                                    continue
                                p_id = TAG_PID | int(p_num_str)
                            o_id = int(o_num_str)
                            tout.write(f"{s_id:016X} {p_id:016X} {o_id:016X}\n")
                            t_count += 1
            elif pred_uri == LABEL_PRED:
                rest = line[sp2 + 1 :]
                if rest.startswith('"') and '"@en .' in rest:
                    end_q = rest.rfind('"@en .')
                    if end_q > 1:
                        slug = slugify(rest[1:end_q])
                        if slug:
                            lout.write(f"{s_id:016X}\t{slug}\n")
                            l_count += 1

            total = t_count + l_count
            if total >= next_report:
                dt = time.time() - t0
                print(
                    f"[Extract] {t_count:,} triples + {l_count:,} labels "
                    f"({lines_seen:,} raw lines, {dt:.1f}s, {total/dt:,.0f}/s)",
                    flush=True,
                )
                next_report += 10_000_000

            if max_triples > 0 and total >= max_triples:
                break

    dt = time.time() - t0
    print(
        f"[Extract] DONE: {t_count:,} triples + {l_count:,} labels "
        f"({lines_seen:,} raw lines) in {dt:.1f}s ({(t_count+l_count)/max(dt,0.001):,.0f}/s).",
        flush=True,
    )


if __name__ == "__main__":
    main()
