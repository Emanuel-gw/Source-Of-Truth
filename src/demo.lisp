;;;; ==========================================================================
;;;; src/demo.lisp
;;;;
;;;; Interactive walkthrough (RUN-DEMO) and automated test suite (RUN-TESTS)
;;;; covering Phase 1 (Core Verbs, Provenance, JTMS, Exceptions, Conflicts)
;;;; AND Phase 2 + Phase 3 (SPO/POS/OSP Indexing, Semi-Naive Inference,
;;;; Entity Disambiguation, Lazy Backward Chaining, and LMDB Disk Persistence).
;;;; ==========================================================================

(in-package #:source-of-truth)

(defun run-demo (&key (cleanup t))
  "Interactive walkthrough of the Source of Truth verb API."
  (let ((*package* *sot-package*)
        (lmdb-dir "demo-sot.lmdb/"))
    (disable-auto-save)
    (close-kb)
    (when (probe-file lmdb-dir)
      (uiop:delete-directory-tree (uiop:ensure-directory-pathname lmdb-dir) :validate t))

    (format t "~%==================================================================~%")
    (format t "  Source of Truth v2.0 — LMDB + Semi-Naive + Lazy Backward Chaining~%")
    (format t "==================================================================~%")

    ;; 1. Open LMDB billion-scale disk store
    (format t "~%--- 1. OPEN-KB (LMDB Disk-Backed ACID Store) ---~%")
    (open-kb lmdb-dir)
    (register :relation 'subclass-of :transitive t :lazy t)
    (register :relation 'birthplace :unique t)
    (register :rule 'birds-fly
              "if ?x is-a bird then ?x can fly unless ?x is-a penguin"
              :doc "Default: birds can fly unless known to be a penguin.")
    (forbid "(?x can ?a) and (?x cannot ?a)" :name 'can-vs-cannot)
    (format t "Opened LMDB store at ~A (SUBCLASS-OF is :LAZY T).~%" lmdb-dir)

    ;; 2. Tell facts in a single ACID batch + test lazy taxonomy
    (format t "~%--- 2. WITH-BATCH + Lazy Transitive Taxonomy ---~%")
    (with-batch
      (tell "robin-species subclass-of bird" :source :ontology)
      (tell "bird subclass-of vertebrate" :source :ontology)
      (tell "vertebrate subclass-of animal" :source :ontology)
      (tell "animal subclass-of life" :source :ontology)
      (tell "tweety is-a bird" :source :observation)
      (tell "mercury/Q308 label mercury" :source :wikidata)
      (tell "mercury/Q308 is-a planet" :source :wikidata)
      (tell "mercury/Q925 label mercury" :source :wikidata)
      (tell "mercury/Q925 is-a chemical-element" :source :wikidata))

    (format t "Ask \"tweety is-a life\" (proved lazily!) => ~A~%"
            (ask "tweety is-a life"))
    (explain "tweety is-a life")

    ;; 3. Entity Disambiguation
    (format t "~%--- 3. Entity Disambiguation (FIND-ENTITY) ---~%")
    (find-entity "mercury" :stream t)

    ;; 4. Non-monotonic Exception + JTMS
    (format t "~%--- 4. Exception Arrives: Tweety is a Penguin! ---~%")
    (format t "Before: Ask \"tweety can fly\" => ~A~%" (ask "tweety can fly"))
    (tell "tweety is-a penguin" :source :zoologist)
    (format t "After:  Ask \"tweety can fly\" => ~A (auto-retracted!)~%"
            (ask "tweety can fly"))

    ;; 5. Instant Reboot Survival from LMDB
    (format t "~%--- 5. Instant LMDB Reboot Survival (CLOSE-KB -> OPEN-KB) ---~%")
    (close-kb)
    (format t "After CLOSE-KB: beliefs in memory = ~D~%" (length (list-beliefs)))
    (open-kb lmdb-dir)
    (format t "After OPEN-KB:  Ask \"tweety is-a life\" => ~A~%"
            (ask "tweety is-a life"))
    (format t "After OPEN-KB:  Ask \"tweety can fly\"   => ~A~%"
            (ask "tweety can fly"))

    (close-kb)
    (when cleanup
      (when (probe-file lmdb-dir)
        (uiop:delete-directory-tree (uiop:ensure-directory-pathname lmdb-dir) :validate t)))
    (format t "~%Walkthrough complete!~%")
    t))

(defun run-tests ()
  "Automated verification suite covering Phase 1, Phase 2, and Phase 3."
  (let ((tmp-kb "test-sot-kb.tmp.lisp")
        (tmp-lmdb "test-sot-lmdb.tmp/"))
    (unwind-protect
         (progn
           (disable-auto-save)
           (close-kb)

           ;; 1. Dual syntax + eager subclass-of / is-a taxonomy
           (register :relation 'subclass-of :transitive t)
           (register :rule 'instance-inheritance
                     "if ?x is-a ?c and ?c subclass-of ?p then ?x is-a ?p")
           (tell "robin is-a bird")
           (tell '(bird subclass-of animal))
           (assert (ask "robin is-a animal"))
           (assert (ask '(robin is-a animal)))
           (assert (equal (ask "?x is-a animal") '(robin)))
           (assert (equal (ask "?c subclass-of animal") '(bird)))

           ;; 2. ASSIGN overwrites old value cleanly
           (assign 'robin :status 'healthy)
           (assert (equal (ask "robin status ?s") '(healthy)))
           (assign "robin status injured")
           (assert (equal (ask "robin status ?s") '(injured)))
           (assert (not (ask "robin status healthy")))

           ;; 3. UNLESS exceptions + non-monotonic TMS retraction & restoration
           (register :rule 'birds-fly
                     "if ?x is-a bird then ?x can fly unless ?x is-a penguin")
           (tell "tweety is-a bird")
           (assert (ask "tweety can fly"))
           (tell "tweety is-a penguin")
           (assert (not (ask "tweety can fly")))
           (assert (ask "tweety is-a animal"))
           (forget "tweety is-a penguin")
           (assert (ask "tweety can fly"))

           ;; 4. EXCEPT adds new exception dynamically & retracts violated facts
           (tell "ozzy is-a bird")
           (tell "ozzy is-a ostrich")
           (assert (ask "ozzy can fly"))
           (except "ostrich" :from 'birds-fly)
           (assert (not (ask "ozzy can fly")))

           ;; 5. Cascading FORGET via Truth Maintenance
           (forget "tweety is-a bird")
           (assert (not (ask "tweety is-a animal")))
           (assert (not (ask "tweety can fly")))

           ;; 6. Contradiction detection (:FLAG default) + RESOLVE + :REJECT option
           (forbid "(?x can ?a) and (?x cannot ?a)" :name 'can-vs-cannot)
           (tell "robin cannot fly")
           (assert (= (length *conflicts*) 1))
           (resolve (conflict-id (first *conflicts*)) :keep "robin cannot fly")
           (assert (null *conflicts*))
           (assert (ask "robin cannot fly"))
           (assert (not (ask "robin can fly")))

           (register :relation 'birthplace :unique t)
           (tell "socrates birthplace athens")
           (multiple-value-bind (res _d new-c)
               (tell "socrates birthplace sparta" :on-conflict :reject)
             (declare (ignore _d))
             (assert (null res))
             (assert (= (length new-c) 1))
             (assert (not (ask "socrates birthplace sparta"))))

           ;; 7. LEARN self-modification + native compilation
           (tell "sparrow is-a bird")
           (tell "sparrow has-feature feathers")
           (tell "sparrow has-feature wings")
           (tell "eagle is-a bird")
           (tell "eagle has-feature feathers")
           (tell "eagle has-feature wings")
           (tell "owl has-feature feathers")
           (tell "owl has-feature wings")
           (let ((learned (learn :concept 'bird :trace nil)))
             (assert (compiled-function-p (rule-fn learned)))
             (assert (ask "owl is-a bird"))
             (assert (ask "owl is-a animal")))

           ;; 8. Flat-file snapshot round-trip
           (save tmp-kb)
           (reset-kb)
           (load-kb tmp-kb)
           (assert (ask "owl is-a animal"))
           (assert (compiled-function-p (rule-fn (find-rule 'classify-as-bird))))
           (tell "hawk has-feature feathers")
           (tell "hawk has-feature wings")
           (assert (ask "hawk is-a bird"))
           (assert (ask "hawk is-a animal"))

           ;; 9. Phase 2: Entity Disambiguation + Smart Label Resolution in ASK
           (tell "mercury/Q308 label mercury")
           (tell "mercury/Q308 is-a planet")
           (tell "mercury/Q925 label mercury")
           (tell "mercury/Q925 is-a chemical-element")
           (tell "mercury/Q925 atomic-number 80")
           (let ((found (find-entity "mercury")))
             (assert (= (length found) 2))
             (assert (assoc (normalize-atom "MERCURY/Q308") found))
             (assert (assoc (normalize-atom "MERCURY/Q925") found)))
           ;; Smart context-aware disambiguation without typing Q-IDs!
           (assert (equal (ask "mercury atomic-number ?n") '(80)))
           (assert (ask "mercury is-a planet"))
           (assert (ask "mercury is-a chemical-element"))

           ;; 10. Phase 3 + Phase 5: 64-bit BIGINT LMDB + Lazy Backward + Smart TELL
           ;;     + Temporal Facts + Source Trust Levels + Reboot Survival
           (when (probe-file tmp-lmdb)
             (uiop:delete-directory-tree (uiop:ensure-directory-pathname tmp-lmdb) :validate t))
           (open-kb tmp-lmdb)
           (with-batch
             (register :relation 'subclass-of :transitive t :lazy t)
             (register :relation 'located-in :transitive t :lazy t)
             (register :rule 'giants-ringed "if ?x is-a giant-planet then ?x has rings")
             (forbid "(?x is-a planet) and (?x is-a dwarf-planet)" :name 'planet-vs-dwarf)
             (tell "ice-giant subclass-of giant-planet")
             (tell "giant-planet subclass-of planet")
             (tell "planet subclass-of celestial-body")
             (tell "neptune is-a ice-giant")
             (tell "paris/Q90 label paris" :source :wikidata)
             (tell "paris/Q90 located-in france/Q142" :source :wikidata)
             (tell "france/Q142 located-in earth/Q2" :source :wikidata)
             (tell "earth/Q2 label earth" :source :wikidata)
             (tell "mercury/Q308 label mercury" :source :wikidata)
             (tell "mercury/Q925 label mercury" :source :wikidata))

           ;; Smart TELL auto-resolves unambiguous label (paris -> PARIS/Q90)!
           (let ((asserted (tell "eiffel-tower located-in paris" :source :user)))
             (assert (equal asserted (parse-triple "eiffel-tower located-in paris/Q90")))
             (assert (ask "eiffel-tower located-in earth")))

           ;; Smart TELL refuses ambiguous label (mercury matches Q308 & Q925)!
           (let ((caught-ambiguity nil))
             (handler-case
                 (tell "rover landed-on mercury")
               (error () (setf caught-ambiguity t)))
             (assert caught-ambiguity))

           ;; Temporal facts: Pluto was a planet [1930..2006), dwarf-planet [2006..present)
           (tell "pluto is-a planet" :source :iau :from 1930 :to 2006)
           (tell "pluto is-a dwarf-planet" :source :iau :from 2006)
           (assert (null *conflicts*))                    ; no conflict across disjoint eras!
           (assert (ask "pluto is-a planet" :at 1990))
           (assert (not (ask "pluto is-a planet" :at 2020)))
           (assert (ask "pluto is-a dwarf-planet" :at 2020))
           (assert (ask "pluto is-a dwarf-planet"))       ; present time

           ;; Source Trust Levels + auto-resolution by trust
           (trust :wikipedia 90)
           (trust :llm-guess 20)
           (tell "pluto is-a planet" :source :llm-guess)  ; present conflict!
           (assert (= (length *conflicts*) 1))
           (multiple-value-bind (_ret winner)
               (resolve (conflict-id (first *conflicts*)) :by :trust)
             (declare (ignore _ret))
             (assert (equal winner (parse-triple "pluto is-a dwarf-planet")))
             (assert (null *conflicts*)))

           ;; Verify lazy transitivity & 64-bit LMDB reboot survival
           (assert (not (store-exists-p (parse-triple "ice-giant subclass-of celestial-body"))))
           (assert (ask "ice-giant subclass-of celestial-body"))
           (assert (ask "neptune is-a celestial-body"))
           (assert (member (normalize-atom "NEPTUNE") (ask "?x is-a celestial-body")))
           (close-kb)
           (assert (not (ask "neptune is-a celestial-body")))
           (open-kb tmp-lmdb)
           (assert (ask "neptune is-a celestial-body"))
           (assert (ask "eiffel-tower located-in earth"))
           (assert (ask "pluto is-a planet" :at 1990))
           (assert (= (trust :wikipedia) 90))
           (assert (compiled-function-p (rule-fn (find-rule 'giants-ringed))))
           ;; 11. V3 Verified Passage Store (LMDB persistence + keyword lookup + forget)
           (note "Silicon Dangling Bonds"
                 "Unpaired valence electrons at a silicon surface or Si/SiO2 interface that act as localized electronic states and can be passivated by hydrogen."
                 :source :nature.com :url "https://www.nature.com" :trust 95 :verified t
                 :consensus :agreed :confidence 100)
           (assert (= (passage-count) 1))
           (let ((hits (lookup "what are dangling bonds on silicon?")))
             (assert (= (length hits) 1))
             (assert (string= (getf (first hits) :topic) "SILICON-DANGLING-BONDS")))
           ;; Verify LMDB reboot survival of Verified Passages!
           (close-kb)
           (open-kb tmp-lmdb)
           (assert (= (passage-count) 1))
           (multiple-value-bind (def-res origin) (define "Silicon Dangling Bonds" :stream nil)
             (assert (eq origin :local))
             (assert (= (length def-res) 1)))
           (assert (forget-passage "Silicon Dangling Bonds"))
           (assert (= (passage-count) 0))
           (assert (null (lookup "silicon dangling bonds")))

           ;; 12. V3 Personal Library Ingestion (Markdown -> LMDB Verified Passages)
           (let ((tmp-doc "/tmp/sot-test-library-note.md"))
             (unwind-protect
                  (progn
                    (with-open-file (out tmp-doc :direction :output :if-exists :supersede)
                      (format out "# Silicon Dangling Bonds~%~%Unpaired valence electrons at a silicon surface or interface that act as localized electronic defect states.~%"))
                    (multiple-value-bind (np _nt nf)
                        (ingest tmp-doc :source :my-textbook :trust 98 :stream nil)
                      (declare (ignore _nt))
                      (assert (= nf 1))
                      (assert (= np 1))
                      (assert (= (trust :my-textbook) 98)))
                    (let ((hits (lookup "silicon dangling bonds")))
                      (assert (= (length hits) 1))
                      (assert (eq (getf (first hits) :source) :my-textbook))
                      (assert (= (getf (first hits) :trust) 98))))
               (when (probe-file tmp-doc) (delete-file tmp-doc))))
           (close-kb)

           (format t "~&All source-of-truth (Phase 1..5 + V3 Passages & Library) tests PASSED.~%")
           t)
      (disable-auto-save)
      (close-kb)
      (when (probe-file tmp-kb) (delete-file tmp-kb))
      (when (probe-file tmp-lmdb)
        (uiop:delete-directory-tree (uiop:ensure-directory-pathname tmp-lmdb) :validate t)))))
