;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; A command is a procedure a person can run by name: it has a docstring,
;;; which `C-h f' shows, and an interactive specification, which says how its
;;; arguments are read from the person rather than from a caller.
;;;
;;; The interactive specification is written as `(interactive (list ...))' and
;;; is evaluated where the command was defined, so a command's spec can use
;;; `read-from-minibuffer' because the module that defines the command
;;; imported it -- the same scope a reader of the command's source sees.  A
;;; command with no specification is still a command, and is run by
;;; `call-interactively' with no arguments; that is how a command that only
;;; redraws the page is written.
;;;
;;; `current-prefix-arg' is the argument `C-u' gives, and it is a parameter
;;; of the command loop rather than a global: a command that asks for it
;;; reads the argument of the run it is in, so a macro of commands passes
;;; its own prefix to each command it runs.

;;; Code:

(define-module (navigisto command)
  #:use-module (ice-9 format)
  #:use-module (ice-9 match)
  #:use-module (navigisto keymap)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (srfi srfi-9)
  #:export (define-command
            register-command!
            command?
            command-name
            command-procedure
            command-documentation
            command-interactive
            command-specification
            find-command
            command-names
            set-command-procedure!
            call-interactively
            command-execute
            describe-command
            where-is
            current-prefix-arg))

(define-record-type <command>
  (%make-command name procedure documentation interactive)
  command?
  (name command-name)
  (procedure command-procedure set-command-procedure!)
  (documentation command-documentation)
  (interactive command-interactive))

(define *commands* (make-hash-table))

(define current-prefix-arg (make-parameter #f))

;;; The interactive reader is a parameter so that a command's specification
;;; can be run where no terminal is attached -- by the suite, or by
;;; `--batch' -- and the prompt is answered from the input port instead.
(define *read-from-minibuffer* (make-parameter #f))

(define* (register-command! name procedure #:key (documentation "") (interactive #f))
  "Register PROCEDURE as the command NAME, and return the command.

A command registered twice replaces the first: a settings file defining a
command the browser already has is how the browser's own command is
replaced, and a registration that quietly kept both would be a command
with two answers."
  (let ((command (%make-command name procedure documentation interactive)))
    (hash-set! *commands* name command)
    command))

(define (find-command name)
  "Return the command NAME, or #f when no command of that name is known."
  (hash-ref *commands* name #f))

(define (command-names)
  "Return every command name, sorted, as the completion of `M-x' needs."
  (sort (hash-map->list (lambda (name command) name) *commands*)
        (lambda (a b) (string<? (symbol->string a) (symbol->string b)))))

(define (command-specification command)
  "Return the thunk that reads COMMAND's arguments, or #f when it has none."
  (command-interactive command))

;;; ---- Defining a command ------------------------------------------------------
;;;
;;; The docstring and the interactive specification are the two forms
;;; Emacs's `defun' is read for, and they are the two this macro is read
;;; for: the specification must come first among the body forms, which is
;;; where a reader of the command finds it and where Emacs puts it.

(define-syntax define-command
  (syntax-rules (interactive)
    ((_ (name . arguments)
        documentation
        (interactive specification)
        body ...)
     (register-command! 'name
                        (lambda arguments body ...)
                        #:documentation documentation
                        #:interactive (lambda () specification)))
    ((_ (name . arguments) documentation body ...)
     (register-command! 'name
                        (lambda arguments body ...)
                        #:documentation documentation))))

;;; ---- Running a command -------------------------------------------------------

(define (call-interactively name)
  "Read NAME's arguments from the person, run it, and return what it returned.

A name that is not a command is an error naming the name: the command
loop reports it in the echo area and carries on, so a mistyped `M-x' is a
message and not a browser that stopped."
  (let ((command (find-command name)))
    (unless command
      (error "navigisto: no such command" name))
    (let ((specification (command-specification command)))
      (let ((arguments (if specification
                         (parameterize ((current-prefix-arg
                                         (current-prefix-arg)))
                           (specification))
                         '())))
        (apply (command-procedure command) arguments)))))

(define* (command-execute name #:rest arguments)
  "Run the command NAME with ARGUMENTS, and return what it returned.

This is the spelling a command or a hook uses to run another command
without asking the person for anything, which is what a command that
refreshes the page after a reload needs."
  (let ((command (find-command name)))
    (unless command
      (error "navigisto: no such command" name))
    (apply (command-procedure command) arguments)))

(define (describe-command name)
  "Return NAME's documentation, and the keys that run it."
  (let ((command (find-command name)))
    (unless command
      (error "navigisto: no such command" name))
    (let ((where (where-is name)))
      (format #f "~a~%~%~@[It is bound to ~a.~%~]"
              (command-documentation command)
              (if (null? where) #f (string-join where ", "))))))

(define (where-is name)
  "Return the key sequences that run NAME in the global map, sorted.

A key bound to NAME inside a prefix keymap is described by its whole
sequence -- `C-x C-f' and not `C-f' -- because that is the sequence a
person types."
  (let ((found '()))
    (keymap-walk global-map
                 (lambda (keys binding)
                   (when (eq? binding name)
                     (set! found (cons (key-description keys) found)))))
    (sort found string<?)))
