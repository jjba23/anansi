;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; The window: a frame of windows, a mode line under each, and an echo area
;;; under them all, drawn on the surface the Rust host owns.  What is drawn
;;; is a display list -- rectangles, runs of text with their faces resolved
;;; to colours, a caret, a scrollbar -- and what comes back is what a person
;;; did: a key, a click, a wheel, a resize.
;;;
;;; The list is built in cells and not in pixels because the browser's
;;; reader is a text reader: it wraps at a column and counts a link's place
;;; in a line by a character.  One monospace face makes a cell a rectangle
;;; that a column can be multiplied by, so the geometry the reader computes
;;; is the geometry that is drawn -- and the page looks the same whichever
;;; engine fetched it, because no engine drew any of it.
;;;
;;; Drawing a frame is a pure function of the browser's state, which is why
;;; a spec can read a frame without a window: `gui-ops' answers the entries a
;;; window would be told to paint, and nothing it calls needs a display.
;;;
;;; Keys are read one at a time and looked up in the page's keymap, which is
;;; what makes `C-x C-f' a prefix and not a command.  The window names them
;;; the way the keymaps already spell them -- `C-x', `M-x', `TAB',
;;; `<return>', `SPC', `DEL' -- so a keymap is a keymap in either world.

;;; Code:

(define-module (navigisto gui)
  #:use-module (ice-9 format)
  #:use-module (ice-9 match)
  #:use-module (navigisto browse)
  #:use-module (navigisto buffer)
  #:use-module (navigisto command)
  #:use-module (navigisto json)
  #:use-module (navigisto keymap)
  #:use-module (navigisto minibuffer)
  #:use-module (navigisto mode)
  #:use-module (navigisto prompt)
  #:use-module (navigisto tab)
  #:use-module (navigisto theme)
  #:use-module (navigisto util)
  #:use-module (navigisto window)
  #:use-module (navigisto wire)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (gui-run
            gui-open!
            gui-close!
            gui-call
            gui-event
            gui-next-event
            event-kind
            with-events
            gui-copy!
            gui-draw
            gui-ops
            gui-run-op
            gui-text-op
            gui-fill-op
            gui-caret-op
            gui-scrollbar-op
            gui-window-ops
            gui-mode-line-ops
            gui-echo-ops
            gui-page-area
            gui-panel-width
            gui-panel-first
            gui-tab-ops
            gui-select-tab-at!
            gui-completion-ops
            gui-line-pieces
            gui-caret-ops
            prompt-display
            gui-window-at
            gui-position-at
            gui-resize!
            gui-scroll!
            gui-click!
            gui-select-window-at!
            gui-zoom!
            gui-paste!
            gui-title!
            gui-loop
            gui-read-from-minibuffer))

;;; The frame is drawn in cells, and the window reports how many fit and how
;;; big one is: a resize is the window's answer and not the browser's guess.
(define *wire* #f)
(define *cols* 100)
(define *rows* 32)
(define *cell-width* 8.0)
(define *cell-height* 17.0)

;;; The title the window is wearing, so that a frame drawn every keystroke
;;; does not rename the window every keystroke.
(define *title* "")

;;; An event that arrived while an answer was being waited for: a resize
;;; during a drawing is a resize the loop handles on its next turn, and
;;; dropping it would leave the page wrapped at the size of a window that is
;;; no longer there.
(define *events* '())

;;; ---- The wire to the window -------------------------------------------------

(define (gui-call method params)
  "Send METHOD with PARAMS to the window, and answer `(ok . value)' or `(error . reason)'.

The window runs on the host's main thread and this runs on the browser's,
so the two are one conversation of numbered requests: an answer is matched
to the request that asked for it, and an event that arrives in between is
kept for the loop rather than taken for an answer."
  (let ((number (next-identifier!)))
    ((wire-write-line *wire*) (wire-request number method params))
    (let loop ()
      (let* ((line ((wire-read-line *wire*)))
             (message (and (string? line)
                        (not (string-empty? line))
                        (json-read line))))
        (cond ((not message) (cons #f "the window is closed"))
              ((json-ref* message 'event #f)
               (set! *events* (append *events* (list message)))
               (loop))
              ((equal? number (json-ref* message 'id #f))
               (if (eq? #t (json-ref* message 'ok #f))
                 (cons #t (json-ref* message 'value #f))
                 (cons #f (json-ref* message 'error "the window gave no reason"))))
              (else (loop)))))))

(define* (gui-open! #:key (cols 100) (rows 32))
  "Open the window, and return what it says about the cells it was given.

The window is told the face and the colours and answers the size of a cell,
because a page wrapped to a width the window does not have would be a page
with a line hanging off its edge."
  (set! *events* '())
  (set! *wire* (wire-open-pipe))
  (let ((reply (gui-call "gui-open"
                         (list (cons 'cols cols)
                               (cons 'rows rows)
                               (cons 'title "navigisto")
                               (cons 'font (theme-font))
                               (cons 'size (theme-font-size))
                               (cons 'background (theme-border))
                               (cons 'foreground (theme-foreground))))))
    (unless (car reply)
      (let ((reason (cdr reply)))
        (gui-close!)
        ;; A computer with no display is a browser that says so: a person who
        ;; is told why can run `--render', and a person shown a backtrace
        ;; cannot tell what failed.
        (throw 'navigisto-no-window reason)))
    (let ((value (cdr reply)))
      (set! *cols* (or (json-ref* value 'cols cols) cols))
      (set! *rows* (or (json-ref* value 'rows rows) rows))
      (set! *cell-width* (or (json-ref* value 'cell_width *cell-width*)
                           *cell-width*))
      (set! *cell-height* (or (json-ref* value 'cell_height *cell-height*)
                            *cell-height*))
      (navigisto-width! (max 1 (- *cols* 1)))
      (navigisto-height! *rows*)
      (*clipboard-writer* gui-copy!)
      (*minibuffer-reader* gui-read-from-minibuffer)
      (*zoom-writer* gui-zoom!)
      value)))

(define (gui-close!)
  "Close the window and the wire it is spoken to on, and return #f."
  (when *wire*
    (catch #t
           (lambda () (gui-call "gui-close" '()))
           (lambda (key . args) #f))
    (wire-close! *wire*)
    (set! *wire* #f))
  (*clipboard-writer* #f)
  (*minibuffer-reader* #f)
  (*zoom-writer* #f)
  #f)

(define (gui-copy! text)
  "Put TEXT on the clipboard a person pastes from, and return it."
  (when (and *wire* text)
    (gui-call "gui-clipboard-set" (list (cons 'text text))))
  text)

(define (gui-event)
  "Return the next thing a person did, or #f when the window is gone."
  (cond ((pair? *events*)
         (let ((event (car *events*)))
           (set! *events* (cdr *events*))
           event))
        ((not *wire*) #f)
        (else
          (let ((line ((wire-read-line *wire*))))
            (if (or (not (string? line)) (string-empty? line))
              #f
              (let ((message (json-read line)))
                (if (json-ref* message 'event #f)
                  message
                  (gui-event))))))))

;;; Where the loop gets what a person did is a parameter, because the loop
;;; is the browser's policy about keys and resizes and the window is only
;;; where the events come from: a spec can drive the whole loop -- a prefix
;;; key, a minibuffer, a resize, a quit -- without a display.
(define *event-source* (make-parameter gui-event))

(define (gui-next-event)
  "Return the next event the browser is being driven with, or #f at its end."
  ((*event-source*)))

(define (event-kind event)
  "Return what kind of thing EVENT is, as a symbol, or #f when it is nothing.

The wire spells a kind as a string because JSON has no symbols, and the loop
names it as a symbol because a symbol is what a `case' can compare without a
string allocation at every keystroke."
  (and event
    (let ((kind (json-ref* event 'event #f)))
      (and (string? kind) (string->symbol kind)))))

(define (with-events events thunk)
  "Call THUNK with EVENTS as what a person did, and return what it returned.

This is how a spec drives the browser without a window: the events are the
ones the window would have sent, in the order it would have sent them, and
an event after the last one is a window that was closed."
  (parameterize ((*event-source* (let ((remaining events))
                                   (lambda ()
                                     (if (null? remaining)
                                       #f
                                       (let ((event (car remaining)))
                                         (set! remaining (cdr remaining))
                                         event))))))
    (thunk)))

;;; ---- The display list -------------------------------------------------------

(define* (gui-run-op text face #:optional (background? #t))
  "Return TEXT drawn in FACE as one run of a line.

A run carries the colour it is drawn in rather than the name of a face,
because the window knows a colour and not a theme: what a link looks like is
the browser's decision and is made before anything is drawn."
  (let* ((style (theme-face-style face))
         (foreground (alist-ref style 'foreground (theme-foreground)))
         (behind (alist-ref style 'background #f)))
    (append
     (list (cons 'text text) (cons 'foreground foreground))
     (if (and background? behind (not (string=? behind (theme-background))))
       (list (cons 'background behind))
       '())
     (if (alist-ref style 'bold #f) (list (cons 'bold #t)) '())
     (if (alist-ref style 'italic #f) (list (cons 'italic #t)) '())
     (if (alist-ref style 'underline #f) (list (cons 'underline #t)) '())
     (if (alist-ref style 'strike-through #f) (list (cons 'strike #t)) '()))))

(define* (gui-text-op col row pieces #:optional (background? #t))
  "Return the entry that draws PIECES, each `(text face)', at COL and ROW."
  (list (cons 'kind "text")
        (cons 'col col)
        (cons 'row row)
        (cons 'runs (list->vector
                     (map (lambda (piece)
                            (gui-run-op (car piece) (cadr piece) background?))
                          pieces)))))

(define (gui-fill-op col row cols rows color)
  "Return the entry that fills COLS by ROWS cells at COL and ROW with COLOR."
  (list (cons 'kind "fill")
        (cons 'col col)
        (cons 'row row)
        (cons 'cols cols)
        (cons 'rows rows)
        (cons 'color color)))

(define (gui-caret-op col row)
  "Return the entry that draws the caret in the cell at COL and ROW."
  (list (cons 'kind "caret")
        (cons 'col col)
        (cons 'row row)
        (cons 'color (or (theme-color 'cursor) (theme-foreground)))))

(define (gui-scrollbar-op col rows buffer window)
  "Return the entry that draws a scrollbar for WINDOW of BUFFER in COLUMN.

The bar is the window's, and the frame draws only the window the point is
in: a frame of four windows with four scrollbars would be a page a person
could not tell which part of it they were reading."
  (let ((total (buffer-line-number buffer (buffer-length buffer)))
        (visible (window-visible-lines window (+ rows 1))))
    (list (cons 'kind "scrollbar")
          (cons 'col col)
          (cons 'rows rows)
          (cons 'total total)
          (cons 'start (max 0 (- (window-start window) 1)))
          (cons 'visible visible)
          (cons 'color (or (theme-color 'slider) (theme-border)))
          (cons 'track (or (theme-color 'slider-track) (theme-background))))))

(define (gui-run-pieces run text highlight)
  "Return the pieces TEXT is drawn as: what a search found, and what is around it.

A match is a face like any other, so highlighting one is a change of face and
not a second kind of drawing: the run is cut where the match begins and where
it ends, and the stretch between is drawn in `isearch'."
  (if highlight
    (let* ((from (run-start run))
           (to (+ from (string-length text)))
           (start (max from (car highlight)))
           (end (min to (cdr highlight))))
      (if (>= start end)
        (list (list text (run-face run)))
        (let ((head (substring text 0 (- start from)))
              (middle (substring text (- start from) (- end from)))
              (tail (substring text (- end from) (string-length text))))
          (append (if (string-empty? head) '() (list (list head (run-face run))))
                  (list (list middle 'isearch))
                  (if (string-empty? tail) '()
                    (list (list tail (run-face run))))))))
    (list (list text (run-face run)))))

(define (gui-line-pieces buffer position width)
  "Return the `(text face)' pieces of the line holding POSITION, cut to WIDTH.

The line is read from the buffer's runs rather than from its text, which is
what keeps a link a link: the face on a stretch of a page is the page's, and
the reader put it there before the window was told anything.  What a search
found is cut out of those runs the same way, so a match inside a link is a
match drawn as a match."
  (let ((highlight (navigisto-highlight)))
    (let loop ((runs (buffer-runs-in buffer
                                     (buffer-line-start buffer position)
                                     (buffer-line-end buffer position)))
               (remaining width)
               (pieces '()))
      (if (or (null? runs) (<= remaining 0))
        (reverse pieces)
        (let* ((run (car runs))
               (text (truncate-string
                      (string-replace-all
                       (buffer-substring buffer (run-start run) (run-end run))
                       "\t" "        ")
                      remaining)))
          (loop (cdr runs)
                (- remaining (string-length text))
                (if (string-empty? text)
                  pieces
                  (append (reverse (gui-run-pieces run text highlight))
                          pieces))))))))

(define (gui-caret-ops window x y width height)
  "Return the entry that draws WINDOW's caret, when the point is in view."
  (let* ((buffer (window-buffer window))
         (point (buffer-point buffer))
         (line (buffer-line-number buffer point))
         (row (- line (window-start window)))
         (column (- point (buffer-line-start buffer point))))
    (if (and (>= row 0)
          (< row (window-visible-lines window height)))
      (list (gui-caret-op (+ x (max 0 (min column width))) (+ y row)))
      '())))

(define* (gui-window-ops window x y width height #:key (selected #f))
  "Return the entries that draw WINDOW inside X, Y, WIDTH and HEIGHT.

The lines are drawn one at a time from the window's own start, and the
window's mode line is the last of its rows: a window is a rectangle that
shows part of a page and says which part, which is the whole of what a
window is."
  (let* ((buffer (window-buffer window))
         (visible (window-visible-lines window height))
         (start (window-start window)))
    (let loop ((line 0)
               (position (buffer-goto-line buffer start))
               (ops (list (gui-fill-op x y width height (theme-background)))))
      (if (or (>= line visible) (>= position (buffer-length buffer)))
        (reverse (if selected
                   (append (gui-caret-ops window x y width height) ops)
                   ops))
        (let ((end (buffer-line-end buffer position)))
          (loop (+ line 1)
                (+ end 1)
                (cons (gui-text-op x (+ y line)
                                   (gui-line-pieces buffer position width))
                      ops)))))))

(define* (gui-mode-line-ops window x y width #:key (selected #f))
  "Return the entries that draw WINDOW's mode line at X and Y.

A mode line is filled rather than written: the selected window's is a bar
of its own colour, and the others are the page's own, which is how a person
tells which window a key is about to act on."
  (let* ((buffer (window-buffer window))
         (face (if selected 'mode-line 'mode-line-inactive))
         (style (theme-face-style face))
         (background (alist-ref style 'background (theme-background)))
         (pieces (let loop ((pieces (mode-line buffer)) (remaining width)
                            (kept '()))
                   (if (or (null? pieces) (<= remaining 0))
                     (reverse kept)
                     (let* ((piece (car pieces))
                            (text (truncate-string (car piece) remaining)))
                       (loop (cdr pieces)
                             (- remaining (string-length text))
                             (cons (list text (cadr piece)) kept)))))))
    (list (gui-fill-op x y width 1 background)
          (gui-text-op x y pieces #f))))

(define* (gui-echo-ops row cols message #:optional (minibuffer #f))
  "Return the entries that draw the echo area at ROW.

The echo area is where a page says what it is doing, and it is where the
minibuffer is asked: one line, at the bottom, drawn over whatever the page
was, which is what makes a prompt part of the frame rather than a dialog on
top of it."
  (if minibuffer
    (let* ((prompt (alist-ref minibuffer 'prompt "M-x "))
           (text (alist-ref minibuffer 'text ""))
           (point (alist-ref minibuffer 'point (string-length text))))
      (list (gui-text-op 0 row (list (list prompt 'minibuffer-prompt)
                                     (list " " 'default)
                                     (list text 'default)))
            (gui-caret-op (min (+ (string-length prompt) 1 point)
                               (max 0 (- cols 1)))
                          row)))
    (list (gui-text-op 0 row (list (list (or message "") 'default))))))

(define (prompt-display line)
  "Return what the echo area draws for LINE, which is the prompt being asked."
  (list (cons 'prompt (prompt-prompt line))
        (cons 'text (prompt-text line))
        (cons 'point (prompt-point line))
        (cons 'collection (prompt-collection line))))

(define (minibuffer-line line)
  "Return the line the minibuffer alist LINE describes, as a prompt record."
  (make-prompt (alist-ref line 'prompt "M-x ")
               #:initial (alist-ref line 'text "")
               #:collection (alist-ref line 'collection '())))

(define (gui-completion-ops cols page-rows minibuffer)
  "Return a popup of the choices a minibuffer is asking between.

The choices are drawn over the bottom of the page rather than in a window of
their own, because a prompt is a question about the frame and not a buffer:
a completions window would take the page away to answer what the page was
still being read for."
  (let* ((line (minibuffer-line minibuffer))
         (collection (prompt-collection line))
         (matches (if (prompt-empty? line) '() (prompt-matches line)))
         (room (min 6 (length matches) (max 0 (- page-rows 2)))))
    (if (zero? room)
      '()
      (let* ((shown (take matches room))
             (top (max 0 (- page-rows room 1)))
             (style (theme-face-style 'mode-line))
             (background (alist-ref style 'background (theme-background))))
        (append
         (list (gui-fill-op 0 top cols (+ room 1) background)
               (gui-text-op 1 top
                            (list (list (format #f "~a of ~a"
                                                (length matches)
                                                (length collection))
                                        'mode-line))))
         (append-map (lambda (match index)
                       (list (gui-text-op 1 (+ top index 1)
                                          (list (list (truncate-string
                                                       match (- cols 3))
                                                      'mode-line)))))
                     shown (iota room)))))))

;;; ---- The panel of tabs ------------------------------------------------------
;;;
;;; The tree of tabs is drawn down the left of the frame, one row to a tab, a
;;; branch to a child.  A person with forty tabs reads the dozen around the one
;;; they are in, so the panel is a window on the tree and not the whole tree:
;;; the tabs are the reading and the panel is what is visible of it.

(define (gui-panel-width cols)
  "Return how many columns the panel of tabs takes, 0 when it is not shown.

The page keeps at least twenty-four columns: a panel that squeezed the page
into a column would be a panel a person had to turn off to read."
  (if (navigisto-tabs-visible)
    (max 0 (min (navigisto-tab-width) (- cols 24)))
    0))

(define (gui-panel-first rows)
  "Return the first tab the panel shows, keeping the current tab in view."
  (let* ((lines (tab-lines))
         (visible (max 1 rows))
         (current (or (tab-index (navigisto-current-tab)) 0)))
    (max 0 (min (- current (quotient visible 2))
                (max 0 (- (length lines) visible))))))

(define* (gui-tab-ops #:key (panel-width 24) (rows 24))
  "Return the entries that draw the panel of tabs, PANEL-WIDTH by ROWS.

The row of the tab being read is filled rather than written, the way a mode
line is: a tree of tabs with no mark on the one that is open is a tree a
person has to guess about."
  (let* ((lines (tab-lines))
         (visible (max 1 rows))
         (first (gui-panel-first visible))
         (rest (drop lines (min first (length lines))))
         (shown (take rest (min visible (length rest))))
         (current (navigisto-current-tab))
         (background (or (alist-ref (theme-face-style 'default) 'background #f)
                       (theme-background)))
         (chosen (or (alist-ref (theme-face-style 'mode-line) 'background #f)
                   (theme-border)))
         (dark (mix-color background (theme-foreground) 0.12)))
    (append
     (list (gui-fill-op 0 0 panel-width rows dark))
     (append-map
      (lambda (line index)
        (let* ((tab (car line))
               (depth (cadr line))
               (last? (caddr line))
               (branch (string-append (make-string (* 2 depth) #\space)
                                      (if last? "└─" "├─")))
               (title (truncate-string (tab-title tab)
                                       (max 1 (- panel-width (string-length branch) 1))))
               (text (pad-string (format #f "~a ~a" branch title) panel-width)))
          (if (eq? tab current)
            (list (gui-fill-op 0 index panel-width 1 chosen)
                  (gui-text-op 0 index (list (list text 'mode-line)) #f))
            (list (gui-text-op 0 index (list (list text 'default)))))))
      shown (iota (length shown))))))

(define* (gui-ops #:key
                  (frame (navigisto-frame))
                  (cols *cols*)
                  (rows *rows*)
                  (message (navigisto-message))
                  (minibuffer #f)
                  (selected (navigisto-selected-window)))
  "Return what FRAME is drawn as, COLS by ROWS cells, as a vector of entries.

The frame's own background is the colour of a separator, and every window
fills its rectangle with the page's: what is left unpainted is the line
between two windows, which is the one thing a frame has that a page does
not."
  (let* ((panel (gui-panel-width cols))
         (page-x (if (> panel 0) (+ panel 1) 0))
         (page-width (max 1 (- cols 1 page-x)))
         (page-height (max 1 (- rows 2)))
         (windows (window-list frame))
         (rectangles (window-layout frame page-x 0 page-width page-height))
         (buffer (and selected (window-buffer selected))))
    (list->vector
     (append
      (if (> panel 0)
        (append (gui-tab-ops #:panel-width panel #:rows page-height)
                ;; The column between the panel and the page is the frame's
                ;; own colour, which is what separates two readings that are
                ;; not the same reading.
                (list (gui-fill-op panel 0 1 page-height (theme-border))))
        '())
      (append-map
       (lambda (window rectangle)
         (match rectangle
           ((drawn x y width height)
            (append (gui-window-ops drawn x y width height
                                    #:selected (eq? drawn selected))
                    (gui-mode-line-ops drawn x (+ y (- height 1)) width
                                       #:selected (eq? drawn selected))))))
       windows rectangles)
      (list (gui-fill-op 0 (- rows 1) cols 1 (theme-background)))
      (if buffer
        (list (gui-scrollbar-op (- cols 1) page-height buffer selected))
        '())
      (gui-echo-ops (- rows 1) cols message minibuffer)
      (if minibuffer
        (gui-completion-ops cols page-height minibuffer)
        '())))))

(define (gui-title!)
  "Put the page's title on the window, when it has changed.

A window called `navigisto' is a window a person cannot tell from another
one, and a window renamed on every keystroke is a window the compositor
redraws on every keystroke: so the title is written once per page."
  (let* ((title (navigisto-title))
         (written (if (and title (not (string-empty? title)))
                    (format #f "~a — navigisto" title)
                    "navigisto")))
    (when (and *wire* (not (string=? written *title*)))
      (set! *title* written)
      (gui-call "gui-title" (list (cons 'title written))))
    written))

(define* (gui-draw #:key (minibuffer #f))
  "Draw the frame in the window, and return the entries it was drawn with."
  (gui-title!)
  (let ((ops (gui-ops #:minibuffer minibuffer)))
    (when *wire*
      (gui-call "gui-draw"
                (list (cons 'background (theme-border))
                      (cons 'foreground (theme-foreground))
                      (cons 'ops ops))))
    ops))

;;; ---- What a person did ------------------------------------------------------

(define (gui-resize! cols rows)
  "Make the frame COLS by ROWS, and read the page again if it wraps otherwise.

A page is wrapped to the width it is drawn at, so a window made narrower is
a page read again at that width: the source is kept in the buffer, and
fetching it again to lay it out again would be a request to a server for a
page that had not changed."
  (let* ((cols (max 20 cols))
         (rows (max 4 rows))
         (width (max 1 (- cols 1))))
    (set! *cols* cols)
    (set! *rows* rows)
    (navigisto-height! rows)
    (unless (= width (navigisto-width))
      (navigisto-width! width)
      (navigisto-refit!))))

(define (gui-page-area)
  "Return `(x width height)': where the page is drawn, and how big it is.

The panel of tabs is the frame's and the page is what is left of it: one
place computes that, so a click, a wheel and the drawing cannot disagree
about where the page starts."
  (let ((panel (gui-panel-width *cols*)))
    (list (if (> panel 0) (+ panel 1) 0)
          (max 1 (- *cols* 1 (if (> panel 0) (+ panel 1) 0)))
          (max 1 (- *rows* 2)))))

(define (gui-select-window-at! col row)
  "Make the window at COL and ROW the one a command acts on, and return it.

A frame of four windows has four pages in it, and a wheel that scrolled the
window the point happened to be in would be a wheel that moved a page the
person was not looking at."
  (let* ((frame (navigisto-frame))
         (area (gui-page-area))
         (rectangles (window-layout frame (car area) 0
                                    (cadr area)
                                    (caddr area)))
         (hit (gui-window-at rectangles col row)))
    (when hit
      (navigisto-selected-window! (car hit)))
    (and hit (car hit))))

(define (gui-zoom! size)
  "Measure the page's face again at SIZE points, and read the page at its width.

The host measures a cell and answers the cells the window has afterwards, and
a page whose width changed is a page read again: zooming is a layout, and a
layout is not a fetch."
  (let ((reply (and *wire*
                 (gui-call "gui-font"
                           (list (cons 'font (theme-font))
                                 (cons 'size size))))))
    (when (and reply (car reply))
      (let ((value (cdr reply)))
        (set! *cols* (or (json-ref* value 'cols *cols*) *cols*))
        (set! *rows* (or (json-ref* value 'rows *rows*) *rows*))
        (set! *cell-width* (or (json-ref* value 'cell_width *cell-width*)
                             *cell-width*))
        (set! *cell-height* (or (json-ref* value 'cell_height *cell-height*)
                              *cell-height*))
        (navigisto-height! *rows*)
        (let ((width (max 1 (- *cols* 1))))
          (unless (= width (navigisto-width))
            (navigisto-width! width)
            (navigisto-refit!)))))
    size))

(define (gui-paste!)
  "Ask the window for what the clipboard holds, which arrives as an event."
  (when *wire*
    (gui-call "gui-paste" '()))
  #t)

(define (gui-scroll! dy)
  "Scroll the page by DY wheel notches, three lines to a notch."
  (let* ((notches (max 1 (inexact->exact (round (abs dy)))))
         (lines (* 3 notches)))
    (navigisto-scroll! (if (< dy 0) (- lines) lines))))

(define (gui-window-at rectangles col row)
  "Return `(window x y width height)' for the cell COL and ROW falls in, or #f."
  (find (lambda (rectangle)
          (match rectangle
            ((window x y width height)
             (and (>= col x) (< col (+ x width))
               (>= row y) (< row (+ y height))))))
        rectangles))

(define (gui-position-at buffer window x y col row)
  "Return the position in BUFFER a click at COL and ROW of WINDOW names.

A click names a cell on the screen and a reader needs a character of the
page: the cell is a line of the window's and a column of that line, and a
column past the end of the line is the line's own end rather than the line
after it."
  (let* ((line (+ (window-start window) (- row y)))
         (start (buffer-goto-line buffer (max 1 line)))
         (end (buffer-line-end buffer start)))
    (min (+ start (max 0 (- col x))) end)))

(define (gui-point-at! col row)
  "Put the point where COL and ROW of the page were clicked, and follow a link.

Clicking a link opens it, which is what a person who clicked a link meant;
clicking anywhere else puts the point there, which is what a person who
clicked a word meant."
  (let* ((frame (navigisto-frame))
         (area (gui-page-area))
         (rectangles (window-layout frame (car area) 0
                                    (cadr area)
                                    (caddr area)))
         (hit (gui-window-at rectangles col row)))
    (when hit
      (match hit
        ((window x y width height)
         (let* ((buffer (window-buffer window))
                (position (gui-position-at buffer window x y col row))
                (line (buffer-line-number buffer position))
                (column (- position (buffer-line-start buffer position)))
                (url (buffer-property-at buffer position 'navigisto-url)))
           (navigisto-selected-window! window)
           (command-execute 'navigisto-set-point-at line column)
           (navigisto-ensure-visible!)
           (when url (browse-url url))
           url))))))

(define (gui-select-tab-at! row)
  "Make the tab the panel draws at ROW the one that is read, and return it.

The panel is a list of the tree, so a row of it is a tab: a click is the same
thing as the key that reads it, and the panel is not a second way of choosing
a tab that could choose a different one."
  (let* ((first (gui-panel-first (max 1 (- *rows* 2))))
         (tab (navigisto-tab-index-at (+ row first))))
    (when tab
      (command-execute 'navigisto-select-tab tab))
    (and tab (tab-current))))

(define (gui-click! event)
  "Do what a click at COL and ROW asks for: read a tab, the page, or its place.

A click on the panel is a click on a tab, a click on the scrollbar is a click
on the page's place in the window, and a click anywhere else is a click on a
character of it."
  (let ((col (json-ref* event 'col 0))
        (row (json-ref* event 'row 0))
        (button (json-ref* event 'button 1))
        (panel (gui-panel-width *cols*)))
    (cond ((not (equal? button 1)) #f)
          ((and (> panel 0) (< col panel))
           (gui-select-tab-at! row))
          ((>= col (- *cols* 1))
           (command-execute 'navigisto-scroll-to-row
                            (max 0 (min row (- *rows* 3)))))
          (else (gui-point-at! col row)))))

(define (gui-loop)
  "Draw the frame and do what a person asks until they quit, and return why."
  (let loop ((sequence '()))
    (gui-draw)
    (let* ((event (gui-next-event))
           (kind (event-kind event)))
      (cond ((not event) 'quit)
            ((eq? kind 'close) 'quit)
            ((eq? kind 'resize)
             (gui-resize! (json-ref* event 'cols *cols*)
                          (json-ref* event 'rows *rows*))
             (loop '()))
            ((eq? kind 'scroll)
             (let ((col (json-ref* event 'col -1))
                   (dy (json-ref* event 'dy 0))
                   (panel (gui-panel-width *cols*)))
               (if (and (> panel 0) (>= col 0) (< col panel))
                 ;; The wheel over the panel walks the tree rather than
                 ;; scrolling it: a list of tabs that only moved up and down
                 ;; would make a person hunt for the tab they wanted.
                 (command-execute (if (< dy 0)
                                    'navigisto-previous-tab
                                    'navigisto-next-tab))
                 (begin
                   (gui-select-window-at! col (json-ref* event 'row -1))
                   (gui-scroll! dy))))
             (loop sequence))
            ((eq? kind 'mouse)
             (gui-click! event)
             (loop '()))
            ((eq? kind 'key)
             (let* ((key (json-ref* event 'key ""))
                    (sequence (append sequence (list key)))
                    (binding (navigisto-binding sequence)))
               (cond ((keymap? binding)
                      ;; A prefix key says it is waiting, which is what makes
                      ;; `C-x' a key a person can see rather than a key that
                      ;; did nothing.
                      (navigisto-message
                       (format #f "~a-" (key-description sequence)))
                      (loop sequence))
                     ((not binding)
                      (navigisto-message
                       (format #f "~a is not bound." (key-description sequence)))
                      (loop '()))
                     (else
                       ;; What a search found stays lit until the next command
                       ;; that is not a search, the way a match a person is
                       ;; looking at is not one they have to remember.
                       (unless (memq binding '(navigisto-search-forward
                                               navigisto-search-backward))
                         (navigisto-highlight! #f))
                       (navigisto-message "")
                       (let ((outcome (catch #t
                                             (lambda ()
                                               (call-interactively binding)
                                               'done)
                                             (lambda (tag . args)
                                               (if (eq? tag 'navigisto-quit)
                                                 'quit
                                                 (begin
                                                   ;; A command that failed is
                                                   ;; a browser that says why
                                                   ;; and carries on: a
                                                   ;; backtrace would take the
                                                   ;; page away.
                                                   (navigisto-message
                                                    (describe-error tag args))
                                                   'done))))))
                         (if (eq? outcome 'quit) 'quit (loop '())))))))
            (else (loop sequence))))))

;;; ---- The minibuffer ---------------------------------------------------------
;;;
;;; Reading a line is a loop inside the loop: the frame keeps being drawn
;;; while the line is typed, so a prompt is a line of the frame and not a
;;; question the browser stopped to ask in a terminal.

(define* (gui-read-from-minibuffer prompt
                                   #:key
                                   (initial-input "")
                                   (history #f)
                                   (default #f)
                                   (collection #f)
                                   (require-match #f)
                                   (on-change #f))
  "Ask PROMPT in the minibuffer, and return what was typed, or #f on quit.

A person who quits -- `C-g', or `escape', or a window that was closed --
answers #f, and the command that asked is not run: an empty answer is a
person who pressed `RET', which is an answer.

The line itself is `(navigisto prompt)': this draws it, reads the keys that
edit it and asks ON-CHANGE after every edit, which is what makes a search a
prompt rather than a command that asks and then looks."
  (let loop ((line (make-prompt prompt
                                #:initial initial-input
                                #:collection (or collection '())
                                #:default default
                                #:require-match require-match))
             (done #f)
             (answer #f))
    (if done
      answer
      (let* ((asked (if on-change (on-change line) line))
             (event (begin
                      (gui-draw #:minibuffer (prompt-display asked))
                      (gui-next-event)))
             (kind (event-kind event))
             (key (and (eq? kind 'key) (json-ref* event 'key "")))
             (pasted (and (eq? kind 'paste) (json-ref* event 'text ""))))
        (cond ((not event) (loop asked #t #f))
              ((eq? kind 'close) (loop asked #t #f))
              ((eq? kind 'resize)
               (gui-resize! (json-ref* event 'cols *cols*)
                            (json-ref* event 'rows *rows*))
               (loop asked #f answer))
              ;; A paste is a request and an event: the window answers when
              ;; the clipboard does, and the line takes it then.
              ((eq? kind 'paste)
               (loop (if (string-empty? pasted)
                       asked
                       (prompt-insert asked pasted))
                     #f answer))
              ((not key) (loop asked #f answer))
              ((string=? key "<return>") (loop asked #t (prompt-answer asked)))
              ((or (string=? key "C-g") (string=? key "escape"))
               (loop asked #t #f))
              ((string=? key "DEL") (loop (prompt-delete-backward asked) #f answer))
              ((string=? key "<delete>")
               (loop (prompt-delete-forward asked) #f answer))
              ((string=? key "<left>") (loop (prompt-move asked -1) #f answer))
              ((string=? key "<right>") (loop (prompt-move asked 1) #f answer))
              ((string=? key "<home>") (loop (prompt-beginning asked) #f answer))
              ((string=? key "<end>") (loop (prompt-end asked) #f answer))
              ((string=? key "TAB") (loop (prompt-complete asked) #f answer))
              ((string=? key "C-y")
               (gui-paste!)
               (loop asked #f answer))
              ((= 1 (string-length key))
               (loop (prompt-insert asked key) #f answer))
              (else (loop asked #f answer)))))))

;;; ---- Running the browser ----------------------------------------------------

(define* (gui-run #:key (url #f))
  "Open the window, browse URL when it was given, and read keys until quit.

The frame is drawn before the first page is fetched, because an engine takes
a moment and a window with nothing in it for a moment is a window a person
thinks is broken."
  (gui-open!)
  (dynamic-wind
    (lambda () #t)
    (lambda ()
      (gui-draw)
      (when url (browse-url url))
      (gui-loop))
    (lambda () (gui-close!))))
