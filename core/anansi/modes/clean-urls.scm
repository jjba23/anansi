;; anansi -- the clean-URLs mode
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; A page reached through a tracking link loses the tracking (the ClearURLs
;; extension's job).
;;
;; Two halves, in the shape force-HTTPS established:
;;
;;   - `clean-url' is a pure procedure: given an http or https address it drops
;;     the query parameters known to be campaign and click tracking, keeps the
;;     rest in the order the page wrote them, keeps the fragment, and answers
;;     `#f' when the address is already clean.  A parameter is a name or a
;;     `name=value' pair; the name is compared in lower case, so `UTM_SOURCE'
;;     is the same tracker as `utm_source'.
;;   - the `view.url-changed' hook navigates once to the cleaned address, with a
;;     per-buffer guard remembering the address it last cleaned, so a site that
;;     redirects back to its tracking link cannot bounce the browser.
;;
;; The list is fixed in this file and the prefixes are `utm_', `mtm_' and `pk_'.
;; There is no remote rule fetch (the policy contract has none) and no path
;; rewriting: a mode that guessed at a site's path would change what the page
;; is, while a query parameter named for a campaign is a fact about the link.
;;
;; The hook is shared with force-HTTPS: whichever mode loads first defines
;; `view.url-changed' and the other adds its handler to the same hook.

(define-module (anansi modes clean-urls)
  #:declarative? #t
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (anansi api)
  #:export (clean-url
            define-clean-urls-mode!))

;; The buffer variable the loop guard lives in.
(define %guard-variable 'clean-urls-cleaned)

;; Query parameters that are tracking wherever they appear, lower case.
(define %tracking-parameters
  '("fbclid" "gclid" "dclid" "gbraid" "wbraid" "msclkid" "yclid" "twclid"
    "igshid" "mc_cid" "mc_eid" "mkt_tok" "oly_enc_id" "oly_anon_id" "vero_id"
    "vero_conv" "s_cid" "icid" "ncid" "cmpid" "spm" "scm" "_hsenc" "_hsmi"
    "hsctatracking" "ref_src" "ref_url"))

;; Prefixes that are tracking whatever follows them.
(define %tracking-prefixes '("utm_" "mtm_" "pk_"))

;; The name part of one query parameter, without its value.
(define (parameter-name segment)
  (let ((equals (string-index segment #\=)))
    (if equals (substring segment 0 equals) segment)))

;; Whether NAME is one of the tracking parameters, case-insensitively.
(define (tracking-parameter? name)
  (let ((lowered (string-downcase name)))
    (or (member lowered %tracking-parameters)
      (any (lambda (prefix) (string-prefix? prefix lowered))
           %tracking-prefixes))))

;; Split URL at its fragment as a `(BASE . FRAGMENT)' pair, where FRAGMENT keeps
;; its `#' and is empty when there is none.
(define (strip-fragment url)
  (let ((hash (string-index url #\#)))
    (if hash
      (cons (substring url 0 hash) (substring url hash))
      (cons url ""))))

(define (clean-url url)
  "Return @var{url} without known tracking query parameters, or @code{#f} when it is unchanged.

Only an @code{http://} or @code{https://} address is rewritten.  The query is
split on @code{&}, each segment whose name is a known tracker is dropped, and
the rest are joined back in their original order; the fragment is preserved.
An address with no tracking parameter -- including one with no query at all --
answers @code{#f}, so a caller navigates only when there is something to change."
  (and (string? url)
    (let* ((split (strip-fragment url))
           (base (car split))
           (fragment (cdr split)))
      (and (or (string-prefix? "http://" base)
             (string-prefix? "https://" base))
        (let ((question (string-index base #\?)))
          (and question
            (let* ((path (substring base 0 question))
                   (query (substring base (1+ question)))
                   (segments (filter (lambda (segment)
                                       (not (string-null? segment)))
                                     (string-split query #\&)))
                   (kept (filter (lambda (segment)
                                   (not (tracking-parameter?
                                         (parameter-name segment))))
                                 segments)))
              (if (= (length kept) (length segments))
                #f
                (string-append path
                               (if (null? kept)
                                 ""
                                 (string-append "?" (string-join kept "&")))
                               fragment)))))))))

(define (clean-url-visit session event)
  "Navigate @var{event}'s page to its tracking-free address once."
  (let* ((url (assoc-ref event "url"))
         (view (assoc-ref event "view"))
         (buffer (and view (session-buffer-for-view session view)))
         (cleaned (clean-url url)))
    (when (and buffer
            cleaned
            (eq? buffer (session-buffer session))
            (not (equal? (buffer-variable buffer %guard-variable) url)))
      (set-buffer-variable! buffer %guard-variable url)
      (open-url session cleaned))))

(define (clean-urls-toggle session)
  "Turn the clean-URLs mode on or off for the focused buffer."
  (if (memq 'clean-urls (buffer-modes (session-buffer session)))
    (disable-mode session 'clean-urls)
    (enable-mode session 'clean-urls)))

(define (define-clean-urls-mode! session)
  "Define the clean-URLs mode, its toggle and its hook in @var{session}."
  (let ((keys (make-keymap 'clean-urls)))
    (define-key keys "C-c Q" 'clean-urls-toggle)
    (define-command (session-registry session) 'clean-urls-toggle '()
      "Turn the clean-URLs mode on or off for the focused buffer."
      clean-urls-toggle
      #:interactive '())
    (or (hook-registry-ref (session-hooks session) 'view.url-changed)
      (define-hook (session-hooks session) 'view.url-changed
        "Strip tracking parameters from a page that landed with them."
        #:budget-ms 50))
    (add-hook-handler! (session-hooks session)
                       'view.url-changed
                       (lambda (session event)
                         (let ((view (assoc-ref event "view")))
                           (when (and view
                                   (let ((buffer (session-buffer-for-view
                                                  session view)))
                                     (and buffer
                                       (memq 'clean-urls
                                             (buffer-modes buffer)))))
                             (clean-url-visit session event)))))
    (define-mode (session-modes session) 'clean-urls
      "Drop known tracking query parameters and navigate once to the clean address."
      #:keymap keys
      #:priority 35
      #:events '(view.url-changed)
      #:capabilities '(network))))
