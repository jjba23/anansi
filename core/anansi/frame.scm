;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; One frame: the split tree a tab shows (README.md, the object model, the tabs;
;; task M1-01).
;;
;; A frame is a value with two jobs.  It *is* the layout -- a root that is either
;; a leaf (one window) or a split of two children, each of which may be a split
;; again -- and it is the one place that decides, for a rectangle it is given,
;; where each leaf sits.  `frame-layout' answers that question once, and the
;; session sends one `view.show' per answer: the core owns the policy of where a
;; pane goes, and the host owns drawing it (invariant 2).
;;
;; *Why the tree is in the core at all.*  Because `C-x 2' is a decision and not a
;; gesture: which pane splits, which way, what the new pane shows and where focus
;; stays are all things a mode can change and a user can write Scheme about
;; (README.md, the object model: "layout, tabs and modes are Lisp data").  The host is
;; told the *result* -- a rectangle and a focus flag per view -- and never the
;; tree.
;;
;; *Focus lives on the window, and the frame reads it.*  The object model gives the
;; window its focus and the tab tree gives a frame exactly one focused window, so
;; the flag is on the pane and `frame-focus' is a walk for the pane that says
;; `#t'.  Keeping a second copy of "which window is focused" on the frame would be
;; two writers for one fact, and the day they disagreed the host would be told
;; about the wrong one.
;;
;; *The split is a ratio and the remainder is the second child's.*  Two children
;; divide one dimension in a proportion stored as an exact rational, so `1/2' of
;; `801' is `400' and `401' and the two rectangles still partition the frame.  A
;; floating-point ratio would eventually leave a one-pixel seam nobody could
;; explain; an exact one cannot, and a test asserts the sum on odd sizes.
;;
;; *A refitting frame sends nothing.*  This module builds and moves values and
;; stops there: the messages that tell the host where the views went are the
;; session's (`(anansi session)'), because a frame that talked to the host
;; could not be built and looked at in three lines.  Nothing here names an OS, a
;; path, a socket or a timer (invariant 12), and nothing here runs on a frame or
;; an input path.

(define-module (anansi frame)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (anansi buffer)
  #:use-module ((anansi find)
                #:select (find-state? find-open? find-matches find-active))
  #:use-module (anansi window)
  #:export (make-frame
            frame-record?
            frame-size
            frame-windows
            frame-focus
            frame-focus-window!
            frame-other-window!
            frame-windmove!
            frame-split-below!
            frame-split-right!
            set-frame-size!
            frame-layout
            frame->sexp
            sexp->frame
            frame-mode-line-spans
            frame-mode-line))

;; Raise a `frame-error' naming the refusing procedure, the sentence a human reads
;; and the values the sentence talks about.  A layout mistake is its own layer --
;; a window that is not in this frame is not a bad window -- so a caller can catch
;; this key and nothing else's.
(define (refuse procedure message . arguments)
  (apply scm-error 'frame-error procedure message arguments (list #f)))

;; ====== The two node records ======

;; A split: which way the children are arranged, the proportion of the dimension
;; the first child takes, and the two children -- each a window or another split.
;;
;; Orientation is `below' (the children are stacked vertically) or `right' (they
;; stand side by side).  `below' is the name `C-x 2' gives the command, so the two
;; agree: the new pane is below the old one when the children are stacked, and to
;; its right when they are side by side.
(define-record-type <split>
  (%make-split orientation ratio first second)
  %split?
  (orientation %split-orientation)
  (ratio %split-ratio)
  (first %split-first)
  (second %split-second))

;; The frame: its root node, and the size the host drew it in.  The size is core
;; state because the *layout* is computed here: the host reports nothing back, so
;; the number a caller sets with `set-frame-size!' is the number the next
;; `frame-layout' divides.
(define-record-type <frame>
  (%make-frame root width height)
  %frame?
  (root %frame-root %set-frame-root!)
  (width %frame-width %set-frame-width!)
  (height %frame-height %set-frame-height!))

;; ====== Refusing, not guessing ======

(define (check-window procedure value)
  (unless (window? value)
    (refuse procedure "a frame starts from a window, and ~s is not one" value))
  value)

;; A dimension is a whole number of pixels and at least one: a frame of width zero
;; draws nothing, so a caller that asks for one has a bug worth hearing about.
(define (check-dimension procedure name value)
  (unless (and (integer? value) (> value 0))
    (refuse procedure
            "a frame's ~a is a positive whole number of pixels, not ~s"
            name
            value))
  value)

(define (check-frame procedure value)
  (unless (frame-record? value)
    (refuse procedure "the frame given to ~a is ~s" procedure value))
  value)

;; ====== Building one ======

(define* (make-frame #:key (window #f) (width 1280) (height 800))
  "Return a new frame, a layout of windows with one of them focused.

@var{window} is the leaf the frame starts with -- a window, focused or not.
Omitted, it is a fresh empty focused window, because a frame with no window is a
frame with nowhere to put a page and the empty case would then be special in every
caller.

@var{width} and @var{height} are the size the host drew the frame in, in whole
pixels.  The core computes the layout from them, so it is the number that decides
where every pane goes; `set-frame-size!' changes it and `frame-layout' answers the
new rectangles.

@example
(make-frame #:window (make-window #:buffer (make-buffer #:id \"b1\")))
@result{} a 1280 by 800 frame whose one pane is focused
@end example"
  (check-dimension 'make-frame "width" width)
  (check-dimension 'make-frame "height" height)
  (%make-frame (if window (check-window 'make-frame window) (make-window))
               width
               height))

(define (frame-record? value)
  "Return @code{#t} when @var{value} is a frame.

A frame is what @code{make-frame} returns and what a session holds one of;
nothing else in the core is one.  This is the predicate to write before reaching
into a value a caller handed over.

The name is @code{frame-record?} and not @code{frame?} because @code{(guile)}
already binds @code{frame?} to its VM stack frames: a module exporting that name
would make every importer of @code{(anansi api)} shadow the interpreter's own
predicate, which is the same reason `quit' is published as @code{quit-session}.
The name of the predicate is a fact about Guile; the value is a frame."
  (%frame? value))

;; ====== Size ======

(define (frame-size frame)
  "Return @var{frame}'s size as @code{(width . height)} in whole pixels.

It is the size the core laid the frame out in, which is the size the host was last
told; a frame resized by the window manager is a `set-frame-size!' the event loop
will make once it owns the resize (M0-09)."
  (cons (%frame-width (check-frame 'frame-size frame))
        (%frame-height (check-frame 'frame-size frame))))

(define (set-frame-size! frame width height)
  "Make @var{frame} @var{width} by @var{height} pixels and return it.

Both are positive whole numbers.  The layout is not stored: `frame-layout'
recomputes it from the new size every time it is asked, which is why a resize can
never leave a stale rectangle behind."
  (check-frame 'set-frame-size! frame)
  (check-dimension 'set-frame-size! "width" width)
  (check-dimension 'set-frame-size! "height" height)
  (%set-frame-width! frame width)
  (%set-frame-height! frame height)
  frame)

;; ====== The windows, in reading order ======

;; The leaves of NODE, depth first: a split's first child (the top or left one)
;; before its second, so the list is the order a reader's eye takes in the frame.
(define (node-windows node)
  (if (window? node)
    (list node)
    (append (node-windows (%split-first node))
            (node-windows (%split-second node)))))

(define (frame-windows frame)
  "Return @var{frame}'s windows, depth first from the top-left one.

The order is the one `frame-layout' answers in and the one `C-x o' walks: the
first child of a split comes before its second, so a frame split below lists the
top pane and then the bottom one, and a frame split right lists the left pane and
then the right one.  Nested splits flatten in the same pass, which is what makes
the order stable however deeply the frame is split."
  (node-windows (%frame-root (check-frame 'frame-windows frame))))

;; ====== Focus ======

(define (frame-focus frame)
  "Return @var{frame}'s focused window.

Focus is the window's own flag (the object model) and a frame has exactly one focused
window (the tabs), so this is the walk for the pane that says @code{#t}.  A
frame whose every window says `#f` -- which nothing in this module can build --
answers with its first window rather than @code{#f}: a frame with no focused window
is a frame no command could apply to, and inventing one is better than letting
`C-x o' fail on it."
  (let ((windows (frame-windows frame)))
    (or (find window-focus? windows) (car windows))))

(define (frame-focus-window! frame window)
  "Focus @var{window} in @var{frame}, unfocus the rest, and return @var{frame}.

@var{window} has to be one of the frame's windows: a window from another frame, or
one that was closed, is refused by name rather than focused into a frame that does
not draw it.  Every other window is unfocused in the same pass, so the frame is
left with one focused window however many it had.

The host is not told: moving focus on the wire is `view.focus', and that is the
session's to send (the key routing)."
  (check-frame 'frame-focus-window! frame)
  (let ((windows (frame-windows frame)))
    (unless (memq window windows)
      (refuse 'frame-focus-window! "~s is not a window of this frame" window))
    (for-each (lambda (leaf) (set-window-focus! leaf (eq? leaf window)))
              windows)
    frame))

(define (frame-other-window! frame)
  "Focus the next window of @var{frame}, wrapping at the end, and return it.

This is what `C-x o' moves: `frame-windows' order, so the next pane is the one
below or to the right in reading order, and the last wraps to the first.  A frame
with one window has nowhere to move, so focus stays where it is and that window is
the answer -- which is why the command that calls this does not tell the host
anything when the two are the same.

The answer is the *newly* focused window, not the frame: a caller that has a
`view.focus' to send needs to know which pane gained it and which lost it."
  (let* ((windows (frame-windows (check-frame 'frame-other-window! frame)))
         (current (frame-focus frame))
         (tail (and (memq current windows) (cdr (memq current windows))))
         (next (if (pair? tail) (car tail) (car windows))))
    (frame-focus-window! frame next)
    next))

;; The gap between two intervals on one axis: zero when they overlap or touch,
;; and the distance between the nearest edges when they do not.
(define (interval-gap first-start first-end second-start second-end)
  (max 0
       (max (- first-start second-end)
            (- second-start first-end))))

;; Whether OTHER lies in DIRECTION from CURRENT: its rectangle is separated from
;; the current one on that axis, touching edges counting as adjacent.  A pane
;; below a wide pane is not also "to its right" merely because it is wider.
(define (windmove-in-direction? current other direction)
  (let* ((current-x (list-ref current 1))
         (current-y (list-ref current 2))
         (current-right (+ current-x (list-ref current 3)))
         (current-bottom (+ current-y (list-ref current 4)))
         (other-x (list-ref other 1))
         (other-y (list-ref other 2))
         (other-right (+ other-x (list-ref other 3)))
         (other-bottom (+ other-y (list-ref other 4))))
    (case direction
      [(left) (<= other-right current-x)]
      [(right) (>= other-x current-right)]
      [(up) (<= other-bottom current-y)]
      [(down) (>= other-y current-bottom)]
      [else #f])))

;; A windmove candidate's score as (gap, perpendicular-gap): the distance along
;; the direction's axis, then the distance across the other axis.  Comparing
;; lexicographically picks the nearest pane in that direction, and prefers a
;; pane that overlaps the current one across the other axis when gaps tie.
(define (windmove-score current other direction)
  (let* ((current-x (list-ref current 1))
         (current-y (list-ref current 2))
         (current-w (list-ref current 3))
         (current-h (list-ref current 4))
         (other-x (list-ref other 1))
         (other-y (list-ref other 2))
         (other-w (list-ref other 3))
         (other-h (list-ref other 4))
         (horizontal (interval-gap current-x (+ current-x current-w)
                                   other-x (+ other-x other-w)))
         (vertical (interval-gap current-y (+ current-y current-h)
                                 other-y (+ other-y other-h))))
    (case direction
      [(left right) (list horizontal vertical)]
      [else (list vertical horizontal)])))

(define (score-before? left right)
  (or (< (car left) (car right))
    (and (= (car left) (car right))
      (< (cadr left) (cadr right)))))

(define (frame-windmove! frame direction)
  "Move focus to the nearest window of @var{frame} in @var{direction} and return it.

@var{direction} is @code{left}, @code{right}, @code{up} or @code{down}.  The
candidate is the pane whose rectangle lies that way from the focused pane with
the smallest gap, preferring one that overlaps the focused pane across the other
axis; ties keep `frame-windows' order.  Unlike `frame-other-window!' the move
does not wrap: with no pane in that direction focus stays where it is and the
focused window is returned."
  (check-frame 'frame-windmove! frame)
  (unless (memq direction '(left right up down))
    (refuse 'frame-windmove!
            "a windmove direction is left, right, up or down, not ~s"
            direction))
  (let* ((current (frame-focus frame))
         (layout (frame-layout frame))
         (current-rect (find (lambda (leaf) (eq? (car leaf) current)) layout))
         (candidates (filter (lambda (leaf) (not (eq? (car leaf) current)))
                             layout)))
    (let loop ((rest candidates) (best #f) (best-score #f))
      (cond
        [(null? rest)
         (if best
           (begin
             (frame-focus-window! frame (car best))
             (car best))
           current)]
        [else
          (let ((candidate (car rest)))
            (if (windmove-in-direction? current-rect candidate direction)
              (let ((score (windmove-score current-rect candidate direction)))
                (if (or (not best-score) (score-before? score best-score))
                  (loop (cdr rest) candidate score)
                  (loop (cdr rest) best best-score)))
              (loop (cdr rest) best best-score)))]))))

;; ====== Splitting ======

;; Replace the leaf LEAF with REPLACEMENT, wherever it sits, and answer the new
;; root.  The tree is rebuilt rather than mutated: a split's children are a value,
;; and one writer (the frame's root) is enough for a structure this small.
(define (replace-leaf node leaf replacement)
  (cond
    [(eq? node leaf) replacement]
    [(%split? node) (%make-split (%split-orientation node)
                                 (%split-ratio node)
                                 (replace-leaf (%split-first node) leaf replacement)
                                 (replace-leaf (%split-second node) leaf replacement))]
    [else node]))

;; Split the focused window ORIENTATION-wise, and answer the *new* window.
;;
;; The new pane shows the same buffer as the focused one -- `C-x 2' is "look at
;; this page twice", not "open another page" -- and it is created unfocused,
;; because the user's cursor and the commands they are typing stay where they were
;; (Emacs keeps focus on the old window too).  Its scroll anchor is its own and
;; starts at the top: it is a different pane, and a pane remembers where it is.
;;
;; The new pane has no view: `view.create' is a request, and a request belongs to
;; the session, so the caller asks for one and then tells the host where the two
;; panes are.
(define (split-window! frame orientation ratio)
  (check-frame 'split-window! frame)
  (let* ((window (frame-focus frame))
         (new (make-window #:buffer (window-buffer window) #:focus #f)))
    (%set-frame-root!
     frame
     (replace-leaf (%frame-root frame)
                   window
                   (%make-split orientation ratio window new)))
    new))

(define (frame-split-below! frame)
  "Split @var{frame}'s focused window in two, stacked, and return the new window.

This is `C-x 2': the focused pane keeps its place at the top, the new pane shows
the same buffer below it, and focus stays on the original.  The new window has no
view and no scroll position of its own yet; the session that calls this asks the
host for a view and sends both rectangles.

The split's ratio is one half.  A caller that wants another proportion -- a
resize command, a mode's saved layout -- has the same tree and can be given the
keyword when it needs it; guessing at its interface here would be a shape invented
before the task that uses it."
  (split-window! frame 'below 1/2))

(define (frame-split-right! frame)
  "Split @var{frame}'s focused window in two, side by side, and return the new one.

This is `C-x 3', the horizontal twin of `frame-split-below!': the focused pane
stays on the left, the new pane shows the same buffer to its right, and focus
stays on the original."
  (split-window! frame 'right 1/2))

;; ====== Where each window sits ======

;; How much of TOTAL the first child of a split takes.  Floored, so the second
;; child takes the remainder and the two always sum to TOTAL: on an odd dimension
;; the extra pixel goes to the bottom or right pane rather than nowhere.
(define (first-extent total ratio)
  (max 0 (min total (inexact->exact (floor (* total ratio))))))

;; LAYOUT-NODE, as one list per leaf: (window x y width height), with (0 . 0) at
;; the frame's top-left and each child given the rectangle its parent leaves it.
(define (layout-node node x y width height)
  (cond
    [(window? node) (list (list node x y width height))]
    [(eq? 'below (%split-orientation node))
     (let* ((first-height (first-extent height (%split-ratio node)))
            (second-height (- height first-height)))
       (append (layout-node (%split-first node) x y width first-height)
               (layout-node (%split-second node)
                            x
                            (+ y first-height)
                            width
                            second-height)))]
    [else
      (let* ((first-width (first-extent width (%split-ratio node)))
             (second-width (- width first-width)))
        (append (layout-node (%split-first node) x y first-width height)
                (layout-node (%split-second node)
                             (+ x first-width)
                             y
                             second-width
                             height)))]))

(define (frame-layout frame)
  "Return every window of @var{frame} with the rectangle it occupies.

The result is a list of @code{(window x y width height)} entries, whole pixels, in
`frame-windows' order, with @code{(0 . 0)} at the frame's top-left.  The rectangles
partition the frame exactly: no gaps, no overlaps, and two children of a split
sum to the dimension they divide, so an odd size leaves the extra pixel to the
second child rather than to nobody.

This is the value the core turns into one `view.show' per view: the layout is
policy and lives here, and drawing it is the host's (invariant 2).

@example
(frame-layout (make-frame #:window window #:width 1280 #:height 800))
@result{} ((#<window> 0 0 1280 800))
@end example"
  (let ((size (frame-size frame)))
    (layout-node (%frame-root frame) 0 0 (car size) (cdr size))))

;; ====== A frame as a datum (M4-08) ======
;;
;; A session that survives a restart has to write the layout down and build it
;; again, and the split tree is the part that cannot be inferred from the
;; rectangles: two panes side by side is a `right' split with a ratio, and the
;; order of the leaves is what `C-x o' walks.  The datum is the tree itself, with
;; the windows left to a mapping the caller supplies -- this module knows a
;; window is a pane with a buffer, and the session file is what decides how a
;; buffer is written.

(define (frame-node->sexp node window->datum)
  (cond
    [(%split? node)
     (list 'split
           (%split-orientation node)
           (%split-ratio node)
           (frame-node->sexp (%split-first node) window->datum)
           (frame-node->sexp (%split-second node) window->datum))]
    [(window? node) (list 'window (window->datum node))]
    [else (refuse 'frame->sexp "not a frame node: ~s" node)]))

(define* (frame->sexp frame #:key (window->datum (lambda (window) window)))
  "Return @var{frame}'s split tree as a datum a session file can write.

The shape is @code{(frame (size W H) (window DATUM))} or
@code{(frame (size W H) (split ORIENTATION RATIO FIRST SECOND))}, with
@var{window->datum} deciding what a window becomes.  The orientation, the exact
ratio and the order of the children are kept, so a restore puts every pane back
where it was and `C-x o' walks the same order.  A frame's size travels with it,
because the layout the core computes is divided from that number.

@example
(frame->sexp (make-frame #:window (make-window #:buffer buffer) #:width 80 #:height 24)
             #:window->datum window-buffer)
@result{} (frame (size 80 24) (window #<buffer>))
@end example"
  (check-frame 'frame->sexp frame)
  (let ((size (frame-size frame)))
    (list 'frame
          (list 'size (car size) (cdr size))
          (frame-node->sexp (%frame-root frame) window->datum))))

;; One clause of the datum -- `(size 80 24)' -- refused unless it is the name
;; and the values it must have.
(define (frame-size-clause clause)
  (unless (and (pair? clause)
            (eq? (car clause) 'size)
            (pair? (cdr clause))
            (pair? (cddr clause))
            (null? (cdddr clause))
            (integer? (cadr clause))
            (> (cadr clause) 0)
            (integer? (caddr clause))
            (> (caddr clause) 0))
    (refuse 'sexp->frame "a frame size is (size W H) with whole pixels, not ~s" clause))
  (cons (cadr clause) (caddr clause)))

(define (frame-node-of datum datum->window)
  (unless (and (pair? datum) (symbol? (car datum)))
    (refuse 'sexp->frame "a frame node is a list starting with window or split, not ~s"
            datum))
  (case (car datum)
    [(window)
     (unless (and (pair? (cdr datum)) (null? (cddr datum)))
       (refuse 'sexp->frame "a window node is (window DATUM), not ~s" datum))
     (datum->window (cadr datum))]
    [(split)
     (unless (and (list? (cdr datum)) (= (length (cdr datum)) 4))
       (refuse 'sexp->frame
               "a split node is (split ORIENTATION RATIO FIRST SECOND), not ~s"
               datum))
     (let* ((orientation (cadr datum))
            (ratio (caddr datum))
            (first (frame-node-of (cadddr datum) datum->window))
            (second (frame-node-of (car (cddddr datum)) datum->window)))
       (unless (memq orientation '(below right))
         (refuse 'sexp->frame "a split is below or right, not ~s" orientation))
       (unless (and (rational? ratio) (> ratio 0) (< ratio 1))
         (refuse 'sexp->frame "a split's ratio is between 0 and 1, not ~s" ratio))
       (unless (and (window? first) (window? second))
         (refuse 'sexp->frame "a split's children are windows or splits, not ~s" datum))
       (%make-split orientation ratio first second))]
    [else
      (refuse 'sexp->frame "a frame node starts with window or split, not ~s"
              (car datum))]))

(define* (sexp->frame datum #:key (datum->window (lambda (datum) datum)))
  "Return the frame @var{datum} describes, checking every node and size.

@var{datum} is what `frame->sexp' wrote, and @var{datum->window} turns one
window's datum back into the window it was -- the session file's own reader, so
a restored frame shows the buffers the file holds.  A malformed orientation, a
ratio outside @code{(0 . 1)}, a node that is not a window or a split, and a
size that is not two positive whole numbers are refused by name.

@example
(sexp->frame (frame->sexp frame) #:datum->window identity)
@result{} a frame with the same tree
@end example"
  (unless (and (pair? datum) (eq? (car datum) 'frame))
    (refuse 'sexp->frame "a frame datum starts with frame, not ~s" datum))
  (unless (and (list? (cdr datum)) (= (length (cdr datum)) 2))
    (refuse 'sexp->frame "a frame datum is (frame (size W H) ROOT), not ~s" datum))
  (let ((size (frame-size-clause (cadr datum))))
    (%make-frame (frame-node-of (caddr datum) datum->window)
                 (car size)
                 (cdr size))))

;; ====== The mode line of one pane ======

;; The zoom factor a buffer carries, as the one span a mode line shows for it.
;;
;; A buffer at its own size shows nothing: the span exists to say the page is not
;; at 100%, and a mode line that always printed "1x" would spend a segment on the
;; common case.  The number is rounded to two decimals so 1.1 multiplied three
;; times reads 1.33x and not 1.3310000000000004x, and a whole factor prints without
;; them, so doubling a page reads 2x.
(define (mode-line-zoom-span buffer)
  (let ((factor (buffer-variable buffer 'zoom 1.0)))
    (if (and (real? factor) (not (= factor 1.0)))
      (let ((rounded (exact->inexact (/ (round (* factor 100)) 100))))
        (list (cons 'zoom
                    (string-append
                     (if (= rounded (truncate rounded))
                       (number->string (inexact->exact (truncate rounded)))
                       (number->string rounded))
                     "x"))))
      '())))

;; The page search a buffer carries, as the one span a mode line shows for it:
;; which match the engine is on over how many it found.  A buffer nobody is
;; searching shows nothing, and a search that found nothing shows `0/0' -- the
;; count is the engine's, and the person asked for the search.
(define (mode-line-find-span buffer)
  (let ((state (buffer-variable buffer 'find #f)))
    (if (and (find-state? state) (find-open? state))
      (list (cons 'find
                  (format #f "~a/~a" (find-active state) (find-matches state))))
      '())))

(define (frame-mode-line-spans frame window)
  "Return the mode line of @var{window} in @var{frame}, as a row of pairs.

Each pair is a role and the text it carries, in drawing order, and the roles are
the chrome's own vocabulary: @code{mode} for the buffer's name and for each mode
enabled on it, @code{load} for the load state the engine reported, @code{title}
for the page's title, @code{url} for the buffer's address, @code{zoom} for a page
that is zoomed away from its own size (nothing when it is at 100%) and @code{find}
for the page search the buffer carries (nothing when nothing is searched).  The
row is the value the window draws, so *which* facts a mode line carries and in
which order is decided here, in Scheme, and the window styles the spans it is sent
without composing anything (ADR-051).

An empty title or URL is an empty string and not a missing pair: the field is
there and nothing has filled it, which is a different fact from a mode line that
has no title field at all, so a title that becomes empty is a change.  A pane
showing no buffer has no row to draw and answers the empty list; @var{window} has
to belong to @var{frame}, because a mode line for a pane this frame does not draw
is a bug in the caller.

`frame-mode-line' is the same row as the one line a windowless run prints, so the
two cannot say different things about the same buffer."
  (check-frame 'frame-mode-line-spans frame)
  (unless (memq window (frame-windows frame))
    (refuse 'frame-mode-line-spans "~s is not a window of this frame" window))
  (let ((buffer (window-buffer window)))
    (if buffer
      (append
       (list (cons 'mode (buffer-id buffer)))
       (map (lambda (name) (cons 'mode (symbol->string name)))
            (buffer-modes buffer))
       (list (cons 'load (symbol->string (buffer-load-state buffer)))
             (cons 'title (or (buffer-title buffer) ""))
             (cons 'url (or (buffer-url buffer) "")))
       ;; Two spans that are there only when they have something to say: a page at
       ;; its own size and a page nobody is searching add nothing to the row.
       (mode-line-zoom-span buffer)
       (mode-line-find-span buffer))
      '())))

(define (frame-mode-line frame window)
  "Return the mode line of @var{window} in @var{frame}, as one line of text, or @code{#f}.

The line is `frame-mode-line-spans' joined left to right, with the buffer's
engine appended: the same facts the walking skeleton printed, so a reader who has
watched `maak demo` recognises it:

@example
b1  finished  Example Domain  https://example.org/  chromium
@end example

It is what a run with no window prints.  A window draws the row itself, one span
per fact, because a terminal has one colour and a mode line has roles
(`frame-mode-line-spans').  A pane showing no buffer answers @code{#f}, because
there is no line to draw, and a @var{window} this frame does not draw is refused."
  (check-frame 'frame-mode-line frame)
  (unless (memq window (frame-windows frame))
    (refuse 'frame-mode-line "~s is not a window of this frame" window))
  (let ((buffer (window-buffer window)))
    (and buffer
      (string-append
       (string-join (map cdr (frame-mode-line-spans frame window)) "  ")
       "  "
       (buffer-engine buffer)))))
