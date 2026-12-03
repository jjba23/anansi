;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for (navigisto hooks), the named moments a settings file
;;; hangs a function on.
;;;
;;; A hook runs every function it holds even after one of them fails: one
;;; broken extension must not leave the browser unable to draw a page, and the
;;; person has to be told which extension it was.  So a hook's failure is
;;; reported and the rest of the hook still runs.

;;; Code:

(define-module (veritas unit hooks-spec)
  #:use-module (navigisto hooks)
  #:use-module (veritas veritas)
  #:export (spec))

(define order-ran '())
(define append-ran #f)
(define once-function-ran #f)

(define (record-first) (set! order-ran (append order-ran '(first))))
(define (record-second) (set! order-ran (append order-ran '(second))))
(define (record-appended) (set! append-ran #t))
(define (record-once) (set! once-function-ran #t))
(define (once-function) 'once)
(define (broken-extension) (error "a broken extension" 'broken))
(define (allow) #t)
(define (veto) #f)

(define hooks-test-suite
  (suite "hooks test suite"
    #:shuffle? #f #:concurrent? #f
    (test "A Hook Is Defined Once And Mentioned Again"
      (assert-true (hook-object? (define-hook! 'test-hook "A hook for this suite."))
        #:name "Defining a hook answers with the hook")
      (assert-equal #:expect "A hook for this suite."
        #:got (hook-documentation (define-hook! 'test-hook "Another wording."))
        #:name "A second definition keeps the first documentation"))

    (test "A Function Is Added To The Front Unless Appended"
      (define-hook! 'test-order-hook)
      (add-to-hook! 'test-order-hook record-first)
      (add-to-hook! 'test-order-hook record-second)
      (set! order-ran '())
      (run-hooks 'test-order-hook)
      (assert-equal #:expect '(second first) #:got order-ran
        #:name "The newest function runs first")
      (define-hook! 'test-append-hook)
      (add-to-hook! 'test-append-hook record-first)
      (add-to-hook! 'test-append-hook record-appended #:append? #t)
      (set! append-ran #f)
      (run-hooks 'test-append-hook)
      (assert-true append-ran
        #:name "An appended function runs after the ones already there"))

    (test "The Same Function Is Added Once, And Removed"
      (define-hook! 'test-once-hook)
      (add-to-hook! 'test-once-hook once-function)
      (add-to-hook! 'test-once-hook once-function)
      (assert-equal #:expect 1 #:got (length (hooks-for 'test-once-hook))
        #:name "A function added twice is in the hook once")
      (remove-from-hook! 'test-once-hook once-function)
      (assert-equal #:expect 0 #:got (length (hooks-for 'test-once-hook))
        #:name "And removing it takes it out")
      (assert-equal #:expect '()
        #:got (hook-functions
               (remove-from-hook! 'test-once-hook once-function))
        #:name "Removing a function that is not there is not an error"))

    (test "Running A Hook Runs Every Function"
      (define-hook! 'test-run-hook)
      (add-to-hook! 'test-run-hook record-once)
      (add-to-hook! 'test-run-hook once-function #:append? #t)
      (set! once-function-ran #f)
      (run-hooks 'test-run-hook)
      (assert-true once-function-ran
        #:name "A procedure in the hook runs")
      (assert-equal #:expect '() #:got (run-hooks 'never-defined-hook)
        #:name "A hook nobody defined runs nothing"))

    (test "A Failing Function Does Not Stop The Hook"
      (define-hook! 'test-failing-hook)
      (set! once-function-ran #f)
      (add-to-hook! 'test-failing-hook broken-extension)
      (add-to-hook! 'test-failing-hook record-once #:append? #t)
      (with-output-to-string
       (lambda () (run-hooks 'test-failing-hook)))
      (assert-true once-function-ran
        #:name "The function after the failing one still ran"))

    (test "A Command Name In A Hook Is Resolved When It Runs"
      (define-hook! 'test-command-hook)
      (add-to-hook! 'test-command-hook 'test-command)
      (parameterize ((*function-resolver*
                      (lambda (name)
                        (and (eq? name 'test-command)
                          (lambda () 'resolved)))))
        (assert-equal #:expect '(resolved) #:got (run-hooks 'test-command-hook)
          #:name "The name is resolved through the registry")))

    (test "A Hook Can Veto With Its Answer"
      (define-hook! 'test-veto-hook)
      (assert-true (run-hook-with-args 'test-veto-hook)
        #:name "A hook with no functions allows")
      (add-to-hook! 'test-veto-hook allow)
      (add-to-hook! 'test-veto-hook allow #:append? #t)
      (assert-true (run-hook-with-args 'test-veto-hook)
        #:name "Every function answering true allows")
      (add-to-hook! 'test-veto-hook veto)
      (assert-true (not (run-hook-with-args 'test-veto-hook))
        #:name "A function answering false vetoes"))))

(define (spec)
  (veritas-run hooks-test-suite))
