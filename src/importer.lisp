;;;; ==========================================================================
;;;; src/importer.lisp
;;;;
;;;; Phase 4: Streaming Bulk Importer for large external datasets (e.g.
;;;; Wikidata slices) into LMDB or memory stores.
;;;;
;;;; Reads one (subject predicate object) triple at a time from a file so
;;;; arbitrarily large files never blow up RAM, commits to LMDB in chunked
;;;; ACID transactions, and runs a single Semi-Naive inference + conflict
;;;; pass at the end.
;;;; ==========================================================================

(in-package #:source-of-truth)

(defun import-triples-file (filepath &key (source :wikidata)
                                          (chunk-size 5000)
                                          (run-rules t)
                                          (trace t))
  "Stream-import (S P O) triples from FILEPATH into *STORE* in ACID chunks.
Returns (values imported-count elapsed-seconds)."
  (let* ((start-time (get-internal-real-time))
         (store (ensure-store))
         (imported 0)
         (all-new '())
         (eof (gensym "EOF-")))
    (with-open-file (in filepath :direction :input)
      (with-standard-io-syntax
        (let ((*read-eval* nil)
              (*package* *sot-package*)
              (*in-batch-p* t))
          (loop
            (let ((chunk-count 0))
              (with-store-txn (store :read-only nil)
                (loop repeat chunk-size
                      for form = (read in nil eof)
                      until (eq form eof)
                      do (let ((triple (normalize-triple form)))
                           (multiple-value-bind (new-p _inv)
                               (assert-base-belief triple :kind :told :source source)
                             (declare (ignore _inv))
                             (when new-p
                               (incf imported)
                               (when run-rules
                                 (push triple all-new))))
                           (incf chunk-count))))
              (when (< chunk-count chunk-size)
                (return)))))))
    (when (and run-rules all-new)
      (run-inference :delta (nreverse all-new)))
    (check-contradictions :warn nil)
    (sync-meta-to-lmdb store)
    (let* ((elapsed (/ (- (get-internal-real-time) start-time)
                       (float internal-time-units-per-second)))
           (rate (if (plusp elapsed) (/ imported elapsed) 0.0)))
      (when trace
        (format t "~&[Import] Loaded ~D new triples from ~A in ~,3Fs (~,0F triples/sec).~%"
                imported filepath elapsed rate))
      (values imported elapsed))))

(defun split-tab-triple (line)
  "Split a tab-separated line 'S<tab>P<tab>O' into (values s p o) or NIL."
  (let ((t1 (position #\Tab line)))
    (when t1
      (let ((t2 (position #\Tab line :start (1+ t1))))
        (when t2
          (values (subseq line 0 t1)
                  (subseq line (1+ t1) t2)
                  (string-right-trim '(#\Return #\Newline) (subseq line (1+ t2)))))))))

(defun import-tsv-stream (in &key (source :wikidata)
                                  (chunk-size 100000)
                                  (progress-every 2000000)
                                  (trace t))
  "Zero-intern, O(1)-RAM streaming bulk importer reading 'S<tab>P<tab>O' lines
from any Lisp character input stream IN (including *STANDARD-INPUT* for direct
curl | bzcat | python3 | sbcl pipelines!)."
  (let ((store (ensure-store)))
    (unless (lmdb-store-p store)
      (error "IMPORT-TSV-STREAM requires an LMDB-STORE opened via OPEN-KB."))
    (let* ((start-time (get-internal-real-time))
           (val-bytes (serialize-belief
                       (make-belief
                        :triple nil
                        :justifications
                        (list (make-justification :kind :told :source source)))))
           (imported 0)
           (next-report progress-every))
      (loop
        (let ((chunk-count 0))
          (with-store-txn (store :read-only nil)
            (loop repeat chunk-size
                  for line = (read-line in nil nil)
                  while line
                  do (multiple-value-bind (s p o) (split-tab-triple line)
                       (when (and s (plusp (length s))
                                  (plusp (length p))
                                  (plusp (length o)))
                         (store-put-raw-triple store s p o val-bytes)
                         (incf imported)))
                     (incf chunk-count))
            (lmdb-put-str (lmdb-store-active-txn store)
                          (lmdb-store-dbi-meta store)
                          "dict-next-id"
                          (princ-to-string (lmdb-store-next-id store))))
          (when (and trace (>= imported next-report))
            (let* ((elapsed (/ (- (get-internal-real-time) start-time)
                               (float internal-time-units-per-second)))
                   (rate (if (plusp elapsed) (/ imported elapsed) 0.0)))
              (format t "~&[Import] ~:D triples (~,1Fs, ~,0F triples/sec, ~:D beliefs, ~:D labels)...~%"
                      imported elapsed rate
                      (store-belief-count store) (store-label-count store))
              (finish-output)
              (incf next-report progress-every)))
          (when (< chunk-count chunk-size)
            (return))))
      (sync-meta-to-lmdb store)
      (let* ((elapsed (/ (- (get-internal-real-time) start-time)
                         (float internal-time-units-per-second)))
             (rate (if (plusp elapsed) (/ imported elapsed) 0.0)))
        (when trace
          (format t "~&[Import] DONE: ~:D triples in ~,2Fs (~,0F triples/sec, ~:D beliefs, ~:D labels).~%"
                  imported elapsed rate
                  (store-belief-count store) (store-label-count store))
          (finish-output))
        (values imported elapsed)))))

(defun import-tsv-file (filepath &key (source :wikidata)
                                      (chunk-size 50000)
                                      (progress-every 500000)
                                      (trace t))
  "Zero-intern, O(1)-RAM streaming bulk importer for massive TSV triple files."
  (with-open-file (in filepath :direction :input :external-format :utf-8)
    (import-tsv-stream in :source source
                          :chunk-size chunk-size
                          :progress-every progress-every
                          :trace trace)))

;;; --------------------------------------------------------------------------
;;; Phase 5+: Divide-and-Conquer Sorted MDB_APPEND Bulk Loader
;;; --------------------------------------------------------------------------
;;; Loads pre-sorted 64-bit hex streams directly into spo64, pos64, osp64,
;;; labels-i2l, and labels-l2i using LMDB's MDB_APPEND flag (O(1) rightmost
;;; leaf append, 100% page fill, zero random page faults even past 100 GB!).

(defparameter *wikidata-custom-predicates*
  '("IS-A" "SUBCLASS-OF" "LOCATED-IN" "COUNTRY" "CAPITAL" "CONTINENT"
    "ORBITS" "CITIZEN-OF" "OCCUPATION" "BIRTHPLACE" "AUTHOR" "PART-OF"
    "HAS-PART" "ATOMIC-NUMBER" "ELEMENT-SYMBOL")
  "Ordered list of custom predicate names assigned fixed dictionary IDs 1..15
so scripts/extract-wikidata-hex.py and SBCL agree bit-for-bit.")

(defun bulk-init-wikidata-predicates (&optional (store (ensure-store)))
  "Pre-populate dict-s2i / dict-i2s with the 15 fixed Wikidata predicate names."
  (unless (lmdb-store-p store)
    (error "BULK-INIT-WIKIDATA-PREDICATES requires an LMDB-STORE."))
  (with-store-txn (store :read-only nil)
    (dolist (p *wikidata-custom-predicates*)
      (dict-intern-str-id store p))
    (lmdb-put-str (lmdb-store-active-txn store)
                  (lmdb-store-dbi-meta store)
                  "dict-next-id"
                  (princ-to-string (lmdb-store-next-id store))))
  (sync-meta-to-lmdb store)
  t)

(defun parse-hex-u64 (line start end)
  "Fast inline 64-bit parser for a 16-char uppercase hex uint64."
  (declare (optimize (speed 3) (safety 1))
           (type simple-string line)
           (type fixnum start end))
  (let ((acc 0))
    (declare (type (unsigned-byte 64) acc))
    (loop for i fixnum from start below end do
      (let* ((code (char-code (char line i)))
             (nib (cond
                    ((<= code 57) (- code 48))      ; '0'-'9'
                    ((<= code 70) (- code 55))      ; 'A'-'F'
                    (t            (- code 87)))))   ; 'a'-'f'
        (declare (type (unsigned-byte 64) nib))
        (setf acc (logior (logand #xFFFFFFFFFFFFFFFF (ash acc 4)) nib))))
    acc))

(defun bulk-append-hex-index (in index-kind &key (source :wikidata)
                                                 (chunk-size 500000)
                                                 (progress-every 10000000)
                                                 (trace t))
  "Append strictly sorted '16hexS 16hexP 16hexO' lines from IN into
INDEX-KIND (:SPO, :POS, or :OSP) using LMDB's MDB_APPEND (zero page faults!)."
  (let ((store (ensure-store)))
    (unless (lmdb-store-p store)
      (error "BULK-APPEND-HEX-INDEX requires an LMDB-STORE."))
    (let* ((dbi (ecase index-kind
                  (:spo (lmdb-store-dbi-spo store))
                  (:pos (lmdb-store-dbi-pos store))
                  (:osp (lmdb-store-dbi-osp store))))
           (val-bytes (if (eq index-kind :spo)
                          (or (make-compact-provenance-bytes source)
                              (serialize-belief
                               (make-belief :triple nil
                                            :justifications
                                            (list (make-justification :kind :told :source source)))))
                          +empty-octets+))
           (key-buf (make-array 24 :element-type '(unsigned-byte 8)))
           (start-time (get-internal-real-time))
           (count 0)
           (next-report progress-every))
      (loop
        (let ((chunk-count 0))
          (with-store-txn (store :read-only nil)
            (let ((txn (lmdb-store-active-txn store)))
              (loop repeat chunk-size
                    for line = (read-line in nil nil)
                    while line
                    do (when (>= (length line) 50)
                         (let ((s (parse-hex-u64 line 0 16))
                               (p (parse-hex-u64 line 17 33))
                               (o (parse-hex-u64 line 34 50)))
                           (ecase index-kind
                             (:spo (encode-u64-be s key-buf 0)
                                   (encode-u64-be p key-buf 8)
                                   (encode-u64-be o key-buf 16))
                             (:pos (encode-u64-be p key-buf 0)
                                   (encode-u64-be o key-buf 8)
                                   (encode-u64-be s key-buf 16))
                             (:osp (encode-u64-be o key-buf 0)
                                   (encode-u64-be s key-buf 8)
                                   (encode-u64-be p key-buf 16)))
                           (lmdb-put-bytes txn dbi key-buf val-bytes +mdb-append+)
                           (incf count)))
                       (incf chunk-count))))
          (when (and trace (>= count next-report))
            (let* ((dt (/ (- (get-internal-real-time) start-time)
                          (float internal-time-units-per-second)))
                   (rate (if (plusp dt) (/ count dt) 0.0)))
              (format t "~&[Append ~A] ~:D entries (~,1Fs, ~,0F entries/sec)...~%"
                      index-kind count dt rate)
              (finish-output)
              (incf next-report progress-every)))
          (when (< chunk-count chunk-size)
            (return))))
      (lmdb-sync-env (lmdb-store-env store))
      (let* ((dt (/ (- (get-internal-real-time) start-time)
                    (float internal-time-units-per-second)))
             (rate (if (plusp dt) (/ count dt) 0.0)))
        (when trace
          (format t "~&[Append ~A] DONE: ~:D entries in ~,2Fs (~,0F entries/sec).~%"
                  index-kind count dt rate)
          (finish-output))
        (values count dt)))))

(defun bulk-append-labels-i2l (in &key (chunk-size 500000) (trace t))
  "Append sorted '16hexE<tab>LABEL' lines into labels-i2l using MDB_APPEND."
  (let* ((store (ensure-store))
         (dbi (lmdb-store-dbi-labels-i2l store))
         (key-buf (make-array 8 :element-type '(unsigned-byte 8)))
         (prev-id -1)
         (start-time (get-internal-real-time))
         (count 0))
    (loop
      (let ((chunk-count 0))
        (with-store-txn (store :read-only nil)
          (let ((txn (lmdb-store-active-txn store)))
            (loop repeat chunk-size
                  for line = (read-line in nil nil)
                  while line
                  do (let ((tab (position #\Tab line)))
                       (when (and tab (= tab 16))
                         (let ((eid (parse-hex-u64 line 0 16))
                               (lbl (string-right-trim '(#\Return #\Newline)
                                                       (subseq line 17))))
                           (when (and (> eid prev-id) (plusp (length lbl)))
                             (encode-u64-be eid key-buf 0)
                             (lmdb-put-bytes txn dbi key-buf (str->octets lbl) +mdb-append+)
                             (setf prev-id eid)
                             (incf count)))))
                     (incf chunk-count))))
        (when (< chunk-count chunk-size)
          (return))))
    (lmdb-sync-env (lmdb-store-env store))
    (let ((dt (/ (- (get-internal-real-time) start-time)
                 (float internal-time-units-per-second))))
      (when trace
        (format t "~&[Append LABELS-I2L] DONE: ~:D labels in ~,2Fs.~%" count dt)
        (finish-output))
      (values count dt))))

(defun bulk-append-labels-l2i (in &key (chunk-size 500000) (trace t))
  "Append sorted '16hexE<tab>LABEL' lines (sorted by LABEL then 16hexE) into
labels-l2i using MDB_APPEND."
  (let* ((store (ensure-store))
         (dbi (lmdb-store-dbi-labels-l2i store))
         (prev-key nil)
         (start-time (get-internal-real-time))
         (count 0))
    (loop
      (let ((chunk-count 0))
        (with-store-txn (store :read-only nil)
          (let ((txn (lmdb-store-active-txn store)))
            (loop repeat chunk-size
                  for line = (read-line in nil nil)
                  while line
                  do (let ((tab (position #\Tab line)))
                       (when (and tab (= tab 16))
                         (let* ((eid (parse-hex-u64 line 0 16))
                                (lbl (string-right-trim '(#\Return #\Newline)
                                                        (subseq line 17)))
                                (kbytes (when (plusp (length lbl))
                                          (make-l2i-key lbl eid))))
                           (when (and kbytes (not (equalp kbytes prev-key)))
                             (lmdb-put-bytes txn dbi kbytes +empty-octets+ +mdb-append+)
                             (setf prev-key kbytes)
                             (incf count)))))
                     (incf chunk-count))))
        (when (< chunk-count chunk-size)
          (return))))
    (lmdb-sync-env (lmdb-store-env store))
    (let ((dt (/ (- (get-internal-real-time) start-time)
                 (float internal-time-units-per-second))))
      (when trace
        (format t "~&[Append LABELS-L2I] DONE: ~:D label index entries in ~,2Fs.~%" count dt)
        (finish-output))
      (values count dt))))
