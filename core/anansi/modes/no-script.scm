;; anansi -- the no-script mode
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; A page fetched without its external scripts (the NoScript extension's core
;; behaviour, and the `no-script' mode Nyxt 5 dropped).
;;
;; The policy contract matches an external script request by its resource type,
;; so one block rule over `script' is the whole mode: a `<script src=...>' the
;; page names never leaves the browser, whoever asked for it.  The page's own
;; inline scripts still run, because they are bytes the document already carries
;; and no request exists to refuse; the docstring says so instead of promising a
;; guarantee the contract cannot make.
;;
;; The mode declares `network' -- it is a statement about what may be fetched --
;; and no content rule: a page whose content scripts we injected ourselves is
;; not the page's script.

(define-module (anansi modes no-script)
  #:declarative? #t
  #:use-module (anansi api)
  #:export (no-script-rules
            define-no-script-mode!))

;; One block rule over the closed resource-type vocabulary: every external
;; script request.
(define (no-script-rules session buffer mode)
  "Return the no-script mode's intercept rules: one @code{block} rule for scripts."
  (list (list (cons "action" "block")
              (cons "pattern" "*")
              (cons "types" (vector "script")))))

(define (no-script-toggle session)
  "Turn the no-script mode on or off for the focused buffer."
  (if (memq 'no-script (buffer-modes (session-buffer session)))
    (disable-mode session 'no-script)
    (enable-mode session 'no-script)))

(define (define-no-script-mode! session)
  "Define the no-script mode and its toggle command in @var{session}."
  (let ((keys (make-keymap 'no-script)))
    (define-key keys "C-c S" 'no-script-toggle)
    (define-command (session-registry session) 'no-script-toggle '()
      "Turn the no-script mode on or off for the focused buffer."
      no-script-toggle
      #:interactive '())
    (define-mode (session-modes session) 'no-script
      "Refuse external script requests; a page's own inline scripts still run."
      #:keymap keys
      #:priority 32
      #:capabilities '(network)
      #:intercept no-script-rules)))
