;;;; ==========================================================================
;;;; symbolic-ai.lisp
;;;;
;;;; A minimal, zero-dependency Proof of Concept for a self-modifying
;;;; Symbolic AI / semantic expert system in ANSI Common Lisp (SBCL).
;;;;
;;;; Core Components:
;;;;   1. Fact Store (Working Memory)  - S-expression triple store + persistence
;;;;   2. Pattern Matcher              - Unification of (?var ...) patterns
;;;;   3. Rule Macro (defrule)         - Declarative rules compiled to functions
;;;;   4. Inference Engine             - Forward-chaining fixed-point loop
;;;;   5. Self-Modification Hook       - Runtime rule synthesis, compile & save
;;;;   6. Demo & Self-Test             - Symbolic concept acquisition in action
;;;;
;;;; Quick Start in SBCL:
;;;;   $ sbcl --load symbolic-ai.lisp
;;;;   * (symbolic-ai:run-demo)
;;;;
;;;; Or enter the package to experiment interactively:
;;;;   * (in-package #:symbolic-ai)
;;;;   * (run-demo)
;;;; ==========================================================================

;;; --------------------------------------------------------------------------
;;; 0. Package Definition
;;; --------------------------------------------------------------------------
;;; Packages in Common Lisp are namespaces for symbols. Using #:name (an
;;; uninterned symbol) in DEFPACKAGE is idiomatic so we don't pollute the
;;; caller's package with symbol names.

(defpackage #:symbolic-ai
  (:use #:cl)
  (:export
   ;; Fact store (working memory)
   #:*facts*
   #:assert-fact
   #:retract-fact
   #:fact-exists-p
   #:list-facts
   #:clear-facts
   #:save-facts
   #:load-facts
   ;; Pattern matching / querying
   #:variable-p
   #:query
   ;; Rules & macro
   #:*rules*
   #:rule
   #:rule-name
   #:rule-doc
   #:rule-source
   #:rule-fn
   #:defrule
   #:list-rules
   #:find-rule
   #:remove-rule
   #:clear-rules
   ;; Inference engine
   #:run-inference
   ;; Self-modification & persistence
   #:install-rule-from-sexp
   #:save-rules
   #:load-rules
   ;; Concept acquisition & demo
   #:induce-concept-rule
   #:run-demo
   #:run-tests))

(in-package #:symbolic-ai)

;;; --------------------------------------------------------------------------
;;; 1. Fact Store (Working Memory)
;;; --------------------------------------------------------------------------
;;; Facts are represented as 3-element lists (triples):
;;;   (subject predicate object)
;;; Examples:
;;;   (sparrow is-a bird)
;;;   (sparrow has-feature feathers)
;;;   (bird is-a animal)
;;;
;;; We store them in a hash table keyed by the triple itself, using #'EQUAL
;;; as the equality test (because two lists with the same elements are EQUAL,
;;; not EQ). This gives O(1) duplicate detection and lookup.
;;;
;;; Note on *earmuffs*: Global special (dynamically scoped) variables are
;;; conventionally wrapped in asterisks (*like-this*). DEFVAR sets a value
;;; only if the variable is currently unbound; DEFPARAMETER always resets it
;;; when the file is reloaded.

(defparameter *facts* (make-hash-table :test #'equal)
  "Working memory: hash table mapping (subject predicate object) triples to T.")

(defun valid-triple-p (fact)
  "Return T if FACT is a proper 3-element list (subject predicate object)."
  (and (listp fact)
       (= (length fact) 3)))

(defun assert-fact (fact)
  "Add FACT to working memory.
Returns T if FACT was newly added, or NIL if it was already known."
  (unless (valid-triple-p fact)
    (error "Facts must be 3-element lists (subject predicate object), got: ~S" fact))
  ;; GETHASH returns two values: (value found-p). We only care about found-p.
  (multiple-value-bind (_value already-present-p)
      (gethash fact *facts*)
    (declare (ignore _value))
    (if already-present-p
        nil
        (progn
          (setf (gethash fact *facts*) t)
          t))))

(defun retract-fact (fact)
  "Remove FACT from working memory. Returns T if it existed, NIL otherwise."
  (remhash fact *facts*))

(defun fact-exists-p (fact)
  "Return T if FACT is currently in working memory, NIL otherwise."
  ;; Second return value of GETHASH is a strict boolean (T or NIL).
  (nth-value 1 (gethash fact *facts*)))

(defun clear-facts ()
  "Remove all facts from working memory."
  (clrhash *facts*)
  t)

(defun list-facts ()
  "Return a deterministic, sorted list of all facts in working memory."
  (let ((results '()))
    (maphash (lambda (triple _present)
               (declare (ignore _present))
               (push triple results))
             *facts*)
    ;; Sort by printed representation so output is clean and reproducible.
    (sort results #'string< :key #'prin1-to-string)))

(defun save-facts (filepath)
  "Persist all current facts to FILEPATH as readable S-expressions."
  (with-open-file (out filepath
                       :direction :output
                       :if-exists :supersede
                       :if-does-not-exist :create)
    ;; WITH-STANDARD-IO-SYNTAX ensures symbols, lists, and readtable settings
    ;; are printed in a portable, re-readable way.
    (with-standard-io-syntax
      (let ((*package* (find-package '#:symbolic-ai))
            (*print-pretty* t))
        (format out ";;; Persisted Symbolic AI Facts~%")
        (write (list-facts) :stream out)
        (terpri out))))
  filepath)

(defun load-facts (filepath &key (clear nil))
  "Load facts from FILEPATH into working memory.
If :CLEAR T is passed, existing facts are cleared first.
Returns the number of newly asserted facts."
  (when clear
    (clear-facts))
  (let ((added 0))
    (with-open-file (in filepath :direction :input)
      (with-standard-io-syntax
        ;; Binding *READ-EVAL* to NIL is an important Common Lisp security
        ;; habit: it prevents #. read-time code execution from untrusted files.
        (let ((*read-eval* nil)
              (*package* (find-package '#:symbolic-ai)))
          (let ((triples (read in nil nil)))
            (dolist (triple triples)
              (when (assert-fact triple)
                (incf added)))))))
    added))

;;; --------------------------------------------------------------------------
;;; 2. Pattern Matching & Querying
;;; --------------------------------------------------------------------------
;;; Rules match against facts using patterns containing variables.
;;; Any symbol whose name starts with #\? (like ?x, ?animal, ?feat) is a
;;; pattern variable.
;;;
;;; Variable bindings are represented as an association list (alist):
;;;   ((?x . sparrow) (?y . bird))
;;;
;;; Because alists are immutable when extended via ACONS, backtracking across
;;; multiple candidate facts is effortless and bug-free.

;;; EVAL-WHEN (:compile-toplevel :load-toplevel :execute) ensures these helper
;;; functions are available at compile time too, because the DEFRULE macro
;;; calls them during macroexpansion when compiling a file with COMPILE-FILE.
(eval-when (:compile-toplevel :load-toplevel :execute)
  (defun variable-p (x)
    "Return T if X is a pattern variable (a symbol whose name starts with '?')."
    (and (symbolp x)
         (plusp (length (symbol-name x)))
         (char= (char (symbol-name x) 0) #\?)))

  (defun collect-variables (form)
    "Return a deduplicated list of all ?variables appearing anywhere in FORM."
    (let ((vars '()))
      (labels ((walk (x)
                 (cond
                   ((variable-p x) (pushnew x vars))
                   ((consp x)
                    (walk (car x))
                    (walk (cdr x))))))
        (walk form))
      (nreverse vars))))

(defun lookup-binding (var bindings)
  "Look up VAR in the alist BINDINGS. Returns (values value found-p)."
  (let ((pair (assoc var bindings)))
    (if pair
        (values (cdr pair) t)
        (values nil nil))))

(defun match-atom (pattern-elem fact-elem bindings)
  "Match a single element of a pattern against a concrete fact element.
Returns (values updated-bindings matched-p)."
  (cond
    ;; Case 1: Pattern element is a variable (e.g. ?x)
    ((variable-p pattern-elem)
     (multiple-value-bind (bound-val bound-p)
         (lookup-binding pattern-elem bindings)
       (if bound-p
           ;; Already bound: must equal the existing binding.
           (if (equal bound-val fact-elem)
               (values bindings t)
               (values nil nil))
           ;; Unbound: extend the alist with a new binding.
           (values (acons pattern-elem fact-elem bindings) t))))
    ;; Case 2: Pattern element is a literal constant (e.g. IS-A or BIRD)
    ((equal pattern-elem fact-elem)
     (values bindings t))
    ;; Case 3: Mismatch
    (t
     (values nil nil))))

(defun match-triple (pattern fact &optional (bindings '()))
  "Match a 3-element PATTERN against a concrete FACT given BINDINGS.
Returns (values new-bindings matched-p)."
  (let ((current bindings))
    (loop for p in pattern
          for f in fact
          do (multiple-value-bind (next matched-p)
                 (match-atom p f current)
               (unless matched-p
                 (return-from match-triple (values nil nil)))
               (setf current next)))
    (values current t)))

(defun match-patterns (patterns facts-list &optional (bindings-list (list '())))
  "Join a list of antecedent PATTERNS against FACTS-LIST.
Returns a list of all binding alists that simultaneously satisfy all PATTERNS."
  (if (null patterns)
      bindings-list
      (let ((first-pat (first patterns))
            (next-bindings '()))
        ;; For every partial binding so far, try matching FIRST-PAT against
        ;; every known fact.
        (dolist (bindings bindings-list)
          (dolist (fact facts-list)
            (multiple-value-bind (new-bindings matched-p)
                (match-triple first-pat fact bindings)
              (when matched-p
                (push new-bindings next-bindings)))))
        ;; Recurse on the remaining patterns with the extended bindings.
        (match-patterns (rest patterns) facts-list (nreverse next-bindings)))))

(defun instantiate (template bindings)
  "Substitute pattern variables in TEMPLATE using BINDINGS.
Works recursively on nested lists as well as simple triples."
  (cond
    ((variable-p template)
     (multiple-value-bind (val found-p)
         (lookup-binding template bindings)
       (if found-p
           val
           (error "Unbound variable ~S in template with bindings ~S"
                  template bindings))))
    ((consp template)
     (cons (instantiate (car template) bindings)
           (instantiate (cdr template) bindings)))
    (t template)))

(defun query (&rest patterns)
  "Interactive helper: return all binding alists matching PATTERNS in *FACTS*.
Example: (query '(?x is-a bird) '(?x has-feature ?f))"
  (match-patterns patterns (list-facts)))

;;; --------------------------------------------------------------------------
;;; 3. Rule Representation & The DEFRULE Macro
;;; --------------------------------------------------------------------------
;;; Each rule is stored as a DEFSTRUCT containing:
;;;   - NAME:   a symbol uniquely identifying the rule
;;;   - DOC:    optional documentation string
;;;   - SOURCE: the original (defrule ...) S-expression (for inspection & saving!)
;;;   - FN:     a *compiled* Lisp function of one argument (facts-list) that
;;;             returns a list of newly derived fact triples (and runs any :do
;;;             actions).
;;;
;;; Why a macro?
;;; DEFRULE lets us write clean, declarative rules like:
;;;
;;;   (defrule transitivity
;;;     "If X is-a Y and Y is-a Z, then X is-a Z."
;;;     :when ((?x is-a ?y)
;;;            (?y is-a ?z))
;;;     :then ((?x is-a ?z)))
;;;
;;; At macroexpansion time, DEFRULE parses the declarative syntax and emits
;;; Lisp code that builds a native compiled closure via (compile nil ...).

(defstruct rule
  "A compiled production rule in the expert system."
  (name   nil :type symbol)
  (doc    ""  :type string)
  (source nil)
  (fn     nil :type function))

(defparameter *rules* (make-hash-table :test #'eq)
  "Active rule registry: hash table mapping rule-name symbol -> RULE struct.")

(defun register-rule (rule-obj)
  "Register RULE-OBJ in *RULES* (replacing any existing rule with the same name)."
  (setf (gethash (rule-name rule-obj) *rules*) rule-obj)
  rule-obj)

(defun find-rule (name)
  "Look up a rule by its NAME symbol."
  (gethash name *rules*))

(defun remove-rule (name)
  "Remove rule NAME from *RULES*. Returns T if removed, NIL otherwise."
  (remhash name *rules*))

(defun clear-rules ()
  "Remove all rules from *RULES*."
  (clrhash *rules*)
  t)

(defun list-rules ()
  "Return a sorted list of all active RULE structs."
  (let ((results '()))
    (maphash (lambda (_name rule-obj)
               (declare (ignore _name))
               (push rule-obj results))
             *rules*)
    (sort results #'string< :key (lambda (r) (symbol-name (rule-name r))))))

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defun parse-defrule-body (args)
    "Parse optional docstring and keyword clauses (:when, :then, :do) of DEFRULE.
Returns (values doc when-clauses then-clauses do-forms)."
    (let ((doc "")
          (rest args)
          (when-clauses nil)
          (then-clauses nil)
          (do-forms nil))
      (when (stringp (first rest))
        (setf doc (pop rest)))
      (loop while rest do
        (let ((key (pop rest))
              (val (pop rest)))
          (case key
            (:when (setf when-clauses val))
            (:then (setf then-clauses val))
            (:do   (setf do-forms val))
            (otherwise
             (error "Unknown DEFRULE clause keyword: ~S (expected :WHEN, :THEN, or :DO)"
                    key)))))
      (unless when-clauses
        (error "DEFRULE requires a non-empty :WHEN clause."))
      (values doc when-clauses then-clauses do-forms))))

(defmacro defrule (name &body body)
  "Define, compile, and register a declarative forward-chaining rule.

Syntax:
  (defrule rule-name
    \"Optional documentation string.\"
    :when ((?x pred ?y) ...)      ; Antecedent patterns (all must match)
    :then ((?x derived ?z) ...)   ; Consequent fact templates to assert
    :do   ((format t ...)))       ; Optional Lisp forms (pattern ?vars are bound!)

How it works:
  1. Parses the :when, :then, and optional :do clauses at macroexpansion time.
  2. Emits a LAMBDA that matches :when patterns against working memory,
     instantiates :then templates, and executes any :do forms with matched
     ?variables lexically bound.
  3. Registers the resulting RULE struct in *RULES* along with its original
     S-expression source (enabling persistence and introspection)."
  (multiple-value-bind (doc when-clauses then-clauses do-forms)
      (parse-defrule-body body)
    ;; GENSYM creates fresh, uninterned symbols so our macro expansion can
    ;; never accidentally capture a user's variable names (macro hygiene).
    (let* ((facts-var    (gensym "FACTS-"))
           (bindings-var (gensym "BINDINGS-"))
           (derived-var  (gensym "DERIVED-"))
           (source-form  `(defrule ,name ,@body))
           ;; Only bind pattern variables that are actually referenced in :do.
           (do-vars      (when do-forms
                           (intersection (collect-variables when-clauses)
                                         (collect-variables do-forms))))
           (do-binding-forms
             (mapcar (lambda (v)
                       `(,v (nth-value 0 (lookup-binding ',v ,bindings-var))))
                     do-vars)))
      ;; Backquote (`) builds a template of Lisp code to return.
      ;; Comma (,) evaluates an expression and splices its value into the template.
      ;; Comma-at (,@) splices a list of forms inline.
      `(register-rule
        (make-rule
         :name ',name
         :doc ,doc
         :source ',source-form
         :fn (lambda (,facts-var)
               (let ((,derived-var '()))
                 (dolist (,bindings-var (match-patterns ',when-clauses ,facts-var))
                   ;; Instantiate each :then template into a concrete fact.
                   ,@(mapcar (lambda (template)
                               `(push (instantiate ',template ,bindings-var)
                                      ,derived-var))
                             then-clauses)
                   ;; Execute optional :do actions with matched ?vars bound.
                   ,@(when do-forms
                       `((let ,do-binding-forms
                           ,@do-forms))))
                 (nreverse ,derived-var))))))))

;;; --------------------------------------------------------------------------
;;; 4. Forward-Chaining Inference Engine
;;; --------------------------------------------------------------------------
;;; Forward chaining (data-driven reasoning):
;;;   Repeat:
;;;     1. Snapshot current facts.
;;;     2. Evaluate every active rule against the facts.
;;;     3. Assert any newly derived facts into working memory.
;;;   Until an entire pass produces ZERO new facts (fixed point reached)
;;;   or MAX-ITERATIONS is exceeded.

(defun run-inference (&key (max-iterations 100) (trace t))
  "Run forward-chaining inference until a fixed point is reached.
Returns (values total-new-facts iterations-run)."
  (let ((all-derived '())
        (iteration 0))
    (loop
      (incf iteration)
      (when (> iteration max-iterations)
        (when trace
          (format t "~&[Inference] Reached max iterations (~D); stopping.~%"
                  max-iterations))
        (return (values (nreverse all-derived) (1- iteration))))
      (let ((facts-snapshot (list-facts))
            (new-in-pass 0))
        (dolist (rule-obj (list-rules))
          ;; FUNCALL invokes the natively compiled function stored in the rule.
          (let ((candidates (funcall (rule-fn rule-obj) facts-snapshot)))
            (dolist (fact candidates)
              (when (assert-fact fact)
                (incf new-in-pass)
                (push fact all-derived)
                (when trace
                  (format t "~&  [Iter ~D] Rule ~A => ~S~%"
                          iteration (rule-name rule-obj) fact))))))
        ;; Fixed-point check: if nothing new was learned this pass, we're done!
        (when (zerop new-in-pass)
          (when trace
            (format t "~&[Inference] Fixed point reached after ~D iteration~:P (~D new fact~:P derived).~%"
                    iteration (length all-derived)))
          (return (values (nreverse all-derived) iteration)))))))

;;; --------------------------------------------------------------------------
;;; 5. Self-Modification Hook & Rule Persistence
;;; --------------------------------------------------------------------------
;;; Because Lisp is homoiconic (code and data share the same S-expression
;;; representation), the system can construct a brand-new `(defrule ...)`
;;; list at runtime, validate it, evaluate & compile it into native machine
;;; code, register it into *RULES*, and save it to disk for future sessions.

(defparameter *learned-rules-file* "learned-rules.lisp"
  "Default file path where runtime-synthesized rules are persisted.")

(defun save-rules (filepath &optional (rules (list-rules)))
  "Persist the S-expression source of RULES to FILEPATH."
  (with-open-file (out filepath
                       :direction :output
                       :if-exists :supersede
                       :if-does-not-exist :create)
    (with-standard-io-syntax
      (let ((*package* (find-package '#:symbolic-ai))
            (*print-pretty* t))
        (format out ";;; Persisted Symbolic AI Rules~%")
        (dolist (r rules)
          (pprint (rule-source r) out)
          (terpri out)
          (terpri out)))))
  filepath)

(defun append-rule-to-file (rule-sexp filepath)
  "Append a single rule S-expression to FILEPATH (creating it if needed)."
  (with-open-file (out filepath
                       :direction :output
                       :if-exists :append
                       :if-does-not-exist :create)
    (with-standard-io-syntax
      (let ((*package* (find-package '#:symbolic-ai))
            (*print-pretty* t))
        (pprint rule-sexp out)
        (terpri out)
        (terpri out))))
  filepath)

(defun install-rule-from-sexp (rule-sexp &key (persist-file nil) (trace t))
  "Self-modification hook: take a runtime-generated (DEFRULE ...) S-expression,
compile and register it via EVAL/COMPILE, and optionally persist it to disk.

Returns the newly registered RULE struct."
  ;; Basic structural validation before evaluating runtime-generated code.
  (unless (and (consp rule-sexp)
               (eq (first rule-sexp) 'defrule)
               (symbolp (second rule-sexp)))
    (error "Expected a (DEFRULE <name> ...) S-expression, got: ~S" rule-sexp))
  ;; Compile a zero-argument thunk wrapping the DEFRULE form into native
  ;; machine code via COMPILE, then invoke it to register the compiled rule.
  (let ((compiled-rule (funcall (compile nil `(lambda () ,rule-sexp)))))
    (unless (and (rule-p compiled-rule)
                 (compiled-function-p (rule-fn compiled-rule)))
      (error "Self-modification failed: rule ~S did not produce a compiled function."
             (second rule-sexp)))
    (when persist-file
      (append-rule-to-file rule-sexp persist-file))
    (when trace
      (format t "~&[Self-Mod] Compiled & installed rule ~A (compiled-function-p = ~A)~%"
              (rule-name compiled-rule)
              (compiled-function-p (rule-fn compiled-rule)))
      (when persist-file
        (format t "~&[Self-Mod] Persisted rule ~A to ~A~%"
                (rule-name compiled-rule) persist-file)))
    compiled-rule))

(defun load-rules (filepath &key (clear nil) (trace nil))
  "Load, compile, and register all (DEFRULE ...) forms from FILEPATH.
Returns the list of loaded RULE structs."
  (when clear
    (clear-rules))
  (let ((loaded '()))
    (with-open-file (in filepath :direction :input)
      (with-standard-io-syntax
        (let ((*read-eval* nil)
              (*package* (find-package '#:symbolic-ai)))
          ;; Use a unique EOF sentinel object so NIL in a file never stops reading.
          (loop with eof = (gensym "EOF-")
                for form = (read in nil eof)
                until (eq form eof)
                do (push (install-rule-from-sexp form :persist-file nil :trace trace)
                         loaded)))))
    (nreverse loaded)))

;;; --------------------------------------------------------------------------
;;; 6. Symbolic Concept Acquisition (Rule Induction)
;;; --------------------------------------------------------------------------
;;; To demonstrate self-modification concretely, here is a simple symbolic
;;; concept learner:
;;;   Given a target category (e.g., BIRD), it inspects all known instances
;;;   (?x is-a BIRD) in working memory, finds the set of features common to
;;;   *every* known instance, and synthesizes a new (DEFRULE ...) S-expression:
;;;
;;;     If ?x has all distinguishing features of BIRD => (?x is-a BIRD)
;;;
;;; It then hands that S-expression to INSTALL-RULE-FROM-SEXP so the system
;;; modifies its own rule base at runtime!

(defun instance-features (entity)
  "Return the list of features F where (ENTITY has-feature F) is known."
  (mapcar (lambda (binding) (cdr (assoc '?f binding)))
          (query `(,entity has-feature ?f))))

(defun induce-concept-rule (category &key (persist-file nil) (trace t))
  "Induce a classification rule for CATEGORY from existing examples in *FACTS*.
Finds features shared by all known instances of CATEGORY, synthesizes a new
DEFRULE S-expression, and installs it via the self-modification hook.

Returns (values installed-rule generated-sexp)."
  ;; 1. Find all known instances of CATEGORY: (?x is-a CATEGORY)
  (let* ((instance-bindings (query `(?x is-a ,category)))
         (instances (mapcar (lambda (b) (cdr (assoc '?x b))) instance-bindings)))
    (when (null instances)
      (error "Cannot induce rule for ~S: no known instances in working memory." category))
    ;; 2. Compute the intersection of features across all known instances.
    (let* ((feature-sets (mapcar #'instance-features instances))
           (common-features
             (reduce (lambda (a b) (intersection a b :test #'equal))
                     feature-sets)))
      (when (null common-features)
        (error "Cannot induce rule for ~S: instances ~S share no common features."
               category instances))
      ;; Sort for deterministic rule generation.
      (setf common-features (sort (copy-list common-features)
                                  #'string< :key #'symbol-name))
      ;; 3. Synthesize the new (DEFRULE ...) S-expression as plain Lisp data!
      (let* ((rule-name (intern (format nil "CLASSIFY-AS-~A" (symbol-name category))
                                (find-package '#:symbolic-ai)))
             (doc (format nil "Learned rule: entities with features ~{~A~^, ~} are ~A."
                          common-features category))
             (conditions (mapcar (lambda (feat) `(?x has-feature ,feat))
                                 common-features))
             (rule-sexp `(defrule ,rule-name
                           ,doc
                           :when ,conditions
                           :then ((?x is-a ,category)))))
        (when trace
          (format t "~&[Learner] Observed ~D instances of ~A: ~S~%"
                  (length instances) category instances)
          (format t "~&[Learner] Common features discovered: ~S~%" common-features)
          (format t "~&[Learner] Synthesized S-expression:~%")
          (let ((*print-pretty* t))
            (pprint rule-sexp))
          (terpri))
        ;; 4. Self-modify: compile, register, and optionally persist the rule.
        (let ((installed (install-rule-from-sexp rule-sexp
                                                 :persist-file persist-file
                                                 :trace trace)))
          (values installed rule-sexp))))))

;;; --------------------------------------------------------------------------
;;; 7. Interactive Demo & Self-Test
;;; --------------------------------------------------------------------------

(defun run-demo (&key (cleanup t))
  "Walk through symbolic concept acquisition, runtime self-modification,
forward-chaining inference, and save/load persistence."
  (let ((demo-facts-file "demo-facts.lisp")
        (demo-rules-file "demo-learned-rules.lisp"))
    (let ((*package* (find-package '#:symbolic-ai)))
      ;; Clean start
      (clear-facts)
      (clear-rules)
      (when (probe-file demo-rules-file) (delete-file demo-rules-file))
      (when (probe-file demo-facts-file) (delete-file demo-facts-file))

      (format t "~%==================================================================~%")
      (format t "  Symbolic AI PoC: Concept Acquisition & Self-Modifying Rules~%")
      (format t "==================================================================~%")

      ;; --- Step 1: Seed initial world facts ---
      (format t "~%--- Step 1: Seeding World Facts (Working Memory) ---~%")
      (dolist (fact '((sparrow is-a bird)
                      (sparrow has-feature feathers)
                      (sparrow has-feature wings)
                      (sparrow has-feature beak)
                      (eagle   is-a bird)
                      (eagle   has-feature feathers)
                      (eagle   has-feature wings)
                      (eagle   has-feature talons)
                      ;; Taxonomic knowledge about BIRD:
                      (bird    is-a animal)
                      (bird    has-property warm-blooded)
                      ;; A brand-new creature we haven't classified yet!
                      ;; Notice: we know ROBIN's features, NOT that it is a BIRD.
                      (robin   has-feature feathers)
                      (robin   has-feature wings)
                      (robin   has-feature red-breast)))
        (assert-fact fact))
      (format t "Loaded ~D initial facts.~%" (length (list-facts)))

      ;; --- Step 2: Define base rules with DEFRULE ---
      (format t "~%--- Step 2: Defining Base Rules with DEFRULE ---~%")
      (defrule taxonomy-transitivity
        "If X is-a Y and Y is-a Z, then X is-a Z."
        :when ((?x is-a ?y)
               (?y is-a ?z))
        :then ((?x is-a ?z)))

      (defrule property-inheritance
        "If X is-a C and C has-property P, then X has-property P."
        :when ((?x is-a ?c)
               (?c has-property ?p))
        :then ((?x has-property ?p)))

      (format t "Active rules: ~S~%" (mapcar #'rule-name (list-rules)))

      ;; --- Step 3: Run inference BEFORE learning ---
      (format t "~%--- Step 3: Forward-Chaining BEFORE Learning ---~%")
      (run-inference :trace t)
      (format t "Is (robin is-a bird) known yet?     ~A~%"
              (fact-exists-p '(robin is-a bird)))
      (format t "Is (robin is-a animal) known yet?   ~A~%"
              (fact-exists-p '(robin is-a animal)))

      ;; --- Step 4: Learn the concept BIRD & self-modify at runtime ---
      (format t "~%--- Step 4: Symbolic Concept Acquisition & Self-Modification ---~%")
      (induce-concept-rule 'bird :persist-file demo-rules-file :trace t)
      (format t "Active rules now: ~S~%" (mapcar #'rule-name (list-rules)))

      ;; --- Step 5: Run inference AFTER self-modification ---
      (format t "~%--- Step 5: Forward-Chaining AFTER Self-Modification ---~%")
      (run-inference :trace t)
      (format t "Is (robin is-a bird) known now?           ~A~%"
              (fact-exists-p '(robin is-a bird)))
      (format t "Is (robin is-a animal) known now?         ~A~%"
              (fact-exists-p '(robin is-a animal)))
      (format t "Is (robin has-property warm-blooded) now? ~A~%"
              (fact-exists-p '(robin has-property warm-blooded)))

      ;; --- Step 6: Save & Reload Persistence Round-Trip ---
      (format t "~%--- Step 6: Persistence Round-Trip (Save -> Clear -> Reload) ---~%")
      (save-facts demo-facts-file)
      (let ((fact-count-before (length (list-facts))))
        (clear-facts)
        (clear-rules)
        (format t "Cleared memory: ~D facts, ~D rules.~%"
                (length (list-facts)) (length (list-rules)))
        (load-facts demo-facts-file)
        (load-rules demo-rules-file :trace t)
        (format t "Reloaded from disk: ~D facts (expected ~D), ~D learned rule(s): ~S~%"
                (length (list-facts)) fact-count-before
                (length (list-rules)) (mapcar #'rule-name (list-rules))))

      ;; Optional cleanup of temporary demo files
      (when cleanup
        (when (probe-file demo-facts-file) (delete-file demo-facts-file))
        (when (probe-file demo-rules-file) (delete-file demo-rules-file)))

      (format t "~%Demo complete! Try (in-package #:symbolic-ai) and explore (list-facts) or (query '(robin ?p ?o)).~%")
      t)))

(defun run-tests ()
  "Automated sanity checks verifying every core component."
  (let ((tmp-facts "test-facts.tmp.lisp")
        (tmp-rules "test-rules.tmp.lisp"))
    (unwind-protect
         (progn
           (clear-facts)
           (clear-rules)

           ;; 1. Fact store basics
           (assert (assert-fact '(socrates is-a human)))
           (assert (not (assert-fact '(socrates is-a human)))) ; duplicate returns NIL
           (assert (fact-exists-p '(socrates is-a human)))
           (assert (retract-fact '(socrates is-a human)))
           (assert (not (fact-exists-p '(socrates is-a human))))

           ;; 2. Pattern matching & DEFRULE compilation (including :do action)
           (assert-fact '(socrates is-a human))
           (assert-fact '(human is-a mortal))
           (let* ((seen-subjects '())
                  (r (defrule syllogism
                       :when ((?x is-a ?y) (?y is-a ?z))
                       :then ((?x is-a ?z))
                       :do   ((pushnew ?x seen-subjects)))))
             (assert (compiled-function-p (rule-fn r)))

             ;; 3. Forward chaining to fixed point
             (multiple-value-bind (derived iters)
                 (run-inference :trace nil)
               (assert (member '(socrates is-a mortal) derived :test #'equal))
               (assert (member 'socrates seen-subjects))
               (assert (= iters 2)))) ; iter 1 derives fact, iter 2 confirms fixed point

           ;; 4. Self-modification + concept acquisition + persistence
           (assert-fact '(sparrow is-a bird))
           (assert-fact '(sparrow has-feature feathers))
           (assert-fact '(sparrow has-feature wings))
           (assert-fact '(eagle is-a bird))
           (assert-fact '(eagle has-feature feathers))
           (assert-fact '(eagle has-feature wings))
           (assert-fact '(robin has-feature feathers))
           (assert-fact '(robin has-feature wings))

           (multiple-value-bind (new-rule sexp)
               (induce-concept-rule 'bird :persist-file tmp-rules :trace nil)
             (assert (compiled-function-p (rule-fn new-rule)))
             (assert (eq (first sexp) 'defrule)))

           (run-inference :trace nil)
           (assert (fact-exists-p '(robin is-a bird)))

           ;; 5. Save & load round-trip
           (save-facts tmp-facts)
           (clear-facts)
           (clear-rules)
           (load-facts tmp-facts)
           (load-rules tmp-rules)
           (assert (fact-exists-p '(robin is-a bird)))
           (assert (find-rule 'classify-as-bird))
           (assert (compiled-function-p (rule-fn (find-rule 'classify-as-bird))))

           ;; 6. Verify reloaded learned rule actually fires on a brand-new entity
           (assert-fact '(owl has-feature feathers))
           (assert-fact '(owl has-feature wings))
           (run-inference :trace nil)
           (assert (fact-exists-p '(owl is-a bird)))

           (format t "~&All symbolic-ai tests PASSED.~%")
           t)
      ;; Cleanup temp files even if an assertion fails
      (when (probe-file tmp-facts) (delete-file tmp-facts))
      (when (probe-file tmp-rules) (delete-file tmp-rules)))))
