;; anansi -- the core's frame record, spec for `(anansi frame)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec of M1-01's layout: a frame is the split tree one tab shows, its root
;; is a leaf or a split of two children, and `frame-layout' answers where each leaf
;; sits (README.md, the object model and the tabs).
;;
;; The properties are about *geometry and focus*, because those are the two things
;; the host is told and therefore the two things that can be wrong without anybody
;; noticing: a rectangle that leaves a one-pixel seam, a split whose children do
;; not sum to the frame, a `C-x o' that walks the panes in an order nobody expects
;; or that forgets to unfocus the window it left.  So the arithmetic is asserted on
;; exact numbers, including odd sizes, and the *partition* is asserted as a
;; property -- the areas of the leaves sum to the area of the frame -- rather than
;; only as one expected list.
;;
;; No socket, no thread, no display: a frame is a value and these are values.

(define-module (veritas unit frame)
  #:use-module (veritas veritas)
  #:use-module (anansi buffer)
  #:use-module (anansi window)
  #:use-module (anansi frame)
  #:use-module ((anansi find)
                #:select (make-find-state find-apply-report))
  #:use-module (srfi srfi-1)
  #:export (spec))

;; ====== Tools ======

;; The sentence of the `frame-error' THUNK raised, or `#f' when it raised none.
;; `scm-error' throws a format string and its arguments, so the sentence a user
;; reads is what the properties match against.
(define (refusal-message thunk)
  (catch 'frame-error
         (lambda () (thunk) #f)
         (lambda (key subr message arguments data)
           (apply format #f message arguments))))

;; The rectangle of WINDOW in LAYOUT, as `(x y width height)`, or `#f`.
;;
;; The lookup is `eq?' and not `assoc', deliberately: two panes showing the same
;; buffer at the same anchor are `equal?' to each other, and a lookup that
;; compared their contents would answer with the neighbour's rectangle.
(define (rect-of layout window)
  (let ((entry (find (lambda (leaf) (eq? (car leaf) window)) layout)))
    (and entry (cdr entry))))

;; The area of the rectangle in `(x y width height)` form.
(define (rect-area rect)
  (* (list-ref rect 2) (list-ref rect 3)))

;; The area every leaf of LAYOUT covers, added up.
(define (layout-area layout)
  (reduce + 0 (map (lambda (entry) (rect-area (cdr entry))) layout)))

;; The area of the whole frame.
(define (frame-area frame)
  (let ((size (frame-size frame)))
    (* (car size) (cdr size))))

;; A buffer with a URL and a title, so that a mode line has something to say.
(define (example-buffer)
  (make-buffer #:id "b1"
               #:url "https://example.org/"
               #:title "Example Domain"
               #:load-state 'finished))

;; A frame of WIDTH by HEIGHT whose one pane shows a page.
(define* (frame-showing #:key (width 1280) (height 800))
  (make-frame #:window (make-window #:buffer (example-buffer))
              #:width width
              #:height height))

;; ====== The suite ======

(define frame-suite
  (suite "a frame is the split tree one tab shows"
    (test "a new frame has one focused window that fills it"
      (let* ((buffer (example-buffer))
             (window (make-window #:buffer buffer))
             (frame (make-frame #:window window #:width 1280 #:height 800)))
        (assert-true (frame-record? frame)
          #:name "make-frame returns a frame")
        (assert-equal #:expect (cons 1280 800)
          #:got (frame-size frame)
          #:name "the size is the pair a caller asked for")
        (assert-equal #:expect (list window)
          #:got (frame-windows frame)
          #:name "a frame starts with the one window it was built with")
        (assert-true (eq? window (frame-focus frame))
          #:name "and that window is the focused one")
        (assert-equal #:expect (list (list window 0 0 1280 800))
          #:got (frame-layout frame)
          #:name "it occupies the whole frame, from the top-left corner")))
    (test "a frame built without a window gets one that shows nothing"
      (let ((frame (make-frame)))
        (assert-length #:expect 1
          #:got (frame-windows frame)
          #:name "the empty frame still has a pane to put a page in")
        (assert-equal #:expect #f
          #:got (window-buffer (frame-focus frame))
          #:name "and that pane is showing nothing yet")))
    (test "splitting below halves the height and leaves focus where it was"
      (let* ((frame (frame-showing))
             (original (frame-focus frame))
             (new (frame-split-below! frame)))
        (assert-true (window? new)
          #:name "frame-split-below! answers a window")
        (assert-equal #:expect (list original new)
          #:got (frame-windows frame)
          #:name "the new pane is the frame's second window, top to bottom")
        (assert-true (eq? (window-buffer original) (window-buffer new))
          #:name "the new pane shows the same buffer as the focused one")
        (assert-equal #:expect #f
          #:got (window-view new)
          #:name "and it has no view of its own until the session asks for one")
        (assert-true (eq? original (frame-focus frame))
          #:name "focus stays on the window that was focused (Emacs C-x 2)")
        (assert-equal #:expect (list (list original 0 0 1280 400)
                                     (list new 0 400 1280 400))
          #:got (frame-layout frame)
          #:name "the two panes are stacked, top pane first")
        (assert-equal #:expect (frame-area frame)
          #:got (layout-area (frame-layout frame))
          #:name "and together they cover the frame exactly")))
    (test "splitting right halves the width"
      (let* ((frame (frame-showing))
             (original (frame-focus frame))
             (new (frame-split-right! frame)))
        (assert-equal #:expect (list (list original 0 0 640 800)
                                     (list new 640 0 640 800))
          #:got (frame-layout frame)
          #:name "the panes stand side by side, left pane first")
        (assert-true (eq? original (frame-focus frame))
          #:name "and focus stays on the left pane")))
    (test "a nested split partitions the frame with no gap and no overlap"
      (let* ((frame (frame-showing))
             (top (frame-focus frame))
             (below (frame-split-below! frame))
             (right (frame-split-right! frame))
             (layout (frame-layout frame)))
        (assert-equal #:expect (list top right below)
          #:got (frame-windows frame)
          #:name "depth-first from the top-left: the split window, its pair, then below")
        (assert-equal #:expect (list 0 0 640 400)
          #:got (rect-of layout top)
          #:name "the first pane takes the top-left quarter")
        (assert-equal #:expect (list 640 0 640 400)
          #:got (rect-of layout right)
          #:name "the split of it takes the top-right quarter")
        (assert-equal #:expect (list 0 400 1280 400)
          #:got (rect-of layout below)
          #:name "and the pane below keeps the full width")
        (assert-equal #:expect (frame-area frame)
          #:got (layout-area layout)
          #:name "the three rectangles add up to the frame's own area")
        (assert-length #:expect 3
          #:got layout
          #:name "each leaf appears once, so nothing is drawn twice")))
    (test "an odd size leaves the remainder to the second child"
      (let* ((frame (frame-showing #:width 1001 #:height 801))
             (top (frame-focus frame))
             (below (frame-split-below! frame))
             (layout (frame-layout frame)))
        (assert-equal #:expect (list 0 0 1001 400)
          #:got (rect-of layout top)
          #:name "half of 801 is rounded down, not up")
        (assert-equal #:expect (list 0 400 1001 401)
          #:got (rect-of layout below)
          #:name "and the odd pixel goes to the bottom pane")
        (assert-equal #:expect 801
          #:got (+ (list-ref (rect-of layout top) 3)
                   (list-ref (rect-of layout below) 3))
          #:name "the two heights are the frame's height, exactly"))
      (let* ((frame (frame-showing #:width 1001 #:height 801))
             (left (frame-focus frame))
             (right (frame-split-right! frame))
             (layout (frame-layout frame)))
        (assert-equal #:expect (list (list left 0 0 500 801)
                                     (list right 500 0 501 801))
          #:got layout
          #:name "side by side, the odd pixel is the right pane's")
        (assert-equal #:expect (frame-area frame)
          #:got (layout-area layout)
          #:name "and the widths still add up to the frame's width")))
    (test "other-window walks the windows in reading order and wraps"
      (let* ((frame (frame-showing))
             (top (frame-focus frame))
             (below (frame-split-below! frame))
             (right (frame-split-right! frame)))
        (assert-equal #:expect right
          #:got (frame-other-window! frame)
          #:name "the next window is the pane beside the focused one")
        (assert-true (eq? right (frame-focus frame))
          #:name "and it is the frame's focused window now")
        (assert-equal #:expect #f
          #:got (window-focus? top)
          #:name "the window focus left is unfocused")
        (assert-equal #:expect below
          #:got (frame-other-window! frame)
          #:name "then the pane below the pair")
        (assert-equal #:expect top
          #:got (frame-other-window! frame)
          #:name "and after the last window it wraps to the first")
        (assert-equal #:expect (list #t #f #f)
          #:got (map window-focus? (frame-windows frame))
          #:name "exactly one window is focused at every step"))
      (let ((frame (frame-showing)))
        (assert-true (eq? (frame-focus frame) (frame-other-window! frame))
          #:name "a frame with one window has nowhere to go, so focus stays")))
    (test "windmove moves to the nearest pane in a direction and never wraps"
      (let* ((frame (frame-showing))
             (top (frame-focus frame))
             (below (frame-split-below! frame))
             (right (frame-split-right! frame)))
        (assert-equal #:expect top
          #:got (frame-windmove! frame 'up)
          #:name "there is no pane above, so focus stays and does not wrap")
        (assert-equal #:expect top
          #:got (frame-windmove! frame 'left)
          #:name "and no pane to the left either")
        (assert-equal #:expect right
          #:got (frame-windmove! frame 'right)
          #:name "right focuses the pane beside the focused one")
        (assert-true (eq? right (frame-focus frame))
          #:name "which is now the focused window")
        (assert-equal #:expect below
          #:got (frame-windmove! frame 'down)
          #:name "down from the top-right pane reaches the wide pane below")
        (assert-equal #:expect top
          #:got (frame-windmove! frame 'up)
          #:name "up from below chooses the first of the tied panes in reading order")
        (assert-equal #:expect below
          #:got (frame-windmove! frame 'down)
          #:name "down from the top-left pane reaches the pane below")
        (assert-equal #:expect below
          #:got (frame-windmove! frame 'right)
          #:name "a wide pane below is not also treated as a pane to the right")
        (assert-equal #:expect top
          #:got (frame-windmove! frame 'up)
          #:name "and up still returns to the focused pane")
        (assert-matches #:pattern (make-regexp "windmove direction")
          #:got (refusal-message (lambda () (frame-windmove! frame 'diagonal)))
          #:name "a direction that is not one of the four is refused by name")))
    (test "focus moves on purpose, and only to a window of this frame"
      (let* ((frame (frame-showing))
             (first (frame-focus frame))
             (second (frame-split-below! frame)))
        (assert-true (eq? frame (frame-focus-window! frame second))
          #:name "frame-focus-window! answers the frame it wrote")
        (assert-true (eq? second (frame-focus frame))
          #:name "the window it named is the focused one")
        (assert-equal #:expect #f
          #:got (window-focus? first)
          #:name "and the window it was is not")
        (assert-matches #:pattern (make-regexp "not a window of this frame")
          #:got (refusal-message
                 (lambda () (frame-focus-window! frame (make-window))))
          #:name "a window from nowhere is refused, not focused into the frame")))
    (test "a resize changes the layout and is refused if it is not a size"
      (let* ((frame (frame-showing))
             (top (frame-focus frame))
             (below (frame-split-below! frame)))
        (assert-true (eq? frame (set-frame-size! frame 1280 1000))
          #:name "set-frame-size! answers the frame it wrote")
        (assert-equal #:expect (cons 1280 1000)
          #:got (frame-size frame)
          #:name "the frame remembers the size")
        (assert-equal #:expect (list (list top 0 0 1280 500)
                                     (list below 0 500 1280 500))
          #:got (frame-layout frame)
          #:name "and the panes are laid out again from it")
        (assert-matches #:pattern (make-regexp "positive whole number")
          #:got (refusal-message (lambda () (set-frame-size! frame 0 800)))
          #:name "a width of zero is refused")
        (assert-matches #:pattern (make-regexp "positive whole number")
          #:got (refusal-message (lambda () (make-frame #:height 1.5)))
          #:name "a fractional height is refused")))
    (test "the mode line of a pane is the buffer's own facts"
      (let* ((frame (frame-showing))
             (window (frame-focus frame))
             (line (frame-mode-line frame window)))
        (assert-equal
          #:expect "b1  finished  Example Domain  https://example.org/  chromium"
          #:got line
          #:name "the line carries the id, state, title, URL and engine, in that order")
        (assert-equal #:expect #f
          #:got (let ((empty (make-frame)))
                  (frame-mode-line empty (frame-focus empty)))
          #:name "a pane showing no buffer has no line to draw")
        (assert-matches #:pattern (make-regexp "not a window of this frame")
          #:got (refusal-message
                 (lambda () (frame-mode-line frame (make-window))))
          #:name "and a pane this frame does not draw is refused"))
      (let* ((frame (frame-showing))
             (window (frame-focus frame)))
        (set-buffer-title! (window-buffer window) #f)
        (assert-equal #:expect "b1  finished    https://example.org/  chromium"
          #:got (frame-mode-line frame window)
          #:name "a buffer with no title yet keeps an empty field, not a #f")))

    (test "the mode line as spans is the row a window draws"
      (let* ((frame (frame-showing))
             (window (frame-focus frame)))
        (assert-equal
          #:expect (list (cons 'mode "b1")
                         (cons 'load "finished")
                         (cons 'title "Example Domain")
                         (cons 'url "https://example.org/"))
          #:got (frame-mode-line-spans frame window)
          #:name "the buffer's name, load state, title and address, in drawing order")
        (set-buffer-modes! (window-buffer window) '(reader other))
        (assert-equal #:expect (list (cons 'mode "b1")
                                     (cons 'mode "reader")
                                     (cons 'mode "other")
                                     (cons 'load "finished")
                                     (cons 'title "Example Domain")
                                     (cons 'url "https://example.org/"))
          #:got (frame-mode-line-spans frame window)
          #:name "each mode enabled on the buffer is a span of its own, after its name")
        (assert-equal #:expect '()
          #:got (let ((empty (make-frame)))
                  (frame-mode-line-spans empty (frame-focus empty)))
          #:name "and a pane with no buffer has no row, not a row of empty spans")
        (assert-matches #:pattern (make-regexp "not a window of this frame")
          #:got (refusal-message
                 (lambda () (frame-mode-line-spans frame (make-window))))
          #:name "a pane this frame does not draw is refused, as the line is")

        ;; A zoomed page says so, and a page at its own size adds nothing.
        (let ((buffer (window-buffer window)))
          (set-buffer-modes! buffer '())
          (set-buffer-variable! buffer 'zoom 1.5)
          (assert-true (equal? (cons 'zoom "1.5x")
                               (assq 'zoom (frame-mode-line-spans frame window)))
            #:name "a zoomed page carries a zoom span naming the factor")
          (set-buffer-variable! buffer 'zoom 1.1)
          (assert-true (equal? (cons 'zoom "1.1x")
                               (assq 'zoom (frame-mode-line-spans frame window)))
            #:name "and the factor is rounded to what a person reads")
          (set-buffer-variable! buffer 'zoom 1.0)
          (assert-false (assq 'zoom (frame-mode-line-spans frame window))
            #:name "a page at its own size has no zoom span at all")

          ;; A page search says which match the engine is on over how many it found.
          (set-buffer-variable!
           buffer 'find
           (find-apply-report (make-find-state #:query "anansi") "anansi" 17 3))
          (assert-true (equal? (cons 'find "3/17")
                               (assq 'find (frame-mode-line-spans frame window)))
            #:name "an open search carries a find span: the match over the count")
          (set-buffer-variable! buffer 'find (make-find-state))
          (assert-false (assq 'find (frame-mode-line-spans frame window))
            #:name "a buffer nobody is searching has no find span")

          ;; The terminal one-liner is the same row joined, so the two cannot
          ;; disagree about what the buffer's mode line says.
          (set-buffer-variable! buffer 'zoom 2.0)
          (assert-matches #:pattern (make-regexp "2x")
            #:got (frame-mode-line frame window)
            #:name "the one-line mode line carries the zoom span too")
          (set-buffer-variable! buffer 'zoom 1.0))))))

(define (spec)
  (veritas-run frame-suite))
