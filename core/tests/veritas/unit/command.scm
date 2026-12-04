;; navigisto -- the command registry, spec for `(navigisto command)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec of the registry M0-07 asks for, and of the one rule it enforces that
;; nothing else can: *a command without a docstring is refused at definition
;; time*.  README.org Section 4.9, item 4 says a command without one fails the
;; docs gate; the gate is M1-02's, but a gate over a registry that accepts silent
;; commands is a gate that reports what it cannot see.  So the refusal is a
;; property of the registry and it is proved here, with the absent, the empty and
;; the whitespace-only docstring, because those are three ways of writing nothing.
;;
;; The rest is what `M-x' (M1-02) and completion will read: a lookup by name, an
;; enumeration in the order a human wrote the commands, and the four slots of
;; Section 4.2.  Nothing here needs a socket or a thread: a registry is a value
;; and its properties are about values.

(define-module (veritas unit command)
  #:use-module (veritas veritas)
  #:use-module (navigisto command)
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
          #:name "both commands are enumerated, which is what M-x will read")))))

(define (spec)
  (veritas-run command-suite))
