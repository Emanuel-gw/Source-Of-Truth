;;;; ==========================================================================
;;;; src/contradictions.lisp
;;;;
;;;; Indexed contradiction detection (FORBID constraints & :UNIQUE relations),
;;;; conflict flagging (:FLAG default), and explicit resolution.
;;;; ==========================================================================

(in-package #:source-of-truth)

;;; --------------------------------------------------------------------------
;;; Relations & Constraints Registration
;;; --------------------------------------------------------------------------

(defun register-relation-spec (name &key (unique nil) (transitive nil) (lazy nil))
  "Register metadata for relation NAME.
  :UNIQUE T     - a subject may have at most one object for this predicate.
  :TRANSITIVE T - relation is transitive.
  :LAZY T       - with :TRANSITIVE T, resolve transitivity on demand via
                  backward chaining instead of eagerly materializing edges."
  (let* ((norm (normalize-atom name))
         (spec (make-relation-spec :name norm
                                   :unique-p (not (null unique))
                                   :transitive-p (not (null transitive))
                                   :lazy-p (not (null lazy)))))
    (setf (gethash norm *relations*) spec)
    (when (and transitive (not lazy))
      (let ((rule-name (intern (format nil "TRANSITIVE-~A" (symbol-name norm))
                               *sot-package*))
            (x (normalize-atom "?X"))
            (y (normalize-atom "?Y"))
            (z (normalize-atom "?Z")))
        (install-rule rule-name
                      (list (list x norm y) (list y norm z))
                      (list (list x norm z))
                      :doc (format nil "Auto-generated transitivity rule for ~A." norm))))
    spec))

(defun register-constraint-spec (name patterns)
  "Register a FORBID constraint: PATTERNS must not all hold simultaneously."
  (let* ((norm (normalize-atom name))
         (c (make-constraint :name norm :patterns patterns)))
    (setf (gethash norm *constraints*) c)
    c))

(defun list-relations ()
  "Return a sorted list of all registered RELATION-SPEC structs."
  (let ((res '()))
    (maphash (lambda (_k v) (declare (ignore _k)) (push v res)) *relations*)
    (sort res #'string< :key (lambda (r) (symbol-name (relation-spec-name r))))))

(defun list-constraints ()
  "Return a sorted list of all registered CONSTRAINT structs."
  (let ((res '()))
    (maphash (lambda (_k v) (declare (ignore _k)) (push v res)) *constraints*)
    (sort res #'string< :key (lambda (c) (symbol-name (constraint-name c))))))

;;; --------------------------------------------------------------------------
;;; Indexed Conflict Detection & Pruning
;;; --------------------------------------------------------------------------

(defun canonical-fact-set (facts)
  "Deduplicate and deterministically sort a list of triples."
  (sort (remove-duplicates (copy-list facts) :test #'equal)
        #'string< :key #'prin1-to-string))

(defun conflict-already-flagged-p (kind constraint-name fact-set)
  "Return T if an identical conflict is already present in *CONFLICTS*."
  (some (lambda (c)
          (and (eq (conflict-kind c) kind)
               (eq (conflict-constraint-name c) constraint-name)
               (equal (conflict-facts c) fact-set)))
        *conflicts*))

(defun record-conflict (kind constraint-name facts &key (warn t))
  "Create and store a new CONFLICT if not already flagged."
  (let ((fset (canonical-fact-set facts)))
    (unless (conflict-already-flagged-p kind constraint-name fset)
      (let ((c (make-conflict :id *next-conflict-id*
                              :kind kind
                              :constraint-name constraint-name
                              :facts fset)))
        (incf *next-conflict-id*)
        (setf *conflicts* (append *conflicts* (list c)))
        (when warn
          (let ((*package* *sot-package*))
            (hydrate-wikidata-labels (collect-triple-atoms fset))
            (format t "~&[CONFLICT #~D] (~A ~A): ~{~A~^  <-->  ~}~%"
                    (conflict-id c) kind constraint-name
                    (mapcar #'format-triple-human fset))))
        c))))

(defun prune-resolved-conflicts ()
  "Remove any conflict from *CONFLICTS* whose facts are no longer all believed
or whose :UNIQUE / :FORBID rule is no longer active."
  (setf *conflicts*
        (remove-if-not
         (lambda (c)
           (and (every #'belief-exists-p (conflict-facts c))
                (case (conflict-kind c)
                  (:unique
                   (let ((spec (gethash (conflict-constraint-name c) *relations*)))
                     (and spec (relation-spec-unique-p spec))))
                  (:forbid
                   (not (null (gethash (conflict-constraint-name c) *constraints*))))
                  (otherwise t))))
         *conflicts*)))

(defun check-contradictions (&key (warn t) (delta nil))
  "Scan *STORE* against all FORBID constraints and :UNIQUE relations using
SPO/POS/OSP indexes. When DELTA is non-NIL, checks :UNIQUE relations
incrementally on touched (subject, pred) pairs in O(log N) (covering both
spo64 and lit-spo without O(N) full-DB scans!)."
  (prune-resolved-conflicts)
  (let ((newly-flagged '())
        (store (ensure-store)))
    ;; 1. Check all FORBID constraints via indexed matcher (active beliefs only!)
    (dolist (c (list-constraints))
      (dolist (bindings (match-patterns-indexed (constraint-patterns c)))
        (let ((inst-facts (mapcar (lambda (p) (instantiate p bindings))
                                  (constraint-patterns c))))
          (when (and (> (length (remove-duplicates inst-facts :test #'equal)) 1)
                     (every #'belief-exists-p inst-facts))
            (let ((new-c (record-conflict :forbid (constraint-name c)
                                          inst-facts :warn warn)))
              (when new-c
                (push new-c newly-flagged)))))))
    ;; 2. Check :UNIQUE relations (incremental on DELTA, or bounded scan on small KBs)
    (if delta
        (let ((checked (make-hash-table :test #'equal)))
          (dolist (tr delta)
            (let* ((subj (first tr))
                   (pred (second tr))
                   (spec (gethash pred *relations*))
                   (pair (cons subj pred)))
              (when (and spec (relation-spec-unique-p spec)
                         (not (gethash pair checked)))
                (setf (gethash pair checked) t)
                (let ((active (remove-if-not #'belief-exists-p
                                             (store-query-triples subj pred :any store))))
                  (when (> (length active) 1)
                    (let ((new-c (record-conflict :unique pred active :warn warn)))
                      (when new-c
                        (push new-c newly-flagged)))))))))
        ;; Full scan only when store is small (< 100k beliefs) to avoid OOM on Wikidata
        (unless (and (lmdb-store-p store) (>= (store-belief-count store) 100000))
          (dolist (spec (list-relations))
            (when (relation-spec-unique-p spec)
              (let ((pred (relation-spec-name spec))
                    (by-subj (make-hash-table :test #'equal)))
                (dolist (triple (store-query-triples :any pred :any store))
                  (when (belief-exists-p triple)
                    (push triple (gethash (first triple) by-subj))))
                (maphash (lambda (_subj triples)
                           (declare (ignore _subj))
                           (when (> (length triples) 1)
                             (let ((new-c (record-conflict :unique pred
                                                           triples :warn warn)))
                               (when new-c
                                 (push new-c newly-flagged)))))
                         by-subj))))))
    (nreverse newly-flagged)))

(defun find-conflict (id)
  "Look up an open conflict by its integer ID."
  (find id *conflicts* :key #'conflict-id))

(defun resolve-conflict-by-id (id keep-triple)
  "Resolve conflict ID by keeping KEEP-TRIPLE and forgetting all other
conflicting facts (suppressing derived losers so inference won't re-derive them)."
  (let ((c (find-conflict id)))
    (unless c
      (error "No open conflict with ID ~D." id))
    (unless (member keep-triple (conflict-facts c) :test #'equal)
      (error "~S is not part of conflict #~D (~S)."
             keep-triple id (conflict-facts c)))
    (let ((retracted '()))
      (dolist (f (conflict-facts c))
        (unless (equal f keep-triple)
          (let ((b (get-belief f)))
            (when (and b (some (lambda (j) (eq (justification-kind j) :derived))
                               (belief-justifications b)))
              (setf (gethash f *suppressed*) keep-triple)))
          (setf retracted (append retracted (retract-belief f :only-active t)))))
      (run-inference :only-rules (list-unless-rules) :full-scan t)
      (check-contradictions :warn nil)
      retracted)))

(defun resolve-conflict-by-trust (id)
  "Automatically resolve conflict ID by keeping the fact with the highest
source trust score and forgetting the lower-trust loser(s)."
  (let ((c (find-conflict id)))
    (unless c
      (error "No open conflict with ID ~D." id))
    (let* ((ranked (sort (copy-list (conflict-facts c)) #'> :key #'belief-trust))
           (winner (first ranked)))
      (values (resolve-conflict-by-id id winner) winner))))
