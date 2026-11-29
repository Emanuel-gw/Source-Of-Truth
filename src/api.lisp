;;;; ==========================================================================
;;;; src/api.lisp
;;;;
;;;; The human & LLM-friendly verb interface (Phase 2 + Phase 3):
;;;;   Storage:     OPEN-KB, CLOSE-KB, WITH-BATCH
;;;;   Knowledge:   TELL, ASSIGN, FORGET
;;;;   Query:       ASK, EXPLAIN, INSPECT, FIND-ENTITY
;;;;   Reasoning:   REGISTER, EXCEPT, FORBID, LEARN
;;;;   Operations:  CONFLICTS, RESOLVE, SAVE, LOAD-KB,
;;;;                ENABLE-AUTO-SAVE, DISABLE-AUTO-SAVE, RESET-KB
;;;; ==========================================================================

(in-package #:source-of-truth)

;;; --------------------------------------------------------------------------
;;; Internal Helper: Synchronize After Mutation
;;; --------------------------------------------------------------------------

(defun sync-kb (&key (delta nil) (full-scan nil) (only-rules nil)
                     (warn t) (trace nil))
  "Re-run Semi-Naive inference, check contradictions, and persist metadata.
Returns (values newly-derived newly-flagged-conflicts)."
  (multiple-value-bind (derived _iters)
      (run-inference :delta delta :full-scan full-scan
                     :only-rules only-rules :trace trace)
    (declare (ignore _iters))
    (let ((new-conflicts (check-contradictions :warn warn
                                               :delta (unless full-scan
                                                        (append delta derived)))))
      (maybe-auto-save)
      (values derived new-conflicts))))

(defun auto-name (prefix)
  "Generate a clean unique symbol in SOURCE-OF-TRUTH starting with PREFIX
that does not collide with any persisted rule or constraint across restarts."
  (loop for sym = (intern (symbol-name (gensym prefix)) *sot-package*)
        while (or (gethash sym *rules*) (gethash sym *constraints*))
        finally (return sym)))

;;; --------------------------------------------------------------------------
;;; Storage & Batch Verbs: OPEN-KB, CLOSE-KB, WITH-BATCH
;;; --------------------------------------------------------------------------

(defun open-kb (dir &key (map-size (* 256 1024 1024 1024))
                         (lit-map-size (* 128 1024 1024 1024))
                         (literals-dir nil)
                         (create-literals nil)
                         (read-only nil)
                         (nosync nil))
  "Open (or create) an LMDB-backed Source of Truth at directory DIR.
When :READ-ONLY T, opens both LMDB environments with MDB_RDONLY (zero writes).
Automatically attaches the companion literal LMDB (<stem>-literals.lmdb/) if
present, or creates it when :CREATE-LITERALS T / :LITERALS-DIR is supplied."
  (let ((new-store (open-lmdb-store dir :map-size map-size
                                        :lit-map-size lit-map-size
                                        :literals-dir literals-dir
                                        :create-literals create-literals
                                        :read-only read-only
                                        :nosync nosync)))
    (when (lmdb-store-p *store*)
      (close-lmdb-store *store*))
    (setf *store* new-store
          *conflicts* '()
          *next-conflict-id* 1)
    (clrhash *rules*)
    (clrhash *relations*)
    (clrhash *constraints*)
    (clrhash *suppressed*)
    (clrhash *assumptions-by-triple*)
    (clrhash *derived-by-premise*)
    (clrhash *derived-by-rule*)
    (load-meta-from-lmdb *store*)
    ;; Only run global contradiction scan on small KBs (< 100k beliefs) so
    ;; opening billion-scale Wikidata stays O(1) (~1 ms) and never OOMs.
    (when (< (store-belief-count *store*) 100000)
      (check-contradictions :warn nil))
    *store*))

(defun close-kb ()
  "Close the active LMDB-backed store and switch back to an in-memory store."
  (when (lmdb-store-p *store*)
    (unless (lmdb-store-read-only-p *store*)
      (sync-meta-to-lmdb *store*))
    (close-lmdb-store *store*))
  (setf *store* (make-memory-store))
  (clear-all-state)
  t)

(defmacro with-batch (&body body)
  "Execute multiple TELL/REGISTER calls inside ONE atomic LMDB transaction,
running a single semi-naive inference + contradiction pass at the end.
Makes bulk ingestion (e.g., thousands of Wikidata facts) orders of magnitude
faster."
  `(let ((*in-batch-p* t)
         (*batch-delta* '()))
     (with-store-txn ((ensure-store) :read-only nil)
       (progn ,@body)
       (when *batch-delta*
         (run-inference :delta (remove-duplicates (nreverse *batch-delta*) :test #'equal)))
       (check-contradictions :warn t)
       (sync-meta-to-lmdb))
     (when *auto-save-path*
       (save-kb-to-file *auto-save-path*))
     t))

;;; --------------------------------------------------------------------------
;;; A. Knowledge & State Verbs: TELL, ASSIGN, FORGET, TRUST
;;; --------------------------------------------------------------------------

(defun disambiguate-tell-term (term)
  "Smart TELL disambiguation for one entity slot:
  - If TERM exists directly as an entity, keep TERM.
  - Else if TERM matches exactly 1 canonical entity via (?id LABEL TERM),
    automatically resolve to that canonical ID (e.g. PARIS -> PARIS/Q90).
  - Else if TERM matches 2+ canonical entities, signal a clear disambiguation
    error listing the candidates so the caller picks the right one.
  - Else (brand-new entity), keep TERM as-is."
  (if (or (numberp term) (keywordp term) (stringp term))
      term
      (let* ((label-pred (normalize-atom "LABEL"))
             (direct-p (store-any-triple-with-s-p term))
             (by-label (unless direct-p
                         (remove-duplicates
                          (mapcar #'first (store-query-triples :any label-pred term))
                          :test #'equal))))
        (cond
          (direct-p term)
          ((= (length by-label) 1) (first by-label))
          ((> (length by-label) 1)
           (let* ((*package* *sot-package*)
                  (shown (subseq by-label 0 (min (length by-label) 8)))
                  (extra (- (length by-label) (length shown)))
                  (is-a (normalize-atom "IS-A"))
                  (formatted
                    (mapcar (lambda (id)
                              (let ((ts (mapcar #'third (store-query-triples id is-a :any))))
                                (if ts
                                    (format nil "~A [~A]" id (entity-display-name (first ts)))
                                    (format nil "~A" id))))
                            shown)))
             (error "Ambiguous entity ~A — matches ~D IDs. Top candidates: ~{~A~^, ~}~@[ (+~D more)~]. Use a specific Q-ID (e.g. ~A) or pass :DISAMBIGUATE NIL."
                    term (length by-label) formatted (when (plusp extra) extra) (first shown))))
          (t term)))))

(defun disambiguate-tell-triple (triple)
  "Apply smart disambiguation to the subject and object of TRIPLE (except when
the predicate is LABEL, which intentionally defines a new label)."
  (let ((s (first triple))
        (p (second triple))
        (o (third triple)))
    (if (eq p (normalize-atom "LABEL"))
        triple
        (list (disambiguate-tell-term s)
              p
              (disambiguate-tell-term o)))))

(defun tell (fact &key (source :user) (from nil) (to nil)
                       (disambiguate t)
                       (on-conflict *conflict-policy*)
                       (trace nil))
  "Assert FACT (string or triple) into the Source of Truth with provenance
and optional temporal validity [:FROM start :TO end).
Automatically disambiguates unambiguous human labels (e.g. PARIS -> PARIS/Q90)
and flags ambiguous ones unless :DISAMBIGUATE NIL is passed."
  (let* ((raw-triple (parse-triple fact))
         (triple (if (and disambiguate (not *in-batch-p*))
                     (disambiguate-tell-triple raw-triple)
                     raw-triple)))
    (unless (ground-triple-p triple)
      (error "TELL requires a concrete fact without ?variables, got: ~S" triple))
    (remhash triple *suppressed*)
    (multiple-value-bind (newly-believed-p _invalidated added-p new-just)
        (assert-base-belief triple :kind :told :source source
                            :valid-from from :valid-to to)
      (declare (ignore _invalidated))
      (if *in-batch-p*
          (progn
            (when (and newly-believed-p (null to))
              (push triple *batch-delta*))
            (values triple nil nil))
          (multiple-value-bind (derived new-conflicts)
              (sync-kb :delta (when (and newly-believed-p (null to)) (list triple))
                       :warn (eq on-conflict :flag)
                       :trace trace)
            (if (and (eq on-conflict :reject) new-conflicts)
                (progn
                  (when added-p
                    (remove-justification triple new-just))
                  (run-inference :only-rules (list-unless-rules) :full-scan t)
                  (check-contradictions :warn nil)
                  (maybe-auto-save)
                  (let ((*package* *sot-package*))
                    (format t "~&[REJECTED] ~S caused ~D conflict~:P.~%"
                            triple (length new-conflicts)))
                  (values nil nil new-conflicts))
                (values triple derived new-conflicts)))))))

(defun trust (source &optional score)
  "Get or set the trust score (0..100) for SOURCE (e.g. :WIKIDATA, :USER, :LLM).
Examples:
  (trust :wikidata)       ; => 85
  (trust :llm 25)         ; => 25"
  (let ((src (if (keywordp source)
                 source
                 (intern (string-upcase (princ-to-string source)) :keyword))))
    (if (null score)
        (source-trust-score src)
        (progn
          (set-source-trust src score)
          (maybe-auto-save)
          score))))

(defun assign (&rest args)
  "Set or overwrite a single-valued property on an entity (cascading old
derivations cleanly via Truth Maintenance)."
  (let (triple source)
    (cond
      ((stringp (first args))
       (setf triple (parse-triple (first args))
             source (getf (rest args) :source :user)))
      ((>= (length args) 3)
       (let* ((entity (normalize-atom (first args)))
              (raw-prop (second args))
              (prop (if (keywordp raw-prop)
                        (intern (symbol-name raw-prop) *sot-package*)
                        (normalize-atom raw-prop)))
              (val (normalize-atom (third args))))
         (setf triple (list entity prop val)
               source (getf (nthcdr 3 args) :source :user))))
      (t
       (error "ASSIGN expects (assign \"entity prop val\" ...) or (assign entity prop val ...).")))
    (unless *in-batch-p*
      (setf triple (disambiguate-tell-triple triple)))
    (let* ((subj (first triple))
           (pred (second triple))
           (old-triples (remove triple (store-query-triples subj pred :any) :test #'equal))
           (retracted '()))
      (with-store-txn ((ensure-store) :read-only nil)
        (dolist (old old-triples)
          (setf retracted (append retracted (retract-belief old))))
        (assert-base-belief triple :kind :assigned :source source))
      (if *in-batch-p*
          (progn
            (push triple *batch-delta*)
            (values triple retracted nil))
          (multiple-value-bind (derived _conflicts)
              (sync-kb :delta (list triple) :warn t)
            (declare (ignore _conflicts))
            (values triple retracted derived))))))

(defun forget (fact &key (trace nil))
  "Retract FACT and cascade-retract all derived beliefs that depended only
on it. Re-checks :UNLESS rules in case forgetting an exception restores a default."
  (let* ((triple (parse-triple fact))
         (retracted (retract-belief triple)))
    (unless *in-batch-p*
      (let ((unless-rules (list-unless-rules)))
        (if unless-rules
            (sync-kb :only-rules unless-rules :full-scan t :warn nil :trace trace)
            (progn
              (check-contradictions :warn nil)
              (maybe-auto-save)))))
    retracted))

;;; --------------------------------------------------------------------------
;;; B. Query, Provenance & Disambiguation Verbs
;;; --------------------------------------------------------------------------

(defparameter *wikidata-pid-to-custom-predicate*
  '(("P31"   . "IS-A")
    ("P279"  . "SUBCLASS-OF")
    ("P171"  . "SUBCLASS-OF")
    ("P131"  . "LOCATED-IN")
    ("P17"   . "COUNTRY")
    ("P36"   . "CAPITAL")
    ("P30"   . "CONTINENT")
    ("P397"  . "ORBITS")
    ("P27"   . "CITIZEN-OF")
    ("P106"  . "OCCUPATION")
    ("P19"   . "BIRTHPLACE")
    ("P50"   . "AUTHOR")
    ("P361"  . "PART-OF")
    ("P527"  . "HAS-PART")
    ("P1086" . "ATOMIC-NUMBER")
    ("P246"  . "ELEMENT-SYMBOL"))
  "Reverse map from Wikidata P<N> codes to the 15 custom predicate symbols used by the bulk loader.")

(defun wikidata-pid-symbol-p (atom)
  "Return T if ATOM is a bare Wikidata property symbol P<digits>."
  (and (symbolp atom)
       (not (keywordp atom))
       (let ((name (symbol-name atom)))
         (and (>= (length name) 2)
              (char= (char name 0) #\P)
              (every #'digit-char-p (subseq name 1))))))

(defun qid-numeric-order-p (a b)
  "Sort comparator placing canonical Q<N>/P<N> entities in numeric QID order
(Q2 before Q753 before Q103898973) rather than lexicographic string order."
  (let ((sa (if (symbolp a) (symbol-name a) (prin1-to-string a)))
        (sb (if (symbolp b) (symbol-name b) (prin1-to-string b))))
    (let ((qa (and (wikidata-id-symbol-p a) (parse-integer sa :start 1)))
          (qb (and (wikidata-id-symbol-p b) (parse-integer sb :start 1))))
      (cond
        ((and qa qb) (< qa qb))
        (qa t)
        (qb nil)
        (t (string< sa sb))))))

(defun hyphenate-label-atom (term)
  "If TERM is a symbol whose name contains whitespace (e.g. |ALBERT EINSTEIN|),
return the hyphenated slug symbol ALBERT-EINSTEIN; otherwise return TERM."
  (if (and (symbolp term) (not (keywordp term)) (find #\Space (symbol-name term)))
      (let* ((raw (symbol-name term))
             (out (with-output-to-string (s)
                    (let ((prev-dash t))
                      (loop for ch across raw do
                        (cond
                          ((or (alphanumericp ch) (char= ch #\-))
                           (write-char ch s)
                           (setf prev-dash (char= ch #\-)))
                          ((not prev-dash)
                           (write-char #\- s)
                           (setf prev-dash t))))))))
        (let ((trimmed (string-trim '(#\-) out)))
          (if (plusp (length trimmed))
              (intern trimmed *sot-package*)
              term)))
      term))

(defun resolve-entity-candidates (term)
  "Resolve a human term like PARIS or MERCURY to its canonical entity ID(s).
Bare Wikidata IDs (Q<N>/P<N>) that exist directly in the store resolve strictly
to themselves so Q2 (Earth) is never polluted by unrelated entities labeled \"Q2\".
Returns a non-empty list of candidate atoms."
  (if (or (variable-p term) (numberp term) (stringp term))
      (list term)
      (let* ((direct-p (or (store-any-triple-with-s-p term)
                           (store-any-triple-with-o-p term))))
        ;; Bare canonical QID/PID that exists directly: never mix with label matches!
        (when (and direct-p (wikidata-id-symbol-p term))
          (return-from resolve-entity-candidates (list term)))
        (let* ((label-pred (normalize-atom "LABEL"))
               (slug-term (hyphenate-label-atom term))
               (by-label (or (mapcar #'first (store-query-triples :any label-pred term))
                             (when (not (eq slug-term term))
                               (mapcar #'first (store-query-triples :any label-pred slug-term)))))
               (cands (remove-duplicates
                       (if direct-p (cons term by-label) by-label)
                       :test #'equal)))
          (if cands cands (list term))))))

(defun resolve-predicate-candidates (pred)
  "Resolve a predicate slot to canonical predicate ID(s):
  - Custom P<N> codes (e.g. P36) map to their custom symbol (CAPITAL) + P36.
  - Human property names (e.g. MASS, DENSITY) resolve via Label DB to P<N> IDs
    while retaining the raw symbol for custom/user predicates."
  (cond
    ((variable-p pred) (list pred))
    ((not (symbolp pred)) (list pred))
    (t
     (let* ((pname (symbol-name pred))
            (mapped (cdr (assoc pname *wikidata-pid-to-custom-predicate* :test #'string-equal))))
       (cond
         (mapped
          (list (intern mapped *sot-package*) pred))
         ((wikidata-pid-symbol-p pred)
          (list pred))
         (t
          (let* ((label-pred (normalize-atom "LABEL"))
                 (slug-pred (hyphenate-label-atom pred))
                 (lbl-hits (or (store-query-triples :any label-pred pred)
                               (when (not (eq slug-pred pred))
                                 (store-query-triples :any label-pred slug-pred))))
                 (pids (remove-if-not #'wikidata-pid-symbol-p
                                      (mapcar #'first lbl-hits))))
            (if pids
                (remove-duplicates (cons pred (sort (copy-list pids) #'qid-numeric-order-p))
                                   :test #'equal)
                (list pred)))))))))

(defun expand-pattern-by-labels (pattern)
  "Expand a pattern's subject, predicate, and object slots using label resolution.
Always retains the raw object atom alongside any label-resolved entity IDs so
literal lookups like (ask ?x element-symbol Cu) still match even when \"CU\"
is also an entity label."
  (let* ((s-cands (resolve-entity-candidates (first pattern)))
         (p-cands (resolve-predicate-candidates (second pattern)))
         (raw-o (third pattern))
         (o-resolved (resolve-entity-candidates raw-o))
         (o-cands (if (or (variable-p raw-o) (member raw-o o-resolved :test #'equal))
                      o-resolved
                      (cons raw-o o-resolved)))
         (out '()))
    (dolist (s s-cands)
      (dolist (p p-cands)
        (dolist (o o-cands)
          (push (list s p o) out))))
    (nreverse out)))

(defun ask-patterns-smart (patterns &optional (bindings-list (list '()))
                                              (store (ensure-store)))
  "Evaluate ASK patterns with automatic human label resolution, context-aware
disambiguation, SPO/POS/OSP + Literal indexing, and lazy backward chaining.
Runs inside a single read-only Dual-LMDB transaction and avoids Cartesian-product
blowups on double-ambiguous labels."
  (if (or (null patterns) (null bindings-list))
      bindings-list
      (with-store-txn (store :read-only t)
        (with-lit-txn (store :read-only t)
          (let* ((pat0 (first patterns))
                 (s-cands (resolve-entity-candidates (first pat0)))
                 (p-cands (resolve-predicate-candidates (second pat0)))
                 (raw-o (third pat0))
                 (o-resolved (resolve-entity-candidates raw-o))
                 (o-cands (if (or (variable-p raw-o) (member raw-o o-resolved :test #'equal))
                              o-resolved
                              (cons raw-o o-resolved)))
                 (seen (make-hash-table :test #'equal))
                 (next-bindings '()))
            (flet ((emit-binding (nb)
                     (unless (gethash nb seen)
                       (setf (gethash nb seen) t)
                       (push nb next-bindings))))
              (if (and (> (length s-cands) 20) (> (length o-cands) 20)
                       (not (variable-p raw-o)))
                  ;; Hash-join O(|S| + |O|) instead of O(|S| * |O|) Cartesian product!
                  (let ((o-set (make-hash-table :test #'equal)))
                    (dolist (oc o-cands) (setf (gethash oc o-set) t))
                    (dolist (bindings bindings-list)
                      (dolist (s s-cands)
                        (dolist (p p-cands)
                          (let ((open-pat (list s p (normalize-atom "?__O__"))))
                            (dolist (fact (backward-match-pattern open-pat bindings store))
                              (when (or (gethash (third fact) o-set)
                                        (some (lambda (oc) (literal-atom-equal-p (third fact) oc))
                                              o-cands))
                                (multiple-value-bind (new-bindings matched-p)
                                    (match-triple (list s p (third fact)) fact bindings)
                                  (when matched-p
                                    (emit-binding new-bindings))))))))))
                  ;; Standard expansion
                  (let ((cand-pats (expand-pattern-by-labels pat0)))
                    (dolist (bindings bindings-list)
                      (dolist (pat cand-pats)
                        (dolist (fact (backward-match-pattern pat bindings store))
                          (multiple-value-bind (new-bindings matched-p)
                              (match-triple pat fact bindings)
                            (when matched-p
                              (emit-binding new-bindings)))))))))
            (ask-patterns-smart (rest patterns) (nreverse next-bindings) store))))))

(defun ask (query-input &key (at nil))
  "Query the Source of Truth using plain names, canonical IDs, or Lisp forms.
Pass :AT <year/timestamp> to query historical temporal facts.
Automatically resolves human labels and disambiguates by context."
  (let* ((*query-time* at)
         (patterns (parse-pattern-list query-input))
         (vars (collect-variables patterns)))
    (cond
      ((null vars)
       (not (null (ask-patterns-smart patterns))))
      ((= (length vars) 1)
       (let* ((v (first vars))
              (matches (ask-patterns-smart patterns)))
         (sort (remove-duplicates
                (mapcar (lambda (b) (cdr (assoc v b))) matches)
                :test #'equal)
               #'string< :key #'prin1-to-string)))
      (t
       (ask-patterns-smart patterns)))))

(defun explain (fact &key (at nil) (stream t))
  "Print the full provenance and derivation proof tree for FACT (showing
trust scores and temporal validity). Pass :AT <year/timestamp> for historical proofs."
  (let* ((*query-time* at)
         (triple (parse-triple fact))
         (cands (expand-pattern-by-labels triple))
         (explained nil))
    (dolist (cand cands)
      (cond
        ((belief-exists-p cand)
         (format-explanation cand :stream stream)
         (setf explained (or explained (get-belief cand))))
        ((format-lazy-explanation cand :stream stream)
         (setf explained t))))
    (unless explained
      (format-explanation triple :stream stream))
    explained))

(defun find-entity (label-or-name &key (stream nil))
  "Phase 2 Entity Disambiguation: find all canonical entities matching
LABEL-OR-NAME (via (?id label <name>) or direct entity existence).
Normalizes spaces to hyphens (so \"Albert Einstein\" matches ALBERT-EINSTEIN),
resolves bare Q<N>/P<N> directly without label pollution, and sorts matches
in canonical numeric QID order.
Returns a list of (entity-id :types (...) :description ...)."
  (let* ((*package* *sot-package*)
         (norm (normalize-atom label-or-name))
         (slug-norm (hyphenate-label-atom norm))
         (label-pred (normalize-atom "LABEL"))
         (is-a-pred (normalize-atom "IS-A"))
         (desc-pred (normalize-atom "DESCRIPTION"))
         (direct (when (or (store-any-triple-with-s-p norm)
                           (store-any-triple-with-o-p norm))
                   (list norm)))
         (by-label (unless (and direct (wikidata-id-symbol-p norm))
                     (or (mapcar #'first (store-query-triples :any label-pred norm))
                         (when (not (eq slug-norm norm))
                           (mapcar #'first (store-query-triples :any label-pred slug-norm))))))
         (ids (sort (remove-duplicates (append direct by-label) :test #'equal)
                    #'qid-numeric-order-p))
         (entries
           (mapcar (lambda (id)
                     (let ((types (mapcar #'third (store-query-triples id is-a-pred :any)))
                           (descs (or (let ((d (store-get-description id)))
                                        (when d (list d)))
                                      (mapcar #'third (store-query-triples id desc-pred :any)))))
                       (list id :types types :description (first descs))))
                   ids)))
    (when stream
      (if (null entries)
          (format stream "~&No entities found matching ~S.~%" label-or-name)
          (progn
            (hydrate-wikidata-labels
             (loop for e in entries
                   append (cons (first e) (getf (rest e) :types))))
            (dolist (e entries)
              (let ((types (getf (rest e) :types)))
                (format stream "~&  ~A~@[  types=(~{~A~^, ~})~]~@[  desc=~S~]~%"
                        (entity-display-name (first e))
                        (when types (mapcar #'entity-display-name types))
                        (getf (rest e) :description)))))))
    entries))

(defun inspect-single-entity (norm stream)
  "Print summary for one canonical entity NORM (omitting huge incoming-edge
scans on billion-scale LMDB hub entities to prevent OOM)."
  (let* ((store (ensure-store))
         (as-subject (sort (copy-list (store-query-triples norm :any :any store))
                           #'string< :key #'prin1-to-string))
         (as-object  (unless (and (lmdb-store-p store)
                                  (>= (store-belief-count store) 100000))
                       (sort (copy-list (store-query-triples :any :any norm store))
                             #'string< :key #'prin1-to-string)))
         (desc (store-get-description norm store))
         (related-conflicts
           (remove-if-not
            (lambda (c)
              (some (lambda (f) (or (equal (first f) norm) (equal (third f) norm)))
                    (conflict-facts c)))
            *conflicts*)))
    (format stream "~&Entity ~A~%" norm)
    (when desc
      (format stream "  Description: ~A~%" desc))
    (format stream "  Facts (~D):~%" (length as-subject))
    (dolist (f as-subject)
      (format stream "    ~S~%" f))
    (when as-object
      (format stream "  Referenced by (~D):~%" (length as-object))
      (dolist (f as-object)
        (format stream "    ~S~%" f)))
    (when related-conflicts
      (format stream "  Open conflicts (~D):~%" (length related-conflicts))
      (dolist (c related-conflicts)
        (format stream "    #~D ~S~%" (conflict-id c) (conflict-facts c))))
    as-subject))

(defun smart-ask (english-question &key (stream t))
  "V3 3-Way Intent Router + Neuro-Symbolic Query Engine:
  Routes ENGLISH-QUESTION first via scripts/translate-query.py:
    1. :EXPLAIN ('What is a silicon dangling bond?') -> Local Verified Passage
       Store (<1 ms, offline) -> Multi-Source Consensus on cleaned topic.
    2. :VERIFY  ('Is Pluto a planet?') -> Local Triple Graph (+ :AT temporal &
       open conflict check) -> Local Passages -> Stateless Multi-Source Consensus.
    3. :FACT    ('Where was Einstein born?') -> Local 943M-fact Triple Graph
       -> Local Passages -> Stateless Multi-Source Consensus."
  (let ((script (resolve-llm-script "translate-query.py")))
    (unless script
      (when stream
        (format stream "~&[Offline] SoT-LLM not found (set SOT_LLM_DIR or clone sibling ../SoT-LLM).~%"))
      (return-from smart-ask (values nil :offline)))
  (let* ((output (uiop:run-program
                  (list "python3" script english-question)
                  :output :string
                  :ignore-error-status nil))
         (plist (with-standard-io-syntax
                  (let ((*read-eval* nil)
                        (*package* *sot-package*))
                    (read-from-string output))))
         (intent (or (getf plist :intent) :fact))
         (main-subj (or (getf plist :main-subject) (getf plist :topic)))
         (topic  (or (getf plist :topic) english-question))
         (s      (getf plist :subject))
         (p      (getf plist :predicate))
         (o      (getf plist :object))
         (at     (getf plist :at)))
    (case intent
      (:explain
       (when stream
         (format stream "~&[Router] Intent=EXPLAIN (subject: ~S, topic: ~S)~%" main-subj topic))
       (let ((local-passages (lookup topic :required main-subj :limit 2 :stream nil)))
         (if local-passages
             (progn
               (when stream
                 (format stream "~&[Local Verified Passage] Found locally (<1 ms, offline):~%")
                 (dolist (pass local-passages)
                   (format-passage pass :stream stream)))
               (values local-passages :local-passage))
             (progn
               (when stream
                 (format stream "~&[Router] Not in local passages -> multi-source online synthesis for ~S...~%" topic))
               (let ((online-q (if (or (search " " english-question)
                                       (find #\? english-question))
                                   english-question
                                   (format nil "What is ~A?" topic))))
                 (values (verify online-q :apply nil :stream stream) :online))))))
      (otherwise
       (if (or (null p) (string-equal p "UNKNOWN"))
           (let ((local-passages (lookup topic :limit 2 :stream nil)))
             (when stream
               (format stream "~&[Router] Intent=~A (outside local predicates)~%" intent))
             (if local-passages
                 (progn
                   (when stream
                     (format stream "~&[Local Verified Passage] Found locally (<1 ms, offline):~%")
                     (dolist (pass local-passages)
                       (format-passage pass :stream stream)))
                   (values local-passages :local-passage))
                 (progn
                   (when stream
                     (format stream "~&[Router] Checking multi-source online...~%"))
                   (values (verify english-question :apply nil :stream stream) :online))))
           (let* ((triple-str (format nil "~A ~A ~A" s p o))
                  (local-res (ask triple-str :at at)))
             (when stream
               (format stream "~&[Router] Intent=~A -> (~A ~A ~A)~@[ :at ~D~]~%"
                       intent s p o at))
             (if local-res
                 (progn
                   (when stream
                     (format stream "~&[Local Source of Truth] Verified locally:~%")
                     (cond
                       ((eq local-res t)
                        (format stream "  TRUE~@[ (at ~D)~]~%" at))
                       ((listp local-res)
                        (let ((shown (subseq local-res 0 (min (length local-res) 15))))
                          (hydrate-wikidata-labels shown)
                          (dolist (item shown)
                            (format stream "  - ~A~%" (entity-display-name item))))
                        (when (> (length local-res) 15)
                          (format stream "  ... (+~D more)~%" (- (length local-res) 15)))))
                     (when (and (eq intent :verify) *conflicts*)
                       (format stream "  [Note] ~D open conflict~:P currently flagged in KB (run 'conflicts' to inspect).~%"
                               (length *conflicts*))))
                   (values local-res :local))
                 (let ((local-passages (lookup topic :limit 2 :stream nil)))
                   (if local-passages
                       (progn
                         (when stream
                           (format stream "~&[Local Verified Passage] Found locally (<1 ms, offline):~%")
                           (dolist (pass local-passages)
                             (format-passage pass :stream stream)))
                         (values local-passages :local-passage))
                       (progn
                         (when stream
                           (format stream "~&[Router] Not found in local DB -> verifying online via multi-source consensus...~%"))
                         (values (verify english-question :apply nil :stream stream) :online))))))))))))

(defun define (topic &key (save nil) (stream t))
  "VERB + EVERYTHING ELSE concept/passage lookup:
  1. Checks the Local Verified Passage Store first (< 1 ms, offline).
  2. If not found locally, queries Multi-Source Consensus online.
  3. When :SAVE T and a verified source backs the result, stores the verified
     passage locally in LMDB so future lookups are instant and offline."
  (let ((local (lookup topic :limit 2 :stream nil)))
    (if local
        (progn
          (when stream
            (format stream "~&[Local Verified Passage] (~D match~:[es~;~]):~%"
                    (length local) (= (length local) 1))
            (dolist (p local)
              (format-passage p :stream stream)))
          (values local :local))
        (let* ((query (if (or (search "what " (string-downcase topic))
                              (search "who " (string-downcase topic))
                              (search "how " (string-downcase topic))
                              (search "why " (string-downcase topic)))
                          topic
                          (format nil "What is ~A?" topic)))
               (res (verify query :apply nil :stream stream)))
          (when (and save (getf res :verified-backed)
                     (plusp (length (or (getf res :summary) ""))))
            (note topic (getf res :summary)
                  :title topic
                  :source (getf res :source-domain)
                  :url (getf res :source-url)
                  :trust (getf res :trust-score 0)
                  :verified t
                  :consensus (getf res :consensus)
                  :confidence (getf res :confidence 0))
            (when stream
              (format stream "  [Saved] Cached verified passage ~S locally in LMDB.~%" topic)))
          (when (and save (not (getf res :verified-backed)) stream)
            (format stream "  [Skipped Save] No verified source backed this answer; refusing to cache unverified passage.~%"))
          (values res :online)))))

(defun verify (claim &key (apply nil) (stream t))
  "Invoke the stateless, zero-memory Local Research Agent (scripts/verify-claim.py)
to verify CLAIM strictly against domains listed in trusted_sources.txt.
Returns the verdict plist. When :APPLY T and CLAIM is a 3-word triple, updates
the Source of Truth automatically using the trusted domain's score and temporal
bounds."
  (let ((script (resolve-llm-script "verify-claim.py")))
    (unless script
      (when stream
        (format stream "~&[Offline] SoT-LLM not found (set SOT_LLM_DIR or clone sibling ../SoT-LLM).~%"))
      (return-from verify nil))
  (let* ((claim-str (if (stringp claim)
                        claim
                        (format nil "~{~A~^ ~}" claim)))
         ;; Expand bare Q<N> IDs to their human labels for Wikipedia/news search,
         ;; while keeping CLAIM-STR intact for exact LMDB application!
         (search-str
           (format nil "~{~A~^ ~}"
                   (mapcar (lambda (tok)
                             (let ((sym (normalize-atom tok)))
                               (if (wikidata-id-symbol-p sym)
                                   (let ((lbls (store-query-labels sym :any)))
                                     (if lbls (princ-to-string (third (first lbls))) tok))
                                   tok)))
                           (tokenize-string claim-str))))
         (output (uiop:run-program
                  (list "python3" script "--sexp" search-str)
                  :output :string
                  :ignore-error-status nil))
         (plist (with-standard-io-syntax
                  (let ((*read-eval* nil)
                        (*package* *sot-package*))
                    (read-from-string output))))
         (verdict   (getf plist :verdict))
         (consensus (getf plist :consensus))
         (conf      (getf plist :confidence 0))
         (vbacked   (getf plist :verified-backed))
         (thought   (getf plist :thought))
         (vfrom     (getf plist :valid-from))
         (vto       (getf plist :valid-to))
         (domain    (getf plist :source-domain))
         (url       (getf plist :source-url))
         (score     (getf plist :trust-score 0))
         (quote     (getf plist :evidence-quote))
         (summary   (getf plist :summary))
         (vcount    (getf plist :verified-count 0))
         (ucount    (getf plist :unverified-count 0))
         (acount    (getf plist :agreeing-count 0))
         (tcount    (getf plist :total-sources 0))
         (sources   (getf plist :sources)))
    (when stream
      (format stream "~&=== Stateless Multi-Source Verification: ~S ===~%" claim-str)
      (when (plusp (length (or thought "")))
        (format stream "  Reasoning: ~A~%" thought))
      (format stream "  Verdict:   ~A~@[ [valid ~A..~A)~]~%"
              verdict (or vfrom (when vto "...")) (or vto (when vfrom "present")))
      (when consensus
        (format stream "  Consensus: ~A (confidence=~D%, ~D/~D agreeing | ~D verified, ~D unverified)~%"
                consensus conf acount tcount vcount ucount))
      (format stream "  Primary:   ~A (trust=~D~A)~%"
              domain score
              (cond
                ((eq consensus :llm_synthesis) " [SYNTHESIS]")
                ((eq consensus :llm_only) " [LLM-ONLY / UNVERIFIED]")
                ((or vbacked (>= score 50)) "")
                (t " [UNVERIFIED]")))
      (when (plusp (length url))
        (format stream "  URL:       ~A~%" url))
      (when (plusp (length quote))
        (format stream "  Quote:     ~S~%" quote))
      (when (plusp (length summary))
        (format stream "  Summary:   ~A~%" summary))
      (when sources
        (format stream "  ~A (~D):~%"
                (if (eq consensus :llm_synthesis) "Sources consulted" "Sources checked")
                (length sources))
        (dolist (s sources)
          (format stream "    - [~A] ~A (trust=~D) -> ~A~@[ | ~A~]~%"
                  (if (getf s :verified) "VERIFIED" "UNVERIFIED")
                  (getf s :domain)
                  (getf s :trust 0)
                  (getf s :verdict)
                  (let ((su (getf s :url)))
                    (when (and (stringp su) (plusp (length su))) su))))))
    (when apply
      (let* ((tokens (tokenize-string claim-str)))
        (if (not vbacked)
            (when stream
              (format stream "  [Skipped Apply] No verified source backed this verdict; refusing to auto-write unverified claim.~%"))
            (if (= (length tokens) 3)
                (let ((src-kw (intern (string-upcase domain) :keyword)))
                  (when (plusp score)
                    (trust src-kw score))
                  (case verdict
                    (:true
                     (tell claim-str :source src-kw :from vfrom :to vto)
                     (when stream (format stream "  [Applied] Asserted with source ~S.~%" src-kw)))
                    (:changed
                     (let ((tr (disambiguate-tell-triple (parse-triple claim-str))))
                       (retract-belief tr :only-active t)
                       (tell tr :source src-kw :from vfrom :to vto :disambiguate nil)
                       (when stream
                         (format stream "  [Applied] Closed present belief and recorded historical [~A..~A).~%"
                                 vfrom vto))))
                    (:false
                     (let ((tr (disambiguate-tell-triple (parse-triple claim-str))))
                       (retract-belief tr :only-active t)
                       (when stream (format stream "  [Applied] Retracted refuted active belief.~%"))))))
                ;; Non-triple (complex question / concept): save as Verified Passage!
                (when (and (plusp (length (or summary "")))
                           (member verdict '(:answered :true :changed)))
                  (note claim-str summary
                        :title claim-str
                        :source domain
                        :url url
                        :trust score
                        :verified t
                        :consensus consensus
                        :confidence conf)
                  (when stream
                    (format stream "  [Saved Passage] Stored verified passage locally in LMDB (slug: ~A).~%"
                            (canonical-passage-slug claim-str))))))))
    plist)))

(defun status (&key (stream t))
  "Print a full overview of the Knowledge Base: backend, rules, relations,
FORBID constraints, trust scores, and open conflicts."
  (let ((*package* *sot-package*))
    (format stream "~%=== Source of Truth Status ===~%")
    (if (lmdb-store-p (ensure-store))
        (format stream "Backend:     LMDB 64-bit BIGINT (~A)~%"
                (lmdb-store-path *store*))
        (format stream "Backend:     In-Memory Indexed Store~%"))
    (format stream "Beliefs:     ~:D~%" (store-belief-count))
    (format stream "Labels:      ~:D~%" (store-label-count))
    (let ((lcount (store-literal-count))
          (dcount (store-description-count)))
      (when (plusp lcount)
        (format stream "Literals:    ~:D~%" lcount))
      (when (plusp dcount)
        (format stream "Descriptions:~13T~:D~%" dcount)))
    (format stream "Passages:    ~:D~%" (passage-count))
    (format stream "Conflicts:   ~D (policy: ~S)~%" (length *conflicts*) *conflict-policy*)
    (let ((rules (list-rules)))
      (format stream "~%Rules (~D):~%" (length rules))
      (if (null rules)
          (format stream "  (none)~%")
          (dolist (r rules)
            (format stream "  - ~A: IF ~S THEN ~S~@[ UNLESS ~S~]~%"
                    (rule-name r) (rule-when-patterns r)
                    (rule-then-patterns r) (rule-unless-patterns r)))))
    (let ((rels (list-relations)))
      (format stream "~%Relations (~D):~%" (length rels))
      (if (null rels)
          (format stream "  (none)~%")
          (dolist (r rels)
            (format stream "  - ~A~:[~; :unique~]~:[~; :transitive~]~:[~; :lazy~]~%"
                    (relation-spec-name r)
                    (relation-spec-unique-p r)
                    (relation-spec-transitive-p r)
                    (relation-spec-lazy-p r)))))
    (let ((cons (list-constraints)))
      (format stream "~%Constraints / FORBID (~D):~%" (length cons))
      (if (null cons)
          (format stream "  (none)~%")
          (dolist (c cons)
            (format stream "  - ~A: ~S~%" (constraint-name c) (constraint-patterns c)))))
    (format stream "~%Source Trust Scores:~%")
    (let ((pairs '()))
      (maphash (lambda (k v) (push (cons k v) pairs)) *source-trust*)
      (dolist (p (sort pairs #'> :key #'cdr))
        (format stream "  - ~S = ~D~%" (car p) (cdr p))))
    (terpri stream))
  t)

(defun inspect (name &key (stream t))
  "Summarize everything known about an entity (with automatic label resolution)
or a registered rule."
  (let* ((*package* *sot-package*)
         (norm (normalize-atom name))
         (rule-obj (find-rule norm)))
    (if rule-obj
        (progn
          (format stream "~&Rule ~A~%" (rule-name rule-obj))
          (when (plusp (length (rule-doc rule-obj)))
            (format stream "  Doc:      ~A~%" (rule-doc rule-obj)))
          (format stream "  When:     ~S~%" (rule-when-patterns rule-obj))
          (format stream "  Then:     ~S~%" (rule-then-patterns rule-obj))
          (when (rule-unless-patterns rule-obj)
            (format stream "  Unless:   ~S~%" (rule-unless-patterns rule-obj)))
          (format stream "  Compiled: ~A~%" (compiled-function-p (rule-fn rule-obj)))
          rule-obj)
        (let ((cands (resolve-entity-candidates norm)))
          (mapcan (lambda (id) (inspect-single-entity id stream)) cands)))))

;;; --------------------------------------------------------------------------
;;; C. Rules, Exceptions & Constraints Verbs
;;; --------------------------------------------------------------------------

(defun register (kind &rest args)
  "Register a :RULE or :RELATION into the Source of Truth.

Examples:
  (register :rule 'taxonomy \"if ?x is-a ?y and ?y is-a ?z then ?x is-a ?z\")
  (register :relation 'birthplace :unique t)
  (register :relation 'subclass-of :transitive t :lazy t)"
  (case kind
    (:rule
     (let (name spec doc)
       (cond
         ((and (>= (length args) 2) (symbolp (first args)) (not (keywordp (first args))))
          (setf name (first args)
                spec (second args)
                doc  (getf (nthcdr 2 args) :doc "")))
         ((>= (length args) 1)
          (setf name (auto-name "RULE-")
                spec (first args)
                doc  (getf (rest args) :doc "")))
         (t
          (error "REGISTER :RULE expects a rule specification.")))
       (multiple-value-bind (when-p then-p unless-p)
           (parse-rule-spec spec)
         (let ((r (install-rule name when-p then-p
                                :unless-patterns unless-p
                                :doc doc)))
           (unless *in-batch-p*
             ;; New rule runs once against the full indexed KB, then delta mode.
             (sync-kb :only-rules (list r) :full-scan t :warn t))
           r))))
    (:relation
     (let ((rel-name (first args))
           (unique (getf (rest args) :unique nil))
           (transitive (getf (rest args) :transitive nil))
           (lazy (getf (rest args) :lazy nil)))
       (let ((spec (register-relation-spec rel-name
                                           :unique unique
                                           :transitive transitive
                                           :lazy lazy)))
         (unless *in-batch-p*
           (if (and transitive (not lazy))
               (let ((r (find-rule (intern (format nil "TRANSITIVE-~A"
                                                   (symbol-name (relation-spec-name spec)))
                                           *sot-package*))))
                 (sync-kb :only-rules (when r (list r)) :full-scan t :warn t))
               (progn
                 (check-contradictions :warn t)
                 (maybe-auto-save))))
         spec)))
    (otherwise
     (error "Unknown REGISTER kind ~S (expected :RULE or :RELATION)." kind))))

(defun except (exception-spec &key from)
  "Add an exception condition to an existing default rule FROM."
  (unless from
    (error "EXCEPT requires :FROM <rule-name>."))
  (let* ((patterns (parse-exception-spec exception-spec))
         (rule-obj (add-exception-to-rule from patterns)))
    (unless *in-batch-p*
      (sync-kb :only-rules (list rule-obj) :full-scan t :warn t))
    rule-obj))

(defun forbid (spec &key name)
  "Register a contradiction constraint: facts matching SPEC cannot coexist."
  (let* ((patterns (parse-pattern-list spec))
         (cname (or name (auto-name "FORBID-")))
         (c (register-constraint-spec cname patterns)))
    (unless *in-batch-p*
      (check-contradictions :warn t)
      (maybe-auto-save))
    c))

(defun learn (kind target &key (trace t))
  "Induce, compile, and register a new rule from existing examples."
  (case kind
    (:concept
     (let ((rule-obj (induce-concept-rule target :trace trace)))
       (unless *in-batch-p*
         (sync-kb :only-rules (list rule-obj) :full-scan t :warn t :trace trace))
       rule-obj))
    (otherwise
     (error "Unknown LEARN kind ~S (expected :CONCEPT)." kind))))

;;; --------------------------------------------------------------------------
;;; D. Conflicts & Persistence Verbs
;;; --------------------------------------------------------------------------

(defun conflicts (&key (stream t))
  "Print and return all currently open flagged conflicts with auto-hydrated
human-readable labels and trust scores."
  (let ((*package* *sot-package*))
    (if (null *conflicts*)
        (format stream "~&No open conflicts.~%")
        (progn
          (hydrate-wikidata-labels
           (loop for c in *conflicts*
                 append (collect-triple-atoms (conflict-facts c))))
          (dolist (c *conflicts*)
            (format stream "~&#~D [~A ~A]: ~{~A~^  <-->  ~}~%"
                    (conflict-id c)
                    (conflict-kind c)
                    (conflict-constraint-name c)
                    (mapcar (lambda (f)
                              (format nil "~A [trust=~D]"
                                      (format-triple-human f)
                                      (belief-trust f)))
                            (conflict-facts c)))))))
  *conflicts*)

(defun resolve (conflict-id &key keep by)
  "Resolve conflict CONFLICT-ID either by explicitly choosing :KEEP <fact>,
or automatically by highest source trust via :BY :TRUST."
  (cond
    ((eq by :trust)
     (multiple-value-bind (retracted winner)
         (resolve-conflict-by-trust conflict-id)
       (maybe-auto-save)
       (values retracted winner)))
    (keep
     (let* ((keep-triple (parse-triple keep))
            (retracted (resolve-conflict-by-id conflict-id keep-triple)))
       (maybe-auto-save)
       retracted))
    (t
     (error "RESOLVE requires either :KEEP <fact> or :BY :TRUST."))))

(defun save (filepath)
  "Save the complete knowledge base snapshot to FILEPATH."
  (save-kb-to-file filepath))

(defun load-kb (filepath)
  "Load a knowledge base snapshot from FILEPATH, recompiling all rules."
  (load-kb-from-file filepath))

(defun enable-auto-save (filepath)
  "Enable automatic disk checkpointing to FILEPATH after every mutation."
  (setf *auto-save-path* filepath)
  (save-kb-to-file filepath))

(defun disable-auto-save ()
  "Disable automatic disk checkpointing."
  (setf *auto-save-path* nil)
  t)

(defun reset-kb ()
  "Clear all facts, rules, relations, constraints, and conflicts."
  (clear-all-state))
