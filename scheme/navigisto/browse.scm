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
  #:use-module (navigisto prompt)
  #:use-module (navigisto render)
  #:use-module (navigisto tab)
  #:use-module (navigisto theme)
  #:use-module (navigisto util)
  #:use-module (navigisto window)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (*session*
            *frame*
            *clipboard-writer*
            navigisto-session
            navigisto-session!
            navigisto-frame
            navigisto-frame!
            navigisto-start-over!
            navigisto-buffer
            navigisto-current-buffer
            navigisto-current-tab
            navigisto-select-tab!
            navigisto-tabs-visible
            navigisto-tabs-visible!
            navigisto-tab-width
            navigisto-tab-index-at
            navigisto-history
            navigisto-history-entries
            navigisto-history-index
            navigisto-history-push!
            navigisto-history-show!
            navigisto-reset-scroll!
            navigisto-window-showing
            navigisto-replace-buffer!
            navigisto-url
            navigisto-title
            navigisto-engine
            navigisto-engine!
            navigisto-width
            navigisto-width!
            navigisto-height
            navigisto-height!
            navigisto-message
            navigisto-clipboard
            navigisto-copy!
            navigisto-url
            navigisto-selected-window
            navigisto-selected-window!
            navigisto-show-buffer!
            navigisto-buffer-of-text
            navigisto-highlight
            navigisto-highlight!
            navigisto-zoom!
            *zoom-writer*
            *bookmarks*
            navigisto-window-replace!
            navigisto-rebind-buffer!
            navigisto-window-height
            navigisto-page-rows
            navigisto-last-start
            navigisto-point-column
            navigisto-ensure-visible!
            navigisto-scroll!
            navigisto-refit!
            navigisto-binding
            navigisto-binding-keys
            bookmarks-load!
            bookmarks-save!
            bookmark-add!
            bookmark-url
            bookmarks-file
            bookmarks-text
            navigisto-find-text
            navigisto-search-step
            navigisto-search!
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
(define *selected-window* #f)

(define *engine* (make-parameter 'file))
(define *width* (make-parameter 80))
(define *height* (make-parameter 24))

;;; The window installs a writer, the way it installs a minibuffer reader: a
;;; browser with no window has nowhere to put a URL but its own memory, and a
;;; command that copied a URL would be a command that did nothing visible.
(define *clipboard-writer* (make-parameter #f))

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

(define (navigisto-start-over!)
  "Start the browser again: no page, no tab, and no frame to draw one in.

`init-browser!' calls this, because a browser being set up is a browser
starting.  Without it, the first page of a browser set up in a program that
had one before -- a second render, a spec that runs after another -- would
be drawn into the tab the run before left, or beside it."
  (tab-reset!)
  (set! *frame* #f)
  #t)

(define (navigisto-buffer)
  "Return the buffer of the page the browser shows.

A page is a tab's buffer, and the page a command acts on is the tab the
window the point is in shows -- so a buffer shown beside the page (a *help*,
a list of bookmarks) is not the page, and the page stays the page."
  (let ((tab (tab-current)))
    (and tab (tab-buffer tab))))

(define (navigisto-current-tab)
  "Return the tab the selected window shows, or the tab a command acts on."
  (or (tab-of-buffer (navigisto-current-buffer))
    (tab-current)))

;;; The panel of tabs is drawn by the window and decided here: how wide it is
;;; and whether it is shown at all are the browser's, because they are what a
;;; person's reading is laid out in.
(define *tabs-visible* (make-parameter #t))
(define *tab-width* (make-parameter 24))

(define (navigisto-tabs-visible) (*tabs-visible*))

(define (navigisto-tabs-visible! visible)
  "Show the panel of tabs when VISIBLE is true, and return whether it is."
  (*tabs-visible* (not (not visible)))
  (*tabs-visible*))

(define (navigisto-tab-width) (*tab-width*))

(define (navigisto-current-buffer)
  "Return the buffer a command acts on: the one the selected window shows.

A frame can show more than one buffer, and the one a key acts on is the one
in the window the point is in.  That is what makes a *help* buffer or a list
of bookmarks a buffer a person reads with the keys a page is read with,
rather than a dialog the browser stopped to show.
"
  (let ((window (navigisto-selected-window)))
    (or (and window (window-buffer window))
      (navigisto-buffer)
      (navigisto-start-buffer))))

(define (navigisto-url)
  "Return the URL of the page the browser shows, or #f when it shows none."
  (let ((buffer (navigisto-buffer)))
    (and buffer (buffer-local buffer 'navigisto-url #f))))

(define (navigisto-title)
  "Return the title of the page the browser shows, or #f when it has none."
  (let ((buffer (navigisto-buffer)))
    (and buffer (buffer-local buffer 'navigisto-title #f))))

;;; The range the last search found, as `(start . end)' of the buffer it was
;;; found in.  A search is not a command that ends: what it found stays lit
;;; until the next command that is not a search, which is what makes a match
;;; something a person can look at rather than something they must remember.
(define *highlight* #f)

(define (navigisto-highlight) *highlight*)

(define (navigisto-highlight! range)
  "Make RANGE the stretch of the buffer that is drawn as the match, and return it."
  (set! *highlight* range)
  range)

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

;;; The window measures a cell, so a zoom is a value changed here and a
;;; measurement asked for there: the writer is installed by the window, and a
;;; browser with no window zooms nothing and says so.
(define *zoom-writer* (make-parameter #f))

(define (navigisto-zoom! size)
  "Draw the page SIZE points high, and read it again at the width that leaves."
  (let ((drawn (theme-font-size! size)))
    (let ((writer (*zoom-writer*)))
      (when writer
        (writer drawn)))
    (navigisto-message (format #f "~a points" drawn))
    drawn))

(define (navigisto-clipboard) *clipboard*)

(define (navigisto-clipboard! text)
  (set! *clipboard* text))

(define (navigisto-copy! text)
  "Put TEXT on the clipboard the person can paste from, and return TEXT.

The browser's own copy is what a run with no window has; the window's is
what a person pastes into another program, and it is written through the
writer the window installs so that this module keeps knowing nothing about
a toolkit."
  (let ((writer (*clipboard-writer*)))
    (when (and writer text)
      (writer text)))
  (navigisto-clipboard! text))

;;; ---- The window a command acts on -------------------------------------------
;;;
;;; A frame is a tree of windows and one of them is the one a key acts on.
;;; The tree is a value, so the window a command changes is replaced by the
;;; window it became: a scroll does not change a window in place, it says
;;; what the window is now.

(define (navigisto-selected-window)
  "Return the window commands act on, or #f when the frame has none.

The first window of a frame is the one it starts with, and one that was
deleted is not one any more: a selection that outlived its window would be
a command that scrolled a page nobody could see."
  (let* ((frame (navigisto-frame))
         (windows (window-list frame)))
    (cond ((null? windows) #f)
          ((and *selected-window* (memq *selected-window* windows))
           *selected-window*)
          (else
            (set! *selected-window* (car windows))
            (car windows)))))

(define (navigisto-selected-window! window)
  "Make WINDOW the one commands act on, and return it."
  (set! *selected-window* window)
  window)

(define (navigisto-window-replace! window replacement)
  "Put REPLACEMENT where WINDOW is in the frame, and return the frame."
  (let* ((frame (navigisto-frame))
         (rebuilt (window-replace frame window replacement)))
    (when rebuilt
      (navigisto-frame! rebuilt))
    (when (eq? *selected-window* window)
      (navigisto-selected-window! replacement))
    (navigisto-frame)))

(define (navigisto-rebind-buffer! buffer)
  "Make every window of the frame show BUFFER from its first line.

A page is one buffer, so every window that shows the page shows that
buffer; a window that kept the buffer of the page before it would be a
window of a browser that changed engines and left a page behind."
  (for-each (lambda (window)
              (unless (eq? (window-buffer window) buffer)
                (navigisto-window-replace! window (window-set-buffer window buffer))))
            (window-list (navigisto-frame)))
  (navigisto-frame))

(define (navigisto-window-showing buffer)
  "Return the windows of the frame that show BUFFER."
  (filter (lambda (window) (eq? (window-buffer window) buffer))
          (window-list (navigisto-frame))))

(define (navigisto-replace-buffer! old new)
  "Show NEW in every window that showed OLD, and return the frame.

A window that went on showing a buffer nobody can reach any more -- the page
of a tab that was closed -- would be a window with a page no list mentions:
the reading is the buffer, so a window whose buffer is gone shows the one that
took its place."
  (when (and old new (not (eq? old new)))
    (for-each (lambda (window)
                (navigisto-window-replace! window (window-set-buffer window new)))
              (navigisto-window-showing old)))
  (navigisto-frame))

(define (navigisto-reset-scroll!)
  "Return the selected window to the top of the page it shows."
  (let ((window (navigisto-selected-window)))
    (when (and window (not (= 1 (window-start window))))
      (navigisto-window-replace! window (window-scroll-to window 1))))
  (navigisto-frame))

(define (navigisto-window-height)
  "Return how many lines high a window of the frame is drawn.

The frame gives two lines to the mode line and the echo area, and a window
gives one of its own to its mode line: a page is drawn in the rows that are
left, which is what makes a page's scroll a page's, not the frame's."
  (max 2 (- (navigisto-height) 2)))

(define (navigisto-page-rows)
  "Return how many lines of a page a window shows."
  (let ((window (navigisto-selected-window)))
    (if window
      (window-visible-lines window (navigisto-window-height))
      (max 1 (- (navigisto-window-height) 1)))))

(define (navigisto-last-start window buffer)
  "Return the last line BUFFER can be scrolled to in WINDOW.

A start below the last line of the page is a window drawn on nothing, so a
page cannot be scrolled past its own end -- and a page shorter than its
window has one start, which is the first line."
  (max 1 (- (buffer-line-number buffer (buffer-length buffer))
            (max 0 (- (window-visible-lines window (navigisto-window-height)) 1)))))

(define (navigisto-point-column buffer)
  "Return which column of its line the point of BUFFER is at."
  (- (buffer-point buffer) (buffer-line-start buffer (buffer-point buffer))))

(define (navigisto-scroll! lines)
  "Scroll the selected window by LINES, and keep the point in it.

The point follows the page rather than the page following the point: a
person who scrolled to read further and then typed a key that moves the
point would be moved back to where they started reading, which is not what
scrolling is for."
  (let ((window (navigisto-selected-window)))
    (when (and window lines (not (zero? lines)))
      (let* ((buffer (window-buffer window))
             (start (max 1 (min (+ (window-start window) lines)
                                (navigisto-last-start window buffer))))
             (visible (window-visible-lines window (navigisto-window-height)))
             (line (buffer-line-number buffer (buffer-point buffer))))
        (navigisto-window-replace! window (window-scroll-to window start))
        (cond ((< line start)
               (buffer-point! buffer (buffer-goto-line buffer start)))
              ((>= line (+ start visible))
               (buffer-point! buffer (buffer-goto-line buffer
                                                       (+ start (- visible 1))))))
        start))))

(define (navigisto-ensure-visible!)
  "Scroll the selected window just enough to show the buffer's point."
  (let ((window (navigisto-selected-window))
        (buffer (navigisto-current-buffer)))
    (when (and window buffer)
      (navigisto-window-replace!
       window
       (window-move-point window (buffer-point buffer) (navigisto-window-height))))))

(define (navigisto-refit!)
  "Draw the page again at the width the frame is now drawn at, and return it.

The page's source is kept in its buffer, so a window made wider is the same
page read wider rather than the page fetched again: a resize is a layout,
and a layout is not a request to a server.  The line the point is on stays
the line the point is on, because a person who resized a window was reading
that line and not a different one."
  (let ((buffer (navigisto-buffer)))
    (when buffer
      (let ((source (buffer-local buffer 'navigisto-source #f))
            (url (buffer-local buffer 'navigisto-url ""))
            (line (buffer-line-number buffer (buffer-point buffer))))
        (when (and source (not (string-empty? source)))
          (render-into-buffer! buffer source
                               #:width (navigisto-width)
                               #:base-url (or url ""))
          (buffer-point! buffer
                         (buffer-goto-line buffer
                                           (min line
                                                (buffer-line-number
                                                 buffer (buffer-length buffer)))))
          (for-each
           (lambda (window)
             (let ((start (window-start window))
                   (last (navigisto-last-start window buffer)))
               (when (> start last)
                 (navigisto-window-replace! window (window-scroll-to window last)))))
           (window-list (navigisto-frame))))))
    buffer))

;;; ---- Browsing ---------------------------------------------------------------

(define (close-session!)
  "Close the session the browser holds, and return #t."
  (when *session*
    (session-close! *session*)
    (set! *session* #f))
  #t)

(define* (page-buffer! session page #:key (buffer #f))
  "Return BUFFER with PAGE drawn into it, and make it read as a page.

The page itself was drawn into BUFFER by the engine's session, which is what
makes a page a tab's: the text, the faces, the URL and the title are the
buffer's, so a tab is a place in the tree and not a second copy of a page.
What is left for the browser here is the mode and the reading position -- a
page is read from its first line, not from where the engine left the point."
  (let ((target (or buffer (session-buffer session)))
        (page-title-string (page-title page)))
    (buffer-local! target 'navigisto-engine (navigisto-engine))
    (unless (eq? (buffer-major-mode target) 'navigisto-mode)
      (enable-mode! target 'navigisto-mode))
    ;; A page is called what the page is called: a list of buffers that said
    ;; `*tab-3*' four times would be a list of four pages nobody could tell
    ;; apart, and the tab panel would say it too.
    (when (and page-title-string (not (string-empty? page-title-string)))
      (buffer-name! target page-title-string))
    (buffer-point! target 0)
    (navigisto-reset-scroll!)
    target))

;;; ---- The history of a page -------------------------------------------------
;;;
;;; A tab's history is its buffer's: every page drawn into it keeps its source,
;;; so going back is drawing a page that was already fetched.  That is what
;;; makes back instant, and it is what makes it the tab's -- a history shared
;;; between tabs would send a person in one tab to a page they read in another.

(define (navigisto-history buffer)
  "Return BUFFER's history as `(entries index)': oldest first, INDEX current."
  (buffer-local buffer 'navigisto-history (list '() -1)))

(define (navigisto-history-entries buffer)
  "Return the pages BUFFER's history holds, oldest first."
  (car (navigisto-history buffer)))

(define (navigisto-history-index buffer)
  "Return which page of BUFFER's history is being read, -1 when none is."
  (cadr (navigisto-history buffer)))

(define (navigisto-history-entry buffer)
  "Return the page of BUFFER's history that is being read, or #f."
  (let* ((entries (navigisto-history-entries buffer))
         (index (navigisto-history-index buffer)))
    (and (>= index 0) (< index (length entries)) (list-ref entries index))))

(define (navigisto-history-push! buffer)
  "Record the page BUFFER shows as the newest page of its history.

A page fetched again is the page that is already the newest, so it replaces
it: a reload that appended would be a history of one page read twice."
  (let* ((entries (navigisto-history-entries buffer))
         (index (navigisto-history-index buffer))
         (entry (list (cons 'url (buffer-local buffer 'navigisto-url #f))
                      (cons 'title (buffer-local buffer 'navigisto-title #f))
                      (cons 'source (buffer-local buffer 'navigisto-source ""))))
         (current (and (>= index 0) (< index (length entries))
                    (list-ref entries index)))
         (same? (and current
                  (equal? (alist-ref current 'url #f)
                          (alist-ref entry 'url #f))
                  (equal? (alist-ref current 'source "")
                          (alist-ref entry 'source ""))))
         (kept (take entries (min (length entries) (+ index 1))))
         (recorded (if same?
                     (append (drop-right kept 1) (list entry))
                     (append kept (list entry)))))
    (buffer-local! buffer 'navigisto-history
                   (list recorded (- (length recorded) 1)))
    entry))

(define (navigisto-history-show! buffer index)
  "Draw the page BUFFER's history holds at INDEX, and return it.

The page is drawn from the source the history kept, so a page gone back to is
a page that was read and not a page fetched again: an engine would have to be
asked, and an engine asked for the page a person has already read is an
engine that can answer with a different one."
  (let* ((entries (navigisto-history-entries buffer))
         (index (max 0 (min index (- (length entries) 1))))
         (entry (and (pair? entries) (list-ref entries index))))
    (when entry
      (let ((source (alist-ref entry 'source ""))
            (url (alist-ref entry 'url #f))
            (title (alist-ref entry 'title #f)))
        (render-into-buffer! buffer source
                             #:width (navigisto-width)
                             #:base-url (or url ""))
        (buffer-local! buffer 'navigisto-url url)
        (buffer-local! buffer 'navigisto-title title)
        (buffer-local! buffer 'navigisto-source source)
        (buffer-local! buffer 'navigisto-history (list entries index))
        (buffer-point! buffer 0)
        (navigisto-reset-scroll!)
        (navigisto-message (format #f "~a" (or url "")))))
    entry))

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
  (let* ((tab (navigisto-current-tab))
         (buffer (tab-buffer tab))
         (page (session-navigate! *session*
                                  (normalize-url url)
                                  #:width width
                                  #:buffer buffer)))
    (page-buffer! *session* page #:buffer buffer)
    (navigisto-history-push! buffer)
    (navigisto-message
     (format #f "~a: ~a" engine (or (page-url page) url)))
    page))

;;; ---- Following a page's links ------------------------------------------------

(define (page-links)
  "Return the links of the buffer the point is in, in reading order."
  (let ((buffer (navigisto-current-buffer)))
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

;;; ---- Which command a key runs ------------------------------------------------

(define (navigisto-binding sequence)
  "Return what SEQUENCE is bound to, or #f.

The buffer's mode is asked first and the global keymap second, because a
page's mode binds `g' to reloading the page while a settings file that
bound `g' to nothing would be a settings file that hid the page's key."
  (let* ((buffer (navigisto-current-buffer))
         (mode (and buffer (major-mode? (buffer-major-mode buffer))))
         (binding (or (and mode (lookup-key (mode-keymap mode) sequence))
                    (lookup-key global-map sequence))))
    binding))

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
                (interactive (list (navigisto-current-buffer)))
                (let* ((buffer (or buffer (navigisto-current-buffer)))
                       (url (and buffer (buffer-local buffer 'navigisto-url #f))))
                  (cond ((not (and *session* buffer url))
                         (navigisto-message "There is no page to reload."))
                        (else
                          ;; The engine holds one session, so a reload is a
                          ;; navigation to the page this tab is on: asking the
                          ;; engine to reload would reload whichever tab last
                          ;; drove it.
                          (let ((page (session-navigate! *session* url
                                                         #:width (navigisto-width)
                                                         #:buffer buffer)))
                            (page-buffer! *session* page #:buffer buffer)
                            (navigisto-history-push! buffer)
                            (navigisto-message
                             (format #f "reloaded ~a" (or (page-url page) ""))))))))

(define-command (navigisto-back buffer)
                "Go back to the page before this one in the tab's history."
                (interactive (list (navigisto-current-buffer)))
                (let* ((buffer (or buffer (navigisto-current-buffer)))
                       (index (and buffer (navigisto-history-index buffer))))
                  (if (and index (> index 0))
                    (navigisto-history-show! buffer (- index 1))
                    (navigisto-message "There is no page to go back from."))))

(define-command (navigisto-forward buffer)
                "Go forward to the page after this one in the tab's history."
                (interactive (list (navigisto-current-buffer)))
                (let* ((buffer (or buffer (navigisto-current-buffer)))
                       (index (and buffer (navigisto-history-index buffer)))
                       (entries (and buffer (navigisto-history-entries buffer))))
                  (if (and index (< index (- (length entries) 1)))
                    (navigisto-history-show! buffer (+ index 1))
                    (navigisto-message "There is no page to go forward to."))))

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
                      (navigisto-copy! url)
                      (navigisto-message (format #f "Copied ~a" url)))
                    (navigisto-message "This page has no URL."))))

(define-command (navigisto-copy-link buffer)
                "Put the URL of the link at the point on the clipboard of the browser."
                (interactive (list (navigisto-current-buffer)))
                (let ((url (and buffer (buffer-property-at buffer (buffer-point buffer) 'navigisto-url))))
                  (if url
                    (begin
                      (navigisto-copy! url)
                      (navigisto-message (format #f "Copied ~a" url)))
                    (navigisto-message "There is no link at the point."))))

(define-command (navigisto-next-link buffer)
                "Move the point to the next link of the page."
                (interactive (list (navigisto-current-buffer)))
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
                 (let* ((buffer (navigisto-current-buffer))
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
                (let* ((buffer (navigisto-current-buffer))
                       (url (and buffer
                              (buffer-property-at buffer
                                                  (buffer-point buffer)
                                                  'navigisto-url))))
                  (when url (browse-url url))))

;;; ---- Moving through a page --------------------------------------------------
;;;
;;; The point is the page's, and the window is the frame's: a key that moves
;;; the point scrolls just enough to show it, and a key that scrolls takes
;;; the point with it.  That is what makes reading a page with the keyboard
;;; one motion rather than two.

(define (navigisto-move-line! count)
  "Move the point COUNT lines down, keeping its column, and return it."
  (let ((buffer (navigisto-current-buffer)))
    (when buffer
      (let* ((column (navigisto-point-column buffer))
             (line (buffer-line-number buffer (buffer-point buffer)))
             (target (max 1 (+ line count)))
             (start (buffer-goto-line buffer target))
             (end (buffer-line-end buffer start)))
        (buffer-point! buffer (min (+ start column) end)))
      (navigisto-ensure-visible!))
    (and buffer (buffer-point buffer))))

(define (navigisto-move-char! count)
  "Move the point COUNT characters along the page, and return it."
  (let ((buffer (navigisto-current-buffer)))
    (when buffer
      (buffer-point! buffer (max 0 (min (+ (buffer-point buffer) count)
                                        (buffer-length buffer))))
      (navigisto-ensure-visible!))
    (and buffer (buffer-point buffer))))

(define-command (navigisto-next-line count)
                "Move the point down one line."
                (interactive (list 1))
                (navigisto-move-line! (or count 1)))

(define-command (navigisto-previous-line count)
                "Move the point up one line."
                (interactive (list 1))
                (navigisto-move-line! (- (or count 1))))

(define-command (navigisto-forward-char count)
                "Move the point one character forward."
                (interactive (list 1))
                (navigisto-move-char! (or count 1)))

(define-command (navigisto-backward-char count)
                "Move the point one character back."
                (interactive (list 1))
                (navigisto-move-char! (- (or count 1))))

(define-command (navigisto-scroll-forward lines)
                "Scroll the page down by LINES, which is a windowful by default."
                (interactive (list (navigisto-page-rows)))
                (navigisto-scroll! (or lines (navigisto-page-rows))))

(define-command (navigisto-scroll-backward lines)
                "Scroll the page up by LINES, which is a windowful by default."
                (interactive (list (- (navigisto-page-rows))))
                (navigisto-scroll! (or lines (- (navigisto-page-rows)))))

(define-command (navigisto-recenter)
                "Put the line of the point in the middle of its window."
                (interactive (list))
                (let ((window (navigisto-selected-window)))
                  (when window
                    (navigisto-window-replace!
                     window
                     (window-recenter window (navigisto-window-height))))))

(define-command (navigisto-beginning-of-buffer)
                "Go to the first line of the page."
                (interactive (list))
                (let ((buffer (navigisto-current-buffer))
                      (window (navigisto-selected-window)))
                  (when buffer
                    (buffer-point! buffer 0)
                    (when window
                      (navigisto-window-replace! window (window-scroll-to window 1)))
                    (navigisto-message "Beginning of page."))))

(define-command (navigisto-end-of-buffer)
                "Go to the last line of the page."
                (interactive (list))
                (let ((buffer (navigisto-current-buffer))
                      (window (navigisto-selected-window)))
                  (when (and buffer window)
                    (buffer-point! buffer (buffer-length buffer))
                    (navigisto-window-replace!
                     window
                     (window-scroll-to window (navigisto-last-start window buffer)))
                    (navigisto-message "End of page."))))

(define-command (navigisto-scroll-to-row row)
                "Put the page where the scrollbar was clicked, and return it.

A click on the scrollbar says where on the page a person wants to be, which
is a fraction of the page and not a line of it: the answer is the line that
fraction names, and the point follows it so the caret is where the reading
is."
                (interactive (list 0))
                (let* ((window (navigisto-selected-window))
                       (buffer (and window (window-buffer window)))
                       (rows (navigisto-page-rows)))
                  (when (and buffer window (> rows 0))
                    (let* ((last (navigisto-last-start window buffer))
                           (fraction (max 0 (min 1 (/ (or row 0) rows))))
                           (start (max 1 (min (inexact->exact (round (* fraction last))) last))))
                      (buffer-point! buffer (buffer-goto-line buffer start))
                      (navigisto-window-replace! window (window-scroll-to window start))))))

(define-command (navigisto-set-point-at line column)
                "Put the point on LINE at COLUMN, and return where it is.

This is what a click in a page asks for: a mouse says a place on the
screen, and the browser answers the place in the page it drew there."
                (interactive (list 1 0))
                (let ((buffer (navigisto-current-buffer)))
                  (when buffer
                    (let* ((start (buffer-goto-line buffer (max 1 line)))
                           (end (buffer-line-end buffer start)))
                      (buffer-point! buffer (min (+ start (max 0 column)) end))))))

;;; ---- The windows of a frame -------------------------------------------------

(define (navigisto-split! direction)
  "Split the window the point is in, and return the frame."
  (let ((frame (navigisto-frame))
        (window (navigisto-selected-window)))
    (if window
      (navigisto-frame! (or (window-replace frame window
                                            (window-split window direction))
                          frame))
      frame)
    (navigisto-message "C-x o moves between the windows.")))

(define-command (navigisto-split-window-below)
                "Split the window into one above the other."
                (interactive (list))
                (navigisto-split! 'vertical))

(define-command (navigisto-split-window-right)
                "Split the window into two side by side."
                (interactive (list))
                (navigisto-split! 'horizontal))

(define-command (navigisto-delete-window)
                "Remove the window the point is in."
                (interactive (list))
                (let ((frame (navigisto-frame))
                      (window (navigisto-selected-window)))
                  (if (and window (not (window-leaf? frame)))
                    (begin
                      (navigisto-frame! (or (window-delete frame window) frame))
                      (navigisto-selected-window! #f)
                      (navigisto-ensure-visible!))
                    (navigisto-message "This is the only window."))))

(define-command (navigisto-delete-other-windows)
                "Remove every window but the one the point is in."
                (interactive (list))
                (let ((frame (navigisto-frame))
                      (window (navigisto-selected-window)))
                  (when window
                    (navigisto-frame! (window-delete-other frame window))
                    (navigisto-selected-window! #f)
                    (navigisto-message "One window."))))

(define-command (navigisto-other-window)
                "Move to the next window of the frame."
                (interactive (list))
                (let* ((frame (navigisto-frame))
                       (current (navigisto-selected-window))
                       (next (and current (window-other frame current))))
                  (if next
                    (begin
                      (navigisto-selected-window! next)
                      (navigisto-message
                       (format #f "~a" (buffer-name (window-buffer next)))))
                    (navigisto-message "This frame has one window."))))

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

;;; ---- Tabs -------------------------------------------------------------------
;;;
;;; A tab is a page, and the tabs are a tree: one opened from a page is that
;;; page's child, which is what makes a search's dozen pages one branch of the
;;; reading rather than a dozen rows in a list.  Switching tabs is showing a
;;; buffer in the window the point is in, so a tab and a window and a buffer
;;; are three names for the same reading and not three mechanisms.

(define (navigisto-remember-scroll!)
  "Keep the selected window's start in the buffer it shows."
  (let ((window (navigisto-selected-window)))
    (when (and window (window-buffer window))
      (buffer-local! (window-buffer window) 'navigisto-window-start
                     (window-start window)))))

(define (navigisto-select-tab! tab)
  "Show TAB's buffer in the window the point is in, and return the buffer.

The window the person leaves keeps where they were reading, so a tab is a
reading position and not only a page: coming back to a tab is coming back to
the line it was left on."
  (when (and (tab? tab) (tab-selectable? tab))
    (let* ((buffer (tab-buffer tab))
           (window (navigisto-selected-window))
           (start (or (buffer-local buffer 'navigisto-window-start 1) 1)))
      (navigisto-remember-scroll!)
      (when window
        (navigisto-window-replace!
         window
         (window-scroll-to (window-set-buffer window buffer) start)))
      (tab-current! tab)
      (navigisto-reset-highlight!)
      buffer)))

(define (navigisto-reset-highlight!)
  "Forget the match a search found, because the buffer it was found in is gone."
  (navigisto-highlight! #f))

(define (navigisto-tab-index-at line)
  "Return the tab the panel's LINE names, or #f when it names none."
  (let ((lines (tab-lines)))
    (and (>= line 0) (< line (length lines)) (car (list-ref lines line)))))

(define-command (navigisto-new-tab url)
                "Open a new tab, a child of this one, and read URL in it."
                (interactive (list (read-url "New tab: " #:default "https://")))
                (let ((tab (tab-new #:parent (navigisto-current-tab)
                                    #:select? #t)))
                  (navigisto-select-tab! tab)
                  (when (and url (not (string-empty? url)))
                    (browse-url url))
                  (navigisto-message (format #f "~a" (tab-title tab)))))

(define-command (navigisto-open-link-in-new-tab url)
                "Follow the link at the point in a new tab, a child of this one."
                (interactive
                 (let ((buffer (navigisto-current-buffer)))
                   (list (or (and buffer
                               (buffer-property-at buffer
                                                   (buffer-point buffer)
                                                   'navigisto-url))
                           (read-url "Open in a new tab: "
                                     #:default "https://")))))
                (if (and url (not (string-empty? url)))
                  (let ((tab (tab-new #:parent (navigisto-current-tab)
                                      #:select? #t)))
                    (navigisto-select-tab! tab)
                    (browse-url url))
                  (navigisto-message "There is no link to open.")))

(define-command (navigisto-close-tab)
                "Close the tab the point is in."
                (interactive (list))
                (let* ((tab (navigisto-current-tab))
                       (buffer (and tab (tab-buffer tab)))
                       (next (and tab (tab-close! tab))))
                  (if next
                    (begin
                      ;; Any window that showed the closed page shows the page
                      ;; that took its place, and then the tab that is read is
                      ;; the one the point is in.
                      (navigisto-replace-buffer! buffer (tab-buffer next))
                      (navigisto-select-tab! next)
                      (navigisto-message "Tab closed."))
                    (navigisto-message "This is the only tab."))))

(define-command (navigisto-next-tab)
                "Read the next tab of the tree."
                (interactive (list))
                (let ((tab (tab-next)))
                  (when tab
                    (navigisto-select-tab! tab)
                    (navigisto-message (format #f "~a" (tab-title tab))))))

(define-command (navigisto-previous-tab)
                "Read the tab before this one of the tree."
                (interactive (list))
                (let ((tab (tab-previous)))
                  (when tab
                    (navigisto-select-tab! tab)
                    (navigisto-message (format #f "~a" (tab-title tab))))))

(define-command (navigisto-select-tab tab)
                "Read the tab at the point of the panel of tabs."
                (interactive (list (navigisto-tab-index-at 0)))
                (when tab (navigisto-select-tab! tab)))

(define-command (navigisto-toggle-tabs)
                "Show the panel of tabs, or hide it."
                (interactive (list))
                (navigisto-message
                 (if (navigisto-tabs-visible!)
                   (begin (navigisto-tabs-visible! #f) "Tabs hidden.")
                   (begin (navigisto-tabs-visible! #t) "Tabs shown."))))

(define-command (navigisto-describe-tabs)
                "Say what the tree of tabs holds, in a *help* buffer."
                (interactive (list))
                (let* ((lines (tab-lines))
                       (written (map (lambda (line)
                                       (format #f "~a~a~a"
                                               (make-string (* 2 (cadr line)) #\space)
                                               (if (caddr line) "└─ " "├─ ")
                                               (tab-title (car line))))
                                     lines)))
                  (navigisto-show-buffer!
                   (navigisto-buffer-of-text
                    '*help*
                    (if (null? written)
                      "No tabs.\n"
                      (string-join written "\n"))))))

;;; ---- Showing another buffer -------------------------------------------------
;;;
;;; A buffer shown beside the page is a buffer, not a dialog: the frame splits,
;;; the new buffer takes the second window, and the page keeps the window the
;;; point is in.  `C-x o' moves between them, and the keys that read the page
;;; read the help.

(define (navigisto-buffer-of-text name text)
  "Return a buffer called NAME holding TEXT, with its point at its start."
  (let ((buffer (get-buffer-create name)))
    (buffer-erase buffer)
    (buffer-insert buffer text)
    (buffer-point! buffer 0)
    buffer))

(define* (navigisto-show-buffer! buffer #:key (select? #f))
  "Show BUFFER in a window of the frame beside the one the point is in.

The frame is split when it has one window, and the last window of it is the
one that shows BUFFER: a buffer that replaced the page would be a browser
that stopped reading in order to answer a question about reading."
  (let* ((frame (navigisto-frame))
         (tree (if (window-leaf? frame) (window-split frame 'vertical) frame))
         (windows (window-list tree))
         (target (car (reverse windows)))
         (shown (window-set-buffer target buffer)))
    (navigisto-frame! tree)
    (navigisto-window-replace! target shown)
    (when select?
      (navigisto-selected-window! shown))
    buffer))

;;; ---- Searching --------------------------------------------------------------
;;;
;;; A search is a prompt that moves the point: every character typed moves the
;;; point to the next place the text occurs, and the match is drawn in the
;;; `isearch' face.  The page stays where it is and the point travels through
;;; it, which is what makes searching feel like reading rather than like
;;; replacing the page with a list of results.

(define (navigisto-find-text buffer needle origin direction)
  "Return where NEEDLE next occurs in BUFFER, or #f when it does not.

The search starts at ORIGIN and carries on from the beginning of the buffer
when it runs off the end, because a person pressing `C-s' on the last line of
a page means the page and not the rest of nothing.  Case is ignored, the way
a page's own case is not something a person should have to spell."
  (let* ((text (string-downcase (buffer-text buffer)))
         (needle (string-downcase needle)))
    (define (last-match start)
      (let loop ((at (string-contains text needle start)) (last #f))
        (if at (loop (string-contains text needle (+ at 1)) at) last)))
    (cond ((string-empty? needle) #f)
          ((eq? direction 'backward)
           (or (last-match-or-before text needle origin)
             (last-match 0)))
          (else
            (or (string-contains text needle origin)
              (string-contains text needle 0))))))

(define (last-match-or-before text needle origin)
  "Return the last place NEEDLE occurs in TEXT before ORIGIN, or #f."
  (let loop ((at (string-contains text needle)) (last #f))
    (cond ((not at) last)
          ((< at origin) (loop (string-contains text needle (+ at 1)) at))
          (else last))))

(define (navigisto-search-step buffer origin direction line)
  "Move BUFFER's point to the next match of LINE from ORIGIN, and return LINE.

The origin is where the search started and not where the point is now: a
search that looked for its next match from its own last one would skip a
match every time a character was typed."
  (let ((needle (prompt-text line)))
    (if (string-empty? needle)
      (begin
        (buffer-point! buffer origin)
        (navigisto-highlight! #f)
        (navigisto-ensure-visible!))
      (let ((found (navigisto-find-text buffer needle origin direction)))
        (if found
          (begin
            (buffer-point! buffer found)
            (navigisto-highlight! (cons found (+ found (string-length needle))))
            (navigisto-ensure-visible!))
          (begin
            (buffer-point! buffer origin)
            (navigisto-highlight! #f)
            (navigisto-ensure-visible!)))))
    line))

(define (navigisto-search! direction)
  "Search the buffer the point is in, and leave the point where it found."
  (let ((buffer (navigisto-current-buffer)))
    (when buffer
      (let ((origin (buffer-point buffer)))
        (if (read-with-change
             (if (eq? direction 'backward)
               "I-search backward: "
               "I-search: ")
             (lambda (line)
               (navigisto-search-step buffer origin direction line)))
          (navigisto-message
           (format #f "~a" (or (buffer-local buffer 'navigisto-url "") "")))
          ;; A search that was quit is a search that did not happen.
          (begin
            (buffer-point! buffer origin)
            (navigisto-highlight! #f)
            (navigisto-ensure-visible!)))))))

(define-command (navigisto-search-forward)
                "Search the page forward as the text is typed."
                (interactive (list))
                (navigisto-search! 'forward))

(define-command (navigisto-search-backward)
                "Search the page backward as the text is typed."
                (interactive (list))
                (navigisto-search! 'backward))

;;; ---- Zooming ----------------------------------------------------------------

(define-command (navigisto-zoom-in)
                "Draw the page a point larger."
                (interactive (list))
                (navigisto-zoom! (+ (theme-font-size) 1)))

(define-command (navigisto-zoom-out)
                "Draw the page a point smaller."
                (interactive (list))
                (navigisto-zoom! (- (theme-font-size) 1)))

(define-command (navigisto-zoom-reset)
                "Draw the page at the size it is drawn at when it is not zoomed."
                (interactive (list))
                (navigisto-zoom! (theme-font-size-default)))

;;; ---- Bookmarks --------------------------------------------------------------
;;;
;;; A bookmark is a name and a URL, saved in the settings directory as a Scheme
;;; alist: a person's bookmarks are a file they can read and edit, which is
;;; what makes them theirs rather than the browser's.

(define *bookmarks* '())

(define (bookmarks-file)
  "Return the file the bookmarks are kept in."
  (string-append (config-directory) "/bookmarks.scm"))

(define (bookmarks-load!)
  "Read the bookmarks from the settings directory, and return them.

A bookmarks file that cannot be read is no bookmarks rather than an error: a
browser that refused to start because of a file a person edited by hand would
be a browser that punished them for editing it."
  (let ((file (bookmarks-file)))
    (set! *bookmarks*
          (if (file-readable? file)
            (catch #t
                   (lambda ()
                     (let ((written (call-with-input-file file read)))
                       (if (list? written) written '())))
                   (lambda (key . args) '()))
            '()))
    *bookmarks*))

(define (bookmarks-save!)
  "Write the bookmarks to the settings directory, and return them."
  (ensure-directory (config-directory))
  (call-with-output-file (bookmarks-file)
                         (lambda (port)
                           (write *bookmarks* port)
                           (newline port))
                         #:encoding "UTF-8")
  *bookmarks*)

(define (bookmark-add! name url)
  "Name URL as NAME, replacing a bookmark of that name, and return the list."
  (set! *bookmarks*
        (cons (cons name url)
              (remove (lambda (bookmark) (equal? (car bookmark) name))
                      *bookmarks*)))
  (bookmarks-save!))

(define (bookmark-url name)
  "Return the URL NAME was bookmarked as, or #f when it names nothing."
  (alist-ref *bookmarks* name #f))

(define (bookmarks-text)
  "Return the text of the bookmarks buffer, and the runs that make it a page.

Every URL on the list is a link, which is what makes a list of bookmarks a
page the browser can already read: `TAB' walks it and `RET' follows it."
  (let loop ((entries *bookmarks*) (text "") (runs '()))
    (if (null? entries)
      (list text (reverse runs))
      (let* ((name (format #f "~a" (car (car entries))))
             (url (format #f "~a" (cdr (car entries))))
             (name-start (string-length text))
             (url-start (+ name-start (string-length name) 3))
             (line (string-append name "\n  " url "\n\n")))
        (loop (cdr entries)
              (string-append text line)
              (cons (make-run url-start (+ url-start (string-length url))
                              #:face 'link
                              #:properties (list (cons 'navigisto-url url)))
                    (cons (make-run name-start (+ name-start (string-length name))
                                    #:face 'bold)
                          runs)))))))

(define-command (navigisto-bookmark-set name)
                "Read a name and bookmark the page it is read in."
                (interactive (list (read-string
                                    "Bookmark: "
                                    #:initial-input
                                    (or (navigisto-title) (navigisto-url) ""))))
                (let ((url (navigisto-url)))
                  (if (and url name (not (string-empty? name)))
                    (begin
                      (bookmark-add! name url)
                      (navigisto-message (format #f "Bookmarked ~a" name)))
                    (navigisto-message "There is no page to bookmark."))))

(define-command (navigisto-bookmark-jump name)
                "Read the name of a bookmark and browse the page it names."
                (interactive (list (completing-read
                                    "Jump to bookmark: "
                                    (map (lambda (bookmark)
                                           (format #f "~a" (car bookmark)))
                                         *bookmarks*))))
                (let ((url (and name (bookmark-url name))))
                  (if url
                    (browse-url url)
                    (navigisto-message (format #f "No bookmark named ~a." name)))))

(define-command (navigisto-list-bookmarks)
                "Show the bookmarks in a buffer beside the page."
                (interactive (list))
                (bookmarks-load!)
                (let* ((written (bookmarks-text))
                       (text (car written))
                       (runs (cadr written))
                       (buffer (get-buffer-create '*bookmarks*)))
                  (buffer-erase buffer)
                  (if (string-empty? text)
                    (buffer-insert buffer
                                   "No bookmarks yet.  \"C-x r m\" bookmarks a page.\n")
                    (buffer-insert-runs buffer text runs))
                  (buffer-point! buffer 0)
                  (navigisto-show-buffer! buffer)
                  (navigisto-message (format #f "~a bookmarks" (length *bookmarks*)))))

;;; ---- Help -------------------------------------------------------------------
;;;
;;; What a command does is written in its docstring, and what a key runs is
;;; written in a keymap: the help buffer is those two answers put in a buffer,
;;; which is why help is a page and not a dialog.

(define (navigisto-binding-keys)
  "Return every key sequence bound in the buffer's mode or in the global map."
  (let ((keys '())
        (buffer (navigisto-current-buffer)))
    (keymap-walk global-map
                 (lambda (sequence binding)
                   (set! keys (cons (key-description sequence) keys))))
    (let ((mode (and buffer (major-mode? (buffer-major-mode buffer)))))
      (when mode
        (keymap-walk (mode-keymap mode)
                     (lambda (sequence binding)
                       (set! keys (cons (key-description sequence) keys))))))
    (sort (delete-duplicates keys) string<?)))

(define-command (navigisto-describe-command name)
                "Read the name of a command and say what it does."
                (interactive (list (completing-read "Describe command: "
                                                    (command-names))))
                (let ((command (find-command (if (string? name)
                                               (string->symbol name)
                                               name))))
                  (if command
                    (navigisto-show-buffer!
                     (navigisto-buffer-of-text
                      '*help*
                      (format #f "~a~%~%~a~%"
                              (command-name command)
                              (describe-command (command-name command)))))
                    (navigisto-message (format #f "No command named ~a." name)))))

(define-command (navigisto-describe-key sequence)
                "Read a key sequence and say what it runs."
                (interactive (list (completing-read "Describe key: "
                                                    (navigisto-binding-keys))))
                (let ((binding (and sequence (navigisto-binding sequence))))
                  (cond ((keymap? binding)
                         (navigisto-show-buffer!
                          (navigisto-buffer-of-text
                           '*help*
                           (format #f "~a is a prefix key.~%~%" sequence))))
                        (binding
                          (navigisto-show-buffer!
                           (navigisto-buffer-of-text
                            '*help*
                            (format #f "~a runs ~a~%~%~a~%" sequence binding
                                    (catch #t
                                           (lambda ()
                                             (describe-command binding))
                                           (lambda (key . args) ""))))))
                        (else
                          (navigisto-message
                           (format #f "~a is not bound." sequence))))))

;;; ---- The keys every page is read with ----------------------------------------

(define (init-keys!)
  "Bind the browser's global keys, and return the keymap.

The page itself binds what a page is read with -- `B', `F', `g', `w'
and the rest -- and these are the keys that work wherever the point
is: quitting, opening a URL, switching an engine, running a command by
name, and moving through the page and between the frame's windows."
  (define-key! global-map (kbd "C-x C-c") 'navigisto-quit)
  (define-key! global-map (kbd "C-x C-f") 'navigisto-find-url)
  (define-key! global-map (kbd "C-x C-r") 'navigisto-find-file)
  (define-key! global-map (kbd "C-x b") 'navigisto-switch-engine)
  (define-key! global-map (kbd "C-h e") 'navigisto-describe-engine)
  (define-key! global-map (kbd "M-x") 'navigisto-execute-extended-command)
  ;; The page and the window it is drawn in: the keys Emacs moves with, so
  ;; a person who reads a page with the keyboard already knows them.
  (define-key! global-map (kbd "C-n") 'navigisto-next-line)
  (define-key! global-map (kbd "C-p") 'navigisto-previous-line)
  (define-key! global-map (kbd "C-f") 'navigisto-forward-char)
  (define-key! global-map (kbd "C-b") 'navigisto-backward-char)
  (define-key! global-map (kbd "<down>") 'navigisto-next-line)
  (define-key! global-map (kbd "<up>") 'navigisto-previous-line)
  (define-key! global-map (kbd "<right>") 'navigisto-forward-char)
  (define-key! global-map (kbd "<left>") 'navigisto-backward-char)
  (define-key! global-map (kbd "C-v") 'navigisto-scroll-forward)
  (define-key! global-map (kbd "M-v") 'navigisto-scroll-backward)
  (define-key! global-map (kbd "<next>") 'navigisto-scroll-forward)
  (define-key! global-map (kbd "<prior>") 'navigisto-scroll-backward)
  (define-key! global-map (kbd "C-l") 'navigisto-recenter)
  (define-key! global-map (kbd "M-<") 'navigisto-beginning-of-buffer)
  (define-key! global-map (kbd "M->") 'navigisto-end-of-buffer)
  ;; Searching, zooming, bookmarks and help: the keys Emacs puts them on, so
  ;; that a person who reads Emacs reads this browser without a table.
  (define-key! global-map (kbd "C-s") 'navigisto-search-forward)
  (define-key! global-map (kbd "C-r") 'navigisto-search-backward)
  (define-key! global-map (kbd "C-x C-=") 'navigisto-zoom-in)
  (define-key! global-map (kbd "C-x C--") 'navigisto-zoom-out)
  (define-key! global-map (kbd "C-x C-0") 'navigisto-zoom-reset)
  (define-key! global-map (kbd "C-x r m") 'navigisto-bookmark-set)
  (define-key! global-map (kbd "C-x r b") 'navigisto-bookmark-jump)
  (define-key! global-map (kbd "C-h f") 'navigisto-describe-command)
  (define-key! global-map (kbd "C-h k") 'navigisto-describe-key)
  ;; Tabs: the tree of pages, and the panel that draws it.
  (define-key! global-map (kbd "C-x t n") 'navigisto-new-tab)
  (define-key! global-map (kbd "C-x t k") 'navigisto-close-tab)
  (define-key! global-map (kbd "C-x t o") 'navigisto-next-tab)
  (define-key! global-map (kbd "C-x t p") 'navigisto-previous-tab)
  (define-key! global-map (kbd "C-x t c") 'navigisto-open-link-in-new-tab)
  (define-key! global-map (kbd "C-x t t") 'navigisto-toggle-tabs)
  (define-key! global-map (kbd "C-x C-b") 'navigisto-ibuffer)
  (define-key! global-map (kbd "C-x 2") 'navigisto-split-window-below)
  (define-key! global-map (kbd "C-x 3") 'navigisto-split-window-right)
  (define-key! global-map (kbd "C-x o") 'navigisto-other-window)
  (define-key! global-map (kbd "C-x 0") 'navigisto-delete-window)
  (define-key! global-map (kbd "C-x 1") 'navigisto-delete-other-windows)
  global-map)
