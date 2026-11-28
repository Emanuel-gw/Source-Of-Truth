;;;; ==========================================================================
;;;; src/types.lisp
;;;;
;;;; Core data structures and global knowledge-base state (Phase 2 + Phase 3).
;;;; ==========================================================================

(in-package #:source-of-truth)

;;; --------------------------------------------------------------------------
;;; Configuration
;;; --------------------------------------------------------------------------

(defparameter *conflict-policy* :flag
  "How contradictions are handled by default:
  :FLAG   - accept the fact, record the conflict in *CONFLICTS*, and warn.
  :REJECT - refuse the conflicting fact and roll it back.")

(defparameter *auto-save-path* nil
  "When non-NIL (a pathname/string) on an in-memory store, every state
mutation automatically saves a snapshot to this file. (LMDB stores are
automatically ACID-persisted on disk without needing flat-file snapshots.)")

(defparameter *in-batch-p* nil
  "Internal flag: suppresses per-fact inference/auto-save during bulk imports.")

(defparameter *batch-delta* nil
  "Accumulates newly asserted triples during WITH-BATCH for a single
semi-naive inference pass at the end of the batch.")

;;; --------------------------------------------------------------------------
;;; Knowledge Base State
;;; --------------------------------------------------------------------------

(defparameter *store* nil
  "Active triple/belief store backend (either a MEMORY-STORE or LMDB-STORE).
Initialized lazily to a MEMORY-STORE by ENSURE-STORE if NIL.")

(defparameter *rules* (make-hash-table :test #'eq)
  "Active rule registry: maps rule-name symbol -> RULE struct.")

(defparameter *relations* (make-hash-table :test #'eq)
  "Registered relation metadata: maps relation symbol -> RELATION-SPEC struct.")

(defparameter *constraints* (make-hash-table :test #'eq)
  "Contradiction constraints (FORBID): maps constraint-name -> CONSTRAINT struct.")

(defparameter *conflicts* '()
  "List of currently open CONFLICT structs flagged by the contradiction engine.")

(defparameter *suppressed* (make-hash-table :test #'equal)
  "Facts explicitly ruled out by RESOLVE so inference will not re-derive them.
Maps suppressed triple -> the winning triple that overruled it.")

(defparameter *assumptions-by-triple* (make-hash-table :test #'equal)
  "O(1) reverse index for :UNLESS assumptions: maps a negated triple T ->
list of derived triples that depend on (NOT T). Makes assumption invalidation
O(1) instead of scanning the entire belief store on every TELL!")

(defparameter *derived-by-premise* (make-hash-table :test #'equal)
  "O(1) reverse index for :DERIVED premises: maps premise triple P ->
list of derived triples that depend on P. Eliminates O(N) full-DB scans
during CASCADE-RETRACT-QUEUE on billion-scale LMDB stores!")

(defparameter *derived-by-rule* (make-hash-table :test #'eq)
  "O(1) reverse index for :DERIVED rules: maps rule-name symbol ->
list of derived triples produced by that rule. Eliminates O(N) full-DB scans
during INVALIDATE-RULE-JUSTIFICATIONS on billion-scale LMDB stores!")

(defparameter *query-time* nil
  "Dynamic temporal query point (integer year/timestamp, or NIL for present).
Bound automatically by (ASK ... :AT <time>) and (EXPLAIN ... :AT <time>).")

(defun make-default-trust-table ()
  "Create a hash table populated with sensible default source trust scores (0..100)."
  (let ((ht (make-hash-table :test #'equal)))
    (dolist (pair '((:axiom . 100)
                    (:ontology . 100)
                    (:user . 90)
                    (:wikipedia . 85)
                    (:wikidata . 85)
                    (:observation . 80)
                    (:sensor . 80)
                    (:inference . 75)
                    (:llm . 30)
                    (:llm-guess . 30)))
      (setf (gethash (car pair) ht) (cdr pair)))
    ht))

(defparameter *source-trust* (make-default-trust-table)
  "Maps source tags (e.g. :WIKIDATA, :USER, :LLM) -> numeric trust score (0..100).")

(defparameter *next-conflict-id* 1
  "Monotonically increasing integer ID assigned to newly flagged conflicts.")

;;; --------------------------------------------------------------------------
;;; Core Structs
;;; --------------------------------------------------------------------------

(defstruct justification
  "Records *why* and *when* a belief is held (provenance + JTMS + temporal bounds).
  VALID-FROM - integer year/timestamp when belief became true (NIL = always)
  VALID-TO   - exclusive end year/timestamp (NIL = still true in present)"
  (kind        :told :type keyword)
  (source      :user)
  (rule        nil   :type symbol)
  (premises    nil   :type list)
  (assumptions nil   :type list)
  (timestamp   (get-universal-time) :type integer)
  (valid-from  nil   :type (or null integer))
  (valid-to    nil   :type (or null integer)))

(defstruct belief
  "A fact triple stored in the belief store together with its justifications."
  (triple         nil :type list)
  (justifications nil :type list))

(defstruct rule
  "A compiled forward-chaining production rule with optional :UNLESS exceptions.
  DELTA-FNS - list of compiled functions (one per WHEN pattern position) for
              semi-naive incremental evaluation against newly added facts."
  (name            nil :type symbol)
  (doc             ""  :type string)
  (when-patterns   nil :type list)
  (then-patterns   nil :type list)
  (unless-patterns nil :type list)
  (fn              nil :type (or null function))
  (delta-fns       nil :type list))

(defstruct relation-spec
  "Metadata declared via (REGISTER :RELATION ...).
  UNIQUE-P     - if T, a subject may have at most one object for this predicate
  TRANSITIVE-P - if T, relation is transitive
  LAZY-P       - if T (with TRANSITIVE-P), resolve transitivity on demand via
                 backward chaining instead of eagerly materializing all pairs"
  (name         nil :type symbol)
  (unique-p     nil :type boolean)
  (transitive-p nil :type boolean)
  (lazy-p       nil :type boolean))

(defstruct constraint
  "A contradiction rule declared via FORBID."
  (name     nil :type symbol)
  (patterns nil :type list))

(defstruct conflict
  "An active contradiction detected by the contradiction engine."
  (id              0   :type integer)
  (kind            :forbid :type keyword)
  (constraint-name nil :type symbol)
  (facts           nil :type list)
  (timestamp       (get-universal-time) :type integer))
