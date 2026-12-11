;; anansi -- the zoom mode
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Three keys that change a page's size, in steps (M3-08).
;;
;; The core's `zoom' command takes a factor and sets it on the focused page; the
;; mode is the grammar around it: step up, step down, and back to the page's own
;; size.  It is the mode with no policy bundle section at all -- no intercept rule,
;; no content script, no declared event -- which makes it the counter-example the
;; others are not: a mode that needs nothing from the host is still a mode, and the
;; bundle's `intercept' and `content' sections stay empty for it.
;;
;; The factor lives in the buffer's variables, where the core keeps it, and the
;; mode reads it with `buffer-variable' rather than by remembering a number of its
;; own: two ways to know a page's zoom would disagree the moment a command set one.
;;
;; The step is geometric, because that is how a zoom feels: ten percent of the
;; current size, not ten percent of the original.  The bounds are the core's
;; (`zoom' refuses a factor outside 0.25 to 5.0), and the mode clamps to them so a
;; key held down stops at the limit instead of raising.

(define-module (anansi modes zoom)
  #:declarative? #t
  #:use-module (anansi api)
  #:export (zoom-step
            zoom-in
            zoom-out
            zoom-reset
            define-zoom-mode!))

;; One press of the mode's keys.
(define %step 1.1)

;; The core's bounds, restated here as the mode's clamp.  A mode that let `zoom'
;; refuse would turn a held key into an echo-area error; the numbers are the
;; command's own policy, so a browser that moved the bounds would also want this
;; line moved, and the docstring says so.
(define %minimum 0.25)
(define %maximum 5.0)

(define (zoom-step)
  "Return the factor one press of the zoom mode's keys multiplies by."
  %step)

;; The focused page's current factor, as the buffer's `zoom' variable holds it.
(define (current-zoom session)
  (let ((value (buffer-variable (session-buffer session) 'zoom 1.0)))
    (if (and (real? value) (>= value %minimum)) value 1.0)))

(define (zoom-in session)
  "Enlarge the focused page one step, up to the core's maximum."
  (zoom session (min %maximum (* (current-zoom session) %step))))

(define (zoom-out session)
  "Shrink the focused page one step, down to the core's minimum."
  (zoom session (max %minimum (/ (current-zoom session) %step))))

(define (zoom-reset session)
  "Show the focused page at its own size."
  (zoom session 1.0))

(define (define-zoom-mode! session)
  "Define the zoom mode and its three commands in @var{session}."
  (let ((keys (make-keymap 'zoom)))
    (define-key keys "C-c +" 'zoom-in)
    (define-key keys "C-c -" 'zoom-out)
    (define-key keys "C-c 0" 'zoom-reset)
    (define-command (session-registry session) 'zoom-in '()
                    "Enlarge the focused page one step."
                    zoom-in
                    #:interactive '())
    (define-command (session-registry session) 'zoom-out '()
                    "Shrink the focused page one step."
                    zoom-out
                    #:interactive '())
    (define-command (session-registry session) 'zoom-reset '()
                    "Show the focused page at its own size."
                    zoom-reset
                    #:interactive '())
    (define-mode (session-modes session) 'zoom
                 "Bind three keys that enlarge, shrink and reset a page's zoom."
                 #:keymap keys
                 #:priority 0)))
