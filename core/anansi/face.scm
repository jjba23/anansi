;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Faces: what the chrome's text looks like, as values (README.md, the chrome state; the Emacs
;; idea the manual borrows).
;;
;; A face is a name, a documentation paragraph, the CSS class a renderer draws
;; it with, and two attribute sets -- one for the light theme and one for the
;; dark one.  It is a value, not a stylesheet: `defface' writes it into a
;; registry the session owns, `faces-css' renders the registry as the stylesheet
;; the window installs, and `describe-face' reads it back.  Nothing here draws,
;; and nothing here knows a toolkit: the chrome's classes are the contract, and
;; the window is what turns them into pixels.
;;
;; *Why the core owns the palette.*  The chrome's classes already exist in the
;; native backend (`anansi-url', `anansi-tab-active', ...), and the backend
;; keeps no palette of its own: it says so in its own commentary.  A theme that
;; lived in the Rust crate would be a second home for the same defaults and a
;; rebuild away from a user's change; a theme that lives here is a value a mode
;; can redefine, a config row can choose, and `describe-face' can explain.  The
;; renderer stays a renderer.
;;
;; *Why two attribute sets and not one.*  `theme' is `light', `dark' or
;; `system', and `system' is a question only the window can answer: the core has
;; no display and no settings daemon.  So a face carries both sets, the session
;; publishes both stylesheets, and the window picks the one its system prefers.
;; A face with one set would force the core to guess, and a guess is a theme that
;; is wrong for half the people who chose `system'.
;;
;; *What an attribute is.*  The vocabulary is small on purpose, and every entry
;; is something GTK's CSS can say: `:foreground', `:background', `:weight'
;; (`normal' or `bold'), `:slant' (`normal' or `italic'), `:underline' (a
;; boolean), `:padding', `:box' (a CSS border), `:border-radius', `:opacity' (a
;; number from 0 through 1), `:shadow' (a CSS `box-shadow'), `:backdrop-blur'
;; (a CSS blur length, or a number of pixels, for the frosted glass a compositor
;; draws behind a translucent surface, saturated so the glass keeps its colour)
;; and `:transition' (a CSS `transition' shorthand, for motion between the
;; states a face renders).  A face is not a
;; stylesheet: a mode that needs a rule this vocabulary cannot say is a mode
;; that needs a new attribute, added here once.
;;
;; *Why appearance is a transformation of the registry.*  The frosted glass
;; switch, the opacity of a surface, the blur radius and the accent colour are
;; configuration, not a second palette: `apply-appearance!' rewrites the faces
;; the registry already holds, so a stylesheet is still one function of one
;; registry, a mode's redefinition still wins when it runs after, and a reload
;; can recompute the sheet from the table's default faces without a rebuild.
;;
;; Nothing here names an OS, a path, an environment variable or a toolkit, and
;; nothing here opens a socket (invariant 12).

(define-module (anansi face)
  #:declarative? #t
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-13)
  #:export (make-face-registry
            face-registry?
            face-registry-faces
            face-registry-ref
            face-registry-add!
            face-registry-snapshot
            restore-face-registry!
            face?
            face-name
            face-documentation
            face-class
            face-light
            face-dark
            face-attributes
            face-names
            face-themes
            face-attributes?
            defface
            define-default-faces!
            apply-appearance!
            faces-css
            face-css
            describe-face-text
            list-faces-text))

;; The two themes a face has attributes for.  `system' is not a third set: it is
;; the choice that asks the window which of these two to use.
(define face-themes
  '(light dark))

;; The attribute names a face may carry, in the order a description prints them.
;; The order is the CSS order a person reads: colour, then weight, then spacing.
;; `:hover` is the one attribute whose value is itself an attribute list: it
;; states what the element does while the pointer is over it (ADR-095), so a
;; mode redefining a face restyles the hover state with the face and the window
;; keeps no interaction sheet of its own.
(define %attribute-names
  '(:foreground :background :weight :slant :underline :font :padding :box
                :border-radius :opacity :shadow :backdrop-blur :transition
                :hover))

;; The two words `:weight' accepts, and the two `:slant' does.
(define %weights '(normal bold))
(define %slants '(normal italic))

;; Raise a `face-error' naming the refusing procedure and the sentence a person
;; reads.  A face mistake is its own layer, so a caller can catch it without
;; catching a mode's or a session's refusal.
(define (refuse procedure message . arguments)
  (apply scm-error 'face-error procedure message arguments (list #f)))

;; ====== The record ======

(define-record-type <face>
  (%make-face name documentation class light dark)
  %face?
  ;; The accessors are private (`%face-name' and the rest) because every public
  ;; one below checks its argument first: a `face-name' of a string is a caller's
  ;; mistake, and a record error three frames down is not the sentence for it.
  (name %face-name)
  (documentation %face-documentation)
  ;; The CSS class the renderer draws this face with, or `#f` for a face that is
  ;; only a value (a mode's own face, or one the chrome does not draw yet).
  (class %face-class)
  (light %face-light)
  (dark %face-dark))

(define (face? value)
  "Return @code{#t} when @var{value} is a face."
  (%face? value))

(define (face-name face)
  "Return @var{face}'s name, the symbol `defface' registered it under.

The name is the face's whole public identity: `describe-face' looks it up,
`list-faces' prints it, and a mode that redefines it replaces the one that was
there."
  (unless (face? face)
    (refuse 'face-name "a face name is asked of a face, not ~s" face))
  (%face-name face))

(define (face-documentation face)
  "Return @var{face}'s documentation paragraph."
  (unless (face? face)
    (refuse 'face-documentation "documentation is asked of a face, not ~s" face))
  (%face-documentation face))

(define (face-class face)
  "Return the CSS class @var{face} is drawn with, or @code{#f}.

The class is the renderer's hook and not a colour: the native backend already
carries `anansi-url', `anansi-tab-active' and the rest, and this is the
name that connects a face to one of them.  A face with no class is a value a
mode can name and `describe-face' can explain; nothing draws it until a renderer
asks for it."
  (unless (face? face)
    (refuse 'face-class "a class is asked of a face, not ~s" face))
  (%face-class face))

(define (face-light face)
  "Return @var{face}'s attributes for the light theme, as an alist."
  (unless (face? face)
    (refuse 'face-light "light attributes are asked of a face, not ~s" face))
  (%face-light face))

(define (face-dark face)
  "Return @var{face}'s attributes for the dark theme, as an alist."
  (unless (face? face)
    (refuse 'face-dark "dark attributes are asked of a face, not ~s" face))
  (%face-dark face))

(define (face-attributes face theme)
  "Return @var{face}'s attributes for @var{theme}, which is `light' or `dark'."
  (unless (face? face)
    (refuse 'face-attributes "attributes are asked of a face, not ~s" face))
  (case theme
    [(light) (%face-light face)]
    [(dark) (%face-dark face)]
    [else
      (refuse 'face-attributes
              "a face has attributes for light or dark, not ~s"
              theme)]))

;; ====== The registry ======

(define-record-type <face-registry>
  (%make-face-registry entries)
  %face-registry?
  (entries %face-registry-entries %set-face-registry-entries!))

(define (face-registry? value)
  "Return @code{#t} when @var{value} is a face registry."
  (%face-registry? value))

(define (make-face-registry)
  "Return an empty face registry.

A registry is a value, not a global: `defface' writes into the one it is handed,
so a test starts from an empty one and the session holds the one its chrome
reads.  `define-default-faces!' is what fills a session's registry, and a mode
that redefines a face replaces the row rather than adding a second one."
  (%make-face-registry '()))

(define (check-registry procedure registry)
  (unless (%face-registry? registry)
    (refuse procedure "a face registry is needed, not ~s" registry))
  registry)

(define (face-registry-faces registry)
  "Return every face @var{registry} holds, in the order they were defined."
  (check-registry 'face-registry-faces registry)
  (map cdr (%face-registry-entries registry)))

(define (face-registry-snapshot registry)
  "Return a snapshot of @var{registry}'s entries for a failed-file rollback.

This is internal machinery for loading a user mode file atomically; a caller does
not edit the snapshot."
  (check-registry 'face-registry-snapshot registry)
  (append (%face-registry-entries registry) '()))

(define (restore-face-registry! registry snapshot)
  "Restore @var{registry}'s entries from @var{snapshot} and return it."
  (check-registry 'restore-face-registry! registry)
  (%set-face-registry-entries! registry (append snapshot '()))
  registry)

(define (face-registry-ref registry name)
  "Return the face @var{registry} holds under @var{name}, or @code{#f}."
  (check-registry 'face-registry-ref registry)
  (let ((entry (and (symbol? name) (assq name (%face-registry-entries registry)))))
    (and entry (cdr entry))))

(define (face-names registry)
  "Return the names of every face @var{registry} holds, in definition order."
  (map face-name (face-registry-faces registry)))

;; Put FACE in REGISTRY under its name, replacing a face of that name in place.
;; Replacing in place is what makes a mode's redefinition keep the order the
;; list was read in, so `list-faces' does not reshuffle when a face is restyled.
(define (face-registry-add! registry face)
  "Put @var{face} into @var{registry} under its name and return @var{face}.

A face already registered under that name is replaced in place, so a redefinition
keeps the order @code{list-faces} prints and a mode's own face survives a
rebuild.  This is the writer @code{defface} and @code{apply-appearance!} both
use: there is one place a face enters a registry."
  (let* ((entries (%face-registry-entries registry))
         (name (face-name face))
         (entry (assq name entries)))
    (%set-face-registry-entries!
     registry
     (if entry
       (map (lambda (pair)
              (if (eq? (car pair) name) (cons name face) pair))
            entries)
       (append entries (list (cons name face)))))
    face))

;; ====== Defining one ======

;; Whether VALUE is a non-empty string, which is what a documentation paragraph
;; and every CSS-valued attribute are.
(define (text? value)
  (and (string? value) (not (string-null? (string-trim-both value)))))

;; Whether ATTRIBUTES is an alist this module can render: known names, values of
;; the right shape, and no name twice.
(define (face-attributes? attributes)
  "Return @code{#t} when @var{attributes} is an alist this module can render.

@var{attributes} is an alist of attribute names to values, each name one of the
vocabulary `defface' knows, each value of the right shape, and no name twice."
  (and (list? attributes)
    (let loop ((rest attributes) (seen '()))
      (cond
        [(null? rest) #t]
        [(not (pair? (car rest))) #f]
        [(memq (caar rest) seen) #f]
        [(not (memq (caar rest) %attribute-names)) #f]
        [(not (attribute-value? (caar rest) (cdar rest))) #f]
        [else (loop (cdr rest) (cons (caar rest) seen))]))))

(define (attribute-value? name value)
  (case name
    [(:weight) (memq value %weights)]
    [(:slant) (memq value %slants)]
    [(:underline) (boolean? value)]
    [(:opacity) (and (real? value) (<= 0 value 1))]
    [(:shadow) (text? value)]
    ;; A hover state is another attribute list in the same vocabulary, and never
    ;; a hover of a hover: the selector a face renders is one `:hover`, and a
    ;; nested one would be CSS no window could mean.
    [(:hover) (and (list? value)
                (pair? value)
                (not (assq ':hover value))
                (face-attributes? value))]
    ;; A blur is a CSS length (`"12px"`) or a whole number of pixels; the number
    ;; is written with `px' by `blur-length', so a mode may say 12 or "12px" and
    ;; mean the same glass.
    [(:backdrop-blur) (or (text? value)
                        (and (real? value) (> value 0)))]
    [else (text? value)]))

(define* (defface registry name documentation #:key class light dark)
  "Define @var{name} in @var{registry} and return the face.

@var{documentation} is the paragraph `describe-face' prints.  @var{class} is the
CSS class a renderer draws the face with, or @code{#f} for a face that is only a
value.  @var{light} and @var{dark} are attribute alists, each entry one of
@code{:foreground}, @code{:background}, @code{:weight}, @code{:slant},
@code{:underline}, @code{:font}, @code{:padding}, @code{:box},
@code{:border-radius}, @code{:opacity}, @code{:shadow}, @code{:backdrop-blur}
and @code{:transition}.  @code{:hover} is the one entry whose value is another
alist of those attributes:
what the element does while the pointer is over it, rendered as
@code{.class:hover} right after the face's own rule (ADR-095).

A name that is already in the registry is replaced, which is what makes a mode's
redefinition a restyle rather than a second face with the same name.  A face
whose attributes are not this vocabulary is refused by name, because a typo in a
face is a colour nobody sees and a sentence nobody reads."
  (check-registry 'defface registry)
  (unless (symbol? name)
    (refuse 'defface "a face is named by a symbol, not ~s" name))
  (unless (text? documentation)
    (refuse 'defface "the face ~s needs a documentation paragraph" name))
  (unless (or (not class) (text? class))
    (refuse 'defface "the face ~s has a class that is not a string: ~s" name class))
  (for-each
   (lambda (pair)
     (unless (face-attributes? (cdr pair))
       (refuse 'defface
               "the face ~s has ~a attributes that are not this vocabulary: ~s"
               name
               (car pair)
               (cdr pair))))
   (list (cons 'light light) (cons 'dark dark)))
  (face-registry-add! registry
                      (%make-face name documentation class light dark)))

;; ====== The stylesheet ======

;; The CSS declarations ATTRIBUTES make, in the order the attribute list names
;; them.  An attribute this vocabulary does not know is skipped rather than
;; guessed at: `defface' already refused it, and a renderer that invented a
;; declaration would be a second vocabulary.
;; A CSS number for an opacity or a blur radius: an exact rational is written as
;; the decimal CSS can read (`1/2` becomes `0.5`), and an integer stays an
;; integer so `"1"` and `"0.85"` are both what a person would write by hand.
(define (css-number value)
  (if (integer? value)
    (number->string value)
    (let ((written (number->string (exact->inexact value))))
      (if (and (string? written) (not (string-null? written)))
        written
        (format #f "~,3f" (exact->inexact value))))))

;; A `:backdrop-blur' value as the length `blur(...)' takes: a number is pixels
;; and a string is already a CSS length.
(define (blur-length value)
  (if (number? value)
    (string-append (css-number value) "px")
    value))

;; The saturation a frosted surface gets back.  A backdrop blur alone averages
;; the colours behind the glass and greys them out; the slightly raised
;; saturation is what makes a translucent panel read as frosted glass rather
;; than as a washed-out sheet (GTK 4.22 accepts `saturate(n)' in a filter list).
(define %frost-saturation 1.4)

;; ====== The UI scale ======

;; The `ui-scale' percentage is the factor every CSS length in a face is
;; multiplied by, so the chrome's text, spacing, borders, radii and shadows
;; scale together: the tab strip, the mode line, the prompt and the which-key
;; panel grow or shrink as one.  The blur radius stays the `blur' row's and a
;; `:transition' stays a time, so neither is a length this scales.

(define (css-digit? character)
  (let ((code (char->integer character)))
    (and (>= code 48) (<= code 57))))

;; The index just past the decimal number that starts at START in TEXT, or #f
;; when there is none.
(define (css-number-end text start)
  (let ((length (string-length text)))
    (let loop ((index start) (digits 0) (dot? #f))
      (cond
        [(>= index length) (and (> digits 0) index)]
        [(css-digit? (string-ref text index))
         (loop (+ index 1) (+ digits 1) dot?)]
        [(and (char=? (string-ref text index) #\.) (not dot?))
         (loop (+ index 1) digits #t)]
        [(> digits 0) index]
        [else #f]))))

;; NUMBER as a CSS length would spell it: whole numbers bare, other values with
;; at most two decimals and no trailing zeros (`2.5`, `1.25`, `7.5`).
(define (css-scale-number value)
  (let* ((hundredths (inexact->exact (round (* value 100))))
         (whole (quotient hundredths 100))
         (fraction (abs (remainder hundredths 100))))
    (if (zero? fraction)
      (number->string whole)
      (let* ((text (number->string fraction))
             (padded (string-append (make-string (- 2 (string-length text)) #\0)
                                    text)))
        (string-append (number->string whole) "."
                       (string-trim-right padded #\0))))))

(define (scale-css-lengths text factor)
  "Return TEXT with every @code{<number>px} length multiplied by FACTOR.

A token that is a number is only scaled when @code{px} follows it, so a colour's
channels, an opacity and an alpha are untouched.  The answer is text a person
can diff: whole pixels have no decimal and a fraction is written with at most
two places."
  (let ((length (string-length text)))
    (let loop ((index 0) (out '()))
      (if (>= index length)
        (apply string-append (reverse out))
        (let ((end (css-number-end text index)))
          (if (and end
                (<= (+ end 2) length)
                (string=? (substring text end (+ end 2)) "px"))
            (let* ((number (string->number (substring text index end)))
                   (scaled (string-append (css-scale-number (* number factor)) "px")))
              (loop (+ end 2) (cons scaled out)))
            (loop (+ index 1) (cons (string (string-ref text index)) out))))))))

;; One attribute VALUE under FACTOR.  A string is passed through
;; `scale-css-lengths' (a colour has no `px' token to scale), the blur and the
;; transition are left alone, and `:hover' is another attribute list.
(define (scale-attribute-value name value factor)
  (cond
    [(memq name '(:backdrop-blur :transition)) value]
    [(and (eq? name ':hover) (list? value))
     (map (lambda (pair)
            (cons (car pair)
                  (scale-attribute-value (car pair) (cdr pair) factor)))
          value)]
    [(string? value) (scale-css-lengths value factor)]
    [else value]))

(define (scale-attributes attributes factor)
  (if (= factor 1)
    attributes
    (map (lambda (pair)
           (cons (car pair)
                 (scale-attribute-value (car pair) (cdr pair) factor)))
         attributes)))

(define (css-declarations attributes)
  (filter-map
   (lambda (pair)
     (case (car pair)
       [(:foreground) (format #f "color: ~a;" (cdr pair))]
       [(:background) (format #f "background-color: ~a;" (cdr pair))]
       [(:weight) (format #f "font-weight: ~a;" (cdr pair))]
       [(:slant) (format #f "font-style: ~a;" (cdr pair))]
       [(:underline) (and (cdr pair) "text-decoration-line: underline;")]
       [(:font) (format #f "font: ~a;" (cdr pair))]
       [(:padding) (format #f "padding: ~a;" (cdr pair))]
       [(:box) (format #f "border: ~a;" (cdr pair))]
       [(:border-radius) (format #f "border-radius: ~a;" (cdr pair))]
       [(:opacity) (format #f "opacity: ~a;" (css-number (cdr pair)))]
       [(:shadow) (format #f "box-shadow: ~a;" (cdr pair))]
       [(:backdrop-blur) (format #f "backdrop-filter: blur(~a) saturate(~a);"
                                 (blur-length (cdr pair))
                                 %frost-saturation)]
       [(:transition) (format #f "transition: ~a;" (cdr pair))]
       [else #f]))
   attributes))

(define (css-rule selector attributes)
  "Return the CSS rule SELECTOR's ATTRIBUTES make, or @code{#f} when there are none.

A rule with no declaration is no rule: an empty block would be a line a reader
skips and a test compares for nothing."
  (let ((declarations (css-declarations attributes)))
    (and (pair? declarations)
      (format #f "~a { ~a }" selector (string-join declarations " ")))))

(define (faces-css registry theme)
  "Return @var{registry}'s faces as the stylesheet for @var{theme}.

One rule per face that has a class and at least one attribute, in definition
order, so the stylesheet is a value a test can compare and a diff a person can
read.  A face whose attributes carry `:hover` states what its element does while
the pointer is over it, and that rule -- `.class:hover { ... }` -- follows the
face's own rule in the sheet, so the window installs one stylesheet and keeps no
interaction rules of its own (ADR-095).  A face with no class is not in the
sheet: nothing draws it yet, and a rule for a class no widget carries would be
dead CSS."
  (check-registry 'faces-css registry)
  (unless (memq theme face-themes)
    (refuse 'faces-css "a stylesheet is for light or dark, not ~s" theme))
  (string-join
   (append-map
    (lambda (face)
      (let ((class (face-class face)))
        (if class
          (let* ((attributes (face-attributes face theme))
                 ;; The `:hover` entry is its own attribute list and never a
                 ;; declaration of the resting state.
                 (hover (let ((entry (assq ':hover attributes)))
                          (if entry (cdr entry) '()))))
            (filter-map identity
                        (list (css-rule (string-append "." class) attributes)
                              (css-rule (string-append "." class ":hover")
                                        hover))))
          '())))
    (face-registry-faces registry))
   "\n"))

(define (face-css registry name theme)
  "Return the resting CSS rule for the face @var{name} in @var{theme}, or @code{#f}.

It is the rule `faces-css' puts in the chrome stylesheet for that face, as a
value on its own: the page's hint labels are drawn by a page script rather
than the chrome, and they read their look from here so a mode's `defface'
restyles them exactly as it restyles a tab (ADR-094).  A face's `:hover' rule
stays in the chrome stylesheet: page labels are not pointer targets, so they
have no hover state to render.  A face the registry does not hold, or one with
no CSS class, answers @code{#f}; a theme that is not @code{light} or @code{dark}
is refused by name."
  (check-registry 'face-css registry)
  (unless (symbol? name)
    (refuse 'face-css "a face is named by a symbol, not ~s" name))
  (unless (memq theme face-themes)
    (refuse 'face-css "a stylesheet is for light or dark, not ~s" theme))
  (let* ((face (face-registry-ref registry name))
         (class (and face (face-class face))))
    (and class
      (css-rule (string-append "." class)
                (face-attributes face theme)))))

;; ====== Reading one back ======

;; One attribute set as a sentence: `:foreground "#333" :weight bold`.
(define (attributes-text attributes)
  (if (null? attributes)
    "nothing"
    (string-join
     (map (lambda (pair) (format #f "~a ~s" (car pair) (cdr pair))) attributes)
     " ")))

(define (describe-face-text face)
  "Return @var{face} as the lines `describe-face' prints.

The first line is the name, the second the documentation, then one line per
theme and the class the renderer draws it with.  It is text and not a value
because what a person reads is the point of the command."
  (unless (face? face)
    (refuse 'describe-face-text "a face is described, not ~s" face))
  (string-join
   (append
    (list (symbol->string (face-name face))
          (format #f "  ~a" (face-documentation face)))
    (map (lambda (theme)
           (format #f "  ~a: ~a"
                   (if (eq? theme 'light) "Light" "Dark")
                   (attributes-text (face-attributes face theme))))
         face-themes)
    (list (format #f "  Class: ~a" (or (face-class face) "none"))))
   "\n"))

(define (list-faces-text registry)
  "Return one line per face in @var{registry}: its name and its documentation.

The line is what `list-faces' writes to the echo area, so it is one row per face
and no wrapping: a face's documentation is a paragraph, and the row is its first
sentence."
  (check-registry 'list-faces-text registry)
  (string-join
   (map (lambda (face)
          (format #f "~a -- ~a"
                  (face-name face)
                  (first-sentence (face-documentation face))))
        (face-registry-faces registry))
   "\n"))

;; The first sentence of TEXT, which is the part a one-row list can show.
(define (first-sentence text)
  (let ((end (string-index text #\.)))
    (if end (substring text 0 (+ end 1)) text)))

;; ====== Appearance: glass, opacity, blur and the accent ======

;; The faces whose surface is drawn over the page (or over another surface),
;; and so the ones `:backdrop-blur' and a translucent background belong to.
(define %glass-surfaces
  '(default tab-strip mode-line echo-area which-key tab-active prompt
            prompt-selected context-menu))

;; The faces that carry the theme's accent: a link, the current tab, the URL in
;; the mode line and the prompt's title.
(define %accent-faces
  '(mode-line-url mode-line-mode tab-pinned link prompt-title))

;; Put an attribute in an alist, replacing the value in place when the name is
;; already there so a face's declaration order stays the order it was written in.
(define (attribute-set attributes name value)
  (let ((entry (assq name attributes)))
    (if entry
      (map (lambda (pair)
             (if (eq? (car pair) name) (cons name value) pair))
           attributes)
      (append attributes (list (cons name value))))))

;; The alpha `css-number' reads from a percentage.
(define (percentage-alpha opacity)
  (exact->inexact (/ opacity 100)))

;; Expand one hex digit to two so `#abc' and `#aabbcc' share one path.
(define (expand-hex-digit character)
  (string character character))

;; The `rgba(r, g, b, a)' a `#rgb' or `#rrggbb' colour becomes with ALPHA, or
;; `#f' when COLOUR is not a hex colour.  A named colour or an `rgba(...)' the
;; user wrote is left alone: this module can compute an alpha only for a colour
;; whose channels it can read.
(define (hex-colour->rgba colour alpha)
  (and (string? colour)
    (let* ((text (string-trim-both colour))
           (digits (and (string-prefix? "#" text)
                     (substring text 1 (string-length text))))
           (expanded
            (cond
              [(not digits) #f]
              [(= (string-length digits) 3)
               (string-join (map (lambda (character)
                                   (expand-hex-digit character))
                                 (string->list digits))
                            "")]
              [(= (string-length digits) 6) digits]
              [else #f])))
      (and expanded
        (let ((red (string->number (substring expanded 0 2) 16))
              (green (string->number (substring expanded 2 4) 16))
              (blue (string->number (substring expanded 4 6) 16)))
          (and red green blue
            (format #f "rgba(~a, ~a, ~a, ~a)"
                    red green blue (css-number alpha))))))))

;; ATTRIBUTES with `:background' made translucent when it is a hex colour, and
;; the frosted glass blur added to the chrome's surfaces.  A face that already
;; names its own blur keeps it: a mode's own glass is a decision this
;; transformation should not overwrite.
(define (glass-attributes face-name attributes blur opacity)
  (let* ((background (assq ':background attributes))
         (translucent
          (if background
            (let ((rgba (hex-colour->rgba (cdr background)
                                          (percentage-alpha opacity))))
              (if rgba
                (attribute-set attributes ':background rgba)
                attributes))
            attributes)))
    (if (and (memq face-name %glass-surfaces)
          (> blur 0)
          (not (assq ':backdrop-blur translucent)))
      (attribute-set translucent ':backdrop-blur blur)
      translucent)))

;; ATTRIBUTES with the accent colour on the faces that carry one.
(define (accent-attributes face-name attributes accent)
  (if (and accent (memq face-name %accent-faces))
    (attribute-set attributes ':foreground accent)
    attributes))

;; ATTRIBUTES with the Emacs interface's inverse mode line, or unchanged for the
;; browser interface.  The mode line is the one face an Emacs user reads all day,
;; so the two interfaces differ there as well as in the strip's placement: the
;; browser's is a quiet bar, and Emacs's is the highlighted row a status line is.
(define (interface-attributes face-name attributes interface theme)
  (if (and (eq? interface 'emacs) (eq? face-name 'mode-line))
    (attribute-set (attribute-set attributes ':foreground
                                  (if (eq? theme 'light) "#ffffff" "#101820"))
                   ':background
                   (if (eq? theme 'light) "#1b3a5c" "#cfe3ff"))
    attributes))

(define* (apply-appearance! registry #:key (glass? #f) (blur 12) (opacity 85)
                            (accent #f) (interface 'browser) (scale 100))
  "Rewrite @var{registry}'s faces for the configured appearance and return it.

@var{glass?} turns on the frosted glass: every surface face's hex background
becomes an @code{rgba(...)} colour whose alpha is @var{opacity} percent, and the
surface faces gain @code{:backdrop-blur} with @var{blur} pixels unless they
already name one.  @var{accent} is a CSS colour that replaces the accent
faces' foreground, or @code{#f} (or the empty string) to keep the defaults.  @var{interface} is
@code{browser} or @code{emacs}; the Emacs interface draws its mode line inverse
so the status row reads the way an Emacs user expects.  @var{scale} is the UI
scale as a whole percentage from 50 through 300: every @code{px} length the
faces name -- font sizes, padding, borders, radii and shadows -- is multiplied
by it, so the chrome's text and spacing grow or shrink together; the blur
radius stays @var{blur}'s and a transition's timings stay times.

This is a transformation of the faces the registry already holds, not a second
palette: @code{defface} stays the only place a face is defined, and a mode that
redefines a face after this runs still wins.  Every argument is checked by name,
so a bad blur radius, opacity or scale is a sentence rather than a stylesheet
GTK drops half of."
  (check-registry 'apply-appearance! registry)
  (unless (and (real? blur) (>= blur 0))
    (refuse 'apply-appearance!
            "a blur radius is a non-negative number of pixels, not ~s" blur))
  (unless (and (real? opacity) (<= 0 opacity 100))
    (refuse 'apply-appearance!
            "the chrome's opacity is a percentage from 0 through 100, not ~s"
            opacity))
  (unless (memq interface '(browser emacs))
    (refuse 'apply-appearance! "an interface is browser or emacs, not ~s" interface))
  (unless (and (integer? scale) (<= 50 scale 300))
    (refuse 'apply-appearance!
            "a UI scale is a whole percentage from 50 through 300, not ~s" scale))
  (when (and accent (not (string? accent)))
    (refuse 'apply-appearance!
            "an accent colour is a CSS colour string or #f, not ~s" accent))
  (let* ((accent (and (text? accent) accent))
         (factor (/ scale 100)))
    (for-each
     (lambda (face)
       (let* ((name (face-name face))
              (restyle
               (lambda (attributes theme)
                 (interface-attributes
                  name
                  (accent-attributes
                   name
                   (if glass?
                     (glass-attributes name (scale-attributes attributes factor)
                                       blur opacity)
                     (scale-attributes attributes factor))
                   accent)
                  interface
                  theme))))
         (face-registry-add! registry
                             (%make-face name
                                         (face-documentation face)
                                         (face-class face)
                                         (restyle (face-light face) 'light)
                                         (restyle (face-dark face) 'dark)))))
     (face-registry-faces registry))
    registry))

;; ====== The faces a session starts with ======

;; The default faces, one `defface' per face, in the order `list-faces' prints
;; them.  The classes are the native backend's own: `anansi-url',
;; `anansi-tab-active' and the rest are the hooks it already carries, and the
;; faces here are what fills them.  A face with no class is a value a mode can
;; name today and a renderer can draw when it has a place for it.
(define (define-default-faces! registry)
  "Define the chrome's default faces in @var{registry} and return it.

The set is the chrome the window draws -- the window, the tab strip, the mode
line, the echo area and the prompt -- plus a few values a mode will want
(`link', `region', `warning', `success', `shadow').  The colours are the light
and dark sets a person expects from a browser: readable text on a quiet
background, one accent colour for the current tab and a URL, and a red that is
red in both themes."
  (check-registry 'define-default-faces! registry)
  (defface registry 'default
           "The chrome's ordinary text and background."
           #:class "anansi-window"
           #:light '((:foreground . "#1a1a1a") (:background . "#ffffff"))
           #:dark '((:foreground . "#e6e6e6") (:background . "#1e1e1e")))
  (defface registry 'mode-line
           "The row under the page: the buffer's state, title and URL."
           #:class "anansi-mode-line"
           #:light '((:background . "#e8eef7") (:padding . "2px 8px"))
           #:dark '((:background . "#232a33") (:padding . "2px 8px")))
  (defface registry 'mode-line-mode
           "The mode line's buffer or mode name."
           #:class "anansi-mode"
           #:light '((:foreground . "#1b3a5c") (:weight . bold))
           #:dark '((:foreground . "#cfe3ff") (:weight . bold)))
  (defface registry 'mode-line-url
           "The URL the focused buffer is showing."
           #:class "anansi-url"
           #:light '((:foreground . "#0b57d0"))
           #:dark '((:foreground . "#8ab4f8")))
  (defface registry 'mode-line-title
           "The page title the engine reported."
           #:class "anansi-title"
           #:light '((:foreground . "#1a1a1a") (:weight . bold))
           #:dark '((:foreground . "#f0f0f0") (:weight . bold)))
  (defface registry 'mode-line-load
           "The engine's load state, as the mode line spells it."
           #:class "anansi-load"
           #:light '((:foreground . "#555555"))
           #:dark '((:foreground . "#aaaaaa")))
  (defface registry 'mode-line-zoom
           "The page's zoom factor, when it is not the page's own size."
           #:class "anansi-zoom"
           #:light '((:foreground . "#8a4b00") (:weight . bold))
           #:dark '((:foreground . "#ffd479") (:weight . bold)))
  (defface registry 'mode-line-find
           "Where a page search is: the match the engine is on over how many it found."
           #:class "anansi-find"
           #:light '((:foreground . "#0b57d0") (:weight . bold))
           #:dark '((:foreground . "#8ab4f8") (:weight . bold)))
  (defface registry 'echo-area
           "The echo area: what the last command said."
           #:class "anansi-echo"
           #:light '((:foreground . "#333333") (:background . "#f4f4f4")
                     (:padding . "2px 8px"))
           #:dark '((:foreground . "#cccccc") (:background . "#262626")
                    (:padding . "2px 8px")))
  (defface registry 'message
           "An ordinary message in the echo area."
           #:class "anansi-message"
           #:light '((:foreground . "#333333"))
           #:dark '((:foreground . "#cccccc")))
  (defface registry 'error
           "A failure: the sentence says what failed and why."
           #:class "anansi-error"
           #:light '((:foreground . "#b00020") (:weight . bold))
           #:dark '((:foreground . "#ff8a80") (:weight . bold)))
  (defface registry 'warning
           "Something a person should know but that is not a failure."
           #:light '((:foreground . "#8a6d00"))
           #:dark '((:foreground . "#ffd479")))
  (defface registry 'success
           "Something that worked, said out loud."
           #:light '((:foreground . "#1b5e20"))
           #:dark '((:foreground . "#a5d6a7")))
  (defface registry 'link
           "A link or a name that opens something."
           #:light '((:foreground . "#0b57d0") (:underline . #t))
           #:dark '((:foreground . "#8ab4f8") (:underline . #t)))
  (defface registry 'hint-label
           "The label boxes hint paints over a page's links, buttons and fields."
           #:class "anansi-hint-label"
           #:light '((:foreground . "#1a1a1a") (:background . "#ffd54f")
                     (:weight . bold) (:font . "bold 12px monospace")
                     (:padding . "2px 4px") (:border-radius . "3px")
                     (:shadow . "0 1px 3px rgba(0,0,0,.4)"))
           #:dark '((:foreground . "#101820") (:background . "#ffd479")
                    (:weight . bold) (:font . "bold 12px monospace")
                    (:padding . "2px 4px") (:border-radius . "3px")
                    (:shadow . "0 1px 3px rgba(0,0,0,.4)")))
  (defface registry 'region
           "The selected region."
           #:light '((:background . "#cfe3ff"))
           #:dark '((:background . "#33415c")))
  (defface registry 'shadow
           "Text that is there but is not the point, such as a hint."
           #:light '((:foreground . "#777777"))
           #:dark '((:foreground . "#999999")))
  (defface registry 'tab-strip
           "The row of tabs above the page."
           #:class "anansi-tab-strip"
           #:light '((:background . "#f2f2f2") (:padding . "2px 6px"))
           #:dark '((:background . "#1a1a1a") (:padding . "2px 6px")))
  (defface registry 'tab
           "A tab that is not the current one."
           #:class "anansi-tab"
           #:light '((:foreground . "#444444") (:padding . "2px 8px")
                     (:border-radius . "6px")
                     (:transition . "background-color 140ms ease, color 140ms ease")
                     (:hover (:background . "rgba(128, 128, 128, 0.18)")))
           #:dark '((:foreground . "#bbbbbb") (:padding . "2px 8px")
                    (:border-radius . "6px")
                    (:transition . "background-color 140ms ease, color 140ms ease")
                    (:hover (:background . "rgba(128, 128, 128, 0.18)"))))
  (defface registry 'tab-active
           "The tab the core made current."
           #:class "anansi-tab-active"
           #:light '((:foreground . "#000000") (:background . "#ffffff")
                     (:weight . bold) (:box . "1px solid #c9d6e8")
                     (:shadow . "0 1px 3px rgba(0, 0, 0, 0.16)"))
           #:dark '((:foreground . "#ffffff") (:background . "#2d3f55")
                    (:weight . bold) (:box . "1px solid #3a5f8a")
                    (:shadow . "0 1px 3px rgba(0, 0, 0, 0.35)")))
  (defface registry 'tab-pinned
           "A tab the user pinned."
           #:class "anansi-tab-pinned"
           #:light '((:foreground . "#0b57d0"))
           #:dark '((:foreground . "#8ab4f8")))
  (defface registry 'tab-unloaded
           "A tab whose views were released and whose page comes back on activation."
           #:class "anansi-tab-unloaded"
           #:light '((:foreground . "#999999") (:slant . italic))
           #:dark '((:foreground . "#777777") (:slant . italic)))
  (defface registry 'tab-crashed
           "A tab showing the core's crash page."
           #:class "anansi-tab-crashed"
           #:light '((:foreground . "#b00020") (:weight . bold))
           #:dark '((:foreground . "#ff8a80") (:weight . bold)))
  (defface registry 'tab-group
           "A group header row in the tab tree."
           #:class "anansi-tab-group"
           #:light '((:foreground . "#1b3a5c") (:weight . bold))
           #:dark '((:foreground . "#cfe3ff") (:weight . bold)))
  (defface registry 'tab-collapsed
           "A tab or group whose children are hidden."
           #:class "anansi-tab-collapsed"
           #:light '((:foreground . "#777777"))
           #:dark '((:foreground . "#999999")))
  (defface registry 'tab-color-blue
           "A tab in a blue group."
           #:class "anansi-tab-color-blue"
           #:light '((:foreground . "#0b57d0"))
           #:dark '((:foreground . "#8ab4f8")))
  (defface registry 'tab-color-green
           "A tab in a green group."
           #:class "anansi-tab-color-green"
           #:light '((:foreground . "#1b7f3b"))
           #:dark '((:foreground . "#7fd69a")))
  (defface registry 'tab-color-purple
           "A tab in a purple group."
           #:class "anansi-tab-color-purple"
           #:light '((:foreground . "#6b3fa0"))
           #:dark '((:foreground . "#c3a6f0")))
  (defface registry 'tab-color-orange
           "A tab in an orange group."
           #:class "anansi-tab-color-orange"
           #:light '((:foreground . "#b45309"))
           #:dark '((:foreground . "#ffb86b")))
  (defface registry 'tab-color-red
           "A tab in a red group."
           #:class "anansi-tab-color-red"
           #:light '((:foreground . "#b00020"))
           #:dark '((:foreground . "#ff8a80")))
  (defface registry 'tab-color-teal
           "A tab in a teal group."
           #:class "anansi-tab-color-teal"
           #:light '((:foreground . "#0f766e"))
           #:dark '((:foreground . "#6ee7de")))
  (defface registry 'tab-color-yellow
           "A tab in a yellow group."
           #:class "anansi-tab-color-yellow"
           #:light '((:foreground . "#8a6d00"))
           #:dark '((:foreground . "#ffe066")))
  (defface registry 'tab-color-pink
           "A tab in a pink group."
           #:class "anansi-tab-color-pink"
           #:light '((:foreground . "#a61b6d"))
           #:dark '((:foreground . "#f7a8d8")))
  (defface registry 'which-key
           "The keys a half-typed prefix can continue with."
           #:class "anansi-which-key"
           #:light '((:foreground . "#333333") (:background . "#f7f9fc")
                     (:padding . "4px 8px") (:box . "1px solid #c9d6e8")
                     (:border-radius . "8px")
                     (:shadow . "0 6px 20px rgba(0, 0, 0, 0.16)"))
           #:dark '((:foreground . "#cccccc") (:background . "#20262e")
                    (:padding . "4px 8px") (:box . "1px solid #3a5f8a")
                    (:border-radius . "8px")
                    (:shadow . "0 6px 20px rgba(0, 0, 0, 0.45)")))
  (defface registry 'prompt
           "The prompt panel that floats over the page with its title, input and rows."
           #:class "anansi-prompt"
           #:light '((:foreground . "#333333") (:background . "#ffffff")
                     (:padding . "6px 0") (:box . "1px solid #c9d6e8")
                     (:border-radius . "10px")
                     (:shadow . "0 12px 32px rgba(0, 0, 0, 0.18)"))
           #:dark '((:foreground . "#e6e6e6") (:background . "#232830")
                    (:padding . "6px 0") (:box . "1px solid #3a5f8a")
                    (:border-radius . "10px")
                    (:shadow . "0 12px 32px rgba(0, 0, 0, 0.45)")))
  (defface registry 'context-menu
           "The traditional context menu that opens at the pointer over the page."
           #:class "anansi-context-menu"
           #:light '((:background . "#ffffff") (:foreground . "#333333")
                     (:padding . "6px 0") (:box . "1px solid #c9d6e8")
                     (:border-radius . "10px")
                     (:shadow . "0 12px 32px rgba(0, 0, 0, 0.20)"))
           #:dark '((:background . "#232830") (:foreground . "#e6e6e6")
                    (:padding . "6px 0") (:box . "1px solid #3a5f8a")
                    (:border-radius . "10px")
                    (:shadow . "0 12px 32px rgba(0, 0, 0, 0.45)")))
  (defface registry 'prompt-row
           "One row of the prompt's list."
           #:class "anansi-prompt-row"
           #:light '((:foreground . "#333333") (:padding . "1px 10px")
                     (:transition . "background-color 120ms ease, color 120ms ease")
                     (:hover (:background . "rgba(128, 128, 128, 0.14)")))
           #:dark '((:foreground . "#cccccc") (:padding . "1px 10px")
                    (:transition . "background-color 120ms ease, color 120ms ease")
                    (:hover (:background . "rgba(128, 128, 128, 0.14)"))))
  (defface registry 'prompt-title
           "The prompt's question."
           #:class "anansi-prompt-title"
           #:light '((:foreground . "#1b3a5c") (:weight . bold))
           #:dark '((:foreground . "#cfe3ff") (:weight . bold)))
  (defface registry 'prompt-input
           "What the person has typed into the prompt."
           #:class "anansi-prompt-input"
           #:light '((:foreground . "#1a1a1a"))
           #:dark '((:foreground . "#e6e6e6")))
  (defface registry 'prompt-selected
           "The prompt row the selection is on."
           #:class "anansi-prompt-selected"
           #:light '((:background . "#dbeafe") (:weight . bold))
           #:dark '((:background . "#33415c") (:weight . bold)))
  (defface registry 'prompt-preview
           "The prompt's preview of the selected row."
           #:class "anansi-prompt-preview"
           #:light '((:foreground . "#555555") (:slant . italic))
           #:dark '((:foreground . "#aaaaaa") (:slant . italic)))
  (defface registry 'prompt-annotation
           "The prompt row's right-hand note, such as a command's key or a row's count."
           #:class "anansi-prompt-annotation"
           #:light '((:foreground . "#666666"))
           #:dark '((:foreground . "#a0a0a0")))
  (defface registry 'tab-close
           "The close mark on a tab."
           #:class "anansi-tab-close"
           #:light '((:foreground . "#777777") (:padding . "0 4px")
                     (:transition . "color 120ms ease")
                     (:hover (:foreground . "#b00020")))
           #:dark '((:foreground . "#999999") (:padding . "0 4px")
                    (:transition . "color 120ms ease")
                    (:hover (:foreground . "#b00020"))))
  (defface registry 'tab-new
           "The new-tab button at the end of the tab strip."
           #:class "anansi-tab-new"
           #:light '((:foreground . "#444444") (:padding . "2px 8px")
                     (:weight . bold) (:border-radius . "6px")
                     (:transition . "background-color 140ms ease, color 140ms ease")
                     (:hover (:background . "rgba(128, 128, 128, 0.18)")))
           #:dark '((:foreground . "#bbbbbb") (:padding . "2px 8px")
                    (:weight . bold) (:border-radius . "6px")
                    (:transition . "background-color 140ms ease, color 140ms ease")
                    (:hover (:background . "rgba(128, 128, 128, 0.18)"))))
  (defface registry 'nav-button
           "The clickable back and forward history buttons (ADR-113)."
           #:class "anansi-nav-button"
           #:light '((:foreground . "#444444") (:padding . "2px 8px")
                     (:weight . bold) (:border-radius . "6px")
                     (:transition . "background-color 140ms ease, color 140ms ease")
                     (:hover (:background . "rgba(128, 128, 128, 0.18)")))
           #:dark '((:foreground . "#bbbbbb") (:padding . "2px 8px")
                    (:weight . bold) (:border-radius . "6px")
                    (:transition . "background-color 140ms ease, color 140ms ease")
                    (:hover (:background . "rgba(128, 128, 128, 0.18)"))))
  registry)
