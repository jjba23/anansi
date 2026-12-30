;; anansi -- a failure with a name, a sentence and a reason
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The value every transport failure is: a kind the caller can switch on, one
;; sentence for a human, and the detail behind it when the failing side had one
;; (the engine capability matrix: an unsupported thing fails with a named reason, never a silent
;; no-op).
;;
;; It lives outside `(anansi ipc)' because a command may need to *recognise*
;; a failure the transport raised.  `switch-engine' (M1-05) rolls back on a
;; `capability-missing' refusal and must know which answers are refusals; the
;; transport imports the API, the API imports the session, and a session that
;; imported the transport would close that cycle.  A record with no socket, no
;; port and no I/O is the small module both sides can share.

(define-module (anansi failures)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (make-ipc-error
            ipc-error?
            ipc-error-kind
            ipc-error-message
            ipc-error-reason
            exception-sentence))

;; The record's own bindings are private and are named with a `%`: SRFI-9's
;; accessors are syntax transformers that close over the record type, and
;; re-exporting one into another module loses that closure.  The procedures
;; below are the module's public face, so a caller in another module applies a
;; procedure and not a macro that expanded in the wrong module.
(define-record-type <ipc-error>
  (%make-ipc-error kind message reason)
  %ipc-error?
  (kind %ipc-error-kind)
  (message %ipc-error-message)
  (reason %ipc-error-reason))

(define (ipc-error? value)
  "Return @code{#t} when @var{value} is an @code{ipc-error}.

This is the predicate to write in a handler, and its companions
@code{ipc-error-kind}, @code{ipc-error-message} and @code{ipc-error-reason} are
how a caller decides what to do about it.  Every failure the transport raises is
one of these: a named kind, one sentence, and the detail behind it when the
failing side had any."
  (%ipc-error? value))

(define (ipc-error-kind error)
  "Return the kind of @var{error} as a symbol.

The kind is a member of the closed vocabulary of
@code{protocol/schema.json}'s @code{$defs.errorKind} when the host named it
(@code{unknown-method}, @code{malformed}, @code{timeout},
@code{unsupported-version}, @code{capability-missing}), and
@code{(string->symbol ...)} of whatever the host did name otherwise, so that a
kind added to a newer schema reaches the core as a value instead of breaking the
reader.  The one kind the transport adds on its own is @code{closed}: the socket
went away, which never travels on the wire because a closed socket is how the
host says it."
  (%ipc-error-kind error))

(define (ipc-error-message error)
  "Return the one-sentence message of @var{error}, as a string.

It is written for a human and shown in @code{*Messages*} and in the core's
diagnostics, so it says what failed in plain English and never a stack trace or
a bare code."
  (%ipc-error-message error))

(define (ipc-error-reason error)
  "Return the detail behind @var{error}, or @code{#f} when there is none.

The reason is the underlying fact: the operating system's error text, the
capability the engine was missing, or the line that was not JSON.  It is
optional in the schema and optional here, because whether there is anything more
to say is the failing side's decision (the failure model), and inventing a reason
would be worse than reporting none."
  (%ipc-error-reason error))

(define (make-ipc-error kind message reason)
  "Return a failure of @var{kind} with @var{message} and @var{reason}.

@var{kind} is a symbol, @var{message} one sentence for a human, and
@var{reason} the detail behind it or @code{#f}.  The transport raises these;
a command may raise one too when it is the side that decided something was
unsupported."
  (%make-ipc-error kind message reason))

;; The sentence an exception raised with KEY and ARGUMENTS reads as, folded to
;; one line.  A `scm-error' whose message is a format string is rendered with
;; its arguments first -- that is how the core's own refusals reach a report as
;; sentences instead of raw `Throw to key ...` data -- and anything else falls
;; back to `print-exception'.
(define (exception-sentence key arguments)
  "Return the one-line sentence for exception KEY and ARGUMENTS.

This is the rendering a finding and a *Messages* row use, so a refusal raised by
`(anansi command)', `(anansi mode)' or another core layer reads as the sentence
that layer wrote rather than as raw Guile exception data."
  (define (formatted)
    (and (>= (length arguments) 3)
      (string? (cadr arguments))
      (list? (caddr arguments))
      (catch #t
             (lambda ()
               (apply format #f (cadr arguments) (caddr arguments)))
             (lambda _ #f))))
  (catch #t
         (lambda ()
           (or (formatted)
             (let* ((rendered
                     (call-with-output-string
                      (lambda (port) (print-exception port #f key arguments))))
                    (lines (delete string-null?
                                   (map string-trim-both
                                        (string-split rendered #\newline)))))
               (if (pair? lines)
                 (car lines)
                 (format #f "~a" key)))))
         (lambda _
           (format #f "~a" key))))
