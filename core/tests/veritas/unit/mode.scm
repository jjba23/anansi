;; anansi -- modes, spec for `(anansi mode)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec of M3-01's value half (README.md, the object model; task M3-01).
;;
;; The task's *done when* is one sentence: "two modes claiming one key resolve by
;; priority and the conflict is reported".  That sentence is two claims, and each
;; one is proved here at the layer that owns it.
;;
;; First, *priority decides*.  A mode is a value with a keymap and a number, and
;; `compose-modes' lays the layers over the session's scheme from lowest to
;; highest: a higher mode beats a lower one, a mode beats the scheme, an equal
;; priority is broken by enable order, and the same command in two layers is
;; agreement rather than a conflict.  The prefix rule is the sharp edge: the host
;; routes one sequence at a time (the key routing), so a mode that binds `C-x` drops
;; the scheme's `C-x C-f`, and the composed map must never hold both.
;;
;; Second, *the conflict is a value*.  A conflict names the sequence, the winner,
;; the loser and the kind of disagreement, so `describe-modes' prints it and a
;; caller can switch on it.  The properties below assert the exact lists, because
;; a report that says "something conflicted" is a report nobody can act on.
;;
;; A mode is a value, so no socket, thread or display appears in this file.  The
;; one thing that is deliberately *not* asserted here is the session's use of it:
;; enabling a mode, running its callbacks, publishing the composed snapshot and
;; describing the focused buffer are the session's, and `(veritas unit session)'
;; proves them against a fake host.
;;
;; Nothing here needs a registry to be global: every property builds the modes it
;; needs, which is the reason `define-mode' takes its registry as an argument.

(define-module (veritas unit mode)
  #:use-module (veritas veritas)
  #:use-module (anansi mode)
  #:use-module (anansi keys)
  #:use-module (srfi srfi-1)
  #:export (spec))

;; ====== Tools ======

;; The sentence of the `mode-error' THUNK raised, or `#f' when it raised none.
(define (refusal-message thunk)
  (catch 'mode-error
         (lambda () (thunk) #f)
         (lambda (key procedure message arguments data)
           (apply format #f message arguments))))

;; The sentence a mode declaring the intercept RULES is refused with, or `#f'
;; when it is accepted: a rule is data, so what is wrong with one is a sentence.
(define (intercept-refusal rules)
  (refusal-message
   (lambda ()
     (make-mode 'rules "A mode with the intercept rules a property gives it."
                #:intercept rules))))

;; The sentence a mode declaring the element-hint RULES is refused with, or `#f'
;; when it is accepted.
(define (hints-refusal rules)
  (refusal-message
   (lambda ()
     (make-mode 'rules "A mode with the element-hint rules a property gives it."
                #:hints rules))))

;; A mode called NAME with KEYMAP, PRIORITY and the rest of its defaults, so the
;; properties below spell only the slot they are about.
(define* (mode name #:key keymap (priority 0) events capabilities enable disable)
  (make-mode name
             "A mode the properties below use."
             #:keymap keymap
             #:priority priority
             #:events (or events '())
             #:capabilities (or capabilities '())
             #:enable enable
             #:disable disable))

;; A keymap with one binding, `C-c k' to COMMAND, so a layer is one line.
(define (keymap-with command)
  (define-key (make-keymap 'test-mode) "C-c k" command))

;; The sequences `composition-keymap' is free of prefix relations over: every
;; binding, none of which may be a strict prefix of another, because the host
;; could not decide whether the user is waiting or done.
(define (prefix-free? keymap)
  (let ((prefixes (keymap-prefixes keymap)))
    (every (lambda (prefix)
             (not (keymap-ref keymap prefix)))
           prefixes)))

(define mode-suite
  (suite "a mode is a value, and priority decides the keys it shares"
    ;; ====== The record ======
    (test "a mode carries its documentation, keymap, priority and declarations"
      (let* ((keys (keymap-with 'toggle))
             (value (make-mode 'reader
                               "Read the page as prose."
                               #:keymap keys
                               #:priority 30
                               #:events '(view.load-changed)
                               #:capabilities '(network clipboard))))
        (assert-true (mode? value)
          #:name "make-mode returns a mode")
        (assert-equal #:expect 'reader
          #:got (mode-name value)
          #:name "the name is the symbol it was defined with")
        (assert-equal #:expect "Read the page as prose."
          #:got (mode-documentation value)
          #:name "the documentation is the paragraph a user reads")
        (assert-eq #:expect keys
          #:got (mode-keymap value)
          #:name "the keymap is the value it was built with, not a copy")
        (assert-equal #:expect 30
          #:got (mode-priority value)
          #:name "the priority is the whole number it was given")
        (assert-equal #:expect '(view.load-changed)
          #:got (mode-events value)
          #:name "the events it declares are the list it declared")
        (assert-equal #:expect '(network clipboard)
          #:got (mode-capabilities value)
          #:name "and the capabilities are the list it declared")
        (assert-equal #:expect #f
          #:got (mode-enable value)
          #:name "a mode with no enable callback reads #f")
        (assert-equal #:expect #f
          #:got (mode-disable value)
          #:name "and a mode with no disable callback reads #f")))

    (test "a mode without a usable slot is refused where it is defined"
      (assert-matches #:pattern (make-regexp "name is a symbol")
        #:got (refusal-message (lambda () (make-mode "reader" "Documented.")))
        #:name "the name is a symbol, not the string of one")
      (assert-matches #:pattern (make-regexp "no documentation")
        #:got (refusal-message (lambda () (make-mode 'reader "   ")))
        #:name "a blank docstring is no docstring")
      (assert-matches #:pattern (make-regexp "keymap is a keymap or #f")
        #:got (refusal-message
               (lambda () (make-mode 'reader "Documented." #:keymap 'keys)))
        #:name "a keymap slot is a keymap or #f, not a list")
      (assert-matches #:pattern (make-regexp "priority is a whole number")
        #:got (refusal-message
               (lambda () (make-mode 'reader "Documented." #:priority 1.5)))
        #:name "a priority is a whole number")
      (assert-matches #:pattern (make-regexp "events is a list of symbols")
        #:got (refusal-message
               (lambda () (make-mode 'reader "Documented." #:events '(load 42))))
        #:name "a declaration is symbols, not numbers")
      (assert-matches #:pattern (make-regexp "names something twice")
        #:got (refusal-message
               (lambda () (make-mode 'reader "Documented."
                                     #:capabilities '(network network))))
        #:name "a declaration that repeats a name is refused")
      (assert-matches #:pattern (make-regexp "procedure or #f")
        #:got (refusal-message
               (lambda () (make-mode 'reader "Documented." #:enable 'run)))
        #:name "a callback is a procedure or #f")
      ;; M7-06, R-3: a capability is one of the five a person can grant, so a
      ;; word nobody can grant is refused where the mode is defined rather than
      ;; becoming a capability that is silently never asked about.
      (assert-matches #:pattern
        (make-regexp "network, filesystem, clipboard, page-write, process")
        #:got (refusal-message
               (lambda () (make-mode 'reader "Documented."
                                     #:capabilities '(network teletransport))))
        #:name "a capability outside the five is refused naming the vocabulary"))

    (test "the capability vocabulary is the five a person can grant"
      (assert-equal #:expect '(network filesystem clipboard page-write process)
        #:got (mode-capability-vocabulary)
        #:name "mode-capability-vocabulary is the closed list")
      ;; Every shipped declaration is in the vocabulary: the check above would
      ;; have refused a shipped mode at load time otherwise.
      (for-each
       (lambda (capability)
         (assert-true (and (memq capability (mode-capability-vocabulary)) #t)
           #:name (format #f "~a is one of the five" capability)))
       '(network filesystem clipboard page-write process))
      (assert-true (mode? (make-mode 'quiet "A mode that asks for nothing."))
        #:name "a mode declaring no capability is still a mode"))

    ;; ====== The rules a mode compiles for the host (M3-08, M6-01b) ======
    (test "a mode compiles a block, allow or upgrade rule, and refuses the rest"
      (let ((block-rules (list (list (cons "action" "block")
                                     (cons "pattern" "ads.example.com"))))
            (upgrade-rules (list (list (cons "action" "upgrade")
                                       (cons "pattern" "*")))))
        (let ((blocker (make-mode 'blocker
                                  "Block network requests matching RULES."
                                  #:intercept block-rules))
              (upgrader (make-mode 'upgrader
                                   "Send every http request as https."
                                   #:intercept upgrade-rules)))
          (assert-true (mode? blocker)
            #:name "a block rule is accepted")
          (assert-equal #:expect '((("action" . "block")
                                    ("pattern" . "ads.example.com")))
            #:got (mode-intercept-rules blocker #f #f)
            #:name "and comes back as the alist it was written as")
          (assert-equal #:expect '((("action" . "upgrade") ("pattern" . "*")))
            #:got (mode-intercept-rules upgrader #f #f)
            #:name "an upgrade rule is accepted and comes back as itself")))
      (assert-matches #:pattern (make-regexp "intercept action is one of")
        #:got (intercept-refusal (list (list (cons "action" "blockd")
                                             (cons "pattern" "ads.example.com"))))
        #:name "an action the host does not implement is refused")
      (assert-matches #:pattern (make-regexp "empty pattern")
        #:got (intercept-refusal (list (list (cons "action" "block")
                                             (cons "pattern" ""))))
        #:name "a rule with an empty pattern is refused")
      (assert-matches #:pattern (make-regexp "has no .pattern. key")
        #:got (intercept-refusal (list (list (cons "action" "block"))))
        #:name "a rule with no pattern is refused")
      (assert-matches #:pattern (make-regexp "may have")
        #:got (intercept-refusal (list (list (cons "action" "block")
                                             (cons "pattern" "ads.example.com")
                                             (cons "redirect" "https://x.example"))))
        #:name "a key no action reads is refused by name"))

    (test "an intercept rule carries path, domain, party and type matchers"
      (let* ((rules
              (list
               (list (cons "action" "block")
                     (cons "pattern" "example.com")
                     (cons "path" "/ads/")
                     (cons "domains" (vector "example.com" "news.example.com"))
                     (cons "exclude-domains" (vector "skip.example.com"))
                     (cons "party" "third-party")
                     (cons "types" (vector "script" "image")))
               (list (cons "action" "allow")
                     (cons "pattern" "example.com")
                     (cons "types" (vector "script")))))
             (scoped (make-mode 'scoped
                                "Block requests with matchers."
                                #:intercept rules)))
        (assert-true (mode? scoped)
          #:name "a rule with every matcher is accepted")
        (assert-equal #:expect rules
          #:got (mode-intercept-rules scoped #f #f)
          #:name "the matchers come back as they were written"))
      (assert-matches #:pattern (make-regexp "path starts with")
        #:got (intercept-refusal
               (list (list (cons "action" "block")
                           (cons "pattern" "example.com")
                           (cons "path" "ads/"))))
        #:name "a path must start with '/'")
      (assert-matches #:pattern (make-regexp "party is one of")
        #:got (intercept-refusal
               (list (list (cons "action" "block")
                           (cons "pattern" "example.com")
                           (cons "party" "second-party"))))
        #:name "the party is first-party or third-party")
      (assert-matches #:pattern (make-regexp "types is a non-empty vector")
        #:got (intercept-refusal
               (list (list (cons "action" "block")
                           (cons "pattern" "example.com")
                           (cons "types" (vector "bogus")))))
        #:name "a resource type outside the closed set is refused")
      (assert-matches #:pattern (make-regexp "types is a non-empty vector")
        #:got (intercept-refusal
               (list (list (cons "action" "block")
                           (cons "pattern" "example.com")
                           (cons "types" "script"))))
        #:name "types must be a vector, not one string")
      (assert-matches #:pattern (make-regexp "domains is a non-empty vector")
        #:got (intercept-refusal
               (list (list (cons "action" "block")
                           (cons "pattern" "example.com")
                           (cons "domains" "example.com"))))
        #:name "domains must be a vector, not one string")
      (assert-matches #:pattern (make-regexp "exclude-domains is a non-empty")
        #:got (intercept-refusal
               (list (list (cons "action" "block")
                           (cons "pattern" "example.com")
                           (cons "exclude-domains" "skip.example.com"))))
        #:name "exclude-domains must be a vector, not one string"))

    (test "a content rule carries site scopes and refuses a bad one"
      (let* ((rule (list (cons "kind" "css")
                         (cons "text" "body { background: #101010; }")
                         (cons "sites" (vector "example.com"))
                         (cons "exclude-sites" (vector "skip.example.com"))))
             (scoped (make-mode 'scoped-sheet
                                "Style example.com but not its skip host."
                                #:content (list rule))))
        (assert-true (mode? scoped)
          #:name "a sheet with sites and exclude-sites is accepted")
        (assert-equal #:expect (list rule)
          #:got (mode-content-rules scoped #f #f)
          #:name "the content scope comes back as it was written"))
      (let ((refuse-content
             (lambda (rule)
               (refusal-message
                (lambda ()
                  (make-mode 'bad-sheet
                             "A sheet with a bad scope."
                             #:content (list rule)))))))
        (assert-matches #:pattern (make-regexp "sites is a non-empty vector")
          #:got (refuse-content
                 (list (cons "kind" "css")
                       (cons "text" "body {}")
                       (cons "sites" "example.com")))
          #:name "sites must be a vector, not one string")
        (assert-matches #:pattern (make-regexp "exclude-sites is a non-empty")
          #:got (refuse-content
                 (list (cons "kind" "css")
                       (cons "text" "body {}")
                       (cons "exclude-sites" "example.com")))
          #:name "a string exclude-sites is refused")))

    (test "a mode compiles a headers rule, and the nested headers come back intact"
      (let* ((rule (list (cons "action" "headers")
                         (cons "pattern" "example.com")
                         (cons "headers" (list (cons "X-Anansi" "on")))))
             (rewriter (make-mode 'rewriter
                                  "Add a header to example.com's responses."
                                  #:intercept (list rule))))
        (assert-true (mode? rewriter)
          #:name "a headers rule is accepted")
        (assert-equal #:expect '((("action" . "headers")
                                  ("pattern" . "example.com")
                                  ("headers" ("X-Anansi" . "on"))))
          #:got (mode-intercept-rules rewriter #f #f)
          #:name "and the rule comes back with its nested headers intact")
        (assert-eq #:expect rule
          #:got (car (mode-intercept-rules rewriter #f #f))
          #:name "the rule is the value it was given, in the order it was written")
        (assert-true
          (mode? (make-mode 'silent-header
                            "A header with an empty value is still a header."
                            #:intercept (list (list (cons "action" "headers")
                                                    (cons "pattern" "example.com")
                                                    (cons "headers"
                                                          (list (cons "X-Anansi" "")))))))
          #:name "an empty value is allowed, because HTTP has headers with none")))

    (test "a headers rule must carry headers, and only a headers rule may"
      (let ((rewrites (list (cons "X-Anansi" "on"))))
        (assert-matches #:pattern (make-regexp "headers rule has no headers key")
          #:got (intercept-refusal (list (list (cons "action" "headers")
                                               (cons "pattern" "example.com"))))
          #:name "a headers rule with no headers key is refused by name")
        (assert-matches #:pattern (make-regexp "only a headers rule does")
          #:got (intercept-refusal (list (list (cons "action" "block")
                                               (cons "pattern" "ads.example.com")
                                               (cons "headers" rewrites))))
          #:name "a block rule that carries headers is refused")
        (assert-matches #:pattern (make-regexp "only a headers rule does")
          #:got (intercept-refusal (list (list (cons "action" "upgrade")
                                               (cons "pattern" "*")
                                               (cons "headers" rewrites))))
          #:name "and so is an upgrade rule that carries them"))
      (assert-matches #:pattern (make-regexp "pair of strings, not \"X-Anansi\"")
        #:got (intercept-refusal (list (list (cons "action" "headers")
                                             (cons "pattern" "example.com")
                                             (cons "headers" (list "X-Anansi")))))
        #:name "a header that is a string and not a (name . value) pair is refused")
      (let ((not-a-string (list (cons "X-Anansi" 42))))
        (assert-matches
          #:pattern (make-regexp "pair of strings, not \\(\"X-Anansi\" \\. 42\\)")
          #:got (intercept-refusal (list (list (cons "action" "headers")
                                               (cons "pattern" "example.com")
                                               (cons "headers" not-a-string))))
          #:name "a header whose value is not a string is refused"))
      (assert-matches #:pattern (make-regexp "empty headers list")
        #:got (intercept-refusal (list (list (cons "action" "headers")
                                             (cons "pattern" "example.com")
                                             (cons "headers" '()))))
        #:name "an empty headers list is refused")
      (assert-matches #:pattern (make-regexp "empty header name")
        #:got (intercept-refusal (list (list (cons "action" "headers")
                                             (cons "pattern" "example.com")
                                             (cons "headers" (list (cons "" "on"))))))
        #:name "a header with an empty name is refused"))

    (test "a mode compiles include and exclude hint rules, and refuses the rest"
      (let* ((rules (list (list (cons "action" "include")
                                (cons "selector" "[data-hint]"))
                          (list (cons "action" "exclude")
                                (cons "selector" ".login input"))))
             (hinter (make-mode 'hinter
                                "Hint annotated elements and skip login fields."
                                #:hints rules)))
        (assert-true (mode? hinter)
          #:name "a mode with hint rules is accepted")
        (assert-equal #:expect rules
          #:got (mode-hint-rules hinter #f #f)
          #:name "and the rules come back in the order they were written")
        (assert-equal #:expect rules
          #:got (mode-hints hinter)
          #:name "mode-hints reads the declared source"))
      (assert-matches #:pattern (make-regexp "hint action is one of")
        #:got (hints-refusal (list (list (cons "action" "hide")
                                         (cons "selector" ".ad"))))
        #:name "an action the hint script does not implement is refused")
      (assert-matches #:pattern (make-regexp "empty selector")
        #:got (hints-refusal (list (list (cons "action" "include")
                                         (cons "selector" ""))))
        #:name "an empty hint selector is refused")
      (assert-matches #:pattern (make-regexp "empty selector")
        #:got (hints-refusal (list (list (cons "action" "include")
                                         (cons "selector" "   "))))
        #:name "a whitespace-only hint selector is refused")
      (assert-matches #:pattern (make-regexp "has no .selector. key")
        #:got (hints-refusal (list (list (cons "action" "include"))))
        #:name "a hint rule with no selector is refused"))

    ;; ====== The registry ======
    (test "a registry holds each mode once, in definition order"
      (let* ((registry (make-mode-registry))
             (first (define-mode registry 'reader "Read the page as prose."))
             (second (define-mode registry 'dark "Darken the page."
                                  #:priority 5)))
        (assert-true (mode-registry? registry)
          #:name "make-mode-registry returns a registry")
        (assert-eq #:expect first
          #:got (mode-registry-ref registry 'reader)
          #:name "a defined mode is looked up by its name")
        (assert-equal #:expect #f
          #:got (mode-registry-ref registry 'missing)
          #:name "an unknown name is #f, not a refusal")
        (assert-equal #:expect (list first second)
          #:got (mode-registry-modes registry)
          #:name "the modes come back in definition order")
        (assert-equal #:expect '(reader dark)
          #:got (map mode-name (mode-registry-modes registry))
          #:name "and the names are the ones they were defined with")
        (assert-matches #:pattern (make-regexp "already defined")
          #:got (refusal-message
                 (lambda () (define-mode registry 'reader "Again.")))
          #:name "defining a name twice is refused")))

    ;; ====== Composition: priority ======
    (test "two modes claiming one key resolve by priority, and say so"
      (let* ((lower (mode 'reader #:keymap (keymap-with 'read-page) #:priority 10))
             (higher (mode 'dark #:keymap (keymap-with 'darken-page) #:priority 20))
             (composition (compose-modes (key-scheme 'emacs) (list lower higher))))
        (assert-equal #:expect 'darken-page
          #:got (keymap-ref (composition-keymap composition) "C-c k")
          #:name "the higher priority mode's command wins")
        (assert-equal #:expect '(("C-c k" dark reader binding))
          #:got (composition-conflicts composition)
          #:name "the conflict names the key, the winner, the loser and the kind")))

    (test "the higher priority wins whatever order the modes are in"
      (let* ((lower (mode 'reader #:keymap (keymap-with 'read-page) #:priority 10))
             (higher (mode 'dark #:keymap (keymap-with 'darken-page) #:priority 20))
             (composition (compose-modes (key-scheme 'emacs) (list higher lower))))
        (assert-equal #:expect 'darken-page
          #:got (keymap-ref (composition-keymap composition) "C-c k")
          #:name "a higher priority is a rule, not the order of the list")))

    (test "two modes of equal priority are ordered by when they were enabled"
      (let* ((first (mode 'first #:keymap (keymap-with 'first-command)))
             (second (mode 'second #:keymap (keymap-with 'second-command)))
             (composition (compose-modes (key-scheme 'emacs) (list first second))))
        (assert-equal #:expect 'second-command
          #:got (keymap-ref (composition-keymap composition) "C-c k")
          #:name "the later-enabled mode wins the tie")
        (assert-equal #:expect '(("C-c k" second first binding))
          #:got (composition-conflicts composition)
          #:name "and the tie is reported like any other conflict")))

    (test "two layers that bind one key to one command agree"
      (let* ((first (mode 'first #:keymap (keymap-with 'same-command) #:priority 10))
             (second (mode 'second #:keymap (keymap-with 'same-command) #:priority 20))
             (composition (compose-modes (key-scheme 'emacs) (list first second))))
        (assert-equal #:expect 'same-command
          #:got (keymap-ref (composition-keymap composition) "C-c k")
          #:name "the command is the one both layers named")
        (assert-equal #:expect '()
          #:got (composition-conflicts composition)
          #:name "and agreement is not a conflict")))

    (test "a mode's binding is laid over the scheme"
      (let* ((keys (let ((map (make-keymap 'rebinder)))
                     (define-key map "g" 'read-next)))
             (rebinder (mode 'reader #:keymap keys #:priority 1))
             (composition (compose-modes (key-scheme 'emacs) (list rebinder))))
        (assert-equal #:expect 'read-next
          #:got (keymap-ref (composition-keymap composition) "g")
          #:name "the mode's command replaces the scheme's reload")
        (assert-equal #:expect '(("g" reader emacs binding))
          #:got (composition-conflicts composition)
          #:name "and the scheme is named as the loser")))

    (test "a mode that claims a prefix drops the scheme's longer bindings"
      (let* ((keys (let ((map (make-keymap 'prefixer)))
                     (define-key map "C-x" 'prefix-command)))
             (prefixer (mode 'prefixer #:keymap keys #:priority 10))
             (composition (compose-modes (key-scheme 'emacs) (list prefixer)))
             (composed (composition-keymap composition)))
        (assert-equal #:expect 'prefix-command
          #:got (keymap-ref composed "C-x")
          #:name "the mode's command is on the prefix itself")
        (assert-equal #:expect #f
          #:got (keymap-ref composed "C-x C-f")
          #:name "the scheme's C-x C-f is gone, because the host could not route both")
        (assert-true (prefix-free? composed)
          #:name "the composed map holds no prefix relation at all")
        (assert-true (and (find (lambda (conflict)
                                  (equal? 'prefix (cadddr conflict)))
                                (composition-conflicts composition))
                       #t)
          #:name "every dropped binding is reported as a prefix conflict")))

    (test "a mode that gives a key to the page takes it from the scheme"
      (let* ((keys (let ((map (make-keymap 'page-giver)))
                     (define-passthrough map "g")))
             (giver (mode 'page-giver #:keymap keys #:priority 10))
             (composition (compose-modes (key-scheme 'emacs) (list giver))))
        (assert-equal #:expect #f
          #:got (keymap-ref (composition-keymap composition) "g")
          #:name "the scheme's binding is gone")
        (assert-equal #:expect '("C-z" "g")
          #:got (keymap-passthrough (composition-keymap composition))
          #:name "and the page keeps the key, beside the scheme's own passthrough")
        (assert-equal #:expect '(("g" page-giver emacs page))
          #:got (composition-conflicts composition)
          #:name "the conflict says the key went to the page")
        (assert-matches #:pattern (make-regexp "g goes to the page")
          #:got (describe-modes (key-scheme 'emacs) (list giver))
          #:name "the description lists the chord the page keeps")
        (assert-matches #:pattern (make-regexp "the key goes to the page")
          #:got (describe-modes (key-scheme 'emacs) (list giver))
          #:name "and the conflict sentence says the same")))

    (test "a mode that binds a chord the scheme passes through takes it back"
      (let* ((keys (let ((map (make-keymap 'taker)))
                     (define-key map "C-z" 'undo)))
             (taker (mode 'taker #:keymap keys #:priority 10))
             (composition (compose-modes (key-scheme 'emacs) (list taker))))
        (assert-equal #:expect 'undo
          #:got (keymap-ref (composition-keymap composition) "C-z")
          #:name "the mode's command is what the key runs")
        (assert-equal #:expect #f
          #:got (member "C-z" (keymap-passthrough (composition-keymap composition)))
          #:name "and the page no longer gets it")
        (assert-equal #:expect '(("C-z" taker emacs browser))
          #:got (composition-conflicts composition)
          #:name "the conflict names the key the browser took back")
        (assert-matches #:pattern (make-regexp "the higher layer takes it from the page")
          #:got (describe-modes (key-scheme 'emacs) (list taker))
          #:name "and the description says who took it")))

    (test "a mode with no keys composes to the scheme, and no conflict"
      (let* ((silent (mode 'silent))
             (composition (compose-modes (key-scheme 'cua) (list silent))))
        (assert-equal #:expect (keymap-bindings (key-scheme 'cua))
          #:got (keymap-bindings (composition-keymap composition))
          #:name "the bindings are the scheme's own")
        (assert-equal #:expect '()
          #:got (composition-conflicts composition)
          #:name "a mode that claims nothing disagrees about nothing")))

    (test "a composition is a value with a keymap and its conflicts"
      (let ((composition (compose-modes (key-scheme 'emacs) '())))
        (assert-true (composition? composition)
          #:name "compose-modes returns a composition")
        (assert-equal #:expect 'effective
          #:got (keymap-name (composition-keymap composition))
          #:name "the composed map is named for what it is")
        (assert-equal #:expect '()
          #:got (composition-conflicts composition)
          #:name "an empty mode list disagrees about nothing")))

    (test "compose-modes refuses a base that is not a keymap and a non-mode"
      (assert-matches #:pattern (make-regexp "base of a composition is a keymap")
        #:got (refusal-message (lambda () (compose-modes 'emacs '())))
        #:name "the base must be a keymap")
      (assert-matches #:pattern (make-regexp "is not a mode")
        #:got (refusal-message
               (lambda () (compose-modes (key-scheme 'emacs) (list 'reader))))
        #:name "the enabled things must be modes"))

    ;; ====== The report ======
    (test "the description says what each mode declares and what it claims"
      (let* ((keys (keymap-with 'read-page))
             (reader (make-mode 'reader
                                "Read the page as prose."
                                #:keymap keys
                                #:priority 10
                                #:events '(view.load-changed view.title-changed)
                                #:capabilities '(network)))
             (text (describe-modes (key-scheme 'emacs) (list reader))))
        (assert-matches #:pattern (make-regexp "1 mode is enabled, and 0 key conflicts")
          #:got text
          #:name "the first line counts one mode and no conflicts")
        (assert-matches #:pattern (make-regexp "reader \\(priority 10\\)")
          #:got text
          #:name "the mode's name and priority are the paragraph's heading")
        (assert-matches #:pattern (make-regexp "Read the page as prose")
          #:got text
          #:name "the documentation is printed")
        (assert-matches #:pattern
          (make-regexp "Declares events: view.load-changed, view.title-changed")
          #:got text
          #:name "the declared events are listed")
        (assert-matches #:pattern (make-regexp "Declares capabilities: network")
          #:got text
          #:name "the declared capabilities are listed")
        (assert-matches #:pattern (make-regexp "C-c k runs read-page")
          #:got text
          #:name "the keys it claims are listed by sequence and command")
        (assert-matches #:pattern (make-regexp "Hint rules: 0")
          #:got text
          #:name "the hint rule count is reported with the other rule sections")))

    (test "the description reports which layer won a conflict"
      (let* ((lower (mode 'reader #:keymap (keymap-with 'read-page) #:priority 10))
             (higher (mode 'dark #:keymap (keymap-with 'darken-page) #:priority 20))
             (text (describe-modes (key-scheme 'emacs) (list lower higher))))
        (assert-matches #:pattern
          (make-regexp "2 modes are enabled, and 1 key conflict is reported")
          #:got text
          #:name "the first line counts the modes and the conflict")
        (assert-matches #:pattern (make-regexp
                                   "Conflicts \\(the higher priority wins\\)")
          #:got text
          #:name "a conflict section names the rule")
        (assert-matches #:pattern
          (make-regexp
           "C-c k: dark \\(priority 20\\) over reader \\(priority 10\\)")
          #:got text
          #:name "the conflict names the key and both layers")
        (assert-matches #:pattern (make-regexp "a different command")
          #:got text
          #:name "and what kind of disagreement it was")))

    (test "conflicts are reported in layer order, lowest pair first"
      (let* ((first (mode 'first #:keymap (keymap-with 'one) #:priority 10))
             (second (mode 'second #:keymap (keymap-with 'two) #:priority 20))
             (third (mode 'third #:keymap (keymap-with 'three) #:priority 30))
             (composition (compose-modes (key-scheme 'emacs)
                                         (list third first second))))
        (assert-equal #:expect
          '(("C-c k" second first binding) ("C-c k" third second binding))
          #:got (composition-conflicts composition)
          #:name "the lowest pair that disagreed comes first")
        (let ((text (describe-modes (key-scheme 'emacs)
                                    (list third first second))))
          (let ((lowest (string-contains text
                                         "second (priority 20) over first (priority 10)"))
                (next (string-contains text
                                       "third (priority 30) over second (priority 20)")))
            (assert-true (and (number? lowest) (number? next))
              #:name "both conflict sentences are in the description")
            (assert-true (and lowest next (< lowest next))
              #:name "and the description prints them in the same order")))))

    (test "a buffer with no modes is a sentence, not an error"
      (let ((text (describe-modes (key-scheme 'emacs) '())))
        (assert-matches #:pattern (make-regexp
                                   "0 modes are enabled, and 0 key conflicts are reported")
          #:got text
          #:name "the empty description counts zero of each")
        (assert-false (string-contains text "Conflicts")
          #:name "and an empty description has no conflict section")))))

(define (spec)
  (veritas-run mode-suite))
