#!/usr/bin/env python3
"""
scripts/stream-wikidata-nt.py

Streams Wikidata's live compressed truthy N-Triples dump directly from
Wikimedia (no need to download the 90GB file!), extracts clean entity-to-entity
statements + English labels, and writes N triples as TSV (S<tab>P<tab>O) to
data/wikidata-10m.tsv.

Usage:
  curl -sL -A 'SourceOfTruthPoC/3.0' \
    https://dumps.wikimedia.org/wikidatawiki/entities/latest-truthy.nt.bz2 \
    | bzcat | python3 scripts/stream-wikidata-nt.py 10000000 data/wikidata-10m.tsv
"""

import os
import re
import sys
import time

ENT_PREFIX = "<http://www.wikidata.org/entity/Q"
PROP_PREFIX = "<http://www.wikidata.org/prop/direct/P"
LABEL_PRED = "<http://www.w3.org/2000/01/rdf-schema#label>"

# Map high-value Wikidata properties to clean human-readable predicate names
PRED_MAP = {
    "P31":  "IS-A",
    "P279": "SUBCLASS-OF",
    "P171": "SUBCLASS-OF",
    "P131": "LOCATED-IN",
    "P17":  "COUNTRY",
    "P36":  "CAPITAL",
    "P30":  "CONTINENT",
    "P397": "ORBITS",
    "P27":  "CITIZEN-OF",
    "P106": "OCCUPATION",
    "P19":  "BIRTHPLACE",
    "P50":  "AUTHOR",
    "P361": "PART-OF",
    "P527": "HAS-PART",
    "P1086": "ATOMIC-NUMBER",
    "P246": "ELEMENT-SYMBOL",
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
    target_arg = sys.argv[1] if len(sys.argv) > 1 else "0"
    target = 0 if target_arg.lower() in ("0", "all") else int(target_arg)
    out_path = sys.argv[2] if len(sys.argv) > 2 else "-"
    skip = int(sys.argv[3]) if len(sys.argv) > 3 else 0

    count = 0
    emitted = 0
    lines_seen = 0
    t0 = time.time()
    next_report = 2_000_000 if target == 0 else 500_000

    use_stdout = out_path == "-"
    if not use_stdout:
        os.makedirs(os.path.dirname(out_path) or ".", exist_ok=True)
    out = sys.stdout if use_stdout else open(out_path, "w", encoding="utf-8", buffering=1024 * 1024)
    log = sys.stderr

    try:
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
            subj_uri = line[:sp1]
            pred_uri = line[sp1 + 1 : sp2]

            s_id = subj_uri[32:-1]

            if pred_uri.startswith(PROP_PREFIX):
                obj_start = sp2 + 1
                if line.startswith(ENT_PREFIX, obj_start):
                    sp3 = line.find(" ", obj_start)
                    if sp3 > obj_start:
                        count += 1
                        if count > skip:
                            p_id = pred_uri[37:-1]
                            p_name = PRED_MAP.get(p_id, p_id)
                            o_id = line[obj_start + 32 : sp3 - 1]
                            out.write(f"{s_id}\t{p_name}\t{o_id}\n")
                            emitted += 1
            elif pred_uri == LABEL_PRED:
                rest = line[sp2 + 1 :]
                if rest.startswith('"') and '"@en .' in rest:
                    end_q = rest.rfind('"@en .')
                    if end_q > 1:
                        slug = slugify(rest[1:end_q])
                        if slug:
                            count += 1
                            if count > skip:
                                out.write(f"{s_id}\tLABEL\t{slug}\n")
                                emitted += 1

            if count >= next_report:
                dt = time.time() - t0
                goal = "ALL" if target == 0 else f"{target:,}"
                print(
                    f"[Stream] {count:,} / {goal} triples (emitted {emitted:,}, "
                    f"{lines_seen:,} raw lines, {dt:.1f}s, {count/dt:,.0f} triples/s)",
                    file=log,
                    flush=True,
                )
                next_report += 2_000_000 if target == 0 else 500_000

            if target > 0 and count >= target:
                break
    finally:
        out.flush()
        if not use_stdout:
            out.close()

    dt = time.time() - t0
    print(
        f"[Stream] FINISHED: {count:,} total ({emitted:,} emitted) real Wikidata triples "
        f"in {dt:.1f}s ({count/max(dt,0.001):,.0f} triples/s).",
        file=log,
        flush=True,
    )


if __name__ == "__main__":
    main()
