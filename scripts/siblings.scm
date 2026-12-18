;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The sibling pin check, the sibling fetch and the upstream tests we depend on
;; (README.md, the roadmap, task M4-01; the sibling rules).
;;
;;   guile -L . -L core scripts/siblings.scm check
;;   guile -L . -L core scripts/siblings.scm fetch
;;   guile -L . -L core scripts/siblings.scm test
;;
;; `check' reads `siblings/pins.scm', asks each of `manifest.scm', `guix.scm' and
;; `flake.nix' whether it names the pinned tag, and -- when a checkout is there --
;; asks the checkout which commit and tag it is at.  `fetch' clones a missing
;; checkout at its pinned tag into the ignored directory.  `test' runs the
;; upstream suites for the modules we consume, which is the other half of M4-01's
;; *done when*.
;;
;; The task is skip-safe by design: a checkout without siblings prints one named
;; sentence for each missing checkout and still checks the pin files, so `maak
;; ci' on a fresh machine needs no network.  `maak siblings-fetch' is the task
;; that fills the directory, and then the same check compares real commits.

(use-modules (ice-9 format)
             (ice-9 popen)
             (ice-9 textual-ports)
             (srfi srfi-1)
             (srfi srfi-13)
             (siblings pins))

;; The tree's root: the directory that holds `siblings/' and `maak.scm'.  The
;; script is run from the root, but naming the root from the file makes the
;; script work from anywhere.
(define %root
  (let ((here (dirname (current-filename))))
    (canonicalize-path (string-append here "/.."))))

(define (path-of relative)
  (string-append %root "/" relative))

(define (file-text path)
  "Return PATH's contents, or #f when there is no readable file there."
  (catch #t
         (lambda ()
           (and (file-exists? path)
             (call-with-input-file path
                                   (lambda (port) (get-string-all port)))))
         (lambda arguments #f)))

(define (run-captured program . arguments)
  "Run PROGRAM with ARGUMENTS and return its standard output, or #f.

The exit status is part of the answer: a probe that ran and failed is `#f', and
the caller reports a checkout that cannot describe itself rather than a
mismatch."
  (let* ((port (apply open-pipe* OPEN_READ program arguments))
         (output (get-string-all port))
         (status (close-pipe port)))
    (and (zero? (status:exit-val status))
      (string-trim-right output))))

(define (git-in directory . arguments)
  (apply run-captured "git" "-C" directory arguments))

(define (checkout-directory pin-or-name)
  (let ((pin (if (string? pin-or-name)
               (sibling-pin pin-or-name)
               pin-or-name)))
    (path-of (string-append "siblings/checkouts/" (pin-name pin)))))

(define (checkout-commit pin-or-name)
  (let ((directory (checkout-directory pin-or-name)))
    (and (file-exists? directory)
      (let ((commit (git-in directory "rev-parse" "HEAD")))
        (and commit (string-downcase commit))))))

(define (checkout-tag pin-or-name)
  (let ((directory (checkout-directory pin-or-name)))
    (and (file-exists? directory)
      (git-in directory "describe" "--tags" "--exact-match" "HEAD"))))

(define (report findings skip-lines)
  "Print SKIP-LINES and FINDINGS; return 0 when there is no finding."
  (for-each (lambda (line) (format (current-error-port) "anansi: siblings: ~a~%" line))
            skip-lines)
  (if (null? findings)
    (begin
      (format (current-error-port) "anansi: siblings: the pins agree~%")
      0)
    (begin
      (for-each (lambda (line)
                  (format (current-error-port) "anansi: siblings: ~a~%" line))
                findings)
      (format (current-error-port)
              "anansi: siblings: ~a finding~a; fix the pin or the checkout~%"
              (length findings)
              (if (= (length findings) 1) "" "s"))
      1)))

(define (check)
  "Check the pin files and every checkout that is present.

A pin must be well formed, each of the three files that install the toolchain
must name its tag, and a checkout must be at the pinned commit and tag.  A
missing checkout is a named skip, not a failure: a fresh checkout has none and
`maak ci' still runs offline."
  (let* ((pins (sibling-pins))
         (commits (map (lambda (pin) (cons (pin-name pin) (checkout-commit pin))) pins))
         (absent (filter (lambda (entry) (not (cdr entry))) commits))
         (findings
          (append (pin-file-findings pins #:file-text file-text)
                  (mention-findings pins #:file-text file-text)
                  (pin-findings pins
                                #:commit-probe checkout-commit
                                #:tag-probe checkout-tag)))
         (skips (map (lambda (entry)
                       (format #f "no checkout for ~a at ~a; run `maak siblings-fetch`"
                               (car entry)
                               (pin-directory (sibling-pin (car entry)))))
                     absent)))
    (format (current-error-port)
            (string-append
             "anansi: siblings: ~a pin~a checked against the pin files; "
             "~a checkout~a to compare~%")
            (length pins)
            (if (= (length pins) 1) "" "s")
            (length absent)
            (if (= (length absent) 1) " is missing" "s are missing"))
    (report findings skips)))

;; The upstream suites we depend on, one runner per checkout.  A suite runs with
;; the checkout's own `src' on the load path and its own test runner, because
;; running it any other way would test a different tree.
(define (run-lenkesamler-tests pin)
  (let ((directory (checkout-directory pin)))
    (run-captured %guile "--fresh-auto-compile"
                  "-L" (string-append directory "/src")
                  "-L" directory
                  "-L" (string-append directory "/test")
                  "-c" (format #f
                               "(begin (chdir ~s) (setlocale LC_ALL \"C.UTF-8\") ~
                                (use-modules (veritas runner)) (run-tests))"
                               directory))))

(define (run-araneola-tests pin)
  (let ((directory (checkout-directory pin)))
    (run-captured %guile "-L" (string-append directory "/src")
                  "-L" directory
                  (string-append directory "/tests/run-tests.scm"))))

(define %runners
  (list (cons "lenkesamler" run-lenkesamler-tests)
        (cons "araneola" run-araneola-tests)))

;; The interpreter the upstream suites run with: the one `maak' chose (it exports
;; ANANSI_GUILE), or the first `guile' on PATH.  The suites need `(scriba)',
;; `(htmlprag)' and `(json)' as well as the standard library, and the interpreter
;; that has them is not always the first one installed.
(define %guile
  (or (getenv "ANANSI_GUILE") "guile"))

(define (test)
  "Run the upstream suites for the modules we consume.

`lenkesamler`'s Veritas suite covers the prelude, the Scheme renderer, both
importers and the checker; `araneola`'s suite covers the URL canonicaliser M4-04
merges visits by.  A checkout that is not there is a named skip, so the gate
still runs offline; a suite that fails is a pin that is not fit to consume, and
the task fails naming it."
  (let ((findings '())
        (skips '()))
    (for-each
     (lambda (pin)
       (let ((name (pin-name pin))
             (run (assoc-ref %runners (pin-name pin))))
         (when run
           (cond
             [(not (checkout-commit pin))
              (set! skips
                    (cons (format #f "no checkout for ~a; its upstream tests did not run" name)
                          skips))]
             [else
               (let ((output (run pin)))
                 (if output
                   (format (current-error-port)
                           "anansi: siblings: ~a's upstream tests pass~%" name)
                   (set! findings
                         (cons (format #f "~a's upstream tests failed in ~a"
                                       name
                                       (checkout-directory pin))
                               findings))))]))))
     (sibling-pins))
    (report (reverse findings) (reverse skips))))

(define (fetch)
  "Clone every pinned sibling into `siblings/checkouts/<name>' at its tag.

A checkout that is already there is left alone: fetching is a pin, not an
update, and `check' is what says whether the checkout is the pin.  The clone is
shallow and checked out at the pin's tag, so the directory is a release, not a
moving branch."
  (let ((findings '()))
    (for-each
     (lambda (pin)
       (let ((directory (checkout-directory pin))
             (url (pin-url pin))
             (tag (pin-tag pin)))
         (unless (file-exists? directory)
           (format (current-error-port)
                   "anansi: siblings: cloning ~a at ~a into ~a~%"
                   (pin-name pin) tag (pin-directory pin))
           (let ((status (system* "git" "clone" "--quiet" "--depth" "1"
                                  "--branch" tag url directory)))
             (unless (zero? (status:exit-val status))
               (set! findings
                     (cons (format #f "could not clone ~a at ~a" url tag)
                           findings)))))))
     (sibling-pins))
    (if (null? findings)
      (check)
      (report (reverse findings) '()))))

(define (main arguments)
  "Run the sibling task the first argument names.

The actions are @code{check} (the default), @code{fetch} and @code{test}.  An
unknown action is one sentence and a non-zero status, because a task that
silently did nothing is worse than one that refused."
  (let ((action (if (pair? (cdr arguments)) (cadr arguments) "check")))
    (cond
      [(string=? action "check") (check)]
      [(string=? action "fetch") (fetch)]
      [(string=? action "test") (test)]
      [else
        (format (current-error-port)
                "anansi: siblings: ~a is not an action; the actions are check, fetch and test~%"
                action)
        2])))

;; A script, not a module: run it, and let its exit status be the check's answer.
(exit (main (command-line)))
