;; navigisto -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The session: the state one core owns while it is running, and the commands the
;; core has to have (README.org, Section 4.2; tasks M0-07 and M1-01).
;;
;; A session is the current buffer, the frame of windows it is shown in, the
;; command registry and the counter that mints buffer ids.  It exists as a module
;; of its own -- and not inside `(navigisto buffer)' -- because the commands need
;; the connection *and* the browser state, and a buffer module that owned the
;; transport would be a value type that cannot be tested without a socket.
;; Buffers, windows, frames and commands therefore stay pure, and everything that
;; has to *ask the host* is in one file a reader can find.
;;
;; *Why the transport is injected.*  `make-session' takes the things a command
;; needs from the host -- a way to request, a way to close, a way to send an event
;; and a way to ask a user -- as procedures, and `main' hands it `ipc-request',
;; `ipc-close' and `ipc-send' over the connection it owns.  The reason is the
;; module graph: `(navigisto ipc)' imports `(navigisto api)' for the version string
;; in the handshake, so a session that imported the transport could not be imported
;; by the API a user reads -- Guile will not compile a cycle.  Injecting the
;; capabilities is not a test seam invented for a task; it is what keeps the stable
;; surface loadable without a socket, and it happens to make the command path
;; testable without one too.
;;
;; *`#:send` is the fourth capability, and it is what M1-01 needs.*  A
;; request has an answer the core must not lose; a `view.show` or a `view.focus`
;; has none -- it is the core telling the host where a view sits and whether the
;; keyboard belongs to it, and the newest one wins (Section 5.3).  So the session
;; takes a `#:send' procedure called with one association list message, exactly as
;; `ipc-send' takes one, and a core built without it refuses a command that has to
;; tell the host the layout or the focus *by name* -- the same way a core without a
;; prompt refuses a command that has to ask a question.  The refusal names the
;; event it could not send, because "this core cannot do that" is not an answer a
;; reader can act on.
;;
;; *`#:prompt` is the third, and it is what M1-02 needed.*  A command reached from
;; `M-x` is one whose arguments have to be *asked for*, and asking is the prompt's
;; job (M2-01) -- so the session takes a `#:prompt` procedure exactly as it takes
;; `#:request` and `#:close`, and `call-interactively` is the one procedure that
;; uses it: it looks the command up by name, asks for one answer per entry of the
;; command's interactive spec, checks each answer against its kind, and dispatches
;; with the answers as arguments.
;;
;; *`quit-session', not `quit'.*  The command is named `quit' -- that is what
;; `M-x' lists and what a key binding stores -- but the procedure is called
;; `quit-session', because `(guile)' already binds `quit' and a module that
;; exports a binding of that name makes every importer shadow the interpreter's
;; own exit path.  The name of the command is data; the name of the procedure is a
;; fact about Guile.  The API publishes it under the same name for the same
;; reason.
;;
;; *What the session deliberately does not build.*  There is no event loop (M0-09+
;; owns the loop over the socket, the REPL socket and timers), no chrome (M0-08
;; draws the mode line, from the line `(navigisto frame)' composes), no prompt
;; buffer (M2-01 owns it; M1-02 added the capability), no tabs (M1-09 owns the
;; forest a frame is one of) and no visit tree (M1-08).  Nothing here is on a timer
;; and nothing here reads input: a command runs when somebody calls it, and
;; `open-url', `reload', `stop' and the three layout commands are the ones that
;; produce the message sequences the milestones ask for.
;;
;; Nothing here names an OS, a path or an environment variable, and nothing here
;; opens a socket: the session is browser policy, and the transport is somebody
;; else's (invariant 12).

(define-module (navigisto session)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-1)
  #:use-module (navigisto buffer)
  #:use-module (navigisto window)
  #:use-module (navigisto frame)
  #:use-module (navigisto command)
  #:export (make-session
            session?
            session-buffer
            session-window
            session-frame
            session-registry
            session-command
            session-dispatch
            call-interactively
            open-url
            reload
            stop
            quit-session
            split-window-below
            split-window-right
            other-window
            resize-frame!))

;; The engine every buffer of M0-07 asks for.  It is the schema's enum member
;; (`$defs.engine') and it is one constant on purpose: the core has no engine
;; branch (Section 3.2), and the command that switches a buffer's engine is
;; M1-05.
(define %engine
  "chromium")

;; The protocol's method names, spelled once each.  They are the closed
;; vocabulary of `protocol/schema.json' `$defs.methodName'; a typo here would be
;; answered with `unknown-method' by a correct host, which is a slow way to find
;; out that a string was misspelled.
(define %view-create
  "view.create")

(define %view-command
  "view.command")

;; The two events the core *sends* (Section 5.3).  They are here, next to the
;; methods, for the same reason: one spelling each, in the closed vocabulary of
;; `$defs.event`.  `view.show` replaces a view's rectangle and a second one is a
;; resize; `view.focus` says which view the keyboard belongs to, and both the view
;; gaining focus and the one losing it are told.
(define %view-show
  "view.show")

(define %view-focus
  "view.focus")

(define %quit
  "quit")

;; Raise a failure with one of the core's two keys: `session-error' for the
;; session itself (a procedure that is not one, a host answer that is not a view
;; handle) and `command-error' for everything about a command, which is the key
;; `(navigisto command)' raises for a definition.  A caller that switches on
;; `command-error' catches both the command the registry refused to hold and the
;; call the dispatcher or the command refused to make.
(define (refuse kind procedure message . arguments)
  (apply scm-error kind procedure message arguments (list #f)))

(define (refuse-session procedure message . arguments)
  (apply refuse 'session-error procedure message arguments))

(define (refuse-command procedure message . arguments)
  (apply refuse 'command-error procedure message arguments))

;; ====== The record ======

;; One session: the four capabilities it asks through and tells through, the
;; registry it dispatches against, the current buffer (`#f' until something is
;; opened), the one frame this session shows (never `#f': a core with no layout
;; has nowhere to put a page), and the number the next buffer id is minted from.
;;
;; The counter lives here because it is state, and state belongs to whoever owns
;; the session. A `(navigisto buffer)' that counted ids in a module-level variable
;; would make every test's ids depend on the tests that ran before it.
(define-record-type <session>
  (%make-session request close prompt send registry buffer frame next-id)
  %session?
  (request %session-request)
  (close %session-close)
  (prompt %session-prompt)
  (send %session-send)
  (registry %session-registry)
  (buffer %session-buffer %set-session-buffer!)
  (frame %session-frame)
  (next-id %session-next-id %set-session-next-id!))

;; What each capability of a session is called with, in the words of the refusal
;; a caller that handed over something that is not a procedure reads.  A table
;; rather than an `if' chain, because every capability a later task adds would
;; otherwise have to guess where in the chain it belongs.
(define %capability-shapes
  '((request . "a method and its parameters")
    (close . "nothing")
    (prompt . "an argument name, an argument kind and the text to ask with")
    (send . "one association list message")))

(define (check-procedure procedure name value)
  (unless (procedure? value)
    (refuse-session procedure
                    "the session's ~a is a procedure taking ~a, not ~s"
                    name
                    (cdr (assq name %capability-shapes))
                    value))
  value)

;; ====== Building one ======

(define* (make-session #:key (request #f) (close #f) (prompt #f) (send #f))
  "Return a session, with the commands of the core registered in it.

@var{request} is the procedure the session asks the host through: it is called
as @code{(@var{request} METHOD PARAMS)} and returns the value of the host's
response, exactly as `ipc-request' does.  @var{close} takes no arguments and
closes the connection, exactly as `ipc-close' does.  They are arguments rather
than a connection so that this module does not depend on the transport, and so
that a caller can hand it the real ones (`main' does) or a pair that answers
from a script.

@var{send} is the procedure the session *tells* the host through: it is called
with one association list message -- @code{((\"event\" . \"view.show\") ...)} --
exactly as `ipc-send' takes one, and it answers nothing.  It is what the layout
and focus commands use, because their messages have no answer to lose.  @code{#f}
-- the default -- means this core cannot tell the host where a view sits or which
one has the keyboard, so `open-url', the two splits and `other-window' refuse by
name, naming the event they could not send, instead of silently laying out panes
the user cannot see.

@var{prompt} is the procedure the session asks a *user* through: it is called as
@code{(@var{prompt} NAME KIND TEXT)}, where @var{NAME} is the argument's name,
@var{KIND} one of @code{argument-kinds} and @var{TEXT} the words a prompt shows
(@code{\"URL\"}), and it returns the answer.  It is what `call-interactively'
reads a command's arguments with, and it is a capability for the same reason
@var{request} is: the prompt buffer of M2-01 is the real one, and a test hands
over a procedure that answers from a list.  @code{#f} -- the default -- means
this core has no prompt, so a command that asks for an argument cannot run
here yet, and `call-interactively' says so by name instead of guessing.

The session starts with no buffer -- a core that has not navigated yet has
nothing to show -- and with one frame holding one empty window, which is the pane
the first URL opens in.  It is filled with @code{open-url}, @code{reload},
@code{stop}, @code{quit} and the three layout commands, and the next buffer id is
at 1.  The start buffer, with its own URL and title, is M1-04's.

@example
(make-session #:request (lambda (method params) (ipc-request connection method params))
              #:send (lambda (message) (ipc-send connection message))
              #:close (lambda () (ipc-close connection))
              #:prompt (lambda (name kind text) (read-a-URL-from-the-prompt text)))
@end example"
  (check-procedure 'make-session 'request request)
  (check-procedure 'make-session 'close close)
  (when prompt (check-procedure 'make-session 'prompt prompt))
  (when send (check-procedure 'make-session 'send send))
  (let ((session (%make-session request close prompt send
                                (make-command-registry) #f
                                (make-frame #:window (make-window))
                                1)))
    (register-built-in-commands! session)
    session))

;; The commands the core ships, in the order `M-x' lists them.  Each one is an
;; ordinary command: a name, an argument spec, a docstring, an interactive spec
;; and an implementation, and each is registered through the same
;; `define-command' a mode will use, so neither the docs rule nor the
;; interactive rule has an exception for the core's own commands.
;;
;; `open-url' asks for a URL, and `reload', `stop' and the three layout commands
;; ask for nothing, which is exactly what their interactive specs say; they still
;; carry `#:interactive '()` and not the default, because the difference is
;; whether `M-x' can reach them at all (Section 4.9, item 4).
(define (register-built-in-commands! session)
  (let ((registry (session-registry session)))
    (define-command registry 'open-url '(url)
                    "Open URL in the focused window, creating its buffer and view."
                    open-url
                    #:interactive '(url))
    (define-command registry 'reload '()
                    "Load the focused window's URL again, replacing the page it shows."
                    reload
                    #:interactive '())
    (define-command registry 'stop '()
                    "Stop the load in the focused window, if it is loading."
                    stop
                    #:interactive '())
    (define-command registry 'quit '()
                    "Ask the host to shut down and close the connection."
                    quit-session
                    #:interactive '())
    (define-command registry 'split-window-below '()
                    "Split the focused pane, showing its buffer below it."
                    split-window-below
                    #:interactive '())
    (define-command registry 'split-window-right '()
                    "Split the focused pane, showing its buffer to its right."
                    split-window-right
                    #:interactive '())
    (define-command registry 'other-window '()
                    "Move focus to the next pane of this frame, wrapping."
                    other-window
                    #:interactive '())
    session))

(define (session? value)
  "Return @code{#t} when @var{value} is a session.

A session is what @code{make-session} returns and what every procedure in this
module takes; nothing else in the core is one."
  (%session? value))

(define (session-buffer session)
  "Return the buffer @var{session} is currently showing, or @code{#f}.

@code{#f} is a core that has not navigated yet: the session starts empty and
`open-url' is what creates the first buffer.  The current buffer is the one
commands apply to and the one M0-08's mode line will describe."
  (%session-buffer session))

(define (session-window session)
  "Return the focused window of @var{session}'s frame.

A session always has a window: it starts with one frame holding one empty window,
and a split adds panes to that frame rather than replacing it.  So the answer is
never @code{#f} for a session `make-session' built -- the window shows @code{#f}
until the first URL is opened -- and this is the pane `open-url' points at and the
pane a command applies to, because it is the focused one.

@example
(window-buffer (session-window session))
@result{} #<buffer b1>
@end example"
  (frame-focus (%session-frame session)))

(define (session-frame session)
  "Return the frame @var{session} shows, the split tree of its windows.

A session holds one frame: the tab that holds several frames is M1-09, and the
workspace above it comes later.  The frame is where a caller reads the layout
(`frame-layout'), the windows in reading order (`frame-windows') and the mode line
of one pane (`frame-mode-line'); writing it is what the split commands and
`resize-frame!' do."
  (%session-frame session))

(define (session-registry session)
  "Return the command registry @var{session} dispatches against.

The registry is a value the session owns: `M-x' reads
`command-registry-commands' and `command-registry-completions' from it,
`describe-command' describes what it holds, and a mode will add to it with
`define-command'.  It holds the core's own commands -- @code{open-url},
@code{reload}, @code{stop}, @code{quit}, @code{split-window-below},
@code{split-window-right} and @code{other-window} -- and nothing else."
  (%session-registry session))

;; ====== Dispatching by name ======

(define (session-command session name)
  "Return the command @var{session} knows as @var{name}, or @code{#f}.

The name is a symbol: @code{'open-url}, @code{'quit}.  A lookup that answers
@code{#f} is not an error -- completion asks about names all the time -- so the
refusal for an unknown name lives in `session-dispatch', which is the caller that
promised to run something."
  (command-registry-ref (session-registry session) name))

(define (session-dispatch session name arguments)
  "Run the command @var{session} knows as @var{name} with @var{arguments}.

@var{name} is a symbol and @var{arguments} is the list the command's argument
spec promises, so @code{(session-dispatch session 'open-url (list url))} is one
argument and @code{(session-dispatch session 'quit '())} is none.  The
implementation is applied to the session and then those arguments, and its value
is returned.

This is what a key binding calls, and the second half of what `M-x' does:
`call-interactively' decides *what* the arguments are by asking, and this decides
who runs.  An unknown name, or an argument count that is not the command's spec,
raises `command-error' with a sentence naming the command -- a command that
silently ignored its arguments would be a command whose test proves nothing.

@example
(session-dispatch session 'open-url (list \"https://example.org/\"))
@end example"
  (let ((command (session-command session name)))
    (unless command
      (refuse-command 'session-dispatch "there is no command named ~s" name))
    (let ((spec (command-arguments command)))
      (unless (= (length spec) (length arguments))
        (refuse-command 'session-dispatch
                        "the command ~s takes ~a argument~a and was given ~a"
                        name
                        (length spec)
                        (if (= 1 (length spec)) "" "s")
                        (length arguments))))
    (apply (command-implementation command) session arguments)))

;; ====== Dispatching the way M-x does ======

;; Ask the user one question, through the capability the session was given, and
;; check the answer against the kind of the question.  Two refusals, both by
;; name: a core with no prompt cannot ask (which is every core until M2-01's
;; prompt buffer lands, and a test passes one), and an answer that is not of the
;; kind the command asked for is refused here rather than one frame deeper, where
;; the sentence would be about a URL instead of about the question.
(define (ask-argument session command kind name)
  (let ((prompt (%session-prompt session)))
    (unless prompt
      (refuse-command
       'call-interactively
       (string-append "the command ~s asks for a ~a and this core has no prompt "
                      "to ask with: pass #:prompt to make-session, or wait for "
                      "the prompt buffer of M2-01")
       (command-name command)
       (argument-kind-prompt kind)))
    (let ((value (prompt name kind (argument-kind-prompt kind))))
      (unless (argument-value-valid? kind value)
        (refuse-command 'call-interactively
                        "the ~a read for the command ~s is not one: ~s"
                        (argument-kind-prompt kind)
                        (command-name command)
                        value))
      value)))

(define (call-interactively session name)
  "Run the command @var{session} knows as @var{name}, reading its arguments.

This is `M-x`: give it a name -- what completion answered, what a key binding
stores -- and it asks for whatever the command's interactive spec says it needs,
then dispatches with the answers.  @code{(call-interactively session 'open-url)}
asks one question through the session's @code{#:prompt} capability, checks that
the answer is a URL, and runs `open-url' with it, so the command that runs is the
one `session-dispatch' runs and the messages on the wire are the same ones.

Three refusals, each naming what M-x cannot do:

- an unknown name, which is completion's bug rather than the user's -- a name
  that never reached the registry cannot be described either;
- a command with no interactive spec (@code{#f}), which was defined for the REPL
  or for another command and is not reachable from `M-x' at all;
- a core with no prompt, for a command that has an argument to ask for.

A command with an empty interactive spec -- @code{quit} -- asks nothing and runs
at once, which is why the empty spec and @code{#f} are different values and not
both \"no spec\".

@example
(call-interactively session 'open-url)
@result{} #<buffer b3>
@end example"
  (let ((command (session-command session name)))
    (unless command
      (refuse-command 'call-interactively "there is no command named ~s" name))
    (let ((interactive (command-interactive-spec command))
          (spec (command-arguments command)))
      (unless interactive
        (refuse-command
         'call-interactively
         (string-append "the command ~s is not interactive: it has no "
                        "interactive spec, so M-x cannot run it")
         name))
      (let loop ((kinds interactive) (names spec) (answers '()))
        (if (null? kinds)
          (session-dispatch session name (reverse answers))
          (loop (cdr kinds)
                (cdr names)
                (cons (ask-argument session command (car kinds) (car names))
                      answers)))))))

;; ====== Asking and telling ======

;; Ask the host one question and return its answer's value: a request, with a
;; reply the core must not lose.
(define (ask session method params)
  ((%session-request session) method params))

;; The session's way of telling the host something, or a refusal naming the
;; procedure that needed it and the event it could not send.
;;
;; A core built without `#:send` cannot show a layout or move focus, so it says
;; so by name -- the same shape as the no-prompt refusal of M1-02 -- instead of
;; laying out panes nobody will ever see.  The kind is the caller's: a command
;; refuses with `command-error' and a session procedure with `session-error'.
(define (require-send session kind procedure event)
  (or (%session-send session)
    (refuse kind procedure
            (string-append "~a has to tell the host where the views go with ~a, "
                           "and this core has no way to send events: pass "
                           "#:send to make-session")
            procedure
            event)))

;; Send one core-to-host event, having first checked that this core has a way to.
(define (send-event! session kind procedure event message)
  ((require-send session kind procedure event) message))

;; The rectangle WINDOW occupies in the session's frame, as the list
;; `frame-layout' answered with, without the window in front of it.
;;
;; The frame answers where every pane goes and this is the lookup of one of those
;; answers: the session sends one `view.show' per window it is asked about, and
;; the frame is the only thing that knows the numbers.
(define (window-rect session window)
  (let ((entry (find (lambda (leaf) (eq? (car leaf) window))
                     (frame-layout (%session-frame session)))))
    (unless entry
      (refuse-session 'window-rect
                      "~s is not a window of this session's frame"
                      window))
    (cdr entry)))

;; Tell the host where WINDOW's view sits, as the protocol's `view.show`: the
;; view handle and its rectangle as a JSON array of four whole pixels.  A second
;; one for the same view is a resize, which is exactly what it is after a split or
;; a `resize-frame!'.
(define (show-window! session kind procedure window)
  (send-event! session kind procedure %view-show
               (list (cons "event" %view-show)
                     (cons "view" (window-view window))
                     (cons "rect" (list->vector (window-rect session window))))))

;; Tell the host whether WINDOW's view has the keyboard.  A pane with no view has
;; nothing to focus: the host has never heard of it, and inventing a handle here
;; would be a message about a view nobody created.
(define (focus-window! session kind procedure window focused)
  (unless (window-view window)
    (refuse kind procedure
            "the window ~s has no view, so there is nothing to focus on the host"
            window))
  (send-event! session kind procedure %view-focus
               (list (cons "event" %view-focus)
                     (cons "view" (window-view window))
                     (cons "focused" focused))))

;; ====== The buffer and its view ======

;; Mint the next buffer id and remember the buffer as the current one.
;;
;; The pane is already there -- the session starts with one -- so a new buffer no
;; longer brings a window with it: `open-url' points the focused pane at this
;; buffer, and a buffer nobody shows has no mode line and no view until that
;; happens.
(define (new-buffer! session)
  (let ((buffer (make-buffer #:id (mint-buffer-id (%session-next-id session))
                             #:engine %engine)))
    (%set-session-next-id! session (+ 1 (%session-next-id session)))
    (%set-session-buffer! session buffer)
    buffer))

;; The view handle of WINDOW, asking the host for one when it has none.
;;
;; The handle belongs to the pane and not to the buffer (M1-01): a second window
;; on the same buffer asks for a second view, because one view cannot be drawn in
;; two rectangles.  A window that already has a handle reuses it -- the same page
;; in the same pane keeps the view it was given -- and a view the host lost in an
;; engine crash is replaced when the window is told to forget it (Section 6.5).
(define (ensure-window-view! session procedure window buffer)
  (or (window-view window)
    (let* ((value (ask session
                       %view-create
                       (list (cons "buffer" (buffer-id buffer))
                             (cons "engine" (buffer-engine buffer)))))
           (view (and (list? value) (assoc-ref value "view"))))
      (unless (and (string? view) (> (string-length view) 0))
        (refuse-session procedure
                        "view.create answered ~s, which is not a view handle"
                        value))
      (set-window-view! window view)
      view)))

;; ====== Opening a URL ======

(define (open-url session url)
  "Open URL in the focused window, creating its buffer and view.

This is the @code{open-url} command.  It takes one argument, the URL, and it is
what M0-07's exit criteria name: a Scheme command that opens a URL on a real
engine.  The URL is sent verbatim -- canonicalisation is araneola's job
(Section 4.5), and a core that rewrote URLs would be an authority the engine
already is.

What it sends, in this order, is the message sequence the milestones ask for.
First @code{view.create}, with the buffer's id and the engine's name, once per
*window*: its answer is the view handle, which is stored in the pane before
anything else is said to that view.  Then @code{view.show}, with that handle and
the rectangle the pane occupies in the frame -- a view the host has created but
been told nothing about is a view nobody can see.  Then @code{view.focus}, so the
host knows this pane is the one the keyboard belongs to.  Then
@code{view.command} with the command @code{navigate} and the argument
@code{\"url\"} -- a command's own arguments travel under @code{arguments} so that
each one is validated against its own schema (Section 5.3).  A window that
already has a view reuses it: the same page in the same pane keeps the view it
was given.

The buffer is created if the session has none, and the focused window is pointed
at it: that is the one pane a command applies to, and a second window on the same
page is what a split is for.  The load state becomes @code{started}: the core has
asked for a load, and what the engine makes of it arrives as a
@code{view.load-changed} event that M0-08 applies.  Nothing is drawn here -- the
mode line is chrome, and `(navigisto frame)' composes its text.

The buffer is returned.  A failure to talk to the host propagates as the
transport's `ipc-error', because a command that swallowed an engine's refusal
would leave the mode line saying a page was loading forever.  A core with no
@code{#:send} refuses before it creates anything, because a view it cannot place
is a request that bought nothing."
  (unless (and (string? url) (> (string-length url) 0))
    (refuse-command 'open-url "open-url needs a URL to open, not ~s" url))
  (require-send session 'command-error 'open-url %view-show)
  (let ((buffer (or (session-buffer session) (new-buffer! session)))
        (window (session-window session)))
    (set-buffer-url! buffer url)
    (set-window-buffer! window buffer)
    (let ((view (ensure-window-view! session 'open-url window buffer)))
      (show-window! session 'command-error 'open-url window)
      (focus-window! session
                     'command-error
                     'open-url
                     window
                     (window-focus? window))
      (ask session
           %view-command
           (list (cons "view" view)
                 (cons "command" "navigate")
                 (cons "arguments" (list (cons "url" url))))))
    (set-buffer-load-state! buffer 'started)
    buffer))

;; ====== Reloading the page (M1-04) ======

(define (reload session)
  "Reload the page in the focused window, asking the engine for it again.

This is the @code{reload} command.  It sends @code{view.command} @code{reload}
for the focused window's view; the engine reloads the page it is already showing,
so the page keeps its history, form state and scroll position as the engine
defines them, and the core does not navigate to the URL it happens to hold.  The
buffer's URL is still checked because a window with no page has nothing to
reload, and the browser's history remains its visit tree (M1-08), not the
engine's back/forward list.

A session that has never opened a page has nothing to reload, a window whose
buffer has no URL says so by name instead of asking the engine to reload
@code{#f}, and a window whose view is gone says so rather than creating one
without placing it.  The buffer is returned, as @code{open-url} returns it."
  (let* ((window (session-window session))
         (buffer (window-buffer window)))
    (unless buffer
      (refuse-command
       'reload
       (string-append "the command reload has nothing to reload: the focused "
                      "window is not showing a page")))
    (let ((url (buffer-url buffer)))
      (unless (and (string? url) (> (string-length url) 0))
        (refuse-command
         'reload
         "the command reload has nothing to reload: the buffer ~s has no URL"
         (buffer-id buffer)))
      (let ((view (window-view window)))
        (unless view
          (refuse-command
           'reload
           (string-append "the command reload has nothing to reload: the focused "
                          "window has no view")))
        (ask session
             %view-command
             (list (cons "view" view)
                   (cons "command" "reload")
                   (cons "arguments" '())))
        (set-buffer-load-state! buffer 'started)
        buffer))))

;; ====== Stopping a load (M1-04) ======

(define (stop session)
  "Stop the load in the focused window, if one is running.

This is the @code{stop} command.  It sends @code{view.command} @code{stop} for
the focused window's view; the engine cancels the load it is already running and
reports the load's end as it always does.  The command sends no URL and keeps the
buffer's URL and title: whatever the engine has painted is still the page, and
the browser's history remains the visit tree (M1-08), not the engine's own
back/forward list.

Stopping a view that is not loading is not an error -- there is simply nothing to
cancel -- but a window with no buffer or no view says so by name, because there is
no engine view to address the command to.  The buffer is returned, as
@code{open-url} and @code{reload} return theirs."
  (let* ((window (session-window session))
         (buffer (window-buffer window)))
    (unless buffer
      (refuse-command
       'stop
       (string-append "the command stop has nothing to stop: the focused "
                      "window is not showing a page")))
    (let ((view (window-view window)))
      (unless view
        (refuse-command
         'stop
         (string-append "the command stop has nothing to stop: the focused "
                        "window has no view")))
      (ask session
           %view-command
           (list (cons "view" view)
                 (cons "command" "stop")
                 (cons "arguments" '())))
      buffer)))

;; ====== Splitting a frame (M1-01) ======

;; The two split commands differ in one word, so they share one body: check that
;; this core can say where views go, that the focused pane has something to show,
;; split it, give the new pane a view of the same buffer, and then tell the host
;; about *both* panes -- their new rectangles and who has the keyboard.
;;
;; The order is the point, and a test asserts it.  The capability is asked for
;; first, so a core that cannot show a split says that rather than talking about
;; buffers.  The `view.create' for the new pane comes before any rectangle,
;; because a rectangle names a view.  Both `view.show' events come before both
;; `view.focus' events, because the host places the panes it has and then decides
;; which one the keyboard is in.  A pane that shows a buffer *shows the page the
;; buffer is on*, so a new view of a buffer that already has a URL is navigated to
;; it: a view that was created and placed but never told the URL would be an empty
;; rectangle pretending to be a split.  And focus stays on the original pane:
;; `C-x 2' is "look at this page twice", not "move me to the new one".
(define (split-window! session command split!)
  (require-send session 'command-error command %view-show)
  (let* ((frame (session-frame session))
         (window (frame-focus frame))
         (buffer (window-buffer window)))
    (unless buffer
      (refuse-command
       command
       (string-append "the command ~s has nothing to split yet: the focused "
                      "window is not showing a buffer")
       command))
    (let ((new (split! frame)))
      (ensure-window-view! session command new buffer)
      (for-each (lambda (leaf) (show-window! session 'command-error command leaf))
                (frame-windows frame))
      (when (buffer-url buffer)
        (ask session
             %view-command
             (list (cons "view" (window-view new))
                   (cons "command" "navigate")
                   (cons "arguments" (list (cons "url" (buffer-url buffer))))))
        (set-buffer-load-state! buffer 'started))
      (for-each (lambda (leaf)
                  (focus-window! session
                                 'command-error
                                 command
                                 leaf
                                 (eq? leaf window)))
                (frame-windows frame))
      new)))

(define (split-window-below session)
  "Split the focused pane, showing its buffer below it.

This is `C-x 2' (Section 4.2, M1-01).  The focused window keeps its place at the
top and stays focused; the new pane below it shows the same buffer, and the two
`view.show' events are what makes both engines resize.  The new window is
returned."
  (split-window! session 'split-window-below frame-split-below!))

(define (split-window-right session)
  "Split the focused pane, showing its buffer to its right.

This is `C-x 3`, the horizontal twin of `split-window-below': the focused window
keeps the left half and stays focused, and the new pane shows the same buffer
beside it.  The new window is returned."
  (split-window! session 'split-window-right frame-split-right!))

;; ====== Moving between the panes (M1-01) ======

(define (other-window session)
  "Move focus to the next pane of this frame, wrapping.

This is `C-x o' (Section 5.4, M1-01).  Focus is core state, so the core moves it
first and then tells the host twice: @code{view.focus} with @code{#f} for the
pane that lost the keyboard and @code{view.focus} with @code{#t} for the one that
gained it.  Both are told on purpose -- a host that hears only about the gaining
view would have to infer which one gave focus up (Section 5.3).

The order is `frame-windows' order -- the pane below, or to the right -- and the
last wraps to the first.  A frame with one pane has nowhere to move, so nothing is
sent and that window is returned."
  (require-send session 'command-error 'other-window %view-focus)
  (let* ((frame (session-frame session))
         (old (frame-focus frame))
         (new (frame-other-window! frame)))
    (unless (eq? old new)
      (focus-window! session 'command-error 'other-window old #f)
      (focus-window! session 'command-error 'other-window new #t))
    new))

;; ====== Resizing the frame (M1-01) ======

(define (resize-frame! session width height)
  "Make @var{session}'s frame @var{width} by @var{height} pixels and tell the host.

The size is core state -- the core laid the frame out, so the core is what knows
the new rectangles -- and every window that has a view is told with one
`view.show'.  That is the message that reaches both engines when the window the
user dragged belongs to two panes: a second `view.show' for a view *is* a resize
(Section 5.3), so there is nothing else to send.

This is a procedure and not a command: the size arrives from the host's window
manager, not from a keystroke, and the event loop that will carry it is M0-09's.
The frame is returned, so a caller can read the new layout at once."
  (require-send session 'session-error 'resize-frame! %view-show)
  (let ((frame (session-frame session)))
    (set-frame-size! frame width height)
    (for-each (lambda (window)
                (when (window-view window)
                  (show-window! session 'session-error 'resize-frame! window)))
              (frame-windows frame))
    frame))

(define (quit-session session)
  "Ask the host to shut down and close the connection.

This is the @code{quit} command, and the second half of M0-07's exit criteria: a
Scheme command that quits.  The order is the point.  The core *asks* first, with
the protocol's @code{quit} request, so the host tears down the window and the
engines it supervises in its own order and answers before it goes (Section 3.2);
only then does the core close the socket.

The connection is closed even when the request fails, because a core that says
\"quit\" has nothing left to say on that socket, and the transport's close is
safe to call more than once.  The failure is then re-raised, so a quit nobody
heard is not reported as a clean exit.

Calling it a second time raises the transport's `closed': the session has one
connection and it has gone."
  (catch 'ipc-error
         (lambda () (ask session %quit '()))
         (lambda (key error)
           ((%session-close session))
           (throw key error)))
  ((%session-close session))
  (values))
