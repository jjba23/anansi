;; navigisto -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; One buffer: what the core remembers about a page it is showing (README.org,
;; Section 4.2).
;;
;; Section 4.2 gives the buffer nine slots.  M0-07 is the walking skeleton, so
;; this module carries the ones the skeleton can fill honestly and *names* the
;; ones it cannot:
;;
;;   id          minted by the core, as a string, because the protocol says the
;;               core owns the numbering space and neither side may do
;;               arithmetic on a handle (`protocol/schema.json',
;;               `$defs.bufferId');
;;   url         what the core last asked for, kept verbatim: the engine is the
;;               authority on what it actually loaded and canonicalisation is
;;               araneola's job (Section 4.5), so nothing is rewritten here;
;;   title       what the engine reported, or `#f' until it reports one;
;;   load state  `unloaded', `started', `finished' or `failed' -- four symbols,
;;               three of which the protocol spells as strings, and the
;;               translation between the two happens where a message is built;
;;   engine      the engine's name, `"chromium"' for the one engine M0 has.  It
;;               is a slot and not a branch: adding an engine adds an adapter and
;;               a capability table, never a condition here (Section 3.2);
;;   view        the handle `view.create' answered with, or `#f' before it
;;               answered.  One buffer, one view, and a view the host loses in an
;;               engine crash is replaced without the buffer noticing
;;               (Section 6.5);
;;   variables   an alist of buffer-local variables, empty to start with.  Modes
;;               are what will use them (M1), so this module only carries them;
;;   visit       the cursor into the visit tree, *reserved and unused*: the tree
;;               is M1-08, and inventing its shape here would give M1-08
;;               something to delete.  There is no setter, so it cannot be
;;               written by accident.
;;
;; Three rules shape the code.  A buffer is a value, not a service: the module
;; opens no socket, reads no file, keeps no global and knows nothing about the
;; host, so a test can build one, look at it and throw it away.  It mints no id
;; of its own either -- `mint-buffer-id' takes the number to mint -- because a
;; module-level counter is state a suite cannot reset, and a suite that cannot
;; start from id 1 cannot assert on an id at all; the session owns the counter.
;; And every failure is a named one: a buffer with no id, a load state outside
;; the four or variables that are not an alist is refused with a `buffer-error'
;; instead of being built broken and discovered later.
;;
;; Nothing here runs on a frame or an input path (invariant 2), and the file
;; names no OS, no path and no environment variable (invariant 12).

(define-module (navigisto buffer)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-1)
  #:export (mint-buffer-id
            make-buffer
            buffer?
            buffer-id
            buffer-url
            buffer-title
            buffer-load-state
            buffer-engine
            buffer-view
            buffer-variables
            buffer-visit-cursor
            set-buffer-url!
            set-buffer-title!
            set-buffer-load-state!
            set-buffer-view!
            set-buffer-variables!))

;; ====== The four load states ======

;; The load states a buffer may be in, in the order a normal load passes through
;; them.  `unloaded' is the core's own: a buffer nobody has navigated yet, which
;; the protocol never names because the host never reports it.  The other three
;; are the protocol's `$defs.loadState', kept as symbols because a symbol
;; compares with `eq?' and reads as itself in a transcript.
(define %load-states
  '(unloaded started finished failed))

;; ====== Refusing, not guessing ======

;; Raise a `buffer-error' naming the procedure that refused, the sentence a human
;; reads and the values the sentence talks about.  The key is a symbol of its own
;; so a caller (and a test) can catch a bad buffer with `(catch 'buffer-error
;; ...)' instead of catching every error in the process.
(define (refuse procedure message . arguments)
  (apply scm-error 'buffer-error procedure message arguments (list #f)))

;; ====== Minting an id ======

(define (mint-buffer-id number)
  "Return a fresh buffer id minted from @var{number}.

The id is the letter @code{b} followed by the number, so @code{(mint-buffer-id
1)} is @code{\"b1\"}.  It is a string because the protocol's
@code{$defs.bufferId} is a string: the core owns the numbering space and the host
records the handle without doing arithmetic on it.

@var{number} is an argument rather than a module-level counter, so that this
module holds no state: a test can mint the ids it likes, and the session -- which
does own the counter -- is the one place that decides which id comes next.

@example
(mint-buffer-id 7)
@result{} \"b7\"
@end example"
  (unless (and (integer? number) (> number 0))
    (refuse 'mint-buffer-id
            "a buffer id is minted from a positive whole number, not ~s"
            number))
  (format #f "b~a" number))

;; ====== The record ======

;; The buffer itself.  The accessors below are the documented ones; the record's
;; own field getters carry a `%' so that no export is an undocumented procedure
;; generated by `define-record-type'.
;;
;; The visit cursor is the eighth field and always `#f' -- see the note on the
;; module: it is M1-08's slot, reserved here so that the record's shape is not
;; changed by a task that has not been written yet.
(define-record-type <buffer>
  (%make-buffer id url title load-state engine view variables visit-cursor)
  %buffer?
  (id %buffer-id)
  (url %buffer-url %set-buffer-url!)
  (title %buffer-title %set-buffer-title!)
  (load-state %buffer-load-state %set-buffer-load-state!)
  (engine %buffer-engine)
  (view %buffer-view %set-buffer-view!)
  (variables %buffer-variables %set-buffer-variables!)
  (visit-cursor %buffer-visit-cursor))

;; ====== Building one ======

;; The value NAME must be, when a buffer slot takes it.
;;
;; Three shapes are in play and they are checked separately because their
;; sentences differ: a text slot is a string or `#f' (a URL before anyone asked
;; for one, a title before the engine reported one), a handle is a non-empty
;; string or `#f', and the engine name is a non-empty string that is never `#f'.
(define (check-text procedure name value)
  (unless (or (not value) (string? value))
    (refuse procedure "a buffer's ~a is a string or #f, not ~s" name value))
  value)

(define (check-handle procedure name value)
  (unless (or (not value) (and (string? value) (> (string-length value) 0)))
    (refuse procedure
            "a buffer's ~a is a non-empty handle or #f, not ~s"
            name
            value))
  value)

(define (check-load-state procedure value)
  (unless (memq value %load-states)
    (refuse procedure
            "~s is not a load state; the four are ~s"
            value
            %load-states))
  value)

(define (check-engine procedure value)
  (unless (and (string? value) (> (string-length value) 0))
    (refuse procedure
            "a buffer's engine is a name such as \"chromium\", not ~s"
            value))
  value)

(define (check-variables procedure value)
  (unless (and (list? value) (every pair? value))
    (refuse procedure "a buffer's variables are an alist, not ~s" value))
  value)

(define* (make-buffer #:key (id #f)
                      (url #f)
                      (title #f)
                      (load-state 'unloaded)
                      (engine "chromium")
                      (view #f)
                      (variables '()))
  "Return a new buffer.

@var{id} is required: it is what the host records and what every message about
this buffer repeats, so a buffer without one is refused rather than built and
given a name later.  @code{mint-buffer-id} makes one from a number the caller
owns.

The rest default to a buffer that has been asked for nothing: no URL, no title,
the load state @code{unloaded}, the engine @code{\"chromium\"}, no view handle and
no variables.  @var{url} and @var{title} are strings or @code{#f}, @var{engine}
is a non-empty string (never a branch in the core: M0 has one engine and M1-05 is
the task that switches it), @var{view} is the handle @code{view.create} answered
with or @code{#f}, and @var{variables} is an alist.

The cursor into the visit tree is not a keyword and has no argument: it is
reserved for M1-08 and reads @code{#f}.

@example
(make-buffer #:id (mint-buffer-id 1))
@result{} a buffer with no URL, no view and an empty variable list
@end example"
  (unless (and (string? id) (> (string-length id) 0))
    (refuse 'make-buffer "a buffer needs an id, and ~s is not one" id))
  (%make-buffer id
                (check-text 'make-buffer "url" url)
                (check-text 'make-buffer "title" title)
                (check-load-state 'make-buffer load-state)
                (check-engine 'make-buffer engine)
                (check-handle 'make-buffer "view" view)
                (check-variables 'make-buffer variables)
                #f))

;; ====== Reading one ======

(define (buffer? value)
  "Return @code{#t} when @var{value} is a buffer.

A buffer is what @code{make-buffer} returns and what a window shows, and nothing
else in the core is one.  This is the predicate to write before reaching into a
value a caller handed over."
  (%buffer? value))

(define (buffer-id buffer)
  "Return @var{buffer}'s id, as the string the core minted.

The id is what the host records when it creates the buffer's view and what every
message about that buffer repeats (@code{\"buffer\"} in @code{view.create}), so it
is the one part of a buffer that never changes.  It is not an engine view handle:
one buffer can lose its view and be given another one."
  (%buffer-id buffer))

(define (buffer-url buffer)
  "Return @var{buffer}'s URL as the core last set it, or @code{#f}.

The URL is kept exactly as the user spelled it.  It is not canonicalised -- that
is araneola's job (Section 4.5) -- and it is not the engine's report of what it
loaded, which arrives as a @code{view.url-changed} event."
  (%buffer-url buffer))

(define (buffer-title buffer)
  "Return @var{buffer}'s title as the engine last reported it, or @code{#f}.

@code{#f} means no title has been reported yet, which is the honest answer both
before a page has loaded and for a page that has none: the engine is the
authority on titles (Section 5.3), so the core never composes one."
  (%buffer-title buffer))

(define (buffer-load-state buffer)
  "Return @var{buffer}'s load state as one of four symbols.

The four are @code{unloaded}, @code{started}, @code{finished} and @code{failed}.
@code{unloaded} is the core's own -- a buffer nobody has navigated -- and the
other three are the protocol's @code{$defs.loadState}.  The state says what the
*core* last did or was told; a load the engine gave up on is
@code{failed} once its event has been applied."
  (%buffer-load-state buffer))

(define (buffer-engine buffer)
  "Return the name of the engine that renders @var{buffer}, as a string.

@code{\"chromium\"} is the engine M0 has.  The name is data, not a decision: no
code in the core branches on the result (Section 3.2), and an engine is added by
adding an adapter and a capability table."
  (%buffer-engine buffer))

(define (buffer-view buffer)
  "Return the engine view handle @code{view.create} answered with, or @code{#f}.

@code{#f} means the host has not answered yet -- a buffer exists before its view
does, which is why the id and the handle are two different things.  The handle is
opaque: the core stores it and repeats it in every message about that view, and
never interprets it."
  (%buffer-view buffer))

(define (buffer-variables buffer)
  "Return @var{buffer}'s buffer-local variables as an alist.

The list is empty until something puts a variable in it; modes are what will
(M1), and this module only carries it so that the state has one home from the
start rather than being added to every caller later."
  (%buffer-variables buffer))

(define (buffer-visit-cursor buffer)
  "Return @var{buffer}'s cursor into the visit tree.

This always answers @code{#f} in M0-07.  The slot is *reserved*: the visit tree
is M1-08, and a cursor that guessed at a tree shape the tree has not chosen would
be a shape M1-08 has to delete.  There is no setter, so nothing can write it by
accident before then."
  (%buffer-visit-cursor buffer))

;; ====== Writing one ======

(define (set-buffer-url! buffer url)
  "Set @var{buffer}'s URL to @var{url} and return @var{buffer}.

@var{url} is the URL the core is asking for, kept verbatim.  This is the core
writing its own state -- the one writer per state of invariant 4 -- and it is not
a report from the engine: what the engine loaded arrives as an event, and M0-08
is the task that applies those."
  (check-text 'set-buffer-url! "url" url)
  (%set-buffer-url! buffer url)
  buffer)

(define (set-buffer-title! buffer title)
  "Set @var{buffer}'s title to @var{title} and return @var{buffer}.

@var{title} is a string or @code{#f}; @code{#f} is a page that has told nobody
its title, which is different from one whose title is the empty string."
  (check-text 'set-buffer-title! "title" title)
  (%set-buffer-title! buffer title)
  buffer)

(define (set-buffer-load-state! buffer state)
  "Set @var{buffer}'s load state to @var{state} and return @var{buffer}.

@var{state} must be one of @code{unloaded}, @code{started}, @code{finished} or
@code{failed}; anything else is refused, because a fifth state would be a state
no one knows how to draw or test."
  (check-load-state 'set-buffer-load-state! state)
  (%set-buffer-load-state! buffer state)
  buffer)

(define (set-buffer-view! buffer view)
  "Set @var{buffer}'s view handle to @var{view} and return @var{buffer}.

@var{view} is what a successful @code{view.create} answered with, or @code{#f} to
say the buffer has no view again -- an engine crash, an unloaded tab
(Section 4.6).  It is a non-empty handle or @code{#f}, never an empty string: an
empty handle is the kind of value that travels to the host and comes back as an
error about a view nobody created."
  (check-handle 'set-buffer-view! "view" view)
  (%set-buffer-view! buffer view)
  buffer)

(define (set-buffer-variables! buffer variables)
  "Set @var{buffer}'s buffer-local variables to @var{variables} and return it.

@var{variables} is an alist.  Replacing the whole list rather than poking at it
keeps one writer per state: a mode that changes one variable passes the list it
wants the buffer to have, and nothing has to know whether the old list was
shared."
  (check-variables 'set-buffer-variables! variables)
  (%set-buffer-variables! buffer variables)
  buffer)
