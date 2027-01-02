;; anansi -- the no-motion mode
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; A page that stops moving (the Stop Animations and reduce-motion extensions'
;; job).
;;
;; One sheet turns off every animation and transition and restores instant
;; scrolling.  It is the page's visual motion that goes, not the page's content:
;; a carousel shows its first slide, a spinner stops, and a smooth scroll jumps
;; where it was asked to.  Sites that honour `prefers-reduced-motion' already
;; do this; the mode is for the ones that do not.

(define-module (anansi modes no-motion)
  #:declarative? #t
  #:use-module (anansi api)
  #:export (no-motion-rules
            define-no-motion-mode!))

;; One sheet.  The pseudo-elements are named because a spinner is as often
;; `::before' or `::after' as it is an element.
(define %sheet
  (string-append
   "*, *::before, *::after { animation: none !important;"
   " transition: none !important; }\n"
   "html, body { scroll-behavior: auto !important; }\n"))

(define (no-motion-rules session buffer mode)
  "Return the no-motion mode's content rules: one CSS sheet that stops motion."
  (list (list (cons "kind" "css") (cons "text" %sheet))))

(define (no-motion-toggle session)
  "Turn the no-motion mode on or off for the focused buffer."
  (if (memq 'no-motion (buffer-modes (session-buffer session)))
    (disable-mode session 'no-motion)
    (enable-mode session 'no-motion)))

(define (define-no-motion-mode! session)
  "Define the no-motion mode and its toggle command in @var{session}."
  (let ((keys (make-keymap 'no-motion)))
    (define-key keys "C-c M" 'no-motion-toggle)
    (define-command (session-registry session) 'no-motion-toggle '()
      "Turn the no-motion mode on or off for the focused buffer."
      no-motion-toggle
      #:interactive '())
    (define-mode (session-modes session) 'no-motion
      "Stop page animations, transitions and smooth scrolling."
      #:keymap keys
      #:priority 15
      #:capabilities '()
      #:content no-motion-rules)))
