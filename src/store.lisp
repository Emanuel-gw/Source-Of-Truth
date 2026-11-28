;;;; ==========================================================================
;;;; src/store.lisp
;;;;
;;;; Pluggable, SPO/POS/OSP-indexed Triple & Belief Store Protocol (v4.0).
;;;;
;;;; Key v4.0 Compact Billion-Scale Upgrades:
;;;;   1. Zero-Dictionary Q<N> / P<N> Bit-Tagging:
;;;;      Top 2 bits of every 64-bit ID encode the atom type:
;;;;        00 + N  -> Wikidata Entity Q<N>   (ZERO dictionary storage/lookup!)
;;;;        01 + N  -> Wikidata Property P<N> (ZERO dictionary storage/lookup!)
;;;;        10 + ID -> Custom symbol/number in dict-s2i / dict-i2s
;;;;   2. 2-Byte Binary Provenance:
;;;;      Timeless single-source base beliefs (e.g. :WIKIDATA) pack into just
;;;;      2 bytes #(1 <src-code>) instead of 52-byte ASCII S-expressions!
;;;;   3. Dedicated Label Store (labels-i2l + labels-l2i):
;;;;      (Entity LABEL Name) facts live in a tiny dedicated 2-table label DB
;;;;      instead of bloating all 3 triple B+trees, while remaining 100%
;;;;      transparent to ASK, TELL, FIND-ENTITY, and INSPECT!
;;;; ==========================================================================

(in-package #:source-of-truth)

;;; --------------------------------------------------------------------------
;;; 64-bit Big-Endian Integer & Tagging Constants
;;; --------------------------------------------------------------------------

(defparameter +empty-octets+ (make-array 0 :element-type '(unsigned-byte 8))
  "Reusable zero-length octet vector for index-only LMDB values.")

(defconstant +tag-shift+ 62)
(defconstant +tag-qid+   0) ; 00... -> Wikidata Q<N>
(defconstant +tag-pid+   1) ; 01... -> Wikidata P<N>
(defconstant +tag-dict+  2) ; 10... -> Custom dictionary entry
(defconstant +payload-mask+ #x3FFFFFFFFFFFFFFF)

(defparameter +compact-prov-magic+ 1
  "First byte #x01 marks a 2-byte compact binary provenance value.")

(defparameter +compact-sources+
  '((:wikidata    . 1)
    (:wikipedia   . 2)
    (:user        . 3)
    (:ontology    . 4)
    (:observation . 5)
    (:sensor      . 6)
    (:axiom       . 7)
    (:iau         . 8))
  "Mapping between common source keywords and 1-byte compact provenance codes.")

(defun encode-u64-be (n &optional (buf (make-array 8 :element-type '(unsigned-byte 8)))
                                  (offset 0))
  "Write unsigned 64-bit integer N into BUF starting at OFFSET in big-endian."
  (setf (aref buf (+ offset 0)) (ldb (byte 8 56) n)
        (aref buf (+ offset 1)) (ldb (byte 8 48) n)
        (aref buf (+ offset 2)) (ldb (byte 8 40) n)
        (aref buf (+ offset 3)) (ldb (byte 8 32) n)
        (aref buf (+ offset 4)) (ldb (byte 8 24) n)
        (aref buf (+ offset 5)) (ldb (byte 8 16) n)
        (aref buf (+ offset 6)) (ldb (byte 8 8)  n)
        (aref buf (+ offset 7)) (ldb (byte 8 0)  n))
  buf)

(defun decode-u64-be (buf &optional (offset 0))
  "Read an unsigned 64-bit big-endian integer from BUF starting at OFFSET."
  (logior (ash (aref buf (+ offset 0)) 56)
          (ash (aref buf (+ offset 1)) 48)
          (ash (aref buf (+ offset 2)) 40)
          (ash (aref buf (+ offset 3)) 32)
          (ash (aref buf (+ offset 4)) 24)
          (ash (aref buf (+ offset 5)) 16)
          (ash (aref buf (+ offset 6)) 8)
          (aref buf (+ offset 7))))

(defun make-u64-key-1 (a)
  (encode-u64-be a (make-array 8 :element-type '(unsigned-byte 8)) 0))

(defun make-u64-key-2 (a b)
  (let ((buf (make-array 16 :element-type '(unsigned-byte 8))))
    (encode-u64-be a buf 0)
    (encode-u64-be b buf 8)
    buf))

(defun make-u64-key-3 (a b c)
  (let ((buf (make-array 24 :element-type '(unsigned-byte 8))))
    (encode-u64-be a buf 0)
    (encode-u64-be b buf 8)
    (encode-u64-be c buf 16)
    buf))

(defun parse-direct-tagged-id (str)
  "If STR is a bare Wikidata ID like \"Q31\" or \"P31\", compute its 64-bit
tagged integer directly on the fly (ZERO dictionary storage or lookup!).
Returns tagged uint64 or NIL if STR needs the custom dictionary."
  (let ((len (length str)))
    (when (and (>= len 2) (<= len 18))
      (let ((c0 (char str 0)))
        (when (or (char= c0 #\Q) (char= c0 #\P))
          (when (loop for i from 1 below len
                      always (digit-char-p (char str i)))
            (let ((n (parse-integer str :start 1)))
              (when (<= n +payload-mask+)
                (logior (ash (if (char= c0 #\Q) +tag-qid+ +tag-pid+) +tag-shift+)
                        n)))))))))

(defun encode-atom (atom)
  "Encode an atom into a canonical printable string."
  (with-standard-io-syntax
    (let ((*package* (find-package '#:source-of-truth)))
      (prin1-to-string atom))))

(defun decode-atom (str)
  "Decode a canonical string back into a Lisp atom."
  (with-standard-io-syntax
    (let ((*read-eval* nil)
          (*package* (find-package '#:source-of-truth)))
      (read-from-string str))))

;;; --------------------------------------------------------------------------
;;; Compact 2-Byte Binary Provenance & Full Provenance Serialization
;;; --------------------------------------------------------------------------

(defun make-compact-provenance-bytes (source)
  "Return a 2-byte binary provenance vector for common timeless :TOLD sources,
or NIL if SOURCE is not in +COMPACT-SOURCES+."
  (let ((code (cdr (assoc source +compact-sources+))))
    (when code
      (let ((buf (make-array 2 :element-type '(unsigned-byte 8))))
        (setf (aref buf 0) +compact-prov-magic+
              (aref buf 1) code)
        buf))))

(defun serialize-belief (belief-obj)
  "Serialize BELIEF-OBJ into compact 2-byte binary provenance whenever possible,
falling back to full S-expression serialization for derived/temporal/multi-just
beliefs."
  (let ((justs (belief-justifications belief-obj)))
    (when (and (= (length justs) 1)
               (let ((j (first justs)))
                 (and (eq (justification-kind j) :told)
                      (null (justification-valid-from j))
                      (null (justification-valid-to j)))))
      (let ((compact (make-compact-provenance-bytes
                      (justification-source (first justs)))))
        (when compact
          (return-from serialize-belief compact))))
    (str->octets
     (with-standard-io-syntax
       (let ((*package* (find-package '#:source-of-truth)))
         (prin1-to-string
          (mapcar (lambda (j)
                    (list (justification-kind j)
                          (justification-source j)
                          (justification-rule j)
                          (justification-premises j)
                          (justification-assumptions j)
                          (justification-timestamp j)
                          (justification-valid-from j)
                          (justification-valid-to j)))
                  justs)))))))

(defun deserialize-belief (triple val-bytes)
  "Deserialize a BELIEF struct for TRIPLE from either 2-byte compact binary
provenance or full S-expression UTF-8 bytes."
  (if (and (= (length val-bytes) 2)
           (= (aref val-bytes 0) +compact-prov-magic+))
      (let* ((code (aref val-bytes 1))
             (src (or (car (rassoc code +compact-sources+)) :unknown)))
        (make-belief
         :triple triple
         :justifications
         (list (make-justification :kind :told :source src :timestamp 0))))
      (with-standard-io-syntax
        (let* ((*read-eval* nil)
               (*package* (find-package '#:source-of-truth))
               (val-str (sb-ext:octets-to-string val-bytes :external-format :utf-8))
               (raw (read-from-string val-str)))
          (make-belief
           :triple triple
           :justifications
           (mapcar (lambda (entry)
                     (make-justification :kind        (nth 0 entry)
                                         :source      (nth 1 entry)
                                         :rule        (nth 2 entry)
                                         :premises    (nth 3 entry)
                                         :assumptions (nth 4 entry)
                                         :timestamp   (nth 5 entry)
                                         :valid-from  (nth 6 entry)
                                         :valid-to    (nth 7 entry)))
                   raw))))))

;;; --------------------------------------------------------------------------
;;; Store Structs: MEMORY-STORE and LMDB-STORE (v4.0)
;;; --------------------------------------------------------------------------

(defstruct memory-store
  "In-memory triple store with O(1) S, P, O indexes + dedicated label & passage maps."
  (beliefs     (make-hash-table :test #'equal))
  (by-s        (make-hash-table :test #'equal))
  (by-p        (make-hash-table :test #'equal))
  (by-o        (make-hash-table :test #'equal))
  (labels-i2l  (make-hash-table :test #'equal)) ; entity -> list of label atoms
  (labels-l2i  (make-hash-table :test #'equal)) ; label  -> list of entity atoms
  (passages    (make-hash-table :test #'equal)) ; slug   -> passage plist
  (passage-tok (make-hash-table :test #'equal))) ; token  -> list of slugs

(defstruct lmdb-store
  "LMDB-backed billion-scale store with:
  - Zero-dictionary Q<N>/P<N> 64-bit bit-tagging
  - Fixed 24-byte SPO/POS/OSP B+tree keys + 2-byte compact binary provenance
  - Dedicated Label DB (labels-i2l + labels-l2i)
  - Verified Passage Store (passages + passage-tok inverted keyword index)"
  (path            nil)
  (env             nil)
  (dbi-spo         0 :type integer)
  (dbi-pos         0 :type integer)
  (dbi-osp         0 :type integer)
  (dbi-meta        0 :type integer)
  (dbi-dict-s2i    0 :type integer)
  (dbi-dict-i2s    0 :type integer)
  (dbi-labels-i2l  0 :type integer)
  (dbi-labels-l2i  0 :type integer)
  (dbi-passages    0 :type integer)
  (dbi-passage-tok 0 :type integer)
  (s2i-cache          (make-hash-table :test #'equal))
  (i2s-cache          (make-hash-table :test #'eql))
  (next-id            1 :type integer)
  (active-txn         nil)
  (active-txn-rdonly  nil))

(defun ensure-store ()
  "Return the active *STORE*, initializing a MEMORY-STORE if none is open."
  (unless *store*
    (setf *store* (make-memory-store)))
  *store*)

(defun label-predicate-p (p)
  "Return T if P is the canonical LABEL predicate."
  (and (symbolp p) (string= (symbol-name p) "LABEL")))

;;; --------------------------------------------------------------------------
;;; LMDB Open / Close / Transactions
;;; --------------------------------------------------------------------------

(defun open-lmdb-store (dir &key (map-size (* 256 1024 1024 1024)) (nosync nil))
  "Open or create a v4.0 64-bit LMDB-STORE at DIR.
Default MAP-SIZE is 256 GiB of virtual address space (uses zero physical RAM
or disk beyond actual written pages, and accommodates full Wikidata cleanly)."
  (let ((env (lmdb-open-env dir :map-size map-size :max-dbs 16 :nosync nosync))
        (txn nil)
        (txn-closed nil)
        (store-ready nil))
    (unwind-protect
         (progn
           (setf txn (lmdb-begin-txn env :read-only nil))
           (let* ((spo  (lmdb-open-dbi txn "spo64"))
                  (pos  (lmdb-open-dbi txn "pos64"))
                  (osp  (lmdb-open-dbi txn "osp64"))
                  (meta (lmdb-open-dbi txn "meta"))
                  (s2i  (lmdb-open-dbi txn "dict-s2i"))
                  (i2s  (lmdb-open-dbi txn "dict-i2s"))
                  (li2l (lmdb-open-dbi txn "labels-i2l"))
                  (ll2i (lmdb-open-dbi txn "labels-l2i"))
                  (pass (lmdb-open-dbi txn "passages"))
                  (ptok (lmdb-open-dbi txn "passage-tok"))
                  (next-id (multiple-value-bind (val found-p)
                               (lmdb-get-str txn meta "dict-next-id")
                             (if found-p (parse-integer val) 1))))
             ;; Mark closed BEFORE mdb_txn_commit: liblmdb ALWAYS frees txn even on error!
             (setf txn-closed t)
             (lmdb-commit-txn txn)
             (setf store-ready t)
             (make-lmdb-store :path dir
                              :env env
                              :dbi-spo spo
                              :dbi-pos pos
                              :dbi-osp osp
                              :dbi-meta meta
                              :dbi-dict-s2i s2i
                              :dbi-dict-i2s i2s
                              :dbi-labels-i2l li2l
                              :dbi-labels-l2i ll2i
                              :dbi-passages pass
                              :dbi-passage-tok ptok
                              :next-id next-id)))
      (when (and txn (not txn-closed))
        (lmdb-abort-txn txn))
      (unless store-ready
        (lmdb-close-env env)))))

(defun close-lmdb-store (store)
  "Safely close an LMDB-STORE."
  (when (and (lmdb-store-p store) (lmdb-store-env store))
    (lmdb-close-env (lmdb-store-env store))
    (setf (lmdb-store-env store) nil))
  t)

(defmacro with-store-txn ((store-expr &key (read-only nil)) &body body)
  "Execute BODY inside an LMDB transaction if STORE-EXPR is an LMDB-STORE.
Safe against liblmdb commit-error double-free, read-only->write nesting, and
aborted dictionary cache poisoning."
  (let ((s-var (gensym "STORE-"))
        (txn-var (gensym "TXN-"))
        (closed-var (gensym "CLOSED-"))
        (committed-var (gensym "COMMITTED-"))
        (saved-next-id (gensym "NEXTID-"))
        (ro-var (gensym "RO-")))
    `(let ((,s-var ,store-expr)
           (,ro-var ,read-only))
       (cond
         ((and (lmdb-store-p ,s-var)
               (null (lmdb-store-active-txn ,s-var)))
          (let ((,txn-var (lmdb-begin-txn (lmdb-store-env ,s-var) :read-only ,ro-var))
                (,closed-var nil)
                (,committed-var nil)
                (,saved-next-id (lmdb-store-next-id ,s-var)))
            (setf (lmdb-store-active-txn ,s-var) ,txn-var
                  (lmdb-store-active-txn-rdonly ,s-var) ,ro-var)
            (unwind-protect
                 (multiple-value-prog1
                     (progn ,@body)
                   ;; Mark closed BEFORE commit/abort: mdb_txn_commit ALWAYS frees txn!
                   (setf ,closed-var t)
                   (if ,ro-var
                       (lmdb-abort-txn ,txn-var)
                       (lmdb-commit-txn ,txn-var))
                   (setf ,committed-var t))
              (setf (lmdb-store-active-txn ,s-var) nil
                    (lmdb-store-active-txn-rdonly ,s-var) nil)
              (unless ,closed-var
                (lmdb-abort-txn ,txn-var))
              ;; Roll back in-memory dict cache & next-id if a write txn aborted
              (when (and (not ,ro-var) (not ,committed-var))
                (clrhash (lmdb-store-s2i-cache ,s-var))
                (clrhash (lmdb-store-i2s-cache ,s-var))
                (setf (lmdb-store-next-id ,s-var) ,saved-next-id)))))
         ((and (lmdb-store-p ,s-var)
               (not ,ro-var)
               (lmdb-store-active-txn-rdonly ,s-var))
          (error "Cannot open a write LMDB transaction inside an active read-only transaction."))
         (t
          (progn ,@body))))))

;;; --------------------------------------------------------------------------
;;; 64-bit Tagged Dictionary Operations (Zero-Dict for Q<N> & P<N>!)
;;; --------------------------------------------------------------------------

(defparameter *dict-cache-limit* 250000
  "Maximum entries in the in-memory LMDB dictionary cache to keep RAM O(1).")

(defun dict-cache-put (store key-str id atom)
  (when (>= (hash-table-count (lmdb-store-s2i-cache store)) *dict-cache-limit*)
    (clrhash (lmdb-store-s2i-cache store))
    (clrhash (lmdb-store-i2s-cache store)))
  (setf (gethash key-str (lmdb-store-s2i-cache store)) id)
  (when atom
    (setf (gethash id (lmdb-store-i2s-cache store)) atom)))

(defun dict-lookup-str-id (store key-str)
  "Look up 64-bit ID for KEY-STR: instant bit-math for Q<N>/P<N>, else dict."
  (or (parse-direct-tagged-id key-str)
      (gethash key-str (lmdb-store-s2i-cache store))
      (multiple-value-bind (val-bytes found-p)
          (lmdb-get-bytes (lmdb-store-active-txn store)
                          (lmdb-store-dbi-dict-s2i store)
                          (str->octets key-str))
        (when found-p
          (let ((id (decode-u64-be val-bytes 0)))
            (dict-cache-put store key-str id nil)
            id)))))

(defun dict-intern-str-id (store key-str)
  "Zero-intern 64-bit ID allocation:
  - Q<N> / P<N> -> computed on the fly in 0 bytes of dictionary!
  - Other strings -> interned into dict-s2i/dict-i2s with tag #b10."
  (or (parse-direct-tagged-id key-str)
      (gethash key-str (lmdb-store-s2i-cache store))
      (let ((txn (lmdb-store-active-txn store))
            (key-bytes (str->octets key-str)))
        (multiple-value-bind (val-bytes found-p)
            (lmdb-get-bytes txn (lmdb-store-dbi-dict-s2i store) key-bytes)
          (if found-p
              (let ((id (decode-u64-be val-bytes 0)))
                (dict-cache-put store key-str id nil)
                id)
              (let* ((raw-id (lmdb-store-next-id store))
                     (id (logior (ash +tag-dict+ +tag-shift+) raw-id))
                     (id-bytes (encode-u64-be id)))
                (incf (lmdb-store-next-id store))
                (lmdb-put-bytes txn (lmdb-store-dbi-dict-s2i store) key-bytes id-bytes)
                (lmdb-put-bytes txn (lmdb-store-dbi-dict-i2s store) id-bytes key-bytes)
                (dict-cache-put store key-str id nil)
                id))))))

(defun dict-lookup-id (store atom)
  (dict-lookup-str-id store (encode-atom atom)))

(defun dict-intern-id (store atom)
  (let* ((key-str (encode-atom atom))
         (direct (parse-direct-tagged-id key-str)))
    (if direct
        direct
        (let ((id (dict-intern-str-id store key-str)))
          (lmdb-put-str (lmdb-store-active-txn store)
                        (lmdb-store-dbi-meta store)
                        "dict-next-id"
                        (princ-to-string (lmdb-store-next-id store)))
          id))))

(defun dict-resolve-id (store id)
  "Resolve a 64-bit tagged ID back to its canonical Lisp atom:
  - Tag 00 -> Q<payload> (computed on the fly, zero LMDB read!)
  - Tag 01 -> P<payload> (computed on the fly, zero LMDB read!)
  - Tag 10 -> lookup in dict-i2s."
  (let ((tag (ash id (- +tag-shift+)))
        (payload (logand id +payload-mask+)))
    (cond
      ((= tag +tag-qid+)
       (intern (format nil "Q~D" payload) (find-package '#:source-of-truth)))
      ((= tag +tag-pid+)
       (intern (format nil "P~D" payload) (find-package '#:source-of-truth)))
      (t
       (multiple-value-bind (cached found-p)
           (gethash id (lmdb-store-i2s-cache store))
         (when found-p
           (return-from dict-resolve-id cached)))
       (multiple-value-bind (val-bytes found-p)
           (lmdb-get-bytes (lmdb-store-active-txn store)
                           (lmdb-store-dbi-dict-i2s store)
                           (encode-u64-be id))
         (unless found-p
           (error "Corrupt LMDB dictionary: unknown ID ~D" id))
         (let* ((str (sb-ext:octets-to-string val-bytes :external-format :utf-8))
                (atom (decode-atom str)))
           (dict-cache-put store str id atom)
           atom))))))

(defun decode-spo64 (store kbytes)
  (list (dict-resolve-id store (decode-u64-be kbytes 0))
        (dict-resolve-id store (decode-u64-be kbytes 8))
        (dict-resolve-id store (decode-u64-be kbytes 16))))

(defun decode-pos64 (store kbytes)
  (list (dict-resolve-id store (decode-u64-be kbytes 16))
        (dict-resolve-id store (decode-u64-be kbytes 0))
        (dict-resolve-id store (decode-u64-be kbytes 8))))

(defun decode-osp64 (store kbytes)
  (list (dict-resolve-id store (decode-u64-be kbytes 8))
        (dict-resolve-id store (decode-u64-be kbytes 16))
        (dict-resolve-id store (decode-u64-be kbytes 0))))

;;; --------------------------------------------------------------------------
;;; Dedicated Label Store Helpers (Zero Triple-Graph Bloat!)
;;; --------------------------------------------------------------------------

(defun make-l2i-key (label-str entity-id)
  "Build binary key: <utf8(label-str)> + #x1F + <8-byte big-endian entity-id>."
  (let* ((lbytes (str->octets label-str))
         (llen (length lbytes))
         (buf (make-array (+ llen 9) :element-type '(unsigned-byte 8))))
    (replace buf lbytes)
    (setf (aref buf llen) 31)
    (encode-u64-be entity-id buf (1+ llen))
    buf))

(defun make-l2i-prefix (label-str)
  "Build binary prefix: <utf8(label-str)> + #x1F."
  (let* ((lbytes (str->octets label-str))
         (llen (length lbytes))
         (buf (make-array (1+ llen) :element-type '(unsigned-byte 8))))
    (replace buf lbytes)
    (setf (aref buf llen) 31)
    buf))

(defun store-put-raw-label (store entity-str label-str)
  "Fast-path zero-intern LMDB label insert (inside active WITH-STORE-TXN).
Stores entity-id -> label-str in labels-i2l and label-str + entity-id in
labels-l2i — ~20 bytes total instead of 290 bytes across 3 triple B+trees!"
  (let ((txn (lmdb-store-active-txn store))
        (eid (dict-intern-str-id store entity-str)))
    (lmdb-put-bytes txn (lmdb-store-dbi-labels-i2l store)
                    (make-u64-key-1 eid) (str->octets label-str))
    (lmdb-put-bytes txn (lmdb-store-dbi-labels-l2i store)
                    (make-l2i-key label-str eid) +empty-octets+)))

(defun store-put-raw-triple (store s-str p-str o-str val-bytes)
  "Fast-path zero-intern LMDB insert for bulk streaming imports.
Routes LABEL triples into the dedicated compact Label DB automatically!"
  (if (string= p-str "LABEL")
      (store-put-raw-label store s-str o-str)
      (let ((txn (lmdb-store-active-txn store))
            (sid (dict-intern-str-id store s-str))
            (pid (dict-intern-str-id store p-str))
            (oid (dict-intern-str-id store o-str)))
        (lmdb-put-bytes txn (lmdb-store-dbi-spo store)
                        (make-u64-key-3 sid pid oid) val-bytes)
        (lmdb-put-bytes txn (lmdb-store-dbi-pos store)
                        (make-u64-key-3 pid oid sid) +empty-octets+)
        (lmdb-put-bytes txn (lmdb-store-dbi-osp store)
                        (make-u64-key-3 oid sid pid) +empty-octets+))))

(defun store-put-label (entity label &optional (store (ensure-store)))
  "Store (ENTITY LABEL LABEL) in the dedicated Label DB."
  (etypecase store
    (memory-store
     (pushnew label (gethash entity (memory-store-labels-i2l store)) :test #'equal)
     (pushnew entity (gethash label (memory-store-labels-l2i store)) :test #'equal))
    (lmdb-store
     (with-store-txn (store :read-only nil)
       (let ((txn (lmdb-store-active-txn store))
             (eid (dict-intern-id store entity))
             (lstr (encode-atom label)))
         ;; Clean up previous labels-l2i entry on overwrite to prevent phantom hits
         (multiple-value-bind (old-bytes found-p)
             (lmdb-get-bytes txn (lmdb-store-dbi-labels-i2l store) (make-u64-key-1 eid))
           (when found-p
             (let ((old-lstr (sb-ext:octets-to-string old-bytes :external-format :utf-8)))
               (unless (string= old-lstr lstr)
                 (lmdb-del-bytes txn (lmdb-store-dbi-labels-l2i store)
                                 (make-l2i-key old-lstr eid))))))
         (lmdb-put-bytes txn (lmdb-store-dbi-labels-i2l store)
                         (make-u64-key-1 eid) (str->octets lstr))
         (lmdb-put-bytes txn (lmdb-store-dbi-labels-l2i store)
                         (make-l2i-key lstr eid) +empty-octets+)))))
  t)

(defun store-delete-label (entity label &optional (store (ensure-store)))
  "Remove (ENTITY LABEL LABEL) from the dedicated Label DB."
  (etypecase store
    (memory-store
     (setf (gethash entity (memory-store-labels-i2l store))
           (remove label (gethash entity (memory-store-labels-i2l store)) :test #'equal))
     (setf (gethash label (memory-store-labels-l2i store))
           (remove entity (gethash label (memory-store-labels-l2i store)) :test #'equal)))
    (lmdb-store
     (with-store-txn (store :read-only nil)
       (let ((txn (lmdb-store-active-txn store))
             (eid (dict-lookup-id store entity))
             (lstr (encode-atom label)))
         (when eid
           (lmdb-del-bytes txn (lmdb-store-dbi-labels-i2l store) (make-u64-key-1 eid))
           (lmdb-del-bytes txn (lmdb-store-dbi-labels-l2i store) (make-l2i-key lstr eid)))))))
  t)

(defun store-query-labels (s o &optional (store (ensure-store)))
  "Query the dedicated Label DB for (S LABEL O) where S or O may be :ANY.
Returns a list of canonical (entity LABEL label) triples."
  (let ((label-sym (intern "LABEL" (find-package '#:source-of-truth)))
        (s-bound (not (eq s :any)))
        (o-bound (not (eq o :any))))
    (etypecase store
      (memory-store
       (cond
         ((and s-bound o-bound)
          (when (member o (gethash s (memory-store-labels-i2l store)) :test #'equal)
            (list (list s label-sym o))))
         (s-bound
          (mapcar (lambda (l) (list s label-sym l))
                  (gethash s (memory-store-labels-i2l store))))
         (o-bound
          (mapcar (lambda (e) (list e label-sym o))
                  (gethash o (memory-store-labels-l2i store))))
         (t
          (let ((res '()))
            (maphash (lambda (e ls)
                       (dolist (l ls) (push (list e label-sym l) res)))
                     (memory-store-labels-i2l store))
            res))))
      (lmdb-store
       (with-store-txn (store :read-only t)
         (let ((txn (lmdb-store-active-txn store))
               (res '()))
           (cond
             (s-bound
              (let ((eid (dict-lookup-id store s)))
                (when eid
                  (multiple-value-bind (vbytes found-p)
                      (lmdb-get-bytes txn (lmdb-store-dbi-labels-i2l store)
                                      (make-u64-key-1 eid))
                    (when found-p
                      (let ((lbl (decode-atom
                                  (sb-ext:octets-to-string vbytes :external-format :utf-8))))
                        (when (or (not o-bound) (equal lbl o))
                          (push (list s label-sym lbl) res))))))))
             (o-bound
              (let ((prefix (make-l2i-prefix (encode-atom o))))
                (lmdb-map-prefix-bytes
                 txn (lmdb-store-dbi-labels-l2i store) prefix
                 (lambda (k _v)
                   (declare (ignore _v))
                   (let* ((eid (decode-u64-be k (- (length k) 8)))
                          (ent (dict-resolve-id store eid)))
                     (push (list ent label-sym o) res))))))
             (t
              (lmdb-map-prefix-bytes
               txn (lmdb-store-dbi-labels-i2l store) +empty-octets+
               (lambda (k v)
                 (let ((ent (dict-resolve-id store (decode-u64-be k 0)))
                       (lbl (decode-atom
                             (sb-ext:octets-to-string v :external-format :utf-8))))
                   (push (list ent label-sym lbl) res))))))
           (nreverse res)))))))

;;; --------------------------------------------------------------------------
;;; Memory-Store Index Helpers
;;; --------------------------------------------------------------------------

(defun mem-index-add (index-ht key triple)
  (let ((bucket (gethash key index-ht)))
    (unless bucket
      (setf bucket (make-hash-table :test #'equal)
            (gethash key index-ht) bucket))
    (setf (gethash triple bucket) t)))

(defun mem-index-del (index-ht key triple)
  (let ((bucket (gethash key index-ht)))
    (when bucket
      (remhash triple bucket)
      (when (zerop (hash-table-count bucket))
        (remhash key index-ht)))))

(defun mem-bucket-triples (index-ht key)
  (let ((bucket (gethash key index-ht))
        (res '()))
    (when bucket
      (maphash (lambda (tr _v) (declare (ignore _v)) (push tr res)) bucket))
    res))

;;; --------------------------------------------------------------------------
;;; Unified Store Protocol
;;; --------------------------------------------------------------------------

(defun store-get-belief (triple &optional (store (ensure-store)))
  "Return the BELIEF struct for TRIPLE, or NIL if not present.
Transparently synthesizes a BELIEF for entries in the dedicated Label DB."
  (when (label-predicate-p (second triple))
    (when (store-query-labels (first triple) (third triple) store)
      (return-from store-get-belief
        (make-belief :triple triple
                     :justifications (list (make-justification :kind :told
                                                               :source :wikidata
                                                               :timestamp 0))))))
  (etypecase store
    (memory-store
     (gethash triple (memory-store-beliefs store)))
    (lmdb-store
     (with-store-txn (store :read-only t)
       (let ((sid (dict-lookup-id store (first triple)))
             (pid (dict-lookup-id store (second triple)))
             (oid (dict-lookup-id store (third triple))))
         (when (and sid pid oid)
           (multiple-value-bind (val-bytes found-p)
               (lmdb-get-bytes (lmdb-store-active-txn store)
                               (lmdb-store-dbi-spo store)
                               (make-u64-key-3 sid pid oid))
             (when found-p
               (deserialize-belief triple val-bytes)))))))))

(defun store-exists-p (triple &optional (store (ensure-store)))
  "Return T if TRIPLE exists in STORE (including the dedicated Label DB)."
  (when (label-predicate-p (second triple))
    (return-from store-exists-p
      (not (null (store-query-labels (first triple) (third triple) store)))))
  (etypecase store
    (memory-store
     (nth-value 1 (gethash triple (memory-store-beliefs store))))
    (lmdb-store
     (with-store-txn (store :read-only t)
       (let ((sid (dict-lookup-id store (first triple)))
             (pid (dict-lookup-id store (second triple)))
             (oid (dict-lookup-id store (third triple))))
         (and sid pid oid
              (nth-value 1 (lmdb-get-bytes (lmdb-store-active-txn store)
                                           (lmdb-store-dbi-spo store)
                                           (make-u64-key-3 sid pid oid)))))))))

(defun store-put-belief (triple belief-obj &optional (store (ensure-store)))
  "Insert or update TRIPLE -> BELIEF-OBJ (routing LABEL triples to the compact
Label DB, and all other triples to SPO/POS/OSP)."
  (let ((s (first triple))
        (p (second triple))
        (o (third triple)))
    (when (label-predicate-p p)
      (store-put-label s o store)
      (return-from store-put-belief belief-obj))
    (etypecase store
      (memory-store
       (unless (nth-value 1 (gethash triple (memory-store-beliefs store)))
         (mem-index-add (memory-store-by-s store) s triple)
         (mem-index-add (memory-store-by-p store) p triple)
         (mem-index-add (memory-store-by-o store) o triple))
       (setf (gethash triple (memory-store-beliefs store)) belief-obj))
      (lmdb-store
       (with-store-txn (store :read-only nil)
         (let ((txn (lmdb-store-active-txn store))
               (sid (dict-intern-id store s))
               (pid (dict-intern-id store p))
               (oid (dict-intern-id store o)))
           (lmdb-put-bytes txn (lmdb-store-dbi-spo store)
                           (make-u64-key-3 sid pid oid)
                           (serialize-belief belief-obj))
           (lmdb-put-bytes txn (lmdb-store-dbi-pos store)
                           (make-u64-key-3 pid oid sid)
                           +empty-octets+)
           (lmdb-put-bytes txn (lmdb-store-dbi-osp store)
                           (make-u64-key-3 oid sid pid)
                           +empty-octets+))))))
  belief-obj)

(defun store-delete-belief (triple &optional (store (ensure-store)))
  "Remove TRIPLE from STORE (or Label DB) and all indexes."
  (let ((s (first triple))
        (p (second triple))
        (o (third triple)))
    (when (label-predicate-p p)
      (return-from store-delete-belief (store-delete-label s o store)))
    (etypecase store
      (memory-store
       (when (remhash triple (memory-store-beliefs store))
         (mem-index-del (memory-store-by-s store) s triple)
         (mem-index-del (memory-store-by-p store) p triple)
         (mem-index-del (memory-store-by-o store) o triple)
         t))
      (lmdb-store
       (with-store-txn (store :read-only nil)
         (let ((txn (lmdb-store-active-txn store))
               (sid (dict-lookup-id store s))
               (pid (dict-lookup-id store p))
               (oid (dict-lookup-id store o)))
           (when (and sid pid oid)
             (lmdb-del-bytes txn (lmdb-store-dbi-pos store) (make-u64-key-3 pid oid sid))
             (lmdb-del-bytes txn (lmdb-store-dbi-osp store) (make-u64-key-3 oid sid pid))
             (lmdb-del-bytes txn (lmdb-store-dbi-spo store) (make-u64-key-3 sid pid oid)))))))))

(defun store-query-triples (s p o &optional (store (ensure-store)))
  "Indexed lookup of all triples matching (S P O), where :ANY is a wildcard.
Routes LABEL queries to the dedicated compact Label DB transparently."
  (when (label-predicate-p p)
    (return-from store-query-triples (store-query-labels s o store)))
  (let ((s-bound (not (eq s :any)))
        (p-bound (not (eq p :any)))
        (o-bound (not (eq o :any))))
    (when (and s-bound p-bound o-bound)
      (let ((tr (list s p o)))
        (return-from store-query-triples
          (if (store-exists-p tr store) (list tr) nil))))
    (let ((graph-results
            (etypecase store
              (memory-store
               (let ((candidates
                       (cond
                         ((and s-bound o-bound)
                          (let ((bs (gethash s (memory-store-by-s store)))
                                (bo (gethash o (memory-store-by-o store))))
                            (cond
                              ((or (null bs) (null bo)) nil)
                              ((<= (hash-table-count bs) (hash-table-count bo))
                               (mem-bucket-triples (memory-store-by-s store) s))
                              (t
                               (mem-bucket-triples (memory-store-by-o store) o)))))
                         (s-bound (mem-bucket-triples (memory-store-by-s store) s))
                         (o-bound (mem-bucket-triples (memory-store-by-o store) o))
                         (p-bound (mem-bucket-triples (memory-store-by-p store) p))
                         (t
                          (let ((all '()))
                            (maphash (lambda (tr _b) (declare (ignore _b)) (push tr all))
                                     (memory-store-beliefs store))
                            all)))))
                 (remove-if-not (lambda (tr)
                                  (and (or (not s-bound) (equal (first tr) s))
                                       (or (not p-bound) (equal (second tr) p))
                                       (or (not o-bound) (equal (third tr) o))))
                                candidates)))
              (lmdb-store
               (with-store-txn (store :read-only t)
                 (let* ((txn (lmdb-store-active-txn store))
                        (sid (when s-bound (dict-lookup-id store s)))
                        (pid (when p-bound (dict-lookup-id store p)))
                        (oid (when o-bound (dict-lookup-id store o)))
                        (results '()))
                   (unless (or (and s-bound (null sid))
                               (and p-bound (null pid))
                               (and o-bound (null oid)))
                     (cond
                       ((and s-bound p-bound)
                        (lmdb-map-prefix-bytes txn (lmdb-store-dbi-spo store)
                                               (make-u64-key-2 sid pid)
                                               (lambda (k _v)
                                                 (declare (ignore _v))
                                                 (push (decode-spo64 store k) results))))
                       ((and p-bound o-bound)
                        (lmdb-map-prefix-bytes txn (lmdb-store-dbi-pos store)
                                               (make-u64-key-2 pid oid)
                                               (lambda (k _v)
                                                 (declare (ignore _v))
                                                 (push (decode-pos64 store k) results))))
                       ((and s-bound o-bound)
                        (lmdb-map-prefix-bytes txn (lmdb-store-dbi-osp store)
                                               (make-u64-key-2 oid sid)
                                               (lambda (k _v)
                                                 (declare (ignore _v))
                                                 (push (decode-osp64 store k) results))))
                       (s-bound
                        (lmdb-map-prefix-bytes txn (lmdb-store-dbi-spo store)
                                               (make-u64-key-1 sid)
                                               (lambda (k _v)
                                                 (declare (ignore _v))
                                                 (push (decode-spo64 store k) results))))
                       (o-bound
                        (lmdb-map-prefix-bytes txn (lmdb-store-dbi-osp store)
                                               (make-u64-key-1 oid)
                                               (lambda (k _v)
                                                 (declare (ignore _v))
                                                 (push (decode-osp64 store k) results))))
                       (p-bound
                        (lmdb-map-prefix-bytes txn (lmdb-store-dbi-pos store)
                                               (make-u64-key-1 pid)
                                               (lambda (k _v)
                                                 (declare (ignore _v))
                                                 (push (decode-pos64 store k) results))))
                       (t
                        (lmdb-map-prefix-bytes txn (lmdb-store-dbi-spo store)
                                               +empty-octets+
                                               (lambda (k _v)
                                                 (declare (ignore _v))
                                                 (push (decode-spo64 store k) results))))))
                   (nreverse results)))))))
      ;; When predicate is :ANY (e.g. INSPECT), include matching labels too!
      (if (not p-bound)
          (append graph-results (store-query-labels s o store))
          graph-results))))

(defun store-belief-count (&optional (store (ensure-store)))
  "Return the number of graph beliefs in STORE in O(1) time (zero allocation)."
  (etypecase store
    (memory-store
     (hash-table-count (memory-store-beliefs store)))
    (lmdb-store
     (with-store-txn (store :read-only t)
       (lmdb-dbi-count (lmdb-store-active-txn store) (lmdb-store-dbi-spo store))))))

(defun store-label-count (&optional (store (ensure-store)))
  "Return the number of entries in the dedicated Label DB in O(1) time."
  (etypecase store
    (memory-store
     (hash-table-count (memory-store-labels-i2l store)))
    (lmdb-store
     (with-store-txn (store :read-only t)
       (lmdb-dbi-count (lmdb-store-active-txn store) (lmdb-store-dbi-labels-i2l store))))))

(defun store-any-triple-with-s-p (s &optional (store (ensure-store)))
  "O(log N) existence check: return T if S appears as subject of any triple."
  (etypecase store
    (memory-store
     (or (not (null (gethash s (memory-store-by-s store))))
         (not (null (gethash s (memory-store-labels-i2l store))))))
    (lmdb-store
     (with-store-txn (store :read-only t)
       (let ((sid (dict-lookup-id store s)))
         (when sid
           (let ((key (make-u64-key-1 sid))
                 (txn (lmdb-store-active-txn store)))
             (or (lmdb-prefix-exists-p txn (lmdb-store-dbi-spo store) key)
                 (nth-value 1 (lmdb-get-bytes txn (lmdb-store-dbi-labels-i2l store) key))))))))))

(defun store-any-triple-with-o-p (o &optional (store (ensure-store)))
  "O(log N) existence check: return T if O appears as object of any triple.
Avoids materializing millions of incoming edges on hub entities like Q5."
  (etypecase store
    (memory-store
     (not (null (gethash o (memory-store-by-o store)))))
    (lmdb-store
     (with-store-txn (store :read-only t)
       (let ((oid (dict-lookup-id store o)))
         (when oid
           (lmdb-prefix-exists-p (lmdb-store-active-txn store)
                                 (lmdb-store-dbi-osp store)
                                 (make-u64-key-1 oid))))))))

(defun store-map-beliefs (fn &optional (store (ensure-store)))
  "Stream (FN triple belief-obj) for every belief in STORE without
materializing all beliefs into RAM."
  (etypecase store
    (memory-store
     (maphash fn (memory-store-beliefs store)))
    (lmdb-store
     (with-store-txn (store :read-only t)
       (lmdb-map-prefix-bytes
        (lmdb-store-active-txn store)
        (lmdb-store-dbi-spo store)
        +empty-octets+
        (lambda (k v)
          (let ((tr (decode-spo64 store k)))
            (funcall fn tr (deserialize-belief tr v)))))))))

(defun store-clear (&optional (store (ensure-store)))
  "Remove all beliefs, indexes, labels, and dictionary entries from STORE."
  (etypecase store
    (memory-store
     (clrhash (memory-store-beliefs store))
     (clrhash (memory-store-by-s store))
     (clrhash (memory-store-by-p store))
     (clrhash (memory-store-by-o store))
     (clrhash (memory-store-labels-i2l store))
     (clrhash (memory-store-labels-l2i store)))
    (lmdb-store
     (with-store-txn (store :read-only nil)
       (let ((txn (lmdb-store-active-txn store)))
         (lmdb-empty-dbi txn (lmdb-store-dbi-spo store))
         (lmdb-empty-dbi txn (lmdb-store-dbi-pos store))
         (lmdb-empty-dbi txn (lmdb-store-dbi-osp store))
         (lmdb-empty-dbi txn (lmdb-store-dbi-meta store))
         (lmdb-empty-dbi txn (lmdb-store-dbi-dict-s2i store))
         (lmdb-empty-dbi txn (lmdb-store-dbi-dict-i2s store))
         (lmdb-empty-dbi txn (lmdb-store-dbi-labels-i2l store))
         (lmdb-empty-dbi txn (lmdb-store-dbi-labels-l2i store))))
     (clrhash (lmdb-store-s2i-cache store))
     (clrhash (lmdb-store-i2s-cache store))
     (setf (lmdb-store-next-id store) 1)))
  t)

(defun store-put-meta (key-str val-str &optional (store (ensure-store)))
  "Persist metadata into LMDB META DBI."
  (when (lmdb-store-p store)
    (with-store-txn (store :read-only nil)
      (lmdb-put-str (lmdb-store-active-txn store)
                    (lmdb-store-dbi-meta store)
                    key-str val-str)))
  t)

(defun store-get-meta (key-str &optional (store (ensure-store)))
  "Read metadata from LMDB META DBI. Returns (values val-str found-p)."
  (if (lmdb-store-p store)
      (with-store-txn (store :read-only t)
        (lmdb-get-str (lmdb-store-active-txn store)
                      (lmdb-store-dbi-meta store)
                      key-str))
      (values nil nil)))

(defun clear-all-state ()
  "Reset every table in the knowledge base (and clear the active store)."
  (store-clear (ensure-store))
  (clrhash *rules*)
  (clrhash *relations*)
  (clrhash *constraints*)
  (clrhash *suppressed*)
  (clrhash *assumptions-by-triple*)
  (setf *conflicts* '()
        *next-conflict-id* 1)
  t)
