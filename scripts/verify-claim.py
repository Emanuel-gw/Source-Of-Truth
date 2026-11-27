#!/usr/bin/env python3
"""
scripts/verify-claim.py

Stateless, ZERO-MEMORY Local Research Agent for Source of Truth.

Design invariants:
  1. ZERO memory: Every invocation starts with a 100% blank LLM context.
     No conversation history, no previous verdicts, no write access to LMDB.
  2. Trusted sources only: Reads trusted_sources.txt (domain + trust score)
     and gathers live evidence STRICTLY from those allowed domains.
  3. Structured JSON verdict: Uses llama-server's JSON-schema constrained
     decoding so even a 3B model always outputs valid, machine-readable JSON:
       {
         "verdict": "TRUE" | "FALSE" | "CHANGED" | "UNCERTAIN",
         "valid_from": int | null,
         "valid_to": int | null,
         "source_domain": str,
         "source_url": str,
         "trust_score": int,
         "evidence_quote": str,
         "summary": str
       }

Usage:
  python3 scripts/verify-claim.py "pluto is-a planet"
"""

import html
import json
import os
import re
import subprocess
import sys
import time
import urllib.parse
import urllib.request

ROOT_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TRUSTED_FILE = os.path.join(ROOT_DIR, "trusted_sources.txt")
LLM_PORT = int(os.environ.get("SOT_LLM_PORT", "8089"))
LLM_BASE = f"http://127.0.0.1:{LLM_PORT}"
USER_AGENT = "SourceOfTruthVerifier/4.0 (local research agent)"

VERDICT_SCHEMA = {
    "type": "object",
    "properties": {
        "source_index": {"type": "integer"},
        "evidence_quote": {"type": "string", "maxLength": 240},
        "summary": {"type": "string", "maxLength": 240},
        "verdict": {"type": "string", "enum": ["TRUE", "FALSE", "CHANGED", "ANSWERED", "UNCERTAIN"]},
        "valid_from": {"type": ["integer", "null"]},
        "valid_to": {"type": ["integer", "null"]},
    },
    "required": ["source_index", "evidence_quote", "summary", "verdict", "valid_from", "valid_to"],
    "additionalProperties": False,
}


def load_trusted_sources(path: str = TRUSTED_FILE) -> dict[str, int]:
    """Load allowed domain -> trust score mapping from trusted_sources.txt."""
    sources: dict[str, int] = {}
    if not os.path.exists(path):
        return {"wikipedia.org": 85, "wikidata.org": 85}
    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            line = line.split("#", 1)[0].strip()
            if not line:
                continue
            parts = line.split()
            domain = parts[0].lower()
            score = int(parts[1]) if len(parts) > 1 else 75
            sources[domain] = score
    return sources


def domain_trust(url: str, trusted: dict[str, int]) -> tuple[str | None, int]:
    """Return (matched_domain, trust_score) if URL belongs to a trusted domain."""
    host = urllib.parse.urlparse(url).netloc.lower()
    if host.startswith("www."):
        host = host[4:]
    for dom, score in trusted.items():
        if host == dom or host.endswith("." + dom):
            return dom, score
    return None, 0


def http_get_json(url: str, timeout: int = 10) -> dict | None:
    try:
        req = urllib.request.Request(
            url, headers={"User-Agent": USER_AGENT, "Accept": "application/json"}
        )
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return json.loads(resp.read().decode("utf-8", errors="replace"))
    except Exception:
        return None


def http_get_text(url: str, timeout: int = 10) -> str:
    try:
        req = urllib.request.Request(
            url, headers={"User-Agent": USER_AGENT, "Accept": "text/html,text/plain"}
        )
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.read().decode("utf-8", errors="replace")
    except Exception:
        return ""


def strip_html(raw: str) -> str:
    text = re.sub(r"<script[^>]*>.*?</script>", " ", raw, flags=re.S | re.I)
    text = re.sub(r"<style[^>]*>.*?</style>", " ", text, flags=re.S | re.I)
    text = re.sub(r"<[^>]+>", " ", text)
    text = html.unescape(text)
    return re.sub(r"\s+", " ", text).strip()


def gather_wikipedia_evidence(claim: str, trusted: dict[str, int]) -> list[dict]:
    """Query Wikipedia's live search + summary/extract API (if wikipedia.org is trusted)."""
    if "wikipedia.org" not in trusted:
        return []
    evidence = []
    # Clean Lisp-style predicates like "is-a" -> "is a" for better search
    query = re.sub(r"\bis-a\b", "is a", claim, flags=re.I)
    query = re.sub(r"\blocated-in\b", "located in", query, flags=re.I)
    params = urllib.parse.urlencode({
        "action": "query",
        "list": "search",
        "srsearch": query,
        "srlimit": 2,
        "format": "json",
    })
    data = http_get_json(f"https://en.wikipedia.org/w/api.php?{params}")
    if not data:
        return []
    for hit in data.get("query", {}).get("search", [])[:2]:
        title = hit["title"]
        p2 = urllib.parse.urlencode({
            "action": "query",
            "prop": "extracts",
            "exintro": 1,
            "explaintext": 1,
            "titles": title,
            "format": "json",
        })
        ext_data = http_get_json(f"https://en.wikipedia.org/w/api.php?{p2}")
        if not ext_data:
            continue
        pages = ext_data.get("query", {}).get("pages", {})
        for p in pages.values():
            extract = (p.get("extract") or "").strip()
            if extract:
                url = "https://en.wikipedia.org/wiki/" + urllib.parse.quote(title.replace(" ", "_"))
                evidence.append({
                    "domain": "wikipedia.org",
                    "trust": trusted["wikipedia.org"],
                    "url": url,
                    "title": title,
                    "text": extract[:700],
                })
    return evidence


def gather_news_evidence(claim: str, trusted: dict[str, int]) -> list[dict]:
    """Search Google News RSS filtered to trusted news domains (zero API key,
    strictly filtered to domains present in trusted_sources.txt)."""
    news_domains = [d for d in trusted if d not in ("wikipedia.org", "wikidata.org")]
    if not news_domains:
        return []
    query = re.sub(r"\b(is-a|located-in)\b", " ", claim, flags=re.I)
    site_filter = " OR ".join(f"site:{d}" for d in news_domains[:6])
    q = urllib.parse.quote(f"{query} ({site_filter})")
    xml = http_get_text(f"https://news.google.com/rss/search?q={q}&hl=en-US&gl=US&ceid=US:en")
    if not xml:
        return []
    items = re.findall(r"<item>(.*?)</item>", xml, flags=re.S)
    evidence = []
    for item in items[:3]:
        title_m = re.search(r"<title>(.*?)</title>", item, flags=re.S)
        desc_m = re.search(r"<description>(.*?)</description>", item, flags=re.S)
        src_m = re.search(r'<source[^>]*url="([^"]+)"[^>]*>(.*?)</source>', item, flags=re.S)
        if not (title_m and src_m):
            continue
        src_url = html.unescape(src_m.group(1))
        dom, score = domain_trust(src_url, trusted)
        if not dom:
            continue
        title = strip_html(title_m.group(1))
        desc = strip_html(desc_m.group(1)) if desc_m else ""
        evidence.append({
            "domain": dom,
            "trust": score,
            "url": src_url,
            "title": title,
            "text": f"{title}. {desc}"[:800],
        })
    return evidence


def llm_healthy() -> bool:
    try:
        with urllib.request.urlopen(f"{LLM_BASE}/health", timeout=2) as r:
            return r.status == 200
    except Exception:
        return False


def ensure_llm_server() -> subprocess.Popen | None:
    """Start local llama-server on demand if not already running.
    Returns Popen handle if we started it (so caller can keep or stop it)."""
    if llm_healthy():
        return None
    start_script = os.path.join(ROOT_DIR, "runner", "start-runner.sh")
    if not os.path.exists(start_script):
        raise RuntimeError(f"Runner script not found: {start_script}")
    log_path = os.path.join(ROOT_DIR, "runner", "llama-server.log")
    log_f = open(log_path, "ab")
    proc = subprocess.Popen(
        ["bash", start_script],
        stdout=log_f,
        stderr=log_f,
        start_new_session=True,
    )
    # Wait up to 45s for model to load into RAM
    for _ in range(90):
        if llm_healthy():
            return proc
        if proc.poll() is not None:
            raise RuntimeError(f"llama-server exited early; check {log_path}")
        time.sleep(0.5)
    raise RuntimeError(f"Timed out waiting for llama-server on {LLM_BASE}")


def call_stateless_llm(claim: str, evidence: list[dict]) -> dict:
    """Send a ZERO-MEMORY prompt (1 claim + trusted snippets only) to the local
    llama-server using strict JSON-schema constrained decoding."""
    ev_blocks = []
    for idx, ev in enumerate(evidence):
        ev_blocks.append(
            f"[Source {idx}] ({ev['domain']}, trust={ev['trust']}) {ev['title']}\n"
            f"URL: {ev['url']}\n"
            f"{ev['text']}"
        )
    evidence_text = "\n\n".join(ev_blocks)

    system_prompt = (
        "You are a strictly stateless, objective fact-verification engine. "
        "You have NO memory of past requests. Evaluate the given CLAIM using ONLY "
        "the provided trusted-source excerpts. "
        "Verdict rules:\n"
        "- ANSWERED: The input is an open-ended question (who/what/where/when/why/how) and the evidence answers it — state the direct answer clearly in summary.\n"
        "- TRUE: The input is a yes/no claim that is strictly and currently true today.\n"
        "- FALSE: The input is a yes/no claim that is false and was never true.\n"
        "- CHANGED: The claim USED to be true in the past (e.g. 'originally considered', "
        "'formerly', 'status was changed', 'reclassified', or a person died / left office), "
        "so it is NO LONGER true today. Extract valid_from and valid_to integer years if stated, else null.\n"
        "- UNCERTAIN: The evidence does not clearly confirm or refute the claim.\n"
        "Keep evidence_quote and summary brief (1 short sentence each). "
        "Respond ONLY with valid JSON matching the schema."
    )
    user_prompt = f"CLAIM: {claim}\n\nTRUSTED EVIDENCE:\n{evidence_text}"

    payload = json.dumps({
        "messages": [
            {"role": "system", "content": system_prompt},
            {"role": "user", "content": user_prompt},
        ],
        "temperature": 0.0,
        "repeat_penalty": 1.15,
        "max_tokens": 1024,
        "response_format": {
            "type": "json_schema",
            "json_schema": {
                "name": "verification_verdict",
                "strict": True,
                "schema": VERDICT_SCHEMA,
            },
        },
    }).encode("utf-8")

    req = urllib.request.Request(
        f"{LLM_BASE}/v1/chat/completions",
        data=payload,
        headers={"Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=120) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    content = data["choices"][0]["message"]["content"]
    return json.loads(content)


def verify_claim(claim: str) -> dict:
    trusted = load_trusted_sources()
    evidence = gather_wikipedia_evidence(claim, trusted) + gather_news_evidence(claim, trusted)
    if not evidence:
        return {
            "verdict": "UNCERTAIN",
            "valid_from": None,
            "valid_to": None,
            "source_domain": "none",
            "source_url": "",
            "trust_score": 0,
            "evidence_quote": "",
            "summary": "No matching excerpts found in trusted_sources.txt domains.",
        }

    ensure_llm_server()
    raw = call_stateless_llm(claim, evidence)
    idx = raw.get("source_index", 0)
    if not isinstance(idx, int) or idx < 0 or idx >= len(evidence):
        idx = 0
    chosen = evidence[idx]
    verdict = raw["verdict"]
    # Deterministic guard: open-ended WH-questions are ANSWERED (not TRUE/FALSE)
    if re.match(r"^\s*(who|what|where|when|why|how)\b", claim, re.I) and verdict == "TRUE":
        verdict = "ANSWERED"
    return {
        "verdict": verdict,
        "valid_from": raw.get("valid_from"),
        "valid_to": raw.get("valid_to"),
        "source_domain": chosen["domain"],
        "source_url": chosen["url"],
        "trust_score": chosen["trust"],
        "evidence_quote": raw.get("evidence_quote", ""),
        "summary": raw.get("summary", ""),
    }


def to_lisp_str(s: str) -> str:
    escaped = s.replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ")
    return f'"{escaped}"'


def format_sexp(res: dict) -> str:
    v = res.get("verdict", "UNCERTAIN").upper()
    vf = "NIL" if res.get("valid_from") is None else str(int(res["valid_from"]))
    vt = "NIL" if res.get("valid_to") is None else str(int(res["valid_to"]))
    return (
        f"(:VERDICT :{v} "
        f":VALID-FROM {vf} "
        f":VALID-TO {vt} "
        f":SOURCE-DOMAIN {to_lisp_str(res.get('source_domain', ''))} "
        f":SOURCE-URL {to_lisp_str(res.get('source_url', ''))} "
        f":TRUST-SCORE {int(res.get('trust_score', 0))} "
        f":EVIDENCE-QUOTE {to_lisp_str(res.get('evidence_quote', ''))} "
        f":SUMMARY {to_lisp_str(res.get('summary', ''))})"
    )


def main():
    args = sys.argv[1:]
    sexp_mode = False
    if "--sexp" in args:
        sexp_mode = True
        args = [a for a in args if a != "--sexp"]
    if not args:
        print(json.dumps({"error": "Usage: verify-claim.py [--sexp] <claim>"}))
        sys.exit(1)
    claim = " ".join(args).strip()
    result = verify_claim(claim)
    if sexp_mode:
        print(format_sexp(result))
    else:
        print(json.dumps(result, ensure_ascii=False))


if __name__ == "__main__":
    main()
