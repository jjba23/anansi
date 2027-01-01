;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The command registry: every user-visible behaviour, named and documented
;; (README.md, the object model and the hackability contract).
;;
;; A command is four things -- a name, an argument spec, a docstring and an
;; implementation -- and one registry powers `M-x`, completion, `describe-*` and
;; the generated manual (the object model).  M0-07 needs the registry and two commands
;; in it; `M-x` itself, interactive specs, `describe-command` and the docs gate
;; are M1-02, and nothing here guesses at what they will need beyond the four
;; slots every one of them reads.
;;
;; *A command without a docstring is refused.*  The hackability contract's item 4 says a
;; command without one fails the docs gate, and a gate is only as good as the
;; thing it filters: a registry that accepts an undocumented command is a
;; registry that will ship one, because the gate can only refuse what the
;; registry can tell it about.  So `define-command' refuses an absent, empty or
;; whitespace-only docstring at definition time -- while the author is still
;; looking at the form that lacks it -- and M1-02's gate becomes a check on a
;; registry that cannot hold a silent command at all.
;;
;; *What a registry is not.*  It is not global: `define-command' takes the
;; registry it writes to, so a test builds a fresh one per property and the core
;; holds the one the user's session owns.  It is not a dispatcher either: the
;; registry stores implementations and never calls them, because deciding what a
;; command is called with (a prompt's answer, a prefix argument, the current
;; buffer) is the caller's business -- the session dispatch is that caller in
;; M0-07, and interactive specs join it in M1-02.
;;
;; *The argument spec is a list of names, and nothing more.*  `(url)' and `()`
;; are the two shapes M0-07 registers.  It says what a command's implementation
;; receives, in the order it receives it, and it says nothing about where those
;; values come from.
;;
;; *M1-02 adds a second list: the interactive spec.*  Where the argument spec is
;; what the implementation takes, the interactive spec is what a user is *asked*
;; for when the command is reached from `M-x' or from a key binding (the key routing).  Its
;; entries are kinds -- `url' for `open-url', `number' for `zoom' and
;; `engine' for `switch-engine' -- and the two lists have the same length,
;; because the Nth kind is the question whose answer becomes the Nth argument.
;; A kind is a way to ask and a way to check an answer, and not a prompt: the
;; words of the question and the reading of the answer belong to whoever owns
;; the prompt buffer (M2-01), and this module only says which kinds exist and
;; what a good answer to one looks like.
;;
;; `#f` and `'()` are two different answers, and the difference is the point.
;; `#f` -- the default -- means the command has no interactive spec and cannot be
;; reached from `M-x` at all; `'()` means it can be reached there and there is
;; nothing to ask, which is what `quit` says.  That is what lets the docs gate
;; tell "not reachable interactively" from "reachable and asks nothing", and
;; report a command that takes arguments it never asks for.
;;
;; *The docs gate is a procedure here, not a lint over source text.*  The hackability contract,
;; item 4 wants a command without a docstring to fail the gate, and item 10
;; wants the docstrings to *be* the manual.  So the gate reads a live registry
;; (`command-documentation-findings'), which is the same data `M-x`,
;; `describe-command' and the generated manual read, and it fails on four things
;; a reader can be given: no docstring at all, a first line that is not a
;; complete sentence, a first line too long for `C-h f' to show on one line, and
;; a command whose arguments cannot be asked for.  The same rules are Emacs's
;; checkdoc's, which is the convention this browser's users already know.
;;
;; Nothing here does I/O, owns a socket or names an OS: the module is records and
;; the procedures around them (invariant 12).

(define-module (anansi command)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-1)
  #:use-module ((anansi engines) #:select (engine-name?))
  #:use-module (srfi srfi-13)
  #:export (make-command-registry
            command-registry?
            define-command
            command-registry-ref
            command-registry-commands
            command-registry-completions
            command-registry-snapshot
            restore-command-registry!
            command-documentation-findings
            command-documentation-summary
            describe-command
            command?
            command-name
            command-arguments
            command-documentation
            command-interactive-spec
            command-implementation
            argument-kinds
            argument-kind-prompt
            argument-value-valid?))

;; ====== Refusing, not guessing ======

;; Raise a `command-error' naming the refusing procedure, the sentence a human
;; reads, and the values it talks about.  One key covers both the definition and
;; the lookup: a caller that catches `command-error' is catching the command
;; layer's own refusals, which is what a test and a REPL want to switch on.
(define (refuse procedure message . arguments)
  (apply scm-error 'command-error procedure message arguments (list #f)))

;; ====== Is this a docstring? ======

;; A docstring has to say something.  The empty string and a line of spaces are
;; both "no docstring" written differently, and a registry that accepted them
;; would be the registry the hackability contract warns about with extra typing.  Checked
;; character by character rather than with a library call so that the predicate
;; has no import of its own to go stale.
(define (documentation? value)
  (and (string? value)
    (let loop ((index 0))
      (cond
        [(= index (string-length value)) #f]
        [(char-whitespace? (string-ref value index)) (loop (+ index 1))]
        [else #t]))))

;; The names in the argument spec `(url)' are symbols, and the same name twice
;; would mean an implementation that cannot tell its arguments apart.
(define (check-arguments procedure name arguments)
  (unless (and (list? arguments) (every symbol? arguments))
    (refuse procedure
            "the argument spec of ~s is a list of argument names, not ~s"
            name
            arguments))
  (unless (= (length arguments) (length (delete-duplicates arguments)))
    (refuse procedure
            "the argument spec of ~s names an argument twice: ~s"
            name
            arguments))
  arguments)

;; ====== The kinds a question can be ======

;; The kinds an interactive spec may name.  `url' is what `open-url' asks for,
;; `number' is what `zoom' asks for (M1-04), `engine' is what `switch-engine'
;; asks for (M1-05) and `id' is what the precise activation commands ask for
;; (M13's tab-activate and buffer-activate); a list of kinds nobody uses would be
;; a shape the task that first needs it would have to change.  Adding a kind is
;; adding a line to `argument-kind-prompt' and `argument-value-valid?' -- both
;; are `case' forms with no arm that guesses, so a kind named in this list and
;; answered nowhere is a loud failure rather than an empty question.
(define %argument-kinds
  '(url number engine id))

(define (argument-kinds)
  "Return the kinds an interactive spec may name, as a list of symbols.

A kind is both the way an argument is asked for and the way its answer is
checked, so this list is what a mode author reads before writing
@code{#:interactive}.  It holds @code{url}, @code{number}, @code{engine} and
@code{id}: @code{open-url} asks for an address, @code{zoom} asks for a zoom
factor, @code{switch-engine} asks for an engine name and the precise activation
commands ask for a tab or buffer id, and a vocabulary of kinds nobody uses is a
shape later work would have to undo.

@example
(argument-kinds)
@result{} (url number engine id)
@end example"
  %argument-kinds)

;; Whether VALUE is a kind this module knows.  A predicate rather than a `memq'
;; at every call site, so that "the kinds are symbols" is decided once.
(define (argument-kind? value)
  (and (symbol? value) (memq value %argument-kinds) #t))

(define (argument-kind-prompt kind)
  "Return the words that name @var{kind} to a user, without punctuation.

It is what a prompt shows before the cursor -- @code{\"URL\"} for @code{url} --
and it lives here rather than in the prompt so that two callers cannot ask the
same question in two ways.  @var{kind} must be one of @code{argument-kinds};
anything else is refused by name, because a question nobody knows how to word is
a bug in the command that asked it.

@example
(argument-kind-prompt 'url)
@result{} \"URL\"
@end example"
  (case kind
    [(url) "URL"]
    [(number) "Number"]
    [(engine) "Engine"]
    [(id) "Id"]
    [else (refuse 'argument-kind-prompt
                  "~s is not an argument kind; the kinds are ~s"
                  kind
                  %argument-kinds)]))

(define (argument-value-valid? kind value)
  "Return @code{#t} when @var{value} is an answer to a question of @var{kind}.

This is the check between the prompt and the command: what a prompt answers is a
string somebody typed, and a command applied to an empty URL would fail a frame
deeper, with a sentence about a URL instead of a sentence about the question.
@code{url} is a non-empty string; canonicalisation and the
scheme-versus-search decision are araneola's and the trees', not this
predicate's.  @code{number} is a real number, or a string that `string->number'
reads as one: a prompt returns text, and the command that asked for a number is
where its range is checked.  @code{engine} is one of the names
@code{protocol/schema.json} @code{$defs.engine} declares
(@code{chromium}, @code{webkit}, @code{servo}, @code{mock}): a name outside
that vocabulary would make the @code{view.create} that follows an invalid
message, so it is refused before anything is sent.  Which of the names the
running host can actually serve is a different question, answered by the host.
@code{id} is a non-empty string or a positive whole number, the two shapes a
tab's or a buffer's id reaches a command as from a typed line or from a
client's JSON arguments.

@example
(argument-value-valid? 'url \"https://example.org/\")
@result{} #t
(argument-value-valid? 'url \"\")
@result{} #f
(argument-value-valid? 'number \"1.5\")
@result{} #t
@end example"
  (case kind
    [(url) (and (string? value) (> (string-length value) 0))]
    [(number) (or (and (number? value) (real? value))
                (and (string? value) (string->number value) #t))]
    [(engine) (engine-name? value)]
    [(id) (or (and (string? value) (> (string-length value) 0))
            (and (integer? value) (> value 0)))]
    [else (refuse 'argument-value-valid?
                  "~s is not an argument kind; the kinds are ~s"
                  kind
                  %argument-kinds)]))

;; The interactive spec of a command that is being defined: `#f` (no spec, so not
;; reachable from `M-x`), or one kind per declared argument.  Both halves of the
;; rule are refused here for the reason the docstring rule is: the gate can only
;; report what a registry can hold, and a spec of the wrong length is a command
;; whose last argument is never asked for.
(define (check-interactive procedure name arguments interactive)
  (cond
    [(not interactive) #f]
    [(not (list? interactive))
     (refuse procedure
             "the interactive spec of ~s is a list of argument kinds, not ~s"
             name
             interactive)]
    [else
      (for-each (lambda (kind)
                  (unless (argument-kind? kind)
                    (refuse procedure
                            (string-append "the interactive spec of ~s names ~s, "
                                           "which is not one of the kinds ~s")
                            name
                            kind
                            %argument-kinds)))
                interactive)
      (unless (= (length interactive) (length arguments))
        (refuse procedure
                "the interactive spec of ~s asks ~a question~a for ~a argument~a"
                name
                (length interactive)
                (if (= 1 (length interactive)) "" "s")
                (length arguments)
                (if (= 1 (length arguments)) "" "s")))
      interactive]))

;; ====== The two records ======

;; One command: the five slots the object model gives it.  The field getters carry a
;; `%' so that every export below is a documented procedure of this module's own.
(define-record-type <command>
  (%make-command name arguments documentation interactive implementation)
  %command?
  (name %command-name)
  (arguments %command-arguments)
  (documentation %command-documentation)
  (interactive %command-interactive-spec)
  (implementation %command-implementation))

;; The registry: the commands it holds, newest first, as an alist of name to
;; command.  Newest first is what makes a definition constant time and an
;; enumeration a single reverse; the alist is small (a session has a few hundred
;; commands at most) and a name is looked up by `assq', which is the comparison a
;; symbol deserves.
(define-record-type <command-registry>
  (%make-command-registry entries)
  %command-registry?
  (entries %command-registry-entries %set-command-registry-entries!))

;; ====== Building a registry ======

(define (make-command-registry)
  "Return an empty command registry.

A registry is a value, not a global: `define-command' writes into the one it is
handed, so a test starts from an empty one per property and the core holds the
one its session owns.  Nothing is registered by default -- even `open-url' and
`quit' are registered by the session that owns them, so what a registry contains
is always the answer to \"who put it there?\"."
  (%make-command-registry '()))

(define (command-registry? value)
  "Return @code{#t} when @var{value} is a command registry.

A registry is what @code{make-command-registry} returns and what
@code{define-command} writes into; nothing else in the core is one."
  (%command-registry? value))

;; The registry REGISTRY, or a refusal naming PROCEDURE: every procedure below
;; that takes a registry checks it first, because a registry-shaped mistake
;; should be one sentence and not a record error from three frames down.
(define (check-registry procedure registry)
  (unless (%command-registry? registry)
    (refuse procedure "the command registry given to ~a is ~s" procedure registry))
  registry)

;; ====== Defining one ======

(define* (define-command registry name arguments documentation implementation
                         #:key (interactive #f))
  "Register a command and return it.

@var{registry} is the registry to write into.  @var{name} is the symbol the
command is called by -- the name `M-x' lists, the name a key binding names, and
the name the session dispatches on.  @var{arguments} is the argument spec: the
names of the arguments the command takes, in the order it takes them, such as
@code{(url)} for a command that takes one URL and @code{()} for a command that
takes nothing.  @var{documentation} is the docstring, and it is *required*: an
absent, empty or whitespace-only one is refused here, at definition time,
because a command without a docstring is a command a user cannot discover
(the hackability contract, item 4).  @var{implementation} is the procedure that runs it.

@var{interactive} is the interactive spec, and it has three shapes.  @code{#f},
the default, means the command has none: it is reachable from the REPL and from
another command but not from `M-x', which is what a helper wants.
@code{'()} means `M-x' can run it and there is nothing to ask for.
@code{'(url)} declares one argument kind -- a URL -- and `call-interactively'
reads it: from the session's argument prompt when it has one, or from the words
typed after the command's name in `M-x'.  Either way the answer becomes the
command's one argument.  There is one kind per declared argument, in the same
order, and the kinds are @code{argument-kinds}.  `M-x' lists such a command, and
choosing it by name alone refuses by name and says what to type after the name,
because this core opens no argument prompt of its own.

The registry never calls @var{implementation}: what a command is called with is
the dispatcher's business.  `(anansi session)'s `session-dispatch' calls it
with the session and then the command's arguments, and its `call-interactively'
turns an interactive spec into those arguments when it can.

Registering the same name twice is refused: a registry that kept both would make
`M-x' show one and a key binding run the other, and the difference would depend
on which of them was defined last.

@example
(define-command registry 'open-url '(url)
  \"Open URL in the current buffer.\"
  open-url
  #:interactive '(url))
@end example"
  (check-registry 'define-command registry)
  (unless (symbol? name)
    (refuse 'define-command "a command's name is a symbol, not ~s" name))
  (check-arguments 'define-command name arguments)
  (unless (documentation? documentation)
    (refuse 'define-command
            (string-append "the command ~s has no docstring, and a command "
                           "nobody can describe is one nobody can discover")
            name))
  (let ((spec (check-interactive 'define-command name arguments interactive)))
    (unless (procedure? implementation)
      (refuse 'define-command
              "the implementation of ~s is ~s, which is not a procedure"
              name
              implementation))
    (when (assq name (%command-registry-entries registry))
      (refuse 'define-command "the command ~s is already registered" name))
    (let ((command (%make-command name arguments documentation spec implementation)))
      (%set-command-registry-entries! registry
                                      (cons (cons name command)
                                            (%command-registry-entries registry)))
      command)))

;; ====== Reading the registry ======

(define (command-registry-ref registry name)
  "Return the command @var{registry} holds under @var{name}, or @code{#f}.

The lookup is by name, which is the whole of a command's public identity: a key
binding, a `M-x' entry and a call from the REPL all name a command the same way.
@code{#f} means no such command, and the caller decides whether that is an empty
answer (completion) or a refusal (`session-dispatch')."
  (check-registry 'command-registry-ref registry)
  (let ((entry (and (symbol? name) (assq name (%command-registry-entries registry)))))
    (and entry (cdr entry))))

(define (command-registry-commands registry)
  "Return every command @var{registry} holds, in the order they were defined.

The order is the one the definitions happened in and not the order the alist
keeps them (newest first): it is the order a human wrote them, which is what a
generated manual reads (the configuration).  `M-x' sorts the commands it shows by
name.  The result is a fresh list, so a caller may sort or filter it without
changing the registry."
  (check-registry 'command-registry-commands registry)
  (reverse (map cdr (%command-registry-entries registry))))

(define (command-registry-snapshot registry)
  "Return a snapshot of @var{registry}'s entries for a failed-file rollback.

This is internal machinery for loading a user mode file atomically; a caller does
not edit the snapshot."
  (check-registry 'command-registry-snapshot registry)
  (append (%command-registry-entries registry) '()))

(define (restore-command-registry! registry snapshot)
  "Restore @var{registry}'s entries from @var{snapshot} and return it."
  (check-registry 'restore-command-registry! registry)
  (%set-command-registry-entries! registry (append snapshot '()))
  registry)

(define (command-registry-completions registry prefix)
  "Return the commands of @var{registry} whose name starts with @var{prefix}.

This is the registry's prefix completion, and it answers *commands* rather than
names so that a caller can show each one's docstring beside it -- the whole point
of `M-x' being the same data as the manual (the object model).  `M-x' itself filters
by substring over command names and sorts the matches.  The comparison here is a
case-sensitive prefix on the printed name: fuzzy ranking over a hundred thousand
rows is M2-02's business in Rust, and a completion here that guessed at it would
be a ranking the prompt would have to undo.

A prefix nobody's name starts with answers the empty list, which is an empty
completion and not an error -- the caller decides whether to show \"no match\" or
to keep typing.

@example
(map command-name (command-registry-completions registry \"open\"))
@result{} (open-url)
@end example"
  (check-registry 'command-registry-completions registry)
  (unless (string? prefix)
    (refuse 'command-registry-completions
            "a completion prefix is a string, not ~s"
            prefix))
  (filter (lambda (command)
            (string-prefix? prefix (symbol->string (command-name command))))
          (command-registry-commands registry)))

;; ====== The docs gate ======

;; The longest first line `C-h f' can show without wrapping.  Emacs's checkdoc
;; uses the same number for the same reason, and a docstring's first line is what
;; `M-x' shows beside a name and what the manual's index prints.
(define %first-line-limit
  79)

;; The first line of TEXT, without its line ending.
(define (first-line text)
  (let ((end (string-index text #\newline)))
    (if end (substring text 0 end) text)))

(define (command-documentation-summary documentation)
  "Return the first line of DOCUMENTATION, which is what M-x shows by a name."
  (first-line documentation))

;; Whether LINE is a complete sentence: it ends with a full stop, a question mark
;; or an exclamation mark, after any trailing whitespace.  Checkdoc's rule, and
;; the reason for it is that the first line is read on its own.
(define (complete-sentence? line)
  (let ((trimmed (string-trim-right line)))
    (and (> (string-length trimmed) 0)
      (memv (string-ref trimmed (- (string-length trimmed) 1))
            '(#\. #\? #\!))
      #t)))

;; Whether LINE begins with a capital letter, which is checkdoc's rule and the
;; reason a docstring reads like a sentence rather than like a label.
(define (capitalised? line)
  (and (> (string-length line) 0)
    (char-upper-case? (string-ref line 0))))

;; Why this command would be reported by the gate, or `#f` when it would not.
;; One sentence a user of the gate can act on, in the order a reader would fix
;; them: the docstring first, then whether the command can be asked for.
(define (documentation-finding command)
  (let ((documentation (command-documentation command))
        (arguments (command-arguments command))
        (interactive (command-interactive-spec command)))
    (cond
      [(not (documentation? documentation))
       "it has no docstring"]
      [(not (capitalised? (first-line documentation)))
       (string-append "its docstring's first line does not begin with a capital "
                      "letter: C-h f shows that line on its own")]
      [(not (complete-sentence? (first-line documentation)))
       (string-append "its docstring's first line is not a complete sentence: "
                      "C-h f shows that line alone, so it ends with a full stop")]
      [(> (string-length (first-line documentation)) %first-line-limit)
       (string-append
        (format #f "its docstring's first line is ~a characters long"
                (string-length (first-line documentation)))
        (format #f " and C-h f shows one line of at most ~a" %first-line-limit))]
      [(and (pair? arguments) (not interactive))
       (string-append
        (format #f "it takes ~a argument~a and has no interactive spec, so M-x"
                (length arguments)
                (if (= 1 (length arguments)) "" "s"))
        (format #f " cannot ask for ~a"
                (if (= 1 (length arguments)) "it" "them")))]
      [else #f])))

(define (command-documentation-findings registry)
  "Return what the docs gate would report about @var{registry}, as an alist.

Each entry is @code{(@var{name} . @var{sentence})}, in the order the commands
were defined, and an empty list means the gate passes.  The five things it
reports are the five ways a registry entry can be undiscoverable:

- no docstring at all -- impossible through @code{define-command}, which refuses
  one, and checked anyway, because the gate must not depend on the only writer
  there happens to be;
- a first line that does not begin with a capital letter, because `C-h f' shows
  that line on its own and a docstring is a sentence, not a label;
- a first line that is not a complete sentence, for the same reason;
- a first line longer than @code{79} characters, for the same reason;
- a command that takes arguments and has no interactive spec, so `M-x' cannot ask
  for them -- the hackability contract, item 4 asks that *every* command be in `M-x'.

Reporting is not refusing: the gate returns findings and its caller decides
whether to fail (the `docs' task in `maak.scm') or to show them (a REPL).  That
is why this is a procedure over data and not an exception, and why the same
data is what `describe-command' and the generated manual read.

@example
(command-documentation-findings registry)
@result{} ((open-url . \"it takes 1 argument and has no interactive spec, ...\"))
@end example"
  (check-registry 'command-documentation-findings registry)
  (fold-right (lambda (command findings)
                (let ((finding (documentation-finding command)))
                  (if finding
                    (cons (cons (command-name command) finding) findings)
                    findings)))
              '()
              (command-registry-commands registry)))

(define (describe-command registry name)
  "Return a description of the command @var{registry} holds as @var{name}.

The description is a string with three paragraphs: what the command is called
and what arguments it takes, its docstring, and how it can be reached -- what it
asks for and that M-x reads the answer after its name, or that it is not
reachable from `M-x'.  It is
what `describe-command' shows and what a generated manual prints for one entry,
so it reads like the command, not like the record: the record is what a program
wants and this is what a user wants (the object model).

An unknown name is refused, because `describe-command' is a lookup somebody asked
for by name; completion asks `command-registry-ref' instead, where @code{#f} is a
useful answer.

@example
(display (describe-command registry 'open-url))
@print{} open-url (url)

         Open URL in the current buffer, creating its buffer and view.

         Interactively it asks for URL (url); M-x reads the answer after the
         command's name.
@end example"
  (check-registry 'describe-command registry)
  (let ((command (command-registry-ref registry name)))
    (unless command
      (refuse 'describe-command "there is no command named ~s" name))
    (let* ((arguments (command-arguments command))
           (interactive (command-interactive-spec command))
           (signature (if (null? arguments)
                        (symbol->string (command-name command))
                        (format #f "~a ~s"
                                (command-name command)
                                arguments))))
      (with-output-to-string
        (lambda ()
          (display signature)
          (newline)
          (newline)
          (display (command-documentation command))
          (newline)
          (newline)
          (cond
            [(not interactive)
             (display "It cannot be called from M-x: it has no interactive spec.")
             (newline)]
            [(null? interactive)
             (display "Interactively it takes no arguments.")
             (newline)]
            [else
              (display "Interactively it asks for ")
              (let loop ((names arguments) (kinds interactive) (first? #t))
                (unless (null? names)
                  (unless first? (display ", "))
                  (display (format #f "~a (~a)" (argument-kind-prompt (car kinds))
                                   (car names)))
                  (loop (cdr names) (cdr kinds) #f)))
              (display (string-append
                        "; M-x reads "
                        (if (null? (cdr arguments)) "it" "them")
                        " after the command's name."))
              (newline)]))))))

;; ====== Reading one command ======

(define (command? value)
  "Return @code{#t} when @var{value} is a command.

A command is what @code{define-command} returns and what a registry holds;
nothing else in the core is one."
  (%command? value))

(define (command-name command)
  "Return @var{command}'s name, as the symbol it is called by.

The name is what `M-x' lists, what `C-h k' reports after a key ran it, and what a
key binding stores: a binding names a command, it does not copy one."
  (%command-name command))

(define (command-arguments command)
  "Return @var{command}'s argument spec, as the list of argument names it takes.

@code{(url)} means one argument, the URL; @code{()} means none.  The list is the
names in the order the implementation receives them, and it is what a dispatcher
checks a call against before making it."
  (%command-arguments command))

(define (command-documentation command)
  "Return @var{command}'s docstring.

It is never absent: `define-command' refuses a command without one, so
everything a registry holds can be described (the hackability contract, item 4).  It is one
sentence a user reads in `M-x' and `describe-command', not the implementation's
own manual entry -- though for the core's own commands the two say the same thing
on purpose."
  (%command-documentation command))

(define (command-interactive-spec command)
  "Return @var{command}'s interactive spec, as @code{#f} or a list of kinds.

@code{#f} means the command has none and cannot be run from `M-x'.
@code{()} means it can be run there and asks nothing.  @code{(url)} means it asks
one question -- a URL -- and the answer is its one argument; the kinds are
@code{argument-kinds}, and the list is as long as the command's argument spec,
because the Nth kind produces the Nth argument.

The list is a value and not a procedure: what the question looks like, what
completes it and how it is asked belong to the prompt (M2-01) and to whoever
reads the answer, and a spec that was a procedure would be a command that cannot
be described without being run."
  (%command-interactive-spec command))

(define (command-implementation command)
  "Return the procedure @var{command} runs.

The registry stores it and never calls it: a caller that has decided what the
command's arguments are (a prompt's answer, a prefix argument, the current
buffer) applies that procedure to the session and those arguments.  Switching on
the name and calling a procedure directly is the bug this slot exists to
prevent."
  (%command-implementation command))
