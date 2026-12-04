;; navigisto -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The stable surface of the core.
;;
;; A user program -- a mode, a command, a key binding, a settings file -- imports
;; `(navigisto api)' and nothing else.  Every other module under `navigisto' is
;; internal: it carries an `internal' segment in its name, and it may be
;; renamed, split or dropped between two minor versions.  A mode that reached
;; into one would break on a checkout whose suite passed.  That promise is
;; invariant 10 ("One public API") and item 6 of the hackability contract ("No
;; private APIs"), and this module is what makes it testable: the spec asserts
;; that the export list is exactly the list below, so an accidental addition
;; fails the gate instead of widening the surface quietly.
;;
;; M0-01 is the walking skeleton's foundation, so the surface carries one thing:
;; the version of the checkout, as a procedure.  Buffers, windows, frames and
;; the command registry arrive with M0-07, and modes, hooks, config and the
;; prompt later still; they are named here to explain why this module is so
;; small, not to promise the shape they will take.
;;
;; Nothing in this module may ever be called from the frame or input path.
;; Drawing a frame, routing a keystroke and scrolling belong to the host and the
;; engine (invariant 2, "No Lisp in the frame loop"), and the portability rule
;; follows from the same discipline: the file names no OS, no absolute path and
;; no environment variable, so the same source runs on every tier.

(define-module (navigisto api)
  #:declarative? #t
  #:export (navigisto-version))

;; The version of the checkout, written once for the core.
;;
;; The host reads its version from `Cargo.toml', in the `[workspace.package]'
;; table.  The number is not derived at run time -- the core is read from source
;; and must answer without a Rust toolchain nearby -- so it is stated here and a
;; test compares the two.  A bump that moves one copy and not the other fails
;; the suite instead of shipping two answers to "what am I?".

(define %version
  "0.6.0")

(define (navigisto-version)
  "Return the version of this checkout as a string.

The result is a semantic version, @code{\"MAJOR.MINOR.PATCH\"}, such as
@code{\"0.6.0\"}.  It names the tree the running core was read from and it is
the string the host reports, so a user filing a report and a developer reading
the checkout are talking about one thing.

@example
(navigisto-version)
@result{} \"0.6.0\"
@end example"
  %version)
