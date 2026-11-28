;;;; ==========================================================================
;;;; src/lmdb.lisp
;;;;
;;;; Zero-dependency SBCL native FFI bindings to LMDB (liblmdb.so.0) using
;;;; SBCL's built-in SB-ALIEN package.
;;;;
;;;; Why LMDB?
;;;;   LMDB (Lightning Memory-Mapped Database) is a B+tree embedded database
;;;;   engineered for billions of entries:
;;;;     - Zero-copy mmap reads (RAM speed for hot data, automatic OS paging
;;;;       when datasets exceed physical RAM).
;;;;     - Full ACID MVCC transactions (crash & reboot safe).
;;;;     - Lexicographically sorted keys with O(log N) prefix range scans —
;;;;       ideal for SPO / POS / OSP triple-store indexes!
;;;;
;;;; Common Lisp / SBCL concepts used here:
;;;;   - SB-ALIEN:DEFINE-ALIEN-ROUTINE: binds directly to C shared libraries.
;;;;   - SB-SYS:WITH-PINNED-OBJECTS + VECTOR-SAP: passes Lisp byte arrays to
;;;;     C safely without garbage-collector relocation.
;;;; ==========================================================================

(in-package #:source-of-truth)

;;; --------------------------------------------------------------------------
;;; Load Shared Library & Define C ABI Constants / Structs
;;; --------------------------------------------------------------------------

(defparameter *lmdb-loaded-p* nil
  "T once liblmdb.so.0 has been loaded into SBCL.")

(defun ensure-lmdb-loaded ()
  "Load liblmdb.so.0 if not already loaded."
  (unless *lmdb-loaded-p*
    (sb-alien:load-shared-object "liblmdb.so.0")
    (setf *lmdb-loaded-p* t))
  t)

;; LMDB 0.9.x constants (x86_64 Linux ABI)
(defconstant +mdb-success+   0)
(defconstant +mdb-notfound+  -30798)
(defconstant +mdb-nosync+    #x10000)
(defconstant +mdb-append+    #x20000)
(defconstant +mdb-create+    #x40000)
(defconstant +mdb-rdonly+    #x20000)
(defconstant +mdb-first+     0)
(defconstant +mdb-next+      8)
(defconstant +mdb-set-range+ 17)

;; C struct: typedef struct MDB_val { size_t mv_size; void *mv_data; } MDB_val;
(sb-alien:define-alien-type mdb-val
    (sb-alien:struct mdb-val
                     (mv-size sb-alien:unsigned-long)
                     (mv-data sb-sys:system-area-pointer)))

;; C struct: MDB_stat (x86_64 Linux ABI) — O(1) entry count without scanning!
(sb-alien:define-alien-type mdb-stat
    (sb-alien:struct mdb-stat
                     (ms-psize          sb-alien:unsigned-int)
                     (ms-depth          sb-alien:unsigned-int)
                     (ms-branch-pages   sb-alien:unsigned-long)
                     (ms-leaf-pages     sb-alien:unsigned-long)
                     (ms-overflow-pages sb-alien:unsigned-long)
                     (ms-entries        sb-alien:unsigned-long)))

;;; --------------------------------------------------------------------------
;;; Low-Level C Function Bindings
;;; --------------------------------------------------------------------------

(sb-alien:define-alien-routine ("mdb_strerror" %mdb-strerror) sb-alien:c-string
  (err sb-alien:int))

(sb-alien:define-alien-routine ("mdb_env_create" %mdb-env-create) sb-alien:int
  (env sb-sys:system-area-pointer :out))

(sb-alien:define-alien-routine ("mdb_env_set_mapsize" %mdb-env-set-mapsize) sb-alien:int
  (env sb-sys:system-area-pointer)
  (size sb-alien:unsigned-long))

(sb-alien:define-alien-routine ("mdb_env_set_maxdbs" %mdb-env-set-maxdbs) sb-alien:int
  (env sb-sys:system-area-pointer)
  (dbs sb-alien:unsigned-int))

(sb-alien:define-alien-routine ("mdb_env_open" %mdb-env-open) sb-alien:int
  (env sb-sys:system-area-pointer)
  (path sb-alien:c-string)
  (flags sb-alien:unsigned-int)
  (mode sb-alien:unsigned-int))

(sb-alien:define-alien-routine ("mdb_env_close" %mdb-env-close) sb-alien:void
  (env sb-sys:system-area-pointer))

(sb-alien:define-alien-routine ("mdb_env_sync" %mdb-env-sync) sb-alien:int
  (env sb-sys:system-area-pointer)
  (force sb-alien:int))

(sb-alien:define-alien-routine ("mdb_txn_begin" %mdb-txn-begin) sb-alien:int
  (env sb-sys:system-area-pointer)
  (parent sb-sys:system-area-pointer)
  (flags sb-alien:unsigned-int)
  (txn sb-sys:system-area-pointer :out))

(sb-alien:define-alien-routine ("mdb_txn_commit" %mdb-txn-commit) sb-alien:int
  (txn sb-sys:system-area-pointer))

(sb-alien:define-alien-routine ("mdb_txn_abort" %mdb-txn-abort) sb-alien:void
  (txn sb-sys:system-area-pointer))

(sb-alien:define-alien-routine ("mdb_dbi_open" %mdb-dbi-open) sb-alien:int
  (txn sb-sys:system-area-pointer)
  (name sb-alien:c-string)
  (flags sb-alien:unsigned-int)
  (dbi sb-alien:unsigned-int :out))

(sb-alien:define-alien-routine ("mdb_drop" %mdb-drop) sb-alien:int
  (txn sb-sys:system-area-pointer)
  (dbi sb-alien:unsigned-int)
  (del sb-alien:int))

(sb-alien:define-alien-routine ("mdb_get" %mdb-get) sb-alien:int
  (txn sb-sys:system-area-pointer)
  (dbi sb-alien:unsigned-int)
  (key (* mdb-val))
  (data (* mdb-val)))

(sb-alien:define-alien-routine ("mdb_put" %mdb-put) sb-alien:int
  (txn sb-sys:system-area-pointer)
  (dbi sb-alien:unsigned-int)
  (key (* mdb-val))
  (data (* mdb-val))
  (flags sb-alien:unsigned-int))

(sb-alien:define-alien-routine ("mdb_del" %mdb-del) sb-alien:int
  (txn sb-sys:system-area-pointer)
  (dbi sb-alien:unsigned-int)
  (key (* mdb-val))
  (data sb-sys:system-area-pointer))

(sb-alien:define-alien-routine ("mdb_stat" %mdb-stat) sb-alien:int
  (txn sb-sys:system-area-pointer)
  (dbi sb-alien:unsigned-int)
  (stat (* mdb-stat)))

(sb-alien:define-alien-routine ("mdb_cursor_open" %mdb-cursor-open) sb-alien:int
  (txn sb-sys:system-area-pointer)
  (dbi sb-alien:unsigned-int)
  (cursor sb-sys:system-area-pointer :out))

(sb-alien:define-alien-routine ("mdb_cursor_close" %mdb-cursor-close) sb-alien:void
  (cursor sb-sys:system-area-pointer))

(sb-alien:define-alien-routine ("mdb_cursor_get" %mdb-cursor-get) sb-alien:int
  (cursor sb-sys:system-area-pointer)
  (key (* mdb-val))
  (data (* mdb-val))
  (op sb-alien:int))

;;; --------------------------------------------------------------------------
;;; Safe Lisp Wrappers
;;; --------------------------------------------------------------------------

(defun lmdb-check (rc context)
  "Signal a clear Lisp error if LMDB return code RC is non-zero."
  (unless (= rc +mdb-success+)
    (error "LMDB error in ~A (code ~D): ~A" context rc (%mdb-strerror rc)))
  rc)

(defun str->octets (str)
  "Encode Lisp string STR as a UTF-8 simple octet vector."
  (sb-ext:string-to-octets str :external-format :utf-8))

(defun sap->string (sap size)
  "Copy SIZE bytes from C pointer SAP into a UTF-8 Lisp string."
  (if (zerop size)
      ""
      (let ((buf (make-array size :element-type '(unsigned-byte 8))))
        (dotimes (i size)
          (setf (aref buf i) (sb-sys:sap-ref-8 sap i)))
        (sb-ext:octets-to-string buf :external-format :utf-8))))

(defun lmdb-open-env (dir &key (map-size (* 1024 1024 1024)) (max-dbs 8)
                               (nosync nil) (read-only nil))
  "Open or create an LMDB environment at directory DIR.
When :READ-ONLY T, opens with MDB_RDONLY and never creates directories or writes.
Always closes the native MDB_env handle if setup/open fails."
  (ensure-lmdb-loaded)
  (let ((dir-str (namestring (uiop:ensure-directory-pathname dir)))
        (flags (logior (if nosync +mdb-nosync+ 0)
                       (if read-only +mdb-rdonly+ 0))))
    (unless read-only
      (ensure-directories-exist dir-str))
    (multiple-value-bind (rc env) (%mdb-env-create)
      (lmdb-check rc "mdb_env_create")
      (let ((ok nil))
        (unwind-protect
             (progn
               (lmdb-check (%mdb-env-set-mapsize env map-size) "mdb_env_set_mapsize")
               (lmdb-check (%mdb-env-set-maxdbs env max-dbs) "mdb_env_set_maxdbs")
               (lmdb-check (%mdb-env-open env dir-str flags #o755) "mdb_env_open")
               (setf ok t)
               env)
          (unless ok
            (%mdb-env-close env)))))))

(defun lmdb-sync-env (env)
  "Flush all buffered LMDB writes to disk (used after MDB_NOSYNC bulk loads)."
  (when env
    (lmdb-check (%mdb-env-sync env 1) "mdb_env_sync"))
  t)

(defun lmdb-close-env (env)
  "Close an LMDB environment handle."
  (when env
    (%mdb-env-close env))
  t)

(defun lmdb-begin-txn (env &key (read-only nil))
  "Start an LMDB transaction (read-only or read-write)."
  (multiple-value-bind (rc txn)
      (%mdb-txn-begin env (sb-sys:int-sap 0) (if read-only +mdb-rdonly+ 0))
    (lmdb-check rc "mdb_txn_begin")
    txn))

(defun lmdb-commit-txn (txn)
  "Commit an LMDB transaction."
  (lmdb-check (%mdb-txn-commit txn) "mdb_txn_commit"))

(defun lmdb-abort-txn (txn)
  "Abort an LMDB transaction."
  (%mdb-txn-abort txn))

(defun lmdb-open-dbi (txn name &key (create t))
  "Open (or create when :CREATE T) a named sub-database inside TXN."
  (multiple-value-bind (rc dbi) (%mdb-dbi-open txn name (if create +mdb-create+ 0))
    (lmdb-check rc (format nil "mdb_dbi_open(~A)" name))
    dbi))

(defun lmdb-dbi-count (txn dbi)
  "Return the exact number of entries in DBI in O(1) time via mdb_stat
(zero scanning, zero heap allocation even on 1B+ entries!)."
  (sb-alien:with-alien ((st mdb-stat))
    (lmdb-check (%mdb-stat txn dbi (sb-alien:addr st)) "mdb_stat")
    (sb-alien:slot st 'ms-entries)))

(defun lmdb-empty-dbi (txn dbi)
  "Remove all entries from DBI inside TXN (without deleting the DBI)."
  (lmdb-check (%mdb-drop txn dbi 0) "mdb_drop"))

(defun lmdb-get-str (txn dbi key-str)
  "Look up KEY-STR in DBI. Returns (values value-string found-p)."
  (let ((kbytes (str->octets key-str)))
    (sb-sys:with-pinned-objects (kbytes)
      (sb-alien:with-alien ((k mdb-val)
                            (v mdb-val))
        (setf (sb-alien:slot k 'mv-size) (length kbytes)
              (sb-alien:slot k 'mv-data) (sb-sys:vector-sap kbytes))
        (let ((rc (%mdb-get txn dbi (sb-alien:addr k) (sb-alien:addr v))))
          (cond
            ((= rc +mdb-success+)
             (values (sap->string (sb-alien:slot v 'mv-data)
                                  (sb-alien:slot v 'mv-size))
                     t))
            ((= rc +mdb-notfound+)
             (values nil nil))
            (t
             (lmdb-check rc "mdb_get"))))))))

(defun lmdb-put-str (txn dbi key-str val-str)
  "Insert or overwrite KEY-STR -> VAL-STR in DBI."
  (let ((kbytes (str->octets key-str))
        (vbytes (str->octets val-str)))
    (sb-sys:with-pinned-objects (kbytes vbytes)
      (sb-alien:with-alien ((k mdb-val)
                            (v mdb-val))
        (setf (sb-alien:slot k 'mv-size) (length kbytes)
              (sb-alien:slot k 'mv-data) (sb-sys:vector-sap kbytes)
              (sb-alien:slot v 'mv-size) (length vbytes)
              (sb-alien:slot v 'mv-data) (sb-sys:vector-sap vbytes))
        (lmdb-check (%mdb-put txn dbi (sb-alien:addr k) (sb-alien:addr v) 0)
                    "mdb_put")))))

(defun lmdb-del-str (txn dbi key-str)
  "Delete KEY-STR from DBI. Returns T if deleted, NIL if not found."
  (let ((kbytes (str->octets key-str)))
    (sb-sys:with-pinned-objects (kbytes)
      (sb-alien:with-alien ((k mdb-val))
        (setf (sb-alien:slot k 'mv-size) (length kbytes)
              (sb-alien:slot k 'mv-data) (sb-sys:vector-sap kbytes))
        (let ((rc (%mdb-del txn dbi (sb-alien:addr k) (sb-sys:int-sap 0))))
          (cond
            ((= rc +mdb-success+) t)
            ((= rc +mdb-notfound+) nil)
            (t (lmdb-check rc "mdb_del"))))))))

(defun sap-starts-with-p (sap size prefix-bytes)
  "Return T if the first (length PREFIX-BYTES) bytes at SAP match PREFIX-BYTES."
  (let ((plen (length prefix-bytes)))
    (and (>= size plen)
         (loop for i below plen
               always (= (sb-sys:sap-ref-8 sap i) (aref prefix-bytes i))))))

(defun sap->octets (sap size)
  "Copy SIZE bytes from C pointer SAP into a fresh Lisp octet vector."
  (let ((buf (make-array size :element-type '(unsigned-byte 8))))
    (dotimes (i size)
      (setf (aref buf i) (sb-sys:sap-ref-8 sap i)))
    buf))

(defun lmdb-get-bytes (txn dbi key-bytes)
  "Look up raw octet vector KEY-BYTES in DBI. Returns (values val-bytes found-p)."
  (sb-sys:with-pinned-objects (key-bytes)
    (sb-alien:with-alien ((k mdb-val)
                          (v mdb-val))
      (setf (sb-alien:slot k 'mv-size) (length key-bytes)
            (sb-alien:slot k 'mv-data) (sb-sys:vector-sap key-bytes))
      (let ((rc (%mdb-get txn dbi (sb-alien:addr k) (sb-alien:addr v))))
        (cond
          ((= rc +mdb-success+)
           (values (sap->octets (sb-alien:slot v 'mv-data)
                                (sb-alien:slot v 'mv-size))
                   t))
          ((= rc +mdb-notfound+)
           (values nil nil))
          (t
           (lmdb-check rc "mdb_get")))))))

(defun lmdb-put-bytes (txn dbi key-bytes val-bytes &optional (flags 0))
  "Insert or overwrite raw octet vectors KEY-BYTES -> VAL-BYTES in DBI.
Pass FLAGS = +MDB-APPEND+ when inserting keys in strictly ascending order."
  (sb-sys:with-pinned-objects (key-bytes val-bytes)
    (sb-alien:with-alien ((k mdb-val)
                          (v mdb-val))
      (setf (sb-alien:slot k 'mv-size) (length key-bytes)
            (sb-alien:slot k 'mv-data) (sb-sys:vector-sap key-bytes)
            (sb-alien:slot v 'mv-size) (length val-bytes)
            (sb-alien:slot v 'mv-data) (sb-sys:vector-sap val-bytes))
      (lmdb-check (%mdb-put txn dbi (sb-alien:addr k) (sb-alien:addr v) flags)
                  "mdb_put"))))

(defun lmdb-del-bytes (txn dbi key-bytes)
  "Delete raw octet vector KEY-BYTES from DBI. Returns T if deleted."
  (sb-sys:with-pinned-objects (key-bytes)
    (sb-alien:with-alien ((k mdb-val))
      (setf (sb-alien:slot k 'mv-size) (length key-bytes)
            (sb-alien:slot k 'mv-data) (sb-sys:vector-sap key-bytes))
      (let ((rc (%mdb-del txn dbi (sb-alien:addr k) (sb-sys:int-sap 0))))
        (cond
          ((= rc +mdb-success+) t)
          ((= rc +mdb-notfound+) nil)
          (t (lmdb-check rc "mdb_del")))))))

(defun lmdb-prefix-exists-p (txn dbi prefix-bytes)
  "O(log N) existence check: return T if any key in DBI starts with PREFIX-BYTES."
  (multiple-value-bind (rc cursor) (%mdb-cursor-open txn dbi)
    (lmdb-check rc "mdb_cursor_open")
    (unwind-protect
         (sb-sys:with-pinned-objects (prefix-bytes)
           (sb-alien:with-alien ((k mdb-val)
                                 (v mdb-val))
             (let ((seek-rc
                     (if (zerop (length prefix-bytes))
                         (%mdb-cursor-get cursor (sb-alien:addr k) (sb-alien:addr v)
                                          +mdb-first+)
                         (progn
                           (setf (sb-alien:slot k 'mv-size) (length prefix-bytes)
                                 (sb-alien:slot k 'mv-data) (sb-sys:vector-sap prefix-bytes))
                           (%mdb-cursor-get cursor (sb-alien:addr k) (sb-alien:addr v)
                                            +mdb-set-range+)))))
               (cond
                 ((= seek-rc +mdb-success+)
                  (sap-starts-with-p (sb-alien:slot k 'mv-data)
                                     (sb-alien:slot k 'mv-size)
                                     prefix-bytes))
                 ((= seek-rc +mdb-notfound+) nil)
                 (t (lmdb-check seek-rc "mdb_cursor_get") nil)))))
      (%mdb-cursor-close cursor))))

(defun lmdb-map-prefix-bytes (txn dbi prefix-bytes fn)
  "Call (FN key-bytes val-bytes) for every entry in DBI whose binary key
starts with PREFIX-BYTES (or all entries if PREFIX-BYTES has length 0)."
  (multiple-value-bind (rc cursor) (%mdb-cursor-open txn dbi)
    (lmdb-check rc "mdb_cursor_open")
    (unwind-protect
         (sb-sys:with-pinned-objects (prefix-bytes)
           (sb-alien:with-alien ((k mdb-val)
                                 (v mdb-val))
             (let ((seek-rc
                     (if (zerop (length prefix-bytes))
                         (%mdb-cursor-get cursor (sb-alien:addr k) (sb-alien:addr v)
                                          +mdb-first+)
                         (progn
                           (setf (sb-alien:slot k 'mv-size) (length prefix-bytes)
                                 (sb-alien:slot k 'mv-data) (sb-sys:vector-sap prefix-bytes))
                           (%mdb-cursor-get cursor (sb-alien:addr k) (sb-alien:addr v)
                                            +mdb-set-range+)))))
               (loop while (= seek-rc +mdb-success+) do
                 (let ((ksize (sb-alien:slot k 'mv-size))
                       (ksap  (sb-alien:slot k 'mv-data)))
                   (unless (sap-starts-with-p ksap ksize prefix-bytes)
                     (setf seek-rc +mdb-notfound+)
                     (return))
                   (funcall fn
                            (sap->octets ksap ksize)
                            (sap->octets (sb-alien:slot v 'mv-data)
                                         (sb-alien:slot v 'mv-size))))
                 (setf seek-rc
                       (%mdb-cursor-get cursor (sb-alien:addr k) (sb-alien:addr v)
                                        +mdb-next+)))
               (unless (= seek-rc +mdb-notfound+)
                 (lmdb-check seek-rc "mdb_cursor_get")))))
      (%mdb-cursor-close cursor))))

(defun lmdb-map-prefix (txn dbi prefix-str fn)
  "Call (FN key-str val-str) for every entry in DBI whose key starts with
PREFIX-STR (or all entries if PREFIX-STR is empty \"\").
Uses LMDB's O(log N) B+tree MDB_SET_RANGE seek + sequential MDB_NEXT scan."
  (let ((pbytes (str->octets prefix-str)))
    (multiple-value-bind (rc cursor) (%mdb-cursor-open txn dbi)
      (lmdb-check rc "mdb_cursor_open")
      (unwind-protect
           (sb-sys:with-pinned-objects (pbytes)
             (sb-alien:with-alien ((k mdb-val)
                                   (v mdb-val))
               (let ((seek-rc
                       (if (zerop (length pbytes))
                           (%mdb-cursor-get cursor (sb-alien:addr k) (sb-alien:addr v)
                                            +mdb-first+)
                           (progn
                             (setf (sb-alien:slot k 'mv-size) (length pbytes)
                                   (sb-alien:slot k 'mv-data) (sb-sys:vector-sap pbytes))
                             (%mdb-cursor-get cursor (sb-alien:addr k) (sb-alien:addr v)
                                              +mdb-set-range+)))))
                 (loop while (= seek-rc +mdb-success+) do
                   (let ((ksize (sb-alien:slot k 'mv-size))
                         (ksap  (sb-alien:slot k 'mv-data)))
                     (unless (sap-starts-with-p ksap ksize pbytes)
                       (setf seek-rc +mdb-notfound+)
                       (return))
                     (funcall fn
                              (sap->string ksap ksize)
                              (sap->string (sb-alien:slot v 'mv-data)
                                           (sb-alien:slot v 'mv-size))))
                   (setf seek-rc
                         (%mdb-cursor-get cursor (sb-alien:addr k) (sb-alien:addr v)
                                          +mdb-next+)))
                 (unless (= seek-rc +mdb-notfound+)
                   (lmdb-check seek-rc "mdb_cursor_get")))))
        (%mdb-cursor-close cursor)))))
