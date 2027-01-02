;; anansi -- the no-webgl mode
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; A page that cannot open a WebGL context (the Disable WebGL extension's job,
;; and the `no-webgl' mode Nyxt 5 dropped).
;;
;; One content script replaces `HTMLCanvasElement.prototype.getContext' and
;; `OffscreenCanvas.prototype.getContext' with a wrapper that answers `null' for
;; the three WebGL context names and delegates everything else to the original.
;; WebGL is a fingerprinting and GPU surface a person may not want a page to
;; have, and this is the narrowest way to take it away without touching the
;; `<canvas>' the page already draws in 2D.
;;
;; The host injects a content script when the document has finished, so a page
;; that created a context before that moment keeps it; the script's
;; `data-anansi-no-webgl' attribute says whether it ran.

(define-module (anansi modes no-webgl)
  #:declarative? #t
  #:use-module (anansi api)
  #:export (no-webgl-rules
            define-no-webgl-mode!))

;; The script.  The flag on the replacement makes the rule idempotent: two
;; policy passes install one wrapper, not a chain of them.
(define %script
  (string-append
   "(function(){"
   "if(!window.HTMLCanvasElement"
   "||!HTMLCanvasElement.prototype.getContext){return 'unsupported';}"
   "var original=HTMLCanvasElement.prototype.getContext;"
   "if(original.__anansiNoWebgl){return 'already';}"
   "var blocked=['webgl','webgl2','experimental-webgl'];"
   "function refuse(type){"
   "if(blocked.indexOf(String(type).toLowerCase())>=0){return null;}"
   "return original.apply(this,arguments);"
   "}"
   "refuse.__anansiNoWebgl=true;"
   "HTMLCanvasElement.prototype.getContext=refuse;"
   "if(window.OffscreenCanvas&&OffscreenCanvas.prototype.getContext){"
   "var offscreen=OffscreenCanvas.prototype.getContext;"
   "if(!offscreen.__anansiNoWebgl){"
   "var refuseOffscreen=function(type){"
   "if(blocked.indexOf(String(type).toLowerCase())>=0){return null;}"
   "return offscreen.apply(this,arguments);"
   "};"
   "refuseOffscreen.__anansiNoWebgl=true;"
   "OffscreenCanvas.prototype.getContext=refuseOffscreen;"
   "}"
   "}"
   "document.documentElement.setAttribute('data-anansi-no-webgl','disabled');"
   "return 'disabled';"
   "})()"))

(define (no-webgl-rules session buffer mode)
  "Return the no-webgl mode's content rules: one script that refuses WebGL contexts."
  (list (list (cons "kind" "script") (cons "text" %script))))

(define (no-webgl-toggle session)
  "Turn the no-webgl mode on or off for the focused buffer."
  (if (memq 'no-webgl (buffer-modes (session-buffer session)))
    (disable-mode session 'no-webgl)
    (enable-mode session 'no-webgl)))

(define (define-no-webgl-mode! session)
  "Define the no-webgl mode and its toggle command in @var{session}."
  (let ((keys (make-keymap 'no-webgl)))
    (define-key keys "C-c V" 'no-webgl-toggle)
    (define-command (session-registry session) 'no-webgl-toggle '()
      "Turn the no-webgl mode on or off for the focused buffer."
      no-webgl-toggle
      #:interactive '())
    (define-mode (session-modes session) 'no-webgl
      "Make canvas and offscreen canvas refuse WebGL context requests."
      #:keymap keys
      #:priority 33
      #:capabilities '()
      #:content no-webgl-rules)))
