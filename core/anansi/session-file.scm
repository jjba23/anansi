;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The session as one file: the tabs, the layouts and the visit cursors, written
;; atomically with a digest over its text (README.org, Section 11, task M4-08).
;;
;; `(anansi session)' owns the value and its datum; this module is the envelope
;; around it, the same shape the history tree uses: a version, a SHA-256 digest
;; over the datum's exact text, and the datum.  A restart reads it, a session
;; restores it, and a torn write is refused rather than restored as a session
;; with a tab missing -- a layout that comes back half arranged is worse than one
;; that comes back unchanged.
;;
;; *What the file is not.*  It is not the visit tree and not the bookmarks; those
;; have files of their own.  A tab's buffer records the visit cursor by id, so the
;; three files are read in one order (history, bookmarks, session) and the cursor
;; points into a tree that is already there.
;;
;; *Where it lives.*  The XDG state directory, beside the history: a session is
;; state rather than configuration, and a machine with no HOME has no session
;; file, which `default-session-file' answers as #f.
;;
;; Nothing here names an OS or asks a host: the datum's meaning is the session's,
;; and this module writes and reads bytes.

(define-module (anansi session-file)
  #:declarative? #t
  #:use-module (anansi file)
  #:use-module (anansi session)
  #:use-module (anansi sha256)
  #:use-module (ice-9 format)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-13)
  #:export (session-file-version
            session-file-text
            session-file-datum
            write-session-file!
            read-session-file
            envelope->session-datum
            load-session-file
            default-session-file))

;; The envelope version this module writes and the only one it reads.  The
;; session *datum* has a version of its own, and `session-restore!' is what
;; refuses a datum it does not know; the two numbers move independently because
;; the envelope is a file shape and the datum is a value.
(define %version
  1)

(define (session-file-version)
  "Return the session file version this module writes and reads.

Version 1 is the envelope: a version, a digest, and the session's own datum.

@example
(session-file-version)
@result{} 1
@end example"
  %version)

(define (refuse procedure message . arguments)
  (apply scm-error 'session-file-error procedure message arguments (list #f)))

(define (session-datum-text datum)
  (with-output-to-string (lambda () (write datum))))

(define (session-file-datum session)
  "Return @var{session}'s datum as the file envelope holds it.

The envelope is @code{(anansi-session-file (version 1) (digest \"sha256:...\")
(session DATUM))}, with the digest over the session datum's written text.  It is
a value, not text, so a test compares it whole and the writer decides how it is
spelled.

@example
(car (session-file-datum session))
@result{} anansi-session-file
@end example"
  (let ((datum (session->sexp session)))
    (list 'anansi-session-file
          (list 'version %version)
          (list 'digest (sha256-file-digest (session-datum-text datum)))
          (list 'session datum))))

(define %header
  (string-append
   ";; anansi session -- version " (number->string %version) ".\n"
   ";;\n"
   ";; The tabs, their layouts and the visit cursors (README.org, Section 4.5).\n"
   ";; One s-expression: an envelope with a version, a digest of the session's\n"
   ";; text, and the session.  A reader refuses a file whose digest does not\n"
   ";; match, so a torn write is not restored as a session with a tab missing.\n"
   ";;\n"
   ";; Written by anansi when a session ends; read when it starts.\n"))

(define (session-file-text session)
  "Return @var{session} as the complete text of a session file.

The header, a blank line, the envelope datum written with @code{write} and a
newline: the digest covers the exact text, so a formatter that reflowed the
datum would make every file written by this version unreadable by it.

@example
(string-prefix? \";; anansi session\" (session-file-text session))
@result{} #t
@end example"
  (string-append %header
                 "\n"
                 (with-output-to-string
                   (lambda () (write (session-file-datum session))))
                 "\n"))

(define (write-session-file! path session)
  "Write @var{session} to @var{path} atomically and return @var{path}.

Mode 0600 through the shared writer: a session names the pages a person has
open, and another user on the machine has no business reading them.  A failed
write leaves the previous session untouched rather than a torn one.

@example
(write-session-file! \"/tmp/session.scm\" session)
@end example"
  (unless (string? path)
    (refuse 'write-session-file! "a session file name is a string, not ~s" path))
  (write-atomic-file! path (session-file-text session)))

;; One clause of the envelope -- `(version 1)', `(digest "...")',
;; `(session ...)' -- refused when it is not a symbol with one value.
(define (envelope-clause procedure clause)
  (unless (and (pair? clause)
            (symbol? (car clause))
            (pair? (cdr clause))
            (null? (cddr clause)))
    (refuse procedure "a session file clause is a name and one value, not ~s"
            clause))
  clause)

(define (envelope->session-datum datum)
  "Return the session datum the file envelope @var{datum} holds, checking its digest.

The kind, the version, the digest's spelling, the datum's own shape and finally
the digest against the session's text are checked in the order a reader meets
them.  It is public because the strict reader and `load-session-file' are both
built on it, and a test can prove the refusals without a file.

@example
(envelope->session-datum (session-file-datum session))
@result{} (anansi-session (version 1) ...)
@end example"
  (unless (and (pair? datum) (eq? (car datum) 'anansi-session-file))
    (refuse 'read-session-file
            "a session file starts with anansi-session-file, not ~s" datum))
  (unless (list? (cdr datum))
    (refuse 'read-session-file "a session file is a proper list, not ~s" datum))
  (let loop ((clauses (cdr datum)) (version #f) (digest #f) (session #f)
             (have-version? #f) (have-digest? #f) (have-session? #f))
    (cond
      [(null? clauses)
       (unless have-version?
         (refuse 'read-session-file "the session file names no (version N)"))
       (unless have-digest?
         (refuse 'read-session-file "the session file names no (digest ...)"))
       (unless have-session?
         (refuse 'read-session-file "the session file holds no (session ...)"))
       (let ((expected (sha256-file-digest (session-datum-text session))))
         (unless (equal? digest expected)
           (refuse 'read-session-file
                   (string-append
                    "the session file's digest does not match its text: "
                    "the envelope says ~a and the session is ~a")
                   digest
                   expected)))
       session]
      [else
        (let* ((clause (envelope-clause 'read-session-file (car clauses)))
               (name (car clause))
               (value (cadr clause)))
          (case name
            [(version)
             (unless (equal? value %version)
               (refuse 'read-session-file
                       "this build reads session file version ~a, and the file says ~s"
                       %version value))
             (loop (cdr clauses) value digest session #t have-digest? have-session?)]
            [(digest)
             (unless (and (string? value)
                       (string-prefix? "sha256:" value)
                       (= (string-length value) (+ 7 64)))
               (refuse 'read-session-file
                       "a session file's digest is \"sha256:\" and 64 hex digits, not ~s"
                       value))
             (loop (cdr clauses) version value session have-version? #t have-session?)]
            [(session)
             (loop (cdr clauses) version digest value have-version? have-digest? #t)]
            [else
              ;; An unknown clause is ignored the way the protocol ignores an
              ;; unknown field: a file from a newer build still reads when the
              ;; clauses this build needs are there.
              (loop (cdr clauses) version digest session
                    have-version? have-digest? have-session?)]))])))

(define (read-session-file path)
  "Return the session datum the file at @var{path} holds.

Strict: a missing file, an unreadable one, another envelope version, a digest
that does not match, and trailing data are refused by name.  A session, which
must start even when its file is bad, uses `load-session-file'.

@example
(read-session-file \"/tmp/session.scm\")
@result{} (anansi-session (version 1) ...)
@end example"
  (unless (string? path)
    (refuse 'read-session-file "a session file name is a string, not ~s" path))
  (catch 'system-error
         (lambda ()
           (call-with-input-file path
                                 (lambda (port)
                                   (set-port-encoding! port "UTF-8")
                                   (let ((datum (catch 'read-error
                                                       (lambda () (read port))
                                                       (lambda (key . arguments)
                                                         (refuse 'read-session-file
                                                                 (string-append
                                                                  "~a does not hold a readable "
                                                                  "session: ~s")
                                                                 path arguments)))))
                                     (when (eof-object? datum)
                                       (refuse 'read-session-file "~a is empty" path))
                                     (let ((extra (catch 'read-error
                                                         (lambda () (read port))
                                                         (lambda (key . arguments)
                                                           (refuse 'read-session-file
                                                                   (string-append
                                                                    "~a ends badly: ~s")
                                                                   path arguments)))))
                                       (unless (eof-object? extra)
                                         (refuse 'read-session-file
                                                 "~a holds another datum after the session: ~s"
                                                 path extra)))
                                     (envelope->session-datum datum)))))
         (lambda (key . arguments)
           (refuse 'read-session-file "~a cannot be read: ~s" path arguments))))

(define* (load-session-file path #:key (on-torn (lambda (message) #t)))
  "Return the session datum at @var{path}, or @code{#f} when it cannot be read.

This is what a run calls at start.  A missing file is not a failure -- the first
run of a browser has no session -- and a torn, edited or foreign file is
*ignored rather than restored*: the answer is @code{#f} and @var{on-torn}
receives one sentence saying why.  The bad file is left where it is.

@example
(load-session-file \"/tmp/nothing.scm\")
@result{} #f
@end example"
  (cond
    [(not (and (string? path) (file-exists? path))) #f]
    [else
      (catch 'session-file-error
             (lambda () (read-session-file path))
             (lambda (key procedure message arguments data)
               (on-torn (apply format #f message arguments))
               #f))]))

(define (default-session-file)
  "Return the session file a run uses when nothing names another, or @code{#f}.

@code{$XDG_STATE_HOME/anansi/session.scm}, or
@code{$HOME/.local/state/anansi/session.scm} when that variable is unset; a
machine with neither answers @code{#f}, and the caller decides whether that is a
run without a session or a refusal.

@example
(default-session-file)
@result{} \"/home/someone/.local/state/anansi/session.scm\"
@end example"
  (let ((state (getenv "XDG_STATE_HOME"))
        (home (getenv "HOME")))
    (cond
      [(and state (not (string-null? state)))
       (string-append state "/anansi/session.scm")]
      [(and home (not (string-null? home)))
       (string-append home "/.local/state/anansi/session.scm")]
      [else #f])))
