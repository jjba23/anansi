;; anansi -- UI presets, spec for `(anansi preset)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec of the chrome's named shapes.
;;
;; A UI preset is a name, a docstring and a short alist of the chrome's rows: the
;; key scheme, the interface, where the strip goes, whether which-key and the
;; glass are on.  Three properties are proved here at the layer that owns them.
;;
;; First, *a preset is checked where it is written*.  A row has to be a row of
;; the configuration inventory and a value that row accepts, so a preset that
;; names a setting nobody has -- or a value its own row refuses -- is refused
;; where its author is looking and not when a person chooses it.
;;
;; Second, *a registry is the session's*.  Defining a preset appends it in
;; definition order and redefining one replaces it in place, so the prompt's order
;; does not move under a person's eyes.  Nothing here needs a global list.
;;
;; Third, *the shipped presets are real presets*: their rows are rows the
;; inventory has and values it takes, which is what makes `emacs', `chrome',
;; `vi' and their variants selectable in a config file whose row is a closed set
;; of exactly those names.
;;
;; The session's use of a preset -- applying one to the running browser, the
;; prompt that chooses between them, the `ui-preset' config row -- is the
;; session's, and `(veritas unit session)' proves it against a fake host.

(define-module (veritas unit preset)
  #:use-module (veritas veritas)
  #:use-module (anansi preset)
  #:use-module (srfi srfi-1)
  #:export (spec))

;; ====== Tools ======

;; The sentence of the `preset-error' THUNK raised, or `#f' when it raised none.
(define (refusal-message thunk)
  (catch 'preset-error
         (lambda () (thunk) #f)
         (lambda (key subroutine message arguments data)
           (apply format #f message arguments))))

(define (sample-rows)
  '((key-scheme . cua) (interface . browser)))

;; ====== The suite ======

(define preset-suite
  (suite "a UI preset is a checked bundle of the chrome's rows"
    (test "a preset carries its name, documentation and rows"
      (let ((preset (make-ui-preset 'sample "A sample preset." (sample-rows))))
        (assert-true (ui-preset? preset)
          #:name "make-ui-preset returns a preset")
        (assert-equal #:expect 'sample
          #:got (ui-preset-name preset)
          #:name "the name is the symbol it was defined with")
        (assert-equal #:expect "A sample preset."
          #:got (ui-preset-documentation preset)
          #:name "the documentation is the sentence a person reads")
        (assert-equal #:expect (sample-rows)
          #:got (ui-preset-rows preset)
          #:name "the rows are the alist it was handed, in written order")
        (assert-equal #:expect "key-scheme cua, interface browser"
          #:got (ui-preset-rows-text preset)
          #:name "and the rows read as the one line a prompt row shows")))

    (test "a preset that is not a preset is refused where it is written"
      (assert-matches #:pattern (make-regexp "name is a symbol")
        #:got (refusal-message (lambda () (make-ui-preset "sample" "Doc." (sample-rows))))
        #:name "the name is a symbol, not the string of one")
      (assert-matches #:pattern (make-regexp "documentation is a non-empty string")
        #:got (refusal-message (lambda () (make-ui-preset 'sample "   " (sample-rows))))
        #:name "a blank docstring is no docstring")
      (assert-matches #:pattern (make-regexp "non-empty list")
        #:got (refusal-message (lambda () (make-ui-preset 'sample "Doc." '())))
        #:name "a preset with no rows would be a name that does nothing")
      (assert-matches #:pattern (make-regexp "pair")
        #:got (refusal-message (lambda () (make-ui-preset 'sample "Doc." '(key-scheme))))
        #:name "a row is a pair, not a bare symbol")
      (assert-matches #:pattern (make-regexp "not a setting of the configuration inventory")
        #:got (refusal-message
               (lambda () (make-ui-preset 'sample "Doc." '((no-such-setting . 1)))))
        #:name "a row has to be a setting the inventory has")
      (assert-matches #:pattern (make-regexp "not a value key-scheme takes")
        #:got (refusal-message
               (lambda () (make-ui-preset 'sample "Doc." '((key-scheme . vim)))))
        #:name "and a value the setting's row refuses")
      (assert-matches #:pattern (make-regexp "name a setting twice")
        #:got (refusal-message
               (lambda () (make-ui-preset 'sample "Doc."
                                          '((key-scheme . cua) (key-scheme . emacs)))))
        #:name "a setting named twice has two values and no answer"))

    (test "a preset accepts the spellings the config rows accept"
      (let ((preset (make-ui-preset 'strings
                                    "Written the way a file writes them."
                                    '(("key-scheme" . "cua") (interface . browser)))))
        (assert-equal #:expect '((key-scheme . cua) (interface . browser))
          #:got (ui-preset-rows preset)
          #:name "a string closed-set value is the symbol the table holds")))

    (test "the registry keeps definition order and redefining replaces in place"
      (let ((registry (make-ui-preset-registry)))
        (assert-true (ui-preset-registry? registry)
          #:name "make-ui-preset-registry answers a registry")
        (assert-equal #:expect '()
          #:got (ui-preset-names registry)
          #:name "an empty registry has no names")
        (define-ui-preset registry 'first "The first preset." (sample-rows))
        (define-ui-preset registry 'second "The second preset." '((which-key . #f)))
        (assert-equal #:expect '(first second)
          #:got (ui-preset-names registry)
          #:name "defining appends in definition order")
        (define-ui-preset registry 'first "The first preset, restyled."
                          '((interface . emacs)))
        (assert-equal #:expect '(first second)
          #:got (ui-preset-names registry)
          #:name "redefining a preset replaces it where it was, so the order holds")
        (assert-equal #:expect "The first preset, restyled."
          #:got (ui-preset-documentation (ui-preset-ref registry 'first))
          #:name "and the registry holds the new definition")
        (assert-equal #:expect '((interface . emacs))
          #:got (ui-preset-rows (ui-preset-ref registry 'first))
          #:name "with the rows it was redefined with")
        (assert-equal #:expect #f
          #:got (ui-preset-ref registry 'missing)
          #:name "a name the registry does not have answers #f, not an error")
        (assert-equal #:expect '(first second)
          #:got (map ui-preset-name (ui-preset-list registry))
          #:name "the list is the names in the same order")))

    (test "the presets the core ships are valid presets over the real table"
      (let ((registry (shipped-ui-preset-registry)))
        (assert-equal #:expect
          '(emacs emacs-glass emacs-vertical
                  chrome chrome-glass chrome-vertical
                  vi vi-glass vi-vertical minimal)
          #:got (ui-preset-names registry)
          #:name
          (string-append "the core ships the three schemes with their glass and "
                         "vertical variants, and minimal"))
        ;; Constructing the registry already checked every row against the
        ;; inventory; these assertions say what the shapes are, so a change to a
        ;; preset is a change a reader sees here.
        (let ((emacs (ui-preset-rows (ui-preset-ref registry 'emacs)))
              (chrome (ui-preset-rows (ui-preset-ref registry 'chrome)))
              (vi (ui-preset-rows (ui-preset-ref registry 'vi))))
          (assert-equal #:expect '(key-scheme . emacs)
            #:got (assq 'key-scheme emacs)
            #:name "the emacs preset is Emacs keys")
          (assert-equal #:expect '(interface . emacs)
            #:got (assq 'interface emacs)
            #:name "with the Emacs interface")
          (assert-equal #:expect '(strip-position . off)
            #:got (assq 'strip-position emacs)
            #:name "and no tab strip")
          (assert-equal #:expect '(key-scheme . cua)
            #:got (assq 'key-scheme chrome)
            #:name "the chrome preset is CUA keys")
          (assert-equal #:expect '(interface . browser)
            #:got (assq 'interface chrome)
            #:name "with the browser interface")
          (assert-equal #:expect '(strip-position . horizontal)
            #:got (assq 'strip-position chrome)
            #:name "and tabs across the top")
          (assert-equal #:expect '(which-key . #f)
            #:got (assq 'which-key chrome)
            #:name "and no which-key panel")
          (assert-equal #:expect '(key-scheme . vi)
            #:got (assq 'key-scheme vi)
            #:name "the vi preset is vi keys")
          (assert-equal #:expect '(interface . emacs)
            #:got (assq 'interface vi)
            #:name "with the mode word on the mode line, as the Emacs bar shows it")
          (assert-equal #:expect #t
            #:got (every (lambda (preset)
                           (every (lambda (entry)
                                    (and (pair? entry) (symbol? (car entry))))
                                  (ui-preset-rows preset)))
                         (ui-preset-list registry))
            #:name "every shipped row is a (setting . value) pair"))

        (assert-equal #:expect '(extra)
          #:got (let ((registry (shipped-ui-preset-registry)))
                  (define-ui-preset registry 'extra "A preset added to the shipped ten."
                                    '((strip-width . 40)))
                  (list-tail (ui-preset-names registry) 10))
          #:name "the shipped registry is a fresh value a caller can add to")))))

(define (spec)
  (veritas-run preset-suite))
