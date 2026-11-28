;;;; ==========================================================================
;;;; src/backward.lisp
;;;;
;;;; Phase 3: Hybrid Lazy Backward Chaining for deep transitive hierarchies
;;;; (like SUBCLASS-OF across the Tree of Life or LOCATED-IN across world
;;;; geography).
;;;;
;;;; Why Hybrid Chaining?
;;;;   Eagerly forward-chaining every transitive closure on millions of
;;;;   Wikidata entities would multiply disk/RAM usage by 10x-50x.
;;;;   Marking a transitive relation :LAZY T stores ONLY the direct edges and
;;;;   resolves multi-hop queries on demand via cycle-safe BFS over the
;;;;   SPO/POS/OSP indexes in microseconds!
;;;; ==========================================================================

(in-package #:source-of-truth)

(defun lazy-transitive-p (pred)
  "Return T if PRED is registered as both :TRANSITIVE T and :LAZY T."
  (let ((spec (gethash pred *relations*)))
    (and spec
         (relation-spec-transitive-p spec)
         (relation-spec-lazy-p spec))))

(defun active-store-query-triples (s p o &optional (store (ensure-store)))
  "Indexed store lookup filtered by temporal validity at *QUERY-TIME*."
  (remove-if-not #'belief-exists-p (store-query-triples s p o store)))

(defun make-fifo-queue (&optional initial-item)
  "Create an O(1) FIFO queue represented as (head-cons . tail-cons)."
  (if initial-item
      (let ((cell (list initial-item)))
        (cons cell cell))
      (cons nil nil)))

(defun fifo-empty-p (q)
  (null (car q)))

(defun fifo-enqueue (q item)
  (let ((cell (list item)))
    (if (null (car q))
        (setf (car q) cell (cdr q) cell)
        (setf (cddr q) cell (cdr q) cell)))
  q)

(defun fifo-dequeue (q)
  (let ((cell (car q)))
    (when cell
      (setf (car q) (cdr cell))
      (when (null (car q))
        (setf (cdr q) nil))
      (car cell))))

(defun backward-reachable-objects (subj pred &optional (store (ensure-store)))
  "Forward BFS from SUBJ along active PRED edges (true FIFO queue, single LMDB txn)."
  (with-store-txn (store :read-only t)
    (with-lit-txn (store :read-only t)
      (let ((visited (make-hash-table :test #'equal))
            (queue (make-fifo-queue subj))
            (results '()))
        (setf (gethash subj visited) t)
        (loop until (fifo-empty-p queue) do
          (let ((cur (fifo-dequeue queue)))
            (dolist (tr (active-store-query-triples cur pred :any store))
              (let ((nxt (third tr)))
                (unless (gethash nxt visited)
                  (setf (gethash nxt visited) t)
                  (push nxt results)
                  (fifo-enqueue queue nxt))))))
        (nreverse results)))))

(defun backward-reachable-subjects (pred obj &optional (store (ensure-store)))
  "Reverse BFS from OBJ along active incoming PRED edges (true FIFO queue, single LMDB txn)."
  (with-store-txn (store :read-only t)
    (with-lit-txn (store :read-only t)
      (let ((visited (make-hash-table :test #'equal))
            (queue (make-fifo-queue obj))
            (results '()))
        (setf (gethash obj visited) t)
        (loop until (fifo-empty-p queue) do
          (let ((cur (fifo-dequeue queue)))
            (dolist (tr (active-store-query-triples :any pred cur store))
              (let ((prev (first tr)))
                (unless (gethash prev visited)
                  (setf (gethash prev visited) t)
                  (push prev results)
                  (fifo-enqueue queue prev))))))
        (nreverse results)))))

(defun backward-find-path (subj pred obj &optional (store (ensure-store)))
  "Find the shortest chain of active PRED triples connecting SUBJ to OBJ
using true FIFO Breadth-First Search in a single LMDB read transaction."
  (with-store-txn (store :read-only t)
    (with-lit-txn (store :read-only t)
      (let ((visited (make-hash-table :test #'equal))
            (queue (make-fifo-queue (cons subj nil))))
        (setf (gethash subj visited) t)
        (loop until (fifo-empty-p queue) do
          (let* ((item (fifo-dequeue queue))
                 (cur (car item))
                 (path (cdr item)))
            (dolist (tr (active-store-query-triples cur pred :any store))
              (let ((nxt (third tr))
                    (next-path (cons tr path)))
                (when (equal nxt obj)
                  (return-from backward-find-path (nreverse next-path)))
                (unless (gethash nxt visited)
                  (setf (gethash nxt visited) t)
                  (fifo-enqueue queue (cons nxt next-path)))))))
        nil))))

(defun backward-match-pattern (pattern bindings &optional (store (ensure-store)))
  "Match a single PATTERN using the indexed store (filtered by *QUERY-TIME*)
PLUS lazy backward chaining for :LAZY :TRANSITIVE relations."
  (let* ((qs (pattern-slot-for-index (first pattern) bindings))
         (qp (pattern-slot-for-index (second pattern) bindings))
         (qo (pattern-slot-for-index (third pattern) bindings))
         (is-a (normalize-atom "IS-A"))
         (sub-of (normalize-atom "SUBCLASS-OF"))
         (direct (active-store-query-triples qs qp qo store)))
    (cond
      ;; Case 1: Lazy transitive predicate (e.g. SUBCLASS-OF or LOCATED-IN)
      ((and (not (eq qp :any)) (lazy-transitive-p qp))
       (cond
         ;; Ground check (S P O)
         ((and (not (eq qs :any)) (not (eq qo :any)))
          (if (or direct (backward-find-path qs qp qo store))
              (list (list qs qp qo))
              nil))
         ;; Forward (S P :any)
         ((not (eq qs :any))
          (mapcar (lambda (o) (list qs qp o))
                  (backward-reachable-objects qs qp store)))
         ;; Reverse (:any P O)
         ((not (eq qo :any))
          (mapcar (lambda (s) (list s qp qo))
                  (backward-reachable-subjects qp qo store)))
         ;; Unbound (:any P :any) -> direct edges
         (t direct)))

      ;; Case 2: IS-A when SUBCLASS-OF is :LAZY T (lazy instance inheritance!)
      ((and (eq qp is-a) (lazy-transitive-p sub-of))
       (let ((seen (make-hash-table :test #'equal))
             (results '()))
         (flet ((emit (tr)
                  (unless (gethash tr seen)
                    (setf (gethash tr seen) t)
                    (push tr results))))
           (dolist (tr direct) (emit tr))
           (cond
             ;; Ground check (S IS-A O)
             ((and (not (eq qs :any)) (not (eq qo :any)))
              (when (null results)
                (dolist (tr (active-store-query-triples qs is-a :any store))
                  (when (backward-find-path (third tr) sub-of qo store)
                    (emit (list qs is-a qo))
                    (return)))))
             ;; Forward (S IS-A :any)
             ((not (eq qs :any))
              (dolist (tr (active-store-query-triples qs is-a :any store))
                (dolist (parent (backward-reachable-objects (third tr) sub-of store))
                  (emit (list qs is-a parent)))))
             ;; Reverse (:any IS-A O) -> find all subclasses of O, then their instances
             ((not (eq qo :any))
              (dolist (sub (backward-reachable-subjects sub-of qo store))
                (dolist (tr (active-store-query-triples :any is-a sub store))
                  (emit (list (first tr) is-a qo)))))))
         (nreverse results)))

      ;; Default: direct indexed lookup
      (t direct))))

(defun ask-patterns-hybrid (patterns &optional (bindings-list (list '()))
                                               (store (ensure-store)))
  "Evaluate ASK patterns using both the indexed store and lazy backward chaining."
  (if (or (null patterns) (null bindings-list))
      bindings-list
      (let ((first-pat (first patterns))
            (next-bindings '()))
        (dolist (bindings bindings-list)
          (dolist (fact (backward-match-pattern first-pat bindings store))
            (multiple-value-bind (new-bindings matched-p)
                (match-triple first-pat fact bindings)
              (when matched-p
                (push new-bindings next-bindings)))))
        (ask-patterns-hybrid (rest patterns) (nreverse next-bindings) store))))

(defun format-lazy-explanation (triple &key (stream t))
  "If TRIPLE is provable via lazy backward chaining (not stored directly),
print its on-demand proof chain and return T. Otherwise return NIL."
  (let* ((*package* *sot-package*)
         (s (first triple))
         (p (second triple))
         (o (third triple))
         (is-a (normalize-atom "IS-A"))
         (sub-of (normalize-atom "SUBCLASS-OF")))
    (cond
      ((lazy-transitive-p p)
       (let ((path (backward-find-path s p o)))
         (when path
           (hydrate-wikidata-labels (append triple (collect-triple-atoms path)))
           (format stream "~&~A~%  [proved lazily via transitive ~A]~%"
                   (format-triple-human triple) p)
           (dolist (step path)
             (format-explanation step :stream stream :indent 4))
           t)))
      ((and (eq p is-a) (lazy-transitive-p sub-of))
       (dolist (tr (active-store-query-triples s is-a :any))
         (let ((path (backward-find-path (third tr) sub-of o)))
           (when path
             (hydrate-wikidata-labels
              (append triple tr (collect-triple-atoms path)))
             (format stream "~&~A~%  [proved lazily via IS-A + transitive SUBCLASS-OF]~%"
                     (format-triple-human triple))
             (format-explanation tr :stream stream :indent 4)
             (dolist (step path)
               (format-explanation step :stream stream :indent 4))
             (return-from format-lazy-explanation t))))
       nil)
      (t nil))))
