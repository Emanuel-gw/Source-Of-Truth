#!/usr/bin/env python3
"""
scripts/fetch-wikidata.py

Fetches a clean, multi-domain slice of Wikidata via the public SPARQL
endpoint (using only Python 3 stdlib — zero external dependencies) and
writes streaming S-expression triples to data/wikidata-slice.sexp.

Entities are encoded as human-readable, globally unique symbols:
  SLUG/QID   (e.g., MERCURY/Q308 for planet Mercury vs MERCURY/Q925 for element)
plus (SLUG/QID LABEL SLUG) triples for FIND-ENTITY disambiguation.
"""

import json
import os
import re
import sys
import time
import urllib.parse
import urllib.request

ENDPOINT = "https://query.wikidata.org/sparql"
USER_AGENT = "SourceOfTruthPoC/2.0 (https://github.com/local/source-of-truth; learning project)"


def sparql_query(query: str, retries: int = 3) -> list[dict]:
    params = urllib.parse.urlencode({"query": query, "format": "json"})
    url = f"{ENDPOINT}?{params}"
    req = urllib.request.Request(
        url,
        headers={
            "Accept": "application/sparql-results+json",
            "User-Agent": USER_AGENT,
        },
    )
    for attempt in range(1, retries + 1):
        try:
            with urllib.request.urlopen(req, timeout=45) as resp:
                data = json.loads(resp.read().decode("utf-8"))
                return data["results"]["bindings"]
        except Exception as e:
            if attempt == retries:
                raise
            print(f"  [retry {attempt}/{retries}] {e}", file=sys.stderr)
            time.sleep(2 * attempt)
    return []


def qid_from_uri(uri: str) -> str:
    return uri.rsplit("/", 1)[-1]


def slugify(label: str) -> str:
    """Turn a label like 'Solar System' into a clean Lisp symbol token SOLAR-SYSTEM."""
    s = label.strip().upper()
    s = re.sub(r"[^A-Z0-9]+", "-", s)
    s = s.strip("-")
    if not s:
        return "UNKNOWN"
    # Avoid leading '?' (pattern variable) or pure numbers as entity names
    if s[0].isdigit():
        s = "E-" + s
    return s


def canonical_entity(uri: str, label: str) -> tuple[str, str]:
    """Return (CANONICAL-SYMBOL, SLUG) e.g. ('MERCURY/Q308', 'MERCURY')."""
    qid = qid_from_uri(uri)
    slug = slugify(label) if label and not label.startswith("Q") else qid
    return f"{slug}/{qid}", slug


def add_triple(triples: set, s: str, p: str, o: str):
    if s and p and o:
        triples.add((s, p, o))


def fetch_astronomy(triples: set):
    print("Fetching Domain 1: Astronomy (planets, dwarf planets, moons, stars)...")
    q = """
    SELECT DISTINCT ?item ?itemLabel ?cls ?clsLabel ?parent ?parentLabel WHERE {
      VALUES ?cls { wd:Q3504248 wd:Q128207 wd:Q2199 wd:Q2537 wd:Q30014 }
      ?item wdt:P31 ?cls .
      OPTIONAL { ?item wdt:P397 ?parent . }
      SERVICE wikibase:label { bd:serviceParam wikibase:language "en". }
    } LIMIT 600
    """
    rows = sparql_query(q)
    for r in rows:
        ent, slug = canonical_entity(r["item"]["value"], r.get("itemLabel", {}).get("value", ""))
        cls_ent, cls_slug = canonical_entity(r["cls"]["value"], r.get("clsLabel", {}).get("value", ""))
        add_triple(triples, ent, "LABEL", slug)
        add_triple(triples, ent, "IS-A", cls_ent)
        add_triple(triples, cls_ent, "LABEL", cls_slug)
        add_triple(triples, cls_ent, "SUBCLASS-OF", "CELESTIAL-BODY/Q6999")
        if "parent" in r:
            par, par_slug = canonical_entity(r["parent"]["value"], r.get("parentLabel", {}).get("value", ""))
            add_triple(triples, ent, "ORBITS", par)
            add_triple(triples, par, "LABEL", par_slug)
    print(f"  -> {len(rows)} astronomy rows processed.")


def fetch_elements(triples: set):
    print("Fetching Domain 2: Chemistry (all chemical elements)...")
    q = """
    SELECT DISTINCT ?el ?elLabel ?num ?sym WHERE {
      ?el wdt:P31 wd:Q11344 .
      OPTIONAL { ?el wdt:P1086 ?num . }
      OPTIONAL { ?el wdt:P246 ?sym . }
      SERVICE wikibase:label { bd:serviceParam wikibase:language "en". }
    } LIMIT 200
    """
    rows = sparql_query(q)
    add_triple(triples, "CHEMICAL-ELEMENT/Q11344", "LABEL", "CHEMICAL-ELEMENT")
    add_triple(triples, "CHEMICAL-ELEMENT/Q11344", "SUBCLASS-OF", "CHEMICAL-SUBSTANCE/Q79529")
    for r in rows:
        ent, slug = canonical_entity(r["el"]["value"], r.get("elLabel", {}).get("value", ""))
        add_triple(triples, ent, "LABEL", slug)
        add_triple(triples, ent, "IS-A", "CHEMICAL-ELEMENT/Q11344")
        if "num" in r:
            try:
                num = str(int(float(r["num"]["value"])))
                add_triple(triples, ent, "ATOMIC-NUMBER", num)
            except ValueError:
                pass
        if "sym" in r:
            sym = slugify(r["sym"]["value"])
            add_triple(triples, ent, "ELEMENT-SYMBOL", sym)
    print(f"  -> {len(rows)} chemistry rows processed.")


def fetch_geography(triples: set):
    print("Fetching Domain 3: World Geography (countries, capitals, continents)...")
    q = """
    SELECT DISTINCT ?country ?countryLabel ?cap ?capLabel ?cont ?contLabel WHERE {
      ?country wdt:P31 wd:Q3624078 .
      OPTIONAL { ?country wdt:P36 ?cap . }
      OPTIONAL { ?country wdt:P30 ?cont . }
      SERVICE wikibase:label { bd:serviceParam wikibase:language "en". }
    } LIMIT 400
    """
    rows = sparql_query(q)
    add_triple(triples, "COUNTRY/Q3624078", "LABEL", "COUNTRY")
    add_triple(triples, "CITY/Q515", "LABEL", "CITY")
    add_triple(triples, "CONTINENT/Q5107", "LABEL", "CONTINENT")
    add_triple(triples, "CONTINENT/Q5107", "LOCATED-IN", "EARTH/Q2")
    for r in rows:
        c_ent, c_slug = canonical_entity(r["country"]["value"], r.get("countryLabel", {}).get("value", ""))
        add_triple(triples, c_ent, "LABEL", c_slug)
        add_triple(triples, c_ent, "IS-A", "COUNTRY/Q3624078")
        if "cap" in r:
            cap_ent, cap_slug = canonical_entity(r["cap"]["value"], r.get("capLabel", {}).get("value", ""))
            add_triple(triples, cap_ent, "LABEL", cap_slug)
            add_triple(triples, cap_ent, "IS-A", "CITY/Q515")
            add_triple(triples, c_ent, "CAPITAL", cap_ent)
            add_triple(triples, cap_ent, "LOCATED-IN", c_ent)
        if "cont" in r:
            cont_ent, cont_slug = canonical_entity(r["cont"]["value"], r.get("contLabel", {}).get("value", ""))
            add_triple(triples, cont_ent, "LABEL", cont_slug)
            add_triple(triples, cont_ent, "IS-A", "CONTINENT/Q5107")
            add_triple(triples, c_ent, "LOCATED-IN", cont_ent)
            add_triple(triples, cont_ent, "LOCATED-IN", "EARTH/Q2")
    print(f"  -> {len(rows)} geography rows processed.")


def fetch_biology(triples: set):
    print("Fetching Domain 4: Tree of Life (vertebrate orders, families & species)...")
    q = """
    SELECT DISTINCT ?taxon ?taxonLabel ?parent ?parentLabel WHERE {
      ?taxon wdt:P171 ?parent .
      ?parent wdt:P171* wd:Q7377 .
      ?taxon wdt:P105 ?rank .
      VALUES ?rank { wd:Q36602 wd:Q35409 wd:Q34740 }
      SERVICE wikibase:label { bd:serviceParam wikibase:language "en". }
    } LIMIT 800
    """
    rows = sparql_query(q)
    add_triple(triples, "MAMMALIA/Q7377", "LABEL", "MAMMALIA")
    add_triple(triples, "MAMMALIA/Q7377", "SUBCLASS-OF", "VERTEBRATA/Q25241")
    add_triple(triples, "VERTEBRATA/Q25241", "SUBCLASS-OF", "ANIMALIA/Q729")
    add_triple(triples, "ANIMALIA/Q729", "SUBCLASS-OF", "LIFE/Q3")
    for r in rows:
        t_ent, t_slug = canonical_entity(r["taxon"]["value"], r.get("taxonLabel", {}).get("value", ""))
        p_ent, p_slug = canonical_entity(r["parent"]["value"], r.get("parentLabel", {}).get("value", ""))
        add_triple(triples, t_ent, "LABEL", t_slug)
        add_triple(triples, p_ent, "LABEL", p_slug)
        add_triple(triples, t_ent, "SUBCLASS-OF", p_ent)
    print(f"  -> {len(rows)} biology taxonomy rows processed.")


def main():
    out_path = os.path.join("data", "wikidata-slice.sexp")
    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    triples: set[tuple[str, str, str]] = set()

    fetch_astronomy(triples)
    fetch_elements(triples)
    fetch_geography(triples)
    fetch_biology(triples)

    sorted_triples = sorted(triples)
    with open(out_path, "w", encoding="utf-8") as f:
        f.write(";;; Wikidata Multi-Domain Slice (Astronomy, Chemistry, Geography, Biology)\n")
        for s, p, o in sorted_triples:
            f.write(f"({s} {p} {o})\n")

    print(f"Wrote {len(sorted_triples)} unique triples to {out_path}")


if __name__ == "__main__":
    main()
