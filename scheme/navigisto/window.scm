;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; A window is a rectangle that shows part of a buffer, and the windows of
;;; a frame are a tree: a leaf shows one buffer, and a node splits its
;;; rectangle between two children, one above the other (`C-x 2') or side by
;;; side (`C-x 3').  The tree is what makes a split a value rather than a
;;; pile of coordinates: the sizes are worked out when the frame is drawn,
;;; so a frame that is resized does not have to be told about every window.
;;;
;;; The last line of a window is its mode line and the rest is text, and
;;; that is the whole of what the layout has to know about drawing: a
;;; window one line high has no text at all, which is why the layout keeps
;;; a window at least two lines high rather than drawing text off-screen.

;;; Code:

(define-module (navigisto window)
  #:use-module (ice-9 format)
  #:use-module (navigisto buffer)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (srfi srfi-9)
  #:export (make-window
            window?
            window-buffer
            window-buffer!
            window-point
            window-start
            window-children
            window-direction
            window-proportion
            window-leaf?
            window-other
            window-list
            window-split
            window-delete
            window-delete-other
            window-balance
            window-replace
            window-scroll
            window-scroll-to
            window-move-point
            window-recenter
            window-visible-lines
            window-set-buffer
            window-layout))

(define-record-type <window>
  (%make-window buffer point start children direction proportion)
  window?
  (buffer window-buffer window-buffer!)
  (point window-point)
  (start window-start)
  (children window-children)
  (direction window-direction)
  (proportion window-proportion))

(define (make-window buffer)
  "Return a leaf window showing BUFFER from its first line."
  (%make-window buffer 0 1 '() #f 1))

(define (window-leaf? window)
  "Return #t when WINDOW shows a buffer rather than splitting."
  (null? (window-children window)))

(define (window-list window)
  "Return the windows of WINDOW's tree that show a buffer, in drawing order."
  (if (window-leaf? window)
    (list window)
    (append (window-list (car (window-children window)))
            (window-list (cadr (window-children window))))))

(define (window-other window selected)
  "Return the window after SELECTED in WINDOW's tree, wrapping around."
  (let ((windows (window-list window)))
    (if (null? windows)
      #f
      (let loop ((rest windows))
        (cond ((null? rest) (car windows))
              ((eq? (car rest) selected)
               (if (null? (cdr rest)) (car windows) (cadr rest)))
              (else (loop (cdr rest))))))))

(define (with-leaf window buffer point start)
  "Return WINDOW as a leaf showing BUFFER at POINT from START."
  (%make-window buffer point start '() #f 1))

(define (with-node window left right)
  "Return WINDOW as a split of LEFT and RIGHT."
  (%make-window #f 0 1 (list left right)
                (window-direction window)
                (window-proportion window)))

;;; ---- Splitting and deleting --------------------------------------------------

(define (window-replace tree target replacement)
  "Return TREE with TARGET replaced by REPLACEMENT, or #f when TARGET is not in it."
  (cond ((eq? tree target) replacement)
        ((window-leaf? tree) #f)
        (else
          (let ((left (car (window-children tree)))
                (right (cadr (window-children tree))))
            (let ((new-left (window-replace left target replacement)))
              (if new-left
                (with-node tree new-left right)
                (let ((new-right (window-replace right target replacement)))
                  (and new-right (with-node tree left new-right)))))))))

(define* (window-split window direction #:key (buffer #f))
  "Return WINDOW's tree with WINDOW split into itself and a new window.

DIRECTION is `'vertical' for one above the other, as `C-x 2' does, or
`'horizontal' for one beside the other, as `C-x 3' does.  The new window
shows WINDOW's buffer at the same point unless BUFFER says otherwise,
because a split keeps the page that was being read.

A split of a split divides its first window, which is what makes
`C-x 3' twice three windows rather than one split of two: the tree has
no selected leaf, and the first one is the window the split itself is
about."
  (if (window-leaf? window)
    (%make-window #f 0 1
                  (list window
                        (with-leaf window
                                   (or buffer (window-buffer window))
                                   (window-point window)
                                   (window-start window)))
                  direction 1/2)
    (let ((children (window-children window)))
      (with-node window
                 (window-split (car children) direction #:buffer buffer)
                 (cadr children)))))

(define (window-delete window target)
  "Return WINDOW's tree with TARGET removed, or #f when TARGET is all of it.

The sibling takes the whole rectangle, which is what leaves `C-x 0' with
the layout it found rather than a frame with a gap in it."
  (if (eq? window target)
    #f
    (let ((children (window-children window)))
      (if (null? children)
        window
        (let ((left (car children))
              (right (cadr children)))
          (cond ((eq? left target) right)
                ((eq? right target) left)
                (else
                  (let ((new-left (window-delete left target)))
                    (if new-left
                      (with-node window new-left right)
                      (with-node window left
                                 (window-delete right target)))))))))))

(define (window-delete-other window keep)
  "Return WINDOW's tree with every window but KEEP removed."
  (if (eq? window keep) window keep))

(define (window-balance window)
  "Return WINDOW's tree with every split of equal size."
  (if (window-leaf? window)
    window
    (%make-window #f 0 1
                  (list (window-balance (car (window-children window)))
                        (window-balance (cadr (window-children window))))
                  (window-direction window) 1/2)))

;;; ---- Scrolling and the point -------------------------------------------------

(define (window-visible-lines window height)
  "Return how many lines of text WINDOW shows in HEIGHT terminal lines.

One line of HEIGHT is the mode line, because a window nobody can see the
name of is a window a person cannot tell from another."
  (max 1 (- height 1)))

(define (window-scroll window lines)
  "Return WINDOW scrolled by LINES, negative for up."
  (%make-window (window-buffer window)
                (window-point window)
                (max 1 (+ (window-start window) lines))
                (window-children window)
                (window-direction window)
                (window-proportion window)))

(define (window-scroll-to window line)
  "Return WINDOW scrolled so that LINE, counting from one, is at its top."
  (%make-window (window-buffer window)
                (window-point window)
                (max 1 line)
                (window-children window)
                (window-direction window)
                (window-proportion window)))

(define (window-set-buffer window buffer)
  "Return WINDOW showing BUFFER from its first line.

A window that is told to show a page it was not showing starts at the top of
it, because the line it was scrolled to was a line of the page before it."
  (%make-window buffer 0 1
                (window-children window)
                (window-direction window)
                (window-proportion window)))

(define (window-recenter window height)
  "Return WINDOW scrolled so that the line of its point is in the middle."
  (let* ((buffer (window-buffer window))
         (line (buffer-line-number buffer (window-point window)))
         (half (quotient (window-visible-lines window height) 2)))
    (window-scroll-to window (max 1 (- line half)))))

(define (window-move-point window position height)
  "Return WINDOW with its point at POSITION, scrolled just enough to show it.

A point below the visible lines scrolls by as much as it has to and no
more, which is what makes `C-x n' at the bottom of a page scroll one line
rather than jumping the page to the cursor."
  (let* ((buffer (window-buffer window))
         (position (max 0 (min position (buffer-length buffer))))
         (line (buffer-line-number buffer position))
         (start (window-start window))
         (visible (window-visible-lines window height))
         (scroll (cond ((< line start) line)
                       ((>= line (+ start visible)) (+ 1 (- line visible)))
                       (else start))))
    (%make-window buffer position (max 1 scroll)
                  (window-children window)
                  (window-direction window)
                  (window-proportion window))))

;;; ---- The layout -------------------------------------------------------------
;;;
;;; A rectangle is `(window x y width height)': what is drawn where, in
;;; terminal cells, with the window's mode line already taken off the height.

(define (window-layout window x y width height)
  "Return the rectangles of WINDOW's windows inside X, Y, WIDTH and HEIGHT.

A split gives the odd cell of an odd width or height to the second child,
which is what keeps the separators of two side-by-side windows in line: a
frame 81 wide is two windows 40 wide with the separator between them."
  (if (window-leaf? window)
    (list (list window x y (max 1 width) (max 1 height)))
    (let ((direction (window-direction window))
          (first (car (window-children window)))
          (second (cadr (window-children window)))
          (half? (= (window-proportion window) 1/2)))
      (if (eq? direction 'horizontal)
        (let* ((left (if half? (quotient width 2)
                       (max 1 (round (* width (window-proportion window))))))
               (right (max 1 (- width left 1))))
          (append (window-layout first x y left height)
                  (window-layout second (+ x left 1) y right height)))
        (let* ((top (if half? (quotient height 2)
                      (max 1 (round (* height (window-proportion window))))))
               (bottom (max 1 (- height top 1))))
          (append (window-layout first x y width top)
                  (window-layout second x (+ y top 1) width bottom)))))))
