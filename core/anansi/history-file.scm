;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The visit tree as one file: the versioned s-expression, written atomically and
;; read with its digest checked (README.org, Sections 4.5 and 11, task M4-02).
;;
;; Section 4.5's rule 1 says the canonical form of a tree is a versioned
;; adjacency list, and rule 3 says the core is its one writer.  This module is
;; that writer and reader, and nothing else: `(anansi history)' owns what a visit
;; means and `(anansi tree)' owns the links; here a tree becomes a file and a file
;; becomes a tree.
;;
;; *The envelope.*  The file holds one datum:
;;
;;   (anansi-history-file
;;    (version 1)
;;    (digest "sha256:...")
;;    (tree (anansi-history (version 1) (node ...))))
;;
;; The wrapper exists for the digest.  A rename is atomic, so a torn write
;; should be impossible -- but "should be" is not something a reader can check,
;; and a file that parses as a shorter tree is exactly what a disk that filled up
;; leaves behind.  The digest is over the *text of the tree datum*, so a truncated
;; final node, a changed title or a reordered clause is refused by name instead of
;; loaded as a history the person never had.
;;
;; *Atomic write and mode.*  A file is written to `<path>.tmp' in the same
;; directory, chmod 0600, and renamed over the destination.  The directory is the
;; same, so the rename is atomic; the temporary name is fixed, so a leftover from
;; a killed process is replaced rather than accumulating.  The mode is set before
;; the rename, so the tree is never readable by another user, not even for an
;; instant.
;;
;; *What is refused.*  An empty file, trailing data after the datum, a version
;; other than 1, a missing or malformed digest, a digest that does not match, a
;; tree of another kind, and every malformed node `(anansi history)' refuses.
;; Nothing is repaired: a repaired history is a history with a node missing and no
;; way to know which.
;;
;; *Loading is not reading.*  `read-history-file' raises; `load-history-file' is
;; what a session calls at start, because a session must start even when the file
;; is bad.  It answers an empty history and hands the sentence to a reporter, and
;; it leaves the bad file where it is: overwriting it would destroy the only copy
;; of what went wrong.

(define-module (anansi history-file)
  #:declarative? #t
  #:use-module (anansi file)
  #:use-module (anansi history)
  #:use-module (anansi sha256)
  #:use-module (anansi tree)
  #:use-module (ice-9 format)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module ((anansi file) #:select (write-atomic-file! ensure-directory))
  ;; Re-exported so a caller that already imports `(anansi history-file)' for its
  ;; reader can write a file with the same rule; the definition is `(anansi file)'s.
  #:re-export (write-atomic-file!)
  #:export (history-file-version
            history-file-datum
            history-file-text
            file-datum->history
            write-history-file!
            read-history-file
            load-history-file
            default-history-file
            history-file-digest))

;; The version this module writes and the only one it reads.  A later shape is a
;; new number and a reader that understands both, decided in the task that needs
;; it; a file this build cannot read is refused by number rather than guessed at.
(define %version
  1)

(define (history-file-version)
  "Return the history file version this module writes and reads.

The number is in the envelope and in every report; version 1 is the adjacency
list Section 4.5 documents, and a file with another number is refused by name
because this build cannot know what it holds.

@example
(history-file-version)
@result{} 1
@end example"
  %version)

(define (refuse procedure message . arguments)
  (apply scm-error 'history-file-error procedure message arguments (list #f)))

;; ====== The text of a tree ======

;; The tree's own s-expression text, which is what the digest covers.  `write' is
;; used rather than `pretty-print' so that the digest is over one deterministic
;; string: a change in the pretty printer would otherwise invalidate every file
;; this tree has written.
(define (tree-text history)
  (with-output-to-string
    (lambda ()
      (write (history->sexp history)))))

(define (history-file-digest history)
  "Return the digest the envelope of @var{history} carries.

The digest is @code{sha256-hex} of the tree datum's written text, with a
@code{sha256:} prefix so that a later digest can be named without a reader
guessing.  It is public because a test and a report both ask what a file's digest
should be.

@example
(string-prefix? \"sha256:\" (history-file-digest (make-history)))
@result{} #t
@end example"
  (require-history 'history-file-digest history)
  (sha256-file-digest (tree-text history)))

(define (require-history procedure value)
  (unless (history? value)
    (refuse procedure "a visit tree is expected here, not ~s" value))
  value)

(define (history-file-datum history)
  "Return @var{history} as the datum the history file holds.

The shape is the envelope the module commentary documents: a version, a digest
and the tree.  It is a value and not text, so a test compares it whole and the
writer is the only thing that decides how it is spelled.

@example
(car (history-file-datum (make-history)))
@result{} anansi-history-file
@end example"
  (require-history 'history-file-datum history)
  (list 'anansi-history-file
        (list 'version %version)
        (list 'digest (history-file-digest history))
        (list 'tree (history->sexp history))))

(define %header
  (string-append
   ";; anansi history -- version " (number->string %version) ".\n"
   ";;\n"
   ";; The visit tree (README.org, Section 4.5).  The file is one s-expression:\n"
   ";; an envelope with a version, a digest of the tree's text, and the tree.\n"
   ";; A reader refuses a file whose digest does not match its text, so a torn\n"
   ";; write is not loaded as a shorter history.\n"
   ";;\n"
   ";; Written by anansi.  Edit it by hand and the digest will not match; import\n"
   ";; it with anansi --import-history, which recomputes it and says so.\n"))

(define (history-file-text history)
  "Return @var{history} as the complete text of a history file.

The text is the header, a blank line, and the envelope datum written with
@code{write}, followed by a newline.  Writing the datum on one line is deliberate:
the digest covers the exact text, and a formatter that reflowed it would make
every file written by this version unreadable by it.

@example
(string-prefix? \";; anansi history\" (history-file-text (make-history)))
@result{} #t
@end example"
  (require-history 'history-file-text history)
  (string-append %header
                 "\n"
                 (with-output-to-string
                   (lambda ()
                     (write (history-file-datum history))))
                 "\n"))

;; ====== Reading one ======

;; One clause of the envelope -- `(version 1)', `(digest "...")', `(tree ...)' --
;; refused when it is not a symbol with exactly one value.
(define (envelope-clause procedure clause)
  (unless (and (pair? clause)
            (symbol? (car clause))
            (pair? (cdr clause))
            (null? (cddr clause)))
    (refuse procedure
            "a history file clause is a name and one value, not ~s"
            clause))
  clause)

(define (file-datum->history datum)
  "Return the visit tree the history file @var{datum} holds, checking its digest.

Every part of the envelope is checked in the order a reader meets it: the kind,
the version, the digest's spelling, the tree's own links, and finally the digest
against the tree's text.  The digest is checked last because it compares text,
and a tree that is malformed has no text to compare -- the sentence a person needs
is the node, not the digest.

@example
(file-datum->history (history-file-datum (make-history)))
@result{} an empty visit tree
@end example"
  (unless (and (pair? datum) (eq? (car datum) 'anansi-history-file))
    (refuse 'file-datum->history
            "a history file starts with anansi-history-file, not ~s"
            datum))
  (unless (list? (cdr datum))
    (refuse 'file-datum->history "a history file is a proper list, not ~s" datum))
  (let loop ((clauses (cdr datum))
             (version #f) (digest #f) (tree-datum #f)
             (have-version? #f) (have-digest? #f) (have-tree? #f))
    (cond
      [(null? clauses)
       (unless have-version?
         (refuse 'file-datum->history "the history file names no (version N)"))
       (unless have-digest?
         (refuse 'file-datum->history "the history file names no (digest ...)"))
       (unless have-tree?
         (refuse 'file-datum->history "the history file holds no (tree ...)"))
       (let ((history (sexp->history tree-datum)))
         (let ((expected (sha256-file-digest
                          (with-output-to-string
                            (lambda () (write tree-datum))))))
           (unless (equal? digest expected)
             (refuse 'file-datum->history
                     (string-append
                      "the history file's digest does not match its text: "
                      "the envelope says ~a and the tree is ~a")
                     digest
                     expected)))
         history)]
      [else
        (let* ((clause (envelope-clause 'file-datum->history (car clauses)))
               (name (car clause))
               (value (cadr clause)))
          (when (or (and (eq? name 'version) have-version?)
                  (and (eq? name 'digest) have-digest?)
                  (and (eq? name 'tree) have-tree?))
            (refuse 'file-datum->history
                    "the history file names ~s twice" name))
          (case name
            [(version)
             (unless (equal? value %version)
               (refuse 'file-datum->history
                       "this build reads history file version ~a, and the file says ~s"
                       %version
                       value))
             (loop (cdr clauses) value digest tree-datum #t have-digest? have-tree?)]
            [(digest)
             (unless (and (string? value)
                       (string-prefix? "sha256:" value)
                       (= (string-length value) (+ 7 64)))
               (refuse 'file-datum->history
                       "a history file's digest is \"sha256:\" and 64 hex digits, not ~s"
                       value))
             (loop (cdr clauses) version value tree-datum have-version? #t have-tree?)]
            [(tree)
             (loop (cdr clauses) version digest value have-version? have-digest? #t)]
            [else
              ;; An unknown clause is ignored, the way the protocol ignores an
              ;; unknown field: a file written by a newer build still loads when the
              ;; clauses this build needs are there.
              (loop (cdr clauses) version digest tree-datum
                    have-version? have-digest? have-tree?)]))])))

(define (read-datum port path)
  (catch 'read-error
         (lambda () (read port))
         (lambda (key . arguments)
           (refuse 'read-history-file
                   "~a does not hold a readable s-expression: ~a"
                   path
                   (if (and (>= (length arguments) 2) (string? (cadr arguments)))
                     (apply format #f (cadr arguments) (caddr arguments))
                     "the reader refused it")))))

(define (read-history-file path)
  "Return the visit tree in the history file at @var{path}.

The file must hold exactly one datum and nothing but whitespace after it; a file
that ends early, a digest that does not match, a tree of another kind and any
malformed node are refused by name.  This is the strict reader: a program that
wants a tree or a sentence uses it.  A session, which must start even when its
history file is bad, uses `load-history-file'.

@example
(read-history-file \"history.scm\")
@result{} the visit tree the file holds
@end example"
  (unless (string? path)
    (refuse 'read-history-file "a file name is a string, not ~s" path))
  (catch 'system-error
         (lambda ()
           (call-with-input-file path
                                 (lambda (port)
                                   ;; The writer stores UTF-8.  A reader that
                                   ;; trusted the locale would turn a title
                                   ;; like "— 日本語" into mojibake on a machine
                                   ;; whose default encoding is ASCII, and the
                                   ;; digest would then refuse a file it wrote.
                                   (set-port-encoding! port "UTF-8")
                                   (let ((datum (read-datum port path)))
                                     (when (eof-object? datum)
                                       (refuse 'read-history-file "~a is empty" path))
                                     (let ((extra (read-datum port path)))
                                       (unless (eof-object? extra)
                                         (refuse 'read-history-file
                                                 (string-append
                                                  "~a holds another datum after the "
                                                  "history file: ~s")
                                                 path
                                                 extra)))
                                     (file-datum->history datum)))))
         (lambda (key . arguments)
           (refuse 'read-history-file
                   "~a cannot be read: ~a"
                   path
                   (if (and (>= (length arguments) 2) (string? (cadr arguments)))
                     (apply format #f (cadr arguments) (caddr arguments))
                     "the operating system refused it")))))

(define* (load-history-file path #:key (on-torn (lambda (message) #t)))
  "Return the visit tree in @var{path}, or an empty history when it cannot be read.

This is what a session calls at start.  A missing file is not an error -- the
first run of a browser has no history -- and a file that is torn, edited or of
another version is *ignored rather than loaded*: the answer is an empty history
and @var{on-torn} receives one sentence saying why, which the session prints where
its other findings go.  The bad file is left untouched, because overwriting it
would destroy the only copy of what went wrong.

@example
(tree-node-count (load-history-file \"missing.scm\"))
@result{} 0
@end example"
  (cond
    [(not (and (string? path) (file-exists? path))) (make-history)]
    [else
      (catch 'history-file-error
             (lambda () (read-history-file path))
             (lambda (key procedure message arguments data)
               (on-torn (apply format #f message arguments))
               (make-history)))]))

;; ====== Writing one ======

(define (write-history-file! path history)
  "Write @var{history} to @var{path} atomically and return @var{path}.

The file is mode 0600: a visit tree is the person's browsing, and another user on
the machine has no business reading it.  The write is atomic (see
`write-atomic-file!'), so a crash leaves the previous file rather than a torn one.

@example
(write-history-file! \"history.scm\" (make-history))
@end example"
  (require-history 'write-history-file! history)
  (write-atomic-file! path (history-file-text history)))

;; ====== Where it lives ======

(define (default-history-file)
  "Return the history file a run uses when nothing names another, or @code{#f}.

The rule is the XDG one, because the file is state rather than configuration:
@code{$XDG_STATE_HOME/anansi/history.scm}, or
@code{$HOME/.local/state/anansi/history.scm} when that variable is unset.  A
machine with neither variable answers @code{#f}, and the caller decides whether
that is a run without persistence or a refusal.

@example
(default-history-file)
@result{} \"/home/someone/.local/state/anansi/history.scm\"
@end example"
  (let ((state (getenv "XDG_STATE_HOME"))
        (home (getenv "HOME")))
    (cond
      [(and state (not (string-null? state)))
       (string-append state "/anansi/history.scm")]
      [(and home (not (string-null? home)))
       (string-append home "/.local/state/anansi/history.scm")]
      [else #f])))
