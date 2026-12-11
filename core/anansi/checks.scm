;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The reading of a bookmarks file's links: the file a check writes, what a
;; reader makes of it, and the rows a person reads (README.org, Section 11, task
;; M4-07; Section 4.5's bookmark row).
;;
;; A link check is a *job*, which means two processes: the child asks the
;; servers and writes what they said, and the core -- which owns the bookmark
;; tree and shows the buffer -- reads that file when the job ends.  Neither side
;; keeps the other's state, and the file is the whole of what crosses.  It is one
;; versioned s-expression, written atomically, because a check that was killed
;; half way must leave the previous reading or none, never a shorter list that
;; looks like "no broken links".
;;
;; The statuses are the browser's, not the checker's: `ok', `moved', `gone',
;; `not-a-page' and `skipped'.  `gone' is a refusal or no answer, and
;; `not-a-page' is an answer that is not a document -- a PDF, an archive, a
;; server's own bytes.  `skipped' is a `mailto:' address or anything else that is
;; not a page: it is not a failure and never makes a run red.
;;
;; What the index keeps is the same reading, in the bookmark table's
;; `checked_at', `status' and `moved_to' columns; the core sends it as a
;; `tree.append` of bookmark rows when the job ends, so the derived index has the
;; check without reading this file.
;;
;; Nothing here asks a server, starts a process or names an OS: the checking is
;; the wrapper's and the job's, and this module is the file and its rows.

(define-module (anansi checks)
  #:declarative? #t
  #:use-module (anansi file)
  #:use-module (ice-9 format)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (check-statuses
            checks-file
            checks->sexp
            sexp->checks
            write-checks!
            read-checks
            load-checks
            checks-count
            checks-failing
            checks-of-status
            checks-summary
            checks-rows))

;; The version this module writes and the only one it reads.  A newer file is
;; refused by number rather than guessed at, the same rule the history file
;; follows.
(define %version
  1)

;; The statuses a reading may have.  A list, not a predicate, so a report, a test
;; and the index's status column read one vocabulary.
(define %statuses
  '(ok moved gone not-a-page skipped))

(define (check-statuses)
  "Return the statuses a link check may record, as symbols.

@code{ok} is a page that answered, @code{moved} one that redirects,
@code{gone} one that refused or did not answer, @code{not-a-page} one that
answered with something that is not a document, and @code{skipped} one that was
never a page at all -- a @code{mailto:} address, a magnet link.  A skipped link
is not a failure, which is the difference between gone and never-a-page.

@example
(check-statuses)
@result{} (ok moved gone not-a-page skipped)
@end example"
  (list-copy %statuses))

(define (refuse procedure message . arguments)
  (apply scm-error 'checks-error procedure message arguments (list #f)))

;; ====== The file ======

;; The file a check writes is named after the bookmarks it read: a person can
;; find it, a `ls' explains it, and two profiles never share one.  It is beside
;; the bookmarks file rather than in a temporary directory because it is a
;; reading worth keeping -- and because a job child and the core must agree on it
;; without either passing a path through the protocol.
(define (checks-file bookmarks-file)
  "Return the file a check of @var{bookmarks-file} writes its reading to.

The name is the bookmarks file's plus @code{.checks.scm}: the reading sits beside
what it read, a person can find it, and the job child and the core compute the
same path without a temporary file or a message.  @code{#f} answers @code{#f}:
a run with no bookmarks file has nothing to check.

@example
(checks-file \"/home/someone/.local/share/anansi/bookmarks.scm\")
@result{} \"/home/someone/.local/share/anansi/bookmarks.scm.checks.scm\"
@end example"
  (and bookmarks-file (string-append bookmarks-file ".checks.scm")))

;; One reading as the datum the file holds: url, status, detail, moved-to, in
;; that order, because the file is read and diffed by people too.
(define (check->sexp check)
  (list 'check
        (list 'url (assoc-ref check 'url))
        (list 'status (assoc-ref check 'status))
        (list 'detail (or (assoc-ref check 'detail) ""))
        (list 'moved-to (assoc-ref check 'moved-to))))

(define (checks->sexp checks)
  "Return @var{checks} as the datum the checks file holds.

@var{checks} is the list of readings a link check made, each an alist with
@code{url}, @code{status}, @code{detail} and @code{moved-to}.  The shape is one
version and one @code{check} entry per link, in the order the file's links were
read.

@example
(car (checks->sexp '()))
@result{} anansi-checks
@end example"
  (for-each (lambda (check)
              (unless (and (assoc-ref check 'url)
                        (memq (assoc-ref check 'status) %statuses))
                (refuse 'checks->sexp "not a link reading: ~s" check)))
            checks)
  (cons 'anansi-checks
        (cons (list 'version %version)
              (map check->sexp checks))))

;; One clause of an entry -- `(url "...")', `(status moved)' -- refused when it
;; is not a symbol with one value.
(define (entry-clause procedure clause)
  (unless (and (pair? clause)
            (symbol? (car clause))
            (pair? (cdr clause))
            (null? (cddr clause)))
    (refuse procedure "a check entry is a name and one value, not ~s" clause))
  clause)

(define (sexp->check entry)
  (unless (and (pair? entry) (eq? (car entry) 'check))
    (refuse 'sexp->checks "a check entry starts with check, not ~s" entry))
  (let loop ((clauses (cdr entry)) (url #f) (status #f) (detail #f) (moved-to #f))
    (cond
      [(null? clauses)
       (unless url
         (refuse 'sexp->checks "a check entry names no url"))
       (unless (memq status %statuses)
         (refuse 'sexp->checks
                 "the check of ~a has status ~s, and the statuses are ~s"
                 url status %statuses))
       (list (cons 'url url)
             (cons 'status status)
             (cons 'detail detail)
             (cons 'moved-to moved-to))]
      [else
        (let* ((clause (entry-clause 'sexp->checks (car clauses)))
               (name (car clause))
               (value (cadr clause)))
          (case name
            [(url) (loop (cdr clauses) value status detail moved-to)]
            [(status) (loop (cdr clauses) url value detail moved-to)]
            [(detail) (loop (cdr clauses) url status value moved-to)]
            [(moved-to) (loop (cdr clauses) url status detail value)]
            [else
              ;; An unknown clause is ignored the way the protocol ignores an
              ;; unknown field: a file from a newer build still reads when the
              ;; clauses this build needs are there.
              (loop (cdr clauses) url status detail moved-to)]))])))

(define (sexp->checks datum)
  "Return the readings the checks file @var{datum} holds, or refuse it by name.

The kind, the version and every entry are checked; a file of another version or
a reading with a status outside `check-statuses' is refused rather than read as
something it is not.

@example
(sexp->checks (checks->sexp '()))
@result{} ()
@end example"
  (unless (and (pair? datum) (eq? (car datum) 'anansi-checks))
    (refuse 'sexp->checks "a checks file starts with anansi-checks, not ~s" datum))
  (unless (and (pair? (cdr datum))
            (equal? (cadr datum) (list 'version %version)))
    (refuse 'sexp->checks
            "this build reads checks file version ~a, and the file says ~s"
            %version
            (and (pair? (cdr datum)) (cadr datum))))
  (map sexp->check (cddr datum)))

(define (write-checks! path checks)
  "Write @var{checks} to @var{path} atomically and return @var{path}.

The reading is written through the same temporary-file-and-rename the other
trees use, so a killed check leaves the previous reading rather than a shorter
one.  The mode is the shared writer's 0600: a reading names the addresses a
person keeps, and another user on the machine has no business reading them.

@example
(write-checks! \"/tmp/bookmarks.scm.checks.scm\" '())
@end example"
  (unless (string? path)
    (refuse 'write-checks! "a checks file name is a string, not ~s" path))
  (write-atomic-file! path
                      (string-append
                       ";; anansi link check -- version "
                       (number->string %version)
                       ".\n"
                       ";;\n"
                       ";; One (check ...) entry per address the bookmarks file holds.\n"
                       ";; Statuses: ok, moved, gone, not-a-page, skipped.\n"
                       ";; Written by anansi; a reader refuses another version.\n"
                       "\n"
                       (with-output-to-string
                         (lambda () (write (checks->sexp checks))))
                       "\n"))
  path)

;; One datum, refused when the file holds another after it.
(define (read-datum port path)
  (catch 'read-error
         (lambda () (read port))
         (lambda (key . arguments)
           (refuse 'read-checks "~a does not hold a readable reading: ~s"
                   path arguments))))

(define (read-checks path)
  "Return the readings the checks file at @var{path} holds.

This is the strict reader: a missing file, an unreadable one, another version
and trailing data are refused by name.  A session, which must start even when
the file is bad, uses `load-checks'.

@example
(read-checks \"/tmp/bookmarks.scm.checks.scm\")
@result{} ()
@end example"
  (unless (string? path)
    (refuse 'read-checks "a checks file name is a string, not ~s" path))
  (catch 'system-error
         (lambda ()
           (call-with-input-file path
                                 (lambda (port)
                                   (set-port-encoding! port "UTF-8")
                                   (let ((datum (read-datum port path)))
                                     (when (eof-object? datum)
                                       (refuse 'read-checks "~a is empty" path))
                                     (let ((extra (read-datum port path)))
                                       (unless (eof-object? extra)
                                         (refuse 'read-checks
                                                 "~a holds another datum after the reading: ~s"
                                                 path extra)))
                                     (sexp->checks datum)))))
         (lambda (key . arguments)
           (refuse 'read-checks "~a cannot be read: ~s" path arguments))))

(define* (load-checks path #:key (on-torn (lambda (message) #t)))
  "Return the readings at @var{path}, or the empty list when it cannot be read.

A missing file means no check has run, which is not a finding; a file that is
torn or of another version is *ignored rather than loaded*, and @var{on-torn}
receives one sentence saying why.  The file is left where it is.

@example
(load-checks \"/tmp/nothing.scm\")
@result{} ()
@end example"
  (cond
    [(not (and (string? path) (file-exists? path))) '()]
    [else
      (catch 'checks-error
             (lambda () (read-checks path))
             (lambda (key procedure message arguments data)
               (on-torn (apply format #f message arguments))
               '()))]))

;; ====== What a reading says ======

(define (checks-count checks)
  "Return how many addresses @var{checks} holds.

The count is the number of *addresses*, not the number of links in the file: a
page written twice under two folders was asked about once.

@example
(checks-count '())
@result{} 0
@end example"
  (length checks))

(define (checks-of-status checks status)
  "Return the readings in @var{checks} whose status is @var{status}."
  (filter (lambda (check) (eq? (assoc-ref check 'status) status)) checks))

(define (checks-failing checks)
  "Return the readings a person has to act on: gone and not-a-page.

A moved link is worth knowing and not a failure -- the page is still there, at
another address -- and a skipped link was never a page.  This is the list the
run's exit status and the *Checks* row's warning count are about.

@example
(checks-failing '())
@result{} ()
@end example"
  (append (checks-of-status checks 'gone)
          (checks-of-status checks 'not-a-page)))

(define (checks-summary checks)
  "Return one sentence about @var{checks}, for the echo area and the job's end.

The sentence names how many addresses were checked and how many of each status
there are, with the failures first because they are what a person acts on.

@example
(checks-summary '())
@result{} \"checked 0 links: 0 ok, 0 moved, 0 gone, 0 not a page, 0 skipped\"
@end example"
  (format #f
          "checked ~a link~a: ~a ok, ~a moved, ~a gone, ~a not a page, ~a skipped"
          (checks-count checks)
          (if (= (checks-count checks) 1) "" "s")
          (length (checks-of-status checks 'ok))
          (length (checks-of-status checks 'moved))
          (length (checks-of-status checks 'gone))
          (length (checks-of-status checks 'not-a-page))
          (length (checks-of-status checks 'skipped))))

;; One row of the *Checks* buffer: the status first, because it is the column a
;; person scans, then the address, then the checker's own sentence.
(define (check-row check)
  (format #f "~a  ~a  ~a"
          (string-pad-right (symbol->string (assoc-ref check 'status)) 11)
          (assoc-ref check 'url)
          (or (assoc-ref check 'detail) "")))

(define (checks-rows checks)
  "Return @var{checks} as the rows a `*Checks*' buffer draws.

One line per reading, status first, then the address and the checker's sentence;
the list is the file's order.  A reading with no checks is one row saying so,
because a buffer that draws nothing looks like a buffer that failed to load.

@example
(length (checks-rows '()))
@result{} 1
@end example"
  (if (null? checks)
    (list "no check has run; M-x check-bookmarks asks the servers")
    (cons (checks-summary checks)
          (map check-row checks))))
