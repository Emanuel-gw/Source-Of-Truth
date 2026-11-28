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

;; v5.0 Literal Store Binary Value Type Tags
(defconstant +lit-int+   1) ; UTF-8 signed integer -> Lisp INTEGER
(defconstant +lit-dec+   2) ; UTF-8 decimal        -> Lisp DOUBLE-FLOAT
(defconstant +lit-date+  3) ; UTF-8 ISO-8601 date  -> Lisp STRING ("1879-03-14")
(defconstant +lit-str+   4) ; UTF-8 string         -> Lisp STRING ("Cu")
(defconstant +lit-geo+   5) ; UTF-8 "lat, lon"     -> Lisp STRING
(defconstant +lit-uri+   6) ; UTF-8 external URL   -> Lisp STRING
(defconstant +lit-multi+ #xFF) ; Packed multi-value: [0xFF][u16-be len][tag][payload]...

(defun clamp-utf8-key-str (str max-bytes)
  "Clamp STR so its UTF-8 byte encoding is strictly <= MAX-BYTES (appending a
deterministic 9-byte hash suffix '-XXXXXXXX' when truncated). Prevents LMDB
MDB_BAD_VALSIZE (-30781) on multi-byte CJK/emoji keys."
  (let ((bytes (str->octets str)))
    (if (<= (length bytes) max-bytes)
        str
        (let* ((budget (max 1 (- max-bytes 9)))
               (end 0)
               (acc 0))
          (loop for i from 0 below (length str)
                for ch = (char str i)
                for code = (char-code ch)
                for clen = (cond ((< code #x80) 1)
                                 ((< code #x800) 2)
                                 ((< code #x10000) 3)
                                 (t 4))
                while (<= (+ acc clen) budget)
                do (incf acc clen)
                   (setf end (1+ i)))
          (format nil "~A-~8,'0X"
                  (subseq str 0 end)
                  (logand (sxhash str) #xFFFFFFFF))))))

(defun numbers-nearly-equal-p (a b)
  "Compare two Lisp numbers A and B, tolerating IEEE-754 single-float vs
double-float conversion rounding (e.g. 1.65f0 vs 1.65d0)."
  (cond
    ((= a b) t)
    ((or (typep a 'single-float) (typep b 'single-float))
     (let ((da (float a 1.0d0))
           (db (float b 1.0d0)))
       (<= (abs (- da db))
           (* 1.0d-6 (max 1.0d0 (abs da) (abs db))))))
    (t nil)))

(defun format-canonical-number (num)
  "Format NUM without Lisp exponent markers like 'd0' (e.g. 1.65d0 -> \"1.65\")
so it matches Wikidata decimal strings in lit-pos and lit-spo."
  (cond
    ((integerp num) (princ-to-string num))
    ((floatp num)
     (let* ((*read-default-float-format* (type-of num))
            (s (prin1-to-string num)))
       (if (and (> (length s) 2)
                (string= s ".0" :start1 (- (length s) 2)))
           (subseq s 0 (- (length s) 2))
           s)))
    (t (princ-to-string num))))

(defun literal-atom-equal-p (a b)
  "Compare two triple atoms A and B, supporting case-insensitive matching
between Lisp symbols (from unquoted shell/parser input like Cu or 1879-03-14)
and case-preserving literal strings (\"Cu\", \"1879-03-14\"), as well as numeric
equality across integers, single-floats, double-floats, and numeric strings/symbols."
  (cond
    ((equal a b) t)
    ((and (numberp a) (numberp b)) (numbers-nearly-equal-p a b))
    ((and (numberp a) (or (stringp b) (and (symbolp b) (not (keywordp b)))))
     (let ((parsed (parse-literal-decimal (if (stringp b) b (symbol-name b)))))
       (and (numberp parsed) (numbers-nearly-equal-p a parsed))))
    ((and (numberp b) (or (stringp a) (and (symbolp a) (not (keywordp a)))))
     (let ((parsed (parse-literal-decimal (if (stringp a) a (symbol-name a)))))
       (and (numberp parsed) (numbers-nearly-equal-p parsed b))))
    ((and (stringp a) (symbolp b) (not (keywordp b)))
     (string-equal a (symbol-name b)))
    ((and (symbolp a) (not (keywordp a)) (stringp b))
     (string-equal (symbol-name a) b))
    ((and (stringp a) (stringp b))
     (string-equal a b))
    (t nil)))

(defun triple-literal-equal-p (t1 t2)
  "Return T if two 3-element triples T1 and T2 match element-wise using LITERAL-ATOM-EQUAL-P."
  (and (= (length t1) 3) (= (length t2) 3)
       (equal (first t1) (first t2))
       (equal (second t1) (second t2))
       (literal-atom-equal-p (third t1) (third t2))))

(defun parse-literal-decimal (str)
  "Parse a UTF-8 decimal string like \"1.65\" or \"-273.15\" into a Lisp number
(integer if exact integer, else double-float; falls back to string if malformed)."
  (handler-case
      (let* ((clean (string-trim '(#\Space #\Tab #\+) str))
             (dot (position #\. clean))
             (exp (or (position #\e clean) (position #\E clean))))
        (if (and (null dot) (null exp))
            (parse-integer clean)
            (let ((*read-eval* nil)
                  (*read-default-float-format* 'double-float))
              (let ((val (read-from-string clean)))
                (if (numberp val) val str)))))
    (error () str)))

(defun encode-single-literal-bytes (tag payload-str)
  "Encode a single literal as [1-byte tag][UTF-8 payload bytes]."
  (let* ((pbytes (str->octets payload-str))
         (plen (length pbytes))
         (buf (make-array (1+ plen) :element-type '(unsigned-byte 8))))
    (setf (aref buf 0) tag)
    (replace buf pbytes :start1 1)
    buf))

(defun encode-multi-literal-bytes (tag-str-pairs)
  "Pack multiple (tag . payload-str) pairs into [0xFF][u16-be len][tag][payload]...
Clamps any individual entry exceeding 65535 bytes to prevent u16 overflow."
  (let* ((encoded (mapcar (lambda (pair)
                            (let ((raw (encode-single-literal-bytes (car pair) (cdr pair))))
                              (if (> (length raw) 65535)
                                  (subseq raw 0 65535)
                                  raw)))
                          tag-str-pairs))
         (total (1+ (reduce #'+ encoded :key (lambda (b) (+ 2 (length b))) :initial-value 0)))
         (buf (make-array total :element-type '(unsigned-byte 8)))
         (pos 1))
    (setf (aref buf 0) +lit-multi+)
    (dolist (entry encoded)
      (let ((elen (length entry)))
        (setf (aref buf pos) (ldb (byte 8 8) elen)
              (aref buf (1+ pos)) (ldb (byte 8 0) elen))
        (incf pos 2)
        (replace buf entry :start1 pos)
        (incf pos elen)))
    buf))

(defun decode-single-literal-slice (buf start end)
  "Decode one [tag][utf8-payload] slice of BUF[START..END) into a Lisp value."
  (when (< start end)
    (let* ((tag (aref buf start))
           (str (sb-ext:octets-to-string buf :external-format :utf-8
                                             :start (1+ start) :end end)))
      (cond
        ((= tag +lit-int+)
         (handler-case (parse-integer str) (error () str)))
        ((= tag +lit-dec+)
         (parse-literal-decimal str))
        (t str)))))

(defun decode-literal-bytes (val-bytes)
  "Decode a lit-spo binary value into a list of Lisp literal values."
  (let ((len (length val-bytes)))
    (cond
      ((zerop len) nil)
      ((= (aref val-bytes 0) +lit-multi+)
       (let ((pos 1)
             (res '()))
         (loop while (<= (+ pos 2) len) do
           (let ((elen (logior (ash (aref val-bytes pos) 8)
                               (aref val-bytes (1+ pos)))))
             (incf pos 2)
             (when (> (+ pos elen) len)
               (return))
             (let ((val (decode-single-literal-slice val-bytes pos (+ pos elen))))
               (when val (push val res)))
             (incf pos elen)))
         (nreverse res)))
      (t
       (let ((val (decode-single-literal-slice val-bytes 0 len)))
         (when val (list val)))))))

(defun normalize-literal-for-pos (atom)
  "Normalize a Lisp atom (integer, float, string, symbol) to a lowercase UTF-8
key string (clamped to <=64 UTF-8 bytes) for lit-pos reverse index lookups."
  (let* ((raw (cond
                ((stringp atom) atom)
                ((numberp atom) (format-canonical-number atom))
                ((symbolp atom) (symbol-name atom))
                (t (princ-to-string atom))))
         (lower (string-downcase (string-trim '(#\Space #\Tab #\Return #\Newline) raw))))
    (clamp-utf8-key-str lower 64)))

(defun make-lit-pos-prefix (pid norm-val-str)
  "Build binary prefix: [8-byte P_id][utf8(norm-val-str)][#x1F]."
  (let* ((vbytes (str->octets norm-val-str))
         (vlen (length vbytes))
         (buf (make-array (+ 9 vlen) :element-type '(unsigned-byte 8))))
    (encode-u64-be pid buf 0)
    (replace buf vbytes :start1 8)
    (setf (aref buf (+ 8 vlen)) 31)
    buf))

(defun make-lit-pos-key (pid norm-val-str sid)
  "Build binary key: [8-byte P_id][utf8(norm-val-str)][#x1F][8-byte S_id]."
  (let* ((vbytes (str->octets norm-val-str))
         (vlen (length vbytes))
         (buf (make-array (+ 17 vlen) :element-type '(unsigned-byte 8))))
    (encode-u64-be pid buf 0)
    (replace buf vbytes :start1 8)
    (setf (aref buf (+ 8 vlen)) 31)
    (encode-u64-be sid buf (+ 9 vlen))
    buf))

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
  (beliefs      (make-hash-table :test #'equal))
  (by-s         (make-hash-table :test #'equal))
  (by-p         (make-hash-table :test #'equal))
  (by-o         (make-hash-table :test #'equal))
  (labels-i2l   (make-hash-table :test #'equal)) ; entity -> list of label atoms
  (labels-l2i   (make-hash-table :test #'equal)) ; label  -> list of entity atoms
  (descriptions (make-hash-table :test #'equal)) ; entity -> English description string
  (passages     (make-hash-table :test #'equal)) ; slug   -> passage plist
  (passage-tok  (make-hash-table :test #'equal))) ; token  -> list of slugs

(defstruct lmdb-store
  "LMDB-backed billion-scale store (v5.0 Dual-LMDB) with:
  - Zero-dictionary Q<N>/P<N> 64-bit bit-tagging
  - Fixed 24-byte SPO/POS/OSP B+tree keys + 2-byte compact binary provenance
  - Dedicated Label DB (labels-i2l + labels-l2i)
  - Companion Literal & Metadata LMDB (lit-spo + lit-pos + desc-i2d)
  - Verified Passage Store (passages + passage-tok inverted keyword index)"
  (path               nil)
  (env                nil)
  (dbi-spo            0 :type integer)
  (dbi-pos            0 :type integer)
  (dbi-osp            0 :type integer)
  (dbi-meta           0 :type integer)
  (dbi-dict-s2i       0 :type integer)
  (dbi-dict-i2s       0 :type integer)
  (dbi-labels-i2l     0 :type integer)
  (dbi-labels-l2i     0 :type integer)
  (dbi-passages       0 :type integer)
  (dbi-passage-tok    0 :type integer)
  (lit-path           nil)
  (lit-env            nil)
  (dbi-lit-spo        0 :type integer)
  (dbi-lit-pos        0 :type integer)
  (dbi-desc-i2d       0 :type integer)
  (s2i-cache          (make-hash-table :test #'equal))
  (i2s-cache          (make-hash-table :test #'eql))
  (next-id            1 :type integer)
  (read-only-p        nil :type boolean)
  (active-txn         nil)
  (active-txn-rdonly  nil)
  (active-lit-txn     nil)
  (active-lit-txn-rdonly nil))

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

(defun derive-literals-dir (dir)
  "Derive the default companion literal LMDB path for main DB directory DIR.
E.g. \"data/wikidata-v5.lmdb/\" -> \"data/wikidata-v5-literals.lmdb/\"."
  (let* ((raw (string-right-trim '(#\/) (namestring dir)))
         (lmdb-suffix ".lmdb")
         (slen (length lmdb-suffix)))
    (if (and (> (length raw) slen)
             (string= raw lmdb-suffix :start1 (- (length raw) slen)))
        (format nil "~A-literals.lmdb/" (subseq raw 0 (- (length raw) slen)))
        (format nil "~A-literals.lmdb/" raw))))

(defun resolve-literals-dir (dir literals-dir create-literals)
  "Locate the companion literal LMDB directory for DIR, or NIL if none exists
and CREATE-LITERALS is NIL."
  (cond
    (literals-dir
     (let ((p (namestring (uiop:ensure-directory-pathname literals-dir))))
       (if (or create-literals (probe-file (merge-pathnames "data.mdb" p)))
           p
           nil)))
    (t
     (let* ((sibling (derive-literals-dir dir))
            (nested (namestring (merge-pathnames "literals/"
                                                 (uiop:ensure-directory-pathname dir)))))
       (cond
         ((probe-file (merge-pathnames "data.mdb" sibling)) sibling)
         ((probe-file (merge-pathnames "data.mdb" nested)) nested)
         (create-literals sibling)
         (t nil))))))

(defun open-lmdb-store (dir &key (map-size (* 256 1024 1024 1024))
                                 (lit-map-size (* 128 1024 1024 1024))
                                 (literals-dir nil)
                                 (create-literals nil)
                                 (read-only nil)
                                 (nosync nil))
  "Open or create a v5.0 64-bit Dual-LMDB store at DIR.
When :READ-ONLY T, opens both environments with MDB_RDONLY and never creates
directories, DBIs, or write transactions (safe on chmod 0555 / concurrent writers).
Automatically attaches companion literal LMDB (<stem>-literals.lmdb/) if present
or when :CREATE-LITERALS T / :LITERALS-DIR is provided."
  (let ((env (lmdb-open-env dir :map-size map-size :max-dbs 16
                                :nosync nosync :read-only read-only))
        (lit-path (resolve-literals-dir dir literals-dir (and create-literals (not read-only))))
        (lit-env nil)
        (txn nil)
        (txn-closed nil)
        (ltxn nil)
        (ltxn-closed nil)
        (store-ready nil)
        (create-dbi (not read-only)))
    (unwind-protect
         (progn
           (setf txn (lmdb-begin-txn env :read-only read-only))
           (let* ((spo  (lmdb-open-dbi txn "spo64" :create create-dbi))
                  (pos  (lmdb-open-dbi txn "pos64" :create create-dbi))
                  (osp  (lmdb-open-dbi txn "osp64" :create create-dbi))
                  (meta (lmdb-open-dbi txn "meta" :create create-dbi))
                  (s2i  (lmdb-open-dbi txn "dict-s2i" :create create-dbi))
                  (i2s  (lmdb-open-dbi txn "dict-i2s" :create create-dbi))
                  (li2l (lmdb-open-dbi txn "labels-i2l" :create create-dbi))
                  (ll2i (lmdb-open-dbi txn "labels-l2i" :create create-dbi))
                  (pass (lmdb-open-dbi txn "passages" :create create-dbi))
                  (ptok (lmdb-open-dbi txn "passage-tok" :create create-dbi))
                  (next-id (multiple-value-bind (val found-p)
                               (lmdb-get-str txn meta "dict-next-id")
                             (if found-p (parse-integer val) 1)))
                  (lit-spo 0)
                  (lit-pos 0)
                  (desc-i2d 0))
             ;; Mark closed BEFORE mdb_txn_commit: liblmdb ALWAYS frees txn even on error!
             ;; Note: mdb_txn_commit on a read-only txn persists DBI handles in-memory without disk writes.
             (setf txn-closed t)
             (lmdb-commit-txn txn)
             (when lit-path
               (setf lit-env (lmdb-open-env lit-path :map-size lit-map-size
                                                     :max-dbs 8 :nosync nosync
                                                     :read-only read-only))
               (setf ltxn (lmdb-begin-txn lit-env :read-only read-only))
               (setf lit-spo  (lmdb-open-dbi ltxn "lit-spo" :create create-dbi)
                     lit-pos  (lmdb-open-dbi ltxn "lit-pos" :create create-dbi)
                     desc-i2d (lmdb-open-dbi ltxn "desc-i2d" :create create-dbi))
               (setf ltxn-closed t)
               (lmdb-commit-txn ltxn))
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
                              :lit-path lit-path
                              :lit-env lit-env
                              :dbi-lit-spo lit-spo
                              :dbi-lit-pos lit-pos
                              :dbi-desc-i2d desc-i2d
                              :next-id next-id
                              :read-only-p (not (null read-only)))))
      (when (and ltxn (not ltxn-closed))
        (lmdb-abort-txn ltxn))
      (when (and txn (not txn-closed))
        (lmdb-abort-txn txn))
      (unless store-ready
        (when lit-env (lmdb-close-env lit-env))
        (lmdb-close-env env)))))

(defun close-lmdb-store (store)
  "Safely close an LMDB-STORE (including companion literal LMDB if open)."
  (when (lmdb-store-p store)
    (when (lmdb-store-lit-env store)
      (lmdb-close-env (lmdb-store-lit-env store))
      (setf (lmdb-store-lit-env store) nil))
    (when (lmdb-store-env store)
      (lmdb-close-env (lmdb-store-env store))
      (setf (lmdb-store-env store) nil)))
  t)

(defmacro with-lit-txn ((store-expr &key (read-only nil)) &body body)
  "Execute BODY inside a transaction on STORE's companion literal LMDB env."
  (let ((s-var (gensym "STORE-"))
        (txn-var (gensym "LTXN-"))
        (closed-var (gensym "LCLOSED-"))
        (ro-var (gensym "LRO-")))
    `(let ((,s-var ,store-expr)
           (,ro-var ,read-only))
       (cond
         ((and (lmdb-store-p ,s-var)
               (lmdb-store-lit-env ,s-var)
               (not ,ro-var)
               (lmdb-store-read-only-p ,s-var))
          (error "Cannot open a write literal LMDB transaction on a read-only store."))
         ((and (lmdb-store-p ,s-var)
               (lmdb-store-lit-env ,s-var)
               (null (lmdb-store-active-lit-txn ,s-var)))
          (let ((,txn-var (lmdb-begin-txn (lmdb-store-lit-env ,s-var) :read-only ,ro-var))
                (,closed-var nil))
            (setf (lmdb-store-active-lit-txn ,s-var) ,txn-var
                  (lmdb-store-active-lit-txn-rdonly ,s-var) ,ro-var)
            (unwind-protect
                 (multiple-value-prog1
                     (progn ,@body)
                   (setf ,closed-var t)
                   (if ,ro-var
                       (lmdb-abort-txn ,txn-var)
                       (lmdb-commit-txn ,txn-var)))
              (setf (lmdb-store-active-lit-txn ,s-var) nil
                    (lmdb-store-active-lit-txn-rdonly ,s-var) nil)
              (unless ,closed-var
                (lmdb-abort-txn ,txn-var)))))
         ((and (lmdb-store-p ,s-var)
               (lmdb-store-lit-env ,s-var)
               (not ,ro-var)
               (lmdb-store-active-lit-txn-rdonly ,s-var))
          (error "Cannot open a write literal LMDB transaction inside an active read-only transaction."))
         (t
          (progn ,@body))))))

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
               (not ,ro-var)
               (lmdb-store-read-only-p ,s-var))
          (error "Cannot open a write LMDB transaction on a read-only store."))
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
      (let ((kstr (clamp-utf8-key-str key-str 500)))
        (or (gethash kstr (lmdb-store-s2i-cache store))
            (multiple-value-bind (val-bytes found-p)
                (lmdb-get-bytes (lmdb-store-active-txn store)
                                (lmdb-store-dbi-dict-s2i store)
                                (str->octets kstr))
              (when found-p
                (let ((id (decode-u64-be val-bytes 0)))
                  (dict-cache-put store kstr id nil)
                  id)))))))

(defun dict-intern-str-id (store key-str)
  "Zero-intern 64-bit ID allocation:
  - Q<N> / P<N> -> computed on the fly in 0 bytes of dictionary!
  - Other strings -> interned into dict-s2i/dict-i2s with tag #b10 (clamped <= 500 UTF-8 bytes)."
  (or (parse-direct-tagged-id key-str)
      (let ((kstr (clamp-utf8-key-str key-str 500)))
        (or (gethash kstr (lmdb-store-s2i-cache store))
            (let ((txn (lmdb-store-active-txn store))
                  (key-bytes (str->octets kstr)))
              (multiple-value-bind (val-bytes found-p)
                  (lmdb-get-bytes txn (lmdb-store-dbi-dict-s2i store) key-bytes)
                (if found-p
                    (let ((id (decode-u64-be val-bytes 0)))
                      (dict-cache-put store kstr id nil)
                      id)
                    (let* ((raw-id (lmdb-store-next-id store))
                           (id (logior (ash +tag-dict+ +tag-shift+) raw-id))
                           (id-bytes (encode-u64-be id)))
                      (incf (lmdb-store-next-id store))
                      (lmdb-put-bytes txn (lmdb-store-dbi-dict-s2i store) key-bytes id-bytes)
                      (lmdb-put-bytes txn (lmdb-store-dbi-dict-i2s store) id-bytes key-bytes)
                      (dict-cache-put store kstr id nil)
                      id))))))))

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
  "Build binary key: <utf8(clamped label-str)> + #x1F + <8-byte big-endian entity-id> (<= 509 bytes)."
  (let* ((lbytes (str->octets (clamp-utf8-key-str label-str 500)))
         (llen (length lbytes))
         (buf (make-array (+ llen 9) :element-type '(unsigned-byte 8))))
    (replace buf lbytes)
    (setf (aref buf llen) 31)
    (encode-u64-be entity-id buf (1+ llen))
    buf))

(defun make-l2i-prefix (label-str)
  "Build binary prefix: <utf8(clamped label-str)> + #x1F."
  (let* ((lbytes (str->octets (clamp-utf8-key-str label-str 500)))
         (llen (length lbytes))
         (buf (make-array (1+ llen) :element-type '(unsigned-byte 8))))
    (replace buf lbytes)
    (setf (aref buf llen) 31)
    buf))

(defun store-put-raw-label (store entity-str label-str)
  "Fast-path zero-intern LMDB label insert (inside active WITH-STORE-TXN).
Cleans up any previous labels-l2i entry on overwrite."
  (let ((txn (lmdb-store-active-txn store))
        (eid (dict-intern-str-id store entity-str)))
    (multiple-value-bind (old-bytes found-p)
        (lmdb-get-bytes txn (lmdb-store-dbi-labels-i2l store) (make-u64-key-1 eid))
      (when found-p
        (let ((old-lstr (sb-ext:octets-to-string old-bytes :external-format :utf-8)))
          (unless (string= old-lstr label-str)
            (lmdb-del-bytes txn (lmdb-store-dbi-labels-l2i store)
                            (make-l2i-key old-lstr eid))))))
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
  "Remove (ENTITY LABEL LABEL) from the dedicated Label DB. Returns T if removed."
  (etypecase store
    (memory-store
     (let ((old (gethash entity (memory-store-labels-i2l store))))
       (when (member label old :test #'equal)
         (setf (gethash entity (memory-store-labels-i2l store))
               (remove label old :test #'equal))
         (setf (gethash label (memory-store-labels-l2i store))
               (remove entity (gethash label (memory-store-labels-l2i store)) :test #'equal))
         t)))
    (lmdb-store
     (with-store-txn (store :read-only nil)
       (let ((txn (lmdb-store-active-txn store))
             (eid (dict-lookup-id store entity))
             (lstr (encode-atom label)))
         (when eid
           (multiple-value-bind (cur-bytes found-p)
               (lmdb-get-bytes txn (lmdb-store-dbi-labels-i2l store) (make-u64-key-1 eid))
             (when (and found-p
                        (string= (sb-ext:octets-to-string cur-bytes :external-format :utf-8) lstr))
               (lmdb-del-bytes txn (lmdb-store-dbi-labels-i2l store) (make-u64-key-1 eid))
               (lmdb-del-bytes txn (lmdb-store-dbi-labels-l2i store) (make-l2i-key lstr eid))
               t))))))))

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
;;; Companion Literal & Description Store Helpers (v5.0 Dual-LMDB)
;;; --------------------------------------------------------------------------

(defun store-get-description (entity &optional (store (ensure-store)))
  "Return the English description string for ENTITY, or NIL if not present."
  (etypecase store
    (memory-store
     (gethash entity (memory-store-descriptions store)))
    (lmdb-store
     (when (lmdb-store-lit-env store)
       (with-store-txn (store :read-only t)
         (let ((eid (dict-lookup-id store entity)))
           (when eid
             (with-lit-txn (store :read-only t)
               (multiple-value-bind (vbytes found-p)
                   (lmdb-get-bytes (lmdb-store-active-lit-txn store)
                                   (lmdb-store-dbi-desc-i2d store)
                                   (make-u64-key-1 eid))
                 (when found-p
                   (sb-ext:octets-to-string vbytes :external-format :utf-8)))))))))))

(defun store-query-literals (s p o &optional (store (ensure-store)))
  "Query the companion Literal LMDB (lit-spo / lit-pos) for (S P O) where any
slot may be :ANY. Returns a list of canonical (S P literal-val) triples."
  (when (and (lmdb-store-p store) (lmdb-store-lit-env store))
    (let ((s-bound (not (eq s :any)))
          (p-bound (not (eq p :any)))
          (o-bound (not (eq o :any))))
      (with-store-txn (store :read-only t)
        (let ((sid (when s-bound (dict-lookup-id store s)))
              (pid (when p-bound (dict-lookup-id store p)))
              (results '()))
          (unless (or (and s-bound (null sid))
                      (and p-bound (null pid)))
            (with-lit-txn (store :read-only t)
              (let ((ltxn (lmdb-store-active-lit-txn store)))
                (cond
                  ;; Case 1: (S P :any) or (S P O) -> O(log N) single B+tree lookup!
                  ((and s-bound p-bound)
                   (multiple-value-bind (vbytes found-p)
                       (lmdb-get-bytes ltxn (lmdb-store-dbi-lit-spo store)
                                       (make-u64-key-2 sid pid))
                     (when found-p
                       (dolist (val (decode-literal-bytes vbytes))
                         (when (or (not o-bound) (literal-atom-equal-p val o))
                           (push (list s p val) results))))))
                  ;; Case 2: (S :any :any) or (S :any O) -> prefix scan on [S_id]
                  (s-bound
                   (lmdb-map-prefix-bytes
                    ltxn (lmdb-store-dbi-lit-spo store) (make-u64-key-1 sid)
                    (lambda (k v)
                      (when (= (length k) 16)
                        (let ((pred (dict-resolve-id store (decode-u64-be k 8))))
                          (dolist (val (decode-literal-bytes v))
                            (when (or (not o-bound) (literal-atom-equal-p val o))
                              (push (list s pred val) results))))))))
                  ;; Case 3: (:any P O) -> reverse index prefix scan on lit-pos!
                  ((and p-bound o-bound)
                   (let ((prefix (make-lit-pos-prefix pid (normalize-literal-for-pos o))))
                     (lmdb-map-prefix-bytes
                      ltxn (lmdb-store-dbi-lit-pos store) prefix
                      (lambda (k _v)
                        (declare (ignore _v))
                        (when (>= (length k) 17)
                          (let* ((hit-sid (decode-u64-be k (- (length k) 8)))
                                 (subj (dict-resolve-id store hit-sid)))
                            (multiple-value-bind (vbytes found-p)
                                (lmdb-get-bytes ltxn (lmdb-store-dbi-lit-spo store)
                                                (make-u64-key-2 hit-sid pid))
                              (if found-p
                                  (dolist (val (decode-literal-bytes vbytes))
                                    (when (literal-atom-equal-p val o)
                                      (push (list subj p val) results)))
                                  (push (list subj p o) results)))))))))))))
          (nreverse results))))))

(defun store-literal-exists-p (triple &optional (store (ensure-store)))
  "O(log N) check whether TRIPLE exists in the companion Literal LMDB."
  (when (and (lmdb-store-p store) (lmdb-store-lit-env store))
    (not (null (store-query-literals (first triple) (second triple) (third triple) store)))))

(defun re-encode-literal-value (val)
  "Determine (tag . payload-str) for a Lisp literal value VAL."
  (cond
    ((integerp val) (cons +lit-int+ (princ-to-string val)))
    ((numberp val)  (cons +lit-dec+ (format-canonical-number val)))
    ((stringp val)  (cons +lit-str+ val))
    (t              (cons +lit-str+ (princ-to-string val)))))

(defun store-delete-literal (triple &optional (store (ensure-store)))
  "Remove matching literal value(s) for TRIPLE from the companion Literal LMDB."
  (when (and (lmdb-store-p store) (lmdb-store-lit-env store))
    (let ((s (first triple))
          (p (second triple))
          (o (third triple)))
      (with-store-txn (store :read-only t)
        (let ((sid (dict-lookup-id store s))
              (pid (dict-lookup-id store p)))
          (when (and sid pid)
            (with-lit-txn (store :read-only nil)
              (let ((ltxn (lmdb-store-active-lit-txn store))
                    (sp-key (make-u64-key-2 sid pid)))
                (multiple-value-bind (vbytes found-p)
                    (lmdb-get-bytes ltxn (lmdb-store-dbi-lit-spo store) sp-key)
                  (when found-p
                    (let* ((vals (decode-literal-bytes vbytes))
                           (removed (remove-if-not (lambda (v) (literal-atom-equal-p v o)) vals))
                           (kept (remove-if (lambda (v) (literal-atom-equal-p v o)) vals)))
                      (when removed
                        ;; Clean lit-pos for every removed value AND the query atom
                        (lmdb-del-bytes ltxn (lmdb-store-dbi-lit-pos store)
                                        (make-lit-pos-key pid (normalize-literal-for-pos o) sid))
                        (dolist (rv removed)
                          (lmdb-del-bytes ltxn (lmdb-store-dbi-lit-pos store)
                                          (make-lit-pos-key pid (normalize-literal-for-pos rv) sid)))
                        (cond
                          ((null kept)
                           (lmdb-del-bytes ltxn (lmdb-store-dbi-lit-spo store) sp-key))
                          ((= (length kept) 1)
                           (let ((pair (re-encode-literal-value (first kept))))
                             (lmdb-put-bytes ltxn (lmdb-store-dbi-lit-spo store) sp-key
                                             (encode-single-literal-bytes (car pair) (cdr pair)))))
                          (t
                           (lmdb-put-bytes ltxn (lmdb-store-dbi-lit-spo store) sp-key
                                           (encode-multi-literal-bytes
                                            (mapcar #'re-encode-literal-value kept)))))
                        t))))))))))))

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
Transparently synthesizes a BELIEF for entries in the dedicated Label DB
and the companion Literal LMDB."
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
     (or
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
                (deserialize-belief triple val-bytes))))))
      (when (store-literal-exists-p triple store)
        (make-belief :triple triple
                     :justifications (list (make-justification :kind :told
                                                               :source :wikidata
                                                               :timestamp 0))))))))

(defun store-exists-p (triple &optional (store (ensure-store)))
  "Return T if TRIPLE exists in STORE (including Label DB and Literal LMDB)."
  (when (label-predicate-p (second triple))
    (return-from store-exists-p
      (not (null (store-query-labels (first triple) (third triple) store)))))
  (etypecase store
    (memory-store
     (nth-value 1 (gethash triple (memory-store-beliefs store))))
    (lmdb-store
     (or
      (with-store-txn (store :read-only t)
        (let ((sid (dict-lookup-id store (first triple)))
              (pid (dict-lookup-id store (second triple)))
              (oid (dict-lookup-id store (third triple))))
          (and sid pid oid
               (nth-value 1 (lmdb-get-bytes (lmdb-store-active-txn store)
                                            (lmdb-store-dbi-spo store)
                                            (make-u64-key-3 sid pid oid))))))
      (store-literal-exists-p triple store)))))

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
       (let ((del-graph
               (with-store-txn (store :read-only nil)
                 (let ((txn (lmdb-store-active-txn store))
                       (sid (dict-lookup-id store s))
                       (pid (dict-lookup-id store p))
                       (oid (dict-lookup-id store o)))
                   (when (and sid pid oid)
                     (lmdb-del-bytes txn (lmdb-store-dbi-pos store) (make-u64-key-3 pid oid sid))
                     (lmdb-del-bytes txn (lmdb-store-dbi-osp store) (make-u64-key-3 oid sid pid))
                     (lmdb-del-bytes txn (lmdb-store-dbi-spo store) (make-u64-key-3 sid pid oid))))))
             (del-lit (store-delete-literal triple store)))
         (or del-graph del-lit))))))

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
                                       (or (not o-bound) (literal-atom-equal-p (third tr) o))))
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
      ;; Combine graph results + companion literal results + labels (when P is :ANY)
      (let* ((lit-results (store-query-literals s p o store))
             (combined (if lit-results
                           (if graph-results
                               (append graph-results
                                       (remove-if (lambda (lt)
                                                    (member lt graph-results :test #'triple-literal-equal-p))
                                                  lit-results))
                               lit-results)
                           graph-results)))
        (if (not p-bound)
            (append combined (store-query-labels s o store))
            combined)))))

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

(defun store-literal-count (&optional (store (ensure-store)))
  "Return the number of (S, P) entries in the companion Literal LMDB in O(1) time."
  (etypecase store
    (memory-store 0)
    (lmdb-store
     (if (lmdb-store-lit-env store)
         (with-lit-txn (store :read-only t)
           (lmdb-dbi-count (lmdb-store-active-lit-txn store) (lmdb-store-dbi-lit-spo store)))
         0))))

(defun store-description-count (&optional (store (ensure-store)))
  "Return the number of English descriptions in the companion Literal LMDB in O(1) time."
  (etypecase store
    (memory-store (hash-table-count (memory-store-descriptions store)))
    (lmdb-store
     (if (lmdb-store-lit-env store)
         (with-lit-txn (store :read-only t)
           (lmdb-dbi-count (lmdb-store-active-lit-txn store) (lmdb-store-dbi-desc-i2d store)))
         0))))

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
                 (nth-value 1 (lmdb-get-bytes txn (lmdb-store-dbi-labels-i2l store) key))
                 (when (lmdb-store-lit-env store)
                   (with-lit-txn (store :read-only t)
                     (lmdb-prefix-exists-p (lmdb-store-active-lit-txn store)
                                           (lmdb-store-dbi-lit-spo store) key)))))))))))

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

(defun store-clear (&optional (store (ensure-store)) &key (keep-literals nil))
  "Remove all beliefs, indexes, labels, and dictionary entries from STORE.
When :KEEP-LITERALS T, preserves the companion Literal LMDB."
  (etypecase store
    (memory-store
     (clrhash (memory-store-beliefs store))
     (clrhash (memory-store-by-s store))
     (clrhash (memory-store-by-p store))
     (clrhash (memory-store-by-o store))
     (clrhash (memory-store-labels-i2l store))
     (clrhash (memory-store-labels-l2i store))
     (unless keep-literals
       (clrhash (memory-store-descriptions store))))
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
     (when (and (not keep-literals) (lmdb-store-lit-env store))
       (with-lit-txn (store :read-only nil)
         (let ((ltxn (lmdb-store-active-lit-txn store)))
           (lmdb-empty-dbi ltxn (lmdb-store-dbi-lit-spo store))
           (lmdb-empty-dbi ltxn (lmdb-store-dbi-lit-pos store))
           (lmdb-empty-dbi ltxn (lmdb-store-dbi-desc-i2d store)))))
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

(defun clear-all-state (&key (keep-literals nil))
  "Reset every table in the knowledge base (and clear the active store)."
  (store-clear (ensure-store) :keep-literals keep-literals)
  (clrhash *rules*)
  (clrhash *relations*)
  (clrhash *constraints*)
  (clrhash *suppressed*)
  (clrhash *assumptions-by-triple*)
  (clrhash *derived-by-premise*)
  (clrhash *derived-by-rule*)
  (setf *conflicts* '()
        *next-conflict-id* 1)
  t)
