;; anansi -- the high-contrast mode
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; A page made easier to read for a person who needs stronger contrast and a
;; visible keyboard focus (the High Contrast extension's job).
;;
;; One sheet: a mild contrast boost on the root, underlined links even where a
;; site removed the underline, and a solid focus ring the page cannot style
;; away.  It does not repaint the page's palette, so it composes with the dark
;; mode; the two change different things.

(define-module (anansi modes high-contrast)
  #:declarative? #t
  #:use-module (anansi api)
  #:export (high-contrast-rules
            define-high-contrast-mode!))

;; One sheet.  `:focus-visible' is the selector that draws the ring for keyboard
;; navigation without putting it on every mouse click.
(define %sheet
  (string-append
   "html { filter: contrast(115%) saturate(110%) !important; }\n"
   "a, a:visited { text-decoration: underline !important; }\n"
   ":focus-visible { outline: 3px solid #ffbf47 !important;"
   " outline-offset: 2px !important; }\n"))

(define (high-contrast-rules session buffer mode)
  "Return the high-contrast mode's content rules: one CSS sheet."
  (list (list (cons "kind" "css") (cons "text" %sheet))))

(define (high-contrast-toggle session)
  "Turn the high-contrast mode on or off for the focused buffer."
  (if (memq 'high-contrast (buffer-modes (session-buffer session)))
    (disable-mode session 'high-contrast)
    (enable-mode session 'high-contrast)))

(define (define-high-contrast-mode! session)
  "Define the high-contrast mode and its toggle command in @var{session}."
  (let ((keys (make-keymap 'high-contrast)))
    (define-key keys "C-c C" 'high-contrast-toggle)
    (define-command (session-registry session) 'high-contrast-toggle '()
      "Turn the high-contrast mode on or off for the focused buffer."
      high-contrast-toggle
      #:interactive '())
    (define-mode (session-modes session) 'high-contrast
      "Boost contrast, underline links and draw a visible keyboard focus ring."
      #:keymap keys
      #:priority 14
      #:capabilities '()
      #:content high-contrast-rules)))
