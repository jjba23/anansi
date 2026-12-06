;; navigisto -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The program the launcher starts: the core's own process (README.org, Section
;; 3.2).
;;
;; `navigisto-core' is a Guile 3 process that the launcher starts beside the host
;; and restarts when it dies.  It finds the socket the launcher bound, proves who
;; it is with the handshake token, and then *is the browser*: with
;; =NAVIGISTO_OPEN_URL= set it opens that URL through the real command registry,
;; and it applies every =view.*= event the engine reports to the buffer those
;; commands act on.
;;
;; That is the smallest end-to-end path the project has: =maak demo= starts this
;; process beside a host driving the scripted double, and the transcript is the
;; real protocol -- handshake, =view.create=, =view.command= =navigate=,
;; =view.load-changed=, =view.title-changed=, the mode line -- with no browser
;; installed and no display.  Nothing in the file knows which engine answered,
;; which is invariant 2 as a property of the code: the core sees a view handle,
;; the engine's reports, and the compiled keymap it hands the host, exactly as it
;; will when M0-06 puts Chromium behind the same messages.
;;
;; What this module is not.  The records and the commands are their own modules:
;; `(navigisto buffer)', `(navigisto window)', `(navigisto command)' and
;; `(navigisto session)' arrived with M0-07, and this file builds one session
;; after the handshake and holds nothing else.  It also routes the command event a
;; key produced through the same registry the open-url path uses; the event loop of
;; Section 4.3 is M0-09 and later, so there is still no timer driving commands.  A
;; keymap is pushed at startup and commands run; modes, hooks and the prompt remain
;; M1 and M2, and the visit tree is M1-08.  The one thing this file does own is the
;; shape of a *failure*: the
;; process reports it in a single sentence and exits non-zero, which is what the
;; launcher's restart policy and `*Messages*' are built on (Section 6.5).
;;
;; Invocation.  The launcher runs the core through the Guile that carries the
;; core's dependencies, and takes the exit status from `main':
;;
;;   guile -L /path/to/core -c '(exit ((@ (navigisto core) main)))'
;;
;; `main' returns an exit code rather than calling `exit' itself, so that a test
;; can run it in this process and look at what it said and what it returned.  A
;; zero is a clean end: the host closed the socket, or asked the core to quit.  A
;; non-zero is one sentence on stderr naming what failed -- an unset variable, a
;; socket nobody is listening on, a token the host refused, or a deadline that
;; passed -- and no attempt to paper over it.
;;
;; Two variables are the whole of the environment contract, and they are read
;; here rather than in `(navigisto ipc)' so that the transport stays a library
;; that takes its socket as an argument:
;;
;;   NAVIGISTO_IPC_SOCKET  the absolute path of the socket the host bound
;;   NAVIGISTO_IPC_TOKEN   the lowercase hex handshake token the host minted
;;
;; Nothing here runs on a frame or an input path, and nothing here names an OS,
;; an absolute home directory or a platform service: the file is the same on
;; every tier (invariant 12, "Portability is structural").

(define-module (navigisto core)
  #:declarative? #t
  #:use-module (navigisto ipc)
  ;; Only the constructor, not the whole module: what this program needs from a
  ;; session is to build one.  `#:select' is also how a module says it wants
  ;; nothing to do with the names it does not use -- `quit-session' is one of
  ;; them here, because the transport's `ipc-close' is what ends this
  ;; conversation.
  #:use-module ((navigisto session)
                #:select (make-session call-interactively session-dispatch session-buffer))
  #:use-module ((navigisto keys) #:select (key-scheme keymap-snapshot))
  #:use-module ((navigisto buffer)
                #:select (buffer-id
                          buffer-url
                          buffer-title
                          buffer-load-state
                          buffer-engine
                          set-buffer-url!
                          set-buffer-title!
                          set-buffer-load-state!))
  #:export (main))

;; The variable that names the socket the host bound.
(define %socket-variable
  "NAVIGISTO_IPC_SOCKET")

;; The variable that carries the handshake token.
(define %token-variable
  "NAVIGISTO_IPC_TOKEN")

;; The variable that names the URL this session opens once it is connected.
;;
;; It is the one thing a browser needs that the IPC variables do not carry, and the
;; launcher passes whatever the user started the browser with.  Unset means a core
;; that connects and waits, which is what a window with no page yet is: the start
;; buffer is M1-04's, and until it exists "no URL" is honestly nothing to show.
(define %open-url-variable
  "NAVIGISTO_OPEN_URL")

;; The variable that says the host has a window, and the value that says so.
;;
;; A window means a user is at the browser, and a browser waits for its user: with a
;; window this session does not end when the page settles, because the end now comes
;; from the window being closed (the host closes the socket, which is the clean end
;; below).  The host reads the same variable and the same value -- `1' is the only yes
;; (`navigisto-host/src/serve.rs' has the other half) -- so the two processes cannot
;; disagree about whether anybody is there.
(define %window-variable
  "NAVIGISTO_WINDOW")

;; The value of %window-variable that asks for a window.
(define %window-requested
  "1")

;; How long the host has to answer hello, in milliseconds.  A host that cannot
;; agree on a protocol version in five seconds is not going to agree later, and a
;; core that waits forever behind a window that will never appear is worse than
;; one that says so and lets the launcher retry.
(define %handshake-timeout
  5000)

;; The event the core sends once, after the handshake, to give the host the grammar
;; it routes keys with.  Section 5.4 says the core pushes a compiled snapshot; the
;; host never reads Scheme, and a key route does not wait for a request.
(define %keymap-event
  "keymap.changed")

;; The event the host sends when a routed key names a command.  It is the other end
;; of the same contract: the host decides *where* a key goes without asking the core,
;; and the core decides what the command it names does.
(define %command-event
  "command")

;; The event name that ends the process cleanly.
;;
;; It is a courtesy to a later host: v0's event table (README.org, Section 5.3)
;; carries the three view events, and a host asks the core to stop by closing the
;; socket, which is also a clean end below.  An event named `quit' is honoured
;; because the alternative -- ignoring something that plainly means "stop" -- is
;; the silent no-op this project refuses (Section 3.6).
(define %quit-event
  "quit")

;; Write one sentence to stderr and return the exit code that goes with it.
;;
;; One sentence, because the launcher prints it and a user reads it: the first
;; line is the whole report, and every further line would be a stack trace in
;; disguise.  The reason, when the transport has one, travels in parentheses
;; inside that same sentence.
(define (stop-with message)
  (format (current-error-port) "navigisto-core stopped: ~a.~%" message)
  (force-output (current-error-port))
  1)

;; The sentence an `ipc-error' stands for, with its reason in parentheses when
;; there is one to give.
(define (failure-sentence error)
  (let ((reason (ipc-error-reason error)))
    (if reason
      (format #f "~a (~a)" (ipc-error-message error) reason)
      (ipc-error-message error))))

;; The session this core runs while it is connected: the browser state a command
;; acts on, built from the connection the process owns.
;;
;; The three procedures handed over are the whole of the session's host access --
;; `(navigisto session)' deliberately does not import the transport, because the
;; transport imports the API for the version string and Guile will not compile a
;; cycle -- and they are the real ones, not a stub: `ipc-request' mints the id,
;; waits with its own bounded deadline and re-raises the host's own error kinds,
;; `ipc-send' writes one event with no answer to wait for (which is what
;; `view.show' and `view.focus' are), and `ipc-close' is safe to call twice, which
;; `quit-session' relies on.
(define (connection-session connection)
  (make-session
   #:request (lambda (method params) (ipc-request connection method params))
   #:send (lambda (message) (ipc-send connection message))
   #:close (lambda () (ipc-close connection))))

;; ====== The transcript, and what an event does to a buffer ======

;; Print one line of the demo's transcript, and make sure it has left.
;;
;; The transcript exists because `maak demo` is how a person sees the walking
;; skeleton walk: every line is one message that crossed the socket, named the way
;; the protocol names it.  It goes to stdout, which the launcher lets children
;; inherit, so the host's own lines and these read as one record of one session.
(define (trace format-string . arguments)
  (apply format #t (string-append "navigisto: " format-string "~%") arguments)
  (force-output))

;; The mode line, as one line of text.
;;
;; M0-08 draws the real one in the chrome, from the same three facts -- the URL, the
;; title and the load state -- and this is the same sentence without a font.  It is
;; printed when the load settles rather than on every event, which is the repaint
;; rule M0-08's test asserts: a mode line is drawn on a change of what it *shows*,
;; not on every message.
(define (print-mode-line session)
  (let ((buffer (session-buffer session)))
    (when buffer
      (trace "mode-line ~a  [~a]  ~a  ~a  ~a"
             (buffer-id buffer)
             (buffer-title buffer)
             (buffer-url buffer)
             (buffer-load-state buffer)
             (buffer-engine buffer)))))

;; Run the command a `command' event names.  It returns `#f' because a command is
;; not a load report: it never makes a windowless session look settled.
;;
;; The host only sends a name its compiled snapshot bound, and the snapshot is
;; compiled from this core's registry, so a name here is normally in the registry.
;; It can still be stale after a redefinition; that is a `command-error', reported
;; as a trace line and a `#f' rather than a dead core, because a refused command is
;; a command the user can run again and a core that exited is a browser that did not.
(define (apply-command! session event)
  (let ((command (assoc-ref event "command")))
    (if (string? command)
      (begin
        (trace "command ~a" command)
        (catch 'command-error
               (lambda ()
                 ;; A key runs a command the way `M-x' does: the command's own
                 ;; interactive spec decides what it needs.  reload, stop and quit
                 ;; need nothing; open-url needs a prompt that M2 brings, and its refusal
                 ;; is caught below rather than killing the core.
                 (call-interactively session (string->symbol command))
                 #f)
               (lambda (key . arguments)
                 (trace "command ~a was refused" command)
                 #f)))
      #f)))

;; Apply one event to the session, and answer whether the load it is about settled.
;;
;; The three `view.*' events are the protocol's three (README.org, Section 5.3) and
;; each writes exactly the slot it is about: a URL change is the URL, a title change is
;; the title, and a load change is the load state -- and, because the event repeats it,
;; the URL the load is for.  Writing one slot keeps a coalesced event harmless: the host
;; may drop an older title but never invents one.
;;
;; An event about a known view but no buffer, or an event this version does not know,
;; is ignored rather than refused: the host may send something a newer milestone added,
;; and a core that died on an unknown event would be a browser an upgrade could brick.
(define (apply-event! session event)
  (let ((name (assoc-ref event "event"))
        (buffer (session-buffer session)))
    (cond
      ;; A command is not about a buffer: `quit' must work before one is open, and
      ;; `reload' names the buffer the session already shows.
      [(equal? name %command-event) (apply-command! session event)]
      [(not buffer) #f]
      [(equal? name "view.url-changed")
       (let ((url (assoc-ref event "url")))
         (set-buffer-url! buffer url)
         (trace "view.url-changed ~a ~a" (assoc-ref event "view") url)
         #f)]
      [(equal? name "view.title-changed")
       (let ((title (assoc-ref event "title")))
         (set-buffer-title! buffer (or title ""))
         (trace "view.title-changed ~a ~s" (assoc-ref event "view") title)
         #f)]
      [(equal? name "view.load-changed")
       (let* ((state (assoc-ref event "state"))
              (url (assoc-ref event "url"))
              (error (assoc-ref event "error")))
         (set-buffer-url! buffer url)
         (set-buffer-load-state! buffer (string->symbol state))
         (trace "view.load-changed ~a ~a ~a~a"
                (assoc-ref event "view")
                state
                url
                (if error (format #f " (~a)" error) ""))
         (or (equal? state "finished") (equal? state "failed")))]
      [else #f])))

;; Give the host the grammar it routes keys with.  The snapshot is the emacs scheme
;; (the default until a settings file picks one) and it binds both `g' and `F5' to
;; reload, so the window can dispatch the command without a per-key core request.
(define (send-keymap connection)
  (ipc-send connection
            (cons (cons "event" %keymap-event)
                  (keymap-snapshot (key-scheme 'emacs)))))

;; Send the keymap, treating a host that has already gone as the clean end `serve'
;; would report a line later.  The write is the first thing after the handshake, so a
;; host that hangs up immediately meets it rather than a request.
(define (send-keymap! connection)
  (catch 'ipc-error
         (lambda () (send-keymap connection))
         (lambda (key error)
           (unless (eq? (ipc-error-kind error) 'closed)
             (throw key error)))))

;; ====== Staying on the connection ======

;; Stay on the connection until the host is done with the core, applying every event
;; to the session as it arrives.
;;
;; "Done" has two shapes, and both are a clean end: the host sends the quit event, or
;; the host closes the socket.  Neither is a failure -- a host that exits has ended the
;; session -- so both return zero, and the launcher decides whether to start another.
;;
;; OPEN? says this session was given a URL to open, and WINDOW? says a user is at a
;; window.  Together they change one thing: when the page settles (finished, or failed
;; with a reason) and there is no window, the session *quits* instead of waiting.  It
;; quits through the same `quit` command `M-x` runs -- so the last two messages of
;; `maak demo` are the ones a user's own `C-x C-c` will send -- and that is the demo's
;; shape and not a browser's: a browser waits for its user, and the user arrives with
;; the window (M0-08's chrome, `maak window`).  With a window the settle prints the mode
;; line and the loop waits for the next event; the user closes the window, the host
;; closes the socket, and the `closed' branch below ends this process cleanly.  Saying so
;; here keeps the shortcut out of the code that has no shortcut to make.
(define (serve connection session open? window?)
  (catch 'ipc-error
         (lambda ()
           (let loop ()
             (let ((event (ipc-next-event connection #:timeout #f)))
               (cond
                 [(equal? %quit-event (assoc-ref event "event")) 0]
                 [else
                   (let ((settled (apply-event! session event)))
                     (when settled (print-mode-line session))
                     (if (and open? (not window?) settled)
                       (begin
                         (trace "the page settled, so the demo quits")
                         (session-dispatch session 'quit '())
                         0)
                       (loop)))]))))
         (lambda (key error)
           (if (eq? (ipc-error-kind error) 'closed)
             0
             (throw key error)))))

(define (main)
  "Run the core and return the process's exit code.

The socket path and the handshake token are read from @code{NAVIGISTO_IPC_SOCKET}
and @code{NAVIGISTO_IPC_TOKEN}, which the launcher sets; the URL to open, when
there is one, comes from @code{NAVIGISTO_OPEN_URL}.  The core connects, completes
the handshake, builds the session its commands act on, opens that URL through the
real command registry -- @code{session-dispatch} on @code{open-url}, the same registry
a key binding now names in a @code{command} event -- and then applies every
@code{view.*} event to
the buffer until the page settles or the host goes away.

With no URL it is a core that connects and waits, which is what a window with no
page is until the start buffer of M1-04 exists.  With one and no window it is the
demo: the page settles, the mode line is printed, and the process ends with
@code{0}, so that @code{maak demo} is a run and not a session to interrupt.  With a
window (@code{NAVIGISTO_WINDOW=1}) it is a browser: the page settles, the mode line is
printed, and the session waits for the user to close the window, which closes the
socket and ends this process through the clean `closed' path.

A failure returns a non-zero code and writes one sentence to
@code{(current-error-port)} naming what failed:

@itemize
@item the launcher set neither variable, or only one of them;
@item the socket refused the connection, which is a host that has not bound it
or a path that is not there;
@item the host closed the socket before answering @code{hello}, which is what an
unexpected token looks like from this side;
@item nothing answered within the handshake deadline.
@end itemize

The exit code is returned rather than passed to @code{exit} from here, so that a
test can run the core inside its own process and read both what it said and what
it returned; the launcher is what turns the number into a process status."
  (let* ((socket-path (getenv %socket-variable))
         (token (getenv %token-variable))
         (open-url (let ((given (getenv %open-url-variable)))
                     (and given (> (string-length given) 0) given)))
         (window? (equal? %window-requested (getenv %window-variable))))
    (cond
      [(not socket-path)
       (stop-with
        (format #f "the launcher did not set ~a, so there is no socket to connect to"
                %socket-variable))]
      [(not token)
       (stop-with
        (format #f "the launcher did not set ~a, so the handshake has no token"
                %token-variable))]
      [else
        (catch 'ipc-error
               (lambda ()
                 (let ((connection (ipc-connect socket-path
                                                token
                                                #:timeout %handshake-timeout)))
                   (dynamic-wind
                     (lambda () #t)
                     (lambda ()
                       (let ((session (connection-session connection)))
                         (send-keymap! connection)
                         (when open-url
                           (trace "opening ~a" open-url)
                           (session-dispatch session 'open-url (list open-url)))
                         (serve connection session (and open-url #t) window?)))
                     (lambda () (ipc-close connection)))))
               (lambda (key error) (stop-with (failure-sentence error))))])))
