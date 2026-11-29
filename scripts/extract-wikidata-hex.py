#!/usr/bin/env python3
"""
scripts/extract-wikidata-hex.py (v5.0 Full Truthy: Entities + Literals + Descriptions)

Single-pass extractor for the Divide-and-Conquer MDB_APPEND Dual-LMDB bulk loader.
Reads Wikidata truthy N-Triples from stdin and writes:
  1. triples_out:  "<16hexS> <16hexP> <16hexO>\n"       (Entity graph: Q -> P -> Q)
  2. labels_out:   "<16hexE>\t<SLUG>\n"                 (English labels for Q<N> AND P<N>)
  3. literals_out: "<16hexS>\t<16hexP>\t<TAG>\t<VAL>\n" (All useful numbers, dates, strings, coords, URIs)
  4. litpos_out:   "<16hexP>\t<norm_val>\t<16hexS>\n"   (Reverse literal index for numbers/dates/short strings)
  5. descs_out:    "<16hexE>\t<DESC>\n"                 (English descriptions for Q<N> & P<N>)

Option B filtering (useful historical/scientific/factual data, zero scholarly biblio bloat):
  - Entity graph drops P2860 ("cites work", ~300-350M scholarly citation edges).
  - Literals drop P2093 ("author name string" on scholarly papers), P304 (pages),
    P433 (issue), P478 (volume), blank nodes, and MathML XML blobs.
  - All other Q->P->Q relations and all numbers, dates, strings, coordinates,
    @en monolingual text, and URLs are preserved!

Exact 64-bit bit-tagging matching src/store.lisp:
  - Q<N>                -> N
  - P<N>                -> (1 << 62) | N
  - 15 custom predicates -> (2 << 62) | (1..15)
"""

import os
import re
import sys
import time

ENT_Q_PREFIX = "<http://www.wikidata.org/entity/Q"
ENT_P_PREFIX = "<http://www.wikidata.org/entity/P"
PROP_PREFIX = "<http://www.wikidata.org/prop/direct/P"
LABEL_PRED = "<http://www.w3.org/2000/01/rdf-schema#label>"
DESC_PRED = "<http://schema.org/description>"

DT_DECIMAL = "<http://www.w3.org/2001/XMLSchema#decimal>"
DT_INTEGER = "<http://www.w3.org/2001/XMLSchema#integer>"
DT_DATETIME = "<http://www.w3.org/2001/XMLSchema#dateTime>"
DT_WKT = "<http://www.opengis.net/ont/geosparql#wktLiteral>"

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

# Option B: drop pure scholarly-paper citation & biblio-stub noise
BLOCKED_GRAPH_PREDS = {"P2860"}
BLOCKED_LITERAL_PREDS = {"P2093", "P304", "P433", "P478"}

SLUG_RE = re.compile(r"[^A-Z0-9]+")
CTRL_RE = re.compile(r"[\x00-\x1f\x7f]+")
NT_ESC_RE = re.compile(r'\\(u[0-9A-Fa-f]{4}|U[0-9A-Fa-f]{8}|["\\nrt])')
WKT_POINT_RE = re.compile(r"Point\(\s*([+-]?[0-9.eE+-]+)\s+([+-]?[0-9.eE+-]+)\s*\)")

_SIMPLE_ESC = {'"': '"', "\\": "\\", "n": " ", "r": " ", "t": " "}


def _nt_unescape_sub(m: re.Match) -> str:
    g = m.group(1)
    if len(g) == 1:
        return _SIMPLE_ESC.get(g, g)
    try:
        cp = int(g[1:], 16)
        if cp < 0x20 or (0xD800 <= cp <= 0xDFFF):
            return " "
        return chr(cp)
    except ValueError:
        return ""


def unescape_nt(s: str) -> str:
    if "\\" in s:
        s = NT_ESC_RE.sub(_nt_unescape_sub, s)
    if any(ord(c) < 32 for c in s):
        s = CTRL_RE.sub(" ", s)
    return s.strip()


def slugify(label: str) -> str:
    s = SLUG_RE.sub("-", label.upper()).strip("-")
    if not s or len(s) > 64:
        return ""
    if s[0].isdigit():
        s = "E-" + s
    return s


def resolve_pred_id(p_code: str):
    pid = CUSTOM_PRED_IDS.get(p_code)
    if pid is not None:
        return pid
    p_num_str = p_code[1:]
    if not p_num_str.isdigit():
        return None
    return TAG_PID | int(p_num_str)


def format_coord_num(val_str: str) -> str:
    try:
        f = float(val_str)
        s = f"{f:.6f}".rstrip("0").rstrip(".")
        return s if s != "-0" else "0"
    except ValueError:
        return val_str


def main():
    if len(sys.argv) < 3:
        print(
            "Usage: extract-wikidata-hex.py <triples_out> <labels_out> "
            "[literals_out] [litpos_out] [descs_out] [max_lines]",
            file=sys.stderr,
        )
        sys.exit(2)

    triples_path = sys.argv[1]
    labels_path = sys.argv[2]
    literals_path = sys.argv[3] if len(sys.argv) > 3 and sys.argv[3] != "-" else None
    litpos_path = sys.argv[4] if len(sys.argv) > 4 and sys.argv[4] != "-" else None
    descs_path = sys.argv[5] if len(sys.argv) > 5 and sys.argv[5] != "-" else None
    max_lines = int(sys.argv[6]) if len(sys.argv) > 6 else 0

    for p in (triples_path, labels_path, literals_path, litpos_path, descs_path):
        if p:
            os.makedirs(os.path.dirname(p) or ".", exist_ok=True)

    t_count = 0
    l_count = 0
    l_mul_count = 0
    lit_count = 0
    lpos_count = 0
    desc_count = 0
    skipped_bloat = 0
    lines_seen = 0
    cur_label_eid = -1
    cur_label_has_en = False
    cur_label_mul_slug = ""
    t0 = time.time()
    next_report = 25_000_000

    tout = open(triples_path, "w", encoding="ascii", buffering=4 * 1024 * 1024)
    lout = open(labels_path, "w", encoding="utf-8", buffering=2 * 1024 * 1024)
    litout = open(literals_path, "w", encoding="utf-8", buffering=4 * 1024 * 1024) if literals_path else None
    lposout = open(litpos_path, "w", encoding="utf-8", buffering=4 * 1024 * 1024) if litpos_path else None
    dout = open(descs_path, "w", encoding="utf-8", buffering=2 * 1024 * 1024) if descs_path else None

    try:
        for line in sys.stdin:
            lines_seen += 1
            if max_lines > 0 and lines_seen > max_lines:
                break

            # Subject: Q<N> or P<N>
            is_q = line.startswith(ENT_Q_PREFIX)
            if not is_q and not line.startswith(ENT_P_PREFIX):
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
            s_id = int(s_num_str) if is_q else (TAG_PID | int(s_num_str))
            pred_uri = line[sp1 + 1 : sp2]

            # 1. Truthy claims (wdt:P*) on Q<N> entities
            if is_q and pred_uri.startswith(PROP_PREFIX):
                p_code = pred_uri[37:-1]
                obj_start = sp2 + 1
                ch0 = line[obj_start] if obj_start < len(line) else ""

                # 1a. Entity-to-entity link: Q -> P -> Q
                if ch0 == "<" and line.startswith(ENT_Q_PREFIX, obj_start):
                    if p_code in BLOCKED_GRAPH_PREDS:
                        skipped_bloat += 1
                        continue
                    sp3 = line.find(" ", obj_start)
                    if sp3 > obj_start:
                        o_num_str = line[obj_start + 33 : sp3 - 1]
                        if o_num_str.isdigit():
                            p_id = resolve_pred_id(p_code)
                            if p_id is not None:
                                o_id = int(o_num_str)
                                tout.write(f"{s_id:016X} {p_id:016X} {o_id:016X}\n")
                                t_count += 1
                    continue

                # 1b. Literal / URI claim -> Companion Literal LMDB
                if litout is None:
                    continue
                if p_code in BLOCKED_LITERAL_PREDS:
                    skipped_bloat += 1
                    continue

                p_id = resolve_pred_id(p_code)
                if p_id is None:
                    continue

                if ch0 == '"':
                    # Find end of N-Triples object (" ." at end of line)
                    obj = line[obj_start:].rstrip()
                    if not obj.endswith(" ."):
                        continue
                    obj = obj[:-2]

                    tag = None
                    val = None
                    index_pos = False

                    dt_idx = obj.rfind('"^^<')
                    if dt_idx > 0:
                        raw_val = obj[1:dt_idx]
                        dt_uri = obj[dt_idx + 3 :]
                        if dt_uri == DT_DECIMAL or dt_uri == DT_INTEGER:
                            v = raw_val.lstrip("+")
                            if v:
                                if "." not in v and "e" not in v and "E" not in v:
                                    tag = "I"
                                else:
                                    tag = "D"
                                val = v
                                index_pos = len(v) <= 64
                        elif dt_uri == DT_DATETIME:
                            v = raw_val.lstrip("+")
                            if v.endswith("T00:00:00Z"):
                                v = v[:-10]
                            if v:
                                tag = "T"
                                val = v
                                index_pos = len(v) <= 64
                        elif dt_uri == DT_WKT:
                            m = WKT_POINT_RE.search(raw_val)
                            if m:
                                lon_s = format_coord_num(m.group(1))
                                lat_s = format_coord_num(m.group(2))
                                tag = "G"
                                val = f"{lat_s}, {lon_s}"
                    elif obj.endswith('"@en'):
                        v = unescape_nt(obj[1:-4])
                        if v:
                            if len(v) > 512:
                                v = v[:512]
                            tag = "S"
                            val = v
                            index_pos = len(v) <= 64
                    elif obj.endswith('"') and len(obj) >= 2:
                        # Plain untyped string (element symbols, formulas, ISO codes, taxon names, IDs)
                        v = unescape_nt(obj[1:-1])
                        if v:
                            if len(v) > 512:
                                v = v[:512]
                            tag = "S"
                            val = v
                            index_pos = len(v) <= 64

                    if tag and val:
                        litout.write(f"{s_id:016X}\t{p_id:016X}\t{tag}\t{val}\n")
                        lit_count += 1
                        if index_pos and lposout is not None:
                            nval = val.lower()
                            if len(nval.encode("utf-8")) <= 64:
                                lposout.write(f"{p_id:016X}\t{nval}\t{s_id:016X}\n")
                                lpos_count += 1

                elif ch0 == "<":
                    # External URI (e.g. P856 official website, P18 media)
                    sp3 = line.find(" ", obj_start)
                    if sp3 > obj_start + 2 and line[sp3 - 1] == ">":
                        uri = line[obj_start + 1 : sp3 - 1]
                        if (uri.startswith("http://") or uri.startswith("https://")) and len(uri) <= 256:
                            if not uri.startswith("http://www.wikidata.org/entity/"):
                                litout.write(f"{s_id:016X}\t{p_id:016X}\tU\t{uri}\n")
                                lit_count += 1

            # 2. English + Multilingual (@mul) Labels (for BOTH Q<N> entities AND P<N> properties!)
            # Wikidata truthy N-Triples groups lines by subject; prefer @en over @mul when both exist.
            elif pred_uri == LABEL_PRED:
                rest = line[sp2 + 1 :]
                if rest.startswith('"'):
                    is_en = '"@en .' in rest
                    is_mul = (not is_en) and ('"@mul .' in rest)
                    if is_en or is_mul:
                        if s_id != cur_label_eid:
                            if cur_label_eid >= 0 and (not cur_label_has_en) and cur_label_mul_slug:
                                lout.write(f"{cur_label_eid:016X}\t{cur_label_mul_slug}\n")
                                l_count += 1
                                l_mul_count += 1
                            cur_label_eid = s_id
                            cur_label_has_en = False
                            cur_label_mul_slug = ""
                        marker = '"@en .' if is_en else '"@mul .'
                        end_q = rest.rfind(marker)
                        if end_q > 1:
                            slug = slugify(unescape_nt(rest[1:end_q]))
                            if slug:
                                if is_en:
                                    lout.write(f"{s_id:016X}\t{slug}\n")
                                    l_count += 1
                                    cur_label_has_en = True
                                    cur_label_mul_slug = ""
                                elif not cur_label_has_en and not cur_label_mul_slug:
                                    cur_label_mul_slug = slug

            # 3. English Descriptions (for Q<N> & P<N> -> desc-i2d)
            elif dout is not None and pred_uri == DESC_PRED:
                rest = line[sp2 + 1 :]
                if rest.startswith('"') and '"@en .' in rest:
                    end_q = rest.rfind('"@en .')
                    if end_q > 1:
                        desc = unescape_nt(rest[1:end_q])
                        if desc:
                            if len(desc) > 256:
                                desc = desc[:256]
                            dout.write(f"{s_id:016X}\t{desc}\n")
                            desc_count += 1

            if lines_seen >= next_report:
                dt = time.time() - t0
                print(
                    f"[Extract] {lines_seen:,} lines ({dt:.1f}s, {lines_seen/dt:,.0f} lines/s) -> "
                    f"triples={t_count:,}, literals={lit_count:,}, litpos={lpos_count:,}, "
                    f"labels={l_count:,}, descs={desc_count:,}, skipped_bloat={skipped_bloat:,}",
                    flush=True,
                )
                next_report += 25_000_000
    finally:
        if cur_label_eid >= 0 and (not cur_label_has_en) and cur_label_mul_slug:
            lout.write(f"{cur_label_eid:016X}\t{cur_label_mul_slug}\n")
            l_count += 1
            l_mul_count += 1
        tout.close()
        lout.close()
        if litout:
            litout.close()
        if lposout:
            lposout.close()
        if dout:
            dout.close()

    dt = time.time() - t0
    print(
        f"[Extract] DONE: {lines_seen:,} raw lines in {dt:.1f}s ({lines_seen/max(dt,0.001):,.0f} lines/s) -> "
        f"triples={t_count:,}, literals={lit_count:,}, litpos={lpos_count:,}, "
        f"labels={l_count:,}, descs={desc_count:,}, skipped_bloat={skipped_bloat:,}.",
        flush=True,
    )


if __name__ == "__main__":
    main()
