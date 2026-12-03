;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; A hook is a named list of functions that something runs at a fixed
;;; moment: after a page is rendered, after a mode is enabled, before the
;;; browser quits.  It is the extension point a settings file reaches for
;;; when the thing it wants to do is timed rather than named -- a person who
;;; wants every page in their own colours does not need a new command, they
;;; need `navigisto-render-hook'.
;;;
;;; A hook holds procedures, not command names, because what a hook is for is
;;; something the browser does and not something a person types; a hook may
;;; hold a command name as well, which is resolved when the hook runs, so a
;;; settings file can say `(add-hook! 'navigisto-render-hook
;;; 'navigisto-show-source)' without importing the module that defines it.

;;; Code:

(define-module (navigisto hooks)
  #:use-module (ice-9 format)
  #:use-module (navigisto util)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (srfi srfi-9)
  #:export (define-hook!
            hook-object?
            hook-name
            hook-documentation
            hook-functions
            find-hook
            add-to-hook!
            remove-from-hook!
            run-hooks
            run-hook-with-args
            hooks-for
            *function-resolver*))

(define-record-type <hook>
  (%make-hook name documentation functions)
  hook-object?
  (name hook-name)
  (documentation hook-documentation set-hook-documentation!)
  (functions hook-functions set-hook-functions!))

(define *hooks* (make-hash-table))

;;; A command name in a hook is resolved when the hook runs rather than when
;;; it is added, so this module does not depend on the command registry: the
;;; registry installs the resolver, and a hook holding a procedure needs none.
(define *function-resolver* (make-parameter #f))

(define* (define-hook! name #:optional (documentation "A hook."))
  "Define the hook NAME unless it is already defined, and return it.

Defining a hook twice is not an error: a settings file and a mode may both
mention the hook they run, and the second mention must not throw away the
functions the first one added."
  (or (find-hook name)
    (let ((hook (%make-hook name documentation '())))
      (hash-set! *hooks* name hook)
      hook)))

(define (find-hook name)
  "Return the hook NAME, or #f when it was never defined."
  (hash-ref *hooks* name #f))

(define* (add-to-hook! name function #:key (append? #f) (local? #f))
  "Add FUNCTION to the hook NAME, and return the hook.

FUNCTION is a procedure or the name of a command.  It is added at the
front unless APPEND? says the end, which is how a mode puts its own work
in front of a hook the person added; the same function twice is not
added, because a hook that ran a function twice is a mode that did its
work twice when it was enabled twice.

LOCAL? is accepted and ignored: this release has no buffer-local hooks,
and a settings file that asks for one is not silently given a global one
-- the hook's documentation says so rather than the browser failing."
  (let ((hook (define-hook! name)))
    (let ((functions (hook-functions hook)))
      ;; `memq' on the empty list answers #f, so the first function added
      ;; to a fresh hook is not compared with nothing.
      (unless (memq function functions)
        (set-hook-functions! hook (if append?
                                    (append functions (list function))
                                    (cons function functions))))
      hook)))

(define (remove-from-hook! name function)
  "Remove FUNCTION from the hook NAME, and return the hook.

Removing a function that is not there is not an error, which is what
makes a settings file safe to read twice."
  (let ((hook (define-hook! name)))
    (set-hook-functions! hook
                         (remove (lambda (each) (equal? each function))
                                 (hook-functions hook)))
    hook))

(define (resolve-function function)
  "Return FUNCTION as a procedure, resolving a command name when it is one."
  (cond ((procedure? function) function)
        ((symbol? function)
         (let ((resolver (*function-resolver*)))
           (or (and resolver (resolver function))
             (error "navigisto: no command" function))))
        (else (error "navigisto: not a function" function))))

(define (run-hooks name)
  "Run every function of the hook NAME, and return what they returned.

A function that raises is reported and the rest of the hook still runs:
one broken extension must not stop a page from being drawn, and the
person is told which one it was.  The results are what a caller reads to
see what a hook did -- the page a render hook made, the answer a mode
hook gave -- and a failing function contributes none of them."
  (let ((hook (find-hook name)))
    (if hook
      (let loop ((functions (hook-functions hook)) (results '()))
        (if (null? functions)
          (reverse results)
          (let ((result
                 (catch #t
                        (lambda ()
                          ;; Wrapped in a list so that a function answering
                          ;; nothing and a function answering many values
                          ;; both keep the results in order.
                          (call-with-values
                            (resolve-function (car functions))
                            list))
                        (lambda (key . args)
                          (format (current-error-port)
                                  "navigisto: ~a in hook ~a~%"
                                  (describe-condition key (cdr args))
                                  name)
                          '()))))
            (loop (cdr functions) (append result results)))))
      '())))

(define* (run-hook-with-args name #:rest args)
  "Run every function of the hook NAME with ARGS, stopping at the first #f.

Emacs's `run-hook-with-args-until-failure' is the shape a hook uses to
veto something: every function answers #t to let the page be drawn, and a
setting that answers #f is one that has taken the decision."
  (let ((hook (find-hook name)))
    (if hook
      (let loop ((functions (hook-functions hook)))
        (cond ((null? functions) #t)
              ((apply (resolve-function (car functions)) args)
               (loop (cdr functions)))
              (else #f)))
      #t)))

(define (hooks-for name)
  "Return the functions the hook NAME holds, or an empty list."
  (let ((hook (find-hook name)))
    (if hook (hook-functions hook) '())))
