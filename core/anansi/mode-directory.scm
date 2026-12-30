;; anansi -- user mode files from the configuration directory
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; A drop-in directory of user modes (ADR-106).  Each `.scm` file in the
;; directory is a plain Scheme program evaluated in a fresh module that has
;; `(anansi api)` available and the session bound as `session`.  It defines its
;; commands, hooks and mode in that session; it is not enabled until the
;; configuration's `modes` row or a command enables it.
;;
;; The loader reads the files in filename order and answers the canonical paths
;; it has loaded.  The session keeps that list, so a reload scans the directory
;; again and loads only files that have not been loaded yet.  A file that
;; cannot be read or raises is one finding naming the file, the rest of the
;; directory still loads, and a snapshot of the session's registries is restored
;; so a file that defined a mode before it raised leaves nothing behind and can
;; be fixed and loaded on the next reload.
;;
;; Mode files are trusted code, not configuration: `(anansi api)` is imported
;; and the whole language is available, because a mode is Scheme in the core's
;; process (`docs/security.md`).  The configuration file's allow-list sandbox
;; does not apply here.
;;
;; Nothing here names an OS, an absolute path or an environment variable: the
;; directory is a value the caller gives.

(define-module (anansi mode-directory)
  #:declarative? #t
  #:use-module (ice-9 format)
  #:use-module (ice-9 ftw)
  #:use-module (ice-9 receive)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module ((anansi failures) #:select (exception-sentence))
  #:export (load-mode-directory))

;; The module one user mode file is evaluated in: `(guile)`, `(anansi api)`,
;; and the session as `session`.  It is fresh for every file, so two files
;; cannot see each other's helper definitions, and every file sees the same
;; public API a shipped mode uses.
(define (mode-file-module session)
  "Return a fresh module for a user mode file, with SESSION bound as session."
  (let ((module (make-module)))
    (module-use! module (resolve-module '(guile)))
    (module-use! module (resolve-module '(anansi api)))
    (module-define! module 'session session)
    module))

;; Read every form in PATH before evaluating any of them, so a syntax error
;; defines nothing.
(define (read-mode-forms path)
  "Return the Scheme forms in the user mode file PATH, oldest first."
  (call-with-input-file
      path
    (lambda (port)
      (set-port-encoding! port "UTF-8")
      (let loop ((forms '()))
        (let ((form (read port)))
          (if (eof-object? form)
            (reverse forms)
            (loop (cons form forms))))))))

;; Read and evaluate every form in PATH in one fresh module for SESSION.  When
;; SNAPSHOT and RESTORE! are given, they bracket the evaluation so a failure
;; restores the registries the file may have changed.  Answers `(values #t #f)`
;; when the whole file loaded, and `(values #f SENTENCE)` when reading or
;; evaluation failed.
(define (load-mode-file session path snapshot restore!)
  "Load the user mode file PATH into SESSION and answer whether it loaded."
  (let* ((module (mode-file-module session))
         (snapshot-value (and snapshot (snapshot))))
    (catch #t
           (lambda ()
             (for-each (lambda (form) (eval form module))
                       (read-mode-forms path))
             (values #t #f))
           (lambda (key . arguments)
             (when (and snapshot-value restore!)
               (restore! snapshot-value))
             (values #f
                     (format #f "mode file ~a could not be loaded: ~a"
                             path
                             (exception-sentence key arguments)))))))

;; The names of the `.scm` files in DIRECTORY, sorted lexicographically.  A
;; hidden file (an editor's lock or backup) is not a mode file.
(define (directory-mode-files directory)
  "Return the sorted `.scm` file names in DIRECTORY."
  (sort (filter (lambda (name)
                  (and (string-suffix? ".scm" name)
                       (not (string-prefix? "." name))))
                (scandir directory))
        string<?))

(define* (load-mode-directory session directory loaded
                              #:key (snapshot #f) (restore! #f))
  "Load every new user mode file in DIRECTORY into SESSION.

LOADED is the list of canonical paths already loaded.  Each `.scm` file not in
LOADED is evaluated in filename order in a fresh module with `(anansi api)` and
`session` available; once it loads, its canonical path is added to the answer.
When SNAPSHOT is given, it is called before each file's forms are evaluated and
the `restore!` procedure, when also given, is called with the snapshot if the
file raises, so a failed file leaves no partial registries behind.  A missing
directory answers LOADED with no findings.  A file that cannot be read or raises
is left out of LOADED and named in the findings, and the rest of the directory
still loads.

Answers two values: the updated list of loaded paths and a list of finding
strings, in filename order."
  (cond
    [(not (file-exists? directory))
     (values loaded '())]
    [(not (file-is-directory? directory))
     (values loaded
             (list (format #f "the mode directory ~a is not a directory" directory)))]
    [else
     (let ((names (catch #t
                         (lambda () (cons #t (directory-mode-files directory)))
                         (lambda (key . arguments)
                           (cons #f (exception-sentence key arguments))))))
       (if (not (car names))
         (values loaded
                 (list (format #f "the mode directory ~a cannot be read: ~a"
                               directory
                               (cdr names))))
         (let loop ((remaining (cdr names)) (loaded loaded) (findings '()))
           (if (null? remaining)
             (values loaded (reverse findings))
             (let* ((path (in-vicinity directory (car remaining)))
                    (canonical (catch #t
                                      (lambda () (canonicalize-path path))
                                      (lambda args #f))))
               (cond
                 [(file-is-directory? path)
                  (loop (cdr remaining) loaded findings)]
                 [(not canonical)
                  (loop (cdr remaining) loaded
                        (cons (format #f "mode file ~a cannot be read" path)
                              findings))]
                 [(member canonical loaded)
                  (loop (cdr remaining) loaded findings)]
                 [else
                  (receive (ok? finding)
                           (load-mode-file session canonical snapshot restore!)
                           (if ok?
                             (loop (cdr remaining)
                                   (cons canonical loaded)
                                   findings)
                             (loop (cdr remaining) loaded
                                   (cons finding findings))))]))))))]))
