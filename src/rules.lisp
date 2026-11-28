;;;; ==========================================================================
;;;; src/rules.lisp
;;;;
;;;; Native SBCL rule compilation, Semi-Naive incremental forward chaining
;;;; (Phase 2), EXCEPT rule modification, and inductive concept learning.
;;;;
;;;; How Semi-Naive Evaluation works:
;;;;   For a rule with K antecedent patterns (P0, P1, ..., P{k-1}), we compile:
;;;;     - FN:        indexed full evaluation against *STORE* (used once when
;;;;                  a new rule is registered, or on FORGET for :UNLESS rules).
;;;;     - DELTA-FNS: K compiled functions, where DELTA-FN[i] matches pattern
;;;;                  Pi ONLY against newly added (delta) triples and joins all
;;;;                  other patterns against the full indexed *STORE*.
;;;;   This guarantees 100% identical fixed-point derivations at a fraction of
;;;;   the cost!
;;;; ==========================================================================

(in-package #:source-of-truth)

;;; --------------------------------------------------------------------------
;;; Rule Registry Helpers
;;; --------------------------------------------------------------------------

(defun find-rule (name)
  "Look up a RULE struct by NAME (normalized to SOURCE-OF-TRUTH package)."
  (gethash (normalize-atom name) *rules*))

(defun remove-rule (name)
  "Remove rule NAME from *RULES* and retract any beliefs derived only by it."
  (let ((norm (normalize-atom name)))
    (when (remhash norm *rules*)
      (invalidate-rule-justifications norm)
      t)))

(defun list-rules ()
  "Return a deterministic, sorted list of all active RULE structs."
  (let ((results '()))
    (maphash (lambda (_name r)
               (declare (ignore _name))
               (push r results))
             *rules*)
    (sort results #'string< :key (lambda (r) (symbol-name (rule-name r))))))

(defun list-unless-rules ()
  "Return all active rules that have :UNLESS exception patterns."
  (remove-if-not #'rule-unless-patterns (list-rules)))

;;; --------------------------------------------------------------------------
;;; Native Rule Compilation (Indexed Full + Semi-Naive Delta Functions)
;;; --------------------------------------------------------------------------

(defun compile-full-rule-fn (when-patterns then-patterns unless-patterns)
  "Compile WHEN/THEN/UNLESS into a native SBCL function using indexed lookups."
  (compile
   nil
   `(lambda ()
      (let ((derivations '()))
        (dolist (bindings (match-patterns-indexed ',when-patterns))
          (let ((assumptions
                  (mapcar (lambda (u) (instantiate u bindings))
                          ',unless-patterns)))
            (unless (some #'belief-exists-p assumptions)
              (let ((premises (mapcar (lambda (w) (instantiate w bindings))
                                      ',when-patterns)))
                (dolist (template ',then-patterns)
                  (push (list (instantiate template bindings) premises assumptions)
                        derivations))))))
        (nreverse derivations)))))

(defun compile-delta-rule-fn (when-patterns then-patterns unless-patterns delta-pos)
  "Compile a native semi-naive function that matches pattern DELTA-POS against
DELTA-TRIPLES and joins all other patterns against the full indexed *STORE*."
  (compile
   nil
   `(lambda (delta-triples)
      (let ((derivations '()))
        (dolist (bindings (match-patterns-with-delta ',when-patterns ,delta-pos delta-triples))
          (let ((assumptions
                  (mapcar (lambda (u) (instantiate u bindings))
                          ',unless-patterns)))
            (unless (some #'belief-exists-p assumptions)
              (let ((premises (mapcar (lambda (w) (instantiate w bindings))
                                      ',when-patterns)))
                (dolist (template ',then-patterns)
                  (push (list (instantiate template bindings) premises assumptions)
                        derivations))))))
        (nreverse derivations)))))

(defun compile-rule-bundle (when-patterns then-patterns unless-patterns)
  "Compile both the full indexed FN and all K semi-naive DELTA-FNS."
  (values (compile-full-rule-fn when-patterns then-patterns unless-patterns)
          (loop for pos below (length when-patterns)
                collect (compile-delta-rule-fn when-patterns then-patterns
                                               unless-patterns pos))))

(defun install-rule (name when-patterns then-patterns
                     &key (unless-patterns nil) (doc ""))
  "Build, compile to native code, and register a RULE in *RULES*."
  (let ((norm-name (normalize-atom name)))
    (multiple-value-bind (fn delta-fns)
        (compile-rule-bundle when-patterns then-patterns unless-patterns)
      (unless (and (compiled-function-p fn)
                   (every #'compiled-function-p delta-fns))
        (error "Failed to compile rule ~S into native code." norm-name))
      (let ((rule-obj (make-rule :name norm-name
                                 :doc doc
                                 :when-patterns when-patterns
                                 :then-patterns then-patterns
                                 :unless-patterns unless-patterns
                                 :fn fn
                                 :delta-fns delta-fns)))
        (setf (gethash norm-name *rules*) rule-obj)
        rule-obj))))

(defun add-exception-to-rule (rule-name extra-unless-patterns)
  "Attach EXTRA-UNLESS-PATTERNS to an existing rule, recompile it, and
invalidate any previously derived beliefs that now violate the exception."
  (let ((rule-obj (find-rule rule-name)))
    (unless rule-obj
      (error "Cannot add exception: no rule named ~S is registered." rule-name))
    (let ((merged (remove-duplicates
                   (append (rule-unless-patterns rule-obj) extra-unless-patterns)
                   :test #'equal)))
      (multiple-value-bind (fn delta-fns)
          (compile-rule-bundle (rule-when-patterns rule-obj)
                               (rule-then-patterns rule-obj)
                               merged)
        (setf (rule-unless-patterns rule-obj) merged
              (rule-fn rule-obj) fn
              (rule-delta-fns rule-obj) delta-fns)
        (invalidate-rule-justifications (rule-name rule-obj))
        rule-obj))))

;;; --------------------------------------------------------------------------
;;; Semi-Naive Forward-Chaining Inference Engine
;;; --------------------------------------------------------------------------

(defun apply-rule-derivations (rule-obj derivations iteration trace)
  "Assert DERIVATIONS produced by RULE-OBJ.
Returns (values newly-believed-triples any-change-p)."
  (let ((newly-believed '())
        (changed nil))
    (dolist (deriv derivations)
      (destructuring-bind (derived-triple premises assumptions) deriv
        (when (and (not (gethash derived-triple *suppressed*))
                   (every #'belief-exists-p premises)
                   (notany #'belief-exists-p assumptions))
          (let ((just (make-justification :kind :derived
                                          :source :inference
                                          :rule (rule-name rule-obj)
                                          :premises premises
                                          :assumptions assumptions)))
            (multiple-value-bind (new-p just-added-p)
                (add-justification derived-triple just)
              (when just-added-p
                (setf changed t))
              (when new-p
                (push derived-triple newly-believed)
                (when trace
                  (format t "~&  [Iter ~D] ~A => ~S~%"
                          iteration (rule-name rule-obj) derived-triple))
                (let ((retracted (invalidate-assumptions-for derived-triple)))
                  (when retracted
                    (setf changed t)
                    (when trace
                      (format t "~&  [TMS] Retracted due to exception: ~S~%"
                              retracted))))))))))
    (values (nreverse newly-believed) changed)))

(defun run-inference (&key (delta nil) (full-scan nil) (only-rules nil)
                           (max-iterations 100) (trace nil))
  "Run Semi-Naive forward-chaining inference until a fixed point is reached.
  - When DELTA is provided (and FULL-SCAN is NIL), starts incrementally from
    DELTA using each rule's compiled DELTA-FNS.
  - When FULL-SCAN is T (or DELTA is NIL), runs an indexed full pass on
    ONLY-RULES (or all active rules), then switches automatically to
    incremental semi-naive passes for subsequent iterations.
Runs inside a single atomic LMDB transaction when backed by LMDB."
  (let ((*package* *sot-package*)
        (store (ensure-store))
        (all-derived '())
        (current-delta (if full-scan nil delta))
        (use-full-first (or full-scan (null delta)))
        (iteration 0))
    (with-store-txn (store :read-only nil)
      (loop
        (incf iteration)
        (when (> iteration max-iterations)
          (when trace
            (format t "~&[Inference] Reached max iterations (~D); stopping.~%"
                    max-iterations))
          (return (values (nreverse all-derived) (1- iteration))))
        (let ((next-delta '())
              (any-change nil)
              (active-rules (if (and (= iteration 1) only-rules)
                                only-rules
                                (list-rules))))
          (if (and (= iteration 1) use-full-first)
              ;; Pass 1 (full indexed pass — e.g. newly registered rule or LOAD-KB)
              (dolist (rule-obj active-rules)
                (let ((derivs (funcall (rule-fn rule-obj))))
                  (multiple-value-bind (new-triples changed)
                      (apply-rule-derivations rule-obj derivs iteration trace)
                    (when changed (setf any-change t))
                    (dolist (tr new-triples)
                      (push tr next-delta)
                      (push tr all-derived)))))
              ;; Incremental semi-naive pass against CURRENT-DELTA
              (when current-delta
                (dolist (rule-obj active-rules)
                  (dolist (dfn (rule-delta-fns rule-obj))
                    (let ((derivs (funcall dfn current-delta)))
                      (multiple-value-bind (new-triples changed)
                          (apply-rule-derivations rule-obj derivs iteration trace)
                        (when changed (setf any-change t))
                        (dolist (tr new-triples)
                          (push tr next-delta)
                          (push tr all-derived))))))))
          (setf current-delta (remove-duplicates (nreverse next-delta) :test #'equal))
          (when (or (not any-change) (null current-delta))
            (return (values (nreverse all-derived) iteration))))))))

;;; --------------------------------------------------------------------------
;;; Inductive Concept Learning (Self-Modification)
;;; --------------------------------------------------------------------------

(defun entity-features (entity)
  "Return all features F where (ENTITY has-feature F) is currently believed."
  (mapcar #'third
          (store-query-triples entity (normalize-atom "HAS-FEATURE") :any)))

(defun induce-concept-rule (category &key (trace t))
  "Inspect all known instances of CATEGORY (?x is-a CATEGORY), find the
common features shared by feature-bearing instances, synthesize a new
classification rule, compile it natively, and register it in *RULES*."
  (let* ((*package* *sot-package*)
         (cat (normalize-atom category))
         (x-var (normalize-atom "?X"))
         (is-a (normalize-atom "IS-A"))
         (has-feat (normalize-atom "HAS-FEATURE"))
         (instances (remove-duplicates
                     (mapcar #'first (store-query-triples :any is-a cat))
                     :test #'equal)))
    (when (null instances)
      (error "Cannot learn concept ~S: no known instances in working memory." cat))
    (let* ((feature-sets (remove-if #'null (mapcar #'entity-features instances)))
           (common (when feature-sets
                     (reduce (lambda (a b) (intersection a b :test #'equal))
                             feature-sets))))
      (when (null common)
        (error "Cannot learn concept ~S: feature-bearing instances share no common features."
               cat))
      (setf common (sort (copy-list common) #'string< :key #'prin1-to-string))
      (let* ((rule-name (intern (format nil "CLASSIFY-AS-~A" (symbol-name cat))
                                *sot-package*))
             (doc (format nil "Learned: entities with features ~{~A~^, ~} are ~A."
                          common cat))
             (when-pats (mapcar (lambda (f) (list x-var has-feat f)) common))
             (then-pats (list (list x-var is-a cat)))
             (rule-obj (install-rule rule-name when-pats then-pats :doc doc)))
        (when trace
          (format t "~&[Learn] Observed ~D instances of ~A: ~S~%"
                  (length instances) cat instances)
          (format t "~&[Learn] Shared features: ~S~%" common)
          (format t "~&[Learn] Compiled & installed rule ~A (compiled = ~A)~%"
                  (rule-name rule-obj) (compiled-function-p (rule-fn rule-obj))))
        rule-obj))))
