;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; One site's outline as one file: the tree a crawl produced, written atomically
;; and read with its digest checked (README.org, Sections 4.5 and 11, task
;; M6-06).
;;
;; Section 4.5's rule 1 says the canonical form of a tree is a versioned
;; adjacency list, and rule 3 says the core is its one writer.  This module is
;; that writer and reader for the outline kind, and nothing else: `(anansi tree)'
;; owns the links, `(anansi crawl)' owns what a node means, and here a tree
;; becomes a file and a file becomes a tree.
;;
;; *The envelope.*  The file holds one datum:
;;
;;   (anansi-outline-file
;;    (version 1)
;;    (digest "sha256:...")
;;    (tree (anansi-outline (version 1) (node ...))))
;;
;; The wrapper exists for the digest.  A rename is atomic, so a torn write should
;; be impossible -- but "should be" is not something a reader can check, and a
;; file that parses as a shorter crawl is exactly what a disk that filled up
;; leaves behind.  The digest is over the *text of the tree datum*, so a truncated
;; final node, a changed title or a reordered clause is refused by name instead
;; of loaded as an outline the person never had.
;;
;; *One file per site.*  The default name is the host, because an outline is read
;; as "the pages on this site" and a date or a job id would make the same site's
;; outline a different file every run.  A host with characters a file name cannot
;; hold is folded to `-', and a URL with no host writes `site.scm'.
;;
;; *What is refused.*  An empty file, trailing data after the datum, a version
;; other than 1, a missing or malformed digest, a digest that does not match, a
;; tree of another kind, and every malformed node `(anansi tree)' refuses.
;; Nothing is repaired: a repaired outline is an outline with a node missing and
;; no way to know which.
;;
;; Nothing here starts a crawl, asks a server or names an OS: the crawl is
;; `(anansi crawl)'s work, and this module only writes what it returned.

(define-module (anansi outline-file)
  #:declarative? #t
  #:use-module (anansi file)
  #:use-module (anansi internal araneola)
  #:use-module (anansi sha256)
  #:use-module (anansi tree)
  #:use-module (ice-9 format)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module ((anansi file) #:select (write-atomic-file! ensure-directory))
  #:re-export (write-atomic-file!)
  #:export (outline-file-version
            outline-file-datum
            outline-file-text
            file-datum->outline
            write-outline-file!
            read-outline-file
            load-outline-file
            default-outline-file
            outline-file-digest))

;; The version this module writes and the only one it reads.
(define %version
  1)

(define %kind
  'anansi-outline)

(define %envelope-kind
  'anansi-outline-file)

(define %header
  (string-append
   ";; anansi outline -- one site's pages, written by a crawl.\n"
   ";; Read with (anansi outline-file); do not edit the digest by hand."))

(define (outline-file-version)
  "Return the outline file version this module writes and reads.

The number is in the envelope and in every report; version 1 is the adjacency
list Section 4.5 documents, and a file with another number is refused by name
because this build cannot know what it holds.

@example
(outline-file-version)
@result{} 1
@end example"
  %version)

(define (refuse procedure message . arguments)
  (apply scm-error 'outline-file-error procedure message arguments (list #f)))

(define (require-outline procedure value)
  (unless (tree? value)
    (refuse procedure "a tree is needed here, not ~s" value))
  (unless (eq? (tree-kind value) %kind)
    (refuse procedure
            "an outline file holds a tree of kind ~s, not ~s"
            %kind
            (tree-kind value)))
  value)

;; ====== The text of a tree ======

(define (tree-text outline)
  (with-output-to-string
    (lambda ()
      (write (tree->sexp outline)))))

(define (outline-file-digest outline)
  "Return the digest the envelope of @var{outline} carries.

The digest is @code{sha256-hex} of the tree datum's written text, with a
@code{sha256:} prefix so that a later digest can be named without a reader
guessing.  It is public because a test and a report both ask what a file's
digest should be.

@example
(string-prefix? \"sha256:\" (outline-file-digest (make-tree #:kind 'anansi-outline)))
@result{} #t
@end example"
  (require-outline 'outline-file-digest outline)
  (sha256-file-digest (tree-text outline)))

(define (outline-file-datum outline)
  "Return @var{outline} as the envelope datum an outline file holds.

The shape is @code{(anansi-outline-file (version 1) (digest \"sha256:...\")
(tree (anansi-outline ...)))}.  The tree is `tree->sexp''s value, so the file
holds the same adjacency list the history file would, under the outline kind.

@example
(car (outline-file-datum (make-tree #:kind 'anansi-outline)))
@result{} anansi-outline-file
@end example"
  (require-outline 'outline-file-datum outline)
  (list %envelope-kind
        (list 'version %version)
        (list 'digest (outline-file-digest outline))
        (list 'tree (tree->sexp outline))))

(define (outline-file-text outline)
  "Return @var{outline} as the complete text of an outline file.

The text is the header, a blank line, and the envelope datum written with
@code{write}, followed by a newline.  Writing the datum on one line is
deliberate: the digest covers the exact text, and a formatter that reflowed it
would make every file written by this version unreadable by it.

@example
(string-prefix? \";; anansi outline\" (outline-file-text (make-tree #:kind 'anansi-outline)))
@result{} #t
@end example"
  (require-outline 'outline-file-text outline)
  (string-append %header
                 "\n"
                 (with-output-to-string
                   (lambda ()
                     (write (outline-file-datum outline))))
                 "\n"))

;; ====== Reading one ======

(define (envelope-clause procedure clause)
  (unless (and (pair? clause)
            (symbol? (car clause))
            (pair? (cdr clause))
            (null? (cddr clause)))
    (refuse procedure
            "an outline file clause is a name and one value, not ~s"
            clause))
  clause)

(define (valid-digest? value)
  (and (string? value)
    (string-prefix? "sha256:" value)
    (= (string-length value) (+ 7 64))))

(define (file-datum->outline datum)
  "Return the outline tree the outline file @var{datum} holds, checking its digest.

Every part of the envelope is checked in the order a reader meets it: the kind,
the version, the digest's spelling, the tree's own links, the tree's kind, and
finally the digest against the tree's text.  The digest is checked last because
it compares text, and a tree that is malformed has no text to compare -- the
sentence a person needs is the node, not the digest.

@example
(file-datum->outline (outline-file-datum (make-tree #:kind 'anansi-outline)))
@result{} an empty outline tree
@end example"
  (unless (and (pair? datum) (eq? (car datum) %envelope-kind))
    (refuse 'file-datum->outline
            "an outline file starts with ~s, not ~s"
            %envelope-kind
            datum))
  (unless (list? (cdr datum))
    (refuse 'file-datum->outline
            "an outline file is a proper list, not ~s"
            datum))
  (let loop ((clauses (cdr datum))
             (version #f) (digest #f) (tree-datum #f)
             (have-version? #f) (have-digest? #f) (have-tree? #f))
    (cond
      [(null? clauses)
       (unless have-version?
         (refuse 'file-datum->outline "the outline file names no (version N)"))
       (unless have-digest?
         (refuse 'file-datum->outline "the outline file names no (digest ...)"))
       (unless have-tree?
         (refuse 'file-datum->outline "the outline file holds no (tree ...)"))
       (let ((outline (sexp->tree tree-datum)))
         (unless (eq? (tree-kind outline) %kind)
           (refuse 'file-datum->outline
                   "an outline file holds an ~s tree, not ~s"
                   %kind
                   (tree-kind outline)))
         (let ((expected (sha256-file-digest
                          (with-output-to-string
                            (lambda () (write tree-datum))))))
           (unless (equal? digest expected)
             (refuse 'file-datum->outline
                     (string-append
                      "the outline file's digest does not match its text: "
                      "the envelope says ~a and the tree is ~a")
                     digest
                     expected)))
         outline)]
      [else
        (let* ((clause (envelope-clause 'file-datum->outline (car clauses)))
               (name (car clause))
               (value (cadr clause)))
          (when (or (and (eq? name 'version) have-version?)
                  (and (eq? name 'digest) have-digest?)
                  (and (eq? name 'tree) have-tree?))
            (refuse 'file-datum->outline
                    "the outline file names ~s twice"
                    name))
          (case name
            [(version)
             (unless (equal? value %version)
               (refuse 'file-datum->outline
                       "this build reads outline file version ~a, and the file says ~s"
                       %version
                       value))
             (loop (cdr clauses) value digest tree-datum #t have-digest? have-tree?)]
            [(digest)
             (unless (valid-digest? value)
               (refuse 'file-datum->outline
                       "an outline file's digest is \"sha256:\" and 64 hex digits, not ~s"
                       value))
             (loop (cdr clauses) version value tree-datum have-version? #t have-tree?)]
            [(tree)
             (loop (cdr clauses) version digest value have-version? have-digest? #t)]
            [else
              ;; An unknown clause is ignored, the way the protocol ignores an
              ;; unknown field: a file written by a newer build still loads when
              ;; the clauses this build needs are there.
              (loop (cdr clauses) version digest tree-datum
                    have-version? have-digest? have-tree?)]))])))

(define (read-datum port path)
  (catch 'read-error
         (lambda () (read port))
         (lambda (key . arguments)
           (refuse 'read-outline-file
                   "~a does not hold a readable s-expression: ~a"
                   path
                   (if (and (>= (length arguments) 2) (string? (cadr arguments)))
                     (apply format #f (cadr arguments) (caddr arguments))
                     "the reader refused it")))))

(define (read-outline-file path)
  "Return the outline tree in the outline file at @var{path}.

The file must hold exactly one datum and nothing but whitespace after it; a file
that ends early, a digest that does not match, a tree of another kind and any
malformed node are refused by name.  This is the strict reader: a program that
wants a tree or a sentence uses it.  A session that must start even when its
outline is bad uses `load-outline-file'.

@example
(read-outline-file \"example.org.scm\")
@result{} the outline tree the file holds
@end example"
  (unless (string? path)
    (refuse 'read-outline-file "a file name is a string, not ~s" path))
  (catch 'system-error
         (lambda ()
           (call-with-input-file path
                                 (lambda (port)
                                   ;; The writer stores UTF-8.  A reader that
                                   ;; trusted the locale would turn a title like
                                   ;; "— 日本語" into mojibake on a machine whose
                                   ;; default encoding is ASCII, and the digest
                                   ;; would then refuse a file it wrote.
                                   (set-port-encoding! port "UTF-8")
                                   (let ((datum (read-datum port path)))
                                     (when (eof-object? datum)
                                       (refuse 'read-outline-file "~a is empty" path))
                                     (let ((extra (read-datum port path)))
                                       (unless (eof-object? extra)
                                         (refuse 'read-outline-file
                                                 (string-append
                                                  "~a holds another datum after the "
                                                  "outline file: ~s")
                                                 path
                                                 extra)))
                                     (file-datum->outline datum)))))
         (lambda (key . arguments)
           (refuse 'read-outline-file
                   "~a cannot be read: ~a"
                   path
                   (if (and (>= (length arguments) 2) (string? (cadr arguments)))
                     (apply format #f (cadr arguments) (caddr arguments))
                     "the operating system refused it")))))

(define* (load-outline-file path #:key (on-torn (lambda (message) #t)))
  "Return the outline in @var{path}, or an empty outline when it cannot be read.

This is what a session or a prompt calls.  A missing file is not an error -- a
site has not been crawled yet -- and a file that is torn, edited or of another
version is *ignored rather than loaded*: the answer is an empty outline and
@var{on-torn} receives one sentence saying why, which the caller prints where its
other findings go.  The bad file is left untouched, because overwriting it would
destroy the only copy of what went wrong.

@example
(tree-node-count (load-outline-file \"missing.scm\"))
@result{} 0
@end example"
  (cond
    [(not (and (string? path) (file-exists? path)))
     (make-tree #:kind %kind)]
    [else
      (catch 'outline-file-error
             (lambda () (read-outline-file path))
             (lambda (key procedure message arguments data)
               (on-torn (apply format #f message arguments))
               (make-tree #:kind %kind)))]))

;; ====== Writing one ======

(define (write-outline-file! path outline)
  "Write @var{outline} to @var{path} atomically and return @var{path}.

The file is mode 0600: an outline is a reading of the person's browsing, and
another user on the machine has no business reading it.  The write is atomic
(see `write-atomic-file!'), so a crash leaves the previous file rather than a
torn one.

@example
(write-outline-file! \"example.org.scm\" outline)
@end example"
  (require-outline 'write-outline-file! outline)
  (write-atomic-file! path (outline-file-text outline)))

;; ====== Where it lives ======

;; A host as a file-name stem: lower-case letters, digits, dots and hyphens, and
;; one hyphen for every other character.  A stem that is empty or a dot segment
;; becomes "site", because a file named `.scm' or `..' is not an outline.
(define (host-stem host)
  (let ((stem (if (and (string? host) (not (string-null? host)))
                (list->string
                 (map (lambda (char)
                        (if (or (char-alphabetic? char)
                              (char-numeric? char)
                              (memv char '(#\. #\-)))
                          char
                          #\-))
                      (string->list (string-downcase host))))
                "")))
    (if (or (string-null? stem) (string=? stem ".") (string=? stem ".."))
      "site"
      stem)))

(define* (default-outline-file url #:key (host #f))
  "Return the outline file a crawl of @var{url} writes when nothing names another.

The rule is the XDG data one, because an outline is data rather than
configuration: @code{$XDG_DATA_HOME/anansi/outlines/<host>.scm}, or
@code{$HOME/.local/share/anansi/outlines/<host>.scm} when the variable is unset.
@var{host} overrides the host @var{url} names, which is what a caller with a bare
host and no URL uses.  A machine with neither variable answers @code{#f}, and the
caller decides whether that is a run without persistence or a refusal.

@example
(default-outline-file \"https://example.org/\")
@result{} \"/home/someone/.local/share/anansi/outlines/example.org.scm\"
@end example"
  (let* ((site (host-stem (or host (url-host url))))
         (data (getenv "XDG_DATA_HOME"))
         (home (getenv "HOME")))
    (cond
      [(and data (not (string-null? data)))
       (string-append data "/anansi/outlines/" site ".scm")]
      [(and home (not (string-null? home)))
       (string-append home "/.local/share/anansi/outlines/" site ".scm")]
      [else #f])))
