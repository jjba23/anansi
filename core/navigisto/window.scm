;; navigisto -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; One window: a pane showing one buffer (README.org, Section 4.2).
;;
;; Section 4.2 gives the window three things -- the buffer it shows, its focus
;; and its scroll anchor -- and M1-01 adds a fourth: the engine view the pane is
;; drawn in.  That is deliberately less than a window manager: the split tree that
;; arranges several windows in one tab is a *frame* (`(navigisto frame)'), and
;; this module is what a frame arranges.
;;
;; *Why the view handle is here and not on the buffer (M1-01).*  A buffer may be
;; shown in more than one window (Section 4.6), and each pane needs its own engine
;; view -- one view cannot be drawn in two rectangles at once.  So the handle
;; `view.create' answers with belongs to the pane, the command that shows a pane
;; asks for it, and a buffer lives until its last window closes.  Until M1-01 the
;; handle sat on the buffer, because M0 had exactly one pane and the two
;; sentences meant the same thing.
;;
;; The three original slots are records of core state and not copies of the
;; host's: the pane's geometry, the scale and the GPU surface are the host's
;; business (invariant 4).  What the core keeps is what it can reason about --
;; which buffer the pane is showing, whether it is the focused one, where the
;; reading position is anchored and which view draws it -- so that a layout
;; change, a tab switch or a session restore can be answered without asking the
;; host.
;;
;; The scroll anchor is a number, not an event and not a scroll offset the host
;; reports: it is the vertical position, in CSS pixels, that the pane keeps when
;; it is resized or re-shown.  Scrolling itself never crosses into Lisp
;; (invariant 3), so the core learns an anchor when it asks or when a command
;; moves it, never once per wheel tick.
;;
;; Like `(navigisto buffer)', this module is a value and the procedures around
;; it: no socket, no file, no global, and a named `window-error' for every value
;; that cannot be a window rather than a record built broken.

(define-module (navigisto window)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (navigisto buffer)
  #:export (make-window
            window?
            window-buffer
            window-focus?
            window-scroll
            window-view
            set-window-buffer!
            set-window-focus!
            set-window-scroll!
            set-window-view!))

;; Raise a `window-error' naming the refusing procedure, the sentence and the
;; values it talks about, so a caller can catch a bad window with
;; `(catch 'window-error ...)' instead of catching everything.
(define (refuse procedure message . arguments)
  (apply scm-error 'window-error procedure message arguments (list #f)))

;; The window itself.  The record's field getters carry a `%' so that every
;; export below is a documented procedure of this module's own.
(define-record-type <window>
  (%make-window buffer focus scroll view)
  %window?
  (buffer %window-buffer %set-window-buffer!)
  (focus %window-focus %set-window-focus!)
  (scroll %window-scroll %set-window-scroll!)
  (view %window-view %set-window-view!))

(define (check-scroll value)
  (unless (and (integer? value) (>= value 0))
    (refuse 'make-window
            "a window's scroll anchor is a whole number of pixels, not ~s"
            value))
  value)

;; A view handle is a non-empty string or `#f', and never the empty string: an
;; empty handle is the kind of value that travels to the host and comes back as an
;; error about a view nobody created.
(define (check-view procedure value)
  (unless (or (not value) (and (string? value) (> (string-length value) 0)))
    (refuse procedure
            "a window's view is a non-empty handle or #f, not ~s"
            value))
  value)

(define* (make-window #:key (buffer #f) (focus #t) (scroll 0) (view #f))
  "Return a new window, a pane showing @var{buffer}.

@var{buffer} is a buffer or @code{#f}: a pane with no buffer is what a frame has
before the first page is opened, and refusing it would make the empty case
special in every caller.

@var{focus} says whether this is the frame's focused window.  It defaults to
@code{#t} because the window a frame is built with is the one the user can type
into; a window a split creates is made with @code{#:focus #f}, because a frame
has exactly one focused window and the split keeps focus where it was.

@var{scroll} is the scroll anchor: the vertical position, in whole CSS pixels, a
pane keeps when it is resized or re-shown, with @code{0} at the top.  Scrolling
does not cross into Lisp (invariant 3), so this is where the core remembers a
position it was told, not a stream of wheel events.

@var{view} is the engine view handle @code{view.create} answered with, or
@code{#f} before the host has answered.  It belongs to the pane and not to the
buffer, because one buffer may be shown in several windows and each pane needs a
view of its own (Section 4.6).

@example
(make-window #:buffer (make-buffer #:id \"b1\"))
@result{} a focused window showing that buffer, anchored at the top, with no view
@end example"
  (unless (or (not buffer) (buffer? buffer))
    (refuse 'make-window "a window shows a buffer or nothing, not ~s" buffer))
  (%make-window buffer focus (check-scroll scroll) (check-view 'make-window view)))

(define (window? value)
  "Return @code{#t} when @var{value} is a window.

A window is what @code{make-window} returns and what a frame arranges; nothing
else in the core is one.  This is the predicate to write before reading a value a
caller handed over."
  (%window? value))

(define (window-buffer window)
  "Return the buffer @var{window} shows, or @code{#f} when it shows none.

One buffer may be shown in more than one window (Section 4.6), so this is a
reference to the buffer itself and not a copy: closing the window leaves the
buffer alone, and the buffer lives until its last window closes."
  (%window-buffer window))

(define (window-focus? window)
  "Return @code{#t} when @var{window} is the focused window of its frame.

Focus is core state: the host forwards a keystroke on the fast path without
asking (invariant 3), and the core is what decides which pane a *command* applies
to.  A frame has exactly one focused window, and `C-x o' is the key that moves it."
  (%window-focus window))

(define (window-scroll window)
  "Return @var{window}'s scroll anchor, in whole CSS pixels.

@code{0} is the top of the page.  It is a position the core remembers so that a
layout change or a session restore can put the reading position back, and not a
live scroll offset: the wheel goes to the engine and never through here."
  (%window-scroll window))

(define (window-view window)
  "Return the engine view handle that draws @var{window}, or @code{#f}.

@code{#f} means the host has not answered @code{view.create} for this pane yet.
The handle belongs to the pane and not to the buffer it shows: a buffer may be
shown in more than one window (Section 4.6) and each pane needs a view of its own,
so two windows on one buffer hold two different handles, and a window that is
pointed at another buffer needs a view for that one.

The handle is opaque: the core stores it and repeats it in every message about
that view, and never interprets it.  A view the host loses in an engine crash is
replaced without the pane or its buffer noticing (Section 6.5)."
  (%window-view window))

(define (set-window-buffer! window buffer)
  "Make @var{window} show @var{buffer} (a buffer or @code{#f}) and return it.

This is the core saying what a pane shows, not the host reporting it: a switch
that destroys nothing -- the old buffer keeps its state and its other windows
(Section 4.6) -- is a matter of pointing the pane elsewhere."
  (unless (or (not buffer) (buffer? buffer))
    (refuse 'set-window-buffer! "a window shows a buffer or nothing, not ~s" buffer))
  (%set-window-buffer! window buffer)
  window)

(define (set-window-focus! window focus)
  "Set whether @var{window} is the focused window and return @var{window}.

@var{focus} is a boolean.  Moving focus deliberately unfocuses another window
first: the core owns the frame's focus, the host only shows what it is told
(Section 5.4)."
  (unless (boolean? focus)
    (refuse 'set-window-focus! "focus is #t or #f, not ~s" focus))
  (%set-window-focus! window focus)
  window)

(define (set-window-scroll! window scroll)
  "Set @var{window}'s scroll anchor to @var{scroll} and return @var{window}.

@var{scroll} is a whole number of CSS pixels, at least @code{0}.  The host clamps
what the page can actually scroll and reports geometry as its own state; this is
the core's record of the position it wants to keep."
  (check-scroll scroll)
  (%set-window-scroll! window scroll)
  window)

(define (set-window-view! window view)
  "Set the engine view handle of @var{window} to @var{view} and return the window.

@var{view} is what a successful @code{view.create} answered with, or @code{#f} to
say the pane has no view again -- an engine crash, an unloaded tab (Section 4.6).
It is a non-empty handle or @code{#f}, never an empty string, for the reason
`make-window' gives.

This writes the pane and not the buffer it shows: the buffer is content and keeps
its own state, and the view is what draws that content in this one rectangle."
  (check-view 'set-window-view! view)
  (%set-window-view! window view)
  window)
