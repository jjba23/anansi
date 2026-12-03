;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for (navigisto theme), the faces a window draws with.
;;;
;;; The case that matters is the one a terminal did not have: a face is a
;;; name for a meaning, and a window needs the colour that meaning is drawn
;;; in.  So every face here is asserted to answer a colour and not a name,
;;; and the two attributes that cannot stand alone -- `inverse', which is two
;;; colours exchanged, and `dim', which is a colour moved towards the page --
;;; are asserted to have been resolved rather than passed on.

;;; Code:

(define-module (veritas unit theme-spec)
  #:use-module (navigisto faces)
  #:use-module (navigisto theme)
  #:use-module (navigisto util)
  #:use-module (veritas veritas)
  #:export (spec))

(define (style face key)
  (alist-ref (theme-face-style face) key #f))

(define theme-test-suite
  (suite "theme test suite"
    #:shuffle? #f #:concurrent? #f
    (test "A Colour Is A Name Or A Colour"
      (assert-equal #:expect "#61afef" #:got (theme-color 'blue)
        #:name "A named colour is the palette's")
      (assert-equal #:expect "#61afef" #:got (theme-color "blue")
        #:name "And it is named by a string as well as a symbol")
      (assert-equal #:expect "#123456" #:got (theme-color "#123456")
        #:name "A colour written out is the colour it says")
      (assert-equal #:expect #f #:got (theme-color 'nothing-here)
        #:name "A name the theme has no colour for is no colour"))

    (test "A Face Is Drawn In Colours A Window Can Use"
      (assert-equal #:expect (theme-color 'blue) #:got (style 'link 'foreground)
        #:name "A link is blue")
      (assert-true (style 'link 'underline)
        #:name "And underlined")
      (assert-true (style 'bold 'bold)
        #:name "Bold is bold")
      (assert-equal #:expect (theme-foreground) #:got (style 'bold 'foreground)
        #:name "And is the page's own colour, since it names none")
      (assert-equal #:expect (theme-background) #:got (style 'link 'background)
        #:name "A face that names no background is the page's"))

    (test "A Face Is Drawn In What It Inherits And What It Adds"
      (define-face! 'theme-test-inherits '(:inherit link :foreground "red"))
      (assert-true (style 'theme-test-inherits 'underline)
        #:name "It inherits the underline a link has")
      (assert-equal #:expect (theme-color 'red) #:got (style 'theme-test-inherits 'foreground)
        #:name "And its own colour is what is drawn"))

    (test "Inverse Is Two Colours Exchanged"
      (assert-equal #:expect (theme-background) #:got (style 'mode-line 'foreground)
        #:name "An inverse face's text is the page's colour")
      (assert-equal #:expect (theme-foreground) #:got (style 'mode-line 'background)
        #:name "And its bar is the page's text colour"))

    (test "Dim Is A Colour Moved Towards The Page"
      (let ((dim (style 'mode-line-inactive 'foreground)))
        (assert-true (not (equal? dim (theme-foreground)))
          #:name "A dim face is not drawn in the page's own colour")
        (assert-equal #:expect (mix-color (theme-foreground) (theme-background) 0.45)
          #:got dim
          #:name "It is the page's colour moved towards the page")))

    (test "A Face Nothing Defines Is The Page"
      (assert-equal #:expect (theme-foreground)
        #:got (style 'no-such-face 'foreground)
        #:name "An unknown face is the default face")
      (assert-true (not (style 'no-such-face 'bold))
        #:name "And adds nothing to it"))

    (test "A Colour Is Mixed Between Two Colours"
      (assert-equal #:expect "#000000"
        #:got (mix-color "#000000" "#ffffff" 0)
        #:name "Nothing mixed is the first colour")
      (assert-equal #:expect "#ffffff"
        #:got (mix-color "#000000" "#ffffff" 1)
        #:name "All of it mixed is the second")
      (assert-equal #:expect "#808080"
        #:got (mix-color "#000000" "#ffffff" 0.5)
        #:name "Half of it is half way"))))

(define (spec)
  (veritas-run theme-test-suite))
