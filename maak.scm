;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; The chores a person runs in a checkout: the tests, the host, and the
;;; version.  Everything here is a shell command in the environment
;;; manifest.scm describes, at the revision channels.scm pins, because a
;;; task that meant the machine it was run on would not be a task.

(define-module (maak)
  #:export (build host install render test fmt check-formatting lint ci version release)
  #:declarative? #t
  #:use-module (ice-9 format)
  #:use-module (ice-9 textual-ports)
  #:use-module (maak maak)
  #:use-module (srfi srfi-13))

(define project-name 'navigisto)

(define (test)
  "Run the browser's tests, which are the veritas specs under test/."
  (pinned-shell (list "guile" "-L" "./scheme" "-L" "./test"
                      "-c" "'((@ (veritas runner) run-tests))'")))

(define (host)
  "Build the Rust host, which is the mechanism Guile cannot carry."
  (run (list "cargo" "build" "--offline" "-p" "navigisto-host")
       #:verbose? #t))

(define (build)
  "Build the host and the executable a distribution packages."
  (host)
  (run (list "cargo" "run" "--offline" "-p" "xtask" "--" "build")
       #:verbose? #t))

(define* (install #:key (prefix "/usr"))
  "Install the browser, its Scheme tree and its host under PREFIX."
  (run (list "cargo" "run" "--offline" "-p" "xtask" "--"
             "install" "--prefix" prefix)
       #:verbose? #t)
  (run (list "./scripts/install.sh" "--prefix" prefix)
       #:verbose? #t))

(define* (render #:key (file "README.org"))
  "Print the page FILE is read as, which is the browser reading a file."
  (pinned-shell (list "guile" "-L" "./scheme"
                      "-c" "((@ (navigisto main) main))"
                      "--render" file)))

;;; The files the formatter owns, as `find' spells them.  The Rust tree
;;; is formatted by rustfmt and the Scheme tree by sift, so this is the
;;; Scheme half: `target' and `.git' hold what nobody edits.
(define formatted-file-find
  "find . -maxdepth 6 \\( -name target -o -name reports -o -name dist -o -name .git \\) -prune -o -name \"*.scm\" -type f -print0")

(define (fmt)
  "Format every Scheme file with sift and every Rust file with rustfmt."
  (pinned-shell
   (list "sh" "-c"
         (string-append
          "set -eu\n"
          (format #f "~a | xargs -0 sift format --write" formatted-file-find)
          "\ncd rust && cargo fmt"))
   #:verbose? #t))

(define (check-formatting)
  "Fail when a file is not the way the formatter would write it."
  (pinned-shell
   (list "sh" "-c"
         (string-append
          "set -eu\n"
          (format #f "~a | xargs -0 sift check" formatted-file-find)
          "\ncd rust && cargo fmt --check"))
   #:verbose? #t))

(define (lint)
  "Fail when sift or clippy reports a warning about the tree."
  (pinned-shell
   (list "sh" "-c"
         (string-append
          "set -eu\n"
          (format #f "~a | xargs -0 sift lint --severity warning"
                  formatted-file-find)
          "\ncd rust && cargo clippy --offline --all-targets -- -D warnings"))
   #:verbose? #t))

(define (ci)
  "Ask what a pipeline asks: formatted, linted, tested and built."
  (check-formatting)
  (lint)
  (test)
  (host))

(define (version)
  "Print the version this checkout would be released as."
  (add-to-load-path "scheme")
  (format #t "~a ~a~%" project-name
          (module-ref (resolve-module '(navigisto version))
                      'navigisto-version)))

(define (release)
  "Tag the checkout with its version, after the tests pass."
  (test)
  (let* ((version (begin (add-to-load-path "scheme")
                    (module-ref (resolve-module '(navigisto version))
                                'navigisto-version)))
         (tag (format #f "v~a" version)))
    (run (list "git" "tag" "-a" tag "-m" (format #f "navigisto ~a" version)))
    (run (list "git" "push" "origin" tag))))
