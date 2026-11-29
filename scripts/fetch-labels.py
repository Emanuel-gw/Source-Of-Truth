#!/usr/bin/env python3
"""
scripts/fetch-labels.py

Tiny zero-dependency batch label fetcher using Wikidata's wbgetentities API
(up to 50 Q-IDs per HTTP request). Given Q-IDs on argv, prints:
  Q239<tab>BRUSSELS
  Q46<tab>EUROPE
"""

import json
import re
import sys
import urllib.parse
import urllib.request

API = "https://www.wikidata.org/w/api.php"
USER_AGENT = "SourceOfTruthPoC/3.0 (local label hydrator)"
SLUG_RE = re.compile(r"[^A-Z0-9]+")


def slugify(label: str) -> str:
    s = SLUG_RE.sub("-", label.upper()).strip("-")
    if not s or len(s) > 64:
        return ""
    if s[0].isdigit():
        s = "E-" + s
    return s


def fetch_batch(qids: list[str]):
    params = urllib.parse.urlencode({
        "action": "wbgetentities",
        "ids": "|".join(qids),
        "props": "labels",
        "languages": "en|mul",
        "format": "json",
    })
    req = urllib.request.Request(
        f"{API}?{params}",
        headers={"User-Agent": USER_AGENT, "Accept": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=10) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    for qid, ent in data.get("entities", {}).items():
        labels = ent.get("labels", {})
        val = labels.get("en", {}).get("value") or labels.get("mul", {}).get("value")
        if val:
            slug = slugify(val)
            if slug:
                print(f"{qid}\t{slug}")


def main():
    ids = [q.strip().upper() for q in sys.argv[1:] if re.fullmatch(r"[QP][0-9]+", q.strip(), re.I)]
    for i in range(0, len(ids), 50):
        try:
            fetch_batch(ids[i : i + 50])
        except Exception:
            pass


if __name__ == "__main__":
    main()
