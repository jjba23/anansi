;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The keymaps and the compiled snapshot (README.md, the key routing and compiled policy; task
;; M1-03).
;;
;; A keymap is data: an alist from a canonical key sequence to the name of a
;; command, plus the chords that belong to the page.  Nothing here runs a command
;; and nothing here reads input.  The core owns the *grammar* -- which chord means
;; what, in which mode -- and the host executes it from a compiled snapshot, so a
;; keystroke never makes the core evaluate Scheme (invariant 2, "no Lisp in the
;; frame loop").
;;
;; *Why the snapshot is the deliverable and not a procedure.*  The key routing's
;; routing table has six rows and every one of them is a decision about a single
;; chord: is it the chrome's, is it the core's, or does it belong to the page?
;; Making that decision in Scheme would put a call at 60 keystrokes a second onto
;; the path this whole architecture exists to keep clear.  So the core publishes
;; the table once -- `keymap-snapshot' -- and `anansi-input' (the host crate)
;; answers the six rows from it.  The two halves are proved separately and agree
;; because the snapshot's *shape* is the contract: `bindings', `prefixes',
;; `passthrough', `mode`, `leader'.
;;
;; *What a canonical sequence is.*  `"C-x C-f"`: one or more chords separated by a
;; space, each chord one or more modifiers in the order C, M, S followed by a key.
;; A single character is its own name and its case is the toolkit's (a terminal
;; reports shift-f as `F`, and second-guessing that would be a modifier table
;; the platform crate already owns); a named key is upper case -- `RET`, `TAB`,
;; `ESC`, `SPC`, `DEL`, `BS`, `UP`, `DOWN`, `LEFT`, `RIGHT`, `HOME`, `END`,
;; `PGUP`, `PGDN`, `INS` or `F1`..`F24` -- and is accepted case-insensitively.
;; Canonicalising is not a nicety: the snapshot is a hash of strings on the host
;; side, so `"M-C-x"` and `"C-M-x"` being the same key has to be decided here,
;; once, or the same chord would be bound and unbound at the same time.
;;
;; *A prefix may not also be a command.*  If `C-x` is a binding and `C-x C-f` is
;; another, the host has to wait after `C-x` to see which one the user meant, and
;; its `prefixes' list stops being a decision.  So `define-key' refuses a sequence
;; that is a strict prefix of a binding already in the map, or that has one --
;; which makes "press a prefix" and "run a command" two different states, exactly
;; as the key routing's table describes them.
;;
;; *The three schemes, and which one is the default.*  `emacs`, `cua` and `vi`
;; are ordinary keymaps built by `define-key', not special cases: a scheme is
;; what a user's `key-scheme` setting picks (the session reads =ANANSI_KEYS=
;; until a settings file owns it, M3-04), and a mode adds to it with the same
;; `define-key` a user would (the object model: "modes compose in priority order").
;; `emacs` is the default because it is this tree's own grammar -- the chords
;; `C-x C-f`, `C-x C-c` and `M-x` are what the manual's tables are written in --
;; and because a scheme is a promise: a person who never opens a settings file
;; should get the keys the documentation describes.  `cua` is the same commands
;; spelled the way a common-user-access application spells them, and `vi` is a
;; *modal* grammar whose `i' enters insert mode and whose `ESC' leaves it.  `vi`
;; is supported, selectable and compiled, but it is not the default: `emacs` is
;; what the manual's tables describe.  The bindings are the commands the core has
;; -- `open-url`, `reload`, `stop`, `restart`, `back`, `forward`, `visit-tree`,
;; `zoom`, the page-scroll and page-search commands, `quit`, the two splits,
;; `other-window` and the four directional windmove commands -- because a keymap
;; that bound a command nobody had defined would be a snapshot the host could
;; route to a name the core would refuse.
;;
;; Nothing here does I/O, owns a socket or names an OS: the module is records,
;; strings and the procedures around them (invariant 12).

(define-module (anansi keys)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (anansi command)
  #:export (parse-key-sequence
            key-sequence->string
            make-keymap
            keymap?
            keymap-name
            define-key
            define-passthrough
            keymap-ref
            keymap-bindings
            keymap-prefixes
            keymap-passthrough
            key-schemes
            key-scheme
            describe-key
            keymap-snapshot))

;; Raise a `key-error' naming the refusing procedure and the sentence a human
;; reads.  Keys are their own layer -- a malformed chord is not a malformed
;; command -- so a caller that switches on `key-error' catches this module's
;; refusals and nothing else's.
(define (refuse procedure message . arguments)
  (apply scm-error 'key-error procedure message arguments (list #f)))

;; ====== Chords ======

;; The modifiers, in the order they are written.  `C' is control, `M' is meta (the
;; Alt key on a PC, the Option key on a Mac) and `S' is shift.  The order is the
;; canonical one for the reason the file's opening note gives: a hash key on the
;; host side has to be one string.
(define %modifiers
  '((#\C . 0) (#\M . 1) (#\S . 2)))

;; The named keys a chord may end with, lower case for the lookup and upper case
;; for the canonical spelling.  A browser needs the editing and navigation keys
;; and the function keys; anything else is a character.
(define %named-keys
  '(("ret" . "RET")
    ("return" . "RET")
    ("tab" . "TAB")
    ("esc" . "ESC")
    ("escape" . "ESC")
    ("spc" . "SPC")
    ("space" . "SPC")
    ("del" . "DEL")
    ("delete" . "DEL")
    ("bs" . "BS")
    ("backspace" . "BS")
    ("up" . "UP")
    ("down" . "DOWN")
    ("left" . "LEFT")
    ("right" . "RIGHT")
    ("home" . "HOME")
    ("end" . "END")
    ("pgup" . "PGUP")
    ("pgdn" . "PGDN")
    ("ins" . "INS")))

;; Whether NAME is a function key: `f' followed by a number from 1 to 24.
(define (function-key? name)
  (and (string-prefix? "f" name)
    (let ((number (substring name 1 (string-length name))))
      (and (> (string-length number) 0)
        (string-every char-numeric? number)
        (let ((value (string->number number)))
          (and value (>= value 1) (<= value 24)))))))

;; The canonical name of a chord's key part: a named key in upper case, a
;; function key in upper case, or the character as the toolkit spells it.
(define (canonical-key chord key)
  (let ((named (assoc-ref %named-keys (string-downcase key))))
    (cond
      [named named]
      [(function-key? (string-downcase key)) (string-upcase key)]
      [(= 1 (string-length key)) key]
      [else (refuse 'parse-key-sequence
                    (string-append
                     "~s is not a key: a chord is a modifier and one character, "
                     "or one of the named keys and function keys this module knows")
                    chord)])))

;; The modifiers a chord names, in canonical order, refusing one named twice.
(define (canonical-modifiers chord modifiers)
  (let loop ((rest modifiers) (seen '()))
    (if (null? rest)
      (apply string-append
             (map (lambda (entry)
                    (string-append (string (car entry)) "-"))
                  (sort seen
                        (lambda (left right) (< (cdr left) (cdr right))))))
      (begin
        (when (memv (car rest) seen)
          (refuse 'parse-key-sequence
                  "the chord ~s names the modifier ~a twice"
                  chord
                  (string (car (car rest)))))
        (loop (cdr rest) (cons (car rest) seen))))))

;; One chord, canonicalised: `"c-x"` and `"C-X"` are both `"C-x"`, and `"M-C-x"`
;; is `"C-M-x"`.  A chord is read by consuming `X-` prefixes, so a key that *is*
;; a dash (`C--`) survives: what is left after the modifiers is the key, whether
;; it is one character or a name.
(define (parse-chord chord)
  (unless (and (string? chord) (> (string-length chord) 0))
    (refuse 'parse-key-sequence "a chord is a non-empty string, not ~s" chord))
  (let loop ((index 0) (modifiers '()))
    (if (and (< (+ index 1) (string-length chord))
          (char=? (string-ref chord (+ index 1)) #\-)
          (assq (char-upcase (string-ref chord index)) %modifiers))
      (loop (+ index 2)
            (cons (assq (char-upcase (string-ref chord index)) %modifiers)
                  modifiers))
      (let ((key (substring chord index (string-length chord))))
        (when (string-null? key)
          (refuse 'parse-key-sequence
                  "the chord ~s has modifiers and no key"
                  chord))
        (string-append (canonical-modifiers chord modifiers)
                       (canonical-key chord key))))))

(define (parse-key-sequence sequence)
  "Return @var{sequence} as a list of canonical chords, refusing a bad one.

@var{sequence} is either the string a user writes -- @code{\"C-x C-f\"} -- or the
list of chords it parses to.  Each chord becomes the canonical spelling the key routing's
snapshot uses: modifiers in the order @code{C}, @code{M}, @code{S}, then the
key -- a character as the toolkit reports it, or a named key in upper case
(@code{RET}, @code{TAB}, @code{ESC}, @code{SPC}, @code{DEL}, @code{BS}, the arrow
and page keys, @code{F1} to @code{F24}).

The refusal names the chord and says what a chord is, because a malformed binding
is a bug in a mode's source and the sentence the author reads is the whole of what
they get.

@example
(parse-key-sequence \"C-x C-f\")
@result{} (\"C-x\" \"C-f\")
(parse-key-sequence \"M-C-x\")
@result{} (\"C-M-x\")
(parse-key-sequence \"C-x C-return\")
@result{} (\"C-x\" \"C-RET\")
@end example"
  (cond
    [(string? sequence)
     (let ((chords (string-tokenize sequence)))
       (when (null? chords)
         (refuse 'parse-key-sequence "~s names no key at all" sequence))
       (map parse-chord chords))]
    [(list? sequence)
     (when (null? sequence)
       (refuse 'parse-key-sequence "a key sequence is at least one chord"))
     (map (lambda (chord)
            (unless (string? chord)
              (refuse 'parse-key-sequence "a chord is a string, not ~s" chord))
            ;; A list entry is parsed on its own so that `("C-x x")` -- one
            ;; string holding two chords -- is refused instead of silently
            ;; becoming one impossible chord.
            (when (string-contains chord " ")
              (refuse 'parse-key-sequence
                      (string-append
                       "~s holds more than one chord: a sequence is a list of "
                       "chords, or one string")
                      chord))
            (parse-chord chord))
          sequence)]
    [else (refuse 'parse-key-sequence
                  "a key sequence is a string or a list of chords, not ~s"
                  sequence)]))

(define (key-sequence->string sequence)
  "Return @var{sequence} as the canonical string a snapshot and a report use.

Takes what @code{parse-key-sequence} takes or the list it answers, so a caller can
canonicalise an input once and print it many times.

@example
(key-sequence->string '(\"C-x\" \"C-f\"))
@result{} \"C-x C-f\"
@end example"
  (string-join (parse-key-sequence sequence) " "))

;; ====== Prefixes ======

;; Every strict prefix of SEQUENCE, as canonical strings: `\"C-x C-x C-f\"` has
;; `\"C-x\"` and `\"C-x C-x\"`.  The host's prefix state machine reads exactly
;; this list, so it is computed from the bindings and never maintained by hand.
(define (strict-prefixes chords)
  (let loop ((rest (drop-right chords 1)) (taken '()) (prefixes '()))
    (if (null? rest)
      (reverse prefixes)
      (let ((grown (append taken (list (car rest)))))
        (loop (cdr rest)
              grown
              (cons (string-join grown " ") prefixes))))))

;; ====== The keymap ======

;; One keymap: the name a report and a snapshot use, the bindings as an alist of
;; canonical sequence to command name, and the chords the page keeps whatever the
;; mode says.  The alist is kept sorted by sequence so that two keymaps built in
;; two orders produce one snapshot -- which is what makes a golden file worth
;; comparing.
(define-record-type <keymap>
  (%make-keymap name bindings passthrough)
  %keymap?
  (name %keymap-name)
  (bindings %keymap-bindings %set-keymap-bindings!)
  (passthrough %keymap-passthrough %set-keymap-passthrough!))

(define (make-keymap name)
  "Return an empty keymap called @var{name}.

@var{name} is a symbol a report prints -- @code{'emacs}, @code{'cua}, or the name
of the mode that owns the map -- and it is what @code{describe-key} says a key is
not bound in.  A keymap starts empty and is filled with @code{define-key} and
@code{define-passthrough}; the two schemes of this module are ordinary keymaps
built that way, because a scheme is not a special case, it is a keymap a user's
setting picks."
  (unless (symbol? name)
    (refuse 'make-keymap "a keymap's name is a symbol, not ~s" name))
  (%make-keymap name '() '()))

(define (keymap? value)
  "Return @code{#t} when @var{value} is a keymap.

A keymap is what @code{make-keymap} returns and what @code{key-scheme} answers;
nothing else in the core is one."
  (%keymap? value))

;; The keymap KEYMAP, or a refusal naming PROCEDURE: one sentence instead of a
;; record error three frames down.
(define (check-keymap procedure keymap)
  (unless (%keymap? keymap)
    (refuse procedure "the keymap given to ~a is ~s" procedure keymap))
  keymap)

(define (keymap-name keymap)
  "Return @var{keymap}'s name, as the symbol it was made with.

It is what a snapshot reports as the mode the bindings apply in and what
`describe-key' names when it says a key is unbound."
  (%keymap-name (check-keymap 'keymap-name keymap)))

;; Whether either sequence is a strict prefix of the other: the two sequences a
;; keymap may not hold at once, because the host would have to guess.
(define (prefix-of? left right)
  (let ((shorter (parse-key-sequence left))
        (longer (parse-key-sequence right)))
    (and (< (length shorter) (length longer))
      (equal? shorter (take longer (length shorter))))))

(define (define-key keymap sequence command)
  "Bind @var{sequence} in @var{keymap} to @var{command}, and return @var{keymap}.

@var{sequence} is a string (@code{\"C-x C-f\"}) or a list of chords, and
@var{command} is the symbol a command is called by -- a binding names a command,
it does not copy one, which is what lets `M-x' and a key report agree (the object model).
Binding a sequence twice replaces the earlier binding: last write wins, as
the configuration says a repeated setting does.

Two sequences may not stand in a prefix relation, in either direction: `C-x` and
`C-x C-f` in one map would leave the host guessing whether the user is waiting or
done, and the snapshot's `prefixes' list would stop being a decision.  The
refusal says which of the two is already there.

@example
(define-key (make-keymap 'my-keys) \"C-x C-f\" 'open-url)
@end example"
  (check-keymap 'define-key keymap)
  (unless (symbol? command)
    (refuse 'define-key "a binding names a command, and ~s is not a symbol" command))
  (let ((chords (parse-key-sequence sequence)))
    (let ((clash (find (lambda (entry)
                         (or (prefix-of? (car entry) chords)
                           (prefix-of? chords (car entry))))
                       (%keymap-bindings keymap))))
      (when clash
        (refuse 'define-key
                (string-append "~s cannot be bound in the ~a keymap: "
                               "~s is already there, and one of the two is a "
                               "prefix of the other")
                (string-join chords " ")
                (%keymap-name keymap)
                (car clash))))
    (let ((canonical (string-join chords " ")))
      (%set-keymap-bindings!
       keymap
       (sort (cons (cons canonical command)
                   (filter (lambda (entry) (not (equal? (car entry) canonical)))
                           (%keymap-bindings keymap)))
             (lambda (left right) (string<? (car left) (car right))))))
    keymap))

(define (define-passthrough keymap chord)
  "Give @var{chord} to the page in @var{keymap}, and return @var{keymap}.

A passthrough chord is one the browser never takes: the key routing's table sends it
to the engine in every mode, which is how a page keeps a shortcut the browser
would otherwise eat.  It is one chord and not a sequence, because a passthrough is
a key the page sees and a page sees keys, not grammars -- a multi-chord
passthrough would mean the browser reads the first chord to know to stop reading,
which is the opposite of passing it through.

A chord that is already bound is refused: a key cannot both be the browser's and
the page's, and the host's routing table would answer whichever arm it tested
first."
  (check-keymap 'define-passthrough keymap)
  (let ((canonical (key-sequence->string chord)))
    (when (string-contains canonical " ")
      (refuse 'define-passthrough
              "~s is a sequence, and a passthrough is one chord"
              canonical))
    (when (assoc canonical (%keymap-bindings keymap))
      (refuse 'define-passthrough
              "~s is bound in the ~a keymap, so it cannot also belong to the page"
              canonical
              (%keymap-name keymap)))
    (unless (member canonical (%keymap-passthrough keymap))
      (%set-keymap-passthrough!
       keymap
       (sort (cons canonical (%keymap-passthrough keymap)) string<?)))
    keymap))

(define (keymap-ref keymap sequence)
  "Return the command @var{sequence} runs in @var{keymap}, or @code{#f}.

@code{#f} means the sequence is not bound: it is a prefix, a passthrough or
nothing at all, and the caller asks @code{keymap-prefixes} and
@code{keymap-passthrough} to tell those apart.  A completion or a `C-h k' asks
about sequences all the time, so an empty answer is not an error."
  (check-keymap 'keymap-ref keymap)
  (let ((entry (assoc (key-sequence->string sequence) (%keymap-bindings keymap))))
    (and entry (cdr entry))))

(define (keymap-bindings keymap)
  "Return @var{keymap}'s bindings, as an alist of sequence to command name.

The list is sorted by sequence and is what the snapshot puts on the wire, so a
golden file compares one way for every build.  The pairs are fresh, so a caller
may sort or filter them without changing the keymap."
  (check-keymap 'keymap-bindings keymap)
  (map (lambda (entry) (cons (car entry) (cdr entry)))
       (%keymap-bindings keymap)))

(define (keymap-prefixes keymap)
  "Return the sequences @var{keymap} holds as prefixes, sorted.

A prefix is a strict prefix of a binding: it is not a command and not a page key,
it is the state the host waits in for the next chord (the key routing).  It is
computed from the bindings rather than stored, so it cannot disagree with them."
  (check-keymap 'keymap-prefixes keymap)
  (sort (delete-duplicates
         (append-map (lambda (entry)
                       (strict-prefixes (parse-key-sequence (car entry))))
                     (%keymap-bindings keymap)))
        string<?))

(define (keymap-passthrough keymap)
  "Return the chords @var{keymap} gives to the page, sorted.

They are single chords and none of them is bound, which is what makes the
snapshot's `passthrough' list something the host can test before its own lookup."
  (check-keymap 'keymap-passthrough keymap)
  (list-copy (%keymap-passthrough keymap)))

;; ====== The two schemes ======

(define (emacs-scheme)
  "Return the emacs key scheme, as a fresh keymap.

`M-x' opens the command palette over the registry, and `C-x' is the prefix: `C-x
C-f' opens a URL or search and `C-x C-c' quits, which the live window routes to
the core like every other compiled chord (ADR-048).  M1-01 adds the three chords
a split browser needs, spelled as Emacs spells them so the muscle memory
transfers: `C-x 2' splits the focused pane
below, `C-x 3' splits it to the right, and `C-x o' moves focus to the next pane.
Shift-Left, Shift-Right, Shift-Up and Shift-Down move focus to the nearest pane in
that direction, Emacs's windmove, and they do not wrap.  `C-x b' switches buffer
and `C-x C-s' saves the page, the two Emacs chords a person reaches for without
thinking; `M-s' is Emacs' search prefix, with `M-s l'
opening `consult-open' and `M-s r' opening `consult-search'.  `C-x 8' is Emacs'
character prefix: `C-x 8 RET' opens the character picker (`insert-char') and
`C-x 8 e' the emoji picker (`insert-emoji').
`g' reloads the page, one of the navigation commands M1-04 adds, and
`F5' is the same command: the window has one live keymap until a settings file
picks a scheme (the configuration), so binding both advertised reload keys keeps the
CUA reflex working with the emacs default.  `R' restarts a page whose renderer
crashed (M1-07); it is deliberately not `r', which a page or a later mode may
want, and it refuses by name a buffer that has not crashed.  M1-08 adds the visit
tree's keys: `H' goes back to the visit before this page, `L' goes forward to the
newest visit from it, and `C-x h' renders the tree in the chrome -- the two
walkers without a prefix, and the tree under `C-x' beside the layout's splits,
so a browser's history sits next to its windows.  M1-09 adds the tab tree under
`C-x t', spelled as Emacs' `tab-bar' spells it: `C-x t 2' opens a tab, `C-x t 0'
closes one, `C-x t o' and `C-x t O' walk the strip, `C-x t m' moves the active
tab and `C-x t p' pins it.  `C-g' stops the load in progress in normal mode, and
is the Emacs `keyboard-quit' reflex everywhere else: it aborts an open prompt,
cancels a pending prefix without running it, and leaves insert or passthrough
mode through the same `escape' command the leader runs.  The leader is `ESC', so
the browser's stop key is not the key an insert mode uses to leave the page.
`C-x C-+' zooms the page,
spelled as Emacs spells text scale; it is compiled, but a chord carries no factor,
so it refuses by name -- `M-x zoom 1.5' is the way to give it one.
`C-z' is passed through to the page, so a site that binds it keeps it --
the key routing's `passthrough' row.  M2-04 adds the page search with the chords
Emacs itself uses for an incremental search and for its match toggles: `C-s'
starts or continues a search forward, `C-r' opens the find prompt in reverse,
`M-n' moves to the next match, and `M-c' and `M-r' flip the two match options.
Inside the find prompt, `C-r' and `C-s' walk backward and forward while the
prompt stays open.  All are modifier chords, so no page letter is taken, and
none of them stands in a prefix relation with a binding already here.  ADR-094
adds the page-reading commands under `C-c', Emacs's prefix for a user's own
commands: `C-c h' labels the page's links, buttons and fields (`hint'), `C-c n'
opens a labelled link in a new tab (`hint-new-tab') and `C-c j' offers the page's
headings (`jump-heading'); `C-h b' is `describe-bindings' beside `C-h k', and
`C-x t u' is `tab-reopen', the undo of `C-x t 0'.  M3-03
adds `C-h k', Emacs's key
description, which reads a sequence in a prompt and names the command it runs.
Scrolling is bound the way Emacs binds it and the way a CUA browser does:
`C-v' and `M-v' scroll the focused page down and up by most of a pane, and
`PGDN' and `PGUP' are the same commands in every scheme.  `HOME' and `END'
jump to the top and the end of the page in every scheme, `M-<' and `M->' are the
Emacs spellings of those jumps, and they run `scroll-to-top' and
`scroll-to-end'.  The move is sent as a `view.command` `scroll` and the host
eases it over frames, so a wheel notch or a page key moves smoothly instead of
jumping; the jumps to the ends evaluate one page script and reach the ends
whatever the document's height.

The map is fresh on every call: schemes are templates a user's setting picks, and
a mode that bound a key into the shared map would change every later session."
  (let ((keymap (make-keymap 'emacs)))
    (define-key keymap "M-x" 'execute-extended-command)
    (define-key keymap "C-x C-f" 'open)
    (define-key keymap "C-x C-c" 'quit)
    (define-key keymap "C-x 2" 'split-window-below)
    (define-key keymap "C-x 3" 'split-window-right)
    (define-key keymap "C-x o" 'other-window)
    ;; Windmove: Shift plus an arrow moves focus to the nearest pane in that
    ;; direction, as `windmove-default-keybindings' does in Emacs.  The emacs
    ;; scheme keeps the arrows for this, so CUA and vi pages keep their text
    ;; selection gestures.
    (define-key keymap "S-LEFT" 'windmove-left)
    (define-key keymap "S-RIGHT" 'windmove-right)
    (define-key keymap "S-UP" 'windmove-up)
    (define-key keymap "S-DOWN" 'windmove-down)
    (define-key keymap "C-x b" 'switch-buffer)
    ;; The independent-buffer prefix: `C-x 4 f' opens a URL in a new buffer in the
    ;; focused pane, `C-x 4 b' points the pane at a buffer the session has, and
    ;; `C-x 4 n' gives it a fresh buffer.  A pane sharing its buffer with another
    ;; also forks on its own when a navigation takes it somewhere else.
    (define-key keymap "C-x 4 f" 'open-url-new-buffer)
    (define-key keymap "C-x 4 b" 'switch-buffer-here)
    (define-key keymap "C-x 4 n" 'new-buffer)
    (define-key keymap "C-x C-s" 'save-page)
    (define-key keymap "g" 'reload)
    (define-key keymap "F5" 'reload)
    (define-key keymap "R" 'restart)
    (define-key keymap "H" 'back)
    (define-key keymap "L" 'forward)
    (define-key keymap "C-x h" 'visit-tree)
    (define-key keymap "C-h k" 'describe-key)
    (define-key keymap "C-x t 2" 'tab-new)
    (define-key keymap "C-x t 0" 'tab-close)
    (define-key keymap "C-x t o" 'tab-next)
    (define-key keymap "C-x t O" 'tab-previous)
    (define-key keymap "C-x t m" 'tab-move)
    (define-key keymap "C-x t M" 'tab-reparent)
    (define-key keymap "C-x t RET" 'tab-switch)
    (define-key keymap "C-x t g" 'tab-group)
    (define-key keymap "C-x t r" 'tab-rename)
    (define-key keymap "C-x t R" 'tab-group-rename)
    (define-key keymap "C-x t TAB" 'tab-toggle-collapse)
    (define-key keymap "C-x t p" 'tab-pin)
    (define-key keymap "C-x t U" 'tab-unload)
    ;; Closing is undoable under the tab prefix, as Emacs's `tab-bar' and every
    ;; browser's "reopen closed tab" spell it (M2-08's reopen stack, ADR-094).
    (define-key keymap "C-x t u" 'tab-reopen)
    ;; The page's own elements (ADR-094): `C-c' is Emacs's prefix for a user's
    ;; commands, so the browser puts the three page-reading commands there --
    ;; `C-c h' labels the links and fields, `C-c n' opens a labelled link in a new
    ;; tab, and `C-c j' lists the page's headings -- and `C-h b' is Emacs's
    ;; `describe-bindings' beside `C-h k', the other half of the cheat sheet.
    (define-key keymap "C-c h" 'hint)
    (define-key keymap "C-c n" 'hint-new-tab)
    (define-key keymap "C-c j" 'jump-heading)
    (define-key keymap "C-h b" 'describe-bindings)
    (define-key keymap "C-g" 'stop)
    (define-key keymap "C-x C-+" 'zoom)
    (define-key keymap "C-v" 'scroll-page-down)
    (define-key keymap "M-v" 'scroll-page-up)
    (define-key keymap "PGDN" 'scroll-page-down)
    (define-key keymap "PGUP" 'scroll-page-up)
    (define-key keymap "HOME" 'scroll-to-top)
    (define-key keymap "END" 'scroll-to-end)
    (define-key keymap "M-<" 'scroll-to-top)
    (define-key keymap "M->" 'scroll-to-end)
    (define-key keymap "C-s" 'find-in-page)
    (define-key keymap "C-r" 'find-in-page-backward)
    (define-key keymap "M-n" 'find-next)
    (define-key keymap "M-c" 'find-toggle-case)
    (define-key keymap "M-r" 'find-toggle-regex)
    ;; The search prefix: `M-s l' opens a place through consult and `M-s r'
    ;; searches the places, commands and the web as you type.
    (define-key keymap "M-s l" 'consult-open)
    (define-key keymap "M-s r" 'consult-search)
    ;; The character prefix: `C-x 8 RET' inserts a character by name or code
    ;; point, as `insert-char' does, and `C-x 8 e' opens the emoji picker.
    (define-key keymap "C-x 8 RET" 'insert-char)
    (define-key keymap "C-x 8 e" 'insert-emoji)
    ;; M3-07: evaluate a form, as Emacs's `C-x C-e' does.  It stands beside the
    ;; prompt keys and takes no letter from a page.
    (define-key keymap "C-x C-e" 'eval-expression)
    (define-passthrough keymap "C-z")
    keymap))

(define (cua-scheme)
  "Return the CUA key scheme, as a fresh keymap.

The chords a user of a common-user-access application already knows: `M-x' opens
the command palette, `C-o' opens, `F5' reloads, `R' restarts a crashed page,
`C-g' stops the load, `C-q' quits, and `C-z' goes to the page as it does in the
emacs scheme.  `C-+' zooms, the
same gesture the emacs scheme spells with its prefix, because a CUA user expects
the zoom shortcut without a prefix; `M-LEFT' and `M-RIGHT' go back and forward in
the visit tree, the chords a browser on this side of the fence already taught.
The one prefix is `C-h`, for `C-h k`; every other chord is whole, so a CUA user
never waits for a second chord except to ask what a key does.  `C-t` opens a
fresh new-tab page, the chord every browser on this side of the fence taught.

The page search is bound the way a browser on this side of the fence binds a find
bar (M2-04): `C-f' opens the prompt, `F3' moves to the next match and `S-F3' to
the previous one, the way the function keys are spelled on a keyboard that has
them; `M-c' and `M-r' flip the two match options, the chords the emacs scheme uses
as well, because an option is a property of the search and not of the scheme.
None of the five is a letter, so no page letter is taken, and `S-F3' is not a
prefix of `F3': a chord either is a sequence of its own or it is not.  `PGDN'
and `PGUP' scroll the page down and up by most of a pane, the CUA and vi
spelling of the emacs scheme's `C-v' and `M-v'; `HOME' and `END' jump to the
top and the end, and `C-HOME' and `C-END' are the same commands as the CUA
applications that spell a document jump with Control.  ADR-094 adds `M-l' for
`hint' -- the chord a browser taught for a link's address -- and `C-h b' for
`describe-bindings' under the `C-h' prefix the scheme already has."
  (let ((keymap (make-keymap 'cua)))
    (define-key keymap "M-x" 'execute-extended-command)
    (define-key keymap "C-o" 'open)
    (define-key keymap "F5" 'reload)
    (define-key keymap "R" 'restart)
    (define-key keymap "M-LEFT" 'back)
    (define-key keymap "M-RIGHT" 'forward)
    (define-key keymap "C-g" 'stop)
    (define-key keymap "C-+" 'zoom)
    (define-key keymap "PGDN" 'scroll-page-down)
    (define-key keymap "PGUP" 'scroll-page-up)
    (define-key keymap "HOME" 'scroll-to-top)
    (define-key keymap "END" 'scroll-to-end)
    (define-key keymap "C-HOME" 'scroll-to-top)
    (define-key keymap "C-END" 'scroll-to-end)
    (define-key keymap "C-f" 'find-in-page)
    (define-key keymap "F3" 'find-next)
    (define-key keymap "S-F3" 'find-previous)
    (define-key keymap "M-c" 'find-toggle-case)
    (define-key keymap "M-r" 'find-toggle-regex)
    (define-key keymap "C-t" 'new-tab)
    (define-key keymap "C-q" 'quit)
    (define-key keymap "C-h k" 'describe-key)
    ;; The CUA spelling of the two chords a pointer user reaches for: `M-l`
    ;; labels the page's links and fields (`hint'), and `C-h b' lists the grammar
    ;; under the `C-h' prefix the scheme already has.
    (define-key keymap "M-l" 'hint)
    (define-key keymap "C-h b" 'describe-bindings)
    (define-passthrough keymap "C-z")
    keymap))

(define (vi-scheme)
  "Return the vi key scheme, as a fresh keymap.

Vim's grammar is *modal*: a letter is a command in normal mode and text in insert
mode, and the two are different keymaps with a mode between them.  This is the
normal-mode map, compiled like every other scheme -- the whole map travels to the
host in one snapshot and no key asks the core which mode it is in (invariant 2)
-- and its bindings are the browser commands that exist: `h' and `l' walk the
visit tree, `j' and `k' move between tabs, `r' reloads and `R' restarts, `C-g'
stops a load, `/', `n' and `N' are the page search, `:' is the command palette,
`C-w' is the window prefix (`C-w s' splits below, `C-w v' splits to the right,
`C-w o' moves focus), `PGDN' and `PGUP' scroll the page, `HOME' / `END' and
`gg' / `G' jump to the top and the end, `i' enters insert mode,
`C-h k' describes a key, and `Z Z' quits.

The letters are the point, and so is what they cost: in this scheme `h', `j',
`k', `l', `n', `N', `r', `R', `i' and `:' belong to the browser in normal mode,
so a page receives them only after `i' enters insert mode.  `ESC' leaves insert
mode for normal mode; the host sends it to the core even from a typing page, which
is why the key routing calls it the leader.  A key that is not bound here still goes
to the page (the key routing's unbound row), so a page is not unreachable, only
narrowed.

The find options keep the `M-c' and `M-r' chords every scheme uses: an option is
a property of the search and not of the scheme, and vim has no chord for it that
would not become a prefix of something else.  `M-x' stays bound too, because a
command palette is how a person finds out what the letters do.

ADR-094 adds the two hint letters a Vim-derived browser already teaches: `f'
labels the page's links, buttons and fields (`hint') and `F' opens a labelled
link in a new tab (`hint-new-tab'), and `C-h b` is `describe-bindings'.

The map is fresh on every call, as the other two schemes' maps are."
  (let ((keymap (make-keymap 'vi)))
    (define-key keymap "h" 'back)
    (define-key keymap "l" 'forward)
    (define-key keymap "j" 'tab-next)
    (define-key keymap "k" 'tab-previous)
    (define-key keymap "r" 'reload)
    (define-key keymap "R" 'restart)
    (define-key keymap "C-g" 'stop)
    (define-key keymap "/" 'find-in-page)
    (define-key keymap "n" 'find-next)
    (define-key keymap "N" 'find-previous)
    (define-key keymap "M-c" 'find-toggle-case)
    (define-key keymap "M-r" 'find-toggle-regex)
    (define-key keymap ":" 'execute-extended-command)
    (define-key keymap "M-x" 'execute-extended-command)
    (define-key keymap "C-w s" 'split-window-below)
    (define-key keymap "C-w v" 'split-window-right)
    (define-key keymap "C-w o" 'other-window)
    (define-key keymap "PGDN" 'scroll-page-down)
    (define-key keymap "PGUP" 'scroll-page-up)
    (define-key keymap "HOME" 'scroll-to-top)
    (define-key keymap "END" 'scroll-to-end)
    ;; Vim's document jumps: `gg' to the top and `G' to the end, beside the
    ;; page keys every scheme keeps and the Home/End a keyboard already carries.
    (define-key keymap "g g" 'scroll-to-top)
    (define-key keymap "G" 'scroll-to-end)
    (define-key keymap "i" 'insert-mode)
    (define-key keymap "C-h k" 'describe-key)
    (define-key keymap "C-h b" 'describe-bindings)
    ;; Hints the way a Vim-derived browser spells them: `f' labels the page's
    ;; links and follows one, `F' opens the labelled link in a new tab.  Neither
    ;; letter was taken, and both are commands of the normal-mode grammar.
    (define-key keymap "f" 'hint)
    (define-key keymap "F" 'hint-new-tab)
    (define-key keymap "Z Z" 'quit)
    keymap))

(define (key-schemes)
  "Return the names of the key schemes a session can be started with.

They are @code{emacs} (the default), @code{cua} and @code{vi}; `key-scheme'
turns any of the three names into the keymap, and the session's scheme is chosen
by the @code{ANANSI_KEYS} setting until a settings file owns it (the configuration,
M3-04).

The order is the order a report prints them and the order a refusal lists them,
and @code{emacs} is first because it is the default: a scheme list that did not
say which one a session starts on would leave a reader to guess."
  '(emacs cua vi))

(define (key-scheme name)
  "Return the key scheme called @var{name}, as a fresh keymap.

@var{name} is one of @code{key-schemes}.  The map is a new value every time, so a
mode or a user that binds a key into it cannot reach the next session's copy."
  (case name
    [(emacs) (emacs-scheme)]
    [(cua) (cua-scheme)]
    [(vi) (vi-scheme)]
    [else (refuse 'key-scheme
                  "~s is not a key scheme; the schemes are ~s"
                  name
                  (key-schemes))]))

;; ====== What a key does ======

;; The bindings under a prefix, as `(sequence . command)` pairs, sorted.
(define (bindings-under keymap prefix)
  (let ((under (string-append (key-sequence->string prefix) " ")))
    (filter (lambda (entry) (string-prefix? under (car entry)))
            (keymap-bindings keymap))))

(define (describe-key registry keymap sequence)
  "Return what @var{sequence} does in @var{keymap}, as a string a user reads.

This is `C-h k`: give it the key you pressed and it says what will happen.  The
answer is one of four things, and all four name the keymap so that a reader knows
*which* grammar answered:

- a command -- the sequence, the command's name, and then the whole of
  @code{describe-command}: what it takes, what it does and what it asks for.  A
  binding that names a command the registry does not hold is reported as
  such, because that is a bug in a keymap and not something to paper over;
- a prefix -- the bindings under it, so the user can see the rest of the grammar;
- a passthrough -- that the page gets the key;
- nothing -- that the key is unbound, and that an unbound key goes to the page
  (the key routing's `engine, normal, unbound` row).

@example
(describe-key registry (key-scheme 'emacs) \"C-x C-f\")
@result{} \"C-x C-f runs open.\\n\\nopen ()\\n\\n...\"
@end example"
  (check-keymap 'describe-key keymap)
  (let* ((canonical (key-sequence->string sequence))
         (name (keymap-name keymap))
         (command (keymap-ref keymap canonical)))
    (cond
      [command
        (let ((described (command-registry-ref registry command)))
          (string-append
           (format #f "~a runs ~a.~%~%" canonical command)
           (if described
             (describe-command registry command)
             (format #f
                     "Nothing defines ~a: the ~a keymap binds it, and no registry holds it.~%"
                     command
                     name))))]
      [(member canonical (keymap-prefixes keymap))
       (let ((under (bindings-under keymap canonical)))
         (string-append
          (format #f "~a is a prefix in the ~a keymap.~%" canonical name)
          (string-join (map (lambda (entry)
                              (format #f "  ~a runs ~a"
                                      (car entry)
                                      (cdr entry)))
                            under)
                       "\n")
          "\n"))]
      [(member canonical (keymap-passthrough keymap))
       (format #f "~a goes to the page in the ~a keymap.~%"
               canonical
               name)]
      [else
        (format #f
                "~a is not bound in the ~a keymap, so it goes to the page.~%"
                canonical
                name)])))

;; ====== The compiled snapshot ======

;; The chord that always reaches the core, whatever the mode says.  The key routing's
;; table sends every key to the engine in the `insert` and `passthrough` modes
;; *except the leader*; without one there would be no way back to the browser's
;; grammar from a page, and `ESC` is the key every user of an insert mode already
;; reaches for.
(define %leader
  "ESC")

(define* (keymap-snapshot keymap #:key (mode 'normal) (leader %leader)
                          (which-key #t) (which-key-delay 600)
                          (which-key-max-chars 72) (which-key-max-rows 12)
                          (which-key-max-lines 14))
  "Return @var{keymap} as the compiled snapshot the host executes.

The result is an alist with the six fields the key routing gives a snapshot, in a
fixed order so that it serialises the same way twice:

- @code{mode}: the mode the bindings apply in, as a string -- `normal' unless the
  caller names the mode the map belongs to (an engine mode is `insert`, `normal`
  or `passthrough`).  An `insert` or `passthrough` snapshot has no bindings, no
  prefixes and no passthrough list: the key routing gives those modes every chord but
  the leader to the page, so a host that routed a browser binding there would take
  a letter a person is typing;
- @code{bindings}: an alist of canonical sequence to command name;
- @code{prefixes}: the sequences that are half-typed grammar, sorted;
- @code{passthrough}: the chords the page keeps, sorted;
- @code{leader}: the one chord the core receives in every mode;
- @code{which-key}: whether the host shows the keys under a half-typed prefix,
  how many milliseconds it waits before it shows them, and the three drawing
  caps the window keeps (characters per row, rows, lines; ADR-098).  This is
  the config's presentation row travelling with the grammar it presents; the
  host still owns the prefix state, because it is the host that holds a key
  between two keystrokes.

The two lists are *vectors* and not lists, because this is the value that goes on
the wire: an alist is a JSON object to `(json)'s encoder and a vector is a JSON
array, so the shape here is the shape `--dump-policy' prints and the host decodes,
with no second conversion to disagree about.

Command names travel as strings because the host stores them in a JSON object and
sends them back in a command event; the schema's command vocabulary is the
registry's, and a name the core does not know is a bug the core reports when the
event arrives (`session-dispatch` refuses it by name).

@example
(keymap-snapshot (key-scheme 'emacs))
@result{} ((\"mode\" . \"normal\")
    (\"bindings\" (\"C-x C-c\" . \"quit\") (\"C-x C-f\" . \"open\"))
    (\"prefixes\" . #(\"C-x\"))
    (\"passthrough\" . #(\"C-z\"))
    (\"leader\" . \"ESC\"))
@end example"
  (check-keymap 'keymap-snapshot keymap)
  (unless (memq mode '(insert normal passthrough))
    (refuse 'keymap-snapshot
            "~s is not an engine mode; the modes are (insert normal passthrough)"
            mode))
  (unless (boolean? which-key)
    (refuse 'keymap-snapshot "which-key is #t or #f, not ~s" which-key))
  (unless (and (integer? which-key-delay)
            (>= which-key-delay 0)
            (<= which-key-delay 5000))
    (refuse 'keymap-snapshot
            "which-key-delay is a whole number of milliseconds from 0 through 5000, not ~s"
            which-key-delay))
  (for-each
   (lambda (entry)
     (unless (and (integer? (cadr entry))
               (>= (cadr entry) (caddr entry))
               (<= (cadr entry) (cadddr entry)))
       (refuse 'keymap-snapshot
               "~a is a whole number from ~a through ~a, not ~s"
               (car entry) (caddr entry) (cadddr entry) (cadr entry))))
   (list (list "which-key-max-chars" which-key-max-chars 8 200)
         (list "which-key-max-rows" which-key-max-rows 1 64)
         (list "which-key-max-lines" which-key-max-lines 1 64)))
  (let ((typing? (memq mode '(insert passthrough))))
    (list (cons "mode" (symbol->string mode))
          (cons "bindings"
                (if typing?
                  '()
                  (map (lambda (entry)
                         (cons (car entry) (symbol->string (cdr entry))))
                       (keymap-bindings keymap))))
          (cons "prefixes" (list->vector (if typing? '() (keymap-prefixes keymap))))
          (cons "passthrough"
                (list->vector (if typing? '() (keymap-passthrough keymap))))
          (cons "leader" (key-sequence->string leader))
          (cons "which-key"
                (list (cons "enabled" which-key)
                      (cons "delay-ms" which-key-delay)
                      (cons "max-chars" which-key-max-chars)
                      (cons "max-rows" which-key-max-rows)
                      (cons "max-lines" which-key-max-lines))))))
