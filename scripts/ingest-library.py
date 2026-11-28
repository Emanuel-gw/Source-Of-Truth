#!/usr/bin/env python3
"""
scripts/ingest-library.py

V3 Personal Library Ingester for Source of Truth.

Reads local Markdown (.md), plain text (.txt, .rst, .org), and PDF (.pdf via
pdftotext) documents from a file or directory (default: library/), splits them
into clean, provenance-tagged passage chunks, and optionally extracts canonical
(S P O) triples using the stateless local 3B LLM.

Outputs a Lisp S-expression (--sexp) or JSON for atomic batch ingestion into
the LMDB Verified Passage Store + Triple Graph.

Usage:
  python3 scripts/ingest-library.py --sexp library/ --source my-library --trust 95 [--extract-triples]
"""

import argparse
import json
import os
import re
import subprocess
import sys
import urllib.request

ROOT_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LLM_PORT = int(os.environ.get("SOT_LLM_PORT", "8089"))
LLM_BASE = f"http://127.0.0.1:{LLM_PORT}"

SUPPORTED_EXTS = {".md", ".txt", ".pdf", ".rst", ".org"}
CHUNK_TARGET_CHARS = 750
MAX_FILE_BYTES = 25 * 1024 * 1024  # 25 MiB safety cap per document

TRIPLE_EXTRACT_SCHEMA = {
    "type": "object",
    "properties": {
        "triples": {
            "type": "array",
            "maxItems": 3,
            "items": {
                "type": "object",
                "properties": {
                    "subject": {"type": "string", "maxLength": 48},
                    "predicate": {
                        "type": "string",
                        "enum": [
                            "is-a", "subclass-of", "located-in", "part-of", "has-part",
                            "orbits", "author", "occupation", "atomic-number", "element-symbol",
                        ],
                    },
                    "object": {"type": "string", "maxLength": 48},
                },
                "required": ["subject", "predicate", "object"],
                "additionalProperties": False,
            },
        }
    },
    "required": ["triples"],
    "additionalProperties": False,
}


def clean_ws(s: str) -> str:
    s = re.sub(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]", " ", s or "")
    return re.sub(r"\s+", " ", s).strip()


def slug_atom(s: str) -> str:
    return re.sub(r"[^A-Z0-9]+", "-", (s or "").upper()).strip("-")


def chunk_paragraphs(text: str, max_chars: int = CHUNK_TARGET_CHARS) -> list[str]:
    paras = [clean_ws(p) for p in re.split(r"\n\s*\n", text) if clean_ws(p)]
    chunks = []
    buf = ""
    for p in paras:
        if len(p) > max_chars:
            if buf:
                chunks.append(buf)
                buf = ""
            # Split long paragraph on sentence boundaries
            sents = re.split(r"(?<=[.!?])\s+", p)
            sbuf = ""
            for s in sents:
                if sbuf and len(sbuf) + len(s) + 1 > max_chars:
                    chunks.append(sbuf)
                    sbuf = s
                else:
                    sbuf = f"{sbuf} {s}".strip() if sbuf else s
            if sbuf:
                chunks.append(sbuf)
        elif buf and len(buf) + len(p) + 1 > max_chars:
            chunks.append(buf)
            buf = p
        else:
            buf = f"{buf} {p}".strip() if buf else p
    if buf:
        chunks.append(buf)
    return chunks


def extract_markdown_chunks(path: str, base_title: str) -> list[dict]:
    if os.path.getsize(path) > MAX_FILE_BYTES:
        return []
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        raw = f.read(MAX_FILE_BYTES)
    # Split by Markdown headings (#, ##, ###)
    sections = re.split(r"(?m)^(#{1,4}\s+.+)$", raw)
    chunks = []
    cur_heading = base_title
    sec_idx = 0
    buf_body = []

    def flush_section():
        nonlocal sec_idx
        body = "\n".join(buf_body).strip()
        if not body:
            return
        for part_i, ch in enumerate(chunk_paragraphs(body), start=1):
            sec_idx += 1
            # Prefix heading with base_title when different so '# Overview' across
            # two different files never collide on the same passage slug!
            label = cur_heading if cur_heading.lower() == base_title.lower() else f"{base_title}: {cur_heading}"
            title = label if part_i == 1 else f"{label} (part {part_i})"
            chunks.append({
                "title": title,
                "text": ch,
                "url": f"file://{os.path.abspath(path)}#s{sec_idx}",
            })

    for piece in sections:
        if re.match(r"^#{1,4}\s+", piece):
            flush_section()
            buf_body = []
            cur_heading = clean_ws(re.sub(r"^#{1,4}\s+", "", piece))
        else:
            buf_body.append(piece)
    flush_section()
    return chunks


def extract_pdf_chunks(path: str, base_title: str) -> list[dict]:
    try:
        proc = subprocess.run(
            ["pdftotext", "-layout", path, "-"],
            capture_output=True, text=True, timeout=60, check=True,
        )
    except Exception:
        return []
    pages = proc.stdout.split("\f")
    chunks = []
    for pno, page_txt in enumerate(pages, start=1):
        cleaned = page_txt.strip()
        if not cleaned:
            continue
        for part_i, ch in enumerate(chunk_paragraphs(cleaned), start=1):
            suffix = f"p.{pno}" if part_i == 1 else f"p.{pno}.{part_i}"
            chunks.append({
                "title": f"{base_title} ({suffix})",
                "text": ch,
                "url": f"file://{os.path.abspath(path)}#page={pno}",
            })
    return chunks


def extract_triples_llm(chunk_text: str) -> list[list[str]]:
    """Optional stateless 3B LLM extraction of up to 3 canonical (S P O) triples."""
    payload = json.dumps({
        "messages": [
            {
                "role": "system",
                "content": (
                    "Extract up to 3 explicit, factual (subject, predicate, object) triples "
                    "from the text using ONLY the allowed predicates. Use concise hyphenated names. "
                    "Return an empty list if none are clearly stated."
                ),
            },
            {"role": "user", "content": chunk_text[:650]},
        ],
        "temperature": 0.0,
        "max_tokens": 200,
        "response_format": {
            "type": "json_schema",
            "json_schema": {
                "name": "chunk_triples",
                "strict": True,
                "schema": TRIPLE_EXTRACT_SCHEMA,
            },
        },
    }).encode("utf-8")
    try:
        req = urllib.request.Request(
            f"{LLM_BASE}/v1/chat/completions",
            data=payload,
            headers={"Content-Type": "application/json"},
        )
        with urllib.request.urlopen(req, timeout=60) as resp:
            data = json.loads(resp.read().decode("utf-8"))
        raw = json.loads(data["choices"][0]["message"]["content"])
        out = []
        for tr in raw.get("triples", []):
            s = slug_atom(tr.get("subject", ""))
            p = slug_atom(tr.get("predicate", ""))
            o = slug_atom(tr.get("object", ""))
            if s and p and o:
                out.append([s, p, o])
        return out
    except Exception:
        return []


def collect_files(target: str) -> list[str]:
    if os.path.isfile(target):
        return [target]
    files = []
    if os.path.isdir(target):
        for root, _dirs, fnames in os.walk(target):
            for fn in sorted(fnames):
                if fn.lower() == "readme.md":
                    continue
                ext = os.path.splitext(fn)[1].lower()
                if ext in SUPPORTED_EXTS:
                    files.append(os.path.join(root, fn))
    return files


def to_lisp_str(s: str) -> str:
    escaped = (s or "").replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ")
    return f'"{escaped}"'


def main():
    ap = argparse.ArgumentParser(description="Ingest local PDFs/Markdown/text into Source of Truth.")
    ap.add_argument("target", nargs="?", default="library/", help="File or directory to ingest")
    ap.add_argument("--source", default=None, help="Custom source tag (default: derived from filename)")
    ap.add_argument("--trust", type=int, default=95, help="Trust score 0..100 (default: 95)")
    ap.add_argument("--extract-triples", action="store_true", help="Also extract (S P O) triples via local LLM")
    ap.add_argument("--sexp", action="store_true", help="Output Lisp S-expression")
    args = ap.parse_args()
    trust_clamped = max(0, min(100, int(args.trust)))

    # Check LLM health once up front if triple extraction is requested
    llm_ok = False
    if args.extract_triples:
        try:
            with urllib.request.urlopen(f"{LLM_BASE}/health", timeout=2) as r:
                llm_ok = r.status == 200
        except Exception:
            llm_ok = False

    target = args.target if os.path.isabs(args.target) else os.path.join(ROOT_DIR, args.target)
    files = collect_files(target)
    passages = []
    triples = []

    for fpath in files:
        fname = os.path.basename(fpath)
        stem, ext = os.path.splitext(fname)
        base_title = re.sub(r"[-_]+", " ", stem).strip()
        src_name = args.source or f"library-{slug_atom(stem).lower()}"
        if ext.lower() == ".pdf":
            chunks = extract_pdf_chunks(fpath, base_title)
        else:
            chunks = extract_markdown_chunks(fpath, base_title)
        for ch in chunks:
            passages.append({
                "title": ch["title"],
                "text": ch["text"],
                "source": src_name,
                "url": ch["url"],
                "trust": trust_clamped,
            })
            if args.extract_triples and llm_ok:
                for tr in extract_triples_llm(ch["text"]):
                    triples.append({"triple": tr, "source": src_name, "trust": trust_clamped})

    if args.sexp:
        p_sexps = []
        for p in passages:
            p_sexps.append(
                f"(:TITLE {to_lisp_str(p['title'])} "
                f":TEXT {to_lisp_str(p['text'])} "
                f":SOURCE {to_lisp_str(p['source'])} "
                f":URL {to_lisp_str(p['url'])} "
                f":TRUST {int(p['trust'])})"
            )
        t_sexps = []
        for t in triples:
            s, pr, o = t["triple"]
            t_sexps.append(
                f"(:TRIPLE {to_lisp_str(f'{s} {pr} {o}')} "
                f":SOURCE {to_lisp_str(t['source'])} "
                f":TRUST {int(t['trust'])})"
            )
        print(
            f"(:FILES {len(files)} "
            f":PASSAGES ({' '.join(p_sexps)}) "
            f":TRIPLES ({' '.join(t_sexps)}))"
        )
    else:
        print(json.dumps({"files": len(files), "passages": passages, "triples": triples}, ensure_ascii=False))


if __name__ == "__main__":
    main()
