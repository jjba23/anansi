;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for (navigisto command), the commands a person runs by name
;;; and the arguments they are asked for.
;;;
;;; The case that matters is the difference between running a command and
;;; running its procedure: `navigisto-quit' called from Scheme must not ask
;;; anything, and `C-x C-c' must ask whatever its interactive
;;; specification says.  So `describe-command' and `where-is' are checked as
;;; well as the running, because a command nobody can find is a command
;;; nobody runs.

;;; Code:

(define-module (veritas unit command-spec)
  #:use-module (navigisto command)
  #:use-module (navigisto keymap)
  #:use-module (navigisto minibuffer)
  #:use-module (veritas veritas)
  #:export (spec))

(define (asked-from text thunk)
  "Call THUNK with TEXT as the person's answer, and return what THUNK returned.

The prompt THUNK draws is thrown away: it is drawn for a person, and what
is asserted here is the answer the command was given, not the question."
  (with-input-from-string text
                          (lambda ()
                            (parameterize ((current-output-port (open-output-string)))
                              (thunk)))))

(define command-test-suite
  (suite "command test suite"
    #:shuffle? #f #:concurrent? #f
    (test "A Command Is Registered With Its Documentation"
      (define-command (test-no-arguments)
                      "A command of this suite that takes no arguments."
                      'ran)
      (assert-true (command? (find-command 'test-no-arguments))
        #:name "The command is in the registry")
      (assert-equal #:expect
        "A command of this suite that takes no arguments."
        #:got (command-documentation (find-command 'test-no-arguments))
        #:name "And it kept its documentation")
      (assert-equal #:expect 'ran
        #:got (call-interactively 'test-no-arguments)
        #:name "Calling it answers what it returned"))

    (test "A Command's Arguments Are Read From The Person"
      (define-command (test-reads-argument name)
                      "A command that reads a name."
                      (interactive (list "typed"))
                      name)
      (assert-equal #:expect "typed"
        #:got (call-interactively 'test-reads-argument)
        #:name "The specification's arguments are given to the command")
      (assert-equal #:expect "given"
        #:got (command-execute 'test-reads-argument "given")
        #:name "And a caller can give the arguments instead"))

    (test "A Command's Specification Reads The Minibuffer"
      (define-command (test-asks-for-a-name name)
                      "A command that asks for a name."
                      (interactive (list (read-string "Name: ")))
                      name)
      (assert-equal #:expect "asked"
        #:got (asked-from "asked\n"
                          (lambda ()
                            (call-interactively 'test-asks-for-a-name)))
        #:name "The prompt is answered from the input port"))

    (test "A Command That Is Not Known Is Reported"
      (assert-true (catch 'misc-error
                          (lambda () (call-interactively 'test-not-a-command) #f)
                          (lambda arguments #t))
        #:name "Calling a name that is not a command is an error"))

    (test "A Command Is Found By The Keys That Run It"
      (define-command (test-bound-command)
                      "A command bound in this suite."
                      'ran)
      (keymap-set! global-map "C-c t" 'test-bound-command)
      (assert-equal #:expect '("C-c t") #:got (where-is 'test-bound-command)
        #:name "The whole sequence that runs it is reported")
      (assert-true (string? (describe-command 'test-bound-command))
        #:name "Describing it answers with text")
      (assert-true
        (not (eq? #f (string-contains (describe-command 'test-bound-command)
                                      "C-c t")))
        #:name "And the description names the keys")
      (assert-equal #:expect '() #:got (where-is 'test-no-arguments)
        #:name "A command bound nowhere is bound nowhere"))))

(define (spec)
  (veritas-run command-test-suite))
