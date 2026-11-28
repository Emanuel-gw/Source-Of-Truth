;;;; ==========================================================================
;;;; src/tms.lisp
;;;;
;;;; Provenance-aware Belief Store & Justification-based Truth Maintenance
;;;; System (JTMS-lite), backed by the pluggable indexed STORE protocol
;;;; (MEMORY-STORE or LMDB-STORE).
;;;; ==========================================================================

(in-package #:source-of-truth)

;;; --------------------------------------------------------------------------
;;; Temporal Validity & Source Trust Scoring
;;; --------------------------------------------------------------------------

(defun justification-valid-at-p (just &optional (at *query-time*))
  "Return T if JUST is valid at time AT (half-open interval [valid-from, valid-to)).
When AT is NIL (present time), a justification is valid iff VALID-TO is NIL."
  (let ((vf (justification-valid-from just))
        (vt (justification-valid-to just)))
    (if (null at)
        (null vt)
        (and (or (null vf) (<= vf at))
             (or (null vt) (< at vt))))))

(defun source-trust-score (source)
  "Return the numeric trust score (0..100) for SOURCE (default 50)."
  (gethash source *source-trust* 50))

(defun set-source-trust (source score)
  "Set the trust score (0..100) for SOURCE."
  (unless (and (integerp score) (<= 0 score 100))
    (error "Trust score must be an integer between 0 and 100, got: ~S" score))
  (setf (gethash source *source-trust*) score))

(defun justification-trust (just &optional (visited nil))
  "Compute trust score of JUST: for base facts, its source's trust; for
derived facts, the minimum trust of its premises (weakest-link principle)."
  (if (eq (justification-kind just) :derived)
      (let ((prems (justification-premises just)))
        (if (null prems)
            (source-trust-score :inference)
            (reduce #'min
                    (mapcar (lambda (p) (belief-trust p visited)) prems))))
      (source-trust-score (justification-source just))))

(defun belief-trust (triple &optional (visited nil))
  "Return the highest trust score among active justifications of TRIPLE."
  (if (member triple visited :test #'equal)
      50
      (let ((b (get-belief triple)))
        (if (null b)
            0
            (let ((active (remove-if-not #'justification-valid-at-p
                                         (belief-justifications b))))
              (if (null active)
                  0
                  (reduce #'max
                          (mapcar (lambda (j)
                                    (justification-trust j (cons triple visited)))
                                  active))))))))

;;; --------------------------------------------------------------------------
;;; Belief Store Accessors (delegating to *STORE*)
;;; --------------------------------------------------------------------------

(defun get-belief (triple)
  "Return the BELIEF struct for TRIPLE, or NIL if not currently believed."
  (store-get-belief triple (ensure-store)))

(defun belief-exists-p (triple &optional (at *query-time*))
  "Return T if TRIPLE has at least one justification valid at time AT."
  (let ((b (store-get-belief triple (ensure-store))))
    (and b (some (lambda (j) (justification-valid-at-p j at))
                 (belief-justifications b)))))

(defun list-beliefs ()
  "Return a deterministic, sorted list of all BELIEF structs."
  (let ((results '()))
    (store-map-beliefs (lambda (_triple belief-obj)
                         (declare (ignore _triple))
                         (push belief-obj results))
                       (ensure-store))
    (sort results #'string< :key (lambda (b) (prin1-to-string (belief-triple b))))))

(defun list-fact-triples ()
  "Return a deterministic, sorted list of all currently believed triples."
  (mapcar #'belief-triple (list-beliefs)))

;;; --------------------------------------------------------------------------
;;; Justification Management
;;; --------------------------------------------------------------------------

(defun justification-equal-p (j1 j2)
  "Compare two JUSTIFICATION structs structurally (ignoring timestamp)."
  (and (eq (justification-kind j1) (justification-kind j2))
       (equal (justification-source j1) (justification-source j2))
       (eq (justification-rule j1) (justification-rule j2))
       (equal (justification-premises j1) (justification-premises j2))
       (equal (justification-assumptions j1) (justification-assumptions j2))
       (equal (justification-valid-from j1) (justification-valid-from j2))
       (equal (justification-valid-to j1) (justification-valid-to j2))))

(defun index-justification-assumptions (derived-triple just)
  "Register JUST's :UNLESS assumptions in *ASSUMPTIONS-BY-TRIPLE*,
:DERIVED premises in *DERIVED-BY-PREMISE*, and rule in *DERIVED-BY-RULE*
for O(1) lookup on billion-scale LMDB stores."
  (dolist (assump (justification-assumptions just))
    (pushnew derived-triple (gethash assump *assumptions-by-triple*) :test #'equal))
  (when (eq (justification-kind just) :derived)
    (dolist (prem (justification-premises just))
      (pushnew derived-triple (gethash prem *derived-by-premise*) :test #'equal))
    (when (justification-rule just)
      (pushnew derived-triple (gethash (justification-rule just) *derived-by-rule*)
               :test #'equal))))

(defun unindex-belief-dependents (triple)
  "Remove TRIPLE from reverse TMS tables when it is retracted."
  (remhash triple *derived-by-premise*)
  (maphash (lambda (k deps)
             (let ((rem (remove triple deps :test #'equal)))
               (if rem
                   (setf (gethash k *assumptions-by-triple*) rem)
                   (remhash k *assumptions-by-triple*))))
           *assumptions-by-triple*)
  (maphash (lambda (r deps)
             (let ((rem (remove triple deps :test #'equal)))
               (if rem
                   (setf (gethash r *derived-by-rule*) rem)
                   (remhash r *derived-by-rule*))))
           *derived-by-rule*))

(defun add-justification (triple just)
  "Attach JUST to TRIPLE's belief in *STORE* (creating the belief if needed).
Returns (values newly-believed-p justification-added-p)."
  (let* ((store (ensure-store))
         (existing (store-get-belief triple store)))
    (if existing
        (if (member just (belief-justifications existing) :test #'justification-equal-p)
            (values nil nil)
            (progn
              (push just (belief-justifications existing))
              (index-justification-assumptions triple just)
              (store-put-belief triple existing store)
              (values nil t)))
        (progn
          (index-justification-assumptions triple just)
          (store-put-belief triple
                            (make-belief :triple triple :justifications (list just))
                            store)
          (values t t)))))

;;; --------------------------------------------------------------------------
;;; Cascading Truth Maintenance (Retraction & Assumption Invalidation)
;;; --------------------------------------------------------------------------

(defun cascade-retract-queue (initial-triples)
  "Given triples just removed from *STORE*, cascade retraction to every
derived belief whose premises depended on them. Uses O(1) *DERIVED-BY-PREMISE*
on LMDB so retracting a fact on an 882M-fact database never full-scans!"
  (let ((store (ensure-store))
        (queue (copy-list initial-triples))
        (retracted (copy-list initial-triples)))
    (with-store-txn (store :read-only nil)
      (loop while queue do
        (let* ((gone (pop queue))
               ;; Capture LMDB reverse-index dependents BEFORE unindex-belief-dependents clears them!
               (cands (when (lmdb-store-p store)
                        (gethash gone *derived-by-premise*)))
               (updated '())
               (newly-empty '()))
          (unindex-belief-dependents gone)
          (if (lmdb-store-p store)
              ;; O(1) reverse-index lookup on LMDB (never scan 882M base beliefs!)
              (dolist (triple cands)
                (let ((belief-obj (store-get-belief triple store)))
                  (when belief-obj
                    (let* ((old-justs (belief-justifications belief-obj))
                           (remaining
                             (remove-if
                              (lambda (j)
                                (and (eq (justification-kind j) :derived)
                                     (member gone (justification-premises j) :test #'equal)))
                              old-justs)))
                      (when (< (length remaining) (length old-justs))
                        (setf (belief-justifications belief-obj) remaining)
                        (if (null remaining)
                            (push triple newly-empty)
                            (push (cons triple belief-obj) updated)))))))
              ;; Small in-memory store: scan hash table directly
              (store-map-beliefs
               (lambda (triple belief-obj)
                 (let* ((old-justs (belief-justifications belief-obj))
                        (remaining
                          (remove-if
                           (lambda (j)
                             (and (eq (justification-kind j) :derived)
                                  (member gone (justification-premises j) :test #'equal)))
                           old-justs)))
                   (when (< (length remaining) (length old-justs))
                     (setf (belief-justifications belief-obj) remaining)
                     (if (null remaining)
                         (push triple newly-empty)
                         (push (cons triple belief-obj) updated)))))
               store))
          (dolist (pair updated)
            (store-put-belief (car pair) (cdr pair) store))
          (dolist (dead newly-empty)
            (store-delete-belief dead store)
            (unindex-belief-dependents dead)
            (push dead retracted)
            (push dead queue)))))
    (nreverse retracted)))

(defun invalidate-assumptions-for (new-triple)
  "O(1) check whether NEW-TRIPLE violates any :UNLESS assumption of an existing
derived belief. If so, strip those justifications and cascade retraction."
  (let ((dependents (gethash new-triple *assumptions-by-triple*)))
    (when dependents
      (remhash new-triple *assumptions-by-triple*)
      (let ((store (ensure-store))
            (newly-empty '()))
        (with-store-txn (store :read-only nil)
          (dolist (dep-triple dependents)
            (let ((belief-obj (store-get-belief dep-triple store)))
              (when belief-obj
                (let* ((old-justs (belief-justifications belief-obj))
                       (remaining
                         (remove-if
                          (lambda (j)
                            (and (eq (justification-kind j) :derived)
                                 (member new-triple (justification-assumptions j)
                                         :test #'equal)))
                          old-justs)))
                  (when (< (length remaining) (length old-justs))
                    (setf (belief-justifications belief-obj) remaining)
                    (if (null remaining)
                        (progn
                          (store-delete-belief dep-triple store)
                          (push dep-triple newly-empty))
                        (store-put-belief dep-triple belief-obj store)))))))
          (when newly-empty
            (cascade-retract-queue newly-empty)))))))

(defun invalidate-rule-justifications (rule-name)
  "Remove all derived justifications produced by RULE-NAME and cascade
retraction for any beliefs left unsupported. Uses O(1) *DERIVED-BY-RULE* on
LMDB so it never full-scans 568M+ base beliefs."
  (let ((store (ensure-store))
        (updated '())
        (newly-empty '()))
    (with-store-txn (store :read-only nil)
      (flet ((strip-from-belief (triple belief-obj)
               (let* ((old-justs (belief-justifications belief-obj))
                      (remaining
                        (remove-if
                         (lambda (j)
                           (and (eq (justification-kind j) :derived)
                                (eq (justification-rule j) rule-name)))
                         old-justs)))
                 (when (< (length remaining) (length old-justs))
                   (setf (belief-justifications belief-obj) remaining)
                   (if (null remaining)
                       (push triple newly-empty)
                       (push (cons triple belief-obj) updated))))))
        (if (lmdb-store-p store)
            (let ((cands (gethash rule-name *derived-by-rule*)))
              (remhash rule-name *derived-by-rule*)
              (dolist (triple cands)
                (let ((belief-obj (store-get-belief triple store)))
                  (when belief-obj
                    (strip-from-belief triple belief-obj)))))
            (progn
              (remhash rule-name *derived-by-rule*)
              (store-map-beliefs #'strip-from-belief store))))
      (dolist (pair updated)
        (store-put-belief (car pair) (cdr pair) store))
      (dolist (dead newly-empty)
        (store-delete-belief dead store))
      (when newly-empty
        (cascade-retract-queue newly-empty)))))

(defun remove-justification (triple just)
  "Remove a specific JUSTIFICATION from TRIPLE (used for clean :REJECT rollback
without losing pre-existing historical justifications)."
  (let* ((store (ensure-store))
         (b (store-get-belief triple store)))
    (when b
      (with-store-txn (store :read-only nil)
        (let ((remaining (remove just (belief-justifications b)
                                 :test #'justification-equal-p :count 1)))
          (if remaining
              (progn
                (setf (belief-justifications b) remaining)
                (store-put-belief triple b store))
              (store-delete-belief triple store))
          (cascade-retract-queue (list triple)))))))

(defun assert-base-belief (triple &key (kind :told) (source :user)
                                       (valid-from nil) (valid-to nil)
                                       (timestamp (get-universal-time)))
  "Assert a base (non-derived) belief with optional temporal bounds
[VALID-FROM, VALID-TO) and invalidate violated :UNLESS assumptions when active.
Returns (values newly-active-or-believed-p invalidated added-p just)."
  (let ((store (ensure-store))
        (just (make-justification :kind kind
                                  :source source
                                  :valid-from valid-from
                                  :valid-to valid-to
                                  :timestamp timestamp)))
    (with-store-txn (store :read-only nil)
      (let ((was-active-p (belief-exists-p triple nil)))
        (multiple-value-bind (newly-believed-p added-p)
            (add-justification triple just)
          (let* ((newly-active-p (and added-p (null valid-to) (not was-active-p)))
                 (invalidated (when newly-active-p
                                (invalidate-assumptions-for triple))))
            (values (or newly-believed-p newly-active-p)
                    invalidated
                    added-p
                    just)))))))

(defun retract-belief (triple &key (only-active nil))
  "Explicitly forget TRIPLE and cascade-retract all derived beliefs that
depend solely on it. When ONLY-ACTIVE is T, removes only justifications valid
at *QUERY-TIME* (preserving historical temporal records!)."
  (let* ((store (ensure-store))
         (b (store-get-belief triple store)))
    (with-store-txn (store :read-only nil)
      (when b
        (if only-active
            (let ((remaining (remove-if #'justification-valid-at-p
                                        (belief-justifications b))))
              (if remaining
                  (progn
                    (setf (belief-justifications b) remaining)
                    (store-put-belief triple b store)
                    (cascade-retract-queue (list triple)))
                  (progn
                    (store-delete-belief triple store)
                    (cascade-retract-queue (list triple)))))
            (progn
              (store-delete-belief triple store)
              (cascade-retract-queue (list triple))))))))

;;; --------------------------------------------------------------------------
;;; Proof Tree / Provenance Formatting (EXPLAIN)
;;; --------------------------------------------------------------------------

(defun format-temporal-tag (just)
  "Format a justification's temporal interval, or empty string if timeless."
  (let ((vf (justification-valid-from just))
        (vt (justification-valid-to just)))
    (cond
      ((and vf vt) (format nil " [valid ~D..~D)" vf vt))
      (vf          (format nil " [valid ~D..present)" vf))
      (vt          (format nil " [valid ..~D)" vt))
      (t           ""))))

(defun format-explanation (triple &key (stream t) (indent 0) (visited nil))
  "Recursively print a human-readable provenance proof tree for TRIPLE
(auto-hydrating Q<N>/P<N> labels, respecting *QUERY-TIME*, and showing trust
scores + temporal bounds)."
  (let* ((*package* *sot-package*)
         (pad (make-string indent :initial-element #\Space))
         (belief-obj (get-belief triple))
         (active-justs (when belief-obj
                         (remove-if-not #'justification-valid-at-p
                                        (belief-justifications belief-obj)))))
    (hydrate-wikidata-labels triple)
    (cond
      ((null active-justs)
       (format stream "~&~A~A is NOT believed~@[ at ~D~].~%"
               pad (format-triple-human triple) *query-time*))
      ((member triple visited :test #'equal)
       (format stream "~&~A~A [already shown above]~%"
               pad (format-triple-human triple)))
      (t
       (format stream "~&~A~A (trust=~D)~%"
               pad (format-triple-human triple) (belief-trust triple))
       (let ((next-visited (cons triple visited)))
         (dolist (j active-justs)
           (let ((ttag (format-temporal-tag j)))
             (case (justification-kind j)
               (:told
                (format stream "~A  [told by ~S, trust=~D~A]~%"
                        pad (justification-source j)
                        (source-trust-score (justification-source j)) ttag))
               (:assigned
                (format stream "~A  [assigned by ~S, trust=~D~A]~%"
                        pad (justification-source j)
                        (source-trust-score (justification-source j)) ttag))
               (:derived
                (format stream "~A  [derived by rule ~A~A]~%"
                        pad (justification-rule j) ttag)
                (dolist (prem (justification-premises j))
                  (format-explanation prem
                                      :stream stream
                                      :indent (+ indent 4)
                                      :visited next-visited))
                (dolist (assump (justification-assumptions j))
                  (hydrate-wikidata-labels assump)
                  (format stream "~A    unless NOT ~A [holds]~%"
                          pad (format-triple-human assump))))))))))))
