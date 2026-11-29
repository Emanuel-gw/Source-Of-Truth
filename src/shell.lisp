;;;; ==========================================================================
;;;; src/shell.lisp
;;;;
;;;; A friendly, paren-free interactive terminal shell (SOT:SHELL) on top of
;;;; the Source of Truth verb API.
;;;;
;;;; Examples at the sot> prompt:
;;;;   sot> ask paris located-in earth
;;;;   sot> explain paris located-in earth
;;;;   sot> tell eiffel-tower located-in paris
;;;;   sot> assign robin status healthy
;;;;   sot> forget eiffel-tower located-in paris
;;;;   sot> inspect mercury
;;;;   sot> find mercury
;;;;   sot> rule if ?x is-a bird then ?x can fly unless ?x is-a penguin
;;;;   sot> forbid (?x can ?a) and (?x cannot ?a)
;;;;   sot> conflicts
;;;;   sot> resolve 1 keep robin cannot fly
;;;;   sot> help
;;;;   sot> quit
;;;;
;;;; Tip: lines starting with '(' are evaluated as raw Lisp expressions!
;;;; ==========================================================================

(in-package #:source-of-truth)

(defun shell-print-help ()
  (format t "~%Available commands (no parentheses needed!):~%")
  (format t "  q <English question>             Smart query: local triples -> local passages -> online consensus~%")
  (format t "  define <anything> [save]         VERB + EVERYTHING ELSE: local passage -> multi-source online (+ optional 'save')~%")
  (format t "  about <anything> / lookup <q>    Search local Verified Passage Store (<1ms, offline)~%")
  (format t "  note <topic> :: <text>           Store a multi-sentence verified note/passage locally~%")
  (format t "  passages / forget-note <topic>   List or delete stored local passages~%")
  (format t "  online <claim> / verify <claim>  Force live multi-source consensus (+ optional 'apply'/'save')~%")
  (format t "  ask <query> [at <year>]          Direct local LMDB query (<1ms, optional historical :at)~%")
  (format t "  explain <fact> [at <year>]       Show provenance, trust & proof tree~%")
  (format t "  tell <S P O> [from Y] [to Y]     Assert a fact (auto-disambiguates labels!)~%")
  (format t "  assign <S> <P> <O>               Set/overwrite a property~%")
  (format t "  forget <S> <P> <O>               Retract a fact & cascade via Truth Maintenance~%")
  (format t "  trust <source> [0..100]          Get or set trust score for a source~%")
  (format t "  inspect <name>                   Inspect an entity or rule~%")
  (format t "  status / rules / relations       Show all rules, relations, constraints & trust~%")
  (format t "  find <label>                     Disambiguate entities by name~%")
  (format t "  rule [name] if ... then ...      Register a compiled rule (optional: unless ...)~%")
  (format t "  except <cond> from <rule>        Add an exception to an existing rule~%")
  (format t "  forbid <A> and <B>               Add a contradiction constraint~%")
  (format t "  learn <concept>                  Induce & compile a classification rule~%")
  (format t "  conflicts                        List flagged contradictions with trust scores~%")
  (format t "  resolve <id> keep <S P O>        Resolve conflict #id by keeping <S P O>~%")
  (format t "  resolve <id> by trust            Auto-resolve conflict #id using source trust~%")
  (format t "  save <file> / load <file>        Save or load a portable .lisp snapshot~%")
  (format t "  backup <file> / restore <file>   Export/import ONLY your personal layer (passages/rules/trust)~%")
  (format t "  model [name|index]               List installed GGUF models or switch llama-server on the fly~%")
  (format t "  (<lisp-form>)                    Run any raw Lisp expression directly~%")
  (format t "  quit / exit                      Close KB cleanly and exit~%~%"))

(defun parse-shell-at (str)
  "Extract optional trailing 'at <int>' from STR. Returns (values base-str at-int)."
  (let* ((tokens (tokenize-string str))
         (at-pos (position "AT" tokens :test #'string-equal :from-end t)))
    (if (and at-pos (= (+ at-pos 2) (length tokens)))
        (let ((val (parse-integer (nth (1+ at-pos) tokens) :junk-allowed t)))
          (if val
              (values (format nil "~{~A~^ ~}" (subseq tokens 0 at-pos)) val)
              (values str nil)))
        (values str nil))))

(defun parse-shell-tell-args (str)
  "Parse '<S> <P> <O> [source <src>] [from <int>] [to <int>]'.
Returns (values triple-str source from-int to-int)."
  (let* ((tokens (tokenize-string str))
         (triple-str (format nil "~{~A~^ ~}" (subseq tokens 0 (min 3 (length tokens)))))
         (rest-toks (nthcdr 3 tokens))
         (source :user)
         (from nil)
         (to nil))
    (loop while rest-toks do
      (let ((kw (pop rest-toks))
            (val (pop rest-toks)))
        (cond
          ((string-equal kw "from")   (setf from (parse-integer val)))
          ((string-equal kw "to")     (setf to (parse-integer val)))
          ((string-equal kw "source") (setf source (intern (string-upcase val) :keyword)))
          (t (error "Unknown TELL modifier ~S (expected FROM, TO, or SOURCE)." kw)))))
    (values triple-str source from to)))

(defun split-first-word (line)
  "Return (values first-word rest-of-line) trimmed of whitespace."
  (let* ((trimmed (string-trim '(#\Space #\Tab #\Return #\Newline) line))
         (space-pos (position-if (lambda (c) (member c '(#\Space #\Tab))) trimmed)))
    (if space-pos
        (values (subseq trimmed 0 space-pos)
                (string-trim '(#\Space #\Tab) (subseq trimmed (1+ space-pos))))
        (values trimmed ""))))

(defun print-shell-ask-result (result)
  "Pretty-print ASK output in the interactive shell, automatically hydrating
and caching any missing Wikidata Q<N>/P<N> labels on demand (capped to avoid E2BIG)."
  (cond
    ((or (eq result t) (null result))
     (format t "~&~S~%" result))
    ((and (listp result) (not (consp (first result))))
     (let ((shown (subseq result 0 (min (length result) 50))))
       (hydrate-wikidata-labels shown)
       (dolist (item shown)
         (format t "~&  - ~A~%" (entity-display-name item)))
       (when (> (length result) 50)
         (format t "~&  ... (+~D more)~%" (- (length result) 50)))))
    (t
     (let ((shown (subseq result 0 (min (length result) 50))))
       (hydrate-wikidata-labels (loop for b in shown append (mapcar #'cdr b)))
       (dolist (bindings shown)
         (format t "~&  - ~{~A~^, ~}~%"
                 (mapcar (lambda (pair)
                           (format nil "~A = ~A"
                                   (car pair)
                                   (entity-display-name (cdr pair))))
                         bindings)))
       (when (> (length result) 50)
         (format t "~&  ... (+~D more)~%" (- (length result) 50)))))))

(defun print-shell-find (label-str)
  "Pretty-print FIND results with auto-hydrated entity and type labels."
  (let ((entries (find-entity label-str :stream nil)))
    (if (null entries)
        (format t "~&No entities found matching ~S.~%" label-str)
        (progn
          (hydrate-wikidata-labels
           (loop for e in entries
                 append (cons (first e) (getf (rest e) :types))))
          (dolist (e entries)
            (let ((id (first e))
                  (types (getf (rest e) :types))
                  (desc (getf (rest e) :description)))
              (format t "~&  ~A~@[  [types: ~{~A~^, ~}]~]~@[  -- ~A~]~%"
                      (entity-display-name id)
                      (when types (mapcar #'entity-display-name types))
                      desc)))))))

(defun print-shell-inspect (name-str)
  "Pretty-print INSPECT output with auto-hydrated Q<N> and P<N> labels."
  (let* ((*package* *sot-package*)
         (norm (normalize-atom name-str))
         (rule-obj (find-rule norm)))
    (if rule-obj
        (inspect norm :stream t)
        (let ((cands (resolve-entity-candidates norm)))
          (hydrate-wikidata-labels cands)
          (dolist (id cands)
            (let* ((desc (store-get-description id))
                   (facts (sort (copy-list (store-query-triples id :any :any))
                                #'string< :key #'prin1-to-string))
                   (shown (subseq facts 0 (min (length facts) 50))))
              (hydrate-wikidata-labels
               (loop for f in shown append f))
              (format t "~&Entity ~A (~D fact~:P~@[, showing first 50~])~%"
                      (entity-display-name id)
                      (length facts)
                      (> (length facts) 50))
              (when desc
                (format t "  Description: ~A~%" desc))
              (dolist (f shown)
                (format t "    ~A~%" (format-triple-human f)))))))))

(defun print-shell-predicates (name-str)
  "Print ALL distinct predicates present on an entity (both entity-graph and
literal triples) without the 50-fact truncation of INSPECT."
  (let* ((*package* *sot-package*)
         (norm (normalize-atom name-str))
         (cands (resolve-entity-candidates norm)))
    (hydrate-wikidata-labels cands)
    (dolist (id cands)
      (let* ((desc (store-get-description id))
             (facts (store-query-triples id :any :any))
             (seen (make-hash-table :test #'equal))
             (preds '()))
        (dolist (f facts)
          (let ((p (second f)))
            (unless (gethash p seen)
              (setf (gethash p seen) t)
              (push p preds))))
        (hydrate-wikidata-labels preds)
        (let ((display-preds (sort (mapcar #'entity-display-name preds) #'string<)))
          (format t "~&Entity ~A (~D distinct predicate~:P, ~D fact~:P)~%"
                  (entity-display-name id)
                  (length display-preds)
                  (length facts))
          (when desc
            (format t "  Description: ~A~%" desc))
          (dolist (dp display-preds)
            (format t "  - ~A~%" dp)))))))

(defparameter *shell-write-commands*
  '("tell" "assign" "forget" "note" "forget-note"
    "rule" "except" "forbid" "learn" "resolve" "save" "load" "backup" "restore")
  "Commands blocked when HANDLE-SHELL-COMMAND runs with :READ-ONLY T.")

(defun handle-shell-command (line &key (allow-eval t) (read-only nil))
  "Execute one line from the interactive shell. Returns :QUIT to exit.
When :ALLOW-EVAL NIL, raw Lisp expressions starting with '(' are rejected.
When :READ-ONLY T, all mutating verbs and :APPLY/:SAVE flags are rejected."
  (let ((*package* *sot-package*)
        (*auto-hydrate-labels* (and *auto-hydrate-labels* (not read-only)))
        (trimmed (string-trim '(#\Space #\Tab #\Return #\Newline) line)))
    (when (zerop (length trimmed))
      (return-from handle-shell-command nil))
    ;; Allow raw Lisp expressions ONLY when :ALLOW-EVAL T
    (when (char= (char trimmed 0) #\()
      (unless allow-eval
        (format t "~&[Forbidden] Raw Lisp evaluation is disabled in this mode.~%")
        (return-from handle-shell-command nil))
      (let* ((*read-eval* nil)
             (result (eval (read-from-string trimmed))))
        (format t "~&=> ~S~%" result)
        (return-from handle-shell-command nil)))
    (multiple-value-bind (cmd rest)
        (split-first-word trimmed)
      (when (and read-only
                 (or (member cmd *shell-write-commands* :test #'string-equal)
                     (and (string-equal cmd "trust")
                          (multiple-value-bind (_s score-str) (split-first-word rest)
                            (declare (ignore _s))
                            (plusp (length score-str))))))
        (format t "~&[Forbidden] Write command ~S is disabled in read-only mode.~%" cmd)
        (return-from handle-shell-command nil))
      (cond
        ((or (string-equal cmd "quit") (string-equal cmd "exit"))
         :quit)
        ((string-equal cmd "help")
         (shell-print-help))
        ((or (string-equal cmd "q") (string-equal cmd "?"))
         (if (zerop (length rest))
             (shell-print-help)
             (smart-ask rest :stream t)))
        ((or (string-equal cmd "define") (string-equal cmd "about"))
         (if (zerop (length rest))
             (format t "~&Usage: ~A <anything> [save]~%" cmd)
             (let* ((toks (tokenize-string rest))
                    (wants-save (and toks (string-equal (car (last toks)) "SAVE")))
                    (save-p (and wants-save (not read-only)))
                    (topic (if wants-save
                               (format nil "~{~A~^ ~}" (butlast toks))
                               rest)))
               (when (and wants-save read-only)
                 (format t "~&[Forbidden] 'save' is disabled in read-only mode.~%")
                 (return-from handle-shell-command nil))
               (define topic :save save-p :stream t))))
        ((string-equal cmd "lookup")
         (if (zerop (length rest))
             (format t "~&Usage: lookup <keywords or topic>~%")
             (lookup rest :limit 5 :stream t)))
        ((string-equal cmd "note")
         (let ((sep (search "::" rest)))
           (if (and sep (plusp sep))
               (let* ((topic (string-trim '(#\Space #\Tab) (subseq rest 0 sep)))
                      (body  (string-trim '(#\Space #\Tab) (subseq rest (+ sep 2))))
                      (p (note topic body)))
                 (format t "~&Saved verified passage ~S (slug: ~A).~%"
                         (getf p :title) (getf p :topic)))
               (format t "~&Usage: note <topic> :: <full explanation text>~%"))))
        ((string-equal cmd "passages")
         (let ((ps (list-passages :limit 30)))
           (if (null ps)
               (format t "~&No verified passages stored locally yet.~%")
               (progn
                 (format t "~&Stored Verified Passages (~D total):~%" (passage-count))
                 (dolist (p ps)
                   (format-passage p :stream t))))))
        ((string-equal cmd "forget-note")
         (if (zerop (length rest))
             (format t "~&Usage: forget-note <topic>~%")
             (if (forget-passage rest)
                 (format t "~&Deleted passage ~S.~%" rest)
                 (format t "~&No passage found for ~S.~%" rest))))
        ((string-equal cmd "ask")
         (multiple-value-bind (q at) (parse-shell-at rest)
           (print-shell-ask-result (ask q :at at))))
        ((string-equal cmd "explain")
         (multiple-value-bind (f at) (parse-shell-at rest)
           (explain f :at at :stream t)))
        ((or (string-equal cmd "verify") (string-equal cmd "online"))
         (if (zerop (length rest))
             (let* ((port (or (uiop:getenv "SOT_LLM_PORT") "8089"))
                    (url  (format nil "http://127.0.0.1:~A/health" port))
                    (up   (zerop (nth-value 2 (uiop:run-program
                                               (list "curl" "-sf" url)
                                               :ignore-error-status t)))))
               (format t "~&Local LLM runner (127.0.0.1:~A): ~A~%"
                       port (if up "ONLINE (ready)" "STARTING / OFFLINE"))
               (format t "Usage: ~A <claim or question> [apply|save]~%" cmd))
             (let* ((toks (tokenize-string rest))
                    (last-tok (car (last toks)))
                    (wants-apply (and toks (or (string-equal last-tok "APPLY")
                                               (string-equal last-tok "SAVE"))))
                    (claim (if wants-apply
                               (format nil "~{~A~^ ~}" (butlast toks))
                               rest)))
               (when (and wants-apply read-only)
                 (format t "~&[Forbidden] 'apply'/'save' is disabled in read-only mode.~%")
                 (return-from handle-shell-command nil))
               (verify claim :apply wants-apply :stream t))))
        ((string-equal cmd "tell")
         (multiple-value-bind (triple-str src vf vt) (parse-shell-tell-args rest)
           (multiple-value-bind (triple derived new-conflicts)
               (tell triple-str :source src :from vf :to vt)
             (when triple (hydrate-wikidata-labels triple))
             (format t "~&OK: ~A~@[ (derived ~D)~]~@[ (~D conflict~:P)~]~%"
                     (if triple (format-triple-human triple) "NIL")
                     (when derived (length derived))
                     (when new-conflicts (length new-conflicts))))))
        ((string-equal cmd "trust")
         (if (zerop (length rest))
             (let ((pairs '()))
               (maphash (lambda (k v) (push (cons k v) pairs)) *source-trust*)
               (dolist (p (sort pairs #'> :key #'cdr))
                 (format t "~&  ~S = ~D~%" (car p) (cdr p))))
             (multiple-value-bind (src-str score-str) (split-first-word rest)
               (if (zerop (length score-str))
                   (format t "~&Trust(~A) = ~D~%" src-str (trust src-str))
                   (format t "~&Trust(~A) set to ~D~%"
                           src-str (trust src-str (parse-integer score-str)))))))
        ((or (string-equal cmd "status") (string-equal cmd "stats"))
         (status :stream t))
        ((string-equal cmd "rules")
         (let ((rs (list-rules)))
           (if (null rs)
               (format t "~&No rules registered.~%")
               (dolist (r rs)
                 (format t "~&  ~A: IF ~S THEN ~S~@[ UNLESS ~S~]~%"
                         (rule-name r) (rule-when-patterns r)
                         (rule-then-patterns r) (rule-unless-patterns r))))))
        ((string-equal cmd "relations")
         (let ((rels (list-relations)))
           (if (null rels)
               (format t "~&No relations registered.~%")
               (dolist (r rels)
                 (format t "~&  ~A~:[~; :unique~]~:[~; :transitive~]~:[~; :lazy~]~%"
                         (relation-spec-name r)
                         (relation-spec-unique-p r)
                         (relation-spec-transitive-p r)
                         (relation-spec-lazy-p r))))))
        ((string-equal cmd "constraints")
         (let ((cs (list-constraints)))
           (if (null cs)
               (format t "~&No FORBID constraints registered.~%")
               (dolist (c cs)
                 (format t "~&  ~A: ~S~%" (constraint-name c) (constraint-patterns c))))))
        ((string-equal cmd "assign")
         (multiple-value-bind (triple retracted _derived)
             (assign rest)
           (declare (ignore _derived))
           (when triple (hydrate-wikidata-labels triple))
           (format t "~&Assigned: ~A~@[ (replaced ~D old)~]~%"
                   (format-triple-human triple)
                   (when retracted (length retracted)))))
        ((string-equal cmd "forget")
         (let ((gone (forget rest)))
           (hydrate-wikidata-labels (collect-triple-atoms gone))
           (format t "~&Forgot ~D belief~:P~@[: ~{~A~^, ~}~]~%"
                   (length gone)
                   (when gone (mapcar #'format-triple-human gone)))))
        ((string-equal cmd "inspect")
         (print-shell-inspect rest))
        ((or (string-equal cmd "predicates") (string-equal cmd "preds"))
         (print-shell-predicates rest))
        ((or (string-equal cmd "find") (string-equal cmd "find-entity"))
         (print-shell-find rest))
        ((string-equal cmd "rule")
         ;; Supports "rule if ..." (auto-named) or "rule my-name if ..."
         (multiple-value-bind (first-tok after-first)
             (split-first-word rest)
           (let ((r (if (string-equal first-tok "if")
                        (register :rule rest)
                        (register :rule (normalize-atom first-tok) after-first))))
             (format t "~&Registered & compiled rule ~A.~%" (rule-name r)))))
        ((string-equal cmd "except")
         (let* ((tokens (tokenize-string rest))
                (from-pos (position "FROM" tokens :test #'string-equal)))
           (unless (and from-pos (< (1+ from-pos) (length tokens)))
             (error "Usage: except <condition> from <rule-name>"))
           (let* ((cond-str (format nil "~{~A~^ ~}" (subseq tokens 0 from-pos)))
                  (rule-name (normalize-atom (nth (1+ from-pos) tokens))))
             (except cond-str :from rule-name)
             (format t "~&Added exception to rule ~A.~%" rule-name))))
        ((string-equal cmd "forbid")
         (let ((c (forbid rest)))
           (format t "~&Registered constraint ~A.~%" (constraint-name c))))
        ((string-equal cmd "learn")
         (learn :concept rest :trace t))
        ((string-equal cmd "conflicts")
         (conflicts :stream t))
        ((string-equal cmd "resolve")
         (multiple-value-bind (id-str after-id)
             (split-first-word rest)
           (let ((id (parse-integer id-str)))
             (multiple-value-bind (kw after-kw) (split-first-word after-id)
               (if (and (string-equal kw "by") (string-equal after-kw "trust"))
                   (multiple-value-bind (_retracted winner) (resolve id :by :trust)
                     (declare (ignore _retracted))
                     (hydrate-wikidata-labels winner)
                     (format t "~&Resolved conflict #~D by trust -> kept ~A~%"
                             id (format-triple-human winner)))
                   (let ((keep-str (if (string-equal kw "keep") after-kw after-id)))
                     (resolve id :keep keep-str)
                     (format t "~&Resolved conflict #~D.~%" id)))))))
        ((string-equal cmd "save")
         (save rest)
         (format t "~&Saved snapshot to ~A.~%" rest))
        ((string-equal cmd "load")
         (multiple-value-bind (nb nr nc) (load-kb rest)
           (format t "~&Loaded ~A (~D beliefs, ~D rules, ~D conflicts).~%"
                   rest nb nr nc)))
        ((string-equal cmd "backup")
         (let ((target (if (plusp (length rest)) rest "backups/sot-personal.lisp")))
           (export-personal-layer target :stream t)))
        ((string-equal cmd "restore")
         (if (zerop (length rest))
             (format t "~&Usage: restore <personal-backup-file.lisp>~%")
             (import-personal-layer rest :stream t)))
        ((string-equal cmd "model")
         (let ((script (resolve-llm-script "model-manager.py")))
           (if (null script)
               (format t "~&[Offline] SoT-LLM not found (set SOT_LLM_DIR or clone sibling ../SoT-LLM).~%")
               (if (zerop (length rest))
                   (let ((out (uiop:run-program (list "python3" script "list")
                                                :output :string :ignore-error-status t)))
                     (write-string out))
                   (if read-only
                       (format t "~&[Forbidden] Switching models is disabled in read-only mode.~%")
                       (let ((out (uiop:run-program (list "python3" script "switch" rest)
                                                    :output :string :error-output :output
                                                    :ignore-error-status t)))
                         (write-string out)))))))
        (t
         (format t "~&Unknown command ~S. Type 'help' for a list of commands.~%" cmd))))))

(defun shell (&key (kb-path nil))
  "Start the paren-free interactive Source of Truth shell.
Optionally opens an LMDB database at KB-PATH first."
  (when kb-path
    (open-kb kb-path))
  (format t "~%Source of Truth interactive shell.~%")
  (when (lmdb-store-p *store*)
    (format t "Database: ~A (LMDB ACID disk-backed)~%" (lmdb-store-path *store*)))
  (format t "Type 'help' for commands, or 'quit' to exit.~%~%")
  (unwind-protect
       (loop
         (format t "sot> ")
         (finish-output)
         (let ((line (read-line *standard-input* nil :eof)))
           (when (eq line :eof)
             (terpri)
             (return))
           (handler-case
               (when (eq (handle-shell-command line) :quit)
                 (return))
             (error (e)
               (format t "~&[Error] ~A~%" e)))))
    (when (lmdb-store-p *store*)
      (close-kb))
    (format t "~&Goodbye!~%"))
  t)

(defun sanitize-worker-output (text)
  "Prevent any literal <<<SOT_END>>> sentinel inside data from desyncing IPC."
  (let ((needle "<<<SOT_END>>>"))
    (if (search needle text)
        (with-output-to-string (out)
          (loop with start = 0
                for pos = (search needle text :start2 start)
                while pos do
                  (write-string text out :start start :end pos)
                  (write-string "<SOT_END>" out)
                  (setf start (+ pos (length needle)))
                finally (write-string text out :start start)))
        text)))

(defun worker-loop (&key (kb-path nil) (allow-eval nil) (read-only nil))
  "Machine-readable persistent REPL loop for the HTTP & MCP servers.
Defaults to :ALLOW-EVAL NIL. Pass :READ-ONLY T for the public HTTP server so
write verbs and :APPLY/:SAVE are enforced inside Common Lisp itself."
  (let ((*auto-hydrate-labels* (and *auto-hydrate-labels* (not read-only))))
    (when kb-path
      (open-kb kb-path :read-only read-only))
    (format t "<<<SOT_READY>>>~%")
    (finish-output)
    (unwind-protect
         (loop
           (let ((line (read-line *standard-input* nil :eof)))
             (when (eq line :eof)
               (return))
             (let* ((quit-p nil)
                    (output
                     (with-output-to-string (*standard-output*)
                       (handler-case
                           (when (eq (handle-shell-command line
                                                           :allow-eval allow-eval
                                                           :read-only read-only)
                                     :quit)
                             (setf quit-p t))
                         (error (e)
                           (format t "[Error] ~A~%" e))))))
               (let ((safe-out (sanitize-worker-output output)))
                 (when (plusp (length safe-out))
                   (write-string safe-out)
                   (unless (char= (char safe-out (1- (length safe-out))) #\Newline)
                     (terpri))))
               (format t "<<<SOT_END>>>~%")
               (finish-output)
               (when quit-p
                 (return)))))
      (when (lmdb-store-p *store*)
        (close-kb))))
  t)
