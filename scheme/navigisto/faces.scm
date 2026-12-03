;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; A face is a name for a set of display attributes, the way it is in Emacs:
;;; the renderer says a stretch of a page is a `link', and the display asks
;;; this module what a link looks like on the terminal it is drawing on.
;;;
;;; That indirection is the whole point of a face.  An engine answers with
;;; HTML, and the browser decides what a heading or a link looks like; a face
;;; that was spelled into the renderer would be a colour the person could not
;;; change, and a face named here is a colour in a settings file.
;;;
;;; `:inherit' is merged parent first and then the face's own attributes, so a
;;; face can say what it adds to another rather than what it repeats; the
;;; merging is by key, so `(:weight . bold)' on a child overrides the parent's
;;; weight and leaves the parent's colour in place.

;;; Code:

(define-module (navigisto faces)
  #:use-module (ice-9 format)
  #:use-module (navigisto util)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (srfi srfi-9)
  #:export (define-face!
            face-plist
            face-attribute
            face-sgr
            face-apply
            face-names
            sgr-reset
            color-sgr))

(define sgr-reset "\x1b[0m")

(define *faces* (make-hash-table))

(define (define-face! name plist)
  "Define the face NAME with PLIST, replacing a previous definition.

A face's plist is read as keyword/value pairs: `(:foreground \"blue\"
:underline #t)'.  The attributes are `:foreground', `:background',
`:weight' (bold or light), `:slant' (italic), `:underline', `:inverse',
`:strike-through', `:dim' and `:inherit'."
  (hash-set! *faces* name plist)
  name)

(define (plist-ref plist key default)
  "Return the value KEY names in PLIST, or DEFAULT."
  (let ((tail (memq key plist)))
    (if (and tail (pair? (cdr tail))) (cadr tail) default)))

(define (plist-without plist keys)
  "Return PLIST without the pairs whose keys are in KEYS."
  (let loop ((plist plist) (out '()))
    (if (or (null? plist) (null? (cdr plist)))
      (reverse out)
      (let ((key (car plist)) (value (cadr plist)))
        (if (memq key keys)
          (loop (cddr plist) out)
          (loop (cddr plist) (cons value (cons key out))))))))

(define (plist-merge base extra)
  "Return BASE with every pair of EXTRA written over it, key by key."
  (append (plist-without base (let loop ((extra extra) (keys '()))
                                (if (or (null? extra) (null? (cdr extra)))
                                  (reverse keys)
                                  (loop (cddr extra) (cons (car extra) keys)))))
          extra))

(define (face-inherited name seen)
  "Return the attributes NAME inherits, with SEEN naming the faces above it."
  (let ((own (hash-ref *faces* name '())))
    (let ((inherit (plist-ref own ':inherit #f)))
      (let ((parents (cond ((not inherit) '())
                           ((list? inherit) inherit)
                           (else (list inherit)))))
        (fold (lambda (parent plist)
                (if (memq parent seen)
                  plist ;; a cycle is reported as it is, not followed
                  (plist-merge plist (face-plist-seen parent
                                                      (cons name seen)))))
              '()
              parents)))))

(define (face-plist-seen name seen)
  (plist-merge (face-inherited name seen)
               (hash-ref *faces* name '())))

(define (face-plist name)
  "Return the attributes of NAME, with the faces it inherits merged in.

A face that was never defined is the empty face rather than an error: a
settings file naming a face this release does not have leaves the page
readable, and the browser says so in the echo area instead."
  (face-plist-seen name '()))

(define* (face-attribute name attribute #:optional default)
  "Return the ATTRIBUTE of NAME, or DEFAULT when the face has none."
  (plist-ref (face-plist name) attribute default))

(define (face-names)
  "Return the names of every defined face, in a stable order."
  (sort (hash-map->list (lambda (name plist) name) *faces*)
        (lambda (a b) (string<? (symbol->string a) (symbol->string b)))))

;;; ---- Colours ---------------------------------------------------------------

(define (named-color color)
  "Return the index of a named colour, 0 to 7, or #f when it is not one.

`bright-red' is red at 8 more than red's own index, which is how the
sixteen colour terminals name their second eight."
  (define (index name)
    (case name
      ((black) 0) ((red) 1) ((green) 2) ((yellow) 3)
      ((blue) 4) ((magenta) 5) ((cyan) 6) ((white) 7)
      (else #f)))
  (let ((bright (string-prefix? "bright-" color))
        (name (string->symbol (if (string-prefix? "bright-" color)
                                (substring color 7 (string-length color))
                                color))))
    (let ((base (index name)))
      (and base (if bright (+ base 8) base)))))

(define (hex-color color)
  "Return the red, green and blue of `#rrggbb', or #f when COLOR is not one."
  (and (= (string-length color) 7)
    (char=? (string-ref color 0) #\#)
    (let ((red (string->number (substring color 1 3) 16))
          (green (string->number (substring color 3 5) 16))
          (blue (string->number (substring color 5 7) 16)))
      (and red green blue (list red green blue)))))

(define* (color-sgr color #:key (background? #f))
  "Return the escape parameters drawing COLOR, or #f when it names none.

A colour is one of sixteen names, or `#rrggbb' where the terminal
answers to the 24-bit form; a terminal that answers to neither draws the
text as it is, because a page with no colour is still a page to read."
  (let ((index (named-color color))
        (rgb (hex-color color)))
    (cond (rgb (format #f "~a;2;~a;~a;~a"
                       (if background? 48 38)
                       (car rgb) (cadr rgb) (caddr rgb)))
          ((not index) #f)
          ((< index 8) (number->string (+ index (if background? 40 30))))
          (else (number->string (+ (- index 8) (if background? 100 90)))))))

;;; ---- Faces as escape sequences ----------------------------------------------

(define (face-sgr name)
  "Return the escape parameters that draw NAME, without the escape around them.

The answer is the text between `\\e[' and `m', so an empty string is a face
that draws nothing -- and a face that draws nothing is not wrapped in an
escape, because wrapping it would hide the terminal's own choice of colour."
  (let* ((plist (face-plist name))
         (foreground (plist-ref plist ':foreground #f))
         (background (plist-ref plist ':background #f))
         (weight (plist-ref plist ':weight #f))
         (slant (plist-ref plist ':slant #f))
         (underline (plist-ref plist ':underline #f))
         (inverse (plist-ref plist ':inverse #f))
         (strike (plist-ref plist ':strike-through #f))
         (dim (plist-ref plist ':dim #f)))
    (string-join
     (filter-map
      identity
      (list (case weight ((bold) "1") ((light) "2") (else #f))
            (case slant ((italic) "3") (else #f))
            (and underline "4")
            (and dim "2")
            (and inverse "7")
            (and strike "9")
            (and foreground (color-sgr foreground))
            (and background (color-sgr background #:background? #t))))
     ";")))

(define (face-apply name text)
  "Return TEXT drawn in NAME, as the escape sequences a terminal reads.

TEXT with no escape is what a face that draws nothing answers: the
terminal's own colours are the person's choice, and a browser that reset
them here would be overriding it on every line."
  (let ((sgr (face-sgr name)))
    (if (string-empty? sgr)
      text
      (string-append "\x1b[" sgr "m" text sgr-reset))))

;;; ---- The faces the browser itself names -------------------------------------
;;;
;;; These are the faces the renderer refers to by name.  A settings file can
;;; redefine any of them, and a face it adds is one the renderer can be told
;;; to use, which is why they are values and not constants.

(define-face! 'default '())
(define-face! 'bold '(:weight bold))
(define-face! 'italic '(:slant italic))
(define-face! 'underline '(:underline #t))
(define-face! 'strike-through '(:strike-through #t))
(define-face! 'small-text '(:dim #t))
(define-face! 'shadow '(:foreground "bright-black"))
(define-face! 'dim '(:dim #t))
(define-face! 'highlight '(:inverse #t))
(define-face! 'region '(:inverse #t))
(define-face! 'link '(:foreground "blue" :underline #t))
(define-face! 'link-visited '(:foreground "magenta" :underline #t))
(define-face! 'button '(:foreground "cyan" :underline #t))
(define-face! 'code '(:foreground "magenta"))
(define-face! 'verbatim '(:foreground "green"))
(define-face! 'success '(:foreground "green" :weight bold))
(define-face! 'warning '(:foreground "yellow" :weight bold))
(define-face! 'error '(:foreground "red" :weight bold))
(define-face! 'isearch '(:foreground "black" :background "yellow" :weight bold))
(define-face! 'mode-line '(:inverse #t :weight bold))
(define-face! 'mode-line-inactive '(:dim #t))
(define-face! 'header-line '(:inverse #t))
(define-face! 'minibuffer-prompt '(:weight bold :foreground "blue"))
(define-face! 'completions-highlight '(:foreground "blue" :weight bold))
(define-face! 'heading-1 '(:foreground "blue" :weight bold :underline #t))
(define-face! 'heading-2 '(:foreground "cyan" :weight bold))
(define-face! 'heading-3 '(:foreground "magenta" :weight bold))
(define-face! 'heading-4 '(:weight bold))
(define-face! 'list-marker '(:foreground "bright-black"))
(define-face! 'image-placeholder '(:foreground "bright-black" :slant italic))
