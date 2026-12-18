;; anansi -- the policy bundle, printed
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; M3-06's readable half of `--dump-policy'.
;;
;; Compiled policy says the core compiles commands, modes, hooks, keymaps, prompt
;; sources, intercept rules, chrome rows and content scripts into one versioned
;; bundle, that the host executes the data, and that `anansi --dump-policy`
;; prints it.  This program prints the same value from a checkout:
;;
;;   guile scripts/policy-bundle.scm [CONFIG-FILE]
;;
;; CONFIG-FILE is the settings file the bundle is compiled with, so a person can
;; see what a file changes without starting a browser.  It is read with the same
;; reader `--check-config' uses; a file that cannot be read whole is reported on
;; standard error and the exit status is 1.
;;
;; The output is the JSON the bundle's alist becomes: the version first, then the
;; seven sections in compiled policy's order, with both stylesheets as text.  A human
;; who wants counts rather than every character runs `M-x describe-policy' in a
;; session instead, and the two read the same bundle.
;; `protocol/fixtures/policy.json' is this program's output for the default
;; session, and two suites read it: the core's compares it byte for byte (so the
;; table's defaults cannot drift) and the host's decodes it (so the core cannot
;; print a shape the host refuses).

(use-modules (ice-9 format)
             (json)
             (anansi config)
             (anansi policy)
             (anansi session))

;; A session with no host, compiled with FILE's rows when FILE is given.  The
;; request and close procedures are the ones a windowless caller uses: the
;; bundle is a value, so no view is created and nothing is asked.
;;
;; A named file with any finding exits 1 and prints the findings, like
;; `--check-config': a file path in, and a bundle of defaults out, would be a
;; wrong answer a script cannot tell from a right one.
(define (session-for file)
  (let* ((config (and file (load-config-file file)))
         (key-scheme (if config (config-value config 'key-scheme) 'emacs))
         (theme (if config (config-value config 'theme) 'system))
         (findings (if config (config-diagnostics-text config) "")))
    (unless (string=? findings "")
      (format (current-error-port) "~a" findings)
      (exit 1))
    (make-session #:request (lambda (method parameters)
                              (error "the policy bundle needs no host"))
                  #:close (lambda () #t)
                  #:config config
                  #:config-file file
                  #:key-scheme key-scheme
                  #:theme theme)))

;; The one argument this program takes, or #f when it has none.
(define (configuration-file arguments)
  (if (>= (length arguments) 2) (list-ref arguments 1) #f))

(define (main arguments)
  (let* ((file (configuration-file arguments))
         (session (session-for file)))
    (format #t "~a~%" (scm->json-string (policy->alist (session-policy session))))
    0))

;; A script, not a module: run it, and let its exit status be the answer.
(exit (main (command-line)))
