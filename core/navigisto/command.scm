;; navigisto -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The command registry: every user-visible behaviour, named and documented
;; (README.org, Sections 4.2 and 4.9).
;;
;; A command is four things -- a name, an argument spec, a docstring and an
;; implementation -- and one registry powers `M-x`, completion, `describe-*` and
;; the generated manual (Section 4.2).  M0-07 needs the registry and two commands
;; in it; `M-x` itself, interactive specs, `describe-command` and the docs gate
;; are M1-02, and nothing here guesses at what they will need beyond the four
;; slots every one of them reads.
;;
;; *A command without a docstring is refused.*  Section 4.9's item 4 says a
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
;; are the two shapes M0-07 registers.  A spec that says which arguments are
;; which type, which are prompts, which are optional or what completes them is
;; the interactive-spec work of M2-01, and inventing half of it here would fix a
;; shape before the prompt exists.
;;
;; Nothing here does I/O, owns a socket or names an OS: the module is records and
;; the procedures around them (invariant 12).

(define-module (navigisto command)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-1)
  #:export (make-command-registry
            command-registry?
            define-command
            command-registry-ref
            command-registry-commands
            command?
            command-name
            command-arguments
            command-documentation
            command-implementation))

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
;; would be the registry Section 4.9 warns about with extra typing.  Checked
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

;; ====== The two records ======

;; One command: the four slots Section 4.2 gives it.  The field getters carry a
;; `%' so that every export below is a documented procedure of this module's own.
(define-record-type <command>
  (%make-command name arguments documentation implementation)
  %command?
  (name %command-name)
  (arguments %command-arguments)
  (documentation %command-documentation)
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

(define (define-command registry name arguments documentation implementation)
  "Register a command and return it.

@var{registry} is the registry to write into.  @var{name} is the symbol the
command is called by -- the name `M-x' will list, the name a key binding names,
and for the two commands of M0-07 the name the session dispatches on.
@var{arguments} is the argument spec: the names of the arguments the command
takes, in the order it takes them, such as @code{(url)} for a command that takes
one URL and @code{()} for a command that takes nothing.  @var{documentation} is
the docstring, and it is *required*: an absent, empty or whitespace-only one is
refused here, at definition time, because a command without a docstring is a
command a user cannot discover (Section 4.9, item 4).  @var{implementation} is
the procedure that runs it.

The registry never calls @var{implementation}: what a command is called with is
the dispatcher's business.  In M0-07 that is `(navigisto session)'s
`session-dispatch', which calls it with the session and then the command's
arguments.

Registering the same name twice is refused: a registry that kept both would make
`M-x' show one and a key binding run the other, and the difference would depend
on which of them was defined last.

@example
(define-command registry 'open-url '(url)
  \"Open URL in the current buffer.\"
  open-url)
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
  (unless (procedure? implementation)
    (refuse 'define-command
            "the implementation of ~s is ~s, which is not a procedure"
            name
            implementation))
  (when (assq name (%command-registry-entries registry))
    (refuse 'define-command "the command ~s is already registered" name))
  (let ((command (%make-command name arguments documentation implementation)))
    (%set-command-registry-entries! registry
                                    (cons (cons name command)
                                          (%command-registry-entries registry)))
    command))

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
keeps them (newest first): it is the order a human wrote them, which is what
`M-x' will list in M1-02 and what a generated manual will read (Section 4.4).
The result is a fresh list, so a caller may sort or filter it without changing
the registry."
  (check-registry 'command-registry-commands registry)
  (reverse (map cdr (%command-registry-entries registry))))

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
everything a registry holds can be described (Section 4.9, item 4).  It is one
sentence a user reads in `M-x' and `describe-command', not the implementation's
own manual entry -- though for the commands of M0-07 the two say the same thing
on purpose."
  (%command-documentation command))

(define (command-implementation command)
  "Return the procedure @var{command} runs.

The registry stores it and never calls it: a caller that has decided what the
command's arguments are (a prompt's answer, a prefix argument, the current
buffer) applies that procedure to the session and those arguments.  Switching on
the name and calling a procedure directly is the bug this slot exists to
prevent."
  (%command-implementation command))
