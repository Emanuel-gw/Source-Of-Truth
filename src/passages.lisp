;;;; ==========================================================================
;;;; src/passages.lisp
;;;;
;;;; V3 Verified Passage Store — Beyond 3-Word Triples.
;;;;
;;;; Not every piece of knowledge fits into a rigid (Subject Predicate Object)
;;;; triple (e.g., "What is Silicon Dangling Bonds?", mechanisms, explanations,
;;;; or rich research notes). This module adds an ACID LMDB-backed (and
;;;; in-memory mirrored) Verified Passage Store with:
;;;;   - Exact topic-slug lookup (O(log N) B+tree)
;;;;   - Inverted keyword index (`passage-tok`) for sub-millisecond full-text
;;;;     retrieval ("VERB EVERYTHING ELSE" queries like `define <anything>`)
;;;;   - Full provenance: source domain, URL, trust score, verified flag,
;;;;     consensus status, confidence, and timestamp.
;;;; ==========================================================================

(in-package #:source-of-truth)

(defparameter *passage-stopwords*
  '("A" "AN" "THE" "IS" "ARE" "WAS" "WERE" "BE" "BEEN" "BEING"
    "OF" "IN" "ON" "AT" "TO" "FOR" "WITH" "BY" "FROM" "AS" "INTO" "ABOUT"
    "AND" "OR" "NOT" "BUT" "IF" "THAT" "THIS" "THESE" "THOSE" "IT" "ITS"
    "WHAT" "WHO" "WHERE" "WHEN" "WHY" "HOW" "DO" "DOES" "DID" "CAN" "COULD"
    "EXPLAIN" "DEFINE" "DESCRIBE" "TELL" "ME" "PLEASE" "MEAN" "MEANS" "DEFINITION"
    "MAKE" "GIVE" "FULL" "EXACT" "STEP" "STEPS" "GUIDE" "SHOW" "LIST" "GET"
    "WAYS" "USE" "USING" "SOLUTIONS" "SOLUTION" "TREATMENT" "TREATMENTS" "RECIPE")
  "Common English/instructional words excluded from the passage keyword index.")

(defun passage-tokens (text)
  "Extract unique uppercase alphanumeric index tokens (>= 2 chars, non-stopword)
from TEXT."
  (let ((tokens '())
        (cur (make-array 0 :element-type 'character :adjustable t :fill-pointer 0)))
    (flet ((flush ()
             (when (or (>= (length cur) 2)
                       (and (= (length cur) 1) (digit-char-p (char cur 0))))
               (let ((tok (string-upcase (copy-seq cur))))
                 (unless (member tok *passage-stopwords* :test #'string=)
                   (pushnew tok tokens :test #'string=))))
             (setf (fill-pointer cur) 0)))
      (loop for ch across (or text "") do
            (if (or (alphanumericp ch) (char= ch #\-))
                (if (char= ch #\-)
                    (flush)
                    (vector-push-extend ch cur))
                (flush)))
      (flush))
    (nreverse tokens)))

(defparameter +max-passage-slug-bytes+ 180
  "Safe max UTF-8 byte length for passage slugs well below LMDB's 511-byte key limit.")

(defparameter +max-passage-tok-bytes+ 64
  "Safe max UTF-8 byte length for indexed keyword tokens.")

(defun clamp-key-str (str max-bytes)
  "Clamp STR to at most MAX-BYTES UTF-8 octets (appending a short deterministic
hash if truncated), guaranteeing LMDB keys never exceed 511 bytes even with
multi-byte CJK/emoji UTF-8 characters."
  (clamp-utf8-key-str str max-bytes))

(defun canonical-passage-slug (topic)
  "Normalize TOPIC string into a canonical uppercase hyphenated slug
safely bounded under LMDB's 511-byte key limit."
  (let* ((toks (passage-tokens topic))
         (raw (if toks
                  (format nil "~{~A~^-~}" toks)
                  (string-upcase (string-trim '(#\Space #\Tab #\Newline #\Return #\? #\. #\!)
                                              (or topic ""))))))
    (if (zerop (length raw))
        ""
        (clamp-key-str raw +max-passage-slug-bytes+))))

(defun make-passage-tok-key (tok slug)
  "Encode inverted index key as UTF-8 bytes: <TOKEN>\\0<SLUG> (guaranteed <= 511 bytes)."
  (let ((ctok (clamp-key-str tok +max-passage-tok-bytes+))
        (cslug (clamp-key-str slug +max-passage-slug-bytes+)))
    (str->octets (concatenate 'string ctok (string #\Null) cslug))))

(defun make-passage-tok-prefix (tok)
  "Encode prefix <TOKEN>\\0 for scanning all passage slugs containing TOK."
  (str->octets (concatenate 'string (clamp-key-str tok +max-passage-tok-bytes+) (string #\Null))))

(defun serialize-passage (plist)
  (str->octets
   (with-standard-io-syntax
     (let ((*package* (find-package '#:source-of-truth)))
       (prin1-to-string plist)))))

(defun deserialize-passage (bytes)
  (with-standard-io-syntax
    (let ((*read-eval* nil)
          (*package* (find-package '#:source-of-truth)))
      (read-from-string (sb-ext:octets-to-string bytes :external-format :utf-8)))))

(defun store-get-passage (slug &optional (store (ensure-store)))
  "Fetch a passage plist by canonical SLUG, or NIL if not found or empty."
  (when (or (null slug) (zerop (length slug)))
    (return-from store-get-passage nil))
  (etypecase store
    (memory-store
     (gethash slug (memory-store-passages store)))
    (lmdb-store
     (with-store-txn (store :read-only t)
       (multiple-value-bind (vbytes found-p)
           (lmdb-get-bytes (lmdb-store-active-txn store)
                           (lmdb-store-dbi-passages store)
                           (str->octets slug))
         (when found-p
           (deserialize-passage vbytes)))))))

(defun store-delete-passage-tokens (slug old-plist store)
  "Remove inverted index entries for OLD-PLIST under SLUG."
  (when old-plist
    (let ((toks (remove-duplicates
                 (append (passage-tokens (getf old-plist :title))
                         (passage-tokens (getf old-plist :topic))
                         (passage-tokens (getf old-plist :text)))
                 :test #'string=)))
      (etypecase store
        (memory-store
         (dolist (tok toks)
           (let ((remaining (remove slug (gethash tok (memory-store-passage-tok store))
                                    :test #'string=)))
             (if remaining
                 (setf (gethash tok (memory-store-passage-tok store)) remaining)
                 (remhash tok (memory-store-passage-tok store))))))
        (lmdb-store
         (let ((txn (lmdb-store-active-txn store))
               (dbi (lmdb-store-dbi-passage-tok store)))
           (dolist (tok toks)
             (lmdb-del-bytes txn dbi (make-passage-tok-key tok slug)))))))))

(defparameter *enable-semantic-vectors* t
  "When T on LMDB stores, NOTE/FORGET-PASSAGE/LOOKUP also sync with the
optional SoT-LLM hybrid semantic vector index (passage-vectors.py).")

(defun resolve-llm-script (script-name)
  "Locate an optional SoT-LLM helper script via SOT_LLM_DIR, sibling ../SoT-LLM,
or local scripts/ fallback. Returns a namestring or NIL when running purely offline."
  (let* ((env-dir (uiop:getenv "SOT_LLM_DIR"))
         (root-env (uiop:getenv "SOT_ROOT_DIR"))
         (base-dir (if (and root-env (plusp (length root-env)))
                       (uiop:ensure-directory-pathname root-env)
                       *default-pathname-defaults*))
         (candidates
           (if (and env-dir (plusp (length env-dir)))
               (list (merge-pathnames (format nil "scripts/~A" script-name)
                                      (uiop:ensure-directory-pathname env-dir)))
               (list
                (merge-pathnames (format nil "../SoT-LLM/scripts/~A" script-name)
                                 base-dir)
                (merge-pathnames (format nil "scripts/~A" script-name)
                                 base-dir)))))
    (dolist (p candidates nil)
      (let ((found (probe-file p)))
        (when found
          (return (namestring found)))))))

(defun sync-passage-vector-upsert (slug title text)
  "Best-effort upsert of a passage into the hybrid semantic vector index."
  (when (and *enable-semantic-vectors* (lmdb-store-p (ensure-store)))
    (let ((script (resolve-llm-script "passage-vectors.py")))
      (when script
        (handler-case
            (uiop:run-program
             (list "python3" script "upsert" slug title text)
             :output nil :error-output nil :ignore-error-status t)
          (error () nil))))))

(defun sync-passage-vector-delete (slug)
  "Best-effort delete of a passage from the hybrid semantic vector index."
  (when (and *enable-semantic-vectors* (lmdb-store-p (ensure-store)))
    (let ((script (resolve-llm-script "passage-vectors.py")))
      (when script
        (handler-case
            (uiop:run-program
             (list "python3" script "delete" slug)
             :output nil :error-output nil :ignore-error-status t)
          (error () nil))))))

(defun query-passage-vectors (query &key (limit 5))
  "Query the hybrid semantic vector index. Returns alist ((slug . score-0-to-100) ...)."
  (when (and *enable-semantic-vectors* (lmdb-store-p (ensure-store)))
    (let ((script (resolve-llm-script "passage-vectors.py")))
      (when script
        (handler-case
            (let ((out (uiop:run-program
                        (list "python3" script "search" "--sexp"
                              "--limit" (princ-to-string limit) query)
                        :output :string :error-output nil :ignore-error-status t)))
              (when (and out (plusp (length (string-trim '(#\Space #\Tab #\Newline #\Return) out))))
                (with-standard-io-syntax
                  (let ((*read-eval* nil)
                        (*package* (find-package '#:source-of-truth)))
                    (read-from-string out)))))
          (error () nil))))))

(defun note (topic text &key (title nil) (source :user) (url "")
                             (trust nil) (verified t)
                             (consensus :direct) (confidence 100)
                             (store (ensure-store)))
  "Store a rich multi-sentence Verified Passage under TOPIC in the Source of Truth.
Updates both the primary passage store and the inverted keyword index."
  (let* ((clean-title (string-trim '(#\Space #\Tab #\Newline #\Return)
                                   (or title topic)))
         (clean-text  (string-trim '(#\Space #\Tab #\Newline #\Return) text))
         (slug        (canonical-passage-slug clean-title))
         (src-kw      (if (keywordp source)
                          source
                          (intern (string-upcase (princ-to-string source)) :keyword)))
         (eff-trust   (or trust (if verified 90 30)))
         (plist       (list :topic slug
                            :title clean-title
                            :text clean-text
                            :source src-kw
                            :url (or url "")
                            :trust eff-trust
                            :verified (not (null verified))
                            :consensus consensus
                            :confidence confidence
                            :timestamp (get-universal-time)))
         (toks        (remove-duplicates
                       (append (passage-tokens clean-title)
                               (passage-tokens slug)
                               (passage-tokens clean-text))
                       :test #'string=)))
    (when (zerop (length slug))
      (error "Passage topic cannot be empty."))
    (when (zerop (length clean-text))
      (error "Passage text cannot be empty."))
    (etypecase store
      (memory-store
       (let ((old (gethash slug (memory-store-passages store))))
         (store-delete-passage-tokens slug old store))
       (setf (gethash slug (memory-store-passages store)) plist)
       (dolist (tok toks)
         (pushnew slug (gethash tok (memory-store-passage-tok store)) :test #'string=)))
      (lmdb-store
       (with-store-txn (store :read-only nil)
         (let* ((txn (lmdb-store-active-txn store))
                (pdbi (lmdb-store-dbi-passages store))
                (tdbi (lmdb-store-dbi-passage-tok store))
                (skey (str->octets slug)))
           (multiple-value-bind (old-bytes found-p)
               (lmdb-get-bytes txn pdbi skey)
             (when found-p
               (store-delete-passage-tokens slug (deserialize-passage old-bytes) store)))
           (lmdb-put-bytes txn pdbi skey (serialize-passage plist))
           (dolist (tok toks)
             (lmdb-put-bytes txn tdbi (make-passage-tok-key tok slug) +empty-octets+))))))
    (sync-passage-vector-upsert slug clean-title clean-text)
    plist))

(defun forget-passage (topic &optional (store (ensure-store)))
  "Delete the passage stored under TOPIC (or its canonical slug). Returns T if removed."
  (let ((slug (canonical-passage-slug topic)))
    (when (zerop (length slug))
      (return-from forget-passage nil))
    (etypecase store
      (memory-store
       (let ((old (gethash slug (memory-store-passages store))))
         (when old
           (store-delete-passage-tokens slug old store)
           (remhash slug (memory-store-passages store))
           t)))
      (lmdb-store
       (let ((deleted-p
               (with-store-txn (store :read-only nil)
                 (let* ((txn (lmdb-store-active-txn store))
                        (pdbi (lmdb-store-dbi-passages store))
                        (skey (str->octets slug)))
                   (multiple-value-bind (old-bytes found-p)
                       (lmdb-get-bytes txn pdbi skey)
                     (when found-p
                       (store-delete-passage-tokens slug (deserialize-passage old-bytes) store)
                       (lmdb-del-bytes txn pdbi skey)
                       t))))))
         (when deleted-p
           (sync-passage-vector-delete slug)
           t))))))

(defun passage-count (&optional (store (ensure-store)))
  "O(1) count of stored Verified Passages."
  (etypecase store
    (memory-store (hash-table-count (memory-store-passages store)))
    (lmdb-store
     (with-store-txn (store :read-only t)
       (lmdb-dbi-count (lmdb-store-active-txn store)
                       (lmdb-store-dbi-passages store))))))

(defun list-passages (&key (limit 50) (store (ensure-store)))
  "Return up to LIMIT stored passage plists, sorted by title."
  (let ((out '()))
    (etypecase store
      (memory-store
       (maphash (lambda (_k v) (declare (ignore _k)) (push v out))
                (memory-store-passages store)))
      (lmdb-store
       (with-store-txn (store :read-only t)
         (block scan
           (lmdb-map-prefix-bytes
            (lmdb-store-active-txn store)
            (lmdb-store-dbi-passages store)
            +empty-octets+
            (lambda (_k v)
              (declare (ignore _k))
              (push (deserialize-passage v) out)
              (when (>= (length out) limit)
                (return-from scan))))))))
    (let ((sorted (sort out #'string< :key (lambda (p) (or (getf p :title) "")))))
      (subseq sorted 0 (min limit (length sorted))))))

(defun format-passage (p &key (stream t))
  "Pretty-print a Verified Passage with full provenance."
  (format stream "~&  [~A] ~A (source=~S, trust=~D~@[, ~A~]~@[, conf=~D%~])~%"
          (if (getf p :verified) "VERIFIED" "UNVERIFIED")
          (getf p :title)
          (getf p :source)
          (getf p :trust 0)
          (getf p :consensus)
          (getf p :confidence))
  (format stream "    ~A~%" (getf p :text))
  (when (plusp (length (or (getf p :url) "")))
    (format stream "    URL: ~A~%" (getf p :url))))

(defun passage-contains-subject-p (p required-toks)
  "Return T if passage P's title or text contains at least one token from REQUIRED-TOKS."
  (if (null required-toks)
      t
      (let ((ptoks (append (passage-tokens (getf p :title))
                           (passage-tokens (getf p :text)))))
        (some (lambda (rt)
                (some (lambda (pt)
                        (or (string= rt pt)
                            (and (>= (length rt) 4) (<= (length rt) (length pt))
                                 (string= rt pt :end2 (length rt)))))
                      ptoks))
              required-toks))))

(defun lookup (query &key (limit 3) (required nil) (stream nil) (store (ensure-store)))
  "Search the Local Verified Passage Store (< 1 ms, offline) using:
  1. Exact topic-slug lookup
  2. IDF-weighted inverted keyword index (rare subject words outweigh generic ones)
  3. Optional LLM REQUIRED main-subject gate (skips passages lacking the main subject)
  4. Hybrid semantic vector fusion."
  (let* ((q-slug    (canonical-passage-slug query))
         (q-toks    (passage-tokens query))
         (req-toks  (when (and required (plusp (length required)))
                      (passage-tokens required)))
         (total-docs (max 1 (passage-count store)))
         (tok-df    (make-hash-table :test #'equal))
         (kw-hits   (make-hash-table :test #'equal))
         (idf-hits  (make-hash-table :test #'equal))
         (vec-hits  (make-hash-table :test #'equal))
         (all-slugs (make-hash-table :test #'equal))
         (scored    '()))
    ;; Run optional semantic vector subprocess BEFORE opening the LMDB read txn!
    (when q-toks
      (dolist (pair (query-passage-vectors (format nil "~{~A~^ ~}" q-toks) :limit (* limit 2)))
        (let ((vslug (car pair))
              (vscore (cdr pair)))
          (when (and (stringp vslug) (numberp vscore) (>= vscore 35))
            (setf (gethash vslug vec-hits) vscore
                  (gethash vslug all-slugs) t)))))
    (with-store-txn (store :read-only t)
      ;; 1. Exact slug hit gets a big boost
      (when (plusp (length q-slug))
        (let ((exact (store-get-passage q-slug store)))
          (when exact
            (setf (gethash q-slug kw-hits) (+ 100 (length q-toks))
                  (gethash q-slug idf-hits) 100.0
                  (gethash q-slug all-slugs) t))))
      ;; 2. Inverted keyword index scan + document-frequency (DF) counting for IDF
      (when q-toks
        (let ((tok-slugs (make-hash-table :test #'equal)))
          (etypecase store
            (memory-store
             (dolist (tok q-toks)
               (let ((slugs (gethash tok (memory-store-passage-tok store))))
                 (setf (gethash tok tok-slugs) slugs
                       (gethash tok tok-df) (length slugs)))))
            (lmdb-store
             (let ((txn (lmdb-store-active-txn store))
                   (tdbi (lmdb-store-dbi-passage-tok store)))
               (dolist (tok q-toks)
                 (let* ((prefix (make-passage-tok-prefix tok))
                        (plen (length prefix))
                        (slugs '()))
                   (lmdb-map-prefix-bytes
                    txn tdbi prefix
                    (lambda (k _v)
                      (declare (ignore _v))
                      (push (sb-ext:octets-to-string
                             (subseq k plen) :external-format :utf-8)
                            slugs)))
                   (setf (gethash tok tok-slugs) slugs
                         (gethash tok tok-df) (length slugs)))))))
          ;; Compute IDF weight per token: rare subject words score much higher than common words
          (dolist (tok q-toks)
            (let* ((df (gethash tok tok-df 0))
                   (idf (log (/ (+ total-docs 1.0) (+ df 1.0)))))
              (dolist (slug (gethash tok tok-slugs))
                (incf (gethash slug kw-hits 0) 10)
                (incf (gethash slug idf-hits 0.0) (* 10.0 (max 0.2 idf)))
                (setf (gethash slug all-slugs) t))))))
      ;; 2b. IDF Anchor Guard: if no explicit REQUIRED was given and ALL query tokens
      ;;     are missing except very common words (>25% of corpus), skip false hits.
      (let* ((rarest-tok (when q-toks
                           (first (sort (copy-list q-toks) #'<
                                        :key (lambda (tk) (gethash tk tok-df 0))))))
             (rarest-df  (if rarest-tok (gethash rarest-tok tok-df 0) 0)))
        ;; 3. Materialize, enforce main-subject gate, and rank
        (maphash
         (lambda (slug _present)
           (declare (ignore _present))
           (let ((p (store-get-passage slug store)))
             (when (and p (passage-contains-subject-p p req-toks))
               ;; If no explicit req-toks and total-docs >= 10 and rarest token has DF=0,
               ;; require a strong vector match (>= 45) rather than common-word overlap.
               (let* ((kw-score (gethash slug kw-hits 0))
                      (idf-sc   (round (gethash slug idf-hits 0.0)))
                      (v-score  (gethash slug vec-hits 0))
                      (title-toks (passage-tokens (getf p :title)))
                      (title-hits (count-if (lambda (t1) (member t1 title-toks :test #'string=))
                                            q-toks))
                      (min-needed (if (<= (length q-toks) 1) 1 (ceiling (length q-toks) 2)))
                      (matched-toks (floor kw-score 10))
                      (missing-anchor-p (and (null req-toks)
                                             (>= total-docs 10)
                                             (zerop rarest-df)
                                             (< v-score 45))))
                 (when (and (not missing-anchor-p)
                            (or (>= kw-score 100)
                                (>= matched-toks min-needed)
                                (>= v-score 35)))
                   (push (cons (+ idf-sc
                                  (floor (* v-score 4) 5)
                                  (* title-hits 15)
                                  (floor (getf p :trust 0) 10))
                               p)
                         scored))))))
         all-slugs)))
    (setf scored (sort scored #'> :key #'car))
    (let ((results (mapcar #'cdr (subseq scored 0 (min limit (length scored))))))
      (when stream
        (if results
            (progn
              (format stream "~&[Local Verified Passages] (~D match~:[es~;~]):~%"
                      (length results) (= (length results) 1))
              (dolist (p results)
                (format-passage p :stream stream)))
            (format stream "~&No local verified passages matched ~S.~%" query)))
      results)))
