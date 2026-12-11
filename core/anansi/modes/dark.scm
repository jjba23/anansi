;; anansi -- the dark mode
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; A page that does not know about `prefers-color-scheme' is a bright page (M3-08).
;;
;; The mode compiles one content rule: a small stylesheet the host injects into
;; every document.  It is the second producer of the bundle's `content' section,
;; and it is deliberately a *value* -- text in a rule -- rather than a procedure the
;; engine calls, because a sheet on the content path is exactly the place Section
;; 7.3 does not allow Scheme.
;;
;; The sheet is small and uses the page's own vocabulary: `color-scheme' tells the
;; engine to render form controls and scrollbars dark, the two colours set the
;; canvas, and the `!important' is what a user stylesheet is allowed to say.  It
;; does not try to beautify a page: a mode that rewrote a site's design would be a
;; reader mode, and M6-05 is where that lives.
;;
;; The chrome has its own dark theme (the `theme' row and M3-06's faces); this mode
;; is about the page, and the two are independent on purpose.

(define-module (anansi modes dark)
  #:declarative? #t
  #:use-module (anansi api)
  #:export (dark-rules
            define-dark-mode!))

;; The sheet the dark mode injects.  One string and one rule: a mode with a
;; hundred strings would still be one rule, and the host applies it once per
;; document.
(define %sheet
  (string-append
   "html { color-scheme: dark !important;"
   " background-color: #101010 !important; }\n"
   "body { color: #e0e0e0 !important; }\n"
   "a { color: #8ab4f8 !important; }\n"
   "img, video { filter: brightness(.85); }\n"))

;; The content rules the mode compiles.  A sheet needs no `when', because a sheet
;; is applied whenever the document has one.
(define (dark-rules session buffer mode)
  (list (list (cons "kind" "css") (cons "text" %sheet))))

(define (dark-toggle session)
  "Turn the dark mode on or off for the focused buffer."
  (if (memq 'dark (buffer-modes (session-buffer session)))
    (disable-mode session 'dark)
    (enable-mode session 'dark)))

(define (define-dark-mode! session)
  "Define the dark mode and its toggle command in @var{session}."
  (let ((keys (make-keymap 'dark)))
    (define-key keys "C-c D" 'dark-toggle)
    (define-command (session-registry session) 'dark-toggle '()
                    "Turn the dark mode on or off for the focused buffer."
                    dark-toggle
                    #:interactive '())
    (define-mode (session-modes session) 'dark
                 "Render pages with a dark colour scheme, whatever the site asked for."
                 #:keymap keys
                 #:priority 10
                 #:capabilities '(network)
                 #:content dark-rules)))
