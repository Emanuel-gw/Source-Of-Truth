#!/usr/bin/env python3
"""
scripts/translate-query.py

Zero-memory English -> Canonical 3-word Triple translator using the local
llama-server (Dolphin 3B) with JSON-schema constrained decoding.

Outputs a Lisp plist:
  (:SUBJECT "FRANCE" :PREDICATE "CAPITAL" :OBJECT "?X" :AT NIL)
so Common Lisp can immediately query the 943M-fact local LMDB first and
automatically fall back to online stateless verification if not found!
"""

import json
import os
import re
import sys
import urllib.request

from importlib.machinery import SourceFileLoader

ROOT_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LLM_PORT = int(os.environ.get("SOT_LLM_PORT", "8089"))
LLM_BASE = f"http://127.0.0.1:{LLM_PORT}"

PREDICATE_MAP = {
    "AWARD-RECEIVED": "P166",
    "DIRECTOR": "P57",
    "EDUCATED-AT": "P69",
    "GENRE": "P136",
}

TRANSLATE_SCHEMA = {
    "type": "object",
    "properties": {
        "subject": {"type": "string", "maxLength": 64},
        "predicate": {
            "type": "string",
            "enum": [
                "is-a", "subclass-of", "located-in", "country", "capital",
                "continent", "orbits", "citizen-of", "occupation", "birthplace",
                "author", "part-of", "has-part", "atomic-number", "element-symbol",
                "award-received", "director", "educated-at", "genre", "UNKNOWN",
            ],
        },
        "object": {"type": "string", "maxLength": 64},
        "at": {"type": ["integer", "null"]},
    },
    "required": ["subject", "predicate", "object", "at"],
    "additionalProperties": False,
}

SLUG_RE = re.compile(r"[^A-Z0-9?]+")


def clean_term(val: str) -> str:
    val = val.strip()
    if val.startswith("?"):
        return "?" + re.sub(r"[^A-Z0-9]", "", val[1:].upper() or "X")
    return SLUG_RE.sub("-", val.upper()).strip("-") or "?X"


def to_lisp_str(s: str) -> str:
    escaped = s.replace("\\", "\\\\").replace('"', '\\"')
    return f'"{escaped}"'


def ensure_server():
    verifier = SourceFileLoader(
        "verify_claim", os.path.join(ROOT_DIR, "scripts", "verify-claim.py")
    ).load_module()
    verifier.ensure_llm_server()


def translate(question: str) -> dict:
    ensure_server()
    system_prompt = (
        "Translate the user's English question or claim into ONE 3-part knowledge-graph triple "
        "(subject, predicate, object) plus optional integer year 'at'.\n"
        "Rules:\n"
        "- Use '?x' for the unknown slot being asked about.\n"
        "- ALWAYS expand surnames, chemical symbols, acronyms, and abbreviations to their full canonical Wikipedia name.\n"
        "- For yes/no questions, fill both subject and object with concrete entity names (hyphenated, no articles like 'the').\n"
        "- Choose the best predicate from the allowed enum.\n"
        "- STRICT RULE: Use predicate='UNKNOWN' if the question asks for a definition, explanation, opinion, comparison, "
        "or relationship NOT explicitly in the allowed predicate list. NEVER force an unrelated predicate like 'part-of' or 'has-part'.\n"
        "Examples:\n"
        "  'What is the capital of USA?' -> subject='united-states', predicate='capital', object='?x', at=null\n"
        "  'Where was Hitler from?' -> subject='adolf-hitler', predicate='birthplace', object='?x', at=null\n"
        "  'What is Cu number on the periodic table?' -> subject='copper', predicate='atomic-number', object='?x', at=null\n"
        "  'Does Earth orbit the Sun?' -> subject='earth', predicate='orbits', object='sun', at=null\n"
        "  'Was Pluto a planet in 1990?' -> subject='pluto', predicate='is-a', object='planet', at=1990\n"
        "  'What is Silicon Dangling Bonds?' -> subject='silicon-dangling-bonds', predicate='UNKNOWN', object='?x', at=null\n"
        "  'Do Palicos pass the Harkness test?' -> subject='palico', predicate='UNKNOWN', object='harkness-test', at=null\n"
        "  'How does photosynthesis work?' -> subject='photosynthesis', predicate='UNKNOWN', object='?x', at=null\n"
        "Respond ONLY with valid JSON matching the schema."
    )
    payload = json.dumps({
        "messages": [
            {"role": "system", "content": system_prompt},
            {"role": "user", "content": question},
        ],
        "temperature": 0.0,
        "repeat_penalty": 1.1,
        "max_tokens": 120,
        "response_format": {
            "type": "json_schema",
            "json_schema": {
                "name": "triple_translation",
                "strict": True,
                "schema": TRANSLATE_SCHEMA,
            },
        },
    }).encode("utf-8")

    req = urllib.request.Request(
        f"{LLM_BASE}/v1/chat/completions",
        data=payload,
        headers={"Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=60) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    return json.loads(data["choices"][0]["message"]["content"])


def main():
    if len(sys.argv) < 2:
        sys.exit(1)
    q = " ".join(sys.argv[1:]).strip()
    res = translate(q)
    s = clean_term(res["subject"])
    raw_p = res["predicate"].upper()
    p = PREDICATE_MAP.get(raw_p, raw_p)
    o = clean_term(res["object"])
    at = "NIL" if res.get("at") is None else str(int(res["at"]))
    print(f"(:SUBJECT {to_lisp_str(s)} :PREDICATE {to_lisp_str(p)} :OBJECT {to_lisp_str(o)} :AT {at})")


if __name__ == "__main__":
    main()
