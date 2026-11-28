;;;; ==========================================================================
;;;; src/persistence.lisp
;;;;
;;;; Dual persistence layer:
;;;;   1. Native LMDB Persistence (Phase 3):
;;;;      When opened with (OPEN-KB "data/my.lmdb"), every belief + provenance
;;;;      lives directly in LMDB's memory-mapped B+tree, and metadata (rules,
;;;;      relations, constraints, suppressed facts) is synced to LMDB's META
;;;;      sub-database. Reboot recovery is instant — just call (OPEN-KB ...)!
;;;;   2. Portable Lisp Snapshots (SAVE / LOAD-KB):
;;;;      Writes/reads a human-readable .lisp snapshot for backups, sharing,
;;;;      or in-memory auto-save mode.
;;;; ==========================================================================

(in-package #:source-of-truth)

;;; --------------------------------------------------------------------------
;;; Metadata Serialization (Shared by LMDB META & Flat-File Snapshots)
;;; --------------------------------------------------------------------------

(defun export-meta-plist ()
  "Serialize relations, rules, constraints, and suppressed facts into a plist."
  (list
   :version 2
   :relations
   (mapcar (lambda (r)
             (list (relation-spec-name r)
                   (relation-spec-unique-p r)
                   (relation-spec-transitive-p r)
                   (relation-spec-lazy-p r)))
           (list-relations))
   :rules
   (mapcar (lambda (r)
             (list (rule-name r)
                   (rule-doc r)
                   (rule-when-patterns r)
                   (rule-then-patterns r)
                   (rule-unless-patterns r)))
           (list-rules))
   :constraints
   (mapcar (lambda (c)
             (list (constraint-name c)
                   (constraint-patterns c)))
           (list-constraints))
   :suppressed
   (let ((res '()))
     (maphash (lambda (k v) (push (list k v) res)) *suppressed*)
     res)
   :source-trust
   (let ((res '()))
     (maphash (lambda (k v) (push (list k v) res)) *source-trust*)
     res)
   :derived-by-premise
   (let ((res '()))
     (maphash (lambda (k v) (push (list k v) res)) *derived-by-premise*)
     res)
   :assumptions-by-triple
   (let ((res '()))
     (maphash (lambda (k v) (push (list k v) res)) *assumptions-by-triple*)
     res)
   :derived-by-rule
   (let ((res '()))
     (maphash (lambda (k v) (push (list k v) res)) *derived-by-rule*)
     res)))

(defun import-meta-plist (meta)
  "Restore relations, natively compiled rules, constraints, suppressed facts,
source trust scores, and TMS dependency indexes from META plist."
  (clrhash *relations*)
  (clrhash *rules*)
  (clrhash *constraints*)
  (clrhash *suppressed*)
  (clrhash *derived-by-premise*)
  (clrhash *assumptions-by-triple*)
  (clrhash *derived-by-rule*)
  (dolist (rel (getf meta :relations))
    (let ((name (first rel))
          (unique-p (second rel))
          (transitive-p (third rel))
          (lazy-p (fourth rel)))
      (register-relation-spec name
                              :unique unique-p
                              :transitive transitive-p
                              :lazy lazy-p)))
  (dolist (r (getf meta :rules))
    (destructuring-bind (name doc when-p then-p unless-p) r
      (install-rule name when-p then-p :unless-patterns unless-p :doc doc)))
  (dolist (c (getf meta :constraints))
    (destructuring-bind (name patterns) c
      (register-constraint-spec name patterns)))
  (dolist (s (getf meta :suppressed))
    (destructuring-bind (suppressed-triple reason-triple) s
      (setf (gethash (normalize-triple suppressed-triple) *suppressed*)
            (normalize-triple reason-triple))))
  (when (getf meta :source-trust)
    (setf *source-trust* (make-default-trust-table))
    (dolist (pair (getf meta :source-trust))
      (setf (gethash (first pair) *source-trust*) (second pair))))
  (dolist (entry (getf meta :derived-by-premise))
    (setf (gethash (normalize-triple (first entry)) *derived-by-premise*)
          (mapcar #'normalize-triple (second entry))))
  (dolist (entry (getf meta :assumptions-by-triple))
    (setf (gethash (normalize-triple (first entry)) *assumptions-by-triple*)
          (mapcar #'normalize-triple (second entry))))
  (dolist (entry (getf meta :derived-by-rule))
    (setf (gethash (normalize-atom (first entry)) *derived-by-rule*)
          (mapcar #'normalize-triple (second entry))))
  t)

(defun sync-meta-to-lmdb (&optional (store (ensure-store)))
  "Persist rules/relations/constraints/suppressed into LMDB's META DBI."
  (when (lmdb-store-p store)
    (let ((payload (with-standard-io-syntax
                     (let ((*package* *sot-package*))
                       (prin1-to-string (export-meta-plist))))))
      (store-put-meta "kb-meta" payload store)))
  t)

(defun load-meta-from-lmdb (&optional (store (ensure-store)))
  "Restore rules/relations/constraints/suppressed from LMDB's META DBI."
  (when (lmdb-store-p store)
    (multiple-value-bind (payload found-p)
        (store-get-meta "kb-meta" store)
      (when found-p
        (let ((meta (with-standard-io-syntax
                      (let ((*read-eval* nil)
                            (*package* *sot-package*))
                        (read-from-string payload)))))
          (import-meta-plist meta)
          t)))))

;;; --------------------------------------------------------------------------
;;; Portable Flat-File Snapshots (SAVE / LOAD-KB)
;;; --------------------------------------------------------------------------

(defun collect-base-belief-records ()
  "Collect serializable records for every :TOLD and :ASSIGNED justification
(including labels stored in the dedicated Label DB)."
  (let ((records '()))
    (dolist (b (list-beliefs))
      (dolist (j (belief-justifications b))
        (when (member (justification-kind j) '(:told :assigned))
          (push (list (belief-triple b)
                      (justification-kind j)
                      (justification-source j)
                      (justification-timestamp j)
                      (justification-valid-from j)
                      (justification-valid-to j))
                records))))
    (dolist (ltriple (store-query-labels :any :any))
      (push (list ltriple :told :wikidata 0 nil nil) records))
    (nreverse records)))

(defun save-kb-to-file (filepath)
  "Persist the complete knowledge base snapshot to FILEPATH."
  (ensure-directories-exist filepath)
  (let ((snapshot (append (export-meta-plist)
                          (list :base-beliefs (collect-base-belief-records)))))
    (with-open-file (out filepath
                         :direction :output
                         :if-exists :supersede
                         :if-does-not-exist :create)
      (with-standard-io-syntax
        (let ((*package* *sot-package*)
              (*print-pretty* t))
          (format out ";;; Source of Truth — Persisted Knowledge Base Snapshot~%")
          (write snapshot :stream out)
          (terpri out))))
    filepath))

(defun load-kb-from-file (filepath)
  "Restore a knowledge base snapshot from FILEPATH, recompiling all rules
into native SBCL functions and re-deriving all inferred beliefs."
  (let ((snapshot
          (with-open-file (in filepath :direction :input)
            (with-standard-io-syntax
              (let ((*read-eval* nil)
                    (*package* *sot-package*))
                (read in nil nil))))))
    (unless (and (listp snapshot) (getf snapshot :version))
      (error "Invalid knowledge base snapshot in ~S." filepath))
    (let ((*in-batch-p* t))
      (clear-all-state :keep-literals t)
      (import-meta-plist snapshot)
      (with-store-txn ((ensure-store) :read-only nil)
        (dolist (b (getf snapshot :base-beliefs))
          (let ((triple (nth 0 b))
                (kind   (nth 1 b))
                (source (nth 2 b))
                (ts     (nth 3 b))
                (vfrom  (nth 4 b))
                (vto    (nth 5 b)))
            (assert-base-belief (normalize-triple triple)
                                :kind kind
                                :source source
                                :valid-from vfrom
                                :valid-to vto
                                :timestamp ts)))
        (run-inference :full-scan t)
        (check-contradictions :warn nil)
        (sync-meta-to-lmdb)))
    (values (length (list-beliefs))
            (length (list-rules))
            (length *conflicts*))))

(defun maybe-auto-save ()
  "Sync metadata to LMDB (if LMDB-backed), or save flat snapshot if
*AUTO-SAVE-PATH* is set."
  (unless *in-batch-p*
    (when (lmdb-store-p (ensure-store))
      (sync-meta-to-lmdb))
    (when *auto-save-path*
      (save-kb-to-file *auto-save-path*))))

;;; --------------------------------------------------------------------------
;;; Personal Layer Backup & Restore (Kilobytes, independent of 92GB Wikidata!)
;;; --------------------------------------------------------------------------

(defun export-personal-layer (filepath &key (stream t))
  "Export ONLY your personal layer (all Verified Passages, Personal Library
chunks, rules, relations, FORBID constraints, trust scores, and suppressions)
to FILEPATH without touching the 92 GB base Wikidata triples."
  (ensure-directories-exist filepath)
  (let* ((all-passages (list-passages :limit 1000000))
         (payload (list :format :sot-personal-layer
                        :version 4
                        :exported-at (get-universal-time)
                        :meta (export-meta-plist)
                        :passages all-passages)))
    (with-open-file (out filepath
                         :direction :output
                         :if-exists :supersede
                         :if-does-not-exist :create)
      (with-standard-io-syntax
        (let ((*package* *sot-package*)
              (*print-pretty* t))
          (format out ";;; Source of Truth — Personal Layer Backup (V4)~%")
          (write payload :stream out)
          (terpri out))))
    (when stream
      (format stream "~&[Backup] Exported personal layer to ~A (~D passage~:P, ~D rule~:P, ~D constraint~:P).~%"
              filepath (length all-passages) (hash-table-count *rules*) (hash-table-count *constraints*)))
    (values filepath (length all-passages))))

(defun import-personal-layer (filepath &key (stream t))
  "Restore a Personal Layer backup from FILEPATH onto the currently open LMDB
(or memory store) without wiping existing Wikidata triples."
  (let ((payload
          (with-open-file (in filepath :direction :input)
            (with-standard-io-syntax
              (let ((*read-eval* nil)
                    (*package* *sot-package*))
                (read in nil nil))))))
    (unless (and (listp payload) (eq (getf payload :format) :sot-personal-layer))
      (error "Invalid personal layer backup file: ~S" filepath))
    (let ((meta (getf payload :meta))
          (passages (getf payload :passages))
          (restored-p 0))
      (when meta
        (import-meta-plist meta))
      (let ((saved-passages '()))
        (let ((*enable-semantic-vectors* nil))
          (with-store-txn ((ensure-store) :read-only nil)
            (dolist (p passages)
              (let ((res (note (or (getf p :title) (getf p :topic))
                               (getf p :text)
                               :title (getf p :title)
                               :source (or (getf p :source) :user)
                               :url (or (getf p :url) "")
                               :trust (or (getf p :trust) 90)
                               :verified (getf p :verified t)
                               :consensus (or (getf p :consensus) :direct)
                               :confidence (or (getf p :confidence) 100))))
                (push res saved-passages))
              (incf restored-p))
            (sync-meta-to-lmdb)))
        ;; Run vector subprocesses AFTER LMDB write txn commits!
        (dolist (p (nreverse saved-passages))
          (sync-passage-vector-upsert (getf p :topic) (getf p :title) (getf p :text))))
      (when stream
        (format stream "~&[Restore] Restored personal layer from ~A (~D passage~:P, ~D rule~:P, ~D constraint~:P).~%"
                filepath restored-p (hash-table-count *rules*) (hash-table-count *constraints*)))
      (values restored-p (hash-table-count *rules*) (hash-table-count *constraints*)))))
