;; anansi -- the docs gate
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
;;    the ones `(anansi command)' documents: a docstring that is one sentence
;;    on one line beginning with a capital letter and ending with a full stop, and
;;    an interactive spec for every command that takes arguments, because `M-x'
;;    cannot ask for an argument a command never asks for.
;;
;; 2. *The public surface.*  Every name `(anansi api)' exports is a procedure a
;;    user calls, and every one of them has to say what it does: `(anansi api)'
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
             (ice-9 regex)
             (ice-9 textual-ports)
             (srfi srfi-1)
             (srfi srfi-13)
             (anansi command)
             (anansi session))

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
          (cons name "it is exported by (anansi api) with no docstring"))))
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
  (resolve-module '(anansi api)))

;; ====== Item 10's other half: the reference is generated, and it is checked ======

;; `docs/api.org` is the API reference README.org Section 4.9 item 10 names: the
;; docstrings, from the live module, as a file a reader can open beside the
;; manual.  It is generated rather than written, so it cannot drift from the
;; docstrings -- and the gate compares the file with what the generator produces
;; now, so a name or a docstring that changed without `maak api-docs` is a red
;; docs step.  The same rule as `maak fmt': the gate refuses, the task writes.
(define %api-reference-file
  "docs/api.org")

(define %manual-file
  "docs/manual.org")

(define (read-text path)
  "Return PATH's whole text, or #f when it is not there."
  (and (file-exists? path)
    (call-with-input-file path get-string-all)))

;; Turn a Guile docstring's texinfo markup into the small Org vocabulary the
;; manual uses.  It is a presentation conversion, not a parse: @code{x} and
;; @var{x} become =x=, @result{} becomes =>, and an @example block becomes an Org
;; example block, so the reference reads like the rest of the docs.
(define (docstring->org text)
  (let* ((marked (regexp-substitute/global
                  #f "@(code|var)\\{([^}]*)\\}" text 'pre "=" 2 "=" 'post))
         (rendered (regexp-substitute/global
                    #f "@result\\{\\}" marked 'pre "=>" 'post)))
    (string-join
     (map (lambda (line)
            (let ((trimmed (string-trim line)))
              (cond
                [(string=? trimmed "@example") "#+begin_example"]
                [(string=? trimmed "@end example") "#+end_example"]
                [else line])))
          (string-split rendered #\newline))
     "\n")))

;; One export as the reference prints it: its name and the documentation the
;; live binding carries, or #f.  Record accessors re-exported as syntax have
;; their docstring on the transformer, which is where `dokgen check' looks too.
(define (export-documentation name variable)
  (let ((value (variable-ref variable)))
    (cond
      [(procedure? value) (procedure-documentation value)]
      [(macro? value) (procedure-documentation (macro-transformer value))]
      [else #f])))

(define (documented-exports module)
  "Return `(NAME . DOCUMENTATION-OR-#F)' for every export of MODULE, sorted."
  (let ((interface (module-public-interface module)))
    (sort (module-map (lambda (name variable)
                        (cons name (export-documentation name variable)))
                      interface)
          (lambda (left right)
            (string<? (symbol->string (car left))
                      (symbol->string (car right)))))))

(define %api-header
  (string-append
   "#+title: anansi -- API reference\n"
   "#+author: generated by scripts/docs-gate.scm from the live (anansi api)\n"
   "#+options: toc:nil num:nil\n"
   "\n"
   "This is the public Scheme surface, generated from the running `(anansi api)`\n"
   "module: every name it exports and the docstring the live image holds for it\n"
   "(README.org, Section 4.9, item 10).  Do not edit it by hand: `maak api-docs`\n"
   "rewrites it, and `maak docs` fails when the file and the live module disagree.\n"
   "\n"))

(define (api-reference-text)
  "Return the text of `docs/api.org' as the live module would be documented now."
  (let* ((exports (documented-exports (api-module)))
         (documented (filter cdr exports))
         (undocumented (filter (lambda (entry) (not (cdr entry))) exports)))
    (string-append
     %api-header
     (string-join
      (map (lambda (entry)
             (string-append "** =" (symbol->string (car entry)) "=\n\n"
                            (string-trim-both (docstring->org (cdr entry)))
                            "\n"))
           documented)
      "\n")
     (if (null? undocumented)
       ""
       (string-append
        "* Names without a docstring\n\n"
        "These names are exported and carry no docstring (record predicates,\n"
        "accessors and a few macros the docs gate's rules do not require one\n"
        "from).  They are listed so the reference is complete and the gap is\n"
        "visible: `dokgen check' reports the same names.\n\n"
        (string-join
         (map (lambda (entry) (string-append "- =" (symbol->string (car entry)) "="))
              undocumented)
         "\n")
        "\n")))))

(define (api-reference-finding)
  "Return a finding when `docs/api.org' is not what the module documents now."
  (let ((on-disk (read-text %api-reference-file)))
    (cond
      [(not on-disk)
       (list (cons %api-reference-file
                   "the API reference is missing; run `maak api-docs`"))]
      [(not (string=? on-disk (api-reference-text)))
       (list (cons %api-reference-file
                   "the API reference is stale; run `maak api-docs`"))]
      [else '()])))

;; ====== Every command is in the manual ======

;; README.org Section 4.9 item 4 promises that every command is in `M-x' *and*
;; in the manual; the docs gate already checks the first, and this is the
;; second: each command's name appears somewhere in `docs/manual.org'.  It is a
;; name-presence check, not a parse of the prose: a command the manual never
;; spells is a command a reader cannot find.
(define (manual-coverage-findings registry)
  (let ((manual (read-text %manual-file)))
    (if manual
      (filter-map
       (lambda (command)
         (let ((name (symbol->string (command-name command))))
           (and (not (string-contains manual name))
             (cons name "the command is not named anywhere in docs/manual.org"))))
       (command-registry-commands registry))
      (list (cons %manual-file
                  "the manual is missing, so command coverage cannot be checked")))))

(define (write-api-reference!)
  "Write `docs/api.org' from the live module and report where it went."
  (let ((path %api-reference-file))
    (call-with-output-file path
                           (lambda (port)
                             (display (api-reference-text) port)))
    (format #t "docs-gate: wrote ~a from the live (anansi api)~%" path)))

(define %finding-summary
  (string-append
   "~%~a command finding(s), ~a undocumented export(s), ~a manual gap(s)"
   " and ~a reference finding(s) (README.org, Section 4.9, items 4 and 10)~%"))

(define %success-summary
  (string-append
   "the docs gate read ~a commands and ~a public exports and found nothing to report~%"
   "it checked every command is named in ~a and that ~a is the reference the live "
   "module generates~%"))

(define (main arguments)
  (cond
    ;; The one writing half: `maak api-docs` rewrites the generated reference.
    ;; The gate itself never writes (the same rule as `maak fmt').
    [(and (pair? arguments) (member "--write-api" arguments))
     (write-api-reference!)
     0]
    [else
      (let* ((registry (session-registry (core-session)))
             (core (command-registry-commands registry))
             (findings (command-findings))
             (undocumented (undocumented-exports (api-module)))
             (manual-gaps (manual-coverage-findings registry))
             (stale (api-reference-finding)))
        (for-each report findings)
        (for-each report undocumented)
        (for-each report manual-gaps)
        (for-each report stale)
        (if (or (pair? findings) (pair? undocumented)
              (pair? manual-gaps) (pair? stale))
          (begin
            (format (current-error-port)
                    %finding-summary
                    (length findings)
                    (length undocumented)
                    (length manual-gaps)
                    (length stale))
            1)
          (begin
            (format #t
                    %success-summary
                    (length core)
                    (length (module-map (lambda (name variable) name)
                                        (module-public-interface (api-module))))
                    %manual-file
                    %api-reference-file)
            0)))]))

;; A script, not a module: run it, and let its exit status be the gate's answer.
(exit (main (cdr (command-line))))
