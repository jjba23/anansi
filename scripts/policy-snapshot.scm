;; anansi -- the compiled keymap snapshot, printed
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The core's half of M1-03, made visible.
;;
;; README.md the key routing says the core owns keymaps and pushes a *compiled
;; snapshot* on every change, and compiled policy says the host executes that snapshot
;; per key and never evaluates Scheme.  This program prints the snapshot for one
;; key scheme as the JSON the host decodes:
;;
;;   guile scripts/policy-snapshot.scm [SCHEME] [MODE]
;;
;; SCHEME is `emacs` (the default) or `cua`; MODE is the engine mode the bindings
;; apply in -- `normal` (the default), `insert` or `passthrough` -- because the
;; same map answers differently depending on which mode the page is in (the key
;; routing's table in `docs/host.md`).
;;
;; It has two readers, and that is why it is a program and not a test fixture
;; alone.  A human runs it to see what the browser will actually do with a key
;; (`--dump-policy` of compiled policy will print this once the bundle has its other
;; sections).  And the gate compares its output for the emacs scheme, byte for
;; byte, with `protocol/fixtures/keys-emacs.json` -- the file the host crate
;; `anansi-input` decodes in its own tests.  So the two halves of the keymap
;; cannot drift: the core's text is the fixture, and the fixture is what the host
;; is proved against.
;;
;; The exit status is 0 on success and 1 for a scheme or mode nobody defines, with
;; the reason on standard error, so `maak` needs to read nothing but the status.

(use-modules (ice-9 format)
             (json)
             (anansi keys))

;; Everything the program prints, as one JSON string: the snapshot the host
;; decodes, keyed in the order the key routing lists its fields.
(define (snapshot-json scheme mode)
  (scm->json-string (keymap-snapshot (key-scheme scheme) #:mode mode)))

;; The scheme and the mode the command line asks for, defaulting to the emacs
;; scheme in normal mode -- what a session that has not been told otherwise uses.
(define (argument arguments index default parse)
  (if (>= (length arguments) (+ index 1))
    (parse (list-ref arguments index))
    default))

(define (symbol-argument text)
  (string->symbol text))

(define (main arguments)
  (catch 'key-error
         (lambda ()
           (let ((scheme (argument arguments 1 'emacs symbol-argument))
                 (mode (argument arguments 2 'normal symbol-argument)))
             (format #t "~a~%" (snapshot-json scheme mode))
             0))
         (lambda (key procedure message values data)
           (format (current-error-port) "~a: ~a~%"
                   procedure
                   (apply format #f message values))
           1)))

;; A script, not a module: run it, and let its exit status be the answer.
(exit (main (command-line)))
