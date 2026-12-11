;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; One buffer: what the core remembers about a page it is showing (README.org,
;; Section 4.2).
;;
;; Section 4.2 gives the buffer its slots.  M0-07 is the walking skeleton, so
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
;;   engine      the engine's name, `"chromium"' for the one required engine.
;;               It is a slot and not a branch: adding an engine adds an adapter and
;;               a capability table, never a condition here (Section 3.2).  The
;;               session switches it with `set-buffer-engine!' when the user runs
;;               `switch-engine' (M1-05), and the rest of the buffer -- URL, title,
;;               load state, variables and view -- is left exactly as it was;
;;   variables   an alist of buffer-local variables, empty to start with.  A
;;               mode's own per-buffer state lives here, because a mode is a
;;               value and a buffer is where that value's state belongs (M3-01);
;;   modes       the names of the modes enabled on this buffer, in enable order,
;;               empty to start with.  The names are symbols and the modes
;;               themselves live in the session's registry, so a buffer records
;;               what it has on and the session owns what a mode is; a mode's
;;               keys are composed from this list when the buffer has focus
;;               (M3-01);
;;   visit       the id of the visit in the session's visit tree this buffer is
;;               on, or `#f' before its first navigation (M1-08).  It is an id
;;               and not a node, so the tree stays the one owner of its nodes
;;               and the buffer stays a value; the session writes it with
;;               `set-buffer-visit-cursor!' when it records a navigation or moves
;;               back or forward, and never for a reload, an engine switch or a
;;               crash recovery, which are the same visit;
;;   page        the internal page the buffer is showing, if any: `#f' for an
;;               ordinary URL, `start' for the start page and `error' for the
;;               page shown after a failed load (M1-04).  The page is the
;;               buffer's, not the view's, because a second pane on the same
;;               buffer shows the same page;
;;   page-url    the data URL the engine is actually loading for that page.
;;               It is kept beside the readable `url' because the mode line and
;;               the visit tree name a place a person recognises, while the
;;               engine needs the document itself.
;;
;; *The engine view is not a buffer slot (M1-01).*  It used to be: M0 had one
;; window, so "one buffer, one view" and "one buffer, one pane" were the same
;; sentence.  Section 4.6 says a buffer may be shown in more than one window, and
;; each pane needs its own engine view -- one engine view cannot be drawn in two
;; places at once -- so the handle belongs to the *pane*.  It lives on the window
;; record (`window-view'), a buffer lives until its last window closes, and this
;; module is content and nothing else.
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

(define-module (anansi buffer)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-1)
  #:use-module ((anansi engines) #:select (engine-names engine-name?))
  #:export (mint-buffer-id
            make-buffer
            buffer?
            buffer-id
            buffer-url
            buffer-title
            buffer-load-state
            buffer-engine
            buffer-variables
            buffer-variable
            set-buffer-variable!
            buffer-modes
            set-buffer-modes!
            buffer-visit-cursor
            buffer-page
            buffer-page-url
            buffer-retired-page
            set-buffer-visit-cursor!
            set-buffer-url!
            set-buffer-title!
            set-buffer-load-state!
            set-buffer-engine!
            set-buffer-variables!
            set-buffer-page!
            set-buffer-retired-page!))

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
;; The visit cursor is the id of the node in the session's visit tree that this
;; buffer is on, or `#f' before its first navigation (M1-08).  The retired page
;; records the internal document a recovery navigation left behind, so a late
;; report from it cannot become the page's.
(define-record-type <buffer>
  (%make-buffer id url title load-state engine variables modes visit-cursor page
                page-url retired-page)
  %buffer?
  (id %buffer-id)
  (url %buffer-url %set-buffer-url!)
  (title %buffer-title %set-buffer-title!)
  (load-state %buffer-load-state %set-buffer-load-state!)
  (engine %buffer-engine %set-buffer-engine!)
  (variables %buffer-variables %set-buffer-variables!)
  (modes %buffer-modes %set-buffer-modes!)
  (visit-cursor %buffer-visit-cursor %set-buffer-visit-cursor!)
  (page %buffer-page %set-buffer-page!)
  (page-url %buffer-page-url %set-buffer-page-url!)
  (retired-page %buffer-retired-page %set-buffer-retired-page!))

;; ====== Building one ======

;; The value NAME must be, when a buffer slot takes it.  Two shapes are in play
;; and they are checked separately because their sentences differ: a text slot is
;; a string or `#f' (a URL before anyone asked for one, a title before the engine
;; reported one) and the engine name is a non-empty string that is never `#f'.
(define (check-text procedure name value)
  (unless (or (not value) (string? value))
    (refuse procedure "a buffer's ~a is a string or #f, not ~s" name value))
  value)

(define (check-load-state procedure value)
  (unless (memq value %load-states)
    (refuse procedure
            "~s is not a load state; the four are ~s"
            value
            %load-states))
  value)

;; The vocabulary lives in `(anansi engines)' because the transport and the
;; command kind ask the same question; this record only decides when a name may
;; be stored.
(define (check-engine procedure value)
  (unless (engine-name? value)
    (refuse procedure
            "a buffer's engine is one of ~s, not ~s"
            engine-names
            value))
  value)

(define (check-variables procedure value)
  (unless (and (list? value) (every pair? value))
    (refuse procedure "a buffer's variables are an alist, not ~s" value))
  value)

;; The modes a buffer has enabled are names, in enable order, with no repeat: the
;; mode values live in the session's registry, and a buffer that held one twice
;; would make composition apply its keymap twice for no reason.  The session
;; writes the list through `set-buffer-modes!' when a mode is enabled or disabled,
;; and mode composition reads it.
(define (check-modes procedure value)
  (unless (and (list? value) (every symbol? value))
    (refuse procedure "a buffer's modes are a list of mode names, not ~s" value))
  (unless (= (length value) (length (delete-duplicates value)))
    (refuse procedure "a buffer's modes name a mode twice: ~s" value))
  value)

(define* (make-buffer #:key (id #f)
                      (url #f)
                      (title #f)
                      (load-state 'unloaded)
                      (engine "chromium")
                      (variables '())
                      (modes '()))
  "Return a new buffer.

@var{id} is required: it is what the host records and what every message about
this buffer repeats, so a buffer without one is refused rather than built and
given a name later.  @code{mint-buffer-id} makes one from a number the caller
owns.

The rest default to a buffer that has been asked for nothing: no URL, no title,
the load state @code{unloaded}, the engine @code{\"chromium\"} and no variables.
@var{url} and @var{title} are strings or @code{#f}, @var{engine} is one of the
protocol's engine names (never a branch in the core: `switch-engine' changes the
slot, no code asks which engine it holds), @var{variables} is an alist, and
@var{modes} is the list of mode names the buffer has enabled (empty for a new
buffer; `enable-mode' fills it, M3-01).

There is no keyword for an engine view: since M1-01 the handle belongs to the
pane that shows this buffer (@code{window-view}), because one buffer may be shown
in more than one window and each pane needs a view of its own (Section 4.6).

The cursor into the visit tree is not a keyword: a new buffer has been nowhere
and reads @code{#f}, and the session writes the id of the visit it is on when it
navigates (@code{set-buffer-visit-cursor!}).

@example
(make-buffer #:id (mint-buffer-id 1))
@result{} a buffer with no URL and an empty variable list
@end example"
  (unless (and (string? id) (> (string-length id) 0))
    (refuse 'make-buffer "a buffer needs an id, and ~s is not one" id))
  (%make-buffer id
                (check-text 'make-buffer "url" url)
                (check-text 'make-buffer "title" title)
                (check-load-state 'make-buffer load-state)
                (check-engine 'make-buffer engine)
                (check-variables 'make-buffer variables)
                (check-modes 'make-buffer modes)
                #f
                #f
                #f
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

The id is what the host records when it creates a view for a pane showing this
buffer and what every message about this buffer repeats (@code{\"buffer\"} in
@code{view.create}), so it is the one part of a buffer that never changes.  It is
not an engine view handle: a buffer may have several panes showing it, each with
its own view (@code{window-view})."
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

@code{\"chromium\"} was the only engine M0 had; M1-05 makes the slot switchable,
and the name is still data and not a decision: no code in the core branches on
the result (Section 3.2).  An engine is added by adding an adapter and a
capability table."
  (%buffer-engine buffer))

(define (buffer-variables buffer)
  "Return @var{buffer}'s buffer-local variables as an alist.

The list is empty until something puts a variable in it; modes are what will
(M1), and this module only carries it so that the state has one home from the
start rather than being added to every caller later."
  (%buffer-variables buffer))

(define (buffer-modes buffer)
  "Return the names of the modes enabled on @var{buffer}, in enable order.

The names are symbols and the mode values live in the session's mode registry
(M3-01), so a buffer records *what* it has on and the session owns what a mode
is.  An empty list is a buffer with no modes -- every new buffer -- and the order
is the order they were enabled, which is the tie-break `compose-modes' reads for
two modes of equal priority.

The list is the buffer's own: read it, and enable or disable a mode with
`enable-mode' and `disable-mode', not by writing this list behind the session's
back."
  (%buffer-modes buffer))

(define (buffer-visit-cursor buffer)
  "Return @var{buffer}'s cursor into the session's visit tree, or @code{#f}.

The cursor is the id of the visit this buffer is on -- the node in
@code{session-history} that records the page -- and @code{#f} until the buffer's
first navigation.  It is an id and not a node: the tree owns its nodes (invariant
4, one writer per state), the buffer owns which of them this page is.  Back and
forward move the cursor; a reload, an engine switch or a crash recovery leave it
alone, because the visit is the same visit."
  (%buffer-visit-cursor buffer))

(define (buffer-page buffer)
  "Return the internal page @var{buffer} is showing, or @code{#f}.

@code{#f} is an ordinary page addressed by `buffer-url'; @code{start} is the
start page (M1-04) and @code{error} is the page shown after a load failed.  The
page is the buffer's state, not the pane's, because every pane showing this
buffer shows the same page."
  (%buffer-page buffer))

(define (buffer-page-url buffer)
  "Return the data URL the engine loads for @var{buffer}'s internal page.

It is @code{#f} when the buffer is on an ordinary page.  The URL is kept apart
from `buffer-url' so that a mode line names @code{anansi:start} or the URL
that failed rather than the percent-encoded document an engine is given."
  (%buffer-page-url buffer))

(define (buffer-retired-page buffer)
  "Return the internal document URL @var{buffer} retired after a recovery, or @code{#f}.

When a recovery navigation leaves the crash page (or the error page) behind, the
engine may still report a load or a URL for that document.  The URL is kept here
until the next navigation, so `apply-event!' can tell those reports from the
document the buffer is now waiting for."
  (%buffer-retired-page buffer))

;; ====== Writing one ======

;; A visit cursor is a node id -- a positive whole number -- or `#f' for a
;; buffer that has not navigated yet.  The tree is what decides whether the id
;; names a real visit; this slot only refuses a value that could never be one.
(define (check-visit-cursor value)
  (unless (or (not value) (and (integer? value) (> value 0)))
    (refuse 'set-buffer-visit-cursor!
            "a buffer's visit cursor is a visit id or #f, not ~s"
            value))
  value)

(define (set-buffer-visit-cursor! buffer cursor)
  "Set @var{buffer}'s cursor into the visit tree to @var{cursor}, and return it.

@var{cursor} is the id of the visit in the session's tree the buffer is on, or
@code{#f}.  The session writes it when it records a navigation (a new node's id),
when `back' or `forward' moves to another visit, and never when a load settles, a
reload starts, an engine is switched or a crashed renderer is restarted: those
are the same visit, and a cursor that moved for them would make the tree record
events the user never navigated.

This is the core writing its own state (invariant 4), not a public setting: a
mode reads the cursor through `buffer-visit-cursor' and changes where a buffer is
by running the command that navigates."
  (check-visit-cursor cursor)
  (%set-buffer-visit-cursor! buffer cursor)
  buffer)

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

(define (set-buffer-engine! buffer engine)
  "Set @var{buffer}'s engine to the protocol's engine name @var{engine}, and return it.

The caller is `switch-engine' (M1-05), which changes this slot only after every
pane has a view from the new engine, and changes the panes' handles in the same
commit: a buffer that named an engine while its panes still showed the old one
would make the mode line lie.  The other slots
are untouched -- the URL, title, load state, variables and page are what
switching engines is required to keep -- and the pane's view handle is the
session's to replace, because a view belongs to a pane and not to this record
(M1-01)."
  (check-engine 'set-buffer-engine! engine)
  (%set-buffer-engine! buffer engine)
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

(define* (buffer-variable buffer name #:optional default)
  "Return @var{buffer}'s variable @var{name}, or @var{default} when it has none.

A variable is one `(name . value)' entry of `buffer-variables', and a name is a
symbol.  The zoom a buffer's page is shown at and the search it is running live
here, and so does the state a mode keeps for one buffer (M3-08): the buffer is
where a per-page value belongs, because a tab switch must not lose it.
@var{default} is what a buffer that has never set the variable answers, so a
reader does not need a second `#f' test for \"never set\" and \"set to #f\"."
  (unless (buffer? buffer)
    (refuse 'buffer-variable "a variable is asked of a buffer, not ~s" buffer))
  (unless (symbol? name)
    (refuse 'buffer-variable "a buffer variable's name is a symbol, not ~s" name))
  (let ((entry (assq name (%buffer-variables buffer))))
    (if entry (cdr entry) default)))

(define (set-buffer-variable! buffer name value)
  "Set @var{buffer}'s variable @var{name} to @var{value} and return @var{buffer}.

This is the one-variable writer a mode uses for its per-buffer state (M3-08):
the entry is replaced in place and the order of the other variables is kept, so
two modes setting one variable cannot reorder a third's.  The whole-list writer,
`set-buffer-variables!', is what the session uses for the state it owns -- the
zoom, the search -- where replacing the list is the honest shape."
  (unless (buffer? buffer)
    (refuse 'set-buffer-variable! "a variable is set on a buffer, not ~s" buffer))
  (unless (symbol? name)
    (refuse 'set-buffer-variable!
            "a buffer variable's name is a symbol, not ~s"
            name))
  (%set-buffer-variables! buffer
                          (assq-set! (%buffer-variables buffer) name value))
  buffer)

(define (set-buffer-modes! buffer modes)
  "Set @var{buffer}'s enabled mode names to @var{modes}, and return @var{buffer}.

@var{modes} is a list of mode names -- symbols -- in the order they were
enabled, with no repeats.  This is the core writing its own state (invariant 4):
`enable-mode' and `disable-mode' are the only callers, and they are what run a
mode's callbacks and publish the composed keymap.  A mode author reads the list
with `buffer-modes' and changes which modes are on by calling those procedures."
  (check-modes 'set-buffer-modes! modes)
  (%set-buffer-modes! buffer modes)
  buffer)

(define (check-page page)
  (unless (memq page '(#f start error crash transcript))
    (refuse 'set-buffer-page!
            "a buffer's page is #f, start, error, crash or transcript, not ~s"
            page))
  page)

(define (set-buffer-page! buffer page page-url)
  "Set the internal page @var{buffer} shows and return @var{buffer}.

@var{page} is @code{#f} for an ordinary page, or @code{start}, @code{error},
@code{crash} or @code{transcript} for the pages the core renders from SXML
(M1-04, M1-07, M3-07, M3-09).  @var{page-url} is the
data URL the engine loads for it, or @code{#f} when there is no internal page.
The two are written together because one without the other is a buffer whose
mode line and whose engine disagree about what is being shown.

This is the core writing its own state: the session decides when a page is
shown, and a command that opens a URL clears it in the same step."
  (check-page page)
  (unless (or (not page-url) (string? page-url))
    (refuse 'set-buffer-page!
            "a buffer's page URL is a string or #f, not ~s"
            page-url))
  (unless (eq? (and page #t) (and page-url #t))
    (refuse 'set-buffer-page!
            "a buffer's page and page URL are written together: ~s and ~s"
            page
            page-url))
  (%set-buffer-page! buffer page)
  (%set-buffer-page-url! buffer page-url)
  buffer)

(define (set-buffer-retired-page! buffer url)
  "Set the internal document URL @var{buffer} retired, and return @var{buffer}.

@var{url} is the data URL of the internal page a recovery just left, or
@code{#f} when a new navigation supersedes it."
  (check-text 'set-buffer-retired-page! "retired page" url)
  (%set-buffer-retired-page! buffer url)
  buffer)
