;; anansi -- the keymaps and the compiled snapshot, spec for `(anansi keys)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec of M1-03's core half (README.md, the key routing and compiled policy).
;;
;; Three claims are proved here, and each one is a thing a later reader would
;; otherwise have to trust.
;;
;; First, *a chord has one spelling.*  The host's routing table is a map keyed by
;; the canonical string, so `"C-x"` and `"c-x"` being the same key has to be
;; decided in the core, once.  The canonicalisation properties below are what makes
;; `keymap-ref' and the snapshot agree with a user's typing.
;;
;; Second, *a prefix and a command are two different states.*  `C-x` may not be
;; bound while `C-x C-f` is, in either order, because the host would then have to
;; guess whether the user is waiting -- and the `prefixes` list in the snapshot
;; would stop being a decision.  The refusals are asserted from both directions.
;;
;; Third, *the two halves of the keymap cannot drift.*  The gate compares the JSON
;; this module compiles with `protocol/fixtures/keys-emacs.json`, the same file the
;; host crate `anansi-input` decodes in its own tests.  A change here that the
;; host does not know about turns the suite red instead of shipping, which is what
;; "compiled snapshot" has to mean if the host is never to evaluate Scheme
;; (invariant 2).
;;
;; M1-01 puts three more chords behind `C-x' in the emacs scheme -- `C-x 2',
;; `C-x 3' and `C-x o' -- because the layout commands are the commands the core now
;; has, and a command with no key is a command a user has to reach through `M-x'.
;; None of them is a prefix of another, so the snapshot's `prefixes' list is still
;; the one decision it was.
;;
;; Nothing here needs a socket, a thread or a display: a keymap is a value and its
;; properties are about values.

(define-module (veritas unit keys)
  #:use-module (veritas veritas)
  #:use-module (anansi keys)
  #:use-module (anansi command)
  #:use-module (json)
  #:use-module (ice-9 rdelim)
  #:export (spec))

;; The sentence of the `key-error' THUNK raised, or `#f' when it raised none.
(define (refusal-message thunk)
  (catch 'key-error
         (lambda () (thunk) #f)
         (lambda (key procedure message arguments data)
           (apply format #f message arguments))))

;; The file the host crate decodes, relative to the repository root: the suite runs
;; with the checkout as its working directory, as the version-drift gate in
;; `api.scm' relies on.
(define %fixture
  "protocol/fixtures/keys-emacs.json")

;; The fixture's text, without its trailing newline: the snapshot is printed with
;; one and compared without.
(define (fixture-text)
  (call-with-input-file %fixture
                        (lambda (port)
                          (let ((line (read-line port)))
                            (if (eof-object? line) "" line)))))

(define keys-suite
  (suite "a keymap is data, and the snapshot is the data the host executes"
    (test "a chord has one canonical spelling"
      (assert-equal #:expect '("C-x" "C-f")
        #:got (parse-key-sequence "C-x C-f")
        #:name "a sequence is a list of chords, in the order typed")
      (assert-equal #:expect '("C-M-x")
        #:got (parse-key-sequence "M-C-x")
        #:name "modifiers are written in the order C, M, S")
      (assert-equal #:expect '("C-x")
        #:got (parse-key-sequence "c-x")
        #:name "the modifier is case-insensitive")
      (assert-equal #:expect '("C-x" "C-RET")
        #:got (parse-key-sequence "C-x C-return")
        #:name "a named key is upper case whatever the user typed")
      (assert-equal #:expect '("C-x" "F12")
        #:got (parse-key-sequence '("C-x" "f12"))
        #:name "a function key is a named key too")
      (assert-equal #:expect '("C--")
        #:got (parse-key-sequence "C--")
        #:name "a key that is a dash survives the modifier scan")
      (assert-matches #:pattern (make-regexp "is not a key")
        #:got (refusal-message (lambda () (parse-key-sequence "C-x bogus")))
        #:name "a chord nobody could press is refused by name")
      (assert-matches #:pattern (make-regexp "names the modifier C twice")
        #:got (refusal-message (lambda () (parse-key-sequence "C-C-x")))
        #:name "one modifier named twice is refused")
      (assert-matches #:pattern (make-regexp "names no key at all")
        #:got (refusal-message (lambda () (parse-key-sequence "")))
        #:name "the empty sequence is refused")
      (assert-matches #:pattern (make-regexp "more than one chord")
        #:got (refusal-message (lambda () (parse-key-sequence '("C-x C-f"))))
        #:name "a list entry holding two chords is refused, not silently spliced"))
    (test "a sequence prints as the canonical string the snapshot carries"
      (assert-equal #:expect "C-x C-f"
        #:got (key-sequence->string '("C-x" "C-f"))
        #:name "a list of chords joins with one space")
      (assert-equal #:expect "C-M-x"
        #:got (key-sequence->string "m-c-x")
        #:name "and a string is canonicalised on the way out"))
    (test "a keymap binds a sequence to the name of a command"
      (let ((keymap (make-keymap 'test-keys)))
        (assert-true (keymap? keymap)
          #:name "make-keymap returns a keymap")
        (assert-equal #:expect 'test-keys
          #:got (keymap-name keymap)
          #:name "the name is what a report prints and a snapshot carries")
        (define-key keymap "C-x C-f" 'open-url)
        (assert-equal #:expect 'open-url
          #:got (keymap-ref keymap "C-x C-f")
          #:name "the lookup answers the command the binding names")
        (assert-equal #:expect 'open-url
          #:got (keymap-ref keymap "c-x c-f")
          #:name "and it answers for the canonical spelling of what was typed")
        (assert-equal #:expect #f
          #:got (keymap-ref keymap "C-x C-g")
          #:name "an unbound sequence answers #f, which is what a report wants")
        (define-key keymap "C-x C-f" 'quit)
        (assert-equal #:expect 'quit
          #:got (keymap-ref keymap "C-x C-f")
          #:name "binding a sequence twice replaces the earlier binding")
        (assert-equal #:expect '((("C-x C-f") . quit))
          #:got (map (lambda (entry) (cons (list (car entry)) (cdr entry)))
                     (keymap-bindings keymap))
          #:name "the map holds one binding, not two")
        (assert-matches #:pattern (make-regexp "names a command")
          #:got (refusal-message (lambda () (define-key keymap "C-x C-g" "quit")))
          #:name "a binding names a command with a symbol, not a string")))
    (test "a prefix may not also be a command, in either order"
      (let ((keymap (make-keymap 'test-keys)))
        (define-key keymap "C-x C-f" 'open-url)
        (assert-matches #:pattern (make-regexp "prefix of the other")
          #:got (refusal-message (lambda () (define-key keymap "C-x" 'quit)))
          #:name "binding the prefix of a binding already there is refused")
        (assert-matches #:pattern (make-regexp "prefix of the other")
          #:got (refusal-message
                 (lambda () (define-key keymap "C-x C-f C-g" 'quit)))
          #:name "binding a longer sequence under a binding is refused too")
        (define-key keymap "C-x C-g" 'quit)
        (assert-equal #:expect '(open-url quit)
          #:got (map (lambda (entry) (keymap-ref keymap (car entry)))
                     (keymap-bindings keymap))
          #:name "two bindings that do not stand in a prefix relation both land")))
    (test "prefixes are computed from the bindings, sorted"
      (let ((keymap (make-keymap 'test-keys)))
        (define-key keymap "C-x C-x C-f" 'open-url)
        (define-key keymap "M-g" 'quit)
        (assert-equal #:expect '("C-x" "C-x C-x")
          #:got (keymap-prefixes keymap)
          #:name "every strict prefix of every binding, and nothing else"))
      (assert-equal #:expect '("C-c" "C-h" "C-x" "C-x 4" "C-x 8" "C-x t" "M-s")
        #:got (keymap-prefixes (key-scheme 'emacs))
        #:name
        (string-append "the emacs scheme has C-c for the page-reading commands, C-h,"
                       " C-x, the C-x 4 independent-buffer prefix, the C-x 8"
                       " character prefix, the tab tree under C-x and M-s as prefixes")))
    (test "a passthrough is one chord, and it cannot also be bound"
      (let ((keymap (make-keymap 'test-keys)))
        (define-key keymap "C-x C-f" 'open-url)
        (define-passthrough keymap "C-z")
        (assert-equal #:expect '("C-z")
          #:got (keymap-passthrough keymap)
          #:name "the chord the page keeps is remembered")
        (define-passthrough keymap "C-z")
        (assert-equal #:expect '("C-z")
          #:got (keymap-passthrough keymap)
          #:name "adding it twice leaves one entry")
        (assert-matches #:pattern (make-regexp "is not a key")
          #:got (refusal-message (lambda () (parse-key-sequence "C-like")))
          #:name "a chord that is not a key at all is refused before the map")
        (assert-matches #:pattern (make-regexp "one chord")
          #:got (refusal-message (lambda () (define-passthrough keymap "C-x C-f")))
          #:name "a passthrough is one chord, not a sequence")
        (define-key keymap "C-y" 'quit)
        (assert-matches #:pattern (make-regexp "cannot also belong to the page")
          #:got (refusal-message (lambda () (define-passthrough keymap "C-y")))
          #:name "a chord a command already runs is refused: one key, one owner")))
    (test "the two schemes bind the commands the core has"
      (let ((emacs (key-scheme 'emacs))
            (cua (key-scheme 'cua))
            (vi (key-scheme 'vi)))
        (assert-equal #:expect '(emacs cua vi)
          #:got (key-schemes)
          #:name
          (string-append "the schemes are the three the milestone names, with "
                         "the default first"))
        (assert-equal #:expect '(("C-c h" . hint)
                                 ("C-c j" . jump-heading)
                                 ("C-c n" . hint-new-tab)
                                 ("C-g" . stop)
                                 ("C-h b" . describe-bindings)
                                 ("C-h k" . describe-key)
                                 ("C-r" . find-in-page-backward)
                                 ("C-s" . find-in-page)
                                 ("C-v" . scroll-page-down)
                                 ("C-x 2" . split-window-below)
                                 ("C-x 3" . split-window-right)
                                 ("C-x 4 b" . switch-buffer-here)
                                 ("C-x 4 f" . open-url-new-buffer)
                                 ("C-x 4 n" . new-buffer)
                                 ("C-x 8 RET" . insert-char)
                                 ("C-x 8 e" . insert-emoji)
                                 ("C-x C-+" . zoom)
                                 ("C-x C-c" . quit)
                                 ("C-x C-e" . eval-expression)
                                 ("C-x C-f" . open)
                                 ("C-x C-s" . save-page)
                                 ("C-x b" . switch-buffer)
                                 ("C-x h" . visit-tree)
                                 ("C-x o" . other-window)
                                 ("C-x t 0" . tab-close)
                                 ("C-x t 2" . tab-new)
                                 ("C-x t M" . tab-reparent)
                                 ("C-x t O" . tab-previous)
                                 ("C-x t R" . tab-group-rename)
                                 ("C-x t RET" . tab-switch)
                                 ("C-x t TAB" . tab-toggle-collapse)
                                 ("C-x t U" . tab-unload)
                                 ("C-x t g" . tab-group)
                                 ("C-x t m" . tab-move)
                                 ("C-x t o" . tab-next)
                                 ("C-x t p" . tab-pin)
                                 ("C-x t r" . tab-rename)
                                 ("C-x t u" . tab-reopen)
                                 ("END" . scroll-to-end)
                                 ("F5" . reload)
                                 ("H" . back)
                                 ("HOME" . scroll-to-top)
                                 ("L" . forward)
                                 ("M-<" . scroll-to-top)
                                 ("M->" . scroll-to-end)
                                 ("M-c" . find-toggle-case)
                                 ("M-n" . find-next)
                                 ("M-r" . find-toggle-regex)
                                 ("M-s l" . consult-open)
                                 ("M-s r" . consult-search)
                                 ("M-v" . scroll-page-up)
                                 ("M-x" . execute-extended-command)
                                 ("PGDN" . scroll-page-down)
                                 ("PGUP" . scroll-page-up)
                                 ("R" . restart)
                                 ("S-DOWN" . windmove-down)
                                 ("S-LEFT" . windmove-left)
                                 ("S-RIGHT" . windmove-right)
                                 ("S-UP" . windmove-up)
                                 ("g" . reload))
          #:got (keymap-bindings emacs)
          #:name
          (string-append "emacs binds every command, plus C-g, H, L, R, g, F5, the "
                         "tab tree, the page scroll and search chords, the Emacs "
                         "buffer and save chords and the M-s consult prefix"))
        (assert-equal #:expect '(("C-+" . zoom)
                                 ("C-END" . scroll-to-end)
                                 ("C-HOME" . scroll-to-top)
                                 ("C-f" . find-in-page)
                                 ("C-g" . stop)
                                 ("C-h b" . describe-bindings)
                                 ("C-h k" . describe-key)
                                 ("C-o" . open)
                                 ("C-q" . quit)
                                 ("C-t" . new-tab)
                                 ("END" . scroll-to-end)
                                 ("F3" . find-next)
                                 ("F5" . reload)
                                 ("HOME" . scroll-to-top)
                                 ("M-LEFT" . back)
                                 ("M-RIGHT" . forward)
                                 ("M-c" . find-toggle-case)
                                 ("M-l" . hint)
                                 ("M-r" . find-toggle-regex)
                                 ("M-x" . execute-extended-command)
                                 ("PGDN" . scroll-page-down)
                                 ("PGUP" . scroll-page-up)
                                 ("R" . restart)
                                 ("S-F3" . find-previous))
          #:got (keymap-bindings cua)
          #:name
          (string-append "cua binds its commands as whole chords, except the C-h "
                         "prefix for C-h k"))
        (assert-equal #:expect '("C-h")
          #:got (keymap-prefixes cua)
          #:name
          (string-append "its one prefix is C-h, for the key-description chord; "
                         "every other chord runs at once"))
        (assert-equal #:expect '("C-z")
          #:got (let ((first (keymap-passthrough emacs)))
                  (define-passthrough emacs "C-w")
                  first)
          #:name "the passthrough list is a copy, so a caller cannot reach the map")
        (assert-equal #:expect #f
          #:got (member "C-w" (keymap-passthrough (key-scheme 'emacs)))
          #:name "and a scheme is fresh on every call")
        (assert-equal #:expect '(("/" . find-in-page)
                                 (":" . execute-extended-command)
                                 ("C-g" . stop)
                                 ("C-h b" . describe-bindings)
                                 ("C-h k" . describe-key)
                                 ("C-w o" . other-window)
                                 ("C-w s" . split-window-below)
                                 ("C-w v" . split-window-right)
                                 ("END" . scroll-to-end)
                                 ("F" . hint-new-tab)
                                 ("G" . scroll-to-end)
                                 ("HOME" . scroll-to-top)
                                 ("M-c" . find-toggle-case)
                                 ("M-r" . find-toggle-regex)
                                 ("M-x" . execute-extended-command)
                                 ("N" . find-previous)
                                 ("PGDN" . scroll-page-down)
                                 ("PGUP" . scroll-page-up)
                                 ("R" . restart)
                                 ("Z Z" . quit)
                                 ("f" . hint)
                                 ("g g" . scroll-to-top)
                                 ("h" . back)
                                 ("i" . insert-mode)
                                 ("j" . tab-next)
                                 ("k" . tab-previous)
                                 ("l" . forward)
                                 ("n" . find-next)
                                 ("r" . reload))
          #:got (keymap-bindings vi)
          #:name
          (string-append "the vi scheme binds the browser's letters and keeps the "
                         "find options where every scheme keeps them"))
        (assert-equal #:expect '("C-h" "C-w" "Z" "g")
          #:got (keymap-prefixes vi)
          #:name
          (string-append "its prefixes are the key description, the window grammar, "
                         "the quit sequence and the top-of-page g prefix, and none "
                         "is a command"))
        (assert-matches #:pattern (make-regexp "not a key scheme")
          #:got (refusal-message (lambda () (key-scheme 'vim)))
          #:name "a scheme nobody defines is refused by name, listing the three")))
    (test "the page search is bound, and C-h k names each command"
      (let ((emacs (key-scheme 'emacs))
            (cua (key-scheme 'cua)))
        (assert-equal #:expect 'find-in-page
          #:got (keymap-ref emacs "C-s")
          #:name "C-s starts or continues a search, as it does in Emacs")
        (assert-equal #:expect 'find-next
          #:got (keymap-ref emacs "M-n")
          #:name "M-n is the next match")
        (assert-equal #:expect 'find-in-page-backward
          #:got (keymap-ref emacs "C-r")
          #:name "C-r opens the find prompt in reverse, as Emacs' reverse isearch does")
        (assert-equal #:expect 'find-toggle-case
          #:got (keymap-ref emacs "M-c")
          #:name "M-c flips case sensitivity")
        (assert-equal #:expect 'find-toggle-regex
          #:got (keymap-ref emacs "M-r")
          #:name "M-r flips the regular-expression reading")
        (assert-equal #:expect 'find-in-page
          #:got (keymap-ref cua "C-f")
          #:name "C-f opens the find bar in a CUA scheme")
        (assert-equal #:expect 'find-next
          #:got (keymap-ref cua "F3")
          #:name "F3 walks forward through the matches")
        (assert-equal #:expect 'find-previous
          #:got (keymap-ref cua "S-F3")
          #:name "and S-F3 walks back")
        (assert-equal #:expect 'find-toggle-case
          #:got (keymap-ref cua "M-c")
          #:name "the two option toggles are the same chords in both schemes")
        (assert-equal #:expect 'find-toggle-regex
          #:got (keymap-ref cua "M-r")
          #:name "because an option belongs to the search, not to the scheme")
        (assert-equal #:expect #t
          #:got (if (member "M-n" (keymap-prefixes emacs)) #f #t)
          #:name "no find chord is also a prefix: a chord is a binding or it is not"))
      (let* ((registry (make-command-registry))
             (emacs (key-scheme 'emacs))
             (cua (key-scheme 'cua)))
        (define-command registry 'find-in-page '()
                        "Search the focused page for text, reading the query in a prompt."
                        (lambda (session) #t)
                        #:interactive '())
        (define-command registry 'find-in-page-backward '()
                        "Search the focused page backward, reading the query in a prompt."
                        (lambda (session) #t)
                        #:interactive '())
        (define-command registry 'find-next '()
                        "Move to the next match of the focused buffer's last search."
                        (lambda (session) #t)
                        #:interactive '())
        (define-command registry 'find-previous '()
                        "Move to the previous match of the focused buffer's last search."
                        (lambda (session) #t)
                        #:interactive '())
        (define-command registry 'find-toggle-case '()
                        (string-append "Make the page search distinguish upper "
                                       "and lower case, or fold case again.")
                        (lambda (session) #t)
                        #:interactive '())
        (define-command registry 'find-toggle-regex '()
                        "Read the page search as a regular expression, or as literal text."
                        (lambda (session) #t)
                        #:interactive '())
        (for-each
         (lambda (keymap sequence command)
           ;; The sequences here are letters, digits and dashes, and a dash is
           ;; literal outside a character class, so the sentence can be matched
           ;; without quoting the key.
           (assert-matches
             #:pattern (make-regexp
                        (string-append "^"
                                       sequence
                                       " runs "
                                       (symbol->string command)
                                       "\\."))
             #:got (describe-key registry keymap sequence)
             #:name (string-append sequence
                                   " is reported as the command the binding names")))
         (list emacs emacs emacs emacs emacs cua cua cua)
         '("C-s" "M-n" "C-r" "M-c" "M-r" "C-f" "F3" "S-F3")
         '(find-in-page find-next find-in-page-backward
                        find-toggle-case find-toggle-regex
                        find-in-page find-next find-previous))
        (assert-matches #:pattern (make-regexp "Interactively it takes no arguments")
          #:got (describe-key registry emacs "C-s")
          #:name "and says the find command asks nothing, which is how M-x reaches it")))

    (test "the emacs scheme keeps the Emacs habits and the consult prefix"
      (let ((emacs (key-scheme 'emacs)))
        (assert-equal #:expect 'open
          #:got (keymap-ref emacs "C-x C-f")
          #:name "C-x C-f is open, as find-file is in Emacs")
        (assert-equal #:expect 'switch-buffer
          #:got (keymap-ref emacs "C-x b")
          #:name "C-x b switches buffer")
        (assert-equal #:expect 'save-page
          #:got (keymap-ref emacs "C-x C-s")
          #:name "C-x C-s saves the page")
        (assert-equal #:expect 'consult-open
          #:got (keymap-ref emacs "M-s l")
          #:name "M-s l is the consult open prompt")
        (assert-equal #:expect 'consult-search
          #:got (keymap-ref emacs "M-s r")
          #:name "M-s r is the interactive consult search")
        (assert-equal #:expect #f
          #:got (keymap-ref emacs "M-s")
          #:name "M-s is a prefix, not a command")
        (assert-true (and (member "M-s" (keymap-prefixes emacs)) #t)
          #:name "and its prefix is computed from the two consult bindings")
        (assert-equal #:expect 'insert-char
          #:got (keymap-ref emacs "C-x 8 RET")
          #:name "C-x 8 RET is the character picker")
        (assert-equal #:expect 'insert-emoji
          #:got (keymap-ref emacs "C-x 8 e")
          #:name "C-x 8 e is the emoji picker")
        (assert-equal #:expect #f
          #:got (keymap-ref emacs "C-x 8")
          #:name "C-x 8 is a prefix, not a command")
        (assert-true (and (member "C-x 8" (keymap-prefixes emacs)) #t)
          #:name "and its prefix is computed from the two picker bindings")))

    (test "C-v and M-v scroll in emacs, and PageDown and PageUp scroll in every scheme"
      (let ((emacs (key-scheme 'emacs))
            (cua (key-scheme 'cua))
            (vi (key-scheme 'vi)))
        (for-each
         (lambda (scheme)
           (assert-equal #:expect 'scroll-page-down
             #:got (keymap-ref scheme "PGDN")
             #:name "PageDown scrolls the focused page down")
           (assert-equal #:expect 'scroll-page-up
             #:got (keymap-ref scheme "PGUP")
             #:name "PageUp scrolls the focused page up"))
         (list emacs cua vi))
        (assert-equal #:expect 'scroll-page-down
          #:got (keymap-ref emacs "C-v")
          #:name "C-v scrolls down, as it does in Emacs")
        (assert-equal #:expect 'scroll-page-up
          #:got (keymap-ref emacs "M-v")
          #:name "M-v scrolls up, as it does in Emacs")
        (assert-equal #:expect #f
          #:got (keymap-ref cua "C-v")
          #:name "C-v is not taken from a CUA page")
        (assert-equal #:expect 'new-tab
          #:got (keymap-ref cua "C-t")
          #:name "C-t opens a fresh new tab in CUA, as browsers teach")
        (assert-equal #:expect #f
          #:got (keymap-ref vi "M-v")
          #:name "M-v is not taken from a vi page")))

    (test "the scroll-to-top and scroll-to-end shortcuts are bound in every scheme"
      (let ((emacs (key-scheme 'emacs))
            (cua (key-scheme 'cua))
            (vi (key-scheme 'vi)))
        (for-each
         (lambda (scheme)
           (assert-equal #:expect 'scroll-to-top
             #:got (keymap-ref scheme "HOME")
             #:name "HOME scrolls the focused page to its top in every scheme")
           (assert-equal #:expect 'scroll-to-end
             #:got (keymap-ref scheme "END")
             #:name "END scrolls the focused page to its end in every scheme"))
         (list emacs cua vi))
        (assert-equal #:expect 'scroll-to-top
          #:got (keymap-ref emacs "M-<")
          #:name "M-< is the Emacs beginning-of-page jump")
        (assert-equal #:expect 'scroll-to-end
          #:got (keymap-ref emacs "M->")
          #:name "M-> is the Emacs end-of-page jump")
        (assert-equal #:expect 'scroll-to-top
          #:got (keymap-ref cua "C-HOME")
          #:name "C-HOME is the CUA document-top jump")
        (assert-equal #:expect 'scroll-to-end
          #:got (keymap-ref cua "C-END")
          #:name "C-END is the CUA document-end jump")
        (assert-equal #:expect 'scroll-to-top
          #:got (keymap-ref vi "g g")
          #:name "gg is the Vim top-of-page jump")
        (assert-equal #:expect 'scroll-to-end
          #:got (keymap-ref vi "G")
          #:name "G is the Vim end-of-page jump")))

    (test "Shift-arrows are windmove in emacs and stay page keys in CUA and vi"
      (let ((emacs (key-scheme 'emacs))
            (cua (key-scheme 'cua))
            (vi (key-scheme 'vi)))
        (for-each
         (lambda (entry)
           (assert-equal #:expect (cdr entry)
             #:got (keymap-ref emacs (car entry))
             #:name (string-append (car entry)
                                   " runs the directional windmove command"))
           (assert-equal #:expect #f
             #:got (keymap-ref cua (car entry))
             #:name (string-append (car entry)
                                   " is not taken from a CUA page"))
           (assert-equal #:expect #f
             #:got (keymap-ref vi (car entry))
             #:name (string-append (car entry)
                                   " is not taken from a vi page")))
         '(("S-LEFT" . windmove-left)
           ("S-RIGHT" . windmove-right)
           ("S-UP" . windmove-up)
           ("S-DOWN" . windmove-down)))))

    (test "C-h k describes a vi key in the vi map, and a prefix lists its grammar"
      (let* ((registry (make-command-registry))
             (vi (key-scheme 'vi)))
        (define-command registry 'find-in-page '()
                        "Search the focused page for text."
                        (lambda (session) #t)
                        #:interactive '())
        (define-command registry 'quit '()
                        "Ask the host to shut down."
                        (lambda (session) #t)
                        #:interactive '())
        (define-command registry 'insert-mode '()
                        "Let the page take the keyboard."
                        (lambda (session) #t)
                        #:interactive '())
        (let ((search (describe-key registry vi "/"))
              (quit-key (describe-key registry vi "Z Z"))
              (window-prefix (describe-key registry vi "C-w")))
          (assert-true (and (string-contains search "/ runs find-in-page.") #t)
            #:name "a letter names the command it runs in this scheme")
          (assert-true (and (string-contains quit-key "Z Z runs quit.") #t)
            #:name "and a two-chord sequence names the command at its end")
          (assert-true (and (string-contains (describe-key registry vi "i")
                                             "i runs insert-mode.")
                         #t)
            #:name "i is reported as entering insert mode, which is what makes vi modal")
          (assert-true (and (string-contains window-prefix "C-w is a prefix") #t)
            #:name "the window grammar is described as a prefix")
          (assert-true (and (string-contains window-prefix "C-w s runs split-window-below")
                         #t)
            #:name "and the prefix lists the bindings under it")
          (assert-true (and (string-contains (describe-key registry vi "q")
                                             "is not bound in the vi keymap")
                         #t)
            #:name
            (string-append "an unbound letter is reported as going to the page, "
                           "which is what makes insert mode unnecessary for "
                           "those keys")))))

    (test "describe-key says what a key does, in its four ways"
      (let* ((registry (make-command-registry))
             (emacs (key-scheme 'emacs)))
        (define-command registry 'open '()
                        "Open a URL or search in the current buffer."
                        (lambda (session) #t)
                        #:interactive '())
        (define-command registry 'quit '()
                        "Ask the host to shut down."
                        (lambda (session) #t)
                        #:interactive '())
        (define-command registry 'split-window-below '()
                        "Split the focused pane, showing its buffer below it."
                        (lambda (session) #t)
                        #:interactive '())
        (define-command registry 'split-window-right '()
                        "Split the focused pane, showing its buffer to its right."
                        (lambda (session) #t)
                        #:interactive '())
        (define-command registry 'other-window '()
                        "Move focus to the next pane of this frame, wrapping."
                        (lambda (session) #t)
                        #:interactive '())
        (define-command registry 'reload '()
                        "Load the focused window's URL again."
                        (lambda (session) #t)
                        #:interactive '())
        (define-command registry 'stop '()
                        "Stop the load in the focused window."
                        (lambda (session) #t)
                        #:interactive '())
        (define-command registry 'zoom '(factor)
                        "Zoom the focused page by factor."
                        (lambda (session factor) factor)
                        #:interactive '(number))
        (let ((bound (describe-key registry emacs "C-x C-f"))
              (split (describe-key registry emacs "C-x 2"))
              (focus (describe-key registry emacs "C-x o"))
              (reload-key (describe-key registry emacs "g"))
              (stop-key (describe-key registry emacs "C-g"))
              (zoom-key (describe-key registry emacs "C-x C-+"))
              (prefix (describe-key registry emacs "C-x"))
              (passed (describe-key registry emacs "C-z"))
              (unbound (describe-key registry emacs "C-x z")))
          (assert-matches #:pattern (make-regexp "^C-x C-f runs open\\.")
            #:got bound
            #:name "a bound key names the command it runs")
          (assert-matches #:pattern (make-regexp "Interactively it takes no arguments")
            #:got bound
            #:name "and carries the whole of describe-command, which is what C-h k shows")
          (assert-matches #:pattern (make-regexp "^C-x 2 runs split-window-below\\.")
            #:got split
            #:name "C-x 2 is reported as the split the milestone names")
          (assert-matches #:pattern (make-regexp "Interactively it takes no arguments")
            #:got split
            #:name "and says the command asks nothing, which is how M-x reaches it")
          (assert-matches #:pattern (make-regexp "^C-x o runs other-window\\.")
            #:got focus
            #:name "and C-x o is reported as moving focus")
          (assert-matches #:pattern (make-regexp "^g runs reload\\.")
            #:got reload-key
            #:name "g is the reload binding C-h k reports")
          (assert-matches #:pattern (make-regexp "^C-x C-\\+ runs zoom\\.")
            #:got zoom-key
            #:name "C-x C-+ is reported as zoom")
          (assert-matches #:pattern (make-regexp "asks for Number \\(factor\\)")
            #:got zoom-key
            #:name "and says it asks for the number the command takes")
          (assert-matches #:pattern (make-regexp "^C-g runs stop\\.")
            #:got stop-key
            #:name "C-g is the stop binding C-h k reports")
          (assert-matches #:pattern (make-regexp "^C-x is a prefix in the emacs keymap")
            #:got prefix
            #:name "a prefix says so, naming the keymap")
          (assert-matches #:pattern (make-regexp "C-x 2 runs split-window-below")
            #:got prefix
            #:name "and lists what is under it, so the user can see the grammar")
          (assert-matches #:pattern (make-regexp "C-x C-f runs open")
            #:got prefix
            #:name "including the chords that were already there")
          (assert-matches #:pattern (make-regexp "^C-z goes to the page")
            #:got passed
            #:name "a passthrough says the page gets the key")
          (assert-matches #:pattern (make-regexp "not bound in the emacs keymap")
            #:got unbound
            #:name "an unbound key says so, and says where it goes")))
      (let ((registry (make-command-registry))
            (keymap (make-keymap 'stale-keys)))
        (define-key keymap "C-r" 'reload)
        (assert-matches #:pattern (make-regexp "Nothing defines reload")
          #:got (describe-key registry keymap "C-r")
          #:name "a binding naming a command no registry holds is reported, not faked")))
    (test "the snapshot has the six fields the host executes"
      (let ((snapshot (keymap-snapshot (key-scheme 'emacs))))
        (assert-equal #:expect '("mode" "bindings" "prefixes" "passthrough" "leader"
                                 "which-key")
          #:got (map car snapshot)
          #:name "the fields, in the order a reader and the golden file see them")
        (assert-equal #:expect "normal"
          #:got (assoc-ref snapshot "mode")
          #:name "the mode names the grammar the bindings apply in")
        (assert-equal #:expect '(("C-c h" . "hint")
                                 ("C-c j" . "jump-heading")
                                 ("C-c n" . "hint-new-tab")
                                 ("C-g" . "stop")
                                 ("C-h b" . "describe-bindings")
                                 ("C-h k" . "describe-key")
                                 ("C-r" . "find-in-page-backward")
                                 ("C-s" . "find-in-page")
                                 ("C-v" . "scroll-page-down")
                                 ("C-x 2" . "split-window-below")
                                 ("C-x 3" . "split-window-right")
                                 ("C-x 4 b" . "switch-buffer-here")
                                 ("C-x 4 f" . "open-url-new-buffer")
                                 ("C-x 4 n" . "new-buffer")
                                 ("C-x 8 RET" . "insert-char")
                                 ("C-x 8 e" . "insert-emoji")
                                 ("C-x C-+" . "zoom")
                                 ("C-x C-c" . "quit")
                                 ("C-x C-e" . "eval-expression")
                                 ("C-x C-f" . "open")
                                 ("C-x C-s" . "save-page")
                                 ("C-x b" . "switch-buffer")
                                 ("C-x h" . "visit-tree")
                                 ("C-x o" . "other-window")
                                 ("C-x t 0" . "tab-close")
                                 ("C-x t 2" . "tab-new")
                                 ("C-x t M" . "tab-reparent")
                                 ("C-x t O" . "tab-previous")
                                 ("C-x t R" . "tab-group-rename")
                                 ("C-x t RET" . "tab-switch")
                                 ("C-x t TAB" . "tab-toggle-collapse")
                                 ("C-x t U" . "tab-unload")
                                 ("C-x t g" . "tab-group")
                                 ("C-x t m" . "tab-move")
                                 ("C-x t o" . "tab-next")
                                 ("C-x t p" . "tab-pin")
                                 ("C-x t r" . "tab-rename")
                                 ("C-x t u" . "tab-reopen")
                                 ("END" . "scroll-to-end")
                                 ("F5" . "reload")
                                 ("H" . "back")
                                 ("HOME" . "scroll-to-top")
                                 ("L" . "forward")
                                 ("M-<" . "scroll-to-top")
                                 ("M->" . "scroll-to-end")
                                 ("M-c" . "find-toggle-case")
                                 ("M-n" . "find-next")
                                 ("M-r" . "find-toggle-regex")
                                 ("M-s l" . "consult-open")
                                 ("M-s r" . "consult-search")
                                 ("M-v" . "scroll-page-up")
                                 ("M-x" . "execute-extended-command")
                                 ("PGDN" . "scroll-page-down")
                                 ("PGUP" . "scroll-page-up")
                                 ("R" . "restart")
                                 ("S-DOWN" . "windmove-down")
                                 ("S-LEFT" . "windmove-left")
                                 ("S-RIGHT" . "windmove-right")
                                 ("S-UP" . "windmove-up")
                                 ("g" . "reload"))
          #:got (assoc-ref snapshot "bindings")
          #:name "the bindings carry command names as strings, which is what the wire holds")
        (assert-equal #:expect '#("C-c" "C-h" "C-x" "C-x 4" "C-x 8" "C-x t" "M-s")
          #:got (assoc-ref snapshot "prefixes")
          #:name "the prefixes are a vector, because a JSON array is what the host decodes")
        (assert-equal #:expect '#("C-z")
          #:got (assoc-ref snapshot "passthrough")
          #:name "and so is the passthrough list")
        (assert-equal #:expect "ESC"
          #:got (assoc-ref snapshot "leader")
          #:name "the leader is the chord the core keeps in every mode")
        (assert-equal #:expect '(("enabled" . #t)
                                 ("delay-ms" . 600)
                                 ("max-chars" . 72)
                                 ("max-rows" . 12)
                                 ("max-lines" . 14))
          #:got (assoc-ref snapshot "which-key")
          #:name "which-key is on by default with the table's drawing caps"))
      (let ((insert (keymap-snapshot (key-scheme 'cua) #:mode 'insert))
            (passthrough (keymap-snapshot (key-scheme 'emacs) #:mode 'passthrough)))
        (assert-equal #:expect "insert"
          #:got (assoc-ref insert "mode")
          #:name "a caller can name the mode the map belongs to")
        (assert-equal #:expect '()
          #:got (assoc-ref insert "bindings")
          #:name "an insert snapshot carries no browser bindings")
        (assert-equal #:expect '#()
          #:got (assoc-ref insert "prefixes")
          #:name "and no prefix that would hold a page's typing")
        (assert-equal #:expect '#()
          #:got (assoc-ref passthrough "passthrough")
          #:name "a passthrough snapshot leaves even the passthrough chords behind"))
      (assert-matches #:pattern (make-regexp "not an engine mode")
        #:got (refusal-message
               (lambda () (keymap-snapshot (key-scheme 'emacs) #:mode 'visual)))
        #:name "a mode the routing table does not know is refused")
      (let ((off (keymap-snapshot (key-scheme 'emacs) #:which-key #f
                                  #:which-key-delay 0))
            (capped (keymap-snapshot (key-scheme 'emacs)
                                     #:which-key-max-chars 40
                                     #:which-key-max-rows 3
                                     #:which-key-max-lines 5)))
        (assert-equal #:expect '(("enabled" . #f)
                                 ("delay-ms" . 0)
                                 ("max-chars" . 72)
                                 ("max-rows" . 12)
                                 ("max-lines" . 14))
          #:got (assoc-ref off "which-key")
          #:name "a caller can turn which-key off and show it at once")
        (assert-equal #:expect '(("max-chars" . 40)
                                 ("max-rows" . 3)
                                 ("max-lines" . 5))
          #:got (list (assoc "max-chars" (assoc-ref capped "which-key"))
                      (assoc "max-rows" (assoc-ref capped "which-key"))
                      (assoc "max-lines" (assoc-ref capped "which-key")))
          #:name "and a caller can name the panel's three drawing caps"))
      (assert-matches #:pattern (make-regexp "which-key-delay")
        #:got (refusal-message
               (lambda () (keymap-snapshot (key-scheme 'emacs)
                                           #:which-key-delay 5001)))
        #:name "a delay outside the config row's bounds is refused")
      (assert-matches #:pattern (make-regexp "which-key-max-rows")
        #:got (refusal-message
               (lambda () (keymap-snapshot (key-scheme 'emacs)
                                           #:which-key-max-rows 0)))
        #:name "a drawing cap outside its config row is refused by name"))
    (test "the snapshot the core compiles is the fixture the host decodes"
      (assert-equal #:expect (fixture-text)
        #:got (scm->json-string (keymap-snapshot (key-scheme 'emacs)))
        #:name
        (string-append
         %fixture
         " is what the emacs scheme compiles to; regenerate it with"
         " `guile scripts/policy-snapshot.scm`")))))

(define (spec)
  (veritas-run keys-suite))
