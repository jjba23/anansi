;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;; The chores a person runs in a checkout: the tests, the formatter and
;; linter, the host, and the version.  Everything here is a shell command
;; in the environment manifest.scm describes, at the revision
;; channels.scm pins, because a task that meant the machine it was run on
;; would not be a task.

(define-module (maak)
  #:export (build host install render test fmt check-formatting lint ci
                  vendor check-vendor version release)
  #:declarative? #t
  #:use-module (maak maak)
  #:use-module (ice-9 format))

(define project-name 'navigisto)

;;; The files the formatter owns, as `find' spells them.  The Rust tree is
;;; formatted by rustfmt and the Scheme tree by sift, so this is the Scheme
;;; half: `target' and `.git' hold what nobody edits.
(define formatted-file-find
  "find . -maxdepth 6 \\( -name target -o -name reports -o -name dist -o -name .git \\) -prune -o -name \"*.scm\" -type f -print0")

(define (test)
  "Run the browser's Scheme and Rust tests.

The Scheme script is the one the four distribution recipes call, so a
red check here and a red check in the pipeline are the same check: it
removes the `.go' a bridge's reused clone may hold and gives the run its
own cache before the specs are run.  The host has tests of its own, and
a gate that only built it would let them rot."
  (time-machine-manifest-shell (list "./scripts/test.sh") #:verbose? #t)
  ;; The window is GTK, so the host's crates come from a registry: a run
  ;; with no network vendors them first and passes --offline to cargo
  ;; itself, which is a fact about the machine and not about the tree.
  (time-machine-manifest-shell
   (list "cargo" "test" "--manifest-path" "rust/Cargo.toml")
   #:verbose? #t))

(define (host)
  "Build the Rust host, which is the mechanism Guile cannot carry."
  (time-machine-manifest-shell
   (list "cargo" "build" "-p" "navigisto-host")
   #:verbose? #t))

(define (build)
  "Build the host and the executable a distribution packages."
  (host)
  (time-machine-manifest-shell
   (list "cargo" "run" "-p" "xtask" "--" "build")
   #:verbose? #t))

(define* (install #:key (prefix "/usr"))
  "Install the browser, its Scheme tree and its host under PREFIX."
  (time-machine-manifest-shell
   (list "cargo" "run" "-p" "xtask" "--"
         "install" "--prefix" prefix)
   #:verbose? #t)
  (time-machine-manifest-shell
   (list "./scripts/install.sh" "--prefix" prefix)
   #:verbose? #t))

(define* (render #:key (file "README.org"))
  "Print the page FILE is read as, which is the browser reading a file."
  (time-machine-manifest-shell
   (list "guile" "-L" "./scheme" "-c"
         "'((@ (navigisto main) main))'" "--render" file)
   #:verbose? #t))

(define (vendor)
  "Write the host's crates into one tarball, and fail when it is out of date.

The recipe for a distribution builds cargo offline against a directory of
crates, so the crates are a file in the tree: a chore that made them at build
time would be a chore no build environment could run."
  (time-machine-manifest-shell
   (list "./scripts/vendor.sh")
   #:verbose? #t))

(define (check-vendor)
  "Fail when the vendored crates are not the ones Cargo.lock names.

The recipe a distribution uses builds cargo offline against rust/vendor.tar.gz,
so a lock file and a tarball that disagree are a browser that builds here and
not there.  The check reads the lock and the tarball and nothing else, which
is what lets it run in the gate."
  (run (list "./scripts/vendor.sh" "--check")))

(define (fmt)
  "Format every Scheme file with sift and every Rust file with rustfmt."
  (time-machine-manifest-shell
   (list "sh" "-c"
         (format #f "'set -eu\n~a | xargs -0 sift format --write\ncd rust && cargo fmt'"
                 formatted-file-find))
   #:verbose? #t))

(define (check-formatting)
  "Fail when a file is not the way the formatter would write it."
  (time-machine-manifest-shell
   (list "./scripts/lint.sh" "check")
   #:verbose? #t))

(define (lint)
  "Fail when sift or clippy reports a warning about the tree."
  (time-machine-manifest-shell
   (list "./scripts/lint.sh" "lint")
   #:verbose? #t))

(define (ci)
  "Ask what a pipeline asks: formatted, linted, tested, vendored and built."
  (check-formatting)
  (check-vendor)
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
