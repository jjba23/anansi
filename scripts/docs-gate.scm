;; navigisto -- the docs gate
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Discovery, as a thing the gate can fail.
;;
;; README.org Section 4.9 asks for two promises with tests: item 4, *every
;; command is in `M-x` and a command without a docstring fails the docs gate*, and
;; item 10, *docstrings generate the manual and the API reference.*  A promise
;; nobody checks is a promise that holds until the first hurried commit, so this
;; program is what `maak docs` runs -- and `maak ci` runs `maak docs`, because a
;; gate a change can skip is not the gate.
;;
;;   guile scripts/docs-gate.scm
;;
;; It reads the *live* core, not the source text: it builds the same session `main'
;; builds (with a request and a close that raise, because describing a command
;; must not talk to a host), takes the registry out of it, and asks the two
;; questions the running image can answer.
;;
;; 1. *The commands.*  `command-documentation-findings' is the gate itself -- the
;;    same procedure a mode author can run over their own registry -- so this
;;    script only prints what it says and decides the exit status.  The rules are
;;    the ones `(navigisto command)' documents: a docstring that is one sentence
;;    on one line beginning with a capital letter and ending with a full stop, and
;;    an interactive spec for every command that takes arguments, because `M-x'
;;    cannot ask for an argument a command never asks for.
;;
;; 2. *The public surface.*  Every name `(navigisto api)' exports is a procedure a
;;    user calls, and every one of them has to say what it does: `(navigisto api)'
;;    is what a mode imports (invariant 10), so an undocumented export is a name a
;;    user meets in the manual with nothing under it.  The check is
;;    `procedure-documentation' over the module's own public interface, which is
;;    the same data `C-h f' reads -- there is no second copy of a docstring to
;;    drift from the first.
;;
;; What this program is *not*: it does not parse source text, generate the manual,
;; or judge whether a sentence is true.  Parsing deliberately absent: Section 4.4
;; says the running image is the documentation, and a gate that read the source
;; would be able to pass a tree that does not load.

(use-modules (ice-9 format)
             (srfi srfi-1)
             (navigisto command)
             (navigisto session))

;; The procedure a session is built with when nothing may be asked of a host: a
;; request or a close that is reached is a bug in this script, and saying so is
;; better than a session that quietly sent a message during a docs check.
(define (refuse-to-talk . arguments)
  (error "the docs gate asked the host something: ~s" arguments))

;; The session `main' builds, minus the host: the real registry, filled by the
;; real `make-session', so what is described here is what ships.
(define (core-session)
  (make-session #:request refuse-to-talk #:close refuse-to-talk))

;; Every export of MODULE whose documentation is absent, as
;; `(NAME SENTENCE)` pairs.
;;
;; A binding that is not a procedure is not reported: the public surface is
;; procedures and records, and a record is described by its constructor's and
;; accessors' docstrings, which are the names a user calls.
(define (undocumented-exports module)
  (let ((interface (module-public-interface module)))
    (define (undocumented name variable)
      (let ((value (variable-ref variable)))
        (and (procedure? value)
          (not (procedure-documentation value))
          (cons name "it is exported by (navigisto api) with no docstring"))))
    (filter (lambda (finding) finding)
            (module-map undocumented interface))))

;; One finding, in the shape a compiler writes: a name, then what is wrong.  The
;; name is the command or the export, which is what the person fixing it searches
;; for.
(define (report finding)
  (format (current-error-port) "~a: ~a~%"
          (car finding)
          (cdr finding)))

;; The command findings of the core's registry, as `(NAME SENTENCE)` pairs.
(define (command-findings)
  (command-documentation-findings (session-registry (core-session))))

;; Every documented command in the registry, counted for the success line: a gate
;; that says "fine" without saying what it read is a gate nobody can tell from one
;; that read nothing.
(define (commands)
  (command-registry-commands (session-registry (core-session))))

;; The exports of the stable surface, by the module the README calls invariant 10.
(define (api-module)
  (resolve-module '(navigisto api)))

(define %finding-summary
  (string-append
   "~%~a command finding(s) and ~a undocumented export(s)"
   " (README.org, Section 4.9, items 4 and 10)~%"))

(define %success-summary
  "the docs gate read ~a commands and ~a public exports and found nothing to report~%")

(define (main)
  (let* ((core (commands))
         (findings (command-findings))
         (undocumented (undocumented-exports (api-module))))
    (for-each report findings)
    (for-each report undocumented)
    (if (or (pair? findings) (pair? undocumented))
      (begin
        (format (current-error-port)
                %finding-summary
                (length findings)
                (length undocumented))
        1)
      (begin
        (format #t
                %success-summary
                (length core)
                (length (module-map (lambda (name variable) name)
                                    (module-public-interface (api-module)))))
        0))))

;; A script, not a module: run it, and let its exit status be the gate's answer.
(exit (main))
