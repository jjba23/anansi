;; anansi -- the downloads a session remembers
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The download rows as one file beside the history and the session.
;;
;; The host writes a download's file and holds the transfer; this module is the
;; core's versioned record of what the host reported, so that a restart can show
;; the files that are still on disk and offer to open or reveal them.  The shape
;; follows the history and session files: an envelope with a version and a
;; digest over the rows' exact text, then the rows themselves, written atomically
;; with mode 0600.
;;
;; *A running row on disk is an interrupted one.*  A file written while a
;; transfer was running describes a host process that no longer exists; the next
;; start marks that row failed with a sentence saying the browser ended before the
;; download finished, so it never looks alive and can never be cancelled against
;; nothing.  A completed, cancelled or failed row is restored as it was written.
;;
;; *A cap is part of the file.*  The newest rows are kept up to
;; `download-history-limit' (a hundred); older ones are pruned when the next
;; write happens or a longer file is loaded.  The file never grows without a
;; limit merely because a person downloaded many files.
;;
;; Nothing here talks to the host or opens a file other than the one it is given:
;; the rows are values and the file is bytes.

(define-module (anansi download-file)
  #:declarative? #t
  #:use-module (anansi download)
  #:use-module (anansi file)
  #:use-module (anansi sha256)
  #:use-module (ice-9 format)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (download-file-version
            download-history-limit
            downloads-file-datum
            downloads-file-text
            write-downloads-file!
            read-downloads-file
            load-downloads-file
            default-downloads-file))

;; The envelope version this module writes and the only one it reads.
(define %version
  1)

;; The most rows a file keeps: the newest hundred.
(define %limit
  100)

(define (download-file-version)
  "Return the downloads file version this module writes and reads.

Version 1 is the envelope: a version, a digest and a list of download rows.

@example
(download-file-version)
@result{} 1
@end example"
  %version)

(define (download-history-limit)
  "Return the most download rows a file keeps.

It is one hundred: a session's downloads list is useful as a recent record, and a
file that grew without a limit would be a second history nobody asked for.

@example
(download-history-limit)
@result{} 100
@end example"
  %limit)

(define (refuse procedure message . arguments)
  (apply scm-error 'download-file-error procedure message arguments (list #f)))

;; ====== The rows as data ======

(define (download-row->sexp download)
  (list 'download
        (list 'id (download-id download))
        (list 'url (download-url download))
        (list 'name (download-name download))
        (list 'path (download-path download))
        (list 'status (download-status download))
        (list 'received (download-received download))
        (list 'total (download-total download))
        (list 'reason (download-reason download))
        (list 'started (download-started download))
        (list 'finished (download-finished download))))

(define (rows-text rows)
  (with-output-to-string (lambda () (write rows))))

(define (first-rows rows limit)
  (let loop ((rest rows) (remaining limit) (kept '()))
    (cond
      [(or (null? rest) (<= remaining 0)) (reverse kept)]
      [else (loop (cdr rest) (- remaining 1) (cons (car rest) kept))])))

(define (clipped-downloads registry limit)
  (unless (and (integer? limit) (>= limit 0))
    (refuse 'downloads-file-datum
            "a downloads file limit is a whole number of rows, not ~s"
            limit))
  (first-rows (download-registry-downloads registry) limit))

(define* (downloads-file-datum registry #:key (limit %limit))
  "Return @var{registry} as the datum the downloads file holds.

The envelope is @code{(anansi-downloads-file (version 1) (digest \"sha256:...\")
(downloads ROWS))}; the digest covers the exact text of ROWS and the list keeps
the newest LIMIT rows, newest first.

@example
(car (downloads-file-datum (make-download-registry)))
@result{} anansi-downloads-file
@end example"
  (unless (download-registry? registry)
    (refuse 'downloads-file-datum
            "a downloads registry is expected here, not ~s" registry))
  (let* ((rows (map download-row->sexp (clipped-downloads registry limit)))
         (digest (sha256-file-digest (rows-text rows))))
    (list 'anansi-downloads-file
          (list 'version %version)
          (list 'digest digest)
          (list 'downloads rows))))

(define %header
  (string-append
   ";; anansi downloads -- version " (number->string %version) ".\n"
   ";;\n"
   ";; The download rows the core watched (README.md, the persistence).  One\n"
   ";; s-expression: an envelope with a version, a digest of the rows' text and\n"
   ";; the rows.  A reader refuses a file whose digest does not match, and a\n"
   ";; running row comes back marked interrupted because no host writes it.\n"
   ";;\n"
   ";; Written by anansi when a download starts or ends; read when it starts.\n"))

(define* (downloads-file-text registry #:key (limit %limit))
  "Return @var{registry} as the complete text of a downloads file.

The header, a blank line, the envelope datum written with @code{write} and a
newline.  The digest covers the exact text, so the reader refuses a torn or
edited file rather than loading a shorter list as if it were the whole one.

@example
(string-prefix? \";; anansi downloads\" (downloads-file-text (make-download-registry)))
@result{} #t
@end example"
  (unless (download-registry? registry)
    (refuse 'downloads-file-text
            "a downloads registry is expected here, not ~s" registry))
  (string-append %header
                 "\n"
                 (with-output-to-string
                   (lambda ()
                     (write (downloads-file-datum registry #:limit limit))))
                 "\n"))

(define* (write-downloads-file! path registry #:key (limit %limit))
  "Write @var{registry} to @var{path} atomically and return @var{path}.

Mode 0600 through the shared writer: a download row names a file the person has
on disk.  The newest LIMIT rows are kept and the write is atomic, so a crash
leaves the previous file rather than a torn one.

@example
(write-downloads-file! \"/tmp/downloads.scm\" (make-download-registry))
@end example"
  (unless (string? path)
    (refuse 'write-downloads-file! "a downloads file name is a string, not ~s" path))
  (write-atomic-file! path (downloads-file-text registry #:limit limit)))

;; ====== Reading one ======

(define (envelope-clause procedure clause)
  (unless (and (pair? clause)
            (symbol? (car clause))
            (pair? (cdr clause))
            (null? (cddr clause)))
    (refuse procedure
            "a downloads file clause is a name and one value, not ~s"
            clause))
  clause)

(define (field-clause procedure row name)
  (let ((entry (assq name (cdr row))))
    (unless (and entry (pair? (cdr entry)) (null? (cddr entry)))
      (refuse procedure
              "a downloads file row has no (~a ...) clause: ~s"
              name row))
    (cadr entry)))

(define (sexp->download row)
  (unless (and (pair? row) (eq? (car row) 'download) (list? (cdr row)))
    (refuse 'read-downloads-file
            "a downloads file row starts with download, not ~s" row))
  (let ((id (field-clause 'read-downloads-file row 'id))
        (url (field-clause 'read-downloads-file row 'url))
        (name (field-clause 'read-downloads-file row 'name))
        (path (field-clause 'read-downloads-file row 'path))
        (status (field-clause 'read-downloads-file row 'status))
        (received (field-clause 'read-downloads-file row 'received))
        (total (field-clause 'read-downloads-file row 'total))
        (reason (field-clause 'read-downloads-file row 'reason))
        (started (field-clause 'read-downloads-file row 'started))
        (finished (field-clause 'read-downloads-file row 'finished)))
    (unless (symbol? status)
      (refuse 'read-downloads-file
              "a downloads file row's status is a symbol, not ~s" status))
    (unless (memq status (download-statuses))
      (refuse 'read-downloads-file
              "a downloads file row's status is one of ~s, not ~s"
              (download-statuses) status))
    (catch 'download-error
           (lambda ()
             (make-download #:id id #:url url #:name name #:path path
                            #:status status #:received received #:total total
                            #:reason reason #:started started #:finished finished))
           (lambda (key procedure message arguments data)
             (apply refuse 'read-downloads-file message arguments)))))

(define (rows->registry rows limit)
  (let ((downloads (map sexp->download rows)))
    (make-download-registry #:downloads (first-rows downloads limit))))

(define* (file-datum->registry datum #:key (limit %limit))
  "Return the download registry the file envelope @var{datum} holds.

The envelope kind, version, digest's spelling, row list and digest against the
rows' text are checked in the order a reader meets them.  A bad row is refused
by the row's own sentence.

@example
(file-datum->registry (downloads-file-datum (make-download-registry)))
@result{} an empty download registry
@end example"
  (unless (and (pair? datum) (eq? (car datum) 'anansi-downloads-file))
    (refuse 'read-downloads-file
            "a downloads file starts with anansi-downloads-file, not ~s" datum))
  (unless (list? (cdr datum))
    (refuse 'read-downloads-file
            "a downloads file is a proper list, not ~s" datum))
  (let loop ((clauses (cdr datum))
             (version #f) (digest #f) (rows #f)
             (have-version? #f) (have-digest? #f) (have-rows? #f))
    (cond
      [(null? clauses)
       (unless have-version?
         (refuse 'read-downloads-file "the downloads file names no (version N)"))
       (unless have-digest?
         (refuse 'read-downloads-file "the downloads file names no (digest ...)"))
       (unless have-rows?
         (refuse 'read-downloads-file "the downloads file holds no (downloads ...)"))
       (unless (list? rows)
         (refuse 'read-downloads-file
                 "a downloads file's downloads value is a list, not ~s" rows))
       (let ((expected (sha256-file-digest (rows-text rows))))
         (unless (equal? digest expected)
           (refuse 'read-downloads-file
                   (string-append
                    "the downloads file's digest does not match its text: "
                    "the envelope says ~a and the rows are ~a")
                   digest expected)))
       (rows->registry rows limit)]
      [else
        (let* ((clause (envelope-clause 'read-downloads-file (car clauses)))
               (name (car clause))
               (value (cadr clause)))
          (when (or (and (eq? name 'version) have-version?)
                  (and (eq? name 'digest) have-digest?)
                  (and (eq? name 'downloads) have-rows?))
            (refuse 'read-downloads-file
                    "the downloads file names ~s twice" name))
          (case name
            [(version)
             (unless (equal? value %version)
               (refuse 'read-downloads-file
                       "this build reads downloads file version ~a, and the file says ~s"
                       %version value))
             (loop (cdr clauses) value digest rows #t have-digest? have-rows?)]
            [(digest)
             (unless (and (string? value)
                       (string-prefix? "sha256:" value)
                       (= (string-length value) (+ 7 64)))
               (refuse 'read-downloads-file
                       "a downloads file's digest is \"sha256:\" and 64 hex digits, not ~s"
                       value))
             (loop (cdr clauses) version value rows have-version? #t have-rows?)]
            [(downloads)
             (loop (cdr clauses) version digest value have-version? have-digest? #t)]
            [else
              (loop (cdr clauses) version digest rows
                    have-version? have-digest? have-rows?)]))])))

(define (read-datum port path)
  (catch 'read-error
         (lambda () (read port))
         (lambda (key . arguments)
           (refuse 'read-downloads-file
                   "~a does not hold a readable s-expression: ~a"
                   path
                   (if (and (>= (length arguments) 2) (string? (cadr arguments)))
                     (apply format #f (cadr arguments) (caddr arguments))
                     "the reader refused it")))))

(define* (read-downloads-file path #:key (limit %limit))
  "Return the download registry in the downloads file at @var{path}.

Strict: a missing or unreadable file, another envelope version, a digest that
does not match, trailing data and a malformed row are refused by name.  A
session, which must start even when its file is bad, uses `load-downloads-file'.

@example
(read-downloads-file \"/tmp/downloads.scm\")
@result{} the registry the file holds
@end example"
  (unless (string? path)
    (refuse 'read-downloads-file "a file name is a string, not ~s" path))
  (catch 'system-error
         (lambda ()
           (call-with-input-file path
                                 (lambda (port)
                                   (set-port-encoding! port "UTF-8")
                                   (let ((datum (read-datum port path)))
                                     (when (eof-object? datum)
                                       (refuse 'read-downloads-file "~a is empty" path))
                                     (let ((extra (read-datum port path)))
                                       (unless (eof-object? extra)
                                         (refuse 'read-downloads-file
                                                 (string-append
                                                  "~a holds another datum after the "
                                                  "downloads file: ~s")
                                                 path extra)))
                                     (file-datum->registry datum #:limit limit)))))
         (lambda (key . arguments)
           (refuse 'read-downloads-file
                   "~a cannot be read: ~a"
                   path
                   (if (and (>= (length arguments) 2) (string? (cadr arguments)))
                     (apply format #f (cadr arguments) (caddr arguments))
                     "the operating system refused it")))))

;; Mark every running row of REGISTRY as interrupted: a row on disk cannot have
;; a host still writing it, and leaving it running would offer a cancel for a
;; host that does not know its id.
(define (interrupt-running registry)
  (make-download-registry
   #:downloads
   (map (lambda (download)
          (if (download-running? download)
            (download-finish download
                             #:status 'failed
                             #:reason "the browser ended before the download finished")
            download))
        (download-registry-downloads registry))))

(define* (load-downloads-file path #:key
                              (on-torn (lambda (message) #t))
                              (limit %limit))
  "Return the download registry in @var{path}, or an empty one when unreadable.

A missing file is not an error -- a fresh profile has downloaded nothing -- and a
torn or foreign file is ignored rather than loaded: the answer is an empty
registry and @var{on-torn} receives one sentence saying why.  A running row the
file holds is marked failed with a sentence saying the browser ended before the
download finished, because no host process is writing it any more.

@example
(download-registry-running? (load-downloads-file \"/tmp/missing.scm\"))
@result{} #f
@end example"
  (cond
    [(not (and (string? path) (file-exists? path))) (make-download-registry)]
    [else
      (catch 'download-file-error
             (lambda () (interrupt-running (read-downloads-file path #:limit limit)))
             (lambda (key procedure message arguments data)
               (on-torn (apply format #f message arguments))
               (make-download-registry)))]))

;; ====== Where it lives ======

(define (default-downloads-file)
  "Return the downloads file a run uses when nothing names another, or @code{#f}.

The XDG state rule, beside the history and the session:
@code{$XDG_STATE_HOME/anansi/downloads.scm}, or
@code{$HOME/.local/state/anansi/downloads.scm} when the variable is unset.  A
machine with neither answers @code{#f}.

@example
(default-downloads-file)
@result{} \"/home/someone/.local/state/anansi/downloads.scm\"
@end example"
  (let ((state (getenv "XDG_STATE_HOME"))
        (home (getenv "HOME")))
    (cond
      [(and state (not (string-null? state)))
       (string-append state "/anansi/downloads.scm")]
      [(and home (not (string-null? home)))
       (string-append home "/.local/state/anansi/downloads.scm")]
      [else #f])))
