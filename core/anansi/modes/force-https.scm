;; anansi -- the force-HTTPS mode
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; An address a person typed as `http://' goes out as `https://' (M3-08).
;;
;; Two mechanisms, because one of them cannot see everything:
;;
;;   - the *intercept rule* (`upgrade', every pattern) is the host's: it rewrites
;;     the request before it leaves, which is the only place that sees a subresource.
;;     It is the bundle's `intercept' section, so the request path stays in the
;;     host and the core is never woken by a `http://' image;
;;   - the *hook* is the core's: an engine reports the URL a page ended on, and a
;;     page that ended on `http://' -- because the site redirected, or because the
;;     engine's own handler answered first -- is navigated once to its `https://'
;;     form.  Without it the mode would be a promise about requests and a silence
;;     about addresses, and the mode line would still say `http://'.
;;
;; *The loop guard.*  A site that redirects `https://' back to `http://' would
;; bounce forever, so the mode remembers, per buffer, the `http://' URL it last
;; upgraded.  Seeing that same URL again is the site's answer, not a new
;; navigation, and the mode stays quiet.  The guard is one buffer variable, which is
;; where a mode is supposed to keep per-buffer state (the object model).
;;
;; Nothing here names an OS or reads a file: it is a rule and a reaction.

(define-module (anansi modes force-https)
  #:declarative? #t
  #:use-module (srfi srfi-13)
  #:use-module (anansi api)
  #:export (upgraded-url
            force-https-rules
            upgrade-visit
            define-force-https-mode!))

;; The buffer variable the loop guard lives in.
(define %guard-variable 'force-https-upgraded)

;; URL's `https://' form when it is an `http://' address, else @code{#f}.
(define (upgraded-url url)
  "Return @var{url}'s @code{https://} form for an @code{http://} address, else @code{#f}."
  (and (string? url)
    (string-prefix? "http://" url)
    (string-append "https://" (substring url 7))))

;; The intercept rule: every request whose URL is `http://' goes out as
;; `https://'.  One rule with the widest pattern the host understands, rather than
;; one per host the person has visited: the scheme is what the mode is about.
(define (force-https-rules session buffer mode)
  "Return the force-HTTPS mode's intercept rules: one @code{upgrade} rule."
  (list (list (cons "action" "upgrade") (cons "pattern" "*"))))

;; React to the URL a page ended on: upgrade it once, and remember that this page
;; has been upgraded so a site that redirects back cannot bounce the browser.
(define (upgrade-visit session event)
  "Upgrade @var{event}'s page to @code{https://} once, so a redirect cannot bounce it back."
  (let* ((url (assoc-ref event "url"))
         (view (assoc-ref event "view"))
         (buffer (and view (session-buffer-for-view session view)))
         (https (upgraded-url url)))
    (when (and buffer
            https
            (eq? buffer (session-buffer session))
            (not (equal? (buffer-variable buffer %guard-variable) url)))
      (set-buffer-variable! buffer %guard-variable url)
      (open-url session https))))

(define (force-https-toggle session)
  "Turn the force-HTTPS mode on or off for the focused buffer."
  (if (memq 'force-https (buffer-modes (session-buffer session)))
    (disable-mode session 'force-https)
    (enable-mode session 'force-https)))

(define (define-force-https-mode! session)
  "Define the force-HTTPS mode, its toggle and its hook in @var{session}.

The hook is defined here and its handler added here, once, because a hook is a
registry entry a file adds as it loads (M3-02): enabling the mode per buffer does
not add a second handler, and the handler reads the buffer's own mode list before
doing anything, so disabling the mode on one buffer is enough to quiet it there."
  (let ((keys (make-keymap 'force-https)))
    (define-key keys "C-c H" 'force-https-toggle)
    (define-command (session-registry session) 'force-https-toggle '()
      "Turn the force-HTTPS mode on or off for the focused buffer."
      force-https-toggle
      #:interactive '())
    ;; Another shipped mode may have loaded first and defined the shared
    ;; `view.url-changed' hook; add this mode's handler to that hook rather than
    ;; defining the name a second time.
    (or (hook-registry-ref (session-hooks session) 'view.url-changed)
      (define-hook (session-hooks session) 'view.url-changed
        "React to the URL a page landed on."
        #:budget-ms 50))
    (add-hook-handler! (session-hooks session)
                       'view.url-changed
                       (lambda (session event)
                         (let ((view (assoc-ref event "view")))
                           (when (and view
                                   (let ((buffer (session-buffer-for-view
                                                  session view)))
                                     (and buffer
                                       (memq 'force-https
                                             (buffer-modes buffer)))))
                             (upgrade-visit session event)))))
    (define-mode (session-modes session) 'force-https
      "Send each http:// request as https://, and upgrade a page landing on http://."
      #:keymap keys
      #:priority 30
      #:events '(view.url-changed)
      #:capabilities '(network)
      #:intercept force-https-rules)))
