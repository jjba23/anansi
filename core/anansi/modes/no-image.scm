;; anansi -- the no-image mode
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; A page fetched without its images (the Image Block extension's job, and the
;; `no-image' mode Nyxt 5 dropped).
;;
;; Two mechanisms, because one cannot see both places an image comes from:
;;
;;   - the *intercept rule* refuses every request whose resource type is `image',
;;     so a picture, an icon, a tracking pixel and a CSS background image the
;;     page fetches never leave the browser;
;;   - the *content sheet* hides the elements that would otherwise draw a
;;     broken-image box or keep a background it already fetched.
;;
;; The mode declares `network' because it is a statement about what the browser
;; may fetch.  It is not a reader mode: the text, the layout and the links stay
;; wherever the page put them.

(define-module (anansi modes no-image)
  #:declarative? #t
  #:use-module (anansi api)
  #:export (no-image-rules
            no-image-content
            define-no-image-mode!))

;; One block rule over the closed resource-type vocabulary: every image request,
;; whoever asks for it.
(define (no-image-rules session buffer mode)
  "Return the no-image mode's intercept rules: one @code{block} rule for images."
  (list (list (cons "action" "block")
              (cons "pattern" "*")
              (cons "types" (vector "image")))))

;; The sheet that hides what the engine would draw as a missing image and any
;; background the page styles.  It is one rule; the host applies it after the
;; document has finished.
(define %sheet
  (string-append
   "img, picture, input[type=image], svg image { visibility: hidden !important; }\n"
   "* { background-image: none !important; }\n"))

(define (no-image-content session buffer mode)
  "Return the no-image mode's content rules: one CSS sheet that hides images."
  (list (list (cons "kind" "css") (cons "text" %sheet))))

(define (no-image-toggle session)
  "Turn the no-image mode on or off for the focused buffer."
  (if (memq 'no-image (buffer-modes (session-buffer session)))
    (disable-mode session 'no-image)
    (enable-mode session 'no-image)))

(define (define-no-image-mode! session)
  "Define the no-image mode and its toggle command in @var{session}."
  (let ((keys (make-keymap 'no-image)))
    (define-key keys "C-c I" 'no-image-toggle)
    (define-command (session-registry session) 'no-image-toggle '()
      "Turn the no-image mode on or off for the focused buffer."
      no-image-toggle
      #:interactive '())
    (define-mode (session-modes session) 'no-image
      "Refuse image requests and hide the elements that would show a broken box."
      #:keymap keys
      #:priority 22
      #:capabilities '(network)
      #:intercept no-image-rules
      #:content no-image-content)))
