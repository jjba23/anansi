;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for (navigisto faces), the names the renderer gives a
;;; stretch of a page and the escape sequences the terminal is drawn with.
;;;
;;; A face that draws nothing has to draw nothing rather than reset:
;;; wrapping a line in an escape is a line that lost the terminal's own
;;; colours, and a person who chose them would be overridden on every line
;;; of every page.

;;; Code:

(define-module (veritas unit faces-spec)
  #:use-module (navigisto faces)
  #:use-module (veritas veritas)
  #:export (spec))

(define faces-test-suite
  (suite "faces test suite"
    #:shuffle? #f #:concurrent? #f
    (test "A Face Is Its Attributes"
      (assert-equal #:expect "1" #:got (face-sgr 'bold)
        #:name "A bold face is the bold attribute")
      (assert-equal #:expect "3" #:got (face-sgr 'italic)
        #:name "An italic face is the italic attribute")
      (assert-equal #:expect "4" #:got (face-sgr 'underline)
        #:name "An underlined face is the underline attribute")
      (assert-equal #:expect "7" #:got (face-sgr 'highlight)
        #:name "An inverse face is the inverse attribute"))

    (test "A Face That Draws Nothing Draws Nothing"
      (assert-equal #:expect "" #:got (face-sgr 'default)
        #:name "The default face is no escape at all")
      (assert-equal #:expect "text" #:got (face-apply 'default "text")
        #:name "And applying it to text returns the text untouched")
      (assert-equal #:expect "unknown-face-is-not-an-error"
        #:got (face-apply 'never-defined "unknown-face-is-not-an-error")
        #:name "A face this release does not have leaves the text readable"))

    (test "A Face Is Applied As An Escape"
      (assert-equal #:expect "\x1b[1mtext\x1b[0m"
        #:got (face-apply 'bold "text")
        #:name "Applying a face wraps the text in its escape and a reset"))

    (test "A Face Inherits Another"
      (define-face! 'test-inherits-parent
                    '(:foreground "red" :weight bold))
      (define-face! 'test-inherits-child
                    '(:inherit test-inherits-parent :underline #t))
      (assert-equal #:expect "1;4;31"
        #:got (face-sgr 'test-inherits-child)
        #:name "The child has its parent's attributes and its own")
      (assert-equal #:expect "red"
        #:got (face-attribute 'test-inherits-child ':foreground #f)
        #:name "An inherited attribute is read back by name"))

    (test "A Child's Attribute Is Written Over Its Parent's"
      (define-face! 'test-override-parent '(:foreground "red" :weight bold))
      (define-face! 'test-override-child
                    '(:inherit test-override-parent :weight light))
      (assert-equal #:expect "2;31"
        #:got (face-sgr 'test-override-child)
        #:name "The child's weight is written over the parent's, and the
colour is kept")
      (assert-equal #:expect "red"
        #:got (face-attribute 'test-override-child ':foreground #f)
        #:name "The colour the child did not name is the parent's"))

    (test "A Colour Is Named Or Written Out"
      (assert-equal #:expect "31" #:got (color-sgr "red")
        #:name "A named colour is its terminal index")
      (assert-equal #:expect "94" #:got (color-sgr "bright-blue")
        #:name "A bright colour is the second eight")
      (assert-equal #:expect "44" #:got (color-sgr "blue" #:background? #t)
        #:name "A background colour is the background index")
      (assert-equal #:expect "38;2;255;136;0" #:got (color-sgr "#ff8800")
        #:name "A written-out colour is the 24-bit form")
      (assert-true (not (color-sgr "chartreuse"))
        #:name "A colour the terminal cannot draw is not drawn"))))

(define (spec)
  (veritas-run faces-test-suite))
