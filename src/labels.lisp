;;;; ==========================================================================
;;;; src/labels.lisp
;;;;
;;;; Universal Self-Healing Label Hydration & Human-Readable Formatting.
;;;;
;;;; Placed right after src/store.lisp so EVERY human/LLM-facing module
;;;; (EXPLAIN, CONFLICTS, ASK, FIND, INSPECT, TELL, FORGET, RESOLVE) can
;;;; automatically hydrate missing Q<N>/P<N> labels from Wikidata on demand
;;;; and cache them permanently in LMDB's compact Label DB.
;;;; ==========================================================================

(in-package #:source-of-truth)

(defparameter *auto-hydrate-labels* t
  "When T, human-facing display functions automatically batch-fetch missing
English labels for bare Wikidata Q<N>/P<N> IDs and cache them in LMDB.")

(defun wikidata-id-symbol-p (atom)
  "Return T if ATOM is a bare Wikidata entity (Q<digits>) or property (P<digits>)."
  (and (symbolp atom)
       (not (keywordp atom))
       (let ((name (symbol-name atom)))
         (and (>= (length name) 2)
              (or (char= (char name 0) #\Q)
                  (char= (char name 0) #\P))
              (every #'digit-char-p (subseq name 1))))))

(defun resolve-fetch-labels-script ()
  "Locate scripts/fetch-labels.py via SOT_ROOT_DIR or current directory."
  (let* ((root-env (uiop:getenv "SOT_ROOT_DIR"))
         (base-dir (if (and root-env (plusp (length root-env)))
                       (uiop:ensure-directory-pathname root-env)
                       *default-pathname-defaults*))
         (found (probe-file (merge-pathnames "scripts/fetch-labels.py" base-dir))))
    (when found (namestring found))))

(defun hydrate-wikidata-labels (atoms)
  "Batch-fetch missing English labels for any bare Wikidata Q<N>/P<N> IDs in
ATOMS via scripts/fetch-labels.py and cache them permanently in *STORE*.
No-op when *STORE* is read-only or inside an active read-only transaction."
  (let ((store (ensure-store)))
    (when (and *auto-hydrate-labels*
               (not (and (lmdb-store-p store)
                         (or (lmdb-store-read-only-p store)
                             (lmdb-store-active-txn-rdonly store)))))
      (let* ((missing
               (remove-duplicates
                (remove-if-not
                 (lambda (a)
                   (and (wikidata-id-symbol-p a)
                        (null (store-query-labels a :any))))
                 atoms)
                :test #'eq))
             (capped (subseq missing 0 (min (length missing) 50)))
             (script (when capped (resolve-fetch-labels-script))))
        (when script
          (handler-case
              (let* ((args (cons "python3"
                                 (cons script
                                       (mapcar #'symbol-name capped))))
                     (output (uiop:run-program args
                                               :output :string
                                               :ignore-error-status t)))
                (with-input-from-string (in output)
                  (with-store-txn (store :read-only nil)
                    (loop for line = (read-line in nil nil)
                          while line
                          do (let ((tab (position #\Tab line)))
                               (when tab
                                 (let ((qid (intern (string-upcase (subseq line 0 tab))
                                                    (find-package '#:source-of-truth)))
                                       (lbl (intern (string-upcase
                                                     (string-right-trim '(#\Return #\Newline)
                                                                        (subseq line (1+ tab))))
                                                    (find-package '#:source-of-truth))))
                                   (store-put-label qid lbl store))))))))
            (error () nil))))))
  nil)

(defun entity-display-name (atom)
  "Format ATOM for human/LLM reading: if ATOM has a label in the Label DB
(e.g. Q239 -> BRUSSELS), returns \"BRUSSELS (Q239)\"; strings print cleanly
without extra quotes; otherwise prints ATOM."
  (let ((*package* (find-package '#:source-of-truth)))
    (cond
      ((stringp atom) atom)
      ((and (symbolp atom) (not (keywordp atom)) (not (member atom '(t nil))))
       (let ((lbls (store-query-labels atom :any)))
         (if lbls
             (format nil "~A (~A)" (third (first lbls)) atom)
             (format nil "~S" atom))))
      (t (format nil "~S" atom)))))

(defun format-triple-human (triple)
  "Format a 3-element TRIPLE with human-readable labels for Q<N>/P<N> IDs."
  (format nil "(~A ~A ~A)"
          (entity-display-name (first triple))
          (entity-display-name (second triple))
          (entity-display-name (third triple))))

(defun collect-triple-atoms (triples)
  "Flatten a list of triples into a list of atoms for batch label hydration."
  (loop for tr in triples
        when (and (listp tr) (= (length tr) 3))
        append tr))
