;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; One careful write, for every file the core owns (README.org, Section 4.5,
;; rules 1 and 3; tasks M4-02, M4-05 and M4-08).
;;
;; The visit tree, the bookmarks and the session are three files with one rule:
;; the core is their only writer, and a reader must never see a half-written one.
;; That rule is this module -- a temporary file in the destination's directory, the
;; mode set there, and a rename over the destination -- rather than three copies of
;; it, because a mode that only two of three writers set is the one that leaks.
;;
;; The directory is created first, because the first run of a browser has none of
;; these files and the platform's state directory does not create itself.
;;
;; Nothing here names an OS, reads an environment variable or decides *what* a
;; file means: it writes bytes where it is told, and the modules above decide the
;; bytes.

(define-module (anansi file)
  #:declarative? #t
  #:use-module (ice-9 format)
  #:export (ensure-directory
            write-atomic-file!))

(define (refuse procedure message . arguments)
  (apply scm-error 'anansi-file-error procedure message arguments (list #f)))

(define (ensure-directory path)
  "Create @var{path} and its parents when they are not there.

An existing directory is not an error; another failure is one, and it is raised
by name rather than swallowed, because a file that silently failed to save would
be a promise the browser did not keep.

@example
(ensure-directory \"/home/someone/.local/state/anansi\")
@end example"
  (unless (file-exists? path)
    (let ((parent (dirname path)))
      (unless (string=? parent path)
        (ensure-directory parent)))
    (catch 'system-error
           (lambda () (mkdir path))
           (lambda (key . arguments)
             (unless (file-exists? path)
               (refuse 'ensure-directory
                       "~a cannot be created: ~a"
                       path
                       (if (and (>= (length arguments) 2) (string? (cadr arguments)))
                         (apply format #f (cadr arguments) (caddr arguments))
                         "the operating system refused it")))))))

(define* (write-atomic-file! path text #:key (mode #o600))
  "Write @var{text} to @var{path} atomically, with file mode @var{mode}.

The text goes to @var{path} plus @code{.tmp} in the same directory, the mode is
set there, and the file is renamed over the destination: a reader sees either the
old file or the new one, never a half-written one.  The temporary file is removed
when the write fails, so a failed save leaves no debris and no changed
destination.  The mode defaults to 0600, because every file this module writes is
the person's own: a tree, a bookmark list, a session.

@example
(write-atomic-file! \"history.scm\" text)
@end example"
  (unless (string? path)
    (refuse 'write-atomic-file! "a file name is a string, not ~s" path))
  (ensure-directory (dirname path))
  (let ((temporary (string-append path ".tmp")))
    (catch #t
           (lambda ()
             (call-with-output-file temporary
                                    (lambda (port)
                                      (set-port-encoding! port "UTF-8")
                                      (display text port)))
             (chmod temporary mode)
             (rename-file temporary path)
             path)
           (lambda (key . arguments)
             (when (file-exists? temporary)
               (false-if-exception (delete-file temporary)))
             (apply throw key arguments)))))
