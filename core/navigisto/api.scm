;; navigisto -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The stable surface of the core.
;;
;; A user program -- a mode, a command, a key binding, a settings file -- imports
;; `(navigisto api)' and nothing else.  Every other module under `navigisto' is
;; internal: it may be renamed, split or dropped between two minor versions, and
;; a mode that reached into one would break on a checkout whose suite passed.
;; That promise is invariant 10 ("One public API") and item 6 of the hackability
;; contract ("No private APIs"), and this module is what makes it testable: the
;; spec asserts that the export list is exactly the list below, so an accidental
;; addition fails the gate instead of widening the surface quietly.
;;
;; The surface grows one task at a time, and each growth is named here:
;;
;;   M0-01  the version of the checkout, as a procedure;
;;   M0-07  the buffer and window records (constructors and accessors), the
;;          command registry (`define-command', the lookup by name and the
;;          enumeration `M-x' will read), and the session with its two commands,
;;          `open-url' and `quit-session'.  This is what a user needs to open a
;;          URL from Scheme and to quit: buffers and windows describe what is
;;          being shown, commands are how everything user-visible is reached
;;          (Section 4.9), and the session is the state those commands act on.
;;
;; M0-07 stops there on purpose.  There are no faces, no modes, no hooks, no
;; prompt, no keymaps, no frames, no tabs and no visit tree yet, because each is
;; a later task (M1-01 to M1-08, M2-01, M3-xx) and a surface that guessed at them
;; would promise a shape before the task that owns it had chosen one.
;;
;; Two deliberate omissions.  There are no buffer or window setters in the
;; surface: the core owns browser state and writes it (invariant 4, "one writer
;; per state"), so a user reads a buffer or a window through these accessors and
;; changes what the browser does by running a command -- or by defining one, which
;; `define-command' is for.  And the quit command's procedure is called
;; `quit-session' rather than `quit', because `(guile)' already binds `quit`: a
;; module exporting a binding of that name makes every importer shadow the
;; interpreter's own exit path, and a browser's public API must not break the
;; Scheme that loads it.  The *command* is still named `quit` -- that is what
;; `M-x' lists, and that is the name to dispatch on.
;;
;; Nothing in this module may ever be called from the frame or input path.
;; Drawing a frame, routing a keystroke and scrolling belong to the host and the
;; engine (invariant 2, "No Lisp in the frame loop"), and the portability rule
;; follows from the same discipline: the file names no OS, no absolute path and
;; no environment variable, so the same source runs on every tier.

(define-module (navigisto api)
  #:declarative? #t
  #:use-module (navigisto buffer)
  #:use-module (navigisto window)
  #:use-module (navigisto command)
  #:use-module (navigisto session)
  #:export (navigisto-version)
  ;; The records, in the order the module commentary names them: what is being
  ;; shown, how it is reached, and the state the reaching acts on.  A re-export
  ;; rather than a wrapper, so that a docstring has exactly one home and cannot
  ;; drift from the definition it describes.
  #:re-export (make-buffer
               buffer?
               buffer-id
               buffer-url
               buffer-title
               buffer-load-state
               buffer-engine
               buffer-view
               buffer-variables
               buffer-visit-cursor
               make-window
               window?
               window-buffer
               window-focus?
               window-scroll
               define-command
               command?
               command-name
               command-arguments
               command-documentation
               command-registry?
               command-registry-ref
               command-registry-commands
               make-session
               session?
               session-buffer
               session-window
               session-command
               session-dispatch
               open-url
               quit-session))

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
