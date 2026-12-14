;; anansi -- the small-web mode
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Most pages are built for a wide screen with a small text column in the middle.
;; The small-web mode makes the whole page read like the small web: one column, a
;; readable measure, a classic serif, and nothing that demands a wide viewport (M6-05).
;;
;; It compiles one content rule, a sheet the host injects into every document.  It is
;; deliberately not reader mode: it does not look for an article and it does not hide
;; navigation, so a page with no article still gets the measure and the type.  Reader
;; mode is the narrower choice, and the two can be enabled together because the reader
;; scopes its sheet to a root the small web does not touch.

(define-module (anansi modes small-web)
  #:declarative? #t
  #:use-module (anansi api)
  #:export (small-web-rules
            define-small-web-mode!))

;; One sheet.  The `!important' is what a user stylesheet is allowed to say; the
;; layout still comes from the page, only its measure and type are constrained.
(define %sheet
  (string-append
   "html { background: #fbf8f1 !important; }\n"
   "body { max-width: 44rem !important; margin: 2.5rem auto !important;"
   " padding: 0 1.25rem !important; color: #222 !important;"
   " font: 18px/1.65 \"Iowan Old Style\", Georgia, serif !important; }\n"
   "a { text-decoration: underline !important;"
   " text-underline-offset: .15em; }\n"
   "img, video { max-width: 100% !important; height: auto !important; }\n"
   "pre, code { white-space: pre-wrap !important;"
   " overflow-wrap: anywhere; }\n"
   "table { display: block; overflow-x: auto; }\n"))

(define (small-web-rules session buffer mode)
  "Return the small-web mode's content rules: one CSS sheet for a narrow serif column."
  (list (list (cons "kind" "css") (cons "text" %sheet))))

(define (small-web-toggle session)
  "Turn small-web mode on or off for the focused buffer."
  (if (memq 'small-web (buffer-modes (session-buffer session)))
    (disable-mode session 'small-web)
    (enable-mode session 'small-web)))

(define (define-small-web-mode! session)
  "Define small-web mode and its toggle command in @var{session}."
  (let ((keys (make-keymap 'small-web)))
    (define-key keys "C-c W" 'small-web-toggle)
    (define-command (session-registry session) 'small-web-toggle '()
      "Turn small-web mode on or off for the focused buffer."
      small-web-toggle
      #:interactive '())
    (define-mode (session-modes session) 'small-web
      "Give every page the small web's measure, type and quiet palette."
      #:keymap keys
      #:priority 20
      #:capabilities '()
      #:content small-web-rules)))
