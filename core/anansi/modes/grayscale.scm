;; anansi -- the grayscale mode
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; A page in ink rather than colour (the Grayscale the Web extension's job).
;;
;; One CSS sheet, applied to the root, drains the colour and leaves the layout,
;; the text and the contrast exactly where the page put them.  The mode is the
;; smallest useful extension: a single rule in the policy bundle, no script, no
;; hook, and no capability a person has to grant.

(define-module (anansi modes grayscale)
  #:declarative? #t
  #:use-module (anansi api)
  #:export (grayscale-rules
            define-grayscale-mode!))

;; One sheet.  The filter sits on the root so a fixed header, an overlay and the
;; page body are drained together instead of one element at a time.
(define %sheet
  "html { filter: grayscale(100%) !important; }\n")

(define (grayscale-rules session buffer mode)
  "Return the grayscale mode's content rules: one CSS sheet that drains colour."
  (list (list (cons "kind" "css") (cons "text" %sheet))))

(define (grayscale-toggle session)
  "Turn the grayscale mode on or off for the focused buffer."
  (if (memq 'grayscale (buffer-modes (session-buffer session)))
    (disable-mode session 'grayscale)
    (enable-mode session 'grayscale)))

(define (define-grayscale-mode! session)
  "Define the grayscale mode and its toggle command in @var{session}."
  (let ((keys (make-keymap 'grayscale)))
    (define-key keys "C-c G" 'grayscale-toggle)
    (define-command (session-registry session) 'grayscale-toggle '()
      "Turn the grayscale mode on or off for the focused buffer."
      grayscale-toggle
      #:interactive '())
    (define-mode (session-modes session) 'grayscale
      "Render every page in grayscale, keeping its own layout and text."
      #:keymap keys
      #:priority 12
      #:capabilities '()
      #:content grayscale-rules)))
