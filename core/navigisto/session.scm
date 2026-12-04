;; navigisto -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The session: the state one core owns while it is running, and the two commands
;; M0-07 has to have (README.org, Section 4.2; task M0-07).
;;
;; A session is the current buffer, the current window, the command registry and
;; the counter that mints buffer ids.  It exists as a module of its own -- and not
;; inside `(navigisto buffer)' -- because the commands need the connection *and*
;; the browser state, and a buffer module that owned the transport would be a
;; value type that cannot be tested without a socket.  Buffers, windows and
;; commands therefore stay pure, and everything that has to *ask the host* is in
;; one file a reader can find.
;;
;; *Why the transport is injected.*  `make-session' takes the two things a
;; command needs from the host -- a way to request and a way to close -- as
;; procedures, and `main' hands it `ipc-request' and `ipc-close' over the
;; connection it owns.  The reason is the module graph: `(navigisto ipc)' imports
;; `(navigisto api)' for the version string in the handshake, so a session that
;; imported the transport could not be imported by the API a user reads -- Guile
;; will not compile a cycle.  Injecting the two capabilities is not a test seam
;; invented for this task; it is what keeps the stable surface loadable without a
;; socket, and it happens to make the command path testable without one too.
;;
;; *`quit-session', not `quit'.*  The command is named `quit' -- that is what
;; `M-x' lists and what a key binding stores -- but the procedure is called
;; `quit-session', because `(guile)' already binds `quit' and a module that
;; exports a binding of that name makes every importer shadow the interpreter's
;; own exit path.  The name of the command is data; the name of the procedure is a
;; fact about Guile.  The API publishes it under the same name for the same
;; reason.
;;
;; *What M0-07 deliberately does not build.*  There is no event loop (M0-09+ owns
;; the loop over the socket, the REPL socket and timers), no chrome (M0-08 draws
;; the mode line from the buffer's URL, title and load state), no prompts
;; (M2-01), no frames or splits (M1-01), no keymaps (M1-03) and no visit tree
;; (M1-08).  Nothing here is on a timer and nothing here reads input: a command
;; runs when somebody calls it, and `open-url' is the one that produces the
;; message sequence the milestone asks for.
;;
;; *M1-02 adds the `M-x` path, and the prompt it needs as a capability.*  A
;; command reached from `M-x` is one whose arguments have to be *asked for*, and
;; asking is the prompt's job (M2-01) -- so the session takes a `#:prompt`
;; procedure exactly as it takes `#:request` and `#:close`, and `call-interactively`
;; is the one procedure that uses it: it looks the command up by name, asks for
;; one answer per entry of the command's interactive spec, checks each answer
;; against its kind, and dispatches with the answers as arguments.  A core with
;; no prompt refuses by name rather than calling something that is not there,
;; which is why a session built by `main' today can still describe and complete
;; every command, and cannot yet run one that asks a question.
;;
;; Nothing here names an OS, a path or an environment variable, and nothing here
;; opens a socket: the session is browser policy, and the transport is somebody
;; else's (invariant 12).

(define-module (navigisto session)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (navigisto buffer)
  #:use-module (navigisto window)
  #:use-module (navigisto command)
  #:export (make-session
            session?
            session-buffer
            session-window
            session-registry
            session-command
            session-dispatch
            call-interactively
            open-url
            quit-session))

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

;; One session: the three host (and prompt) capabilities it asks through, the
;; registry it dispatches against, the current buffer and window (either may be
;; `#f: a core that has not navigated yet has neither), and the number the next
;; buffer id is minted from.
;;
;; The counter lives here because it is state, and state belongs to whoever owns
;; the session. A `(navigisto buffer)' that counted ids in a module-level variable
;; would make every test's ids depend on the tests that ran before it.
(define-record-type <session>
  (%make-session request close prompt registry buffer window next-id)
  %session?
  (request %session-request)
  (close %session-close)
  (prompt %session-prompt)
  (registry %session-registry)
  (buffer %session-buffer %set-session-buffer!)
  (window %session-window %set-session-window!)
  (next-id %session-next-id %set-session-next-id!))

;; What each capability of a session is called with, in the words of the refusal
;; a caller that handed over something that is not a procedure reads.  A table
;; rather than an `if' chain because the third capability of M1-02 would have
;; made the chain a guess.
(define %capability-shapes
  '((request . "a method and its parameters")
    (close . "nothing")
    (prompt . "an argument name, an argument kind and the text to ask with")))

(define (check-procedure procedure name value)
  (unless (procedure? value)
    (refuse-session procedure
                    "the session's ~a is a procedure taking ~a, not ~s"
                    name
                    (cdr (assq name %capability-shapes))
                    value))
  value)

;; ====== Building one ======

(define* (make-session #:key (request #f) (close #f) (prompt #f))
  "Return a session, with the commands of the core registered in it.

@var{request} is the procedure the session asks the host through: it is called
as @code{(@var{request} METHOD PARAMS)} and returns the value of the host's
response, exactly as `ipc-request' does.  @var{close} takes no arguments and
closes the connection, exactly as `ipc-close' does.  They are arguments rather
than a connection so that this module does not depend on the transport, and so
that a caller can hand it the real ones (`main' does) or a pair that answers
from a script.

@var{prompt} is the procedure the session asks a *user* through: it is called as
@code{(@var{prompt} NAME KIND TEXT)}, where @var{NAME} is the argument's name,
@var{KIND} one of @code{argument-kinds} and @var{TEXT} the words a prompt shows
(@code{\"URL\"}), and it returns the answer.  It is what `call-interactively'
reads a command's arguments with, and it is a capability for the same reason
@var{request} is: the prompt buffer of M2-01 is the real one, and a test hands
over a procedure that answers from a list.  @code{#f} -- the default -- means
this core has no prompt, so a command that asks for an argument cannot run
here yet, and `call-interactively' says so by name instead of guessing.

The session starts with no buffer and no window -- a core that has not navigated
yet has nothing to show -- an empty command registry it then fills with
@code{open-url} and @code{quit}, and the next buffer id at 1.  The start buffer,
with its own URL and title, is M1-04's.

@example
(make-session #:request (lambda (method params) (ipc-request connection method params))
              #:close (lambda () (ipc-close connection))
              #:prompt (lambda (name kind text) (read-a-URL-from-the-prompt text)))
@end example"
  (check-procedure 'make-session 'request request)
  (check-procedure 'make-session 'close close)
  (when prompt (check-procedure 'make-session 'prompt prompt))
  (let ((session (%make-session request close prompt
                                (make-command-registry) #f #f 1)))
    (register-built-in-commands! session)
    session))

;; The commands the core ships, in the order `M-x' lists them.  Each one is an
;; ordinary command: a name, an argument spec, a docstring, an interactive spec
;; and an implementation, and each is registered through the same
;; `define-command' a mode will use, so neither the docs rule nor the
;; interactive rule has an exception for the core's own commands.
;;
;; `open-url' asks for a URL and `quit' asks for nothing, which is exactly what
;; their interactive specs say; `quit' still carries `#:interactive '()` and not
;; the default, because the difference is whether `M-x' can reach it at all.
(define (register-built-in-commands! session)
  (let ((registry (session-registry session)))
    (define-command registry 'open-url '(url)
                    "Open URL in the current buffer, creating its buffer and view."
                    open-url
                    #:interactive '(url))
    (define-command registry 'quit '()
                    "Ask the host to shut down and close the connection."
                    quit-session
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
  "Return the window @var{session} is currently showing a buffer in, or @code{#f}.

With no frames and no splits (M1-01) a session has exactly one window, created
with the first buffer.  The window is what remembers focus and the scroll anchor;
the frame that will arrange several of them is M1-01's."
  (%session-window session))

(define (session-registry session)
  "Return the command registry @var{session} dispatches against.

The registry is a value the session owns: `M-x' reads
`command-registry-commands' and `command-registry-completions' from it,
`describe-command' describes what it holds, and a mode will add to it with
`define-command'.  It holds the core's own commands -- @code{open-url} and
@code{quit} -- and nothing else."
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

;; ====== The two commands ======

;; Ask the host one question and return its answer's value.  A method that
;; expects no answer is not a request, so nothing here uses `ipc-send': every
;; message the commands of M0-07 send has a reply they must not lose.
(define (ask session method params)
  ((%session-request session) method params))

;; Mint the next buffer id, remember the buffer as the current one, and give the
;; session a window showing it if it has none.  A buffer nobody shows is a buffer
;; with no mode line and no pane to draw it in, so the first buffer brings the
;; window with it; a second buffer points the existing window at itself, because
;; with no splits (M1-01) there is one pane and it shows the current buffer.
(define (new-buffer! session)
  (let ((buffer (make-buffer #:id (mint-buffer-id (%session-next-id session))
                             #:engine %engine)))
    (%set-session-next-id! session (+ 1 (%session-next-id session)))
    (%set-session-buffer! session buffer)
    (let ((window (%session-window session)))
      (if window
        (set-window-buffer! window buffer)
        (%set-session-window! session (make-window #:buffer buffer))))
    buffer))

;; The buffer's view handle, asking the host for one when the buffer has none.
;; The schema says a buffer that already has a view asks for nothing -- "one
;; buffer, one view" -- so a second navigation reuses the handle instead of
;; creating a second view.
(define (ensure-view! session buffer)
  (or (buffer-view buffer)
    (let* ((value (ask session
                       %view-create
                       (list (cons "buffer" (buffer-id buffer))
                             (cons "engine" (buffer-engine buffer)))))
           (view (and (list? value) (assoc-ref value "view"))))
      (unless (and (string? view) (> (string-length view) 0))
        (refuse-session 'open-url
                        "view.create answered ~s, which is not a view handle"
                        value))
      (set-buffer-view! buffer view)
      view)))

(define (open-url session url)
  "Open URL in the current buffer, creating its buffer and view.

This is the @code{open-url} command.  It takes one argument, the URL, and it is
what M0-07's exit criteria name: a Scheme command that opens a URL on a real
engine.  The URL is sent verbatim -- canonicalisation is araneola's job
(Section 4.5), and a core that rewrote URLs would be an authority the engine
already is.

What it sends, in this order, is the message sequence the milestone asks for.
First @code{view.create}, with the buffer's id and the engine's name, once per
buffer: its answer is the view handle, which is stored in the buffer before
anything else is said to that view.  Then @code{view.command} with the command
@code{navigate} and the argument @code{\"url\"} -- a command's own
arguments travel under @code{arguments} so that each one is validated against its
own schema (Section 5.3).  A buffer that already has a view reuses it and sends
only the navigation, because one buffer is one view.

The buffer is created if the session has none, and its load state becomes
@code{started}: the core has asked for a load, and what the engine makes of it
arrives as a @code{view.load-changed} event that M0-08 applies.  Nothing is drawn
here -- the mode line is chrome and chrome is M0-08.

The buffer is returned.  A failure to talk to the host propagates as the
transport's `ipc-error', because a command that swallowed an engine's refusal
would leave the mode line saying a page was loading forever."
  (unless (and (string? url) (> (string-length url) 0))
    (refuse-command 'open-url "open-url needs a URL to open, not ~s" url))
  (let ((buffer (or (session-buffer session) (new-buffer! session))))
    (set-buffer-url! buffer url)
    (let ((view (ensure-view! session buffer)))
      (ask session
           %view-command
           (list (cons "view" view)
                 (cons "command" "navigate")
                 (cons "arguments" (list (cons "url" url))))))
    (set-buffer-load-state! buffer 'started)
    buffer))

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
