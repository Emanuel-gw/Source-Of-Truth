# Source of Truth — Complete Architecture & Reference Documentation

> **Version:** 3.0 / Storage Engine 4.0 (Full-Wikidata Neuro-Symbolic Research Engine)  
> **Core Runtime:** ANSI Common Lisp (SBCL) + Native `sb-alien` LMDB (`liblmdb.so.0`)  
> **External Lisp Dependencies:** Zero (ASDF & `sb-alien` are built into SBCL)  
> **Local AI Runner:** Self-contained `llama.cpp` (`runner/`) + `Dolphin3.0-Llama3.2-3B-Q4_K_M.gguf`  
> **Local Metasearch:** Self-hosted SearXNG Docker container (`searxng/`, `127.0.0.1:8888`)  
> **Verified Scale:** **943,195,312 real Wikidata facts** (`882,572,934` beliefs + `60,622,378` English labels) + **Verified Passage Store** in **92 GB** on disk

---

## 1. System Architecture Overview

**Source of Truth (SoT)** is a **Neuro-Symbolic Truth Search & Research Engine**:
- **Symbolic Core (Common Lisp + LMDB):** Holds **100% of long-term memory** deterministically — both the 943M-fact Triple Graph and the **Verified Passage Store** (for rich multi-sentence explanations and your Personal Library) — with provenance, Truth Maintenance (JTMS), temporal intervals `[from, to)`, source trust scores, contradiction flagging, lazy backward chaining, and natively compiled rules.
- **Stateless Neural Edge (Local 3B LLM):** Has **zero memory** and **no direct write access** to LMDB. It serves as:
  1. A **3-Way Intent Router + Triple Translator** (`FACT` / `EXPLAIN` / `VERIFY`)
  2. A **Stateless Research Planner** (query decomposition into 1–3 focused sub-queries)
  3. A **Multi-Source Consensus Evaluator** with **deterministic Python quote-grounding** (zero citation laundering) and quarantined `[LLM-ONLY]` / `[SYNTHESIS]` attribution.

```text
+------------------------------------------------------------------------------+
|                         INTERFACES (4 Entry Points)                          |
|  1. Terminal Shell (bash sot)        3. Read-Only HTTP API & Web UI (:8090)  |
|  2. Common Lisp REPL (in-package sot) 4. MCP stdio Server (for LLMs)         |
+------------------------------------------------------------------------------+
                                      |
                                      v
+------------------------------------------------------------------------------+
|         3-WAY INTENT ROUTER & SURFACE LAYER (translate-query + api.lisp)     |
|  1. FACT    ("Where was Einstein born?") -> 943M Triple Graph (LMDB)         |
|  2. EXPLAIN ("What is a silicon dangling bond?") -> 0ms fast-path ->         |
|             Local Verified Passage Store (<1ms) -> Multi-Source Synthesis    |
|  3. VERIFY  ("Was Pluto a planet in 1990?") -> Graph + Temporal/Conflicts -> |
|             Stateless Multi-Source Consensus                                 |
+------------------------------------------------------------------------------+
          |                                                    |
          v                                                    v
+------------------------------------------+   +-------------------------------+
|       SYMBOLIC TRUTH CORE (Lisp)         |   |  STATELESS MULTI-SOURCE AGENT |
|  • JTMS & Provenance (src/tms.lisp)      |   |  • Reasoning / Query Planner  |
|  • Verified Passages (src/passages.lisp) |   |  • Tier 1: trusted_sources.txt|
|  • Personal Library (ingest-library.py)  |   |  • Tier 2: SearXNG/RSS/DOI    |
|  • Compiled Rules & Delta Joins          |   |  • Plain-text + SSRF guarded  |
|  • Lazy Backward Chaining (backward.lisp)|   |  • Deterministic Quote Ground |
|  • Contradictions & Trust                |   |  • Tier 4: [LLM-ONLY] (t=20)  |
+------------------------------------------+   +-------------------------------+
                      |
                      v
+------------------------------------------------------------------------------+
|           64-BIT BIGINT INDEXED STORAGE LAYER (src/store.lisp + lmdb.lisp)   |
|  • Memory Backend (O(1) hash indexes)  OR  LMDB Backend (256 GiB mmap)       |
|  • Zero-Dict Bit-Tagging: Q<N> (tag 00), P<N> (tag 01), Custom (tag 10)      |
|  • 10 LMDB DBIs: spo64, pos64, osp64, labels-i2l, labels-l2i, dict-s2i,      |
|                  dict-i2s, meta, passages, passage-tok                       |
|  • 2-Byte Compact Binary Provenance for timeless bulk facts                  |
+------------------------------------------------------------------------------+
```

---

## 2. Directory & Module Map

### Root Files & Deployment
| File | Purpose |
| :--- | :--- |
| `source-of-truth.asd` | Zero-dependency ASDF system definition loading all 17 Lisp modules in serial order. |
| `sot` | Terminal launcher script. Auto-warms `llama-server` in the background and opens `data/wikidata-full.lmdb/` (or any DB passed as `$1`). |
| `trusted_sources.txt` | Editable Verified Tier allowlist of domains and trust scores (`0..100`) queried FIRST by the stateless verifier. |
| `library/` | Drop-in folder for your Personal Library (`.pdf`, `.md`, `.txt`, `.rst`, `.org`; PDFs are gitignored). |
| `searxng/` | Local-only SearXNG Docker setup (`docker-compose.yml`, `start-searxng.sh`) bound strictly to `127.0.0.1:8888`. |
| `deploy/source-of-truth.service` | Ready-to-install `systemd` unit for auto-booting SoT on a dedicated Linux machine. |
| `DESIGN.md` | Original collaborative design specification (v1.0). |
| `solar-system-seed.lisp` | Clean astronomy seed demonstrating `subclass-of` vs `is-a`, `:unless` exceptions, and `FORBID` constraints. |
| `symbolic-ai.lisp` | Original single-file PoC kept for learning/reference. |

### Common Lisp Core (`src/` — 17 modules, read in this order)
1. **`src/package.lisp`** — Defines `#:source-of-truth` (nickname `#:sot`), shadows `cl:inspect`, and exports the full public verb API (including `note`, `lookup`, `define`, `ingest`, `forget-passage`, `list-passages`, `passage-count`).
2. **`src/types.lisp`** — Core `defstruct` definitions (`belief`, `justification`, `rule`, `relation-spec`, `constraint`, `conflict`) and global state.
3. **`src/lmdb.lisp`** — Direct `sb-alien` FFI bindings to `liblmdb.so.0` (LMDB 0.9.x): transactions, raw binary `get`/`put`/`del`, `MDB_SET_RANGE`/`MDB_NEXT` prefix cursor scans, `MDB_APPEND`/`MDB_NOSYNC`, and O(1) `mdb_stat` entry counting.
4. **`src/store.lisp`** — Pluggable storage protocol (`memory-store` and `lmdb-store`), 64-bit big-endian bit-tagging, 2-byte compact binary provenance, `SPO`/`POS`/`OSP` index selection, dedicated Label DB (`labels-i2l` / `labels-l2i`), and Passage DB handles (`passages` / `passage-tok`).
5. **`src/passages.lisp`** — **V3 Verified Passage Store**: ACID LMDB + in-memory storage for rich multi-sentence explanations & research notes, with canonical topic slugs, inverted keyword index (`passage-tok`), stopword filtering, and sub-millisecond offline ranking.
6. **`src/labels.lisp`** — Universal self-healing label hydration (`hydrate-wikidata-labels`) and human-readable formatting (`entity-display-name`, `format-triple-human`).
7. **`src/matcher.lisp`** — `?variable` unification, indexed joins (`match-patterns-indexed`), and semi-naive delta joins (`match-patterns-with-delta`).
8. **`src/parser.lisp`** — Dual-syntax surface parser accepting natural strings and Lisp forms, normalizing symbols into `#:source-of-truth`.
9. **`src/tms.lisp`** — Justification-based Truth Maintenance System (JTMS-lite): temporal validity `[valid-from, valid-to)`, weakest-link source trust scoring, O(1) `*assumptions-by-triple*` exception invalidation, cascading `retract-belief`, and recursive `format-explanation`.
10. **`src/backward.lisp`** — Hybrid lazy backward chaining (cycle-safe BFS) for `:transitive t :lazy t` relations (`subclass-of`, `located-in`) and lazy `IS-A` class inheritance, with temporal filtering and lazy proof-tree printing.
11. **`src/rules.lisp`** — Compiles each rule via SBCL's native `(compile nil ...)` into both a full indexed function and `K` semi-naive `delta-fns`, runs fixed-point forward chaining, handles `EXCEPT`, and implements inductive concept learning (`LEARN`).
12. **`src/contradictions.lisp`** — Indexed `FORBID` constraint checking, `:unique` relation checks, `:flag` default policy, automatic pruning when constraints change, and `resolve-conflict-by-id` / `resolve-conflict-by-trust`.
13. **`src/persistence.lisp`** — Syncs rules, relations, constraints, trust scores, and suppressions into LMDB's `meta` B+tree for instant reboot recovery, plus portable `.lisp` flat-file `SAVE` / `LOAD-KB`.
14. **`src/importer.lisp`** — Three ingestion tiers: S-expression batch import, zero-intern streaming TSV import, and sorted `MDB_APPEND` bulk loaders.
15. **`src/api.lisp`** — All public verbs: `tell`, `assign`, `forget`, `trust`, `ask`, `smart-ask` (3-Way Intent Router), `define`, `verify` (Multi-Source Consensus + Reasoning + Quote Grounding), `ingest` (Personal Library), `explain`, `inspect`, `find-entity`, `status`, `register`, `except`, `forbid`, `learn`, `conflicts`, `resolve`, `open-kb`, `close-kb`, `with-batch`, `save`, `load-kb`.
16. **`src/shell.lisp`** — Paren-free interactive terminal shell (`sot:shell`) with `"VERB" "EVERYTHING ELSE"` passage/library commands and persistent machine-readable worker (`sot:worker-loop`).
17. **`src/demo.lisp`** — Interactive walkthrough (`sot:run-demo`) and automated regression test suite (`sot:run-tests`, covering Phases 1–5 + V3 Passages & Personal Library).

### Scripts, Runner & Web (`scripts/`, `runner/`, `web/`)
| File | Purpose |
| :--- | :--- |
| `scripts/boot-sot.sh` | Unified preflight + LMDB integrity check + SearXNG + `llama-server` + Web Server startup script (`--check-only`, `--no-web`, `systemd`-ready). |
| `scripts/verify-claim.py` | Stateless Multi-Source Consensus Engine: query decomposition planner, Tier 1 verified sources (`trusted_sources.txt`: Wikipedia, arXiv, trusted RSS, verified SearXNG), Tier 2 safe plain-text unverified fallback (SearXNG, open RSS, Crossref), SSRF/HTML-stripping safety guards, lexical relevance gate, deterministic quote-grounding, and quarantined Tier 4 `[LLM-ONLY]` fallback. |
| `scripts/translate-query.py` | V3 3-Way Intent Router (`FACT` / `EXPLAIN` / `VERIFY`) + Triple Translator with 0 ms deterministic fast-path for `EXPLAIN` queries and plain-English predicate mapping (`award-received` -> `P166`, `director` -> `P57`, `educated-at` -> `P69`, `genre` -> `P136`). |
| `scripts/ingest-library.py` | Personal Library chunker & ingester: extracts Markdown/text sections and PDF pages (`pdftotext`) into LMDB Verified Passages with `file://` provenance and optional stateless LLM triple extraction. |
| `scripts/sot-web-server.py` | Zero-dependency read-only HTTP API + Web Chat UI server (raw Lisp & write verbs strictly blocked with `403`). |
| `web/index.html` | Single-file dark-mode Web Research Console served at `GET /`. |
| `scripts/sot-mcp-server.py` | Zero-dependency MCP JSON-RPC 2.0 `stdio` server exposing 9 tools to external LLMs. |
| `scripts/fetch-labels.py` | Batch Wikidata `wbgetentities` label hydrator (50 `Q<N>`/`P<N>` IDs per HTTP call). |
| `scripts/extract-wikidata-hex.py` | Single-pass 64-bit hex triple & label extractor for Divide-and-Conquer bulk builds. |
| `scripts/bulk-build-wikidata.sh` | Full Divide-and-Conquer `lbzip2` -> GNU `sort` -> `MDB_APPEND` builder for all of Wikidata. |
| `scripts/resume-bulk-build.sh` | Resumes a Divide-and-Conquer bulk build from Stage 3b (`POS64`) cleanly after a reboot. |
| `runner/start-runner.sh` | Launches `runner/bin/llama-server` on `127.0.0.1:8089` across all CPU cores. |

---

## 3. Binary Storage & Scaling Internals (How 943M Facts Fit in 92 GB)

### 3.1 Zero-Dictionary 64-Bit Bit-Tagging
Every atom in LMDB is encoded as a **big-endian 64-bit unsigned integer** whose top 2 bits carry its type tag:

| Top 2 Bits | Tag | Meaning | Dictionary Storage |
| :--- | :--- | :--- | :--- |
| `00` | `+tag-qid+` | Wikidata entity `Q<N>` (e.g. `Q31` = integer `31`) | **0 bytes** (computed on the fly!) |
| `01` | `+tag-pid+` | Wikidata property `P<N>` (e.g. `P57` = `(1<<62)\|57`) | **0 bytes** (computed on the fly!) |
| `10` | `+tag-dict+` | Custom symbols/predicates/numbers (`IS-A`, `ROBIN`, `80`) | Stored in `dict-s2i` / `dict-i2s` |

### 3.2 LMDB Sub-Databases (10 of 16 DBI slots used)
1. **`spo64`** — 24-byte `(S, P, O)` -> belief provenance value (2-byte compact binary for timeless bulk facts).
2. **`pos64`** — 24-byte `(P, O, S)` -> 0-byte index value.
3. **`osp64`** — 24-byte `(O, S, P)` -> 0-byte index value.
4. **`labels-i2l`** — 8-byte `entity-ID` -> UTF-8 label string.
5. **`labels-l2i`** — `<utf8(label)> + 0x1F + 8-byte entity-ID` -> 0-byte reverse lookup.
6. **`dict-s2i` / `dict-i2s`** — Bidirectional dictionary for non-`Q`/`P` atoms only.
7. **`meta`** — Serialized rules, relations, constraints, trust scores, suppressions, and `dict-next-id`.
8. **`passages`** — Canonical uppercase topic slug -> serialized Verified Passage plist (title, full text, source, URL, trust, verified flag, consensus, confidence, timestamp).
9. **`passage-tok`** — Inverted keyword index `<TOKEN>\0<SLUG>` -> 0-byte value for sub-millisecond offline full-text passage retrieval.

### 3.3 Measured Benchmarks (12-Core CPU, 17 GB RAM, NVMe SSD)
- **Full Wikidata Footprint:** **92 GB** for **882,572,934 beliefs + 60,622,378 labels** (~104 bytes/triple fully indexed).
- **Cold-Start Reopen (`open-kb`):** **~1 ms** (instant `mmap`).
- **O(1) `status` Count (`mdb_stat`):** **< 1 ms**, zero heap allocation.
- **Indexed `ASK` & Local `LOOKUP` Latency:** **< 1 ms** in Lisp, **~14 ms** over HTTP JSON.

---

## 4. Multi-Source Consensus, Safety & Attribution Tiers

Every online verification (`scripts/verify-claim.py`) enforces strict plain-text safety and transparent attribution:

1. **Plain-Text-Only & SSRF Safety:**
   - `is_safe_public_url()` allows only `http(s)` URLs resolving to globally routable public IPs (blocks `localhost`, `127.0.0.0/8`, `10.0.0.0/8`, `192.168.0.0/16`, `file://`, etc.).
   - Hard 256 KiB response cap, text/XML/JSON/HTML `Content-Type` check, double-unescaped HTML & `<script>`/`<style>`/`<iframe>` stripping. **Nothing fetched is ever executed.**
2. **4-Tier Trust Hierarchy:**
   - **Tier 1 — Verified Sources FIRST (`trusted_sources.txt`, trust `75–95`):** Wikipedia, arXiv, trusted Google News RSS (`nature.com`, `science.org`, `nasa.gov`, `britannica.com`, `nih.gov`, `reuters.com`, `bbc.com`, `npr.org`, etc.), and verified-domain hits from local SearXNG.
   - **Tier 2 — Safe Unverified Fallback (`trust=30`, `[UNVERIFIED]`):** Only used if Tier 1 finds `< 3` distinct verified domains (up to 5 total domains via SearXNG, open Google News RSS, Crossref).
   - **Tier 3 — Honest LLM Synthesis (`Consensus: LLM_SYNTHESIS`, `trust=40`, `[SYNTHESIS]`):** Triggered deterministically when `quote_match_score()` detects that no single fetched excerpt directly contains the quoted answer (eliminates citation laundering!).
   - **Tier 4 — Quarantined `[LLM-ONLY]` Fallback (`Consensus: LLM_ONLY`, `trust=20`):** Only runs when 0 relevant web excerpts are found across all tiers.
3. **Write Protection:** `verify ... apply` / `save` and `define ... save` **refuse** to write into LMDB unless `verified_backed = T` (at least one grounded Verified source backs the verdict).

---

## 5. Complete Interface Reference

### A. Terminal Shell (`bash sot [path/to/db.lmdb/]`)
| Command | Description |
| :--- | :--- |
| `q <English question>` / `? <question>` | **3-Way Intent Router:** routes `FACT` -> Triple Graph, `EXPLAIN` -> Local Passages (0 ms fast-path), `VERIFY` -> Graph + Temporal/Conflicts -> Multi-Source Consensus. |
| `define <anything> [save]` | `"VERB" "EVERYTHING ELSE"` lookup: checks Local Verified Passages first, falls back to Multi-Source Consensus, and caches verified answers in LMDB when `save` is passed. |
| `about <anything>` / `lookup <keywords>` | Instant (<1 ms) offline keyword search over the Local Verified Passage Store. |
| `note <topic> :: <text>` | Store a multi-sentence verified note/passage directly in LMDB. |
| `ingest [path] [source S] [trust N] [triples]` | Ingest `.pdf`/`.md`/`.txt` files from `library/` (or any path) into Verified Passages (+ optional LLM triple extraction). |
| `passages` / `forget-note <topic>` | List or delete stored local passages. |
| `online <claim>` / `verify <claim> [apply\|save]` | Force live Multi-Source Consensus (bare command checks LLM runner health). |
| `ask <S P O> [at <year>]` | Direct local LMDB query with smart label resolution & lazy backward chaining. |
| `explain <S P O> [at <year>]` | Full provenance proof tree, trust score, and temporal bounds. |
| `find <name>` / `inspect <entity-or-rule>` | Entity disambiguation and auto-hydrated inspection. |
| `tell` / `assign` / `forget` | Assert, overwrite, or retract facts with JTMS cascade. |
| `rule` / `except` / `forbid` / `learn` | Register natively compiled rules, exceptions, constraints, or induce concepts. |
| `trust [source] [0..100]` | List or set source trust scores. |
| `conflicts` / `resolve <id> keep <S P O>` / `resolve <id> by trust` | Inspect and resolve flagged contradictions. |
| `status` / `rules` / `relations` / `constraints` | Instant O(1) knowledge-base overview (Beliefs, Labels, Passages, Conflicts). |
| `save <file>` / `load <file>` | Portable flat-file `.lisp` snapshot export/import. |
| `(<lisp-form>)` | Evaluate raw Common Lisp directly (terminal only — disabled over HTTP). |

### B. Read-Only HTTP API & MCP Server
- **HTTP API (`scripts/sot-web-server.py`):** `GET /`, `GET /api/status`, `GET /api/conflicts`, `POST /api/query` (read-only modes: `smart`, `ask`, `online`, `verify`, `define`, `about`, `lookup`, `passages`, `find`, `inspect`, `explain`; raw Lisp and write verbs return `403 Forbidden`).
- **MCP `stdio` Server (`scripts/sot-mcp-server.py`):** Exposes 9 JSON-RPC 2.0 tools (`sot_find`, `sot_ask`, `sot_explain`, `sot_inspect`, `sot_tell`, `sot_forget`, `sot_conflicts`, `sot_status`, `sot_verify`).

---

## 6. Deploying to Another Machine (`boot-sot.sh` + `systemd`)

1. **Install system packages on the target Linux machine:**
   ```bash
   sudo apt install -y sbcl liblmdb0 python3 curl poppler-utils docker.io docker-compose-v2
   ```
2. **Copy the project + local data/runner:**
   - Clone the Git repo (`https://github.com/Emanuel-gw/Source-Of-Truth`).
   - Copy `data/wikidata-full.lmdb/data.mdb` (using `rsync -a --sparse` while no writer is open) and `runner/` (`bin/llama-server` + `models/*.gguf`).
3. **Verify integrity & boot everything:**
   ```bash
   # Integrity check only (preflight + LMDB B+tree check):
   bash scripts/boot-sot.sh --check-only

   # Boot SearXNG + LLM only (for CLI ./sot):
   bash scripts/boot-sot.sh --no-web

   # Full boot (checks + SearXNG + LLM + Read-Only Web Server):
   bash scripts/boot-sot.sh
   ```
4. **Install as a `systemd` startup service:**
   ```bash
   sudo cp deploy/source-of-truth.service /etc/systemd/system/source-of-truth.service
   # Edit User=, WorkingDirectory=, and SOT_WEB_HOST= (0.0.0.0 for LAN)
   sudo systemctl daemon-reload
   sudo systemctl enable --now source-of-truth
   sudo systemctl status source-of-truth
   ```

---

## 7. Roadmap (V4 & Beyond)

- **V4 — Hybrid Semantic Search (Local Embeddings):** Pair the `passage-tok` inverted index with lightweight local embeddings so `lookup` and `q` match synonyms & paraphrases across your Personal Library.
- **V4 — Personal Layer Backup/Sync (`backup-sot.sh`):** Export/import only your personal layer (custom triples, rules, trust scores, and Verified Passages) in kilobytes separately from the 92 GB base Wikidata LMDB.
- **V4 — Scheduled Staleness Refresh:** Periodic `systemd` timer re-checking time-sensitive or low-confidence facts against `trusted_sources.txt` and flagging `CHANGED` / `CONFLICTED` entries.
- **V5/V6 — Authenticated Admin HTTP Mode & Rich Web UI:** Token/password-protected write endpoints (`tell`, `note`, `ingest`, `resolve`) + visual proof-tree explorer, conflict resolution UI, and Personal Library manager.
