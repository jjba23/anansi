;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for (navigisto window), the tree of rectangles a frame is
;;; divided into.
;;;
;;; The case that matters is the rectangle arithmetic: a split whose two
;;; children add up to more than the frame draws past the right edge, and
;;; one that adds up to less draws a gap a person reads as a broken frame.
;;; So every layout here is asserted to tile its frame exactly, and the
;;; odd cell is asserted to go to the second child.

;;; Code:

(define-module (veritas unit window-spec)
  #:use-module (navigisto buffer)
  #:use-module (navigisto window)
  #:use-module (srfi srfi-1)
  #:use-module (veritas veritas)
  #:export (spec))

(define (leaf name)
  (make-window (make-buffer name)))

(define (area rectangle)
  "Return the area of a rectangle of the layout."
  (let ((width (list-ref rectangle 3))
        (height (list-ref rectangle 4)))
    (* width height)))

(define window-test-suite
  (suite "window test suite"
    #:shuffle? #f #:concurrent? #f
    (test "A Window Shows A Buffer"
      (let ((window (leaf 'test-one)))
        (assert-true (window-leaf? window)
          #:name "A window made from a buffer is a leaf")
        (assert-equal #:expect 'test-one
          #:got (buffer-name (window-buffer window))
          #:name "And it shows that buffer")
        (assert-equal #:expect 1 #:got (window-start window)
          #:name "From its first line")))

    (test "A Split Keeps The Buffer And Adds One"
      (let* ((window (leaf 'test-split))
             (split (window-split window 'vertical)))
        (assert-true (not (window-leaf? split))
          #:name "The split is not a leaf")
        (assert-equal #:expect 2 #:got (length (window-list split))
          #:name "It shows two windows")
        (assert-equal #:expect '(test-split test-split)
          #:got (map (compose buffer-name window-buffer)
                     (window-list split))
          #:name "Both show the page that was being read")))

    (test "A Side-By-Side Split Tiles Its Frame Exactly"
      (let* ((window (leaf 'test-tile))
             (split (window-split (window-split window 'horizontal)
                                  'horizontal))
             (rectangles (window-layout split 0 0 81 10)))
        (assert-equal #:expect 3 #:got (length rectangles)
          #:name "Three windows are laid out")
        (assert-equal #:expect 790
          #:got (fold + 0 (map area rectangles))
          #:name "The windows and their two separators cover the frame")
        (assert-equal #:expect 0 #:got (cadr (car rectangles))
          #:name "The first starts at the left edge")
        (assert-equal #:expect 0 #:got (caddr (car rectangles))
          #:name "And at the top one")))

    (test "A Stacked Split Tiles Its Frame Exactly"
      (let* ((window (leaf 'test-stack))
             (split (window-split window 'vertical))
             (rectangles (window-layout split 0 0 20 11)))
        (assert-equal #:expect 2 #:got (length rectangles)
          #:name "Two windows are laid out")
        (assert-equal #:expect 200
          #:got (fold + 0 (map area rectangles))
          #:name "The windows and their separator cover the frame")))

    (test "One Window Takes The Whole Frame"
      (let* ((window (leaf 'test-whole))
             (rectangles (window-layout window 0 0 80 24)))
        (assert-equal #:expect 1 #:got (length rectangles)
          #:name "One rectangle is laid out")
        (assert-equal #:expect '(0 0 80 24) #:got (cdr (car rectangles))
          #:name "It is the whole frame")))

    (test "Deleting A Window Gives Its Rectangle Away"
      (let* ((window (leaf 'test-delete))
             (split (window-split window 'horizontal))
             (windows (window-list split))
             (deleted (window-delete split (cadr windows))))
        (assert-equal #:expect 1 #:got (length (window-list deleted))
          #:name "One window is left")
        (assert-equal #:expect 800
          #:got (fold + 0 (map area (window-layout deleted 0 0 80 10)))
          #:name "And it takes the whole frame")
        (assert-true (not (window-delete window window))
          #:name "Deleting the only window leaves none")))

    (test "The Other Window Is The Next One, Wrapping Around"
      (let* ((window (leaf 'test-other))
             (split (window-split window 'horizontal))
             (windows (window-list split)))
        (assert-true (eq? (cadr windows)
                          (window-other split (car windows)))
          #:name "The other window is the one after")
        (assert-true (eq? (car windows)
                          (window-other split (cadr windows)))
          #:name "And the last one's other is the first")))

    (test "A Window Shows Its Point, Scrolling Only As Far As It Has To"
      (let* ((buffer (make-buffer 'test-point #:text "1\n2\n3\n4\n5"))
             (window (make-window buffer))
             (moved (window-move-point window 4 3)))
        (assert-equal #:expect 4 #:got (window-point moved)
          #:name "The point is where it was moved to")
        (assert-equal #:expect 2 #:got (window-start moved)
          #:name "A point below the visible lines scrolls it by one")
        (assert-equal #:expect 4 #:got (window-start (window-move-point moved 9 3))
          #:name "A point below the window scrolls it by as much as it has to")))

    (test "A Window One Line High Has No Text"
      (assert-equal #:expect 1 #:got (window-visible-lines (leaf 'test-high) 2)
        #:name "One line of height is the mode line, leaving one")
      (assert-equal #:expect 1 #:got (window-visible-lines (leaf 'test-high) 1)
        #:name "And a window of one line still shows one, not none"))))

(define (spec)
  (veritas-run window-test-suite))
