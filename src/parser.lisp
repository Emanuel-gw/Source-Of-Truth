;;;; ==========================================================================
;;;; src/parser.lisp
;;;;
;;;; Dual-syntax surface parser accepting BOTH:
;;;;   1. Natural strings (preferred by humans & LLMs):
;;;;        "robin is-a bird"
;;;;        "if ?x is-a bird then ?x can fly unless ?x is-a penguin"
;;;;        "(?x can ?a) and (?x cannot ?a)"
;;;;   2. Lisp S-expressions:
;;;;        '(robin is-a bird)
;;;;        '(:when ((?x is-a bird)) :then ((?x can fly)) :unless ((?x is-a penguin)))
;;;;
;;;; Common Lisp concepts used here:
;;;;   - INTERN: converts a string into a canonical symbol in our package.
;;;;     Normalizing symbols into #:SOURCE-OF-TRUTH avoids the classic CL
;;;;     beginner bug where 'CL-USER::BIRD /= 'SOURCE-OF-TRUTH::BIRD.
;;;;   - PARSE-INTEGER: turns digit strings like "42" into real integers.
;;;; ==========================================================================

(in-package #:source-of-truth)

(defparameter *sot-package* (find-package '#:source-of-truth)
  "Canonical package where all knowledge-base symbols are interned.")

;;; --------------------------------------------------------------------------
;;; Symbol Normalization & Tokenization
;;; --------------------------------------------------------------------------

(defun parse-decimal-string-p (trimmed)
  "Return T if TRIMMED is a pure decimal number string like \"1.65\" or \"-273.15\"
(digits with a single decimal point, not a date like \"1879-03-14\" or \"1.2.3\")."
  (let ((len (length trimmed))
        (start 0)
        (dot-count 0)
        (digit-count 0))
    (when (and (> len 1) (member (char trimmed 0) '(#\+ #\-)))
      (setf start 1))
    (and (< start len)
         (loop for i from start below len
               for ch = (char trimmed i)
               always (cond
                        ((digit-char-p ch) (incf digit-count) t)
                        ((char= ch #\.) (incf dot-count) (<= dot-count 1))
                        (t nil)))
         (= dot-count 1)
         (plusp digit-count))))

(defun normalize-atom (x)
  "Normalize an atom into canonical form:
  - Numbers and keywords stay as-is.
  - Non-keyword symbols from any package are re-interned in SOURCE-OF-TRUTH.
  - Strings representing integers parse as integers; pure decimal strings parse
    as double-float; other strings become symbols."
  (cond
    ((typep x 'single-float) (parse-literal-decimal (format-canonical-number x)))
    ((numberp x) x)
    ((keywordp x) x)
    ((symbolp x)
     (intern (symbol-name x) *sot-package*))
    ((stringp x)
     (let ((trimmed (string-trim '(#\Space #\Tab #\Newline #\Return #\( #\) #\, #\.) x)))
       (multiple-value-bind (int pos)
           (parse-integer trimmed :junk-allowed t)
         (cond
           ((and int (= pos (length trimmed))) int)
           ((parse-decimal-string-p trimmed) (parse-literal-decimal trimmed))
           (t (intern (string-upcase trimmed) *sot-package*))))))
    (t x)))

(defun normalize-triple (triple)
  "Ensure TRIPLE is a 3-element list with canonical atoms."
  (unless (and (listp triple) (= (length triple) 3))
    (error "Expected a 3-element triple (subject predicate object), got: ~S" triple))
  (mapcar #'normalize-atom triple))

(defun tokenize-string (str)
  "Split STR into whitespace-separated tokens, stripping outer punctuation
like parentheses, commas, and trailing periods."
  (let ((tokens '())
        (current (make-array 0 :element-type 'character :adjustable t :fill-pointer 0)))
    (flet ((flush ()
             (when (plusp (length current))
               (push (copy-seq current) tokens)
               (setf (fill-pointer current) 0))))
      (loop for ch across str do
        (cond
          ((member ch '(#\Space #\Tab #\Newline #\Return #\( #\) #\, #\;))
           (flush))
          (t
           (vector-push-extend ch current))))
      (flush))
    ;; Remove trailing periods from tokens (e.g. "bird." -> "bird")
    (mapcar (lambda (tok)
              (string-right-trim '(#\.) tok))
            (nreverse tokens))))

(defun split-tokens-on (tokens separator)
  "Split a list of string TOKENS into sublists delimited by SEPARATOR
(case-insensitive)."
  (let ((groups '())
        (current '()))
    (dolist (tok tokens)
      (if (string-equal tok separator)
          (progn
            (when current
              (push (nreverse current) groups)
              (setf current '())))
          (push tok current)))
    (when current
      (push (nreverse current) groups))
    (nreverse groups)))

;;; --------------------------------------------------------------------------
;;; Parsing Triples & Pattern Lists
;;; --------------------------------------------------------------------------

(defun parse-triple (input)
  "Parse INPUT (string like \"robin is-a bird\" or list '(robin is-a bird))
into a canonical 3-element triple."
  (cond
    ((stringp input)
     (let ((tokens (tokenize-string input)))
       (unless (= (length tokens) 3)
         (error "Expected 3 words (subject predicate object) in ~S, got ~D: ~S"
                input (length tokens) tokens))
       (mapcar #'normalize-atom tokens)))
    ((listp input)
     (normalize-triple input))
    (t
     (error "Cannot parse triple from ~S (expected string or 3-element list)." input))))

(defun parse-pattern-list (input)
  "Parse INPUT into a list of 3-element triple patterns.
Accepts:
  - String: \"?x is-a ?y and ?y is-a ?z\" or \"(?x is-a ?y) and (?y is-a ?z)\"
  - List of triples: '((?x is-a ?y) (?y is-a ?z))
  - Single triple: '(?x is-a ?y)"
  (cond
    ((null input) nil)
    ((stringp input)
     (let* ((tokens (tokenize-string input))
            (clauses (split-tokens-on tokens "AND")))
       (mapcar (lambda (clause)
                 (unless (= (length clause) 3)
                   (error "Each clause must have 3 words (S P O), got: ~S in ~S"
                          clause input))
                 (mapcar #'normalize-atom clause))
               clauses)))
    ((and (listp input) (listp (first input)))
     (mapcar #'normalize-triple input))
    ((listp input)
     (list (normalize-triple input)))
    (t
     (error "Cannot parse pattern list from ~S." input))))

;;; --------------------------------------------------------------------------
;;; Parsing Rules, Exceptions & Constraints
;;; --------------------------------------------------------------------------

(defun parse-rule-string (str)
  "Parse a natural rule string of the form:
  \"if <when-clauses> then <then-clauses> [unless <unless-clauses>]\"
Returns (values when-patterns then-patterns unless-patterns)."
  (let* ((tokens (tokenize-string str))
         ;; Optional leading "IF"
         (rest (if (and tokens (string-equal (first tokens) "IF"))
                   (rest tokens)
                   tokens))
         (then-pos (position "THEN" rest :test #'string-equal)))
    (unless then-pos
      (error "Rule string must contain THEN: ~S" str))
    (let* ((when-tokens (subseq rest 0 then-pos))
           (after-then  (subseq rest (1+ then-pos)))
           (unless-pos  (position "UNLESS" after-then :test #'string-equal))
           (then-tokens (if unless-pos
                            (subseq after-then 0 unless-pos)
                            after-then))
           (unless-tokens (when unless-pos
                            (subseq after-then (1+ unless-pos)))))
      (flet ((tokens->patterns (toks label)
               (let ((clauses (split-tokens-on toks "AND")))
                 (mapcar (lambda (c)
                           (unless (= (length c) 3)
                             (error "Expected 3 words per ~A clause, got ~S in ~S"
                                    label c str))
                           (mapcar #'normalize-atom c))
                         clauses))))
        (values (tokens->patterns when-tokens "WHEN")
                (tokens->patterns then-tokens "THEN")
                (when unless-tokens
                  (tokens->patterns unless-tokens "UNLESS")))))))

(defun parse-rule-spec (spec)
  "Parse a rule specification from either:
  - A natural string: \"if ?x is-a bird then ?x can fly unless ?x is-a penguin\"
  - A Lisp plist:     '(:when ((?x is-a bird)) :then ((?x can fly)) :unless (...))
Returns (values when-patterns then-patterns unless-patterns)."
  (cond
    ((stringp spec)
     (parse-rule-string spec))
    ((listp spec)
     (let ((when-p   (getf spec :when))
           (then-p   (getf spec :then))
           (unless-p (getf spec :unless)))
       (unless (and when-p then-p)
         (error "Rule plist must contain :WHEN and :THEN, got: ~S" spec))
       (values (parse-pattern-list when-p)
               (parse-pattern-list then-p)
               (parse-pattern-list unless-p))))
    (t
     (error "Cannot parse rule spec from ~S." spec))))

(defun parse-exception-spec (spec)
  "Parse an exception specification for EXCEPT into a list of UNLESS patterns.
Accepts:
  - \"if ?x is-a ostrich\" or \"?x is-a ostrich\" -> ((?x is-a ostrich))
  - \"ostrich\" or 'ostrich                       -> ((?x is-a ostrich))
  - '(?x is-a ostrich) or '((?x is-a ostrich))    -> ((?x is-a ostrich))"
  (cond
    ((stringp spec)
     (let* ((tokens (tokenize-string spec))
            (clean (if (and tokens (string-equal (first tokens) "IF"))
                       (rest tokens)
                       tokens)))
       (if (= (length clean) 1)
           ;; Shorthand: (except "penguin" :from 'birds-fly) => ((?x is-a penguin))
           (list (list (normalize-atom "?X")
                       (normalize-atom "IS-A")
                       (normalize-atom (first clean))))
           (let ((clauses (split-tokens-on clean "AND")))
             (mapcar (lambda (c)
                       (unless (= (length c) 3)
                         (error "Expected 3 words in exception clause, got ~S" c))
                       (mapcar #'normalize-atom c))
                     clauses)))))
    ((symbolp spec)
     (list (list (normalize-atom "?X")
                 (normalize-atom "IS-A")
                 (normalize-atom spec))))
    ((listp spec)
     (parse-pattern-list spec))
    (t
     (error "Cannot parse exception spec from ~S." spec))))
