;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; A face is a name for a set of display attributes, the way it is in
;;; Emacs: the renderer says a stretch of a page is a `link', and the
;;; display asks this module what a link looks like in the window it is
;;; drawing in.
;;;
;;; The terminal used to answer that question with an escape sequence, and a
;;; window cannot read an escape: it can draw a colour, a weight and a
;;; slant.  So the same faces are answered here as those attributes, with a
;;; palette that names sixteen colours the way a terminal does -- `blue',
;;; `bright-black' -- so that a face written for this browser before it had
;;; a window is a face that still means what it said.
;;;
;;; `dim' and `inverse' are resolved here too, because they are the two
;;; attributes that cannot be drawn alone: `dim' is a colour mixed towards
;;; the background it is drawn on, and `inverse' is two colours exchanged.

;;; Code:

(define-module (navigisto theme)
  #:use-module (ice-9 format)
  #:use-module (navigisto faces)
  #:use-module (navigisto util)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (theme-background
            theme-foreground
            theme-border
            theme-font
            theme-font-size
            theme-font-size!
            theme-font-size-default
            theme-corner-radius
            theme-color
            theme-face-style
            define-theme-color!
            mix-color))

;;; The palette is a value a settings file can change, and it is read at
;;; every drawing rather than at start-up, which is what makes a face that
;;; is redefined take effect on the next keystroke.
(define *palette* (make-hash-table))

(define (default-palette!)
  "Name the sixteen terminal colours the way a dark page reads them.

A face says `blue' rather than `#61afef' because a face is a name for a
meaning -- a link is a link in every theme -- and the colour a meaning is
drawn with is the theme's to choose."
  (hash-clear! *palette*)
  (for-each
   (lambda (pair) (hash-set! *palette* (car pair) (cadr pair)))
   '((black "#22272e")
     (red "#e06c75")
     (green "#98c379")
     (yellow "#e5c07b")
     (blue "#61afef")
     (magenta "#c678dd")
     (cyan "#56b6c2")
     (white "#dcdfe4")
     (bright-black "#5c6370")
     (bright-red "#ef7d87")
     (bright-green "#a5d6a7")
     (bright-yellow "#f0d399")
     (bright-blue "#7cb8f8")
     (bright-magenta "#dda0dd")
     (bright-cyan "#78d5d5")
     (bright-white "#ffffff")
     ;; The four colours the window itself is drawn with, which are not
     ;; terminal colours because a terminal never draws a slider.
     (background "#16191d")
     (foreground "#d8dee4")
     (border "#2b313a")
     (slider "#4a5462")
     (slider-track "#22272e")
     (cursor "#7cb8f8")))
  *palette*)

(default-palette!)

(define (theme-color name)
  "Return the colour NAME names as `#rrggbb', or #f when it names none.

A colour is a name in the palette, or `#rrggbb' written out, because a face
that wants a colour this theme has no name for can still say the colour.
A name nothing defines answers #f rather than a colour: a page drawn in the
wrong colour is worse than a page drawn in the browser's own."
  (let ((written (if (symbol? name) (symbol->string name) name)))
    (and (string? written)
      (not (string-empty? written))
      (if (char=? (string-ref written 0) #\#)
        (and (= 7 (string-length written)) written)
        (hash-ref *palette* (string->symbol written) #f)))))

(define (define-theme-color! name color)
  "Name COLOR as NAME in the palette, and return NAME.

This is what a settings file writes to give a theme its own colours, and it
is the reason the palette is a table and not a constant."
  (hash-set! *palette* (if (symbol? name) name (string->symbol name)) color)
  name)

(define (theme-background)
  "Return the colour a page is drawn on."
  (or (theme-color 'background) "#16191d"))

(define (theme-foreground)
  "Return the colour a page's own text is drawn in."
  (or (theme-color 'foreground) "#d8dee4"))

(define (theme-border)
  "Return the colour a window's separators and its mode line frame are drawn in."
  (or (theme-color 'border) "#2b313a"))

(define (theme-font)
  "Return the family the page is drawn in.

A browser whose reader wraps at a column needs a face whose columns line up,
so this is a monospace family and every drawing assumes it: the display
list is in cells, and a cell is one character wide.
shortcut: a proportional face would need the window to lay the page out
itself, which is the toolkit's reading rather than the browser's."
  (or (theme-color 'font) "Monospace"))

;;; The size is a parameter and not a constant, because a page read at one
;;; size is a page some people cannot read: zooming is a command, and a
;;; command changes a value rather than a file.
(define *font-size-default* 13)

(define (theme-font-size-default)
  "Return the size the page is drawn at when it is not zoomed."
  *font-size-default*)

(define *font-size* (make-parameter *font-size-default*))

(define (theme-font-size)
  "Return the size in points the page is drawn at."
  (*font-size*))

(define (theme-font-size! size)
  "Make SIZE the size the page is drawn at, and return it.

A size under six points is a page nobody can read and one over seventy-two
is a word per screen, so the range is clamped rather than refused: a person
holding a zoom key down is a person who wants the largest page there is."
  (*font-size* (max 6 (min 72 (inexact->exact (round size)))))
  (*font-size*))

(define (theme-corner-radius)
  "Return the radius the popup of completions is drawn with."
  4)

;;; ---- Colours that are made rather than named -------------------------------

(define (hex-bytes color)
  "Return the red, green and blue of COLOR, or #f when it is not `#rrggbb'."
  (let ((written (theme-color color)))
    (and written
      (list (string->number (substring written 1 3) 16)
            (string->number (substring written 3 5) 16)
            (string->number (substring written 5 7) 16)))))

(define (mix-color one two amount)
  "Return ONE mixed AMOUNT of the way towards TWO, as `#rrggbb'.

This is how `dim' is drawn without a second palette: a page's dim text is
its text's own colour moved towards the page, so it is dim in every theme
and not only in the one this file happens to name."
  (let ((first (hex-bytes one))
        (second (hex-bytes two)))
    (if (and first second)
      (format #f "#~2,'0x~2,'0x~2,'0x"
              (inexact->exact (round (+ (car first)
                                        (* amount (- (car second) (car first))))))
              (inexact->exact (round (+ (cadr first)
                                        (* amount (- (cadr second) (cadr first))))))
              (inexact->exact (round (+ (caddr first)
                                        (* amount (- (caddr second) (caddr first)))))))
      (or (theme-color one) (theme-color two) (theme-foreground)))))

;;; ---- Faces as a window draws them ------------------------------------------

(define (theme-face-style name)
  "Return what NAME is drawn as: colours, weight and the lines on it.

The answer is an alist of `foreground', `background', `bold', `italic',
`underline' and `strike-through'.  A face that was never defined is the
default face rather than an error, because a settings file naming a face
this release does not have leaves the page readable -- which is what a face
name is for."
  (let* ((own (face-attribute name ':foreground #f))
         (behind (face-attribute name ':background #f))
         (text (or (theme-color own) (theme-foreground)))
         (background (or (theme-color behind) (theme-background)))
         (foreground (if (face-attribute name ':dim #f)
                       (mix-color text background 0.45)
                       text))
         (inverse (face-attribute name ':inverse #f)))
    (if inverse
      (list (cons 'foreground background)
            (cons 'background foreground)
            (cons 'bold (eq? 'bold (face-attribute name ':weight #f)))
            (cons 'italic (eq? 'italic (face-attribute name ':slant #f)))
            (cons 'underline (not (not (face-attribute name ':underline #f))))
            (cons 'strike-through
                  (not (not (face-attribute name ':strike-through #f)))))
      (list (cons 'foreground foreground)
            (cons 'background background)
            (cons 'bold (eq? 'bold (face-attribute name ':weight #f)))
            (cons 'italic (eq? 'italic (face-attribute name ':slant #f)))
            (cons 'underline (not (not (face-attribute name ':underline #f))))
            (cons 'strike-through
                  (not (not (face-attribute name ':strike-through #f))))))))
