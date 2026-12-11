;; anansi -- the user CSS mode
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; A stylesheet of the person's own, applied to every page (M3-08).
;;
;; The mode compiles one content rule from the configuration's `user-css' row: the
;; *path* of the sheet, not its text.  That is deliberate.  The core is a Scheme
;; process that holds browser state; reading a user's stylesheet would put file I/O
;; on the path that compiles a policy, and the file belongs to the person, who may
;; edit it between two navigations.  The host reads it when it injects it, which is
;; the side that already reads files and holds page state.
;;
;; An empty row is no sheet rather than an empty rule: a rule with no text would be
;; a request to inject nothing, and a mode with no configuration should compile to
;; no rule at all, so an unconfigured browser's bundle says `content: no scripts'
;; instead of counting a mode that does nothing.
;;
;; This is the mode M6-05's reader mode is written in the shape of: a sheet or a
;; script, declared as data, applied by the host, with no core change anywhere.

(define-module (anansi modes user-css)
  #:declarative? #t
  #:use-module (srfi srfi-13)
  #:use-module (anansi api)
  #:export (user-css-rules
            define-user-css-mode!))

;; The content rules the mode compiles: one `css' rule naming the file the
;; configuration points at, or none when the row is silent.
(define (user-css-rules session buffer mode)
  (let ((path (config-value (session-config session) 'user-css)))
    (if (and (string? path) (not (string-null? path)))
      (list (list (cons "kind" "css") (cons "url" path)))
      '())))

(define (user-css-toggle session)
  "Turn the user CSS mode on or off for the focused buffer."
  (if (memq 'user-css (buffer-modes (session-buffer session)))
    (disable-mode session 'user-css)
    (enable-mode session 'user-css)))

(define (define-user-css-mode! session)
  "Define the user CSS mode and its toggle command in @var{session}."
  (let ((keys (make-keymap 'user-css)))
    (define-key keys "C-c U" 'user-css-toggle)
    (define-command (session-registry session) 'user-css-toggle '()
                    "Turn the user CSS mode on or off for the focused buffer."
                    user-css-toggle
                    #:interactive '())
    (define-mode (session-modes session) 'user-css
                 "Inject the stylesheet the user-css row names into every page."
                 #:keymap keys
                 #:priority 5
                 #:capabilities '(filesystem)
                 #:content user-css-rules)))
