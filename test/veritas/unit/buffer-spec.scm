;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for (navigisto buffer), the text of a page and the faces on
;;; it.
;;;
;;; The case that matters is a deletion: a buffer whose runs still cover
;;; the characters that were removed draws a link over the words that
;;; follow it, so a person clicks one link and opens another.  The runs are
;;; therefore checked after an insertion in the middle, after a deletion
;;; inside a run, and after a deletion at the edge of two.

;;; Code:

(define-module (veritas unit buffer-spec)
  #:use-module (navigisto buffer)
  #:use-module (srfi srfi-1)
  #:use-module (veritas veritas)
  #:export (spec))

(define buffer-test-suite
  (suite "buffer test suite"
    #:shuffle? #f #:concurrent? #f
    (test "A New Buffer Holds What It Was Given"
      (let ((buffer (make-buffer 'test-new #:text "one\ntwo")))
        (assert-equal #:expect "one\ntwo" #:got (buffer-text buffer)
          #:name "The text is kept as it was given")
        (assert-equal #:expect 7 #:got (buffer-length buffer)
          #:name "The length is the length of the text")
        (assert-equal #:expect 0 #:got (buffer-point buffer)
          #:name "The point is at the start")
        (assert-equal #:expect 'fundamental-mode #:got (buffer-major-mode buffer)
          #:name "And the major mode is the fundamental one")))

    (test "A Buffer Is Found By Its Name"
      (let ((buffer (get-buffer-create 'test-find)))
        (assert-true (eq? buffer (find-buffer 'test-find))
          #:name "A buffer that was made is found")
        (assert-true (eq? buffer (get-buffer-create 'test-find))
          #:name "And asking for it again answers the same one")
        (assert-true (not (find-buffer 'test-never-made))
          #:name "A buffer never made is not found")
        (kill-buffer buffer)
        (assert-true (not (find-buffer 'test-find))
          #:name "And a killed buffer is not found")))

    (test "Inserting Puts The Point After The Text"
      (let ((buffer (make-buffer 'test-insert)))
        (buffer-insert buffer "abc")
        (assert-equal #:expect "abc" #:got (buffer-text buffer)
          #:name "The text is inserted")
        (assert-equal #:expect 3 #:got (buffer-point buffer)
          #:name "And the point ends after it")
        (buffer-insert buffer "de")
        (assert-equal #:expect "abcde" #:got (buffer-text buffer)
          #:name "A second insertion follows the first")))

    (test "A Face Is Read At A Position"
      (let ((buffer (make-buffer 'test-face)))
        (buffer-insert buffer "plain ")
        (buffer-insert buffer "link" #:face 'link
                       #:properties '((navigisto-url . "https://one.invalid")))
        (buffer-insert buffer " tail")
        (assert-equal #:expect 'link #:got (buffer-face-at buffer 7)
          #:name "The link's first character is the link face")
        (assert-equal #:expect 'link #:got (buffer-face-at buffer 9)
          #:name "And so is its last")
        (assert-equal #:expect 'default #:got (buffer-face-at buffer 12)
          #:name "The text after it is the default face")
        (assert-equal #:expect "https://one.invalid"
          #:got (buffer-property-at buffer 7 'navigisto-url)
          #:name "The URL is read back as a property")))

    (test "Inserting In The Middle Moves The Runs After It"
      (let ((buffer (make-buffer 'test-middle)))
        (buffer-insert buffer "aa")
        (buffer-insert buffer "bb" #:face 'link
                       #:properties '((navigisto-url . "https://two.invalid")))
        (buffer-insert buffer "cc")
        (buffer-point! buffer 2)
        (buffer-insert buffer "XX")
        (assert-equal #:expect "aaXXbbcc" #:got (buffer-text buffer)
          #:name "The text is inserted where the point was")
        (assert-equal #:expect 'link #:got (buffer-face-at buffer 5)
          #:name "The link is still the link after being moved")
        (assert-equal #:expect "https://two.invalid"
          #:got (buffer-property-at buffer 5 'navigisto-url)
          #:name "And its URL moved with it")
        (assert-equal #:expect 'default #:got (buffer-face-at buffer 2)
          #:name "The inserted text is the default face")))

    (test "Deleting Inside A Run Keeps The Rest Of It"
      (let ((buffer (make-buffer 'test-delete-in)))
        (buffer-insert buffer "abcdefghij" #:face 'code)
        (buffer-delete-region buffer 3 6)
        (assert-equal #:expect "abcghij" #:got (buffer-text buffer)
          #:name "The deleted characters are gone")
        (assert-equal #:expect 'code #:got (buffer-face-at buffer 0)
          #:name "The text before the deletion keeps its face")
        (assert-equal #:expect 'code #:got (buffer-face-at buffer 4)
          #:name "And the text after it keeps the same face")
        (assert-equal #:expect 7 #:got (buffer-length buffer)
          #:name "The buffer is as long as what is left")))

    (test "Deleting At The Edge Of Two Runs Keeps The Second"
      (let ((buffer (make-buffer 'test-delete-edge)))
        (buffer-insert buffer "one")
        (buffer-insert buffer "two" #:face 'link
                       #:properties '((navigisto-url . "https://two.invalid")))
        (buffer-delete-region buffer 0 3)
        (assert-equal #:expect "two" #:got (buffer-text buffer)
          #:name "The plain text is gone")
        (assert-equal #:expect 'link #:got (buffer-face-at buffer 0)
          #:name "And the link starts the buffer, still a link")
        (assert-equal #:expect "https://two.invalid"
          #:got (buffer-property-at buffer 0 'navigisto-url)
          #:name "With its URL unchanged")))

    (test "The Runs Of A Region Cover It With No Gap"
      (let ((buffer (make-buffer 'test-runs)))
        (buffer-insert buffer "aa")
        (buffer-insert buffer "b" #:face 'bold)
        (buffer-insert buffer "cc")
        (let ((runs (buffer-runs-in buffer 0 (buffer-length buffer))))
          (assert-equal #:expect 5
            #:got (fold + 0 (map run-length runs))
            #:name "The runs are as long as the text")
          (assert-equal #:expect 'default #:got (run-face (car runs))
            #:name "The first run is the default face")
          (assert-equal #:expect 'bold #:got (run-face (cadr runs))
            #:name "And the middle one is the bold face"))))

    (test "The Next Link Is Found By Its Property"
      (let ((buffer (make-buffer 'test-links)))
        (buffer-insert buffer "go ")
        (buffer-insert buffer "one" #:face 'link
                       #:properties '((navigisto-url . "https://one.invalid")))
        (buffer-insert buffer " and ")
        (buffer-insert buffer "two" #:face 'link
                       #:properties '((navigisto-url . "https://two.invalid")))
        (assert-equal #:expect 3 #:got (buffer-next-property buffer 'navigisto-url 0)
          #:name "The first link is found from the start")
        (assert-equal #:expect 11
          #:got (buffer-next-property buffer 'navigisto-url 6)
          #:name "The next link is found from after the first")
        (assert-true (not (buffer-next-property buffer 'navigisto-url 14))
          #:name "And past the last there is none")
        (assert-equal #:expect 11
          #:got (buffer-previous-property buffer 'navigisto-url 14)
          #:name "The last link before a position is found backwards")))

    (test "Lines Are Counted From One"
      (let ((buffer (make-buffer 'test-lines #:text "one\ntwo\nthree")))
        (assert-equal #:expect '("one" "two" "three") #:got (buffer-lines buffer)
          #:name "The lines are the text split at its newlines")
        (assert-equal #:expect 1 #:got (buffer-line-number buffer 0)
          #:name "The start is on the first line")
        (assert-equal #:expect 2 #:got (buffer-line-number buffer 5)
          #:name "The second line is counted")
        (assert-equal #:expect 4 #:got (buffer-line-start buffer 6)
          #:name "The second line starts after the newline")
        (assert-equal #:expect 4 #:got (buffer-goto-line buffer 2)
          #:name "And a line is found by its number")))))

(define (spec)
  (veritas-run buffer-test-suite))
