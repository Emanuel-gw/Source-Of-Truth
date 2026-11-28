;;;; ==========================================================================
;;;; src/package.lisp
;;;;
;;;; Defines the SOURCE-OF-TRUTH package (nickname: SOT) and exports the
;;;; public human/LLM verb API plus Phase 2+3 storage & disambiguation verbs.
;;;; ==========================================================================

(defpackage #:source-of-truth
  (:nicknames #:sot)
  (:use #:cl)
  (:shadow #:inspect)
  (:export
   ;; Configuration
   #:*conflict-policy*
   #:*auto-save-path*
   #:*store*
   ;; Storage backends (Phase 3: LMDB billion-scale disk store)
   #:open-kb
   #:close-kb
   #:with-batch
   #:import-triples-file
   #:import-tsv-file
   #:import-tsv-stream
   #:bulk-init-wikidata-predicates
   #:bulk-append-hex-index
   #:bulk-append-labels-i2l
   #:bulk-append-labels-l2i
   #:bulk-append-lit-spo
   #:bulk-append-lit-pos
   #:bulk-append-descs
   #:store-literal-count
   #:store-description-count
   #:store-get-description
   ;; Knowledge & State verbs
   #:tell
   #:assign
   #:forget
   #:trust
   ;; Query, Provenance & Disambiguation verbs
   #:ask
   #:explain
   #:inspect
   #:find-entity
   #:status
   #:verify
   #:smart-ask
   ;; Verified Passage Store verbs (short curated notes & cached definitions)
   #:note
   #:lookup
   #:define
   #:forget-passage
   #:list-passages
   #:passage-count
   ;; Rules, Exceptions & Constraints verbs
   #:register
   #:except
   #:forbid
   #:learn
   ;; Conflict & Persistence verbs
   #:conflicts
   #:resolve
   #:save
   #:load-kb
   #:export-personal-layer
   #:import-personal-layer
   #:enable-auto-save
   #:disable-auto-save
   #:reset-kb
   ;; Demo, Shell & Tests
   #:shell
   #:worker-loop
   #:run-demo
   #:run-tests))
