;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Faces: what the chrome's text looks like, as values (README.org, Section
;; 3.4; the Emacs idea the manual borrows).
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
;; boolean), `:padding', `:box' (a CSS border) and `:border-radius'.  A face is
;; not a stylesheet: a mode that needs a rule this vocabulary cannot say is a
;; mode that needs a new attribute, added here once.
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
            faces-css
            describe-face-text
            list-faces-text))

;; The two themes a face has attributes for.  `system' is not a third set: it is
;; the choice that asks the window which of these two to use.
(define face-themes
  '(light dark))

;; The attribute names a face may carry, in the order a description prints them.
;; The order is the CSS order a person reads: colour, then weight, then spacing.
(define %attribute-names
  '(:foreground :background :weight :slant :underline :padding :box
                :border-radius))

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
    [else (text? value)]))

(define* (defface registry name documentation #:key class light dark)
  "Define @var{name} in @var{registry} and return the face.

@var{documentation} is the paragraph `describe-face' prints.  @var{class} is the
CSS class a renderer draws the face with, or @code{#f} for a face that is only a
value.  @var{light} and @var{dark} are attribute alists, each entry one of
@code{:foreground}, @code{:background}, @code{:weight}, @code{:slant},
@code{:underline}, @code{:padding}, @code{:box} and @code{:border-radius}.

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
(define (css-declarations attributes)
  (filter-map
   (lambda (pair)
     (case (car pair)
       [(:foreground) (format #f "color: ~a;" (cdr pair))]
       [(:background) (format #f "background-color: ~a;" (cdr pair))]
       [(:weight) (format #f "font-weight: ~a;" (cdr pair))]
       [(:slant) (format #f "font-style: ~a;" (cdr pair))]
       [(:underline) (and (cdr pair) "text-decoration-line: underline;")]
       [(:padding) (format #f "padding: ~a;" (cdr pair))]
       [(:box) (format #f "border: ~a;" (cdr pair))]
       [(:border-radius) (format #f "border-radius: ~a;" (cdr pair))]
       [else #f]))
   attributes))

(define (faces-css registry theme)
  "Return @var{registry}'s faces as the stylesheet for @var{theme}.

One rule per face that has a class and at least one attribute, in definition
order, so the stylesheet is a value a test can compare and a diff a person can
read.  A face with no class is not in the sheet: nothing draws it yet, and a rule
for a class no widget carries would be dead CSS."
  (check-registry 'faces-css registry)
  (unless (memq theme face-themes)
    (refuse 'faces-css "a stylesheet is for light or dark, not ~s" theme))
  (string-join
   (filter-map
    (lambda (face)
      (let ((class (face-class face)))
        (and class
          (let ((declarations (css-declarations (face-attributes face theme))))
            (and (pair? declarations)
              (format #f ".~a { ~a }" class (string-join declarations " ")))))))
    (face-registry-faces registry))
   "\n"))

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
                     (:border-radius . "4px"))
           #:dark '((:foreground . "#bbbbbb") (:padding . "2px 8px")
                    (:border-radius . "4px")))
  (defface registry 'tab-active
           "The tab the core made current."
           #:class "anansi-tab-active"
           #:light '((:foreground . "#000000") (:background . "#ffffff")
                     (:weight . bold) (:box . "1px solid #c9d6e8"))
           #:dark '((:foreground . "#ffffff") (:background . "#2d3f55")
                    (:weight . bold) (:box . "1px solid #3a5f8a")))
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
  (defface registry 'which-key
           "The keys a half-typed prefix can continue with."
           #:class "anansi-which-key"
           #:light '((:foreground . "#333333") (:background . "#f7f9fc")
                     (:padding . "4px 8px") (:box . "1px solid #c9d6e8"))
           #:dark '((:foreground . "#cccccc") (:background . "#20262e")
                    (:padding . "4px 8px") (:box . "1px solid #3a5f8a")))
  (defface registry 'prompt-row
           "One row of the prompt's list."
           #:class "anansi-prompt-row"
           #:light '((:foreground . "#333333") (:padding . "1px 8px"))
           #:dark '((:foreground . "#cccccc") (:padding . "1px 8px")))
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
  registry)
