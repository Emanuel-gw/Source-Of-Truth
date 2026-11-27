# Source of Truth — Complete Architecture & Reference Documentation

> **Version:** 4.0 (Full-Wikidata Neuro-Symbolic Engine)  
> **Core Runtime:** ANSI Common Lisp (SBCL) + Native `sb-alien` LMDB (`liblmdb.so.0`)  
> **External Lisp Dependencies:** Zero (ASDF & `sb-alien` are built into SBCL)  
> **Local AI Runner:** Self-contained `llama.cpp` (`runner/`) + `Dolphin3.0-Llama3.2-3B-Q4_K_M.gguf`  
> **Verified Scale:** **943,195,312 real Wikidata facts** (`882,572,934` beliefs + `60,622,378` English labels) in **92 GB** on disk

---

## 1. System Architecture Overview

**Source of Truth (SoT)** is a **Neuro-Symbolic Knowledge Engine**:
- **Symbolic Core (Common Lisp + LMDB):** Holds **100% of long-term memory** deterministically, with provenance, Truth Maintenance (JTMS), temporal intervals, source trust scores, contradiction flagging, lazy backward chaining, and self-modifying compiled rules.
- **Stateless Neural Edge (Local 3B LLM):** Has **zero memory** and **no write access**. It acts strictly as a translator (`English -> 3-word triple`) and a zero-context fact-checker restricted to domains in `trusted_sources.txt`.

```text
+------------------------------------------------------------------------------+
|                         INTERFACES (4 Entry Points)                          |
|  1. Terminal Shell (bash sot)        3. Web Chat UI & REST API (:8090)       |
|  2. Common Lisp REPL (in-package sot) 4. MCP stdio Server (for LLMs)         |
+------------------------------------------------------------------------------+
                                      |
                                      v
+------------------------------------------------------------------------------+
|                   SURFACE & TRANSLATION LAYER (src/api.lisp)                 |
|  • Dual Syntax Parser (strings & Lisp triples)                               |
|  • Smart Label Resolution & Context-Aware Disambiguation (ASK / TELL)        |
|  • Universal Self-Healing Label Hydration (src/labels.lisp)                  |
|  • Smart English Query (q): Local LMDB first (<1ms) -> Online fallback       |
+------------------------------------------------------------------------------+
          |                                                    |
          v                                                    v
+------------------------------------------+   +-------------------------------+
|       SYMBOLIC TRUTH CORE (Lisp)         |   |  STATELESS LOCAL RESEARCH     |
|  • JTMS & Provenance (src/tms.lisp)      |   |  • ZERO memory / fresh ctx    |
|  • Semi-Naive Compiled Rules (rules.lisp)|   |  • trusted_sources.txt only   |
|  • Lazy Backward Chaining (backward.lisp)|   |  • llama-server (:8089)       |
|  • Contradictions & Trust (contradictions)|  |  • JSON-schema grammar        |
+------------------------------------------+   +-------------------------------+
                      |
                      v
+------------------------------------------------------------------------------+
|           64-BIT BIGINT INDEXED STORAGE LAYER (src/store.lisp + lmdb.lisp)   |
|  • Memory Backend (O(1) hash indexes)  OR  LMDB Backend (256 GiB mmap)       |
|  • Zero-Dict Bit-Tagging: Q<N> (tag 00), P<N> (tag 01), Custom (tag 10)      |
|  • 5 B+Tree Indexes: spo64, pos64, osp64, labels-i2l, labels-l2i (+ meta)    |
|  • 2-Byte Compact Binary Provenance for timeless bulk facts                  |
+------------------------------------------------------------------------------+
```

---

## 2. Directory & Module Map

### Root Files
| File | Purpose |
| :--- | :--- |
| `source-of-truth.asd` | Zero-dependency ASDF system definition loading all 16 Lisp modules in serial order. |
| `sot` | Terminal launcher script. Auto-warms `llama-server` in the background and opens `data/wikidata-full.lmdb/` (or any DB passed as `$1`). |
| `trusted_sources.txt` | Editable allowlist of domains and trust scores (`0..100`) used by the stateless verifier. |
| `DESIGN.md` | Original collaborative design specification (v1.0). |
| `solar-system-seed.lisp` | Clean astronomy seed demonstrating `subclass-of` vs `is-a`, `:unless` exceptions, and `FORBID` constraints. |
| `symbolic-ai.lisp` | Original single-file PoC kept for learning/reference. |

### Common Lisp Core (`src/` — read in this order to learn the codebase)
1. **`src/package.lisp`** — Defines `#:source-of-truth` (nickname `#:sot`), shadows `cl:inspect`, and exports the public verb API.
2. **`src/types.lisp`** — Core `defstruct` definitions (`belief`, `justification`, `rule`, `relation-spec`, `constraint`, `conflict`) and global state (`*store*`, `*rules*`, `*relations*`, `*constraints*`, `*conflicts*`, `*source-trust*`, `*query-time*`).
3. **`src/lmdb.lisp`** — Direct `sb-alien` FFI bindings to `liblmdb.so.0` (LMDB 0.9.x): transactions, raw binary `get`/`put`/`del`, `MDB_SET_RANGE`/`MDB_NEXT` prefix cursor scans, `MDB_APPEND`/`MDB_NOSYNC`, and O(1) `mdb_stat` entry counting.
4. **`src/store.lisp`** — Pluggable storage protocol (`memory-store` and `lmdb-store`), 64-bit big-endian bit-tagging, 2-byte compact binary provenance, `SPO`/`POS`/`OSP` index selection, and the dedicated `labels-i2l` / `labels-l2i` Label DB.
5. **`src/labels.lisp`** — Universal self-healing label hydration (`hydrate-wikidata-labels`) and human-readable formatting (`entity-display-name`, `format-triple-human`) shared across all commands.
6. **`src/matcher.lisp`** — `?variable` unification, indexed joins (`match-patterns-indexed`), and semi-naive delta joins (`match-patterns-with-delta`).
7. **`src/parser.lisp`** — Dual-syntax surface parser accepting natural strings (`"if ?x is-a bird then ?x can fly unless ?x is-a penguin"`) and Lisp forms (`'(robin is-a bird)`), normalizing symbols into `#:source-of-truth`.
8. **`src/tms.lisp`** — Justification-based Truth Maintenance System (JTMS-lite): temporal validity `[valid-from, valid-to)`, weakest-link source trust scoring, O(1) `*assumptions-by-triple*` exception invalidation, cascading `retract-belief`, and recursive `format-explanation`.
9. **`src/backward.lisp`** — Hybrid lazy backward chaining (cycle-safe BFS) for `:transitive t :lazy t` relations (`subclass-of`, `located-in`) and lazy `IS-A` class inheritance, with temporal filtering and lazy proof-tree printing.
10. **`src/rules.lisp`** — Compiles each rule via SBCL's native `(compile nil ...)` into both a full indexed function and `K` semi-naive `delta-fns`, runs fixed-point forward chaining, handles `EXCEPT`, and implements inductive concept learning (`LEARN`).
11. **`src/contradictions.lisp`** — Indexed `FORBID` constraint checking, `:unique` relation checks, `:flag` default policy, automatic pruning when constraints change, and `resolve-conflict-by-id` / `resolve-conflict-by-trust`.
12. **`src/persistence.lisp`** — Syncs rules, relations, constraints, trust scores, and suppressions into LMDB's `meta` B+tree for instant reboot recovery, plus portable `.lisp` flat-file `SAVE` / `LOAD-KB`.
13. **`src/importer.lisp`** — Three ingestion tiers: S-expression batch import (`import-triples-file`), zero-intern streaming TSV import (`import-tsv-stream`), and sorted `MDB_APPEND` bulk loaders (`bulk-append-hex-index`, `bulk-append-labels-i2l`, `bulk-append-labels-l2i`).
14. **`src/api.lisp`** — All public human/LLM verbs (`tell`, `assign`, `forget`, `trust`, `ask`, `smart-ask`, `verify`, `explain`, `inspect`, `find-entity`, `status`, `register`, `except`, `forbid`, `learn`, `conflicts`, `resolve`, `open-kb`, `close-kb`, `with-batch`, `save`, `load-kb`).
15. **`src/shell.lisp`** — Paren-free interactive terminal shell (`sot:shell`) and persistent machine-readable worker (`sot:worker-loop` using `<<<SOT_READY>>>` / `<<<SOT_END>>>` sentinels).
16. **`src/demo.lisp`** — Interactive walkthrough (`sot:run-demo`) and automated regression test suite (`sot:run-tests`).

### Scripts, Runner & Web (`scripts/`, `runner/`, `web/`)
| File | Purpose |
| :--- | :--- |
| `scripts/sot-web-server.py` | Zero-dependency read-only HTTP API + Web Chat UI server (raw Lisp & write verbs strictly blocked with `403`). |
| `web/index.html` | Single-file dark-mode Web Research Console served at `GET /`. |
| `scripts/sot-mcp-server.py` | Zero-dependency MCP (Model Context Protocol) JSON-RPC 2.0 `stdio` server exposing 9 tools to external LLMs. |
| `scripts/verify-claim.py` | Stateless, zero-memory Local Research Agent (reads `trusted_sources.txt`, queries Wikipedia/news strictly from allowed domains, calls local `llama-server` with JSON-schema grammar). |
| `scripts/translate-query.py` | Zero-memory English -> canonical 3-word triple translator with few-shot surname/symbol/acronym expansion. |
| `scripts/fetch-labels.py` | Batch Wikidata `wbgetentities` label hydrator (50 `Q<N>`/`P<N>` IDs per HTTP call). |
| `scripts/extract-wikidata-hex.py` | Single-pass 64-bit hex triple & label extractor for Divide-and-Conquer bulk builds. |
| `scripts/bulk-build-wikidata.sh` | Full Divide-and-Conquer `lbzip2` -> GNU `sort` -> `MDB_APPEND` builder for all of Wikidata. |
| `scripts/resume-bulk-build.sh` | Resumes a Divide-and-Conquer bulk build from Stage 3b (`POS64`) cleanly after a reboot. |
| `scripts/fetch-wikidata.py` | SPARQL fetcher for smaller multi-domain Wikidata slices (`data/wikidata-slice.sexp`). |
| `runner/bin/llama-server` | Prebuilt `llama.cpp` Ubuntu x64 HTTP inference server. |
| `runner/models/Dolphin3.0-Llama3.2-3B-Q4_K_M.gguf` | Local 3B low-refusal instruct model (1.9 GB). |
| `runner/start-runner.sh` | Launches `llama-server` on `127.0.0.1:8089` across all CPU cores. |

---

## 3. Binary Storage & Scaling Internals (How 943M Facts Fit in 92 GB)

### 3.1 Zero-Dictionary 64-Bit Bit-Tagging
Every atom in LMDB is encoded as a **big-endian 64-bit unsigned integer** whose top 2 bits carry its type tag:

| Top 2 Bits | Tag | Meaning | Dictionary Storage |
| :--- | :--- | :--- | :--- |
| `00` | `+tag-qid+` | Wikidata entity `Q<N>` (e.g. `Q31` = integer `31`) | **0 bytes** (computed on the fly!) |
| `01` | `+tag-pid+` | Wikidata property `P<N>` (e.g. `P57` = `(1<<62)\|57`) | **0 bytes** (computed on the fly!) |
| `10` | `+tag-dict+` | Custom symbols/predicates/numbers (`IS-A`, `ROBIN`, `80`) | Stored in `dict-s2i` / `dict-i2s` |

Because big-endian byte order matches numerical order, LMDB's B+trees support exact **8-byte (1-slot)**, **16-byte (2-slot)**, and **24-byte (3-slot)** binary prefix scans across all 8 wildcard patterns of `(S, P, O)` in **O(log N + K)** time.

### 3.2 LMDB Sub-Databases
1. **`spo64`** — 24-byte `(S, P, O)` -> belief provenance value.
2. **`pos64`** — 24-byte `(P, O, S)` -> 0-byte value (index).
3. **`osp64`** — 24-byte `(O, S, P)` -> 0-byte value (index).
4. **`labels-i2l`** — 8-byte `entity-ID` -> UTF-8 label string (avoids triple-graph bloat!).
5. **`labels-l2i`** — `<utf8(label)> + 0x1F + 8-byte entity-ID` -> 0-byte value (reverse label lookup).
6. **`dict-s2i` / `dict-i2s`** — Bidirectional dictionary for non-`Q`/`P` atoms only (just 15 entries on full Wikidata!).
7. **`meta`** — Serialized rules, relations, constraints, trust scores, suppressions, and `dict-next-id`.

### 3.3 2-Byte Compact Binary Provenance
- Timeless single-source `:told` facts (e.g. `:wikidata`, `:wikipedia`, `:user`) pack into **2 bytes**: `#(1 <source-code>)` instead of ~52-byte ASCII S-expressions.
- Derived, temporal (`[from, to)`), or multi-justification beliefs automatically use full S-expression serialization (distinguished by byte `0` = `#\(`).

### 3.4 Measured Benchmarks (This Machine: 12-Core CPU, 17 GB RAM, NVMe SSD)
- **Full Wikidata Raw Input:** 8,292,371,511 lines (`41 GB` `.bz2`) -> extracted in 2h 36m (`100,950/s`).
- **Divide-and-Conquer `MDB_APPEND` Speed:** **350,000 – 400,000+ entries/sec** sustained even past 35+ GB on 17 GB RAM (zero random page faults, 100% B+tree page fill).
- **Final Full-Wikidata Footprint:** **92 GB** for **882,572,934 beliefs + 60,622,378 labels** (~104 bytes/triple fully indexed across 3 B+trees + provenance + Label DB).
- **Cold-Start Reopen (`open-kb`):** **~1 millisecond** (instant `mmap`, zero parsing).
- **O(1) `status` Count (`mdb_stat`):** **< 1 ms**, zero heap allocation.
- **Indexed `ASK` Latency:** **16–295 µs** in Lisp, **~14 ms** over HTTP JSON.

---

## 4. Reasoning & Truth Semantics

1. **Taxonomy Separation:** Use `subclass-of` (`:transitive t :lazy t`) for categories and `is-a` for concrete individuals so rules only fire on actual entities.
2. **Semi-Naive Forward Chaining:** Each compiled rule generates `K` native `delta-fns` so incremental `TELL`s join new facts against the full indexed store without rescanning old derivations.
3. **Hybrid Lazy Backward Chaining:** `:lazy t` transitive relations (`subclass-of`, `located-in`) are never materialized eagerly; `ASK` and `EXPLAIN` traverse them on demand via cycle-safe BFS.
4. **Non-Monotonic Truth Maintenance (JTMS):** Retracting a fact (`FORGET`) or asserting an `:unless` exception cascades automatically. Suppressing a derived loser in `RESOLVE` prevents re-derivation while preserving historical temporal justifications.
5. **Temporal Facts (`[from, to)`):** Half-open intervals allow historical facts (`pluto is-a planet :from 1930 :to 2006`) and present facts (`pluto is-a dwarf-planet :from 2006`) to coexist without conflict.
6. **Source Trust & Contradictions (`:flag` default):** Every source carries a `0..100` trust score (weakest-link propagation for derived facts). Conflicts are flagged in `(conflicts)` and resolvable manually (`:keep`) or automatically (`:by :trust`).

---

## 5. Complete Interface Reference

### A. Terminal Shell (`bash sot [path/to/db.lmdb/]`)
| Command | Description |
| :--- | :--- |
| `q <English question>` / `? <question>` | Smart query: translates English -> checks local LMDB (<1ms) -> auto-falls back online. |
| `online <claim>` / `verify <claim>` | Forces live stateless verification against `trusted_sources.txt` (bare command checks LLM runner status). |
| `verify <S P O> apply` | Verifies online and writes the resulting truth/temporal update into LMDB. |
| `ask <S P O> [at <year>]` | Direct local LMDB query with smart label resolution & lazy backward chaining. |
| `explain <S P O> [at <year>]` | Full provenance proof tree, trust score, and temporal bounds. |
| `find <name>` | Lists canonical Q-IDs matching a label with auto-hydrated types. |
| `inspect <entity-or-rule>` | Shows facts (auto-hydrated `Q<N>` & `P<N>`) or rule definition. |
| `tell <S P O> [source S] [from Y] [to Y]` | Asserts a fact (auto-disambiguates unambiguous labels; refuses ambiguous ones with top-8 candidates). |
| `assign <S P O>` | Overwrites a single-valued property with TMS cascade. |
| `forget <S P O>` | Retracts a fact and cascades via TMS. |
| `rule [name] if ... then ... [unless ...]` | Registers and natively compiles a production rule. |
| `except <cond> from <rule>` | Attaches an exception to an existing default rule. |
| `forbid <A> and <B>` | Registers a contradiction constraint. |
| `learn <concept>` | Induces and compiles a classification rule from shared `has-feature` examples. |
| `trust [source] [0..100]` | Lists all trust scores or gets/sets one source's score. |
| `conflicts` / `resolve <id> keep <S P O>` / `resolve <id> by trust` | Inspect and resolve flagged contradictions. |
| `status` / `rules` / `relations` / `constraints` | Instant O(1) knowledge-base overview. |
| `save <file>` / `load <file>` | Portable flat-file `.lisp` snapshot export/import. |
| `(<lisp-form>)` | Evaluates raw Common Lisp directly (terminal only — disabled over HTTP). |

### B. Read-Only HTTP API & Web Chat UI
Start the server:
```bash
python3 scripts/sot-web-server.py --host 0.0.0.0 --port 8090
```
- `GET /` — Serves `web/index.html` research chat console.
- `GET /api/status` — Returns JSON `{ok, llm_online, status}`.
- `GET /api/conflicts` — Returns open conflicts.
- `POST /api/query` — Body `{"mode": "smart"|"ask"|"online"|"find"|"inspect"|"explain", "input": "..."}`. Returns `{ok, mode, input, output, elapsed_ms}`. Raw Lisp `(...)`, write verbs, and `apply` return `403 Forbidden`.

### C. MCP `stdio` Server (for Claude Desktop, Cursor, Antigravity, etc.)
Command: `python3 scripts/sot-mcp-server.py data/wikidata-full.lmdb/`  
Exposes 9 tools: `sot_find`, `sot_ask`, `sot_explain`, `sot_inspect`, `sot_tell`, `sot_forget`, `sot_conflicts`, `sot_status`, `sot_verify`.

---

## 6. Moving to Another Machine (Deployment Checklist)

The entire system is self-contained inside `Source-Of-Truth/`. To migrate it to a dedicated Linux server:

1. **Install only 2 system packages on the new machine:**
   ```bash
   sudo apt install -y sbcl liblmdb0 python3 curl
   ```
2. **Copy the project directory** (the essential parts are `source-of-truth.asd`, `src/`, `scripts/`, `web/`, `runner/`, `trusted_sources.txt`, `sot`, and `data/wikidata-full.lmdb/`).
   - *Tip:* Use `rsync -a --sparse` or copy `data/wikidata-full.lmdb/data.mdb` only while no writer is open (`lock.mdb` is recreated automatically).
   - *Optional cleanup before copying:* Delete `data/wikidata-10m.*` and `data/wikidata.lmdb/` if you only need `data/wikidata-full.lmdb/`.
3. **Run immediately on the new machine:**
   ```bash
   # Terminal shell:
   bash sot

   # Or Web Chat UI & REST API:
   python3 scripts/sot-web-server.py --host 0.0.0.0 --port 8090
   ```

---

## 7. Ideas for V3 (Future Roadmap)

- **Authenticated Admin Mode for HTTP API:** Optional Bearer token / password unlocking `tell`, `assign`, `forget`, `verify ... apply`, `resolve`, and controlled rule registration from the Web UI.
- **Rich Web UI Panels:** Dedicated tabs for **Conflicts Resolution**, **Provenance Proof-Tree Visualizer**, **Trusted Sources Editor**, and **Temporal Time-Slider** (`:at <year>`).
- **Scheduled Staleness Refresh:** Background worker that periodically re-verifies flagged or time-sensitive entities against `trusted_sources.txt` and logs temporal transitions.
- **Multi-Machine Sharding (Trillion-Scale):** Swap `src/store.lisp` behind a distributed ordered KV backend (e.g. FoundationDB / TiKV) using the exact same 24-byte `SPO`/`POS`/`OSP` binary keys.
