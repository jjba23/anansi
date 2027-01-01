;; anansi -- the command registry, spec for `(anansi command)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec of the registry M0-07 asks for and M1-02 completes, and of the one
;; rule nothing else can enforce: *a command without a docstring is refused at
;; definition time*.  README.md the hackability contract, item 4 says a command without one
;; fails the docs gate; a gate over a registry that accepts silent commands is a
;; gate that reports what it cannot see.  So the refusal is a property of the
;; registry and it is proved here, with the absent, the empty and the
;; whitespace-only docstring, because those are three ways of writing nothing.
;;
;; M1-02 adds three things this file proves: the interactive spec (a list of
;; kinds, one per argument, refused when it is malformed), completion by name,
;; and the docs gate -- the findings a live registry produces, which is what
;; turns "every command is documented" from a promise into a check.  The gate's
;; rules are checkdoc's: a docstring a user meets in `C-h f' is one sentence on
;; one line, beginning with a capital letter and ending with a full stop, and a
;; command that takes arguments has to say where they come from.
;;
;; The rest is what `M-x' and completion will read: a lookup by name, an
;; enumeration in the order a human wrote the commands, and the slots of the object model.
;; Nothing here needs a socket or a thread: a registry is a value and its
;; properties are about values.

(define-module (veritas unit command)
  #:use-module (veritas veritas)
  #:use-module (anansi command)
  #:export (spec))

;; The sentence of the `command-error' THUNK raised, or `#f' when it raised none.
;; `scm-error' throws a format string and its arguments, so the sentence a user
;; reads is what the properties match against.
(define (refusal-message thunk)
  (catch 'command-error
         (lambda () (thunk) #f)
         (lambda (key subr message arguments data)
           (apply format #f message arguments))))

;; A command's implementation for the properties that never run one.  Naming it
;; once keeps the difference between "the registry stores a procedure" and "the
;; registry calls it" visible: it raises, so a registry that called it would say
;; so.
(define (unrun)
  (error "the registry called an implementation it only had to store"))

(define command-suite
  (suite "a command is a name, an argument spec, a docstring and an implementation"
    (test "a defined command is found by name, with its four slots intact"
      (let* ((registry (make-command-registry))
             (defined (define-command registry
                                      'open-url
                                      '(url)
                                      "Open URL in the current buffer."
                                      unrun))
             (found (command-registry-ref registry 'open-url)))
        (assert-true (command-registry? registry)
          #:name "make-command-registry returns a registry")
        (assert-true (command? defined)
          #:name "define-command returns the command it registered")
        (assert-true (eq? defined found)
          #:name "the lookup answers the very command that was defined")
        (assert-equal #:expect 'open-url
          #:got (command-name found)
          #:name "the name is the symbol it is called by")
        (assert-equal #:expect '(url)
          #:got (command-arguments found)
          #:name "the argument spec is the list of argument names")
        (assert-equal #:expect "Open URL in the current buffer."
          #:got (command-documentation found)
          #:name "the docstring is stored, not reformatted")
        (assert-true (procedure? (command-implementation found))
          #:name "the implementation is stored as a procedure")))
    (test "a command without a docstring is refused, at definition time"
      (let ((registry (make-command-registry)))
        (assert-matches #:pattern (make-regexp "no docstring")
          #:got (refusal-message
                 (lambda ()
                   (define-command registry 'undocumented '() #f unrun)))
          #:name "an absent docstring is refused")
        (assert-matches #:pattern (make-regexp "no docstring")
          #:got (refusal-message
                 (lambda ()
                   (define-command registry 'empty '() "" unrun)))
          #:name "an empty docstring is refused")
        (assert-matches #:pattern (make-regexp "no docstring")
          #:got (refusal-message
                 (lambda ()
                   (define-command registry 'blank '() "   \n\t" unrun)))
          #:name "a whitespace-only docstring is refused")
        (assert-length #:expect 0
          #:got (command-registry-commands registry)
          #:name "and none of the three was half-registered")))
    (test "a command's name, arguments and implementation are checked too"
      (let ((registry (make-command-registry)))
        (define-command registry 'twice '() "First." unrun)
        (assert-matches #:pattern (make-regexp "already registered")
          #:got (refusal-message
                 (lambda ()
                   (define-command registry 'twice '() "Second." unrun)))
          #:name "the same name may not be registered twice")
        (assert-matches #:pattern (make-regexp "argument spec")
          #:got (refusal-message
                 (lambda ()
                   (define-command registry 'bad-spec '("url") "Doc." unrun)))
          #:name "an argument spec of strings is refused: the names are symbols")
        (assert-matches #:pattern (make-regexp "twice")
          #:got (refusal-message
                 (lambda ()
                   (define-command registry 'double '(url url) "Doc." unrun)))
          #:name "an argument spec that names one argument twice is refused")
        (assert-matches #:pattern (make-regexp "not a procedure")
          #:got (refusal-message
                 (lambda ()
                   (define-command registry 'no-body '() "Doc." #f)))
          #:name "an implementation that is not a procedure is refused")
        (assert-length #:expect 1
          #:got (command-registry-commands registry)
          #:name "only the one good command is in the registry")))
    (test "the argument spec may be empty, and a lookup of an unknown name is #f"
      (let ((registry (make-command-registry)))
        (define-command registry 'quit '() "Ask the host to shut down." unrun)
        (define-command registry 'open-url '(url) "Open URL." unrun)
        (assert-equal #:expect '()
          #:got (command-arguments (command-registry-ref registry 'quit))
          #:name "a command that takes no arguments has an empty spec")
        (assert-equal #:expect #f
          #:got (command-registry-ref registry 'reload)
          #:name "a name nobody registered answers #f, which is what completion wants")))
    (test "the registry enumerates its commands in the order they were defined"
      (let ((registry (make-command-registry)))
        (define-command registry 'open-url '(url) "Open URL." unrun)
        (define-command registry 'quit '() "Ask the host to shut down." unrun)
        (assert-equal #:expect '(open-url quit)
          #:got (map command-name (command-registry-commands registry))
          #:name "the enumeration is definition order, not newest first")
        (assert-equal #:expect '(open-url quit)
          #:got (map command-name (command-registry-commands registry))
          #:name "and it is stable across two calls")
        (assert-length #:expect 2
          #:got (command-registry-commands registry)
          #:name "both commands are enumerated, which is what M-x will read")))
    (test "the interactive spec is #f, empty, or one kind per argument"
      (let ((registry (make-command-registry)))
        (define-command registry 'helper '(url) "Open URL." unrun)
        (define-command registry 'quiet '() "Ask the host to shut down." unrun
                        #:interactive '())
        (define-command registry 'open-url '(url) "Open URL." unrun
                        #:interactive '(url))
        (assert-equal #:expect #f
          #:got (command-interactive-spec (command-registry-ref registry 'helper))
          #:name "the default is no interactive spec, which M-x cannot reach")
        (assert-equal #:expect '()
          #:got (command-interactive-spec (command-registry-ref registry 'quiet))
          #:name "the empty spec says M-x can run it and ask nothing")
        (assert-equal #:expect '(url)
          #:got (command-interactive-spec (command-registry-ref registry 'open-url))
          #:name "a spec names one kind per declared argument")))
    (test "a malformed interactive spec is refused at definition time"
      (let ((registry (make-command-registry)))
        (assert-matches #:pattern (make-regexp "not one of the kinds")
          #:got (refusal-message
                 (lambda ()
                   (define-command registry 'bad-kind '(url) "Open URL." unrun
                                   #:interactive '(text))))
          #:name "a kind nobody defined is refused by name")
        (assert-matches #:pattern (make-regexp "asks 2 questions for 1 argument")
          #:got (refusal-message
                 (lambda ()
                   (define-command registry 'too-many '(url) "Open URL." unrun
                                   #:interactive '(url url))))
          #:name "more questions than arguments is refused")
        (assert-matches #:pattern (make-regexp "asks 0 questions for 1 argument")
          #:got (refusal-message
                 (lambda ()
                   (define-command registry 'too-few '(url) "Open URL." unrun
                                   #:interactive '())))
          #:name
          "fewer questions than arguments is refused: the argument would never be asked for")
        (assert-matches #:pattern (make-regexp "list of argument kinds")
          #:got (refusal-message
                 (lambda ()
                   (define-command registry 'bare '(url) "Open URL." unrun
                                   #:interactive 'url)))
          #:name "a spec that is not a list is refused")
        (assert-length #:expect 0
          #:got (command-registry-commands registry)
          #:name "and none of the four was half-registered")))
    (test "the kinds name a question and check its answer"
      (assert-equal #:expect '(url number engine id)
        #:got (argument-kinds)
        #:name "url, number, engine and id are the kinds the core's own commands need")
      (assert-equal #:expect "URL"
        #:got (argument-kind-prompt 'url)
        #:name "the prompt's words for a url are spelled once, here")
      (assert-equal #:expect "Number"
        #:got (argument-kind-prompt 'number)
        #:name "and a number's words are spelled once too")
      (assert-equal #:expect "Engine"
        #:got (argument-kind-prompt 'engine)
        #:name "and an engine is asked for by its own word")
      (assert-equal #:expect "Id"
        #:got (argument-kind-prompt 'id)
        #:name "and an id has its own word")
      (assert-true (argument-value-valid? 'url "https://example.org/")
        #:name "a url answer is a non-empty string")
      (assert-equal #:expect #f
        #:got (argument-value-valid? 'url "")
        #:name "an empty string is not a url answer")
      (assert-equal #:expect #f
        #:got (argument-value-valid? 'url 42)
        #:name "and neither is a number")
      (assert-true (argument-value-valid? 'engine "chromium")
        #:name "an engine answer is a non-empty token")
      (assert-true (argument-value-valid? 'id "b1")
        #:name "an id answer is a non-empty string")
      (assert-true (argument-value-valid? 'id 3)
        #:name "or a positive whole number")
      (assert-equal #:expect #f
        #:got (argument-value-valid? 'id "")
        #:name "an empty id is refused")
      (assert-equal #:expect #f
        #:got (argument-value-valid? 'id 0)
        #:name "and zero is not a minted id")
      (assert-equal #:expect #f
        #:got (argument-value-valid? 'engine "two words")
        #:name "an engine name with whitespace is refused")
      (assert-equal #:expect #f
        #:got (argument-value-valid? 'engine "")
        #:name "and so is an empty one")
      (assert-equal #:expect #f
        #:got (argument-value-valid? 'engine "foo")
        #:name "a name outside the protocol's engine vocabulary is refused locally")
      (assert-matches #:pattern (make-regexp "not an argument kind")
        #:got (refusal-message (lambda () (argument-kind-prompt 'text)))
        #:name "a kind nobody knows is refused, not guessed at")
      (assert-matches #:pattern (make-regexp "not an argument kind")
        #:got (refusal-message (lambda () (argument-value-valid? 'text "x")))
        #:name "and so is checking an answer to a question nobody asks"))
    (test "completion answers the commands whose name starts with the prefix"
      (let ((registry (make-command-registry)))
        (define-command registry 'open-url '(url) "Open URL." unrun
                        #:interactive '(url))
        (define-command registry 'open-in-new-buffer '(url) "Open URL elsewhere." unrun
                        #:interactive '(url))
        (define-command registry 'quit '() "Ask the host to shut down." unrun
                        #:interactive '())
        (assert-equal #:expect '(open-url open-in-new-buffer)
          #:got (map command-name (command-registry-completions registry "open-"))
          #:name "the prefix matches two names, in definition order")
        (assert-equal #:expect '(quit)
          #:got (map command-name (command-registry-completions registry "q"))
          #:name "and one name for a one-letter prefix")
        (assert-equal #:expect '()
          #:got (command-registry-completions registry "reload")
          #:name "a prefix nobody's name starts with is an empty completion")
        (assert-true (command? (car (command-registry-completions registry "open")))
          #:name "the answer is commands, so a caller can show their docstrings")
        (assert-matches #:pattern (make-regexp "prefix is a string")
          #:got (refusal-message
                 (lambda () (command-registry-completions registry 'open)))
          #:name "a prefix that is not a string is refused")))
    (test "describe-command renders the name, the arguments, the docstring and the way in"
      (let ((registry (make-command-registry)))
        (define-command registry 'open-url '(url)
                        "Open URL in the current buffer, creating its buffer and view."
                        unrun #:interactive '(url))
        (define-command registry 'quit '()
                        "Ask the host to shut down."
                        unrun #:interactive '())
        (define-command registry 'helper '(url) "Open URL." unrun)
        (assert-equal #:expect (string-append
                                "open-url (url)\n\n"
                                "Open URL in the current buffer, creating its buffer"
                                " and view.\n\n"
                                "Interactively it asks for URL (url); M-x reads it "
                                "after the command's name.\n")
          #:got (describe-command registry 'open-url)
          #:name "a command with an argument says what it asks for and where M-x reads it")
        (assert-equal #:expect (string-append
                                "quit\n\n"
                                "Ask the host to shut down.\n\n"
                                "Interactively it takes no arguments.\n")
          #:got (describe-command registry 'quit)
          #:name "a command with no arguments shows no signature and no question")
        (assert-equal #:expect (string-append
                                "helper (url)\n\n"
                                "Open URL.\n\n"
                                "It cannot be called from M-x: it has no interactive spec.\n")
          #:got (describe-command registry 'helper)
          #:name "a command M-x cannot reach says so, instead of pretending")
        (assert-matches #:pattern (make-regexp "no command named")
          #:got (refusal-message (lambda () (describe-command registry 'reload)))
          #:name "an unknown name is refused rather than described as nothing")))
    (test "the documentation summary is the first line M-x shows"
      (assert-equal #:expect "Open a URL."
        #:got (command-documentation-summary "Open a URL.\n\nIt does more.")
        #:name "a multi-line docstring is cut at its first newline")
      (assert-equal #:expect "Open a URL."
        #:got (command-documentation-summary "Open a URL.")
        #:name "and a one-line docstring is unchanged"))
    (test "the docs gate names a command a user cannot discover"
      (let ((registry (make-command-registry)))
        (define-command registry 'open-url '(url)
                        "Open URL in the current buffer."
                        unrun #:interactive '(url))
        (define-command registry 'unreachable '(url)
                        "Open URL from the REPL only."
                        unrun)
        (let ((findings (command-documentation-findings registry)))
          (assert-length #:expect 1
            #:got findings
            #:name "a documented, reachable command produces no finding")
          (assert-equal #:expect 'unreachable
            #:got (car (car findings))
            #:name "and the one finding names the command that has one")
          (assert-matches #:pattern (make-regexp "no interactive spec")
            #:got (cdr (car findings))
            #:name "with a sentence that says what M-x cannot do"))))
    (test "the docs gate holds a docstring to one sentence on one line"
      (let ((registry (make-command-registry)))
        (define-command registry 'lower '() "opens nothing." unrun #:interactive '())
        (define-command registry 'unfinished '() "Open nothing," unrun #:interactive '())
        (define-command registry 'dot '() "." unrun #:interactive '())
        (define-command registry 'wrapping '()
                        (string-append
                         "Open a page and then keep going for long enough that the"
                         " first line is certainly wider than the seventy-nine columns"
                         " C-h f shows.")
                        unrun #:interactive '())
        (define-command registry 'fine '() "Open nothing at all." unrun
                        #:interactive '())
        (let ((findings (command-documentation-findings registry)))
          (assert-equal #:expect '(lower unfinished dot wrapping)
            #:got (map car findings)
            #:name "the four bad docstrings are reported and the good one is not")
          (assert-matches #:pattern (make-regexp "capital letter")
            #:got (cdr (assoc 'lower findings))
            #:name "a first line that is not a sentence is reported as one")
          (assert-matches #:pattern (make-regexp "not a complete sentence")
            #:got (cdr (assoc 'unfinished findings))
            #:name "a first line with no full stop is reported")
          (assert-matches #:pattern (make-regexp "capital letter")
            #:got (cdr (assoc 'dot findings))
            #:name "a docstring that is one full stop says nothing, and is reported")
          (assert-matches #:pattern (make-regexp "79")
            #:got (cdr (assoc 'wrapping findings))
            #:name "a first line over the limit is reported with the number")))
      (let ((registry (make-command-registry)))
        (define-command registry 'documented '() "Open nothing." unrun
                        #:interactive '())
        (assert-equal #:expect '()
          #:got (command-documentation-findings registry)
          #:name "a registry of good commands passes the gate with no findings")))))

(define (spec)
  (veritas-run command-suite))
