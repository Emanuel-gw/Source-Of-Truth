# Source of Truth — Architecture & Design Document

> **Status:** v1.0 (Design Agreed — Ready for Implementation)  
> **Target Runtime:** ANSI Common Lisp (SBCL), zero external dependencies (ASDF only, built into SBCL)

---

## 1. Vision & Design Principles

Build a **modular, self-maintaining, auditable Source of Truth** for AI systems and humans:

1. **Human & LLM-First Verb API:** Clean, natural verbs (`TELL`, `ASSIGN`, `FORGET`, `ASK`, `EXPLAIN`, `INSPECT`, `REGISTER`, `EXCEPT`, `FORBID`, `LEARN`, `CONFLICTS`, `RESOLVE`, `SAVE`, `LOAD-KB`) hide all low-level machinery.
2. **Dual Syntax:** Every verb accepts **both** natural strings (primary for humans and LLMs, e.g. `"robin is-a bird"`) and Lisp S-expressions (e.g. `'(robin is-a bird)`).
3. **Modularity & Readability:** Cleanly separated into small, single-responsibility Common Lisp modules loaded via a minimal `.asd` system, heavily commented so someone learning Lisp can read and understand every layer.
4. **Self-Maintaining & Reboot-Safe:**
   - Automatically keeps derived facts in sync via forward chaining and Truth Maintenance.
   - Compiles rules to native SBCL machine code at runtime (`compile`).
   - Persists its entire state (facts, provenance, rules, exceptions, constraints, relations) to disk — with optional **auto-save on every mutation** and a helper to compile/load fast FASL binaries — so nothing is lost across reboots.
5. **Flag-First Contradiction Handling:** Contradictions are **flagged by default** (`:flag`), recorded in `(conflicts)`, and resolved explicitly via `(resolve ...)`, rather than silently failing or discarding evidence.

---

## 2. Public Verb API

### A. Knowledge & State (Writing)
| Verb | Purpose | Examples |
| :--- | :--- | :--- |
| **`TELL`** | Assert a fact or relationship (additive; records `:source`) | `(tell "robin is-a bird" :source :user)`<br>`(tell '(robin is-a bird))` |
| **`ASSIGN`** | Set or overwrite a single-valued property on an entity | `(assign 'robin :status 'healthy)`<br>`(assign "robin status healthy")` |
| **`FORGET`** | Retract a fact and cascade-retract dependent derivations | `(forget "robin is-a bird")` |

### B. Querying & Provenance (Reading)
| Verb | Purpose | Examples |
| :--- | :--- | :--- |
| **`ASK`** | Query truth (`T`/`NIL`) or matching bindings (`?vars`) | `(ask "robin is-a animal")`<br>`(ask "?x can fly")` |
| **`EXPLAIN`** | Print the full proof tree & source provenance of a belief | `(explain "robin is-a animal")` |
| **`INSPECT`** | Summarize all beliefs, properties, and conflicts for an entity or rule | `(inspect 'robin)` / `(inspect 'birds-fly)` |

### C. Rules, Exceptions & Constraints (Reasoning)
| Verb | Purpose | Examples |
| :--- | :--- | :--- |
| **`REGISTER`** | Define a rule (with optional `unless`), relation property (`:unique`, `:transitive`), or concept | `(register :rule 'taxonomy "if ?x is-a ?y and ?y is-a ?z then ?x is-a ?z")`<br>`(register :relation 'birthplace :unique t)` |
| **`EXCEPT`** | Attach an exception condition to an existing default rule | `(except "if ?x is-a ostrich" :from 'birds-fly)` |
| **`FORBID`** | Define a contradiction constraint | `(forbid "(?x can ?a) and (?x cannot ?a)")` |
| **`LEARN`** | Induce, compile, and persist a new rule from existing examples | `(learn :concept 'bird)` |

### D. Conflicts & Persistence (Operations)
| Verb | Purpose | Examples |
| :--- | :--- | :--- |
| **`CONFLICTS`** | List all currently flagged contradictions with their proofs | `(conflicts)` |
| **`RESOLVE`** | Resolve a flagged conflict by keeping one fact and forgetting the other | `(resolve 1 :keep '(robin cannot fly))` |
| **`SAVE` / `LOAD-KB`** | Persist or restore the full knowledge base to/from disk (plus `*auto-save*` mode) | `(save "data/kb.lisp")`<br>`(load-kb "data/kb.lisp")` |

---

## 3. Core Mechanisms

### 3.1 Provenance (Beliefs & Justifications)
Every triple in working memory maps to a `belief` struct holding a list of `justification` structs:
- **Told:** `(:kind :told :source :user :timestamp ...)`
- **Assigned:** `(:kind :assigned :source :sensor :timestamp ...)`
- **Derived:** `(:kind :derived :rule birds-fly :premises ((tweety is-a bird)) :assumptions ((tweety is-a penguin)) :timestamp ...)`

A fact can have multiple independent justifications. `EXPLAIN` recursively walks them to show a complete, human-readable proof tree.

### 3.2 Truth Maintenance System (JTMS-lite)
- **Forward propagation:** `TELL`, `ASSIGN`, `REGISTER`, `EXCEPT`, and `LEARN` automatically run inference to fixed point.
- **Cascading retraction:** When `FORGET` (or an `ASSIGN` overwrite) removes a fact `F`:
  1. Remove all derived justifications that depend on `F` in `:premises`.
  2. Any derived belief left with **zero valid justifications** is automatically retracted, cascading recursively.
  3. Beliefs with another independent justification survive.
- **Assumption invalidation (`unless` / `EXCEPT`):**
  - Derived beliefs created by a rule with `unless` record the negated patterns as `:assumptions`.
  - Whenever a newly asserted fact matches one of those `:assumptions` (e.g., `(tweety is-a penguin)`), that justification is invalidated and TMS cascades the retraction of `(tweety can fly)` automatically.

### 3.3 Contradiction Detection (`:flag` by Default)
Contradictions are checked automatically after every mutation via:
1. **`FORBID` constraints** (e.g., `(?x can ?a)` and `(?x cannot ?a)`).
2. **`:unique` relations** (e.g., `birthplace` cannot hold two different values for the same subject).

Default policy (`*conflict-policy* = :flag`):
- Both conflicting beliefs remain visible, a `conflict` record (with ID, constraint, and both facts) is added to `*conflicts*`, and a clear warning is printed.
- `(conflicts)` displays all open conflicts; `(resolve id :keep fact)` forgets the losing fact (cascading via TMS) and clears the conflict.
- Callers can still opt into `:reject` if they want strict rejection on a specific `TELL`.

### 3.4 Self-Maintenance & Reboot Survival
1. **Readable Disk Snapshots (`SAVE` / `LOAD-KB`):** Saves all base beliefs (with provenance), registered relations, rules (including `unless` and `EXCEPT` clauses), `FORBID` constraints, and open conflicts as clean, inspectable S-expressions in a local file.
2. **Auto-Save Mode:** Setting `(enable-auto-save "data/kb.lisp")` automatically checkpoints to disk after every state-changing verb so a reboot never loses learned rules or facts.
3. **Self-Compilation:**
   - Every rule (authored or learned via `LEARN`) is compiled to native SBCL machine code at runtime via `compile`.
   - Loading via ASDF (`(asdf:load-system :source-of-truth)`) automatically compiles all `.lisp` modules to native `.fasl` files.
   - On `LOAD-KB`, persisted rules are recompiled into native functions and base beliefs are restored cleanly.

---

## 4. Modular Project Layout (Minimal ASDF System)

```text
Source-Of-Truth/
├── DESIGN.md                  ; This architecture document
├── source-of-truth.asd        ; Minimal zero-dependency ASDF system definition
├── symbolic-ai.lisp           ; Original single-file PoC (kept for reference)
└── src/
    ├── package.lisp           ; Package definition & exported public verbs
    ├── types.lisp             ; Structs: belief, justification, rule, constraint, conflict
    ├── matcher.lisp           ; ?var pattern matching, joins, and instantiation
    ├── parser.lisp            ; Dual syntax parser (natural strings + Lisp forms)
    ├── tms.lisp               ; Belief store, provenance, JTMS cascading & unless-invalidation
    ├── rules.lisp             ; Rule compilation, forward chaining, EXCEPT, and LEARN
    ├── contradictions.lisp    ; FORBID constraints, :unique checks, :flag policy, RESOLVE
    ├── persistence.lisp       ; SAVE, LOAD-KB, and auto-save checkpointing
    ├── api.lisp               ; Public verbs: TELL, ASSIGN, FORGET, ASK, EXPLAIN, INSPECT, ...
    └── demo.lisp              ; Interactive walkthrough & automated test suite
```

Each file has a clear header comment explaining **what it does, why it exists, and which Common Lisp concepts it uses**, so you can read them in order from `package.lisp` to `demo.lisp`.

---

## 5. Implementation Plan

1. Scaffold `source-of-truth.asd` and `src/package.lisp` + `src/types.lisp`.
2. Build `src/matcher.lisp` and `src/parser.lisp` (dual string + Lisp syntax).
3. Build `src/tms.lisp` (provenance + cascading retraction + `unless` invalidation).
4. Build `src/rules.lisp` (native rule compilation, `EXCEPT`, forward chaining, `LEARN`).
5. Build `src/contradictions.lisp` (`FORBID`, `:unique`, `:flag` default, `CONFLICTS`, `RESOLVE`).
6. Build `src/persistence.lisp` (`SAVE`, `LOAD-KB`, auto-save reboot survival).
7. Build `src/api.lisp` (the clean verb surface) and `src/demo.lisp` (full walkthrough + tests).
8. Compile and verify everything end-to-end in SBCL with zero warnings.
