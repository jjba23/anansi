;; anansi -- faces, spec for `(anansi face)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; M3-06's first half is "the chrome draws with faces": a name, a documentation
;; paragraph, the class a renderer draws it with, and one attribute set per
;; theme.  The claims here are the ones a person can check by reading the
;; stylesheet: a face is a value, a redefinition replaces rather than duplicates,
;; a typo is refused by name, and the default set covers every class the native
;; backend carries.
;;
;; The stylesheet is asserted as text, because text is what the window installs:
;; a test that compared a parsed rule would prove the parser agrees with itself,
;; and the property that matters is that the class the widget carries is the
;; class the rule names.

(define-module (veritas unit face)
  #:use-module (veritas veritas)
  #:use-module (anansi face)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (spec))

;; The refusal a thunk raises, as its message sentence, or `#f` when it raises
;; nothing.  A face mistake is a `face-error', so the test can say which layer
;; refused without matching the whole error object.
(define (refusal-message thunk)
  (catch 'face-error
         (lambda () (thunk) #f)
         (lambda (key subr message arguments data)
           (apply format #f message arguments))))

;; A registry with one face, for the tests that are about reading one back.
(define (one-face)
  (let ((registry (make-face-registry)))
    (defface registry 'sample
             "A face the tests read back."
             #:class "anansi-sample"
             #:light '((:foreground . "#111111") (:weight . bold))
             #:dark '((:foreground . "#eeeeee") (:slant . italic)))
    registry))

(define face-suite
  (suite "faces"

    (test "a face is a name, a paragraph, a class and two attribute sets"
      (let* ((registry (one-face))
             (face (face-registry-ref registry 'sample)))
        (assert-true (face? face)
          #:name "defface returns a face and the registry holds it")
        (assert-equal #:expect 'sample
          #:got (face-name face)
          #:name "the name is the symbol it was defined under")
        (assert-equal #:expect "A face the tests read back."
          #:got (face-documentation face)
          #:name "the documentation is the paragraph, unchanged")
        (assert-equal #:expect "anansi-sample"
          #:got (face-class face)
          #:name "the class is the renderer's hook")
        (assert-equal #:expect '((:foreground . "#111111") (:weight . bold))
          #:got (face-attributes face 'light)
          #:name "the light set is what defface was handed")
        (assert-equal #:expect '((:foreground . "#eeeeee") (:slant . italic))
          #:got (face-attributes face 'dark)
          #:name "and the dark set is its own, not the light one again")))

    (test "a face with no class is a value, and the registry keeps its order"
      (let ((registry (make-face-registry)))
        (defface registry 'first "The first face." #:light '() #:dark '())
        (defface registry 'second "The second face."
                 #:class "anansi-second"
                 #:light '((:foreground . "#000000")) #:dark '())
        (assert-equal #:expect '(first second)
          #:got (face-names registry)
          #:name "faces are listed in definition order")
        (assert-equal #:expect #f
          #:got (face-class (face-registry-ref registry 'first))
          #:name "a face defined without a class has none")
        (assert-false (string-contains (faces-css registry 'light)
                                       ".anansi-first")
          #:name "a face with no class contributes no rule")
        (assert-true (not (not (string-contains (faces-css registry 'light)
                                                ".anansi-second")))
          #:name "and a classed face is in the sheet")
        (defface registry 'first "The first face, restyled."
                 #:class "anansi-first"
                 #:light '((:foreground . "#000000")) #:dark '())
        (assert-equal #:expect '(first second)
          #:got (face-names registry)
          #:name "redefining a face replaces it in place, so the order is kept")
        (assert-equal #:expect "The first face, restyled."
          #:got (face-documentation (face-registry-ref registry 'first))
          #:name "and the new definition is the one the registry holds")))

    (test "a face mistake is refused by name, and nothing is registered"
      (let ((registry (make-face-registry)))
        (assert-matches #:pattern (make-regexp "named by a symbol")
          #:got (refusal-message
                 (lambda () (defface registry "sample" "A face.")))
          #:name "a name that is not a symbol is refused")
        (assert-matches #:pattern (make-regexp "documentation paragraph")
          #:got (refusal-message
                 (lambda () (defface registry 'sample "   ")))
          #:name "a blank documentation paragraph is refused")
        (assert-matches #:pattern (make-regexp "not this vocabulary")
          #:got (refusal-message
                 (lambda () (defface registry 'sample "A face."
                                     #:light '((:colour . "#000000")))))
          #:name "an attribute this module cannot render is refused")
        (assert-matches #:pattern (make-regexp "not this vocabulary")
          #:got (refusal-message
                 (lambda () (defface registry 'sample "A face."
                                     #:dark '((:weight . heavy)))))
          #:name "a weight outside normal and bold is refused")
        (assert-matches #:pattern (make-regexp "not this vocabulary")
          #:got (refusal-message
                 (lambda () (defface registry 'sample "A face."
                                     #:light '((:foreground . "#000000")
                                               (:foreground . "#ffffff")))))
          #:name "the same attribute twice is refused, because one would win silently")
        (assert-equal #:expect '()
          #:got (face-names registry)
          #:name "and every refusal left the registry empty")))

    (test "the stylesheet is one rule per classed face, in definition order"
      (let* ((registry (one-face))
             (light (faces-css registry 'light))
             (dark (faces-css registry 'dark)))
        (assert-equal
          #:expect ".anansi-sample { color: #111111; font-weight: bold; }"
          #:got light
          #:name "the light rule is the class and its declarations, in order")
        (assert-equal
          #:expect ".anansi-sample { color: #eeeeee; font-style: italic; }"
          #:got dark
          #:name "the dark rule is the other set, and the theme picks it")
        (assert-true (not (string=? light dark))
          #:name "the two themes are not the same stylesheet")))

    (test "every attribute of the vocabulary is a declaration"
      (let ((registry (make-face-registry)))
        (defface registry 'everything "Every attribute."
                 #:class "anansi-everything"
                 #:light '((:foreground . "#010203")
                           (:background . "#040506")
                           (:weight . bold)
                           (:slant . italic)
                           (:underline . #t)
                           (:padding . "2px 8px")
                           (:box . "1px solid #070809")
                           (:border-radius . "4px"))
                 #:dark '())
        (assert-equal
          #:expect
          (string-append
           ".anansi-everything { color: #010203; background-color: #040506; "
           "font-weight: bold; font-style: italic; "
           "text-decoration-line: underline; padding: 2px 8px; "
           "border: 1px solid #070809; border-radius: 4px; }")
          #:got (faces-css registry 'light)
          #:name "each attribute becomes the CSS property a person would write")
        (defface registry 'plain "No underline."
                 #:class "anansi-plain"
                 #:light '((:underline . #f)) #:dark '())
        (assert-false (string-contains (faces-css registry 'light)
                                       ".anansi-plain")
          #:name "a face whose only attribute is #f has no rule at all")
        (assert-equal #:expect 1
          #:got (length (string-split (faces-css registry 'light) #\newline))
          #:name "so the stylesheet is the one rule the other face makes")))

    (test "a hover state is an attribute of the face it belongs to (ADR-095)"
      (let ((registry (make-face-registry)))
        (defface registry 'row "A prompt row."
                 #:class "anansi-row"
                 #:light '((:foreground . "#111111")
                           (:hover (:background . "rgba(1, 2, 3, 0.2)")))
                 #:dark '((:foreground . "#eeeeee")
                          (:hover (:background . "rgba(1, 2, 3, 0.2)")
                                  (:foreground . "#ffffff"))))
        (assert-equal
          #:expect
          (string-append
           ".anansi-row { color: #111111; }\n"
           ".anansi-row:hover { background-color: rgba(1, 2, 3, 0.2); }")
          #:got (faces-css registry 'light)
          #:name "the hover rule follows the face's own, in the same sheet")
        (assert-equal
          #:expect
          (string-append
           ".anansi-row { color: #eeeeee; }\n"
           ".anansi-row:hover { background-color: rgba(1, 2, 3, 0.2); "
           "color: #ffffff; }")
          #:got (faces-css registry 'dark)
          #:name "and each theme states its own hover attributes")
        (assert-matches #:pattern (make-regexp "not this vocabulary")
          #:got (refusal-message
                 (lambda ()
                   (defface registry 'nested "A hover of a hover."
                            #:class "anansi-nested"
                            #:light '((:hover (:hover (:foreground . "#000"))))
                            #:dark '())))
          #:name "a hover of a hover is refused: a selector is one :hover")
        (assert-matches #:pattern (make-regexp "not this vocabulary")
          #:got (refusal-message
                 (lambda ()
                   (defface registry 'typo "A hover typo."
                            #:class "anansi-typo"
                            #:light '((:hover (:colour . "#000")))
                            #:dark '())))
          #:name "and so is a hover attribute outside the vocabulary")))

    (test "opacity, shadow and backdrop blur are the glass vocabulary"
      (let ((registry (make-face-registry)))
        (defface registry 'glass "A frosted surface."
                 #:class "anansi-glass"
                 #:light '((:opacity . 1/2)
                           (:shadow . "0 2px 8px rgba(0, 0, 0, 0.35)")
                           (:backdrop-blur . "12px"))
                 #:dark '((:opacity . 0.8) (:backdrop-blur . 16)))
        (assert-equal
          #:expect
          (string-append
           ".anansi-glass { opacity: 0.5; "
           "box-shadow: 0 2px 8px rgba(0, 0, 0, 0.35); "
           "backdrop-filter: blur(12px) saturate(1.4); }")
          #:got (faces-css registry 'light)
          #:name "a rational opacity is written as the decimal CSS reads")
        (assert-equal
          #:expect
          ".anansi-glass { opacity: 0.8; backdrop-filter: blur(16px) saturate(1.4); }"
          #:got (faces-css registry 'dark)
          #:name "a blur given as pixels is written with px, and the frost keeps its colour")
        (assert-matches #:pattern (make-regexp "not this vocabulary")
          #:got (refusal-message
                 (lambda () (defface registry 'bad "Bad opacity."
                                     #:light '((:opacity . 1.5)) #:dark '())))
          #:name "an opacity outside zero through one is refused")
        (assert-matches #:pattern (make-regexp "not this vocabulary")
          #:got (refusal-message
                 (lambda () (defface registry 'bad "Bad blur."
                                     #:light '((:backdrop-blur . 0)) #:dark '())))
          #:name "a zero blur is refused rather than drawn as a no-op rule")))

    (test "a transition eases the states a face renders"
      (let ((registry (make-face-registry)))
        (defface registry 'row "A prompt row that eases its highlight."
                 #:class "anansi-transition-row"
                 #:light '((:foreground . "#111111")
                           (:transition . "background-color 120ms ease, color 120ms ease")
                           (:hover (:background . "#eeeeee")))
                 #:dark '((:transition . "background-color 120ms ease")))
        (assert-equal
          #:expect
          (string-append
           ".anansi-transition-row { color: #111111; "
           "transition: background-color 120ms ease, color 120ms ease; }\n"
           ".anansi-transition-row:hover { background-color: #eeeeee; }")
          #:got (faces-css registry 'light)
          #:name "the transition is a declaration of the resting rule, hover after it")
        (assert-equal
          #:expect
          ".anansi-transition-row { transition: background-color 120ms ease; }"
          #:got (faces-css registry 'dark)
          #:name "and each theme states its own timing")
        (assert-matches #:pattern (make-regexp "not this vocabulary")
          #:got (refusal-message
                 (lambda () (defface registry 'bad "An empty transition."
                                     #:light '((:transition . "")) #:dark '())))
          #:name "an empty transition is refused rather than drawn as an empty declaration")))

    (test "apply-appearance rewrites surfaces, blur and the accent"
      (let* ((registry (define-default-faces! (make-face-registry)))
             (applied (apply-appearance! registry
                                         #:glass? #t
                                         #:blur 12
                                         #:opacity 80
                                         #:accent "#ff6600"))
             (light (faces-css applied 'light))
             (dark (faces-css applied 'dark)))
        (assert-equal #:expect registry #:got applied
          #:name "the transformation answers the same registry")
        (assert-matches #:pattern (make-regexp "rgba\\(255, 255, 255, 0\\.8\\)")
          #:got light
          #:name "the light window background becomes translucent")
        (assert-matches #:pattern (make-regexp "rgba\\(30, 30, 30, 0\\.8\\)")
          #:got dark
          #:name "and the dark one keeps its own channels under the same alpha")
        (assert-true (and (string-contains
                           light
                           (string-append
                            ".anansi-prompt { color: #333333; "
                            "background-color: rgba(255, 255, 255, 0.8);"))
                       #t)
          #:name "the prompt panel takes the frosted-glass background and blur")
        (assert-matches #:pattern (make-regexp "backdrop-filter: blur\\(12px\\)")
          #:got light
          #:name "the tab strip carries the configured blur")
        (assert-matches #:pattern (make-regexp "\\.anansi-url \\{ color: #ff6600; \\}")
          #:got light
          #:name "the accent replaces the URL's foreground")
        (assert-matches #:pattern (make-regexp "\\.anansi-tab-pinned \\{ color: #ff6600; \\}")
          #:got dark
          #:name "and the pinned tab's, in both themes")
        (assert-true (> (string-length light) 0)
          #:name "the sheet is still a sheet")))

    (test "the UI scale multiplies every length the chrome's faces name"
      (let* ((default (define-default-faces! (make-face-registry)))
             (plain (faces-css default 'light)))
        (assert-equal #:expect plain
          #:got (faces-css (apply-appearance! default #:scale 100) 'light)
          #:name "a scale of 100 leaves the sheet byte for byte")
        (let* ((scaled-registry (define-default-faces! (make-face-registry)))
               (scaled (faces-css (apply-appearance! scaled-registry #:scale 125)
                                  'light)))
          (assert-true (and (string-contains scaled "font: bold 15px monospace") #t)
            #:name "the hint label's font grows by a quarter")
          (assert-true (and (string-contains scaled "border-radius: 12.5px") #t)
            #:name "the prompt's radius scales with it")
          (assert-true (and (string-contains scaled "box-shadow: 0 15px 40px") #t)
            #:name "and its shadow")
          (assert-true (and (string-contains scaled
                                             "transition: background-color 140ms ease")
                         #t)
            #:name "a transition's timings stay times, not lengths")
          (assert-true (and (string-contains scaled "padding: 2.5px 10px") #t)
            #:name "a tab's padding is written with the fraction the scale makes")
          (assert-true (not (string-contains scaled "12px monospace"))
            #:name "no unscaled font size is left behind"))
        (let* ((glass-registry (define-default-faces! (make-face-registry)))
               (glass (faces-css (apply-appearance! glass-registry
                                                    #:scale 125
                                                    #:glass? #t
                                                    #:blur 16
                                                    #:opacity 80)
                                 'light)))
          (assert-true (and (string-contains glass
                                             "backdrop-filter: blur(16px) saturate(1.4)")
                         #t)
            #:name "the blur stays the blur row's radius, not the UI scale's"))))

    (test "the Emacs interface draws an inverse mode line"
      (let* ((registry (define-default-faces! (make-face-registry))))
        (apply-appearance! registry #:interface 'emacs)
        (assert-matches #:pattern
          (make-regexp
           (string-append "\\.anansi-mode-line \\{ background-color: #1b3a5c; "
                          "padding: 2px 8px; color: #ffffff; \\}"))
          #:got (faces-css registry 'light)
          #:name "the light mode line is light text on the accent bar")
        (assert-matches #:pattern
          (make-regexp
           (string-append "\\.anansi-mode-line \\{ background-color: #cfe3ff; "
                          "padding: 2px 8px; color: #101820; \\}"))
          #:got (faces-css registry 'dark)
          #:name "and the dark one is the dark inverse")
        (assert-equal #:expect "anansi-window"
          #:got (face-class (face-registry-ref registry 'default))
          #:name "the interface only restyles faces, it keeps their classes")))

    (test "an appearance this module cannot draw is refused by name"
      (let ((registry (one-face)))
        (assert-matches #:pattern (make-regexp "opacity is a percentage")
          #:got (refusal-message
                 (lambda () (apply-appearance! registry #:opacity 200)))
          #:name "an opacity outside 0 through 100 is refused")
        (assert-matches #:pattern (make-regexp "blur radius is a non-negative")
          #:got (refusal-message
                 (lambda () (apply-appearance! registry #:blur -1)))
          #:name "a negative blur radius is refused")
        (assert-matches #:pattern (make-regexp "interface is browser or emacs")
          #:got (refusal-message
                 (lambda () (apply-appearance! registry #:interface 'terminal)))
          #:name "an interface outside the two is refused")
        (assert-matches #:pattern (make-regexp "accent colour is a CSS colour")
          #:got (refusal-message
                 (lambda () (apply-appearance! registry #:accent 12)))
          #:name "a non-text accent is refused")
        (assert-matches #:pattern (make-regexp "UI scale is a whole percentage")
          #:got (refusal-message
                 (lambda () (apply-appearance! registry #:scale 40)))
          #:name "a UI scale below the floor is refused")
        (assert-matches #:pattern (make-regexp "UI scale is a whole percentage")
          #:got (refusal-message
                 (lambda () (apply-appearance! registry #:scale 1.5)))
          #:name "a UI scale that is not a whole percent is refused")))

    (test "a stylesheet is for light or dark, and a registry is checked"
      (let ((registry (one-face)))
        (assert-matches #:pattern (make-regexp "light or dark")
          #:got (refusal-message (lambda () (faces-css registry 'system)))
          #:name "system is the window's question, not a third stylesheet")
        (assert-matches #:pattern (make-regexp "face registry is needed")
          #:got (refusal-message (lambda () (faces-css '() 'light)))
          #:name "a value that is not a registry is refused by name")))

    (test "face-css renders one named face and a redefinition reaches it"
      (let* ((registry (define-default-faces! (make-face-registry)))
             (light (face-css registry 'hint-label 'light))
             (dark (face-css registry 'hint-label 'dark)))
        (assert-true (and light
                       (string-contains light
                                        (string-append ".anansi-hint-label { color: #1a1a1a;"
                                                       " background-color: #ffd54f;"))
                       #t)
          #:name "the hint-label face renders the class the page boxes carry")
        (assert-true (and (string-contains light "font: bold 12px monospace;") #t)
          #:name "the label keeps its compact monospace font, in the shorthand GTK parses")
        (assert-true (and dark (not (string=? light dark)) #t)
          #:name "the dark theme renders its own rule")
        (defface registry 'hint-label
                 "A restyled hint label."
                 #:class "anansi-hint-label"
                 #:light '((:background . "#000000"))
                 #:dark '((:background . "#ffffff")))
        (assert-equal #:expect ".anansi-hint-label { background-color: #000000; }"
          #:got (face-css registry 'hint-label 'light)
          #:name "a mode that redefines the face restyles the next collection's sheet")
        (assert-equal #:expect #f
          #:got (face-css registry 'missing 'light)
          #:name "a face the registry does not hold answers #f")
        (let ((plain (make-face-registry)))
          (defface plain 'plain "A face that draws no class."
                   #:light '((:foreground . "#000000")) #:dark '())
          (assert-equal #:expect #f
            #:got (face-css plain 'plain 'light)
            #:name "a face with no class contributes no rule")))
      (assert-matches #:pattern (make-regexp "light or dark")
        #:got (refusal-message
               (lambda () (face-css (one-face) 'sample 'system)))
        #:name "face-css refuses a theme that is not light or dark")
      (assert-matches #:pattern (make-regexp "face registry is needed")
        #:got (refusal-message (lambda () (face-css '() 'sample 'light)))
        #:name "face-css checks its registry like faces-css"))

    (test "describe-face prints the name, the paragraph, both themes and the class"
      (let* ((registry (one-face))
             (text (describe-face-text (face-registry-ref registry 'sample))))
        (assert-matches #:pattern (make-regexp "^sample\n")
          #:got text
          #:name "the first line is the name")
        (assert-matches #:pattern (make-regexp "A face the tests read back\\.")
          #:got text
          #:name "the paragraph is there to read")
        (assert-matches #:pattern (make-regexp "Light: :foreground \"#111111\" :weight bold")
          #:got text
          #:name "the light attributes are spelled out")
        (assert-matches #:pattern (make-regexp "Dark: :foreground \"#eeeeee\" :slant italic")
          #:got text
          #:name "and so are the dark ones")
        (assert-matches #:pattern (make-regexp "Class: anansi-sample")
          #:got text
          #:name "the class is named, so a person knows what it draws")))

    (test "list-faces is one row per face, and the row is the first sentence"
      (let* ((registry (make-face-registry)))
        (defface registry 'alpha "The first sentence. The second one is not shown."
                 #:light '() #:dark '())
        (defface registry 'beta "No full stop here"
                 #:light '() #:dark '())
        (assert-equal
          #:expect (string-append "alpha -- The first sentence.\n"
                                  "beta -- No full stop here")
          #:got (list-faces-text registry)
          #:name "a row is the name, a dash and the first sentence")))

    (test "the default faces cover every class the native backend carries"
      (let* ((registry (define-default-faces! (make-face-registry)))
             (faces (face-registry-faces registry))
             (classes (filter-map face-class faces)))
        (assert-true (> (length faces) 20)
          #:name "the default set is the chrome, not a token few")
        (for-each
         (lambda (class)
           (assert-true (not (null? (member class classes)))
             #:name (format #f "the default faces define ~a" class)))
         '("anansi-window" "anansi-mode-line" "anansi-mode"
           "anansi-url" "anansi-title" "anansi-load"
           "anansi-echo" "anansi-message" "anansi-error"
           "anansi-tab-strip" "anansi-tab" "anansi-tab-active"
           "anansi-tab-pinned" "anansi-tab-unloaded"
           "anansi-tab-crashed" "anansi-tab-new" "anansi-nav-button"
           "anansi-which-key" "anansi-prompt"
           "anansi-context-menu" "anansi-prompt-row" "anansi-prompt-title"
           "anansi-prompt-input"
           "anansi-prompt-selected" "anansi-prompt-preview"))
        (assert-equal #:expect (length classes)
          #:got (length (delete-duplicates classes))
          #:name "no two faces claim the same class, so no rule is overwritten")
        (assert-true (every (lambda (face)
                              (and (string? (face-documentation face))
                                (> (string-length (face-documentation face)) 0)))
                            faces)
          #:name "every default face has a paragraph describe-face can print")
        (assert-true (every (lambda (face)
                              (and (pair? (face-attributes face 'light))
                                (pair? (face-attributes face 'dark))))
                            faces)
          #:name "and every one has both themes, so neither is a fallback")
        (assert-true (not (not (string-contains (faces-css registry 'light)
                                                ".anansi-url")))
          #:name "the light stylesheet is not empty")
        (assert-true (not (string=? (faces-css registry 'light)
                                    (faces-css registry 'dark)))
          #:name "and the dark one is a different sheet, not a copy")
        (assert-true (and (string-contains
                           (faces-css registry 'light)
                           ".anansi-prompt { color: #333333; background-color: #ffffff;")
                       #t)
          #:name "the prompt panel has an opaque light surface behind its rows")
        (assert-true (and (string-contains
                           (faces-css registry 'dark)
                           ".anansi-prompt { color: #e6e6e6; background-color: #232830;")
                       #t)
          #:name "and its dark surface keeps the page from showing through")
        (assert-true (and (member 'hint-label (face-names registry)) #t)
          #:name "the hint labels are a face role of the theme")
        (assert-true (and (string-contains (faces-css registry 'light)
                                           ".anansi-hint-label {")
                       #t)
          #:name "and the chrome sheet publishes the class the page boxes carry")))))

(define (spec)
  (veritas-run face-suite))
