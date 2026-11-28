#!/usr/bin/env python3
"""
scripts/translate-query.py

V3 3-Way Intent Router + Zero-Memory Triple Translator.

Routes every incoming natural-language query into one of 3 intents:
  1. FACT    ("Where was Einstein born?")      -> Triple Graph (LMDB)
  2. EXPLAIN ("What is a silicon dangling bond?") -> Verified Passage Store / Online Synthesis
  3. VERIFY  ("Is Pluto a planet?")            -> Graph + Temporal/Conflict Check + Verifier

Uses a 0ms deterministic pre-router for obvious EXPLAIN/DEFINE queries (so
local Passage Store & Personal Library hits answer in <1ms without waiting for
the LLM), and falls back to a single JSON-schema constrained 3B LLM call for
everything else.

Outputs a Lisp plist:
  (:INTENT :FACT :TOPIC "capital of France" :SUBJECT "FRANCE" :PREDICATE "CAPITAL" :OBJECT "?X" :AT NIL)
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

RELATION_HINT_RE = re.compile(
    r"\b(capital|born|birthplace|atomic\s+number|periodic\s+table|symbol|author|wrote|director|directed|"
    r"continent|country|located|orbits?|citizen|occupation|educated|genre|award|population|part\s+of)\b",
    re.I,
)

OBVIOUS_EXPLAIN_RE = re.compile(
    r"^\s*(?:explain|define|describe|tell\s+me\s+about|what\s+is\s+(?:a|an)\s+|what\s+are\s+|"
    r"what\s+(?:should|can|could|would)\s+|how\s+(?:to|do|does|did|should|can|could|would)\s+|"
    r"why\s+(?:do|does|did|should)\s+|tips\s+(?:for|on|to)\s+|advice\s+(?:for|on)\s+|"
    r"best\s+ways?\s+to\s+|differences?\s+between\s+|"
    r"steps\s+to\s+|guide\s+to\s+|recipe\s+for\s+|solutions?\s+for\s+|ways\s+to\s+|treatments?\s+for\s+)(.+?)[?!.\s]*$",
    re.I,
)

YES_NO_RE = re.compile(
    r"^\s*(?:is|are|was|were|does|do|did|has|have|had|can)\b",
    re.I,
)

TRANSLATE_SCHEMA = {
    "type": "object",
    "properties": {
        "intent": {"type": "string", "enum": ["FACT", "EXPLAIN", "VERIFY"]},
        "main_subject": {"type": "string", "maxLength": 48},
        "topic": {"type": "string", "maxLength": 80},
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
    "required": ["intent", "main_subject", "topic", "subject", "predicate", "object", "at"],
    "additionalProperties": False,
}

SLUG_RE = re.compile(r"[^A-Z0-9?]+")


def clean_term(val: str) -> str:
    val = val.strip()
    if val.startswith("?"):
        return "?" + re.sub(r"[^A-Z0-9]", "", val[1:].upper() or "X")
    return SLUG_RE.sub("-", val.upper()).strip("-") or "?X"


def to_lisp_str(s: str) -> str:
    escaped = (s or "").replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ")
    return f'"{escaped}"'


def detect_obvious_explain(question: str) -> str | None:
    """0ms fast path: if QUESTION is clearly an open-ended conceptual/definitional
    request (not a simple Wikidata relation), extract and return the cleaned topic."""
    if RELATION_HINT_RE.search(question):
        return None
    m = OBVIOUS_EXPLAIN_RE.match(question)
    if m:
        topic = re.sub(r"\s+work$", "", m.group(1).strip(), flags=re.I).strip(" ?!.")
        if topic:
            return topic
    return None


def ensure_server():
    verifier = SourceFileLoader(
        "verify_claim", os.path.join(ROOT_DIR, "scripts", "verify-claim.py")
    ).load_module()
    verifier.ensure_llm_server()


def translate(question: str) -> dict:
    ensure_server()
    system_prompt = (
        "You are a 3-Way Intent Router and Knowledge-Graph Triple Translator.\n"
        "First classify INTENT:\n"
        "- FACT: asks for a specific factual relation/attribute (who/where/when/what capital/atomic number/director).\n"
        "- EXPLAIN: asks for a definition, concept, mechanism, or open-ended explanation ('What is X?', 'How does X work?').\n"
        "- VERIFY: a yes/no question or factual claim to verify ('Is Pluto a planet?', 'Does Earth orbit the Sun?', 'Was X true in 1990?').\n"
        "Set 'main_subject' to the 1-3 word core subject/noun the answer MUST be about (e.g. 'bread', 'silicon dangling bonds', 'Pluto', 'Albert Einstein').\n"
        "Set 'topic' to the clean core concept/entity phrase (strip 'What is', 'Explain', etc.).\n"
        "Then translate into ONE 3-part triple (subject, predicate, object) + optional integer year 'at':\n"
        "- Use '?x' for the unknown slot in FACT questions.\n"
        "- ALWAYS expand surnames, chemical symbols, acronyms, and abbreviations to their full canonical Wikipedia name.\n"
        "- For VERIFY yes/no claims, fill both subject and object with concrete entity names.\n"
        "- STRICT RULE: Use predicate='UNKNOWN' if intent='EXPLAIN' or the relationship is NOT explicitly in the allowed predicate list.\n"
        "Examples:\n"
        "  'What is the capital of USA?' -> intent='FACT', topic='capital of United States', subject='united-states', predicate='capital', object='?x', at=null\n"
        "  'Where was Hitler from?' -> intent='FACT', topic='Adolf Hitler birthplace', subject='adolf-hitler', predicate='birthplace', object='?x', at=null\n"
        "  'What is Cu number on the periodic table?' -> intent='FACT', topic='Copper atomic number', subject='copper', predicate='atomic-number', object='?x', at=null\n"
        "  'Does Earth orbit the Sun?' -> intent='VERIFY', topic='Earth orbits Sun', subject='earth', predicate='orbits', object='sun', at=null\n"
        "  'Was Pluto a planet in 1990?' -> intent='VERIFY', topic='Pluto planet 1990', subject='pluto', predicate='is-a', object='planet', at=1990\n"
        "  'What is Silicon Dangling Bonds?' -> intent='EXPLAIN', topic='Silicon Dangling Bonds', subject='silicon-dangling-bonds', predicate='UNKNOWN', object='?x', at=null\n"
        "  'Do Palicos pass the Harkness test?' -> intent='VERIFY', topic='Palicos Harkness test', subject='palico', predicate='UNKNOWN', object='harkness-test', at=null\n"
        "Respond ONLY with valid JSON matching the schema."
    )
    payload = json.dumps({
        "messages": [
            {"role": "system", "content": system_prompt},
            {"role": "user", "content": question},
        ],
        "temperature": 0.0,
        "repeat_penalty": 1.1,
        "max_tokens": 160,
        "response_format": {
            "type": "json_schema",
            "json_schema": {
                "name": "intent_and_triple",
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

    # 0ms deterministic fast-path for obvious EXPLAIN/DEFINE queries
    fast_topic = detect_obvious_explain(q)
    if fast_topic:
        # Clean filler tails like ", give full steps" for the main_subject anchor
        main_subj = re.split(r"[,;:]|\b(?:give|with|using|full|exact|steps?)\b", fast_topic, maxsplit=1, flags=re.I)[0].strip() or fast_topic
        slug = clean_term(main_subj)
        print(
            f"(:INTENT :EXPLAIN :MAIN-SUBJECT {to_lisp_str(main_subj)} :TOPIC {to_lisp_str(fast_topic)} "
            f":SUBJECT {to_lisp_str(slug)} :PREDICATE \"UNKNOWN\" :OBJECT \"?X\" :AT NIL)"
        )
        return

    try:
        res = translate(q)
        if not isinstance(res, dict):
            res = {}
    except Exception:
        res = {}

    intent = str(res.get("intent") or "FACT").upper()
    if intent not in ("FACT", "EXPLAIN", "VERIFY"):
        intent = "FACT"
    if intent == "FACT" and YES_NO_RE.match(q):
        intent = "VERIFY"
    topic = str(res.get("topic") or q).strip()
    main_subj = str(res.get("main_subject") or topic).strip()
    s = clean_term(str(res.get("subject") or main_subj))
    raw_p = str(res.get("predicate") or "UNKNOWN").upper()
    p = PREDICATE_MAP.get(raw_p, raw_p)
    o = clean_term(str(res.get("object") or "?X"))
    try:
        at = "NIL" if res.get("at") is None else str(int(res["at"]))
    except Exception:
        at = "NIL"
    print(
        f"(:INTENT :{intent} :MAIN-SUBJECT {to_lisp_str(main_subj)} :TOPIC {to_lisp_str(topic)} "
        f":SUBJECT {to_lisp_str(s)} :PREDICATE {to_lisp_str(p)} :OBJECT {to_lisp_str(o)} :AT {at})"
    )


if __name__ == "__main__":
    main()
