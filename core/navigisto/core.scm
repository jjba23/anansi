;; navigisto -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The program the launcher starts: the core's own process (README.org, Section
;; 3.2).
;;
;; `navigisto-core' is a Guile 3 process that the launcher starts beside the host
;; and restarts when it dies.  Its whole job here is to be *there*: find the
;; socket the launcher bound, prove who it is with the handshake token, and then
;; stay on the connection until the host goes away and say nothing.  A core that
;; starts, shakes hands and waits is the skeleton every later milestone hangs
;; something on, and it is worth having on its own because a failure at this
;; stage is a failure of the launcher, the environment or the protocol version
;; rather than of any browser feature.
;;
;; What this module is not.  The records and the commands are their own modules:
;; `(navigisto buffer)', `(navigisto window)', `(navigisto command)' and
;; `(navigisto session)' arrived with M0-07, and this file builds one session
;; after the handshake and holds nothing else.  The event loop of Section 4.3 is
;; M0-09 and later -- so nothing here dispatches a command, on a timer or
;; otherwise, and the core still ends when the host closes the socket -- chrome is
;; M0-08, modes, hooks, the prompt and keymaps are M1 and M2, and the visit tree
;; is M1-08.  The one thing this file does own is the shape of a *failure*: the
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
  #:use-module ((navigisto session) #:select (make-session))
  #:export (main))

;; The variable that names the socket the host bound.
(define %socket-variable
  "NAVIGISTO_IPC_SOCKET")

;; The variable that carries the handshake token.
(define %token-variable
  "NAVIGISTO_IPC_TOKEN")

;; How long the host has to answer hello, in milliseconds.  A host that cannot
;; agree on a protocol version in five seconds is not going to agree later, and a
;; core that waits forever behind a window that will never appear is worse than
;; one that says so and lets the launcher retry.
(define %handshake-timeout
  5000)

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
;; The two procedures handed over are the whole of the session's host access --
;; `(navigisto session)' deliberately does not import the transport, because the
;; transport imports the API for the version string and Guile will not compile a
;; cycle -- and they are the real ones, not a stub: `ipc-request' mints the id,
;; waits with its own bounded deadline and re-raises the host's own error kinds,
;; and `ipc-close' is safe to call twice, which `quit-session' relies on.
(define (connection-session connection)
  (make-session
   #:request (lambda (method params) (ipc-request connection method params))
   #:close (lambda () (ipc-close connection))))

;; Stay on the connection until the host is done with the core.
;;
;; There is no work to do yet, so the only thing to decide is what "done" means,
;; and there are two ways: the host sends the quit event, or the host closes the
;; socket.  Both are a clean end and both return zero, because in both cases
;; nothing failed -- a host that exits has ended the session, and the launcher
;; restarts the core when it wants another one.  Anything else that arrives is
;; ignored for now: the events of Section 5.3 are chrome and buffer state, and
;; M0-08 is the task that starts drawing them.
;;
;; SESSION is the state those events will be applied to, and it is a parameter
;; rather than a local of `main' because it is the loop's state: M0-08 gives this
;; loop the events to apply to it, and the loop is what a command dispatched from
;; the REPL would be marshalled onto (Section 4.8).  Nothing here reads it yet,
;; which is the honest shape of a task that ends where the loop begins.
(define (serve connection session)
  (catch 'ipc-error
         (lambda ()
           (let loop ()
             (let ((event (ipc-next-event connection #:timeout #f)))
               (if (equal? %quit-event (assoc-ref event "event"))
                 0
                 (loop)))))
         (lambda (key error)
           (if (eq? (ipc-error-kind error) 'closed)
             0
             (throw key error)))))

(define (main)
  "Run the core and return the process's exit code.

The socket path and the handshake token are read from @code{NAVIGISTO_IPC_SOCKET}
and @code{NAVIGISTO_IPC_TOKEN}, which the launcher sets.  The core connects,
completes the handshake, builds the session its commands act on, and then waits
on the connection until the host closes it or sends a @code{quit} event; either is
a clean end and returns @code{0}.  Nothing dispatches a command yet -- the event
loop of Section 4.3 is M0-09 and later -- so a core that is connected is a core
that is waiting, which is exactly what the skeleton is for.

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
  (let ((socket-path (getenv %socket-variable))
        (token (getenv %token-variable)))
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
                         (serve connection session)))
                     (lambda () (ipc-close connection)))))
               (lambda (key error) (stop-with (failure-sentence error))))])))
