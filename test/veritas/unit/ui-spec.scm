;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for (navigisto ui), the terminal frame drawn from a window
;;; tree.
;;;
;;; The case that matters is the one the interactive browser died on: a
;;; layout rectangle is `(window x y width height)', and a drawing that
;;; matched `(x y width height)' failed on the first frame.  So the tests
;;; draw a frame to a string, with one window and with a split, and read
;;; the page back out of what was drawn.

;;; Code:

(define-module (veritas unit ui-spec)
  #:use-module (navigisto browse)
  #:use-module (navigisto buffer)
  #:use-module (navigisto ui)
  #:use-module (navigisto window)
  #:use-module (srfi srfi-13)
  #:use-module (veritas support)
  #:use-module (veritas veritas)
  #:export (spec))

(define (occurrences text needle)
  "Return how many times NEEDLE appears in TEXT."
  (let loop ((start 0) (count 0))
    (let ((at (string-contains text needle start)))
      (if at
        (loop (+ at (string-length needle)) (+ count 1))
        count))))

(define (draw frame)
  "Return what FRAME is drawn as at 30 columns and 8 lines."
  (navigisto-frame! frame)
  (let ((output (open-output-string)))
    (ui-draw #:output output #:width 30 #:height 8)
    (get-output-string output)))

(define ui-test-suite
  (suite "ui test suite"
    #:shuffle? #f #:concurrent? #f
    (test "A Browser With No Page Draws Its Start"
      (let ((page (navigisto-session))
            (tree (navigisto-frame)))
        (dynamic-wind
          (lambda ()
            (navigisto-session! #f)
            (navigisto-frame! #f))
          (lambda ()
            (let ((drawn (draw (navigisto-frame))))
              (assert-true (contains? drawn "C-x C-f")
                #:name "The start says how to open a URL")
              (assert-true (contains? drawn "*navigisto*")
                #:name "And the frame has a buffer to show")))
          (lambda ()
            (navigisto-session! page)
            (navigisto-frame! tree)))))

    (test "A Frame Is Drawn From Its Window's Rectangle"
      (let* ((buffer (make-buffer 'ui-test #:text "one\ntwo"))
             (frame (make-window buffer))
             (drawn (draw frame)))
        (assert-true (contains? drawn "one")
          #:name "The page's first line is drawn")
        (assert-true (contains? drawn "two")
          #:name "And its second line is drawn")))

    (test "A Split Frame Is Drawn Twice"
      (let* ((buffer (make-buffer 'ui-split #:text "one\ntwo"))
             (frame (window-split (make-window buffer) 'horizontal))
             (drawn (draw frame)))
        (assert-true (contains? drawn "one")
          #:name "The page is drawn in the first window")
        (assert-equal #:expect 2 #:got (occurrences drawn "one")
          #:name "And again in the second")))))

(define (spec)
  (veritas-run ui-test-suite))
