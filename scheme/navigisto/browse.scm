;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;
;; This is the browser part that a person talks to: the commands, the
;; keys they are on, and the page they browse.  It owns one session with
;; one engine, and it changes engines by closing that session and
;; starting another, because a page drawn by two engines at once would be
;; a page whose links were counted twice.
;;
;; The commands are here and not in the engine drivers, which is why a
;; person's keys are the same whichever engine fetched the page: `g' is
;; reload, `B' is back and `w' is the URL of the page, in Chrome, in
;; Firefox, in WebKit and in Ladybird.

;;; Code:

(define-module (navigisto browse)
  ;; A declarative module lets the compiler inline its top-level values,
  ;; and the session is a top-level value this module changes: an import
  ;; of `*session*' from another module would be a copy of the session
  ;; that was there when that module was compiled, which is #f.
  #:declarative? #f
  #:use-module (ice-9 format)
  #:use-module (ice-9 match)
  #:use-module (navigisto buffer)
  #:use-module (navigisto command)
  #:use-module (navigisto dom)
  #:use-module (navigisto engine)
  #:use-module (navigisto hooks)
  #:use-module (navigisto json)
  #:use-module (navigisto keymap)
  #:use-module (navigisto minibuffer)
  #:use-module (navigisto mode)
  #:use-module (navigisto render)
  #:use-module (navigisto util)
  #:use-module (navigisto window)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (*session*
            *frame*
            navigisto-session
            navigisto-session!
            navigisto-frame
            navigisto-frame!
            navigisto-buffer
            navigisto-engine
            navigisto-engine!
            navigisto-width
            navigisto-width!
            navigisto-height
            navigisto-height!
            navigisto-message
            navigisto-clipboard
            navigisto-url
            page-links
            next-link-position
            browse-url
            close-session!
            navigisto-quit
            init-keys!))

(define *session* #f)
(define *frame* #f)
(define *message* "")
(define *clipboard* "")

(define *engine* (make-parameter 'file))
(define *width* (make-parameter 80))
(define *height* (make-parameter 24))

(define (navigisto-session) *session*)

(define (navigisto-session! session)
  "Make SESSION the page the browser shows, and return it."
  (set! *session* session)
  session)

(define (navigisto-start-buffer)
  "Return the buffer a browser with no page shows.

A browser that refused to draw before its first page would be a terminal
that showed a backtrace where a person expected the keys that open one."
  (make-buffer '*navigisto*
               #:text "navigisto -- an Emacs-like browser

C-x C-f   open a URL
C-x C-r   open a file
M-x       run a command
"))

(define (navigisto-frame)
  "Return the window tree the browser draws, making it on first use."
  (if (or (not *frame*) (not (window? *frame*)))
    (begin (set! *frame*
                 (make-window (or (navigisto-buffer)
                                (navigisto-start-buffer))))
      *frame*)
    *frame*))

(define (navigisto-frame! frame)
  "Make FRAME the window tree the browser draws, and return it."
  (set! *frame* frame)
  frame)

(define (navigisto-buffer)
  "Return the buffer the page is drawn in, or #f when no page is open."
  (and *session* (session-buffer *session*)))

(define (navigisto-engine)
  "Return the name of the engine the browser draws with."
  (*engine*))

(define (navigisto-engine! name)
  "Make NAME the engine the browser draws with, and return it."
  (*engine* name))

(define (navigisto-width)
  "Return the width the page is drawn at."
  (*width*))

(define (navigisto-width! width)
  "Make WIDTH the width the page is drawn at, and return it."
  (*width* width))

(define (navigisto-height)
  "Return the height the page is drawn at."
  (*height*))

(define (navigisto-height! height)
  "Make HEIGHT the height the page is drawn at, and return it."
  (*height* height))

(define* (navigisto-message #:optional (message #f))
  "Make MESSAGE what the browser has to say, and return what it says.

With no message it answers what it says rather than changing it, which
is how `message' reads in Emacs and why the echo area can be drawn
without the drawing having to set it."
  (when message
    (set! *message* (if (string? message) message (format #f "~a" message))))
  *message*)

(define (navigisto-message! message)
  "Make MESSAGE what the browser has to say, and return it."
  (navigisto-message message))

(define (navigisto-clipboard) *clipboard*)

(define (navigisto-clipboard! text)
  (set! *clipboard* text))

;;; ---- Browsing ---------------------------------------------------------------

(define (close-session!)
  "Close the session the browser holds, and return #t."
  (when *session*
    (session-close! *session*)
    (set! *session* #f))
  #t)

(define (page-buffer! session page)
  "Return the buffer of SESSION with PAGE drawn into it.

The buffer's name becomes the engine's name and its locals become the
page's, which is what makes `M-x list-buffers' say which engine drew
which page rather than listing four pages called `*page*'.  The text is
not touched: the engine's session drew it, and a buffer that inserted
the HTML here would replace the page with the page's source."
  ;; The page's URL, title and source were already written by the
  ;; engine's session, and writing them again here would be two owners of
  ;; one answer: this leaves the engine's name and the mode, which are the
  ;; browser's.
  (let ((buffer (session-buffer session)))
    (buffer-local! buffer 'navigisto-engine (navigisto-engine))
    (unless (eq? (buffer-major-mode buffer) 'navigisto-mode)
      (enable-mode! buffer 'navigisto-mode))
    ;; A page is read from its first line, so a fresh page starts at the
    ;; start: the point the engine left at the end is where the page was
    ;; written, not where a person begins reading it.
    (buffer-point! buffer 0)
    buffer))

(define (normalize-url url)
  "Return URL as the file:// address an engine can be given.

A bare path is a page on this computer, and Chrome given
`/tmp/page.html' is Chrome given an invalid URL: the engine that draws
a local page is handed the address it reads."
  (cond ((not (string? url)) url)
        ((or (string-prefix? "file:" url)
           (string-contains url "://")) url)
        ((file-readable? url)
         (string-append "file://"
                        (if (string-prefix? "/" url)
                          url
                          (string-append (getcwd) "/" url))))
        (else url)))

(define* (browse-url url #:key (engine (navigisto-engine))
                     (width (navigisto-width)))
  "Browse URL with ENGINE, and return the page it drew.

The session is restarted when the engine changed, because a page drawn
by a second engine inside the first engine's session would be a page the
first engine would overwrite on its next reload."
  (unless (and *session* (eq? engine (navigisto-engine)))
    (close-session!)
    (let ((session (engine-start engine #:width width)))
      ;; An engine that is not installed is a page the browser can draw
      ;; saying so, rather than a crash on a key that meant to browse.
      (unless session
        (error "navigisto: no such engine" engine))
      (set! *session* session)
      (*engine* engine)))
  (let ((page (session-navigate! *session* (normalize-url url)
                                 #:width width)))
    (page-buffer! *session* page)
    (window-buffer! (navigisto-frame) (session-buffer *session*))
    (navigisto-message
     (format #f "~a: ~a" engine (or (page-url page) url)))
    page))

;;; ---- Following a page's links ------------------------------------------------

(define (page-links)
  "Return the links of the page the browser shows, in reading order."
  (let ((buffer (navigisto-buffer)))
    (if buffer
      (delete-duplicates
       (filter-map
        (lambda (run)
          (let ((url (alist-ref (run-properties run) 'navigisto-url #f)))
            (and (string? url) (not (string=? "" url)) url)))
        (buffer-runs buffer))
       string=?)
      '())))

(define (next-link-position buffer position)
  "Return the position of the next link after POSITION, or #f when there is none."
  (let ((next (buffer-next-property buffer 'navigisto-url position)))
    (if (and next (= next position))
      (buffer-next-property buffer 'navigisto-url (+ position 1))
      next)))

;;; ---- Commands ---------------------------------------------------------------

(define-command (navigisto-find-url url)
                "Read a URL in the minibuffer and browse it."
                (interactive (list (read-url "Open URL: " #:default
                                             (or (and (navigisto-buffer)
                                                   (buffer-local (navigisto-buffer)
                                                                 'navigisto-url #f))
                                               "https://"))))
                (browse-url url))

(define-command (navigisto-find-file file)
                "Read a file name in the minibuffer and draw that file."
                (interactive (list (read-file-name "Open file: " #:default "~/")))
                (browse-url file))

(define-command (navigisto-reload buffer)
                "Fetch the page again and draw it."
                (interactive (list (navigisto-buffer)))
                (if (and *session* buffer)
                  (let ((page (session-reload! *session* #:width (navigisto-width))))
                    (page-buffer! *session* page)
                    (navigisto-message
                     (format #f "reloaded ~a" (or (page-url page) ""))))
                  (navigisto-message "There is no page to reload.")))

(define-command (navigisto-back buffer)
                "Go back in the engine's history and draw the page before."
                (interactive (list (navigisto-buffer)))
                (if *session*
                  (let ((page (session-back! *session*)))
                    (page-buffer! *session* page)
                    (navigisto-message (format #f "~a" (or (page-url page) "back"))))
                  (navigisto-message "There is no page to go back from.")))

(define-command (navigisto-forward buffer)
                "Go forward in the engine's history and draw the page after."
                (interactive (list (navigisto-buffer)))
                (if *session*
                  (let ((page (session-forward! *session*)))
                    (page-buffer! *session* page)
                    (navigisto-message (format #f "~a" (or (page-url page) "forward"))))
                  (navigisto-message "There is no page to go forward to.")))

(define-command (navigisto-back-history buffer)
                "Go back, as `l' does in a page."
                (interactive (list (navigisto-buffer)))
                (call-interactively 'navigisto-back))

(define-command (navigisto-forward-history buffer)
                "Go forward, as `r' does in a page."
                (interactive (list (navigisto-buffer)))
                (call-interactively 'navigisto-forward))

(define-command (navigisto-copy-url buffer)
                "Put the URL of the page on the clipboard of the browser."
                (interactive (list (navigisto-buffer)))
                (let ((url (and buffer (buffer-local buffer 'navigisto-url #f))))
                  (if url
                    (begin
                      (navigisto-clipboard! url)
                      (navigisto-message (format #f "Copied ~a" url)))
                    (navigisto-message "This page has no URL."))))

(define-command (navigisto-copy-link buffer)
                "Put the URL of the link at the point on the clipboard of the browser."
                (interactive (list (navigisto-buffer)))
                (let ((url (and buffer (buffer-property-at buffer (buffer-point buffer) 'navigisto-url))))
                  (if url
                    (begin
                      (navigisto-clipboard! url)
                      (navigisto-message (format #f "Copied ~a" url)))
                    (navigisto-message "There is no link at the point."))))

(define-command (navigisto-next-link buffer)
                "Move the point to the next link of the page."
                (interactive (list (navigisto-buffer)))
                (let* ((position (and buffer (buffer-point buffer)))
                       (next (and buffer (next-link-position buffer position))))
                  (if next
                    (begin
                      (buffer-point! buffer next)
                      (navigisto-message
                       (format #f "~a" (buffer-local buffer 'navigisto-url ""))))
                    (navigisto-message "This page has no more links."))))

(define-command (navigisto-follow-link url)
                "Follow the link at the point, or read one in the minibuffer and go to it."
                (interactive
                 (let* ((buffer (navigisto-buffer))
                        (at-point (and buffer (buffer-property-at buffer (buffer-point buffer) 'navigisto-url)))
                        (links (if buffer (page-links) '())))
                   (list (if at-point at-point
                           (completing-read "Follow link: " links)))))
                (if (and url (string? url) (not (string=? "" url)))
                  (browse-url url)
                  (navigisto-message "There is no link to follow.")))

(define-command (navigisto-next-link-follow url)
                "Move the point to the next link and follow it."
                (interactive (list #f))
                (call-interactively 'navigisto-next-link)
                (let* ((buffer (navigisto-buffer))
                       (url (and buffer
                              (buffer-property-at buffer
                                                  (buffer-point buffer)
                                                  'navigisto-url))))
                  (when url (browse-url url))))

(define-command (navigisto-switch-engine engine)
                "Read an engine in the minibuffer and browse the page with it."
                (interactive (list (completing-read "Engine: " (engine-names))))
                (let ((buffer (navigisto-buffer)))
                  (if (and buffer (buffer-local buffer 'navigisto-url #f))
                    (begin
                      (navigisto-engine! (string->symbol engine))
                      (browse-url (buffer-local buffer 'navigisto-url #f)
                                  #:engine (navigisto-engine)))
                    (begin
                      (navigisto-engine! (string->symbol engine))
                      (navigisto-message
                       (format #f "This buffer is browsed with ~a" engine))))))

(define-command (navigisto-describe-engine)
                "Say which engine the browser draws with and what it can do."
                (interactive (list))
                (let ((name (navigisto-engine)))
                  (navigisto-message
                   (format #f "~a: ~a" name
                           (string-join (map symbol->string
                                             (engine-capabilities (find-engine name)))
                                        " ")))))

(define-command (navigisto-quit)
                "Quit the browser."
                (interactive (list))
                (close-session!)
                (throw 'navigisto-quit #t))

(define-command (navigisto-execute-extended-command name)
                "Read the name of a command in the minibuffer and run it."
                (interactive (list (completing-read "M-x " (command-names))))
                (let ((command (find-command (if (string? name) (string->symbol name) name))))
                  (if command
                    (call-interactively command)
                    (navigisto-message (format #f "No command named ~a." name)))))

;;; ---- The keys every page is read with ----------------------------------------

(define (init-keys!)
  "Bind the browser's global keys, and return the keymap.

The page itself binds what a page is read with -- `B', `F', `g', `w'
and the rest -- and these are the keys that work wherever the point
is: quitting, opening a URL, switching an engine, and running a command
by name."
  (define-key! global-map (kbd "C-x C-c") 'navigisto-quit)
  (define-key! global-map (kbd "C-x C-f") 'navigisto-find-url)
  (define-key! global-map (kbd "C-x C-r") 'navigisto-find-file)
  (define-key! global-map (kbd "C-x b") 'navigisto-switch-engine)
  (define-key! global-map (kbd "C-h e") 'navigisto-describe-engine)
  (define-key! global-map (kbd "M-x") 'navigisto-execute-extended-command)
  global-map)
