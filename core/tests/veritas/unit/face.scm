;; navigisto -- faces, spec for `(navigisto face)'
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
  #:use-module (navigisto face)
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
             #:class "navigisto-sample"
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
        (assert-equal #:expect "navigisto-sample"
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
                 #:class "navigisto-second"
                 #:light '((:foreground . "#000000")) #:dark '())
        (assert-equal #:expect '(first second)
          #:got (face-names registry)
          #:name "faces are listed in definition order")
        (assert-equal #:expect #f
          #:got (face-class (face-registry-ref registry 'first))
          #:name "a face defined without a class has none")
        (assert-false (string-contains (faces-css registry 'light)
                                       ".navigisto-first")
          #:name "a face with no class contributes no rule")
        (assert-true (not (not (string-contains (faces-css registry 'light)
                                                ".navigisto-second")))
          #:name "and a classed face is in the sheet")
        (defface registry 'first "The first face, restyled."
                 #:class "navigisto-first"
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
          #:expect ".navigisto-sample { color: #111111; font-weight: bold; }"
          #:got light
          #:name "the light rule is the class and its declarations, in order")
        (assert-equal
          #:expect ".navigisto-sample { color: #eeeeee; font-style: italic; }"
          #:got dark
          #:name "the dark rule is the other set, and the theme picks it")
        (assert-true (not (string=? light dark))
          #:name "the two themes are not the same stylesheet")))

    (test "every attribute of the vocabulary is a declaration"
      (let ((registry (make-face-registry)))
        (defface registry 'everything "Every attribute."
                 #:class "navigisto-everything"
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
           ".navigisto-everything { color: #010203; background-color: #040506; "
           "font-weight: bold; font-style: italic; "
           "text-decoration-line: underline; padding: 2px 8px; "
           "border: 1px solid #070809; border-radius: 4px; }")
          #:got (faces-css registry 'light)
          #:name "each attribute becomes the CSS property a person would write")
        (defface registry 'plain "No underline."
                 #:class "navigisto-plain"
                 #:light '((:underline . #f)) #:dark '())
        (assert-false (string-contains (faces-css registry 'light)
                                       ".navigisto-plain")
          #:name "a face whose only attribute is #f has no rule at all")
        (assert-equal #:expect 1
          #:got (length (string-split (faces-css registry 'light) #\newline))
          #:name "so the stylesheet is the one rule the other face makes")))

    (test "a stylesheet is for light or dark, and a registry is checked"
      (let ((registry (one-face)))
        (assert-matches #:pattern (make-regexp "light or dark")
          #:got (refusal-message (lambda () (faces-css registry 'system)))
          #:name "system is the window's question, not a third stylesheet")
        (assert-matches #:pattern (make-regexp "face registry is needed")
          #:got (refusal-message (lambda () (faces-css '() 'light)))
          #:name "a value that is not a registry is refused by name")))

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
        (assert-matches #:pattern (make-regexp "Class: navigisto-sample")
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
         '("navigisto-window" "navigisto-mode-line" "navigisto-mode"
           "navigisto-url" "navigisto-title" "navigisto-load"
           "navigisto-echo" "navigisto-message" "navigisto-error"
           "navigisto-tab-strip" "navigisto-tab" "navigisto-tab-active"
           "navigisto-tab-pinned" "navigisto-tab-unloaded"
           "navigisto-tab-crashed" "navigisto-prompt-row"
           "navigisto-prompt-title" "navigisto-prompt-input"
           "navigisto-prompt-selected" "navigisto-prompt-preview"))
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
                                                ".navigisto-url")))
          #:name "the light stylesheet is not empty")
        (assert-true (not (string=? (faces-css registry 'light)
                                    (faces-css registry 'dark)))
          #:name "and the dark one is a different sheet, not a copy")))))

(define (spec)
  (veritas-run face-suite))
