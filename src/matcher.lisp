;;;; ==========================================================================
;;;; src/matcher.lisp
;;;;
;;;; Indexed pattern matching, ?variable unification, and semi-naive delta
;;;; joins (Phase 2).
;;;;
;;;; Key upgrade from v1.0:
;;;;   Instead of scanning every fact in working memory for every pattern,
;;;;   MATCH-PATTERNS-INDEXED substitutes any already-bound ?variables and
;;;;   queries STORE-QUERY-TRIPLES (SPO/POS/OSP indexes) in O(log N + K).
;;;; ==========================================================================

(in-package #:source-of-truth)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defun variable-p (x)
    "Return T if X is a pattern variable (a symbol whose name starts with '?')."
    (and (symbolp x)
         (not (keywordp x))
         (plusp (length (symbol-name x)))
         (char= (char (symbol-name x) 0) #\?)))

  (defun collect-variables (form)
    "Return a deduplicated list of all ?variables appearing anywhere in FORM."
    (let ((vars '()))
      (labels ((walk (x)
                 (cond
                   ((variable-p x) (pushnew x vars))
                   ((consp x)
                    (walk (car x))
                    (walk (cdr x))))))
        (walk form))
      (nreverse vars))))

(defun lookup-binding (var bindings)
  "Look up VAR in the alist BINDINGS. Returns (values value found-p)."
  (let ((pair (assoc var bindings)))
    (if pair
        (values (cdr pair) t)
        (values nil nil))))

(defun match-atom (pattern-elem fact-elem bindings)
  "Match one element of a pattern against a concrete fact element.
Returns (values updated-bindings matched-p)."
  (cond
    ((variable-p pattern-elem)
     (multiple-value-bind (bound-val bound-p)
         (lookup-binding pattern-elem bindings)
       (if bound-p
           (if (literal-atom-equal-p bound-val fact-elem)
               (values bindings t)
               (values nil nil))
           (values (acons pattern-elem fact-elem bindings) t))))
    ((literal-atom-equal-p pattern-elem fact-elem)
     (values bindings t))
    (t
     (values nil nil))))

(defun match-triple (pattern fact &optional (bindings '()))
  "Match a 3-element PATTERN against a concrete FACT given BINDINGS.
Returns (values new-bindings matched-p)."
  (let ((current bindings))
    (loop for p in pattern
          for f in fact
          do (multiple-value-bind (next matched-p)
                 (match-atom p f current)
               (unless matched-p
                 (return-from match-triple (values nil nil)))
               (setf current next)))
    (values current t)))

(defun pattern-slot-for-index (elem bindings)
  "Resolve ELEM under BINDINGS for an indexed store lookup: returns the
concrete value if bound/constant, or :ANY if it is still an unbound ?variable."
  (if (variable-p elem)
      (multiple-value-bind (val found-p)
          (lookup-binding elem bindings)
        (if found-p val :any))
      elem))

(defun match-patterns-indexed (patterns &optional (bindings-list (list '()))
                                                  (store (ensure-store)))
  "Join PATTERNS against STORE using O(1) / O(log N + K) SPO/POS/OSP + Literal
indexes inside a single read-only LMDB transaction (no N+1 txns!)."
  (if (or (null patterns) (null bindings-list))
      bindings-list
      (with-store-txn (store :read-only t)
        (with-lit-txn (store :read-only t)
          (let ((first-pat (first patterns))
                (next-bindings '()))
            (dolist (bindings bindings-list)
              (let* ((qs (pattern-slot-for-index (first first-pat) bindings))
                     (qp (pattern-slot-for-index (second first-pat) bindings))
                     (qo (pattern-slot-for-index (third first-pat) bindings))
                     (candidates (store-query-triples qs qp qo store)))
                (dolist (fact candidates)
                  (when (belief-exists-p fact)
                    (multiple-value-bind (new-bindings matched-p)
                        (match-triple first-pat fact bindings)
                      (when matched-p
                        (push new-bindings next-bindings)))))))
            (match-patterns-indexed (rest patterns) (nreverse next-bindings) store))))))

(defun match-patterns-with-delta (patterns delta-pos delta-triples
                                  &optional (store (ensure-store)))
  "Semi-naive incremental join: match pattern at DELTA-POS against DELTA-TRIPLES
only, then join all remaining patterns against the full indexed STORE.
Guarantees every returned derivation uses at least one newly added fact."
  (let* ((delta-pat (nth delta-pos patterns))
         (other-pats (loop for p in patterns
                           for idx from 0
                           unless (= idx delta-pos) collect p))
         (seed-bindings '()))
    (dolist (fact delta-triples)
      (multiple-value-bind (b matched-p)
          (match-triple delta-pat fact '())
        (when matched-p
          (push b seed-bindings))))
    (if (null seed-bindings)
        nil
        (match-patterns-indexed other-pats (nreverse seed-bindings) store))))

(defun match-patterns (patterns &optional (facts-list nil) (bindings-list (list '())))
  "Backwards-compatible entry point. When FACTS-LIST is NIL, uses indexed
MATCH-PATTERNS-INDEXED against *STORE*."
  (if (null facts-list)
      (match-patterns-indexed patterns bindings-list)
      (if (null patterns)
          bindings-list
          (let ((first-pat (first patterns))
                (next-bindings '()))
            (dolist (bindings bindings-list)
              (dolist (fact facts-list)
                (multiple-value-bind (new-bindings matched-p)
                    (match-triple first-pat fact bindings)
                  (when matched-p
                    (push new-bindings next-bindings)))))
            (match-patterns (rest patterns) facts-list (nreverse next-bindings))))))

(defun instantiate (template bindings)
  "Substitute ?variables in TEMPLATE using BINDINGS."
  (cond
    ((variable-p template)
     (multiple-value-bind (val found-p)
         (lookup-binding template bindings)
       (if found-p
           val
           (error "Unbound variable ~S in template with bindings ~S"
                  template bindings))))
    ((consp template)
     (cons (instantiate (car template) bindings)
           (instantiate (cdr template) bindings)))
    (t template)))

(defun ground-triple-p (triple)
  "Return T if TRIPLE is a 3-element list containing no ?variables."
  (and (listp triple)
       (= (length triple) 3)
       (notany #'variable-p triple)))
