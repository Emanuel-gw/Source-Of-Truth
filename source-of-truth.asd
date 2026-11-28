;;;; ==========================================================================
;;;; source-of-truth.asd
;;;;
;;;; ASDF system definition for Source of Truth (Phase 2 + Phase 3).
;;;; Zero external Lisp dependencies: uses only ANSI CL, ASDF, and SBCL's
;;;; built-in SB-ALIEN for native LMDB (liblmdb.so.0) billion-scale storage.
;;;; ==========================================================================

(defsystem "source-of-truth"
  :description "A modular, Dual-LMDB-backed, self-maintaining symbolic Source of Truth (v5.0)."
  :version "5.0.0"
  :serial t
  :pathname "src"
  :components
  ((:file "package")
   (:file "types")
   (:file "lmdb")
   (:file "store")
   (:file "passages")
   (:file "labels")
   (:file "matcher")
   (:file "parser")
   (:file "tms")
   (:file "backward")
   (:file "rules")
   (:file "contradictions")
   (:file "persistence")
   (:file "importer")
   (:file "api")
   (:file "shell")
   (:file "demo")))
