;; navigisto -- the session and its two commands, spec for `(navigisto session)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec M0-07 is *done when* it passes: "a Scheme command opens a URL and
;; quits, and a fake-host test asserts the message sequence" (README.org, M0-07).
;;
;; So the centrepiece here is not a mock of the session but a conversation.  A
;; fake host runs in a thread over a real Unix domain socket, in the shape the IPC
;; spec established: it reads the handshake, answers it, answers each request with
;; a scripted value, and records every message it received in the order it
;; received them.  The core side is the real one -- a real `(navigisto ipc)'
;; connection, the real `make-session', the real commands reached by name through
;; `session-dispatch' -- because what is being asserted is a *protocol transcript*,
;; and a stub on either end would prove that the stub agrees with itself.
;;
;; The assertion is the exact sequence -- @code{view.create}, then
;; @code{view.command} with @code{navigate}, then @code{quit} -- with the ids, the
;; buffer handle, the engine and the URL checked, and the host's answers threaded
;; back into the buffer: the view handle the fake host invented is the one the
;; second message names and the one the buffer holds afterwards.  A test that only
;; counted messages would pass on a core that sent them in the wrong order or
;; forgot what it asked; this one cannot.
;;
;; M1-02 adds the other half of the command path: `call-interactively', which is
;; `M-x'.  It needs a *prompt*, and the prompt buffer is M2-01's, so the session
;; takes the prompt as a capability exactly as it takes the transport, and these
;; properties hand it a script that records the question and answers from a list.
;; The scenario is then the same as the transcript's -- a name, a question, the
;; command, `view.create' and `view.command' -- with no socket in the way, which
;; is what makes the two fixtures worth having: one proves the protocol, the
;; other proves the asking.
;;
;; Two rules of the fixture are inherited from the IPC spec and are not optional.
;; Every wait is bounded by a number, because a test that can hang is worse than
;; one that fails.  And every bracket around a thread or a socket is
;; `dynamic-wind*' from `(fibers scheduler)', never a plain `dynamic-wind': Veritas
;; runs a suite's tests concurrently as fibers, a fiber suspends by unwinding to
;; the scheduler, and a plain `dynamic-wind' would then run its cleanup *in the
;; middle* of the scenario -- closing the listener and unlinking the socket
;; between the `bind' and the `connect' that was about to use it.  The same note
;; appears in full on `call-with-host' in the IPC spec.

(define-module (veritas unit session)
  #:use-module (veritas veritas)
  #:use-module (navigisto ipc)
  #:use-module (navigisto buffer)
  #:use-module (navigisto window)
  #:use-module (navigisto command)
  #:use-module (navigisto session)
  #:use-module (json)
  #:use-module (ice-9 rdelim)
  #:use-module (ice-9 threads)
  #:use-module (srfi srfi-1)
  ;; `dynamic-wind*', for the bracketing helpers below.  See the note above.
  #:use-module (fibers scheduler)
  #:export (spec))

;; ====== The fixture ======

;; The handshake token the fake host expects: 64 lowercase hex characters, the
;; shape the launcher mints.
(define %token
  "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")

;; How long the fake host may take before a failure belongs to the machine rather
;; than to the core.  Every wait in this file that is not a deadline is this.
(define %generous
  5000)

;; How long a scenario waits for a *failure* it expects -- asking a closed
;; connection one more question, say.  A bound of its own, because the failure
;; should arrive at once and a test that waited five seconds to see it would hide
;; a connection that never closed.
(define %deadline
  250)

;; The view handle the fake host invents for `view.create'.  The core never
;; chooses it -- the host does, and that is the point: the handle the buffer
;; stores has to be the one the host answered with, not one the core made up.
(define %view
  "v7")

;; The URL the scenario opens.
(define %url
  "https://example.org/")

;; ====== Small tools ======

;; Run THUNK and return the `ipc-error' it raised, or `#f' when it returned
;; normally.
(define (caught thunk)
  (catch 'ipc-error
         (lambda () (thunk) #f)
         (lambda (key error) error)))

;; The sentence of the `session-error' THUNK raised, or `#f' when it raised
;; none.  The session's own refusals -- a capability that is not a procedure --
;; are `session-error' and not `command-error' (see the module's `refuse'), so a
;; property about one of those catches that key.
(define (session-refusal-message thunk)
  (catch 'session-error
         (lambda () (thunk) #f)
         (lambda (key subr message arguments data)
           (apply format #f message arguments))))

;; The sentence of the `command-error' THUNK raised, or `#f' when it raised none.
;; `scm-error' throws a format string and its arguments, so the sentence a user
;; reads is what the properties match against.
(define (refusal-message thunk)
  (catch 'command-error
         (lambda () (thunk) #f)
         (lambda (key subr message arguments data)
           (apply format #f message arguments))))

;; The directory the fixture sockets live in: the environment's temporary
;; directory when it names one, and `/tmp' otherwise.
(define (temporary-directory)
  (let ((from-environment (getenv "TMPDIR")))
    (if (and from-environment (> (string-length from-environment) 0))
      from-environment
      "/tmp")))

;; How many sockets this process has asked for, so that two tests never share a
;; path.
(define %sockets
  0)

;; A socket path nobody else is using: pid for other suites, the nanosecond clock
;; for other runs, and the counter for other tests in this process -- all three,
;; for the reason the IPC spec's `fresh-socket-path' gives.
(define (fresh-socket-path)
  (set! %sockets (+ %sockets 1))
  (let* ((now (gettimeofday))
         (nanoseconds (+ (* (car now) 1000000) (cdr now))))
    (format #f "~a/navigisto-session-~a-~a-~a.sock"
            (temporary-directory)
            (getpid)
            nanoseconds
            %sockets)))

;; Bind a listening Unix domain socket at PATH, removing a stale file first: a
;; path left behind by a killed run would make `bind' fail on an address that is
;; already in use.
(define (listen-at path)
  (when (file-exists? path) (delete-file path))
  (let ((listener (socket AF_UNIX SOCK_STREAM 0)))
    (bind listener AF_UNIX path)
    (listen listener 8)
    listener))

;; Read one line from PORT as a message, or `#f' at end of file.
(define (read-message port)
  (let ((line (read-line port)))
    (and (not (eof-object? line)) (json->scm (open-input-string line)))))

;; Write MESSAGE to PORT as one line, and make sure it has left.
(define (write-message port message)
  (display (scm->json-string message) port)
  (newline port)
  (force-output port))

;; ====== What the fake host saw ======

;; A one-element vector holding the messages a fake host has read, newest first.
;; A vector, so the host thread can extend the log the test thread reads without
;; either of them rebinding a variable.
(define (make-log)
  (vector '()))

;; Add MESSAGE to LOG.
(define (log! log message)
  (vector-set! log 0 (cons message (vector-ref log 0))))

;; The requests in LOG, oldest first: the messages that carried a method name.
(define (logged-requests log)
  (filter (lambda (message) (and (list? message) (assoc "method" message)))
          (reverse (vector-ref log 0))))

;; The method, id and parameters of each request, oldest first, as three lists.
(define (methods requests)
  (map (lambda (request) (assoc-ref request "method")) requests))

(define (ids requests)
  (map (lambda (request) (assoc-ref request "id")) requests))

;; The parameters of the request at INDEX, as the association list the host read.
(define (params requests index)
  (assoc-ref (list-ref requests index) "params"))

;; ====== The fake host ======

;; What the host answers: a view handle for `view.create', because that is the one
;; method whose result the core has to keep, and the empty object for everything
;; else, which is what the real host answers (README.org, Section 5.3).
(define (answer-for request)
  (let ((id (assoc-ref request "id")))
    (list (cons "id" id)
          (cons "ok" #t)
          (cons "value" (if (equal? "view.create" (assoc-ref request "method"))
                          (list (cons "view" %view))
                          '())))))

;; Read a request, record it, answer it, and keep doing that until the core goes
;; away.  The recording happens before the answer, so the log is complete by the
;; time the core's request returns -- which is what lets a test read the log
;; without waiting for anything.
(define (serve-browser port log)
  (let loop ()
    (let ((request (read-message port)))
      (when request
        (log! log request)
        (write-message port (answer-for request))
        (loop)))))

;; Answer hello with hello-ack, then hand the connection to SERVE.  The token
;; check is the host's, in the same place the host does it: before the ack, so a
;; rejected handshake is a closed socket rather than an error response.
(define (run-host listener serve log)
  (let ((port (car (accept listener))))
    (dynamic-wind
      (lambda () #t)
      (lambda ()
        (let ((hello (read-message port)))
          (log! log hello)
          (let ((handshake (and (list? hello) (assoc-ref hello "hello"))))
            (if (and (list? handshake)
                  (equal? %token (assoc-ref handshake "token")))
              (begin
                (write-message port
                               (list (cons "hello-ack"
                                           (list (cons "protocol" 1)))))
                (serve port log))
              (close-port port)))))
      (lambda ()
        (catch #t
               (lambda () (close-port port))
               (lambda (key . arguments) #f))))))

;; Bind a socket, run a fake host on it in a thread, and call THUNK with the path
;; and the log.  Everything is cleaned up whatever THUNK did, and the thread is
;; deliberately not joined: every host here ends when the core closes the
;; connection, and a join would be a second way for the suite to hang.
;;
;; `dynamic-wind*' rather than `dynamic-wind', for the reason in the file's
;; opening note: under a plain wind this guard would unlink the path every time
;; the fiber carrying the test was suspended, and starting the host's thread
;; suspends it.
(define (call-with-host serve thunk)
  (let* ((path (fresh-socket-path))
         (listener (listen-at path))
         (log (make-log)))
    (unless (file-exists? path)
      (error "the fake host bound a socket that is not there" path))
    (dynamic-wind*
     (lambda () #t)
     (lambda ()
       (call-with-new-thread
        (lambda () (run-host listener serve log)))
       (thunk path log))
     (lambda ()
       (catch #t
              (lambda () (close-port listener))
              (lambda (key . arguments) #f))
       (when (file-exists? path) (delete-file path))))))

;; A real connection to the fake host, closed however the body ends, and the
;; body's value.  `dynamic-wind*' for the same reason as `call-with-host'.
(define (call-with-connection path thunk)
  (let ((connection (ipc-connect path %token #:timeout %generous)))
    (dynamic-wind*
     (lambda () #t)
     (lambda () (thunk connection))
     (lambda () (ipc-close connection)))))

;; The session `main' builds: the real commands, asking the host through the real
;; transport over CONNECTION.  The two procedures are the whole of the session's
;; host access -- `(navigisto session)' does not import the transport, so that the
;; stable API can be loaded without a socket -- and handing over the real ones is
;; what makes the transcript below a transcript.
(define (session-over connection)
  (make-session
   #:request (lambda (method parameters)
               (ipc-request connection method parameters #:timeout %generous))
   #:close (lambda () (ipc-close connection))))

;; A session whose host never answers and never closes: for the properties that
;; are about dispatch and refusal and never send anything.  A request through it
;; is an error, so a property that accidentally sends one says so.
(define (quiet-session)
  (make-session #:request (lambda (method parameters)
                            (error "the quiet session was asked to talk: ~a" method))
                #:close (lambda () #t)))

;; ====== The M-x fixtures, with no socket ======

;; The requests a recording session sent, newest first, in a vector so the
;; session's own procedures can extend it without rebinding a variable.
(define (make-requests)
  (vector '()))

;; Every request RECORDED has seen, oldest first, as @code{(@var{method}
;; . @var{params})} pairs.
(define (recorded-requests recorded)
  (reverse (vector-ref recorded 0)))

;; The host side of a recording session: it writes down what it was asked and
;; answers the one result the core keeps, a view handle for `view.create'.
;; Everything else is the empty object, which is what the real host answers.
(define (recording-request recorded)
  (lambda (method parameters)
    (vector-set! recorded 0 (cons (cons method parameters) (vector-ref recorded 0)))
    (if (equal? "view.create" method)
      (list (cons "view" %view))
      '())))

;; A prompt script: the questions it was asked (newest first) and the answers it
;; has left, both in one vector for the same reason as `make-requests'.
(define (make-prompt-script answers)
  (vector '() (list-copy answers)))

;; The questions the script was asked, oldest first, as @code{(@var{name}
;; @var{kind} @var{text})} lists.
(define (prompt-questions script)
  (reverse (vector-ref script 0)))

;; The prompt capability of a script: it records the question and answers with
;; the next answer the test wrote down.  A question nobody scripted is an error,
;; because a prompt that invented an answer would make the property prove
;; nothing about the command.
(define (scripted-prompt script)
  (lambda (name kind text)
    (vector-set! script 0 (cons (list name kind text) (vector-ref script 0)))
    (let ((answers (vector-ref script 1)))
      (when (null? answers)
        (error "the prompt was asked a question the test did not script"))
      (vector-set! script 1 (cdr answers))
      (car answers))))

;; A session over the recording host, with a scripted prompt.  This is the
;; in-process counterpart of the socket fixture above: enough to prove the `M-x'
;; path -- name, question, dispatch -- without a transport, while the transcript
;; proves the same commands against the real one.
(define (scripted-session recorded script)
  (make-session #:request (recording-request recorded)
                #:close (lambda () #t)
                #:prompt (scripted-prompt script)))

;; A command's implementation for the properties that register one and never run
;; it.  It answers what it was given, so a property that accidentally dispatches
;; it reads a value instead of a backtrace.
(define (echo-url session url)
  url)

;; ====== The scenarios ======

;; The milestone's scenario: `open-url' then `quit', against a real host, with
;; every message the host received and every fact the buffer ended up with.
;; The order of the calls is the order of the transcript, and the log is read
;; after both because both have returned by then.
(define (open-and-quit-run)
  (call-with-host
   serve-browser
   (lambda (path log)
     (call-with-connection
      path
      (lambda (connection)
        (let* ((session (session-over connection))
               (opened (session-dispatch session 'open-url (list %url)))
               (window (session-window session)))
          (session-dispatch session 'quit '())
          (let* ((requests (logged-requests log))
                 (after (caught
                         (lambda ()
                           (ipc-request connection "quit" '() #:timeout %deadline)))))
            (list (cons "requests" requests)
                  (cons "buffer-view" (buffer-view opened))
                  (cons "buffer-id" (buffer-id opened))
                  (cons "buffer-url" (buffer-url opened))
                  (cons "buffer-load-state" (buffer-load-state opened))
                  (cons "buffer-engine" (buffer-engine opened))
                  (cons "buffer-is-current" (eq? opened (session-buffer session)))
                  (cons "window-shows-buffer" (eq? opened (window-buffer window)))
                  (cons "window-focus" (window-focus? window))
                  (cons "after" after)))))))))

;; Opening a second URL in the same session: one buffer, one view, so the second
;; navigation reuses the handle the first `view.create' answered with.
(define (two-navigations-run)
  (call-with-host
   serve-browser
   (lambda (path log)
     (call-with-connection
      path
      (lambda (connection)
        (let* ((session (session-over connection))
               (first (session-dispatch session 'open-url (list %url)))
               (second (session-dispatch session 'open-url
                                         (list "https://example.org/second"))))
          (let ((requests (logged-requests log)))
            (list (cons "methods" (methods requests))
                  (cons "views" (map (lambda (request)
                                       (assoc-ref (assoc-ref request "params")
                                                  "view"))
                                     requests))
                  (cons "same-buffer" (eq? first second))
                  (cons "url" (buffer-url second))))))))))

;; ====== The suite ======

(define session-suite
  (suite "a Scheme command opens a URL and quits, and the host sees exactly that"
    (test "open-url then quit is view.create, view.command/navigate, quit"
      (let* ((run (open-and-quit-run))
             (requests (assoc-ref run "requests")))
        (assert-equal #:expect '("view.create" "view.command" "quit")
          #:got (methods requests)
          #:name "the host received exactly three requests, in this order")
        (assert-equal #:expect '(1 2 3)
          #:got (ids requests)
          #:name "the ids are the connection's own, one per request")
        (assert-equal #:expect "b1"
          #:got (assoc-ref (params requests 0) "buffer")
          #:name "view.create names the buffer the core minted")
        (assert-equal #:expect "chromium"
          #:got (assoc-ref (params requests 0) "engine")
          #:name "view.create asks for the engine's schema name")
        (assert-equal #:expect %view
          #:got (assoc-ref (params requests 1) "view")
          #:name "view.command names the view handle the host answered with")
        (assert-equal #:expect "navigate"
          #:got (assoc-ref (params requests 1) "command")
          #:name "the command is navigate")
        (assert-equal #:expect (list (cons "url" %url))
          #:got (assoc-ref (params requests 1) "arguments")
          #:name "the URL travels in the command's own arguments")
        (assert-equal #:expect '()
          #:got (params requests 2)
          #:name "quit takes an empty params object, not an absent one")))
    (test "the handle the host answered with lands in the buffer, and the buffer is current"
      (let ((run (open-and-quit-run)))
        (assert-equal #:expect %view
          #:got (assoc-ref run "buffer-view")
          #:name "the buffer holds the view handle the host answered with")
        (assert-equal #:expect "b1"
          #:got (assoc-ref run "buffer-id")
          #:name "the buffer's id is the one view.create named")
        (assert-equal #:expect %url
          #:got (assoc-ref run "buffer-url")
          #:name "the buffer remembers the URL it was asked to open")
        (assert-equal #:expect 'started
          #:got (assoc-ref run "buffer-load-state")
          #:name "the core has asked for a load, and says so")
        (assert-equal #:expect "chromium"
          #:got (assoc-ref run "buffer-engine")
          #:name "the buffer was built for the engine the host was asked for")
        (assert-equal #:expect #t
          #:got (assoc-ref run "buffer-is-current")
          #:name "the buffer is the session's current buffer")
        (assert-equal #:expect #t
          #:got (assoc-ref run "window-shows-buffer")
          #:name "and the session's window shows it")
        (assert-equal #:expect #t
          #:got (assoc-ref run "window-focus")
          #:name "with the one window there is, focused")))
    (test "quit asks the host and then closes the connection"
      (let* ((run (open-and-quit-run))
             (after (assoc-ref run "after")))
        (assert-equal #:expect '("view.create" "view.command" "quit")
          #:got (methods (assoc-ref run "requests"))
          #:name "quit was asked of the host before the socket closed")
        (assert-true (ipc-error? after)
          #:name "a request after quit fails, which is what a closed connection does")
        (assert-equal #:expect 'closed
          #:got (ipc-error-kind after)
          #:name "the failure is the transport's named closed, not a timeout")))
    (test "a second navigation reuses the buffer's view instead of creating another"
      (let ((run (two-navigations-run)))
        (assert-equal #:expect '("view.create" "view.command" "view.command")
          #:got (assoc-ref run "methods")
          #:name "one buffer asks for one view, and both navigations use it")
        (assert-equal #:expect (list %view %view)
          #:got (cdr (assoc-ref run "views"))
          #:name "both navigations name the handle view.create answered with")
        (assert-equal #:expect #t
          #:got (assoc-ref run "same-buffer")
          #:name "the second URL opens in the buffer the session already had")
        (assert-equal #:expect "https://example.org/second"
          #:got (assoc-ref run "url")
          #:name "and the buffer's URL is the one it was last asked for")))
    (test "the registry the session owns enumerates both commands, documented"
      (let* ((session (quiet-session))
             (commands (command-registry-commands (session-registry session))))
        (assert-equal #:expect '(open-url quit)
          #:got (map command-name commands)
          #:name "both commands are enumerated, which is what M-x will read")
        (assert-equal #:expect '((url) ())
          #:got (map command-arguments commands)
          #:name "one takes a URL and the other takes nothing")
        (assert-true (every (lambda (command)
                              (and (string? (command-documentation command))
                                (> (string-length (command-documentation command)) 0)))
                            commands)
          #:name "every command of the core has a docstring")
        (assert-true (eq? (session-command session 'quit)
                          (command-registry-ref (session-registry session) 'quit))
          #:name "the session's lookup is the registry's lookup")))
    (test "a session starts with no buffer and no window"
      (let ((session (quiet-session)))
        (assert-true (session? session)
          #:name "make-session returns a session")
        (assert-equal #:expect #f
          #:got (session-buffer session)
          #:name "nothing has been opened yet")
        (assert-equal #:expect #f
          #:got (session-window session)
          #:name "and so there is no window either")))
    (test "a command is reached by name, and the name and the arity are checked"
      (let ((session (quiet-session)))
        (assert-matches #:pattern (make-regexp "no command named")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'reload '())))
          #:name "an unknown name is refused by name")
        (assert-matches #:pattern (make-regexp "open-url takes 1 argument")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'open-url '())))
          #:name "too few arguments is refused before anything is sent")
        (assert-matches #:pattern (make-regexp "quit takes 0 arguments")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'quit (list %url))))
          #:name "too many arguments is refused too")
        (assert-matches #:pattern (make-regexp "needs a URL")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'open-url (list ""))))
          #:name "an empty URL is refused before a buffer is created")
        (assert-equal #:expect #f
          #:got (session-buffer session)
          #:name "and the refusals left the session untouched")))
    (test "M-x asks for the URL and the command that runs is open-url"
      (let* ((recorded (make-requests))
             (script (make-prompt-script (list %url)))
             (session (scripted-session recorded script))
             (opened (call-interactively session 'open-url)))
        (assert-equal #:expect '((url url "URL"))
          #:got (prompt-questions script)
          #:name "one question, named after the argument, of the url kind, worded once")
        (assert-equal #:expect '("view.create" "view.command")
          #:got (map car (recorded-requests recorded))
          #:name "the command that ran is the one session-dispatch runs")
        (assert-equal #:expect (list (cons "url" %url))
          #:got (assoc-ref (cdr (second (recorded-requests recorded))) "arguments")
          #:name "the answer to the question is the URL the host is asked to load")
        (assert-equal #:expect %url
          #:got (buffer-url opened)
          #:name "and it is the URL the buffer ended up with")
        (assert-true (eq? opened (session-buffer session))
          #:name "the buffer M-x opened is the session's current one")))
    (test "M-x on a command that asks nothing asks nothing, and runs it"
      (let* ((recorded (make-requests))
             (script (make-prompt-script '()))
             (session (scripted-session recorded script)))
        (call-interactively session 'quit)
        (assert-length #:expect 0
          #:got (prompt-questions script)
          #:name "quit has an empty interactive spec, so the prompt was not asked")
        (assert-equal #:expect '("quit")
          #:got (map car (recorded-requests recorded))
          #:name "and the command ran: the same request quit sends when dispatched")))
    (test "M-x refuses what it cannot ask for, by name"
      (let* ((recorded (make-requests))
             (script (make-prompt-script '()))
             (session (scripted-session recorded script)))
        (define-command (session-registry session) 'helper '(url)
                        "Open URL, from the REPL only."
                        echo-url)
        (assert-matches #:pattern (make-regexp "no command named")
          #:got (refusal-message (lambda () (call-interactively session 'reload)))
          #:name "an unknown name is refused by name")
        (assert-matches #:pattern (make-regexp "is not interactive")
          #:got (refusal-message (lambda () (call-interactively session 'helper)))
          #:name "a command with no interactive spec cannot be reached from M-x")
        (assert-length #:expect 0
          #:got (recorded-requests recorded)
          #:name "and neither refusal sent the host anything"))
      (let ((session (quiet-session)))
        (assert-matches #:pattern (make-regexp "no prompt to ask with")
          #:got (refusal-message (lambda () (call-interactively session 'open-url)))
          #:name "a core with no prompt says so instead of guessing an argument")))
    (test "M-x checks the answer against the kind of the question"
      (let* ((recorded (make-requests))
             (script (make-prompt-script (list "")))
             (session (scripted-session recorded script)))
        (assert-matches #:pattern (make-regexp "URL read for the command open-url")
          #:got (refusal-message (lambda () (call-interactively session 'open-url)))
          #:name "an empty URL is refused before the command runs")
        (assert-length #:expect 0
          #:got (recorded-requests recorded)
          #:name "so the host is never asked to load an empty URL"))
      (assert-matches #:pattern (make-regexp "prompt is a procedure")
        #:got (session-refusal-message
               (lambda () (make-session #:request (lambda (method parameters) '())
                                        #:close (lambda () #t)
                                        #:prompt "read a URL")))
        #:name "a prompt capability that is not a procedure is refused by make-session"))))

(define (spec)
  (veritas-run session-suite))
