;; anansi -- the session and its two commands, spec for `(anansi session)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec M0-07 is *done when* it passes: "a Scheme command opens a URL and
;; quits, and a fake-host test asserts the message sequence" (README.md, M0-07).
;;
;; So the centrepiece here is not a mock of the session but a conversation.  A
;; fake host runs in a thread over a real Unix domain socket, in the shape the IPC
;; spec established: it reads the handshake, answers it, answers each request with
;; a scripted value, and records every message it received in the order it
;; received them.  The core side is the real one -- a real `(anansi ipc)'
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
;; M1-01 is the *done when* of its own milestone: "C-x 2 shows two engine views,
;; focus moves between them, and a resize message reaches both engines".  Those
;; three claims are proved at the end of this file against a *scripted* host -- a
;; request procedure that mints a fresh view handle per `view.create` and a send
;; recorder -- with no socket, no display and no engine.  The key is pressed the
;; way the browser presses it (`keymap-ref' on the emacs scheme, then
;; `session-dispatch' on the name it answers), so a binding that named nothing
;; would fail here rather than in the host's routing table.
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
  #:use-module (anansi ipc)
  #:use-module (anansi buffer)
  #:use-module (anansi window)
  #:use-module (anansi frame)
  #:use-module (anansi command)
  #:use-module (anansi keys)
  #:use-module (anansi history)
  #:use-module (anansi tab)
  #:use-module (anansi prompt)
  #:use-module (anansi find)
  #:use-module (anansi mode)
  #:use-module (anansi hook)
  #:use-module (anansi config)
  #:use-module ((anansi preset)
                #:select (define-ui-preset make-ui-preset-registry))
  #:use-module (anansi face)
  ;; The sitemap reading's two ends (M6-07): the outline file a job's child writes
  ;; and the tree the property builds in its place, so a property drives the same
  ;; file the child would have left.
  #:use-module ((anansi outline-file)
                #:select (write-outline-file! default-outline-file))
  #:use-module ((anansi tree)
                #:select (make-tree tree-add! tree-node-id))
  #:use-module ((anansi file) #:select (ensure-directory))
  #:use-module (anansi session)
  #:use-module (web uri)
  #:use-module (anansi privacy)
  #:use-module (anansi password)
  #:use-module (anansi proxy)
  #:use-module ((anansi failures) #:select (make-ipc-error))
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

;; The sentence of the `command-error' THUNK raised, in the same shape as
;; `refusal-message', but returning `#f' rather than raising when it did not.
;; A host refusal a command rolled back is this key, not the transport's
;; `ipc-error': the host is alive, the command is what failed.
(define (caught-command thunk)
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
    (format #f "~a/anansi-session-~a-~a-~a.sock"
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

;; The events in LOG, oldest first: the messages the core *sent*, which carry an
;; event name and no id.  M1-01's `view.show' and `view.focus' are these.
(define (logged-events log)
  (filter (lambda (message) (and (list? message) (assoc "event" message)))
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
;; else, which is what the real host answers (README.md, the IPC).
(define (answer-for request)
  (let ((id (assoc-ref request "id")))
    (list (cons "id" id)
          (cons "ok" #t)
          (cons "value" (if (equal? "view.create" (assoc-ref request "method"))
                          (list (cons "view" %view))
                          '())))))

;; Read a message, record it, answer it *when it is a request*, and keep doing that
;; until the core goes away.  The recording happens before the answer, so the log
;; is complete by the time the core's request returns -- which is what lets a test
;; read the log without waiting for anything.
;;
;; An event the core sends (`view.show', `view.focus') is recorded and *not*
;; answered: it has no id and no reply, and a fake host that answered one would be
;; a host the protocol does not describe (the core would read the reply as an
;; answer to a request nobody made).
(define (serve-browser port log)
  (let loop ()
    (let ((message (read-message port)))
      (when message
        (log! log message)
        (when (assoc "method" message)
          (write-message port (answer-for message)))
        (loop)))))

;; A host that drives the mock and answers every `view.create` for it, but can
;; attach only *one* chromium view before refusing the engine by name.  The
;; single success is what makes the cleanup path testable: a switch of two panes
;; creates the first new view, is refused on the second, and has to destroy the
;; one it created without touching either pane.
(define (make-refusing-host)
  (vector 0 0))

(define (refusing-answer request host)
  (let* ((id (assoc-ref request "id"))
         (method (assoc-ref request "method"))
         (parameters (assoc-ref request "params")))
    (if (and (equal? "view.create" method)
          (equal? "chromium" (and (list? parameters)
                               (assoc-ref parameters "engine"))))
      (if (= 0 (vector-ref host 1))
        (begin
          (vector-set! host 1 1)
          (let ((number (+ 1 (vector-ref host 0))))
            (vector-set! host 0 number)
            (list (cons "id" id)
                  (cons "ok" #t)
                  (cons "value" (list (cons "view" (format #f "v~a" number)))))))
        (list (cons "id" id)
              (cons "ok" #f)
              (cons "error" (list (cons "kind" "capability-missing")
                                  (cons "message"
                                        (string-append
                                         "this host drives the mock engine and "
                                         "cannot attach a chromium view"))
                                  (cons "reason" "chromium")))))
      (if (equal? "view.create" method)
        (let ((number (+ 1 (vector-ref host 0))))
          (vector-set! host 0 number)
          (list (cons "id" id)
                (cons "ok" #t)
                (cons "value" (list (cons "view" (format #f "v~a" number))))))
        (list (cons "id" id) (cons "ok" #t) (cons "value" '()))))))

(define (serve-refusing-browser port log)
  (let ((host (make-refusing-host)))
    (let loop ()
      (let ((message (read-message port)))
        (when message
          (log! log message)
          (when (assoc "method" message)
            (write-message port (refusing-answer message host)))
          (loop))))))

;; A host that creates views but refuses the navigate that follows.  It is the
;; failure after the create phase, where the switch must put the old views back
;; instead of leaving a half-shown page.
(define (navigate-refusing-answer request host)
  (let* ((id (assoc-ref request "id"))
         (method (assoc-ref request "method"))
         (parameters (assoc-ref request "params")))
    (cond
      [(and (equal? "view.command" method)
         (vector-ref host 1)
         (equal? "navigate" (and (list? parameters)
                              (assoc-ref parameters "command"))))
       (list (cons "id" id)
             (cons "ok" #f)
             (cons "error" (list (cons "kind" "capability-missing")
                                 (cons "message" "this host cannot navigate a view")
                                 (cons "reason" "navigate"))))]
      [(equal? "view.create" method)
       ;; The switch asks for the mock; from then on a navigate is refused.
       (when (equal? "mock" (and (list? parameters)
                              (assoc-ref parameters "engine")))
         (vector-set! host 1 #t))
       (let ((number (+ 1 (vector-ref host 0))))
         (vector-set! host 0 number)
         (list (cons "id" id)
               (cons "ok" #t)
               (cons "value" (list (cons "view" (format #f "v~a" number))))))]
      [else (list (cons "id" id) (cons "ok" #t) (cons "value" '()))])))

(define (serve-navigate-refusing-browser port log)
  (let ((host (vector 0 #f)))
    (let loop ()
      (let ((message (read-message port)))
        (when message
          (log! log message)
          (when (assoc "method" message)
            (write-message port (navigate-refusing-answer message host)))
          (loop))))))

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
;; joined before the next test: every host here ends when the core closes the
;; connection, and a host still writing after its test has finished is how a
;; closed port shows up in the next file's output.
;;
;; `dynamic-wind*' rather than `dynamic-wind', for the reason in the file's
;; opening note: under a plain wind this guard would unlink the path every time
;; the fiber carrying the test was suspended, and starting the host's thread
;; suspends it.
(define (call-with-host serve thunk)
  (let* ((path (fresh-socket-path))
         (listener (listen-at path))
         (log (make-log))
         (host-thread #f))
    (unless (file-exists? path)
      (error "the fake host bound a socket that is not there" path))
    (dynamic-wind*
     (lambda () #t)
     (lambda ()
       (set! host-thread
             (call-with-new-thread
              (lambda () (run-host listener serve log))))
       (thunk path log))
     (lambda ()
       ;; Closing the listener first unblocks a host still waiting in accept
       ;; when the test failed before it connected; joining first would hang.
       (catch #t
              (lambda () (close-port listener))
              (lambda (key . arguments) #f))
       (when host-thread
         (catch #t
                (lambda () (join-thread host-thread))
                (lambda (key . arguments) #f)))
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
;; transport over CONNECTION.  The three procedures are the whole of the session's
;; host access -- `(anansi session)' does not import the transport, so that the
;; stable API can be loaded without a socket -- and handing over the real ones is
;; what makes the transcript below a transcript.
(define* (session-over connection #:key (engine "chromium"))
  (make-session
   #:request (lambda (method parameters)
               (ipc-request connection method parameters #:timeout %generous))
   #:send (lambda (message) (ipc-send connection message))
   #:close (lambda () (ipc-close connection))
   #:engine engine))

;; A session whose host never answers and never closes: for the properties that
;; are about dispatch and refusal and never send anything.  It has no `#:send'
;; either, which is why it is also the fixture the no-send refusals use.  A request
;; through it is an error, so a property that accidentally sends one says so.
(define (quiet-session)
  (make-session #:request (lambda (method parameters)
                            (error "the quiet session was asked to talk: ~a" method))
                #:close (lambda () #t)))

;; ====== The reload fixture (M3-05) ======

;; How many configuration files this process has asked for, for the reason the
;; socket counter exists: two tests must not share a path.
(define %config-files 0)

;; Run THUNK with a real configuration file holding TEXT, and remove it after.
;; The file is rewritten in place by a test, which is what a reload is about, so
;; the path is handed over rather than the text alone.
(define (call-with-config-file text thunk)
  (set! %config-files (+ %config-files 1))
  (let* ((now (gettimeofday))
         (nanoseconds (+ (* (car now) 1000000) (cdr now)))
         (path (format #f "~a/anansi-session-config-~a-~a-~a.scm"
                       (temporary-directory) (getpid) nanoseconds %config-files)))
    (call-with-output-file path (lambda (port) (display text port)))
    (dynamic-wind*
     (lambda () #t)
     (lambda () (thunk path))
     (lambda () (when (file-exists? path) (delete-file path))))))

;; Write TEXT to PATH, replacing what was there.
(define (write-text path text)
  (call-with-output-file path (lambda (port) (display text port))))

;; How many times NEEDLE appears in HAYSTACK, without overlap.
(define (count-occurrences haystack needle)
  (let loop ((start 0) (count 0))
    (let ((at (string-contains haystack needle start)))
      (if at
        (loop (+ at (string-length needle)) (+ count 1))
        count))))

;; The start page SESSION's configuration and trees render, decoded from its data
;; URL so a test can read the document the engine would load.
(define (start-page-html session)
  (let ((url (session-start-page-url session))
        (prefix "data:text/html;charset=utf-8,"))
    (uri-decode (substring url (string-length prefix)))))

;; A session on the recording host that knows which file its configuration came
;; from, and holds the actual `<config>` a start-up load produces.  The config
;; values are what a reload compares against, so a test that faked them would
;; prove only that the fake agrees with itself.
(define* (reloading-session path #:key (key-scheme 'emacs) (send #f))
  (make-session #:request (lambda (method parameters) '())
                #:close (lambda () #t)
                #:send send
                #:config (load-config-file path)
                #:config-file path
                #:key-scheme key-scheme))

;; The binding a keymap snapshot gives SEQUENCE, or `#f` when it gives none.
(define (snapshot-binding session sequence)
  (assoc-ref (assoc-ref (session-keymap-snapshot session) "bindings") sequence))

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

;; A session over the recording host, with a scripted prompt and a recorder for the
;; events it sends.  This is the in-process counterpart of the socket fixture
;; above: enough to prove the `M-x' path -- name, question, dispatch -- without a
;; transport, while the transcript proves the same commands against the real one.
(define (scripted-session recorded script)
  (make-session #:request (recording-request recorded)
                #:close (lambda () #t)
                #:prompt (scripted-prompt script)
                #:send (lambda (message) #t)))

;; A recording session whose page answers an `evaluate' with ANSWER, the string
;; a page script returns.  The scroll-to-an-edge commands are the ones that need
;; it: every other request stays the empty object the recording host answers.
(define* (page-script-session recorded #:key (answer "scrolled"))
  (make-session
   #:request (lambda (method parameters)
               (vector-set! recorded 0
                            (cons (cons method parameters) (vector-ref recorded 0)))
               (cond
                 [(equal? "view.create" method)
                  (list (cons "view" %view))]
                 [(and (equal? "view.command" method)
                    (equal? "evaluate" (assoc-ref parameters "command")))
                  (list (cons "value" answer))]
                 [else '()]))
   #:close (lambda () #t)
   #:send (lambda (message) #t)))

;; ====== The M1-01 conversation, with no socket either ======

;; One scripted core-to-host conversation: the requests it made (oldest first in
;; `conversation-requests'), the events it sent (`conversation-sent'), and how many
;; views the fake host has minted.  One vector, so the closures can extend it
;; without either of them rebinding a variable.
(define (make-conversation)
  (vector '() '() 0))

(define (conversation-requests conversation)
  (reverse (vector-ref conversation 0)))

(define (conversation-sent conversation)
  (reverse (vector-ref conversation 1)))

;; The requests made, as @code(@var{method} . @var{params})} pairs.
(define (conversation-methods conversation)
  (map car (conversation-requests conversation)))

;; The @code{view.command} requests, as @code(@var{view} @var{command})} pairs,
;; so a property can say which view was told to do what without reading a nested
;; association list.
(define (conversation-commands conversation)
  (map (lambda (request)
         (let ((params (cdr request)))
           (list (assoc-ref params "view") (assoc-ref params "command"))))
       (filter (lambda (request) (equal? "view.command" (car request)))
               (conversation-requests conversation))))

;; The events sent, by name: `view.show' and `view.focus' for M1-01.
(define (conversation-events conversation name)
  (filter (lambda (message) (equal? name (assoc-ref message "event")))
          (conversation-sent conversation)))

;; Forget what was sent, so that a property can assert on one command's messages
;; without subtracting the ones the scenario needed to get there.
(define (forget-sent! conversation)
  (vector-set! conversation 1 '()))

;; Forget the requests a fake host recorded, so that a property about one
;; command's protocol does not have to subtract the setup that got there.
(define (forget-requests! conversation)
  (vector-set! conversation 0 '()))

;; The navigate URL of the newest `view.command' in RECORDED, or #f.
(define (last-navigate-url recorded)
  (let ((requests (filter (lambda (request)
                            (equal? "view.command" (car request)))
                          (recorded-requests recorded))))
    (and (pair? requests)
      (assoc-ref (assoc-ref (cdr (last requests)) "arguments") "url"))))

;; The navigate URL of the newest `view.command' in CONVERSATION, or #f.
(define (last-request-url conversation method)
  (let ((requests (filter (lambda (request)
                            (equal? method (car request)))
                          (conversation-requests conversation))))
    (and (pair? requests)
      (assoc-ref (assoc-ref (cdr (last requests)) "arguments") "url"))))

;; The `view.suspend' events, as view handles, in the order the host read them.
(define (suspends conversation)
  (map (lambda (message) (assoc-ref message "view"))
       (conversation-events conversation "view.suspend")))

;; The `view.resume' events, as view handles, in the order the host read them.
(define (resumes conversation)
  (map (lambda (message) (assoc-ref message "view"))
       (conversation-events conversation "view.resume")))

;; The `view.show' events as @code(@var{view} @var{rect})} pairs, in the order the
;; host read them, with the rectangle as a plain list so a property can spell it.
(define (shows conversation)
  (map (lambda (message)
         (list (assoc-ref message "view")
               (vector->list (assoc-ref message "rect"))))
       (conversation-events conversation "view.show")))

;; The `view.show' events as @code(@var{view} @var{buffer})} pairs, in the order
;; the host read them: the buffer id is the one `view.show' now carries so the
;; window can tell a split whose panes share a page from an independent one.
(define (shown-buffers conversation)
  (map (lambda (message)
         (list (assoc-ref message "view") (assoc-ref message "buffer")))
       (conversation-events conversation "view.show")))

;; The `view.focus' events as @code(@var{view} @var{focused})} pairs.
(define (focuses conversation)
  (map (lambda (message)
         (list (assoc-ref message "view") (assoc-ref message "focused")))
       (conversation-events conversation "view.focus")))

;; The `tab.strip' snapshots' rows, oldest first, each row as an alist.
(define (strips conversation)
  (map (lambda (message)
         (map (lambda (row) row)
              (vector->list (assoc-ref message "tabs"))))
       (conversation-events conversation "tab.strip")))

;; The host side of an M1-01 session: it writes the request down and answers
;; `view.create' with a *fresh* handle per call -- v1, v2, ... -- because the whole
;; point of two panes on one buffer is that each gets its own view.
(define (conversation-request conversation)
  (lambda (method parameters)
    (vector-set! conversation 0
                 (cons (cons method parameters) (vector-ref conversation 0)))
    (if (equal? "view.create" method)
      (let ((number (+ 1 (vector-ref conversation 2))))
        (vector-set! conversation 2 number)
        (list (cons "view" (format #f "v~a" number))))
      '())))

;; The `#:send' capability of the same session: it records the message and answers
;; nothing, exactly as `ipc-send' does.
(define (conversation-send conversation)
  (lambda (message)
    (vector-set! conversation 1 (cons message (vector-ref conversation 1)))))

;; A session over that scripted host.
(define* (conversation-session conversation
                               #:key (idle-seconds 1800)
                               (open-new-tab-policy 'child)
                               (split-buffer 'same)
                               (config #f) (config-file #f))
  (make-session #:request (conversation-request conversation)
                #:close (lambda () #t)
                #:send (conversation-send conversation)
                #:idle-seconds idle-seconds
                #:open-new-tab-policy open-new-tab-policy
                #:split-buffer split-buffer
                #:config config
                #:config-file config-file))

;; A session over the same scripted host, but one request is refused with a
;; `capability-missing' the way a real host refuses a capability.  The transport
;; value is built here rather than through a socket because these properties are
;; about what the command does with a refusal, not about how it arrives.
(define (refusing-session conversation refuse?)
  (let ((request (conversation-request conversation)))
    (make-session
     #:request (lambda (method parameters)
                 (if (refuse? method parameters)
                   (throw 'ipc-error
                          (make-ipc-error 'capability-missing
                                          "this host refuses the request"
                                          "test"))
                   (request method parameters)))
     #:close (lambda () #t)
     #:send (conversation-send conversation))))

;; Press a key the way the browser does: the emacs keymap says which command a
;; sequence runs and the session dispatches it by name.  A binding that named a
;; command nobody registered fails here, and calling the command procedure directly
;; would prove nothing about the binding.
(define (press session keymap sequence)
  (let ((name (keymap-ref keymap sequence)))
    (unless name
      (error "the emacs keymap binds no command to" sequence))
    (session-dispatch session name '())))

;; Every `view.command' the session sent for `find', oldest first, as
;; `(view . arguments)' pairs (M2-04).  A find is read by its arguments -- the
;; query, the orientation and the two options -- so the request is taken apart here
;; instead of at every property.
(define (find-requests conversation)
  (filter-map (lambda (request)
                (and (equal? "view.command" (car request))
                  (equal? "find" (assoc-ref (cdr request) "command"))
                  (cons (assoc-ref (cdr request) "view")
                        (assoc-ref (cdr request) "arguments"))))
              (conversation-requests conversation)))

;; The arguments of the newest find the session sent, or #f when it sent none.
(define (last-find-arguments conversation)
  (let ((requests (find-requests conversation)))
    (and (pair? requests) (cdr (last requests)))))

;; Every `view.command' the session sent for `proxy', oldest first, as
;; `(view . arguments)' pairs (M5-04).  A proxy request is read by its arguments --
;; the kind, and the endpoint when it is not direct -- so it is taken apart here.
(define (proxy-requests conversation)
  (filter-map (lambda (request)
                (and (equal? "view.command" (car request))
                  (equal? "proxy" (assoc-ref (cdr request) "command"))
                  (cons (assoc-ref (cdr request) "view")
                        (assoc-ref (cdr request) "arguments"))))
              (conversation-requests conversation)))

;; How many visits HISTORY holds: the adjacency list is the kind, the version and
;; then one clause per visit, so the count is what follows the two.
(define (visit-count history)
  (length (cddr (history->sexp history))))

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
;;
;; "Every message" means the events too: M1-01 has the core telling the host where
;; the view sits, so the log is split into the requests (`logged-requests') and the
;; events (`logged-events') and both are returned.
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
                 (events (logged-events log))
                 (after (caught
                         (lambda ()
                           (ipc-request connection "quit" '() #:timeout %deadline)))))
            (list (cons "requests" requests)
                  (cons "events" events)
                  (cons "window-view" (window-view window))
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

;; The stop transcript: open a URL, then stop its load, over the real transport.
;; The empty `arguments' object and the untouched URL are the claims, so this
;; fixture proves both on the wire instead of only in a scripted host's alist.
(define (stop-run)
  (call-with-host
   serve-browser
   (lambda (path log)
     (call-with-connection
      path
      (lambda (connection)
        (let* ((session (session-over connection))
               (opened (session-dispatch session 'open-url (list %url))))
          (session-dispatch session 'stop '())
          (let* ((requests (logged-requests log))
                 (stop-request (last requests))
                 (params (assoc-ref stop-request "params")))
            (list (cons "methods" (methods requests))
                  (cons "view" (assoc-ref params "view"))
                  (cons "command" (assoc-ref params "command"))
                  (cons "arguments" (assoc-ref params "arguments"))
                  (cons "url" (buffer-url opened))
                  (cons "load-state" (buffer-load-state opened))))))))))

;; The reload transcript: open a URL, then reload, over the real transport.  The
;; empty `arguments' object is the claim, so this fixture exists to prove it on the
;; wire instead of only in the alist a scripted host is handed.
(define (reload-run)
  (call-with-host
   serve-browser
   (lambda (path log)
     (call-with-connection
      path
      (lambda (connection)
        (let* ((session (session-over connection))
               (opened (session-dispatch session 'open-url (list %url))))
          (session-dispatch session 'reload '())
          (let* ((requests (logged-requests log))
                 (reload-request (last requests))
                 (params (assoc-ref reload-request "params")))
            (list (cons "methods" (methods requests))
                  (cons "view" (assoc-ref params "view"))
                  (cons "command" (assoc-ref params "command"))
                  (cons "arguments" (assoc-ref params "arguments"))
                  (cons "url" (buffer-url opened))
                  (cons "load-state" (buffer-load-state opened))))))))))

;; The switch an engine the host cannot attach: open a page on the mock, split
;; it, then ask for chromium.  The host attaches one chromium view and refuses
;; the second, so the scenario proves both halves of the refusal: the buffer and
;; its two views are untouched, and the view the host did create is destroyed
;; instead of being leaked.
(define (switch-refusal-run)
  (call-with-host
   serve-refusing-browser
   (lambda (path log)
     (call-with-connection
      path
      (lambda (connection)
        (let* ((session (session-over connection #:engine "mock"))
               (keymap (key-scheme 'emacs)))
          (session-dispatch session 'open-url (list %url))
          (press session keymap "C-x 2")
          (let* ((buffer (session-buffer session))
                 (views (map window-view (frame-windows (session-frame session))))
                 (before-requests (length (logged-requests log)))
                 (before-events (length (logged-events log)))
                 (failure (caught-command
                           (lambda ()
                             (session-dispatch session 'switch-engine
                                               (list "chromium"))))))
            (list (cons "failure" failure)
                  (cons "buffer" (eq? buffer (session-buffer session)))
                  (cons "buffer-id" (buffer-id buffer))
                  (cons "buffer-url" (buffer-url buffer))
                  (cons "buffer-engine" (buffer-engine buffer))
                  (cons "buffer-load-state" (buffer-load-state buffer))
                  (cons "views" views)
                  (cons "windows" (map window-view (frame-windows (session-frame session))))
                  (cons "requests"
                        (list-tail (logged-requests log) before-requests))
                  ;; The switch itself sends no event; the split's own events may
                  ;; still be in flight when the host logs the last request, so the
                  ;; count is not the claim.  No event may name a *new* view.
                  (cons "new-events"
                        (filter (lambda (message)
                                  (member (assoc-ref message "view") '("v3")))
                                (list-tail (logged-events log) before-events)))))))))))

;; The same two-pane switch, but the host accepts every create and refuses the
;; first navigate.  The switch has already placed the new views by then, so the
;; rollback is what this fixture reads: the buffer and its panes must be exactly
;; what they were, and the new views must be gone.
(define (navigate-refusal-run)
  (call-with-host
   serve-navigate-refusing-browser
   (lambda (path log)
     (call-with-connection
      path
      (lambda (connection)
        (let* ((session (session-over connection))
               (opened (session-dispatch session 'open-url (list %url)))
               (before (length (logged-requests log)))
               (failure (caught-command
                         (lambda ()
                           (session-dispatch session 'switch-engine (list "mock"))))))
          (list (cons "failure" failure)
                (cons "buffer-engine" (buffer-engine opened))
                (cons "windows" (map window-view (frame-windows (session-frame session))))
                (cons "requests"
                      (map (lambda (request) (assoc-ref request "method"))
                           (list-tail (logged-requests log) before))))))))))

;; ====== The suite ======

(define session-suite
  ;; Sequential: these tests start real processes, bind sockets and share the
  ;; process environment, so a fiber's interleaving is not a test's business.
  (suite "a Scheme command opens a URL and quits, and the host sees exactly that"
    #:concurrent? #f
    (test "which-key settings travel from the config file into the snapshot"
      (call-with-config-file "(anansi! 'which-key #f 'which-key-delay 0)\n"
                             (lambda (path)
                               (let ((session (reloading-session path)))
                                 (assert-equal
                                   #:expect '(("enabled" . #f)
                                              ("delay-ms" . 0)
                                              ("max-chars" . 72)
                                              ("max-rows" . 12)
                                              ("max-lines" . 14))
                                   #:got (assoc-ref
                                          (session-keymap-snapshot session)
                                          "which-key")
                                   #:name
                                   "the snapshot carries the rows the file chose")))))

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
    (test "open-url tells the host where the view sits, and that it has focus"
      (let* ((run (open-and-quit-run))
             (events (assoc-ref run "events")))
        (assert-length #:expect 4
          #:got events
          #:name (string-append "one navigation sends a view.show, a view.focus, "
                                "the visit delta and the changed strip"))
        (assert-equal #:expect "view.show"
          #:got (assoc-ref (car events) "event")
          #:name "the message is the event the core sends, not a request")
        (assert-equal #:expect %view
          #:got (assoc-ref (car events) "view")
          #:name "it names the handle the host answered with")
        (assert-equal #:expect '#(0 0 1280 800)
          #:got (assoc-ref (car events) "rect")
          #:name "and the rectangle of the one pane, which is the whole frame")
        (assert-equal #:expect "view.focus"
          #:got (assoc-ref (cadr events) "event")
          #:name "the pane is then told it has the keyboard, before the page is asked for")
        (assert-equal #:expect #t
          #:got (assoc-ref (cadr events) "focused")
          #:name "the first view is the focused one, because its window is")
        (assert-equal #:expect "tree.append"
          #:got (assoc-ref (caddr events) "event")
          #:name "and the visit the index is built from")
        (let ((strip (car (filter (lambda (message)
                                    (equal? "tab.strip"
                                            (assoc-ref message "event")))
                                  events))))
          (assert-true (and strip #t)
            #:name "the URL change moved the one row, so the strip follows")
          (assert-equal #:expect "https://example.org/"
            #:got (assoc-ref (vector-ref (assoc-ref strip "tabs") 0) "title")
            #:name "the row names the address before a title arrives"))))
    (test "the handle the host answered with is the window's, and the buffer is current"
      (let ((run (open-and-quit-run)))
        (assert-equal #:expect %view
          #:got (assoc-ref run "window-view")
          #:name "the pane holds the view handle the host answered with")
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
    (test "M-x reload asks the engine for the page again, asking nothing"
      (let* ((recorded (make-requests))
             (script (make-prompt-script (list %url)))
             (session (scripted-session recorded script))
             (opened (call-interactively session 'open-url)))
        ;; The URL the engine last reported is the one a reload starts from, and the
        ;; core's buffer keeps it: reload sends no URL of its own.
        (set-buffer-url! opened "https://example.org/redirected")
        (let ((before (length (recorded-requests recorded)))
              (questions (length (prompt-questions script))))
          (let ((reloaded (call-interactively session 'reload)))
            (assert-true (eq? opened reloaded)
              #:name "reload answers the buffer it reloaded")
            (assert-equal #:expect questions
              #:got (length (prompt-questions script))
              #:name "its empty interactive spec asks no question")
            (assert-equal #:expect (+ before 1)
              #:got (length (recorded-requests recorded))
              #:name "one more request, which is the reload")
            (let* ((requests (recorded-requests recorded))
                   (last-request (last requests))
                   (params (cdr last-request)))
              (assert-equal #:expect "view.command"
                #:got (car last-request)
                #:name "reload uses the command method the host already has")
              (assert-equal #:expect "reload"
                #:got (assoc-ref params "command")
                #:name "and the host's own reload command inside it")
              (assert-equal #:expect %view
                #:got (assoc-ref params "view")
                #:name "addressed to the focused window's view")
              (assert-equal #:expect '()
                #:got (assoc-ref params "arguments")
                #:name "with no URL: the engine reloads the page it is showing"))
            (assert-equal #:expect "https://example.org/redirected"
              #:got (buffer-url reloaded)
              #:name "the core's URL is the engine's last report, not a new navigation")
            (assert-equal #:expect 'started
              #:got (buffer-load-state reloaded)
              #:name "and the buffer is loading again")))))
    (test "M-x stop asks the engine to cancel the load, asking nothing"
      (let* ((recorded (make-requests))
             (script (make-prompt-script (list %url)))
             (session (scripted-session recorded script))
             (opened (call-interactively session 'open-url)))
        (set-buffer-url! opened "https://example.org/redirected")
        (let ((before (length (recorded-requests recorded)))
              (questions (length (prompt-questions script))))
          (let ((stopped (call-interactively session 'stop)))
            (assert-true (eq? opened stopped)
              #:name "stop answers the buffer it stopped")
            (assert-equal #:expect questions
              #:got (length (prompt-questions script))
              #:name "its empty interactive spec asks no question")
            (assert-equal #:expect (+ before 1)
              #:got (length (recorded-requests recorded))
              #:name "one more request, which is the stop")
            (let* ((requests (recorded-requests recorded))
                   (last-request (last requests))
                   (params (cdr last-request)))
              (assert-equal #:expect "view.command"
                #:got (car last-request)
                #:name "stop uses the command method the host already has")
              (assert-equal #:expect "stop"
                #:got (assoc-ref params "command")
                #:name "and the host's own stop command inside it")
              (assert-equal #:expect %view
                #:got (assoc-ref params "view")
                #:name "addressed to the focused window's view")
              (assert-equal #:expect '()
                #:got (assoc-ref params "arguments")
                #:name "with no URL: stop cancels whatever the engine is loading"))
            (assert-equal #:expect "https://example.org/redirected"
              #:got (buffer-url stopped)
              #:name "the buffer keeps the URL the engine last reported")
            (assert-equal #:expect 'started
              #:got (buffer-load-state stopped)
              #:name "and the load state waits for the engine's own report")))))
    (test "stop sends an empty arguments object over the wire"
      (let ((run (stop-run)))
        (assert-equal #:expect '("view.create" "view.command" "view.command")
          #:got (assoc-ref run "methods")
          #:name "one open and one stop, each its own request")
        (assert-equal #:expect %view
          #:got (assoc-ref run "view")
          #:name "the stop names the handle view.create answered with")
        (assert-equal #:expect "stop"
          #:got (assoc-ref run "command")
          #:name "and the engine's own stop command")
        (assert-equal #:expect '()
          #:got (assoc-ref run "arguments")
          #:name "arguments is an empty JSON object, not a URL")
        (assert-equal #:expect %url
          #:got (assoc-ref run "url")
          #:name "the buffer keeps the page's URL")
        (assert-equal #:expect 'started
          #:got (assoc-ref run "load-state")
          #:name "the engine has not reported the stop yet, so the core still says loading")))
    (test "stop refuses a window that has never shown a page"
      (let ((session (quiet-session)))
        (assert-matches #:pattern (make-regexp "nothing to stop")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'stop '())))
          #:name "a fresh session says there is no page, before talking to a host")))
    (test "stop refuses a window whose view is gone"
      (let* ((recorded (make-requests))
             (session (scripted-session recorded (make-prompt-script (list %url))))
             (opened (call-interactively session 'open-url)))
        (set-window-view! (session-window session) #f)
        (let ((before (length (recorded-requests recorded))))
          (assert-matches #:pattern (make-regexp "has no view")
            #:got (refusal-message
                   (lambda () (session-dispatch session 'stop '())))
            #:name "a window with no view says so by name")
          (assert-equal #:expect before
            #:got (length (recorded-requests recorded))
            #:name "and the refusal created no view")
          (assert-equal #:expect "https://example.org/"
            #:got (buffer-url opened)
            #:name "while the buffer keeps the URL it had"))))
    (test "C-g stops the load through the keymap"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (keymap (key-scheme 'emacs)))
        (session-dispatch session 'open-url (list %url))
        (forget-sent! conversation)
        (press session keymap "C-g")
        (assert-equal #:expect (list "v1" "stop")
          #:got (car (reverse (conversation-commands conversation)))
          #:name "C-g is the stop binding the compiled emacs map routes")))
    (test "reload sends an empty arguments object over the wire"
      (let ((run (reload-run)))
        (assert-equal #:expect '("view.create" "view.command" "view.command")
          #:got (assoc-ref run "methods")
          #:name "one open and one reload, each its own request")
        (assert-equal #:expect %view
          #:got (assoc-ref run "view")
          #:name "the reload names the handle view.create answered with")
        (assert-equal #:expect "reload"
          #:got (assoc-ref run "command")
          #:name "and the engine's own reload command")
        (assert-equal #:expect '()
          #:got (assoc-ref run "arguments")
          #:name "arguments is an empty JSON object, not a URL")
        (assert-equal #:expect %url
          #:got (assoc-ref run "url")
          #:name "the buffer keeps the URL the page was opened with")
        (assert-equal #:expect 'started
          #:got (assoc-ref run "load-state")
          #:name "and the core records that the page is loading")))
    (test "reload refuses a window that has never shown a page"
      (let ((session (quiet-session)))
        (assert-matches #:pattern (make-regexp "nothing to reload")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'reload '())))
          #:name "a fresh session says there is no page, before talking to a host")))
    (test "reload refuses a buffer whose URL is gone"
      (let* ((recorded (make-requests))
             (session (scripted-session recorded (make-prompt-script (list %url))))
             (opened (call-interactively session 'open-url)))
        (set-buffer-url! opened #f)
        (let ((before (length (recorded-requests recorded))))
          (assert-matches #:pattern (make-regexp "has no URL")
            #:got (refusal-message
                   (lambda () (session-dispatch session 'reload '())))
            #:name "a buffer with no URL says so by name")
          (assert-equal #:expect before
            #:got (length (recorded-requests recorded))
            #:name "and the refusal sent nothing"))))
    (test "reload refuses a window whose view is gone"
      (let* ((recorded (make-requests))
             (session (scripted-session recorded (make-prompt-script (list %url))))
             (opened (call-interactively session 'open-url)))
        (set-window-view! (session-window session) #f)
        (let ((before (length (recorded-requests recorded))))
          (assert-matches #:pattern (make-regexp "has no view")
            #:got (refusal-message
                   (lambda () (session-dispatch session 'reload '())))
            #:name "a window with no view says so by name")
          (assert-equal #:expect before
            #:got (length (recorded-requests recorded))
            #:name "and the refusal created no view")
          (assert-equal #:expect "https://example.org/"
            #:got (buffer-url opened)
            #:name "while the buffer keeps the URL it had"))))
    (test "the registry the session owns enumerates every command, documented"
      (let* ((session (quiet-session))
             (commands (command-registry-commands (session-registry session))))
        (assert-equal
          #:expect '(open-url open switch-buffer buffer-activate
                              history-search history-list
                              bookmark-jump
                              execute-extended-command consult consult-open
                              consult-search insert-char insert-emoji
                              context-menu
                              hint hint-new-tab jump-heading describe-bindings
                              reload reload-config messages
                              stop restart back forward visit-tree
                              describe-mode
                              auto-rule-add auto-rule-delete list-auto-rules
                              describe-key
                              describe-face list-faces ui-preset
                              enable-frosted-glass disable-frosted-glass
                              toggle-frosted-glass set-blur set-chrome-opacity
                              set-ui-scale
                              set-accent-color toggle-which-key set-theme
                              describe-policy
                              jobs check-bookmarks sitemap checks job-cancel
                              downloads download-cancel download-open download-reveal
                              permission-decision permissions permission-revoke
                              certificate-exceptions certificate-exception-add
                              certificate-exception-remove
                              password-fill password-save password-list
                              tab-new new-tab tab-close tab-next tab-previous tab-move
                              tab-reparent tab-switch tab-activate tab-group
                              tab-group-rename
                              tab-rename tab-toggle-collapse
                              tab-pin tab-unload tab-reopen zoom
                              scroll-page-down scroll-page-up
                              scroll-to-top scroll-to-end
                              find-in-page find-in-page-backward find-next find-previous
                              find-toggle-case find-toggle-regex
                              switch-engine
                              proxy-tor proxy-direct proxy-state clear-storage save-page
                              devtools accessibility-tree page-tree
                              bookmark-add bookmark-add-folder bookmark-delete
                              bookmark-rename bookmark-move bookmark-list
                              bookmark-save bookmark-import bookmark-export
                              quit
                              split-window-below split-window-right other-window
                              windmove-left windmove-right windmove-up windmove-down
                              new-buffer open-url-new-buffer switch-buffer-here
                              insert-mode normal-mode passthrough-mode escape)
          #:got (map command-name commands)
          #:name "every command is enumerated, which is what M-x will read")
        (assert-equal
          #:expect '((open-url . 1) (buffer-activate . 1)
                     (set-blur . 1) (set-chrome-opacity . 1)
                     (set-ui-scale . 1)
                     (tab-new . 1) (tab-move . 1) (tab-activate . 1)
                     (zoom . 1)
                     (switch-engine . 1) (open-url-new-buffer . 1))
          #:got (filter-map (lambda (command)
                              (let ((count (length (command-arguments command))))
                                (and (> count 0)
                                  (cons (command-name command) count))))
                            commands)
          #:name
          (string-append "only the URL, number, engine and id commands take an "
                         "argument, and each takes exactly one"))
        (assert-true (every (lambda (command)
                              (and (string? (command-documentation command))
                                (> (string-length (command-documentation command)) 0)))
                            commands)
          #:name "every command of the core has a docstring")
        (assert-true (every (lambda (command)
                              (list? (command-interactive-spec command)))
                            commands)
          #:name "and every one of them is reachable from M-x, none asks nothing")
        (assert-true (eq? (session-command session 'quit)
                          (command-registry-ref (session-registry session) 'quit))
          #:name "the session's lookup is the registry's lookup")))
    (test "a session starts with one frame holding the start buffer"
      (let* ((session (quiet-session))
             (buffer (session-buffer session)))
        (assert-true (session? session)
          #:name "make-session returns a session")
        (assert-true (buffer? buffer)
          #:name "the session starts on the start page, not on nothing")
        (assert-equal #:expect "b1"
          #:got (buffer-id buffer)
          #:name "the start buffer is b1, so the first URL opens in b2")
        (assert-equal #:expect "anansi:start"
          #:got (buffer-url buffer)
          #:name "its readable URL names the start page, not the encoded document")
        (assert-equal #:expect 'start
          #:got (buffer-page buffer)
          #:name "and the buffer records which internal page it is on")
        (assert-equal #:expect "data:text/html;charset=utf-8,"
          #:got (substring (buffer-page-url buffer) 0 29)
          #:name "its document is the data URL the engine will load")
        (assert-true (frame-record? (session-frame session))
          #:name "and a frame is what a session lays a page out in")
        (assert-length #:expect 1
          #:got (frame-windows (session-frame session))
          #:name "the frame starts with the one pane the first URL opens in")
        (assert-true (eq? buffer (window-buffer (session-window session)))
          #:name "which is showing the start buffer")
        (assert-true (eq? (frame-focus (session-frame session))
                          (session-window session))
          #:name "session-window is the frame's focused window, not a second copy")))
    (test "a command is reached by name, and the name and the arity are checked"
      (let ((session (quiet-session)))
        (define start (session-buffer session))
        (assert-matches #:pattern (make-regexp "no command named")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'frobnicate '())))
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
        (assert-true (eq? start (session-buffer session))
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
          #:got (refusal-message (lambda () (call-interactively session 'frobnicate)))
          #:name "an unknown name is refused by name")
        (assert-matches #:pattern (make-regexp "is not interactive")
          #:got (refusal-message (lambda () (call-interactively session 'helper)))
          #:name "a command with no interactive spec cannot be reached from M-x")
        (assert-length #:expect 0
          #:got (recorded-requests recorded)
          #:name "and neither refusal sent the host anything"))
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (assert-matches #:pattern (make-regexp "does not provide an argument prompt")
          #:got (refusal-message (lambda () (call-interactively session 'open-url)))
          #:name "a core with no argument prompt says so instead of guessing")
        (show-start-page session)
        (assert-matches #:pattern (make-regexp "does not provide an argument prompt")
          #:got (refusal-message (lambda () (call-interactively session 'zoom)))
          #:name "and zoom refuses by name rather than inventing a factor")))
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
        #:name "a prompt capability that is not a procedure is refused by make-session"))
    (test "make-session refuses an engine name the protocol does not define"
      (assert-matches #:pattern (make-regexp "engine names")
        #:got (session-refusal-message
               (lambda () (make-session #:request (lambda (method parameters) '())
                                        #:close (lambda () #t)
                                        #:engine "foo")))
        #:name "the buffer cannot start on a name no view.create may carry"))

    (test "switch-engine refuses an undefined engine before it asks the host"
      (let* ((recorded (make-requests))
             (script (make-prompt-script '()))
             (session (scripted-session recorded script)))
        (assert-matches #:pattern (make-regexp "protocol's engine names")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'switch-engine (list "foo"))))
          #:name "the command refuses a name outside the schema's engine enum")
        (assert-length #:expect 0
          #:got (recorded-requests recorded)
          #:name "and writes no invalid view.create, because nothing was sent")
        (assert-equal #:expect "chromium"
          #:got (buffer-engine (session-buffer session))
          #:name "the buffer still names the engine it started on")))

    (test "a send capability that is not a procedure is refused by make-session"
      (assert-matches #:pattern (make-regexp "send is a procedure")
        #:got (session-refusal-message
               (lambda () (make-session #:request (lambda (method parameters) '())
                                        #:close (lambda () #t)
                                        #:send "view.show")))
        #:name "the session says what #:send is called with instead of failing later"))
    (test "C-x 2 shows two engine views, one pane each, on the same buffer"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (keymap (key-scheme 'emacs)))
        (session-dispatch session 'open-url (list %url))
        (forget-sent! conversation)
        (press session keymap "C-x 2")
        (let* ((requests (conversation-requests conversation))
               (creates (filter (lambda (request)
                                  (equal? "view.create" (car request)))
                                requests))
               (windows (frame-windows (session-frame session))))
          (assert-length #:expect 2
            #:got windows
            #:name "C-x 2 leaves two panes in the frame")
          (assert-length #:expect 2
            #:got creates
            #:name "and one view.create per pane, because a view belongs to a pane")
          (assert-equal #:expect (list "b1" "b1")
            #:got (map (lambda (request) (assoc-ref (cdr request) "buffer"))
                       creates)
            #:name "both panes ask for a view of the same buffer")
          (assert-equal #:expect (list "v1" "v2")
            #:got (map window-view windows)
            #:name "each pane ended up with its own handle, one per view.create")
          (assert-equal #:expect (list "v2" "navigate")
            #:got (car (reverse (conversation-commands conversation)))
            #:name "the new pane is navigated to the page its buffer is on")
          (assert-equal #:expect (list (list "v1" (list 0 0 1280 400))
                                       (list "v2" (list 0 400 1280 400)))
            #:got (shows conversation)
            #:name "both views are shown, with the rectangle the split gave them")
          (assert-equal #:expect (list (list "v1" #t) (list "v2" #f))
            #:got (focuses conversation)
            #:name "and both are told who has the keyboard: the original, not the new")
          (assert-true (eq? (car windows) (session-window session))
            #:name "C-x 2 keeps focus where it was, as Emacs does"))))
    (test "C-x 3 shows two panes side by side"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (keymap (key-scheme 'emacs)))
        (session-dispatch session 'open-url (list %url))
        (forget-sent! conversation)
        (press session keymap "C-x 3")
        (assert-equal #:expect (list (list "v1" (list 0 0 640 800))
                                     (list "v2" (list 640 0 640 800)))
          #:got (shows conversation)
          #:name "the two views are placed left and right of each other")
        (assert-equal #:expect '("v1" "v2")
          #:got (map window-view (frame-windows (session-frame session)))
          #:name "and each pane has its own view")))
    (test "C-x o moves focus and tells the host both ways"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (keymap (key-scheme 'emacs)))
        (session-dispatch session 'open-url (list %url))
        (press session keymap "C-x 2")
        (let ((original (session-window session))
              (new (second (frame-windows (session-frame session)))))
          (forget-sent! conversation)
          (press session keymap "C-x o")
          (assert-equal #:expect (list (list "v1" #f) (list "v2" #t))
            #:got (focuses conversation)
            #:name "the pane that lost focus is told #f, and the new one #t")
          (assert-length #:expect 0
            #:got (shows conversation)
            #:name "moving focus moves no pane, so no view.show is sent")
          (assert-true (eq? new (session-window session))
            #:name "and the session's window is the one focus moved to")
          (assert-equal #:expect #f
            #:got (window-focus? original)
            #:name "with the window it left unfocused"))))
    (test "Shift-arrows move focus to the nearest pane in that direction"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (keymap (key-scheme 'emacs)))
        (session-dispatch session 'open-url (list %url))
        (press session keymap "C-x 2")
        (let* ((windows (frame-windows (session-frame session)))
               (top (first windows))
               (below (second windows)))
          (forget-sent! conversation)
          (assert-eq #:expect below
            #:got (press session keymap "S-DOWN")
            #:name "S-DOWN moves focus to the pane below")
          (assert-equal #:expect (list (list "v1" #f) (list "v2" #t))
            #:got (focuses conversation)
            #:name "the host hears which pane lost focus and which gained it")
          (assert-length #:expect 0
            #:got (shows conversation)
            #:name "windmove sends no view.show because no pane moved")
          (forget-sent! conversation)
          (assert-eq #:expect top
            #:got (press session keymap "S-UP")
            #:name "S-UP moves focus back to the pane above")
          (assert-equal #:expect (list (list "v2" #f) (list "v1" #t))
            #:got (focuses conversation)
            #:name "and tells the host the reverse focus pair")
          (forget-sent! conversation)
          (assert-eq #:expect top
            #:got (press session keymap "S-UP")
            #:name "S-UP at the top stays put instead of wrapping")
          (assert-length #:expect 0
            #:got (focuses conversation)
            #:name "a windmove with no pane that way sends no focus event")
          (press session keymap "C-x 3")
          (let ((right (second (frame-windows (session-frame session)))))
            (forget-sent! conversation)
            (assert-eq #:expect right
              #:got (press session keymap "S-RIGHT")
              #:name "S-RIGHT moves focus to the pane on the right")
            (forget-sent! conversation)
            (assert-eq #:expect top
              #:got (press session keymap "S-LEFT")
              #:name "S-LEFT moves focus back to the pane on the left")
            (forget-sent! conversation)
            (assert-eq #:expect top
              #:got (press session keymap "S-LEFT")
              #:name "S-LEFT at the left edge stays put instead of wrapping")
            (assert-length #:expect 0
              #:got (focuses conversation)
              #:name "with no pane to the left there is nothing to send")))))
    (test "a resize reaches both engines"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (keymap (key-scheme 'emacs)))
        (session-dispatch session 'open-url (list %url))
        (press session keymap "C-x 2")
        (forget-sent! conversation)
        (resize-frame! session 1280 1000)
        (assert-equal #:expect (cons 1280 1000)
          #:got (frame-size (session-frame session))
          #:name "the frame remembers the size the host's window manager gave it")
        (assert-equal #:expect (list (list "v1" (list 0 0 1280 500))
                                     (list "v2" (list 0 500 1280 500)))
          #:got (shows conversation)
          #:name "one view.show per view, with the new rectangle of each pane")
        (assert-length #:expect 0
          #:got (focuses conversation)
          #:name "a resize is not a focus change, so no view.focus is sent")))
    (test "a core with no #:send refuses a split by name, before anything else"
      (let* ((recorded (make-requests))
             (session (make-session #:request (recording-request recorded)
                                    #:close (lambda () #t))))
        (assert-matches #:pattern (make-regexp "split-window-below")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'split-window-below '())))
          #:name "the refusal names the command that could not be run")
        (assert-matches #:pattern (make-regexp "view.show")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'split-window-below '())))
          #:name "and the event the core has no way to send")
        (assert-matches #:pattern (make-regexp "no way to send")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'split-window-right '())))
          #:name "the same refusal for the other split")
        (assert-matches #:pattern (make-regexp "no way to send")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'other-window '())))
          #:name "and for moving focus, which is also something the host is told")
        (assert-matches #:pattern (make-regexp "windmove-left")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'windmove-left '())))
          #:name "and a directional move refuses the same way, naming itself")
        (assert-matches #:pattern (make-regexp "open-url")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'open-url (list %url))))
          #:name (string-append "opening a URL needs the same capability: a view "
                                "nobody was told about cannot be seen"))
        (assert-length #:expect 0
          #:got (recorded-requests recorded)
          #:name "nothing was asked of the host, because the refusal comes first")))
    (test "show-start-page asks for one view, places it, and loads the data URL"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (buffer (show-start-page session))
             (requests (conversation-requests conversation))
             (params (cdr (last requests))))
        (assert-equal #:expect '("view.create" "view.command")
          #:got (map car requests)
          #:name "the start page creates the pane's view and navigates it")
        (assert-equal #:expect "v1"
          #:got (assoc-ref params "view")
          #:name "the navigation names the handle the host minted")
        (assert-equal #:expect "navigate"
          #:got (assoc-ref params "command")
          #:name "the command is navigate")
        (assert-equal #:expect "data:text/html;charset=utf-8,"
          #:got (substring (assoc-ref (assoc-ref params "arguments") "url") 0 29)
          #:name "the URL is the encoded SXML document, not a file name")
        (assert-equal #:expect "anansi:start"
          #:got (assoc-ref (assoc-ref params "arguments") "display")
          #:name "the host is also given the readable address for its chrome")
        (assert-equal #:expect #f
          #:got (assoc-ref (assoc-ref params "arguments") "displayState")
          #:name "the start page's own finished state is enough")
        (assert-equal #:expect "anansi:start"
          #:got (buffer-url buffer)
          #:name "while the buffer keeps the readable address the mode line shows")
        (assert-equal #:expect 'start
          #:got (buffer-page buffer)
          #:name "the buffer records that this is the start page")
        (assert-equal #:expect 'started
          #:got (buffer-load-state buffer)
          #:name "and that the engine has been asked to load it")
        (assert-length #:expect 1
          #:got (conversation-events conversation "view.show")
          #:name "the host is told where the view sits")
        (assert-length #:expect 1
          #:got (conversation-events conversation "view.focus")
          #:name "and that the keyboard belongs to it")))

    (test "show-error-page keeps the failed URL and shows the reason instead"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (buffer (session-dispatch session 'open-url (list %url)))
             (before (length (conversation-requests conversation))))
        (let ((page (show-error-page session "v1" %url "connection refused")))
          (assert-true (eq? buffer page)
            #:name "the error page replaces the focused window's buffer")
          (assert-equal #:expect 'error
            #:got (buffer-page buffer)
            #:name "the buffer records that it is on the error page")
          (assert-equal #:expect %url
            #:got (buffer-url buffer)
            #:name "the URL the user asked for is kept, so reload can retry it")
          (assert-equal #:expect "Page could not be loaded"
            #:got (buffer-title buffer)
            #:name "the mode line names what happened")
          (assert-equal #:expect 'failed
            #:got (buffer-load-state buffer)
            #:name "the failure is what the buffer keeps showing")
          (assert-equal #:expect (+ before 1)
            #:got (length (conversation-requests conversation))
            #:name "one navigate request, for the page that explains the failure")
          (let ((params (cdr (last (conversation-requests conversation)))))
            (assert-equal #:expect "navigate"
              #:got (assoc-ref params "command")
              #:name "and the command is navigate")
            (assert-equal #:expect "data:text/html;charset=utf-8,"
              #:got (substring (assoc-ref (assoc-ref params "arguments") "url") 0 29)
              #:name "to the SXML error document's data URL")
            (assert-equal #:expect %url
              #:got (assoc-ref (assoc-ref params "arguments") "display")
              #:name "while the chrome is told the address that failed")
            (assert-equal #:expect "failed"
              #:got (assoc-ref (assoc-ref params "arguments") "displayState")
              #:name "and that the address is still failed, whatever its document does"))
          (assert-equal #:expect #f
            #:got (show-error-page session "v1" %url "again")
            #:name "a second failure page is refused, so a failing page cannot loop")
          (assert-equal #:expect (+ before 1)
            #:got (length (conversation-requests conversation))
            #:name "and it sent nothing"))))

    (test "reload after an error page retries the address that failed"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (buffer (session-dispatch session 'open-url (list %url))))
        (show-error-page session "v1" %url "connection refused")
        (forget-sent! conversation)
        (session-dispatch session 'reload '())
        (let ((params (cdr (last (conversation-requests conversation)))))
          (assert-equal #:expect "navigate"
            #:got (assoc-ref params "command")
            #:name "reload leaves the error page by navigating to the failed URL")
          (assert-equal #:expect %url
            #:got (assoc-ref (assoc-ref params "arguments") "url")
            #:name "and the URL is the one the user asked for, not the explanation")
          (assert-equal #:expect #f
            #:got (assoc-ref (assoc-ref params "arguments") "display")
            #:name "the chrome shows the URL it is loading again")
          (assert-equal #:expect #f
            #:got (buffer-page buffer)
            #:name "the buffer is no longer marked as an internal page")
          (assert-equal #:expect #f
            #:got (buffer-title buffer)
            #:name "the error title leaves with the error page")
          (assert-equal #:expect 'started
            #:got (buffer-load-state buffer)
            #:name "and the retry is loading"))))

    (test "a crashed renderer shows the crash page in every pane and keeps the address"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (buffer (session-dispatch session 'open-url (list %url)))
             (keymap (key-scheme 'emacs)))
        (press session keymap "C-x 2")
        (let* ((before (length (conversation-requests conversation)))
               (page (show-crash-page session "v1" "the renderer process crashed")))
          (assert-true (eq? buffer page)
            #:name "the crash page is shown in the focused window's buffer")
          (assert-equal #:expect 'crash
            #:got (buffer-page buffer)
            #:name "the buffer records that it is showing the crash page")
          (assert-equal #:expect %url
            #:got (buffer-url buffer)
            #:name "the address the person was reading is kept for R")
          (assert-equal #:expect "Renderer crashed"
            #:got (buffer-title buffer)
            #:name "the mode line says the renderer ended, not the dead page's name")
          (assert-equal #:expect 'failed
            #:got (buffer-load-state buffer)
            #:name "the page never finished, and the explanation is not a new load")
          (let* ((requests (list-tail (conversation-requests conversation) before))
                 (navigations (filter (lambda (request)
                                        (equal? "navigate"
                                                (assoc-ref (cdr request) "command")))
                                      requests)))
            (assert-equal #:expect '("v1" "v2")
              #:got (map (lambda (request)
                           (assoc-ref (cdr request) "view"))
                         navigations)
              #:name "both panes are sent the crash page, not only the one that died")
            (assert-length #:expect 2
              #:got navigations
              #:name "one navigation for each pane")
            (for-each
             (lambda (request)
               (let ((arguments (assoc-ref (cdr request) "arguments")))
                 (assert-equal #:expect "data:text/html;charset=utf-8,"
                   #:got (substring (assoc-ref arguments "url") 0 29)
                   #:name "each pane loads the SXML crash document's data URL")
                 (assert-equal #:expect %url
                   #:got (assoc-ref arguments "display")
                   #:name "while the chrome keeps showing the address that crashed")
                 (assert-equal #:expect "failed"
                   #:got (assoc-ref arguments "displayState")
                   #:name "and that address is still failed, whatever the crash page does")))
             navigations))
          (assert-equal #:expect #f
            #:got (show-crash-page session "v1" "a second status")
            #:name "a second crash page is refused, so a dying crash page cannot loop")
          (assert-length #:expect (+ before 2)
            #:got (conversation-requests conversation)
            #:name "and it sent nothing"))))

    (test "R restarts a crashed page at the address the buffer kept"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (buffer (session-dispatch session 'open-url (list %url)))
             (keymap (key-scheme 'emacs)))
        (show-crash-page session "v1" "the renderer process crashed")
        (forget-sent! conversation)
        (let ((view (window-view (session-window session)))
              (id (buffer-id buffer))
              (variables (buffer-variables buffer))
              (cursor (buffer-visit-cursor buffer)))
          (press session keymap "R")
          (let ((params (cdr (last (conversation-requests conversation)))))
            (assert-equal #:expect "navigate"
              #:got (assoc-ref params "command")
              #:name "R navigates the same view, because the handle survived the renderer")
            (assert-equal #:expect view
              #:got (assoc-ref params "view")
              #:name "with the pane's own handle, not a new one")
            (assert-equal #:expect %url
              #:got (assoc-ref (assoc-ref params "arguments") "url")
              #:name "back to the address the buffer kept, not the crash document")
            (assert-equal #:expect #f
              #:got (assoc-ref (assoc-ref params "arguments") "display")
              #:name "an ordinary navigation needs no second address for the chrome")
            (assert-equal #:expect #f
              #:got (assoc-ref (assoc-ref params "arguments") "displayState")
              #:name "and the address is no longer reported as failed"))
          (assert-equal #:expect #f
            #:got (buffer-page buffer)
            #:name "the buffer is no longer marked as an internal page")
          (assert-equal #:expect #f
            #:got (buffer-title buffer)
            #:name "the crash title leaves with the crash page")
          (assert-equal #:expect 'started
            #:got (buffer-load-state buffer)
            #:name "and the page is loading again")
          (assert-equal #:expect %url
            #:got (buffer-url buffer)
            #:name "the buffer's address is unchanged, so the visit is not new")
          (assert-equal #:expect id
            #:got (buffer-id buffer)
            #:name "nor is the buffer a new one")
          (assert-equal #:expect variables
            #:got (buffer-variables buffer)
            #:name "its variables survive the crash and the restart")
          (assert-equal #:expect cursor
            #:got (buffer-visit-cursor buffer)
            #:name "and its place in the visit tree is the one it had"))))

    (test "R restarts every pane showing a crashed buffer"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (buffer (session-dispatch session 'open-url (list %url)))
             (keymap (key-scheme 'emacs)))
        (press session keymap "C-x 2")
        (show-crash-page session "v1" "the renderer process crashed")
        (let ((before (length (conversation-requests conversation))))
          (press session keymap "R")
          (let* ((requests (list-tail (conversation-requests conversation) before))
                 (navigations (filter (lambda (request)
                                        (equal? "navigate"
                                                (assoc-ref (cdr request) "command")))
                                      requests)))
            (assert-equal #:expect '("v1" "v2")
              #:got (map (lambda (request) (assoc-ref (cdr request) "view")) navigations)
              #:name "the restart reaches both panes, not only the one that died")
            (assert-length #:expect 2
              #:got navigations
              #:name "one navigation for each pane")
            (for-each
             (lambda (request)
               (assert-equal #:expect %url
                 #:got (assoc-ref (assoc-ref (cdr request) "arguments") "url")
                 #:name "each pane goes back to the address the buffer kept"))
             navigations)))
        (assert-equal #:expect 'started
          #:got (buffer-load-state buffer)
          #:name "and the buffer is loading the page again")))

    (test "open-url records a visit, and a navigation from it is its child"
      ;; M1-08's scenario, through the real commands and a scripted host: A, then
      ;; B, then back, then C.  B and C must both hang from A, because that is
      ;; what the tree is for -- a browser's history is not a stack.
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (tree (session-history session))
             (buffer (session-dispatch session 'open-url (list "https://a.example/"))))
        (assert-true (history? tree)
          #:name "a session holds one visit tree from the start")
        (assert-equal #:expect 1
          #:got (visit-count tree)
          #:name "the first navigation is the first visit")
        (let ((a (buffer-visit-cursor buffer)))
          (assert-true (and (integer? a) (> a 0))
            #:name "open-url leaves the buffer's cursor on the visit it recorded")
          (assert-equal #:expect "https://a.example/"
            #:got (history-node-url (history-node tree a))
            #:name "and the visit is the page the command opened")
          (assert-length #:expect 1
            #:got (history-roots tree)
            #:name "it is a root, because the buffer had not visited anything")
          (session-dispatch session 'open-url (list "https://b.example/"))
          (let ((b (buffer-visit-cursor buffer)))
            (assert-equal #:expect a
              #:got (history-node-id (history-parent tree b))
              #:name "the next navigation hangs from the visit the buffer was on")
            (press session (key-scheme 'emacs) "H")
            (assert-equal #:expect a
              #:got (buffer-visit-cursor buffer)
              #:name "H moves the cursor to the parent and records no visit")
            (assert-equal #:expect "https://a.example/"
              #:got (buffer-url buffer)
              #:name "and every pane showing the buffer goes back to that page")
            (assert-equal #:expect 2
              #:got (visit-count tree)
              #:name "going back is not a navigation, so the tree is unchanged")
            (session-dispatch session 'open-url (list "https://c.example/"))
            (let ((c (buffer-visit-cursor buffer)))
              (assert-equal #:expect (list b c)
                #:got (map history-node-id (history-children tree a))
                #:name "B and C are both children of A, in the order they were made")
              (assert-equal #:expect (list a c)
                #:got (map history-node-id (history-path tree c))
                #:name "the path to C is A then C, not A then B then C")
              (assert-equal #:expect 3
                #:got (visit-count tree)
                #:name "three navigations made three visits"))))))

    (test "back and forward walk the tree, and forward takes the newest branch"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (tree (session-history session))
             (keymap (key-scheme 'emacs)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'open-url (list "https://b.example/"))
        (press session keymap "H")
        (session-dispatch session 'open-url (list "https://c.example/"))
        (assert-equal #:expect "https://c.example/"
          #:got (buffer-url (session-buffer session))
          #:name "the branch the user made is the one the buffer is on")
        (press session keymap "H")
        (assert-equal #:expect "https://a.example/"
          #:got (buffer-url (session-buffer session))
          #:name "back reaches the branch point")
        (press session keymap "L")
        (assert-equal #:expect "https://c.example/"
          #:got (buffer-url (session-buffer session))
          #:name "forward takes the newest child, which is the last branch made")
        (assert-matches #:pattern (make-regexp "has no newer visit")
          #:got (refusal-message (lambda () (session-dispatch session 'forward '())))
          #:name "at a leaf forward refuses by name, not by doing nothing")
        (assert-equal #:expect 3
          #:got (visit-count tree)
          #:name "walking the tree records no visit")
        (assert-equal #:expect 1
          #:got (length (history-roots tree))
          #:name "A is still the only root")))

    (test "back refuses at the start of a branch and before any visit"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (tree (session-history session))
             (keymap (key-scheme 'emacs)))
        (assert-matches #:pattern (make-regexp "has not visited anything")
          #:got (refusal-message (lambda () (session-dispatch session 'back '())))
          #:name "a buffer with no visit has nothing to go back to")
        (assert-matches #:pattern (make-regexp "has not visited anything")
          #:got (refusal-message (lambda () (session-dispatch session 'visit-tree '())))
          #:name "and nothing to draw")
        (assert-equal #:expect 0
          #:got (visit-count tree)
          #:name "neither refusal recorded a visit")
        (session-dispatch session 'open-url (list "https://a.example/"))
        (assert-matches #:pattern (make-regexp "is at the start of its history")
          #:got (refusal-message (lambda () (press session keymap "H")))
          #:name "at a root back refuses by name, not by navigating nowhere")
        (assert-equal #:expect 1
          #:got (visit-count tree)
          #:name "and the refusal recorded no visit")))

    (test "C-x h renders the branch in the echo area, and the echo can be cleared"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (keymap (key-scheme 'emacs)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'open-url (list "https://b.example/"))
        (press session keymap "H")
        (session-dispatch session 'open-url (list "https://c.example/"))
        (let ((rows (press session keymap "C-x h")))
          (assert-equal
            #:expect (list "path: https://a.example/ > https://c.example/"
                           "  https://a.example/"
                           "    https://b.example/"
                           "  > https://c.example/")
            #:got rows
            #:name "the rows are the path, then A's branch with C marked")
          (assert-equal #:expect rows
            #:got (session-echo session)
            #:name "and the command leaves what it rendered in the echo area")
          (clear-session-echo! session)
          (assert-equal #:expect '()
            #:got (session-echo session)
            #:name "clearing the echo forgets the rows, so a second event cannot repeat them")
          (assert-equal #:expect 3
            #:got (visit-count (session-history session))
            #:name "showing the tree is not a navigation"))))

    (test "reloading and splitting keep the visit the buffer is on"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (tree (session-history session))
             (keymap (key-scheme 'emacs)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'open-url (list "https://b.example/"))
        (let ((cursor (buffer-visit-cursor (session-buffer session)))
              (before (visit-count tree)))
          (press session keymap "g")
          (assert-equal #:expect cursor
            #:got (buffer-visit-cursor (session-buffer session))
            #:name "a reload is the same visit, not a new one")
          (press session keymap "C-x 2")
          (assert-equal #:expect before
            #:got (visit-count tree)
            #:name "and a split shows the same page in a second pane, not a visit")
          (assert-equal #:expect '("v1" "v2")
            #:got (map window-view (frame-windows (session-frame session)))
            #:name "two panes, each with a view, still one buffer and one visit"))))

    (test "back from a crash page leaves the crash marker behind"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (tree (session-history session))
             (tab (workspace-active-tab (session-workspace session))))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'open-url (list "https://b.example/"))
        (show-crash-page session "v1" "the renderer process crashed")
        (press session (key-scheme 'emacs) "H")
        (let ((buffer (session-buffer session)))
          (assert-equal #:expect "https://a.example/"
            #:got (buffer-url buffer)
            #:name "back goes to the visit before the crashed one")
          (assert-equal #:expect #f
            #:got (buffer-page buffer)
            #:name "and the crash marker leaves with the crash page")
          (assert-equal #:expect #f
            #:got (buffer-title buffer)
            #:name "the crash page's title is not the visit's")
          (assert-equal #:expect 'live
            #:got (tab-lifecycle tab)
            #:name "and the tab the crash page belonged to is live again")
          (assert-equal #:expect "live"
            #:got (assoc-ref (car (last (strips conversation))) "lifecycle")
            #:name "the strip row follows the page, not the old crash")
          (assert-equal #:expect 2
            #:got (visit-count tree)
            #:name "and walking back records no visit"))))

    (test "a title the engine reports is recorded on the visit"
      ;; The visit is recorded when the navigation starts, before the page has a
      ;; title; the title event that follows still belongs to that visit.
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (tree (session-history session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (let* ((buffer (session-buffer session))
               (cursor (buffer-visit-cursor buffer)))
          (note-title! session buffer "Example Domain")
          (assert-equal #:expect "Example Domain"
            #:got (buffer-title buffer)
            #:name "the buffer's title is the one the engine reported")
          (assert-equal #:expect "Example Domain"
            #:got (history-node-title (history-node tree cursor))
            #:name "and the visit the buffer is on records it")
          (assert-equal #:expect (list "path: Example Domain" "> Example Domain")
            #:got (history-chrome tree cursor)
            #:name "so C-x h labels the row with the title"))
        (show-start-page session)
        (let ((start (session-buffer session)))
          (note-title! session start "Not the visit's title")
          (assert-equal #:expect "Not the visit's title"
            #:got (buffer-title start)
            #:name "an internal page still shows the title it reported")
          (assert-equal #:expect #f
            #:got (history-node-title
                   (history-node tree (buffer-visit-cursor start)))
            #:name "but the visit keeps the title of the page it stands for"))))

    (test "back to the start page loads its document and keeps its visit"
      ;; The start page's address is a name, not a document.  Walking back to it
      ;; must load the SXML document again and keep the page marker, or the
      ;; engine is handed anansi:start and the visit the cursor names is not
      ;; the page on screen.
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (tree (session-history session))
             (start (show-start-page session))
             (start-cursor (buffer-visit-cursor start))
             (start-page-url (buffer-page-url start)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (forget-sent! conversation)
        (press session (key-scheme 'emacs) "H")
        (assert-equal #:expect start
          #:got (session-buffer session)
          #:name "back stays in the one buffer")
        (assert-equal #:expect "anansi:start"
          #:got (buffer-url start)
          #:name "and its readable address is the start page's name")
        (assert-equal #:expect 'start
          #:got (buffer-page start)
          #:name "the page marker says it is on the start page again")
        (assert-equal #:expect start-page-url
          #:got (buffer-page-url start)
          #:name "with the same SXML document")
        (assert-equal #:expect start-cursor
          #:got (buffer-visit-cursor start)
          #:name "and the cursor is the start page's visit")
        (let ((params (cdr (last (conversation-requests conversation)))))
          (assert-equal #:expect "navigate"
            #:got (assoc-ref params "command")
            #:name "the back was a navigation")
          (assert-equal #:expect start-page-url
            #:got (assoc-ref (assoc-ref params "arguments") "url")
            #:name "to the data URL, not to the unloadable name")
          (assert-equal #:expect "anansi:start"
            #:got (assoc-ref (assoc-ref params "arguments") "display")
            #:name "while the chrome keeps the readable address"))
        (assert-equal #:expect 2
          #:got (visit-count tree)
          #:name "walking back is not a navigation, so the tree is unchanged")))

    (test "an open-url the host refuses leaves the buffer on its visit"
      ;; The URL, title, page marker and cursor are one state: a refused
      ;; navigation must not leave the mode line on a page the tree never saw.
      (let* ((conversation (make-conversation))
             (session (refusing-session
                       conversation
                       (lambda (method parameters)
                         (and (equal? "view.command" method)
                           (equal? "navigate"
                                   (assoc-ref parameters "command"))))))
             (tree (session-history session))
             (buffer (session-buffer session))
             (page-url (buffer-page-url buffer)))
        (assert-true (ipc-error? (caught (lambda ()
                                           (session-dispatch
                                            session 'open-url
                                            (list "https://a.example/")))))
          #:name "the refusal reaches the caller as the transport failure it is")
        (assert-equal #:expect "anansi:start"
          #:got (buffer-url buffer)
          #:name "the buffer keeps the address it was on")
        (assert-equal #:expect 'start
          #:got (buffer-page buffer)
          #:name "and the start page marker")
        (assert-equal #:expect page-url
          #:got (buffer-page-url buffer)
          #:name "with the document the pane is showing")
        (assert-equal #:expect #f
          #:got (buffer-visit-cursor buffer)
          #:name "the cursor still names no visit, because none was recorded")
        (assert-equal #:expect 0
          #:got (visit-count tree)
          #:name "and the tree gained no node")
        (assert-matches #:pattern (make-regexp "has not visited anything")
          #:got (refusal-message (lambda () (session-dispatch session 'back '())))
          #:name "back still says there is no visit to go back to")))

    (test "switching engines keeps the visit the buffer is on"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (tree (session-history session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'open-url (list "https://b.example/"))
        (let ((cursor (buffer-visit-cursor (session-buffer session)))
              (count (visit-count tree)))
          (session-dispatch session 'switch-engine (list "mock"))
          (assert-equal #:expect "mock"
            #:got (buffer-engine (session-buffer session))
            #:name "the buffer is on the new engine")
          (assert-equal #:expect cursor
            #:got (buffer-visit-cursor (session-buffer session))
            #:name "and still on the same visit")
          (assert-equal #:expect count
            #:got (visit-count tree)
            #:name "the switch recorded no navigation"))))

    (test "the start page is a visit, and reloading it does not add another"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (tree (session-history session))
             (buffer (show-start-page session)))
        (let ((cursor (buffer-visit-cursor buffer)))
          (assert-true (and (integer? cursor) (> cursor 0))
            #:name "show-start-page records the visit it shows")
          (assert-equal #:expect "anansi:start"
            #:got (history-node-url (history-node tree cursor))
            #:name "whose readable address is the name, not the data URL")
          (assert-equal #:expect 1
            #:got (visit-count tree)
            #:name "one start page is one visit")
          (session-dispatch session 'reload '())
          (assert-equal #:expect cursor
            #:got (buffer-visit-cursor buffer)
            #:name "reloading the start page keeps its visit")
          (assert-equal #:expect 1
            #:got (visit-count tree)
            #:name "and records none"))))

    (test "R restarts a crashed start page by loading the start document again"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (buffer (show-start-page session))
             (keymap (key-scheme 'emacs))
             (start-url (assoc-ref (assoc-ref (cdr (last (conversation-requests conversation)))
                                              "arguments")
                                   "url")))
        (show-crash-page session "v1" "the renderer process crashed")
        (forget-sent! conversation)
        (press session keymap "R")
        (let ((params (cdr (last (conversation-requests conversation)))))
          (assert-equal #:expect "navigate"
            #:got (assoc-ref params "command")
            #:name "the crash of the start page is recovered by a navigation")
          (assert-equal #:expect start-url
            #:got (assoc-ref (assoc-ref params "arguments") "url")
            #:name "to the start document, because anansi:start is not loadable")
          (assert-equal #:expect "anansi:start"
            #:got (assoc-ref (assoc-ref params "arguments") "display")
            #:name "while the readable address stays anansi:start"))
        (assert-equal #:expect 'start
          #:got (buffer-page buffer)
          #:name "the buffer is on the start page again, not on the crash page")
        (assert-equal #:expect "anansi:start"
          #:got (buffer-url buffer)
          #:name "and its address is still the name people read")
        (assert-equal #:expect #f
          #:got (buffer-title buffer)
          #:name "the crash title is gone")
        (assert-equal #:expect 'started
          #:got (buffer-load-state buffer)
          #:name "and the start document is loading")))

    (test "g on a crash page recovers the kept page instead of the crash document"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (buffer (session-dispatch session 'open-url (list %url))))
        (show-crash-page session "v1" "the renderer process crashed")
        (forget-sent! conversation)
        (session-dispatch session 'reload '())
        (let ((params (cdr (last (conversation-requests conversation)))))
          (assert-equal #:expect "navigate"
            #:got (assoc-ref params "command")
            #:name "reload on a crash page navigates rather than reloading the crash doc")
          (assert-equal #:expect %url
            #:got (assoc-ref (assoc-ref params "arguments") "url")
            #:name "to the address the buffer kept"))
        (assert-equal #:expect #f
          #:got (buffer-page buffer)
          #:name "the crash marker leaves with the crash page")
        (assert-equal #:expect 'started
          #:got (buffer-load-state buffer)
          #:name "and the recovered page is loading")))

    (test "restart refuses a page that has not crashed"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (buffer (session-dispatch session 'open-url (list %url)))
             (before (length (conversation-requests conversation))))
        (assert-matches #:pattern (make-regexp "has not crashed")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'restart '())))
          #:name "a healthy page is told to use reload, and the refusal names why")
        (assert-length #:expect before
          #:got (conversation-requests conversation)
          #:name "nothing was navigated")
        (assert-equal #:expect #f
          #:got (buffer-page buffer)
          #:name "and the healthy page kept its marker")
        (assert-matches #:pattern (make-regexp "has not crashed")
          #:got (refusal-message
                 (lambda () (session-dispatch (quiet-session) 'restart '())))
          #:name "a session that has shown no page has nothing to restart either")))

    (test "zoom applies to every pane showing the buffer"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (keymap (key-scheme 'emacs)))
        (session-dispatch session 'open-url (list %url))
        (press session keymap "C-x 2")
        (let* ((before (length (conversation-requests conversation)))
               (commands (conversation-commands conversation)))
          (session-dispatch session 'zoom '(1.5))
          (let ((requests (list-tail (conversation-requests conversation) before))
                (zoom-commands (list-tail (conversation-commands conversation)
                                          (length commands))))
            (assert-equal #:expect '(("v1" "zoom") ("v2" "zoom"))
              #:got zoom-commands
              #:name "both engine views are told, because zoom is the page's scale")
            (assert-equal #:expect '(1.5 1.5)
              #:got (map (lambda (request)
                           (assoc-ref (assoc-ref (cdr request) "arguments") "factor"))
                         requests)
              #:name "with the same factor")))))

    (test "opening another URL re-applies the buffer's zoom"
      ;; An engine keeps zoom per site, so a navigation to another host would
      ;; otherwise draw the new page at the engine's 100% while the buffer still
      ;; records the person's factor.  The navigate is followed by a zoom.
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-dispatch session 'open-url (list %url))
        (session-dispatch session 'zoom '(1.5))
        (let ((before (length (conversation-commands conversation))))
          (session-dispatch session 'open-url (list "https://example.org/next"))
          (assert-equal #:expect '(("v1" "navigate") ("v1" "zoom"))
            #:got (list-tail (conversation-commands conversation) before)
            #:name "the navigation is followed by the page's zoom")
          (assert-equal #:expect 1.5
            #:got (assoc-ref
                   (assoc-ref (cdr (car (reverse (conversation-requests conversation))))
                              "arguments")
                   "factor")
            #:name "with the factor the buffer records"))))

    (test "switch-engine keeps the buffer and recreates every pane's view"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (keymap (key-scheme 'emacs)))
        (session-dispatch session 'open-url (list %url))
        (press session keymap "C-x 2")
        (let ((buffer (session-buffer session)))
          (set-buffer-title! buffer "Example Domain")
          (set-buffer-variables! buffer (cons (cons 'modes 'reading)
                                              (buffer-variables buffer)))
          (session-dispatch session 'zoom '(1.5))
          (forget-sent! conversation)
          (let* ((before (length (conversation-requests conversation)))
                 (old-views (map window-view (frame-windows (session-frame session))))
                 (commands-before (length (conversation-commands conversation)))
                 (returned (session-dispatch session 'switch-engine (list "mock")))
                 (requests (list-tail (conversation-requests conversation) before))
                 (methods (map car requests))
                 (creates (filter (lambda (request)
                                    (equal? "view.create" (car request)))
                                  requests))
                 (destroys (filter (lambda (request)
                                     (equal? "view.destroy" (car request)))
                                   requests)))
            (assert-true (eq? returned buffer)
              #:name "the command returns the same buffer, not a new one")
            (assert-equal #:expect (buffer-id buffer)
              #:got (buffer-id (session-buffer session))
              #:name "the buffer keeps its id, so modes and history have the same key")
            (assert-equal #:expect %url
              #:got (buffer-url buffer)
              #:name "the URL is untouched")
            (assert-equal #:expect "Example Domain"
              #:got (buffer-title buffer)
              #:name "the title the engine reported is untouched")
            (assert-equal #:expect 'started
              #:got (buffer-load-state buffer)
              #:name "the reload on the new engine is a load the core asked for")
            (assert-equal #:expect #f
              #:got (buffer-page buffer)
              #:name "and the ordinary page is still an ordinary page")
            (assert-equal #:expect 1.5
              #:got (assoc-ref (buffer-variables buffer) 'zoom)
              #:name "the buffer's zoom survives the switch")
            (assert-equal #:expect 'reading
              #:got (assoc-ref (buffer-variables buffer) 'modes)
              #:name "so do the other buffer variables, which is where modes will live")
            (assert-equal #:expect "mock"
              #:got (buffer-engine buffer)
              #:name "and the buffer now names the engine that renders it")
            (assert-equal #:expect '("v3" "v4")
              #:got (map window-view (frame-windows (session-frame session)))
              #:name "every pane has a fresh view from the new engine")
            (assert-equal #:expect '("v1" "v2")
              #:got old-views
              #:name "the views that were replaced were the old engine's")
            (assert-equal #:expect '("view.create" "view.create" "view.command"
                                     "view.command" "view.command" "view.command"
                                     "view.destroy" "view.destroy")
              #:got methods
              #:name "both views are ready before either old one is destroyed")
            (assert-equal #:expect '("mock" "mock")
              #:got (map (lambda (request) (assoc-ref (cdr request) "engine")) creates)
              #:name "both creates name the engine the command was given")
            (assert-equal #:expect '("v1" "v2")
              #:got (map (lambda (request) (assoc-ref (cdr request) "view")) destroys)
              #:name "the old views are the ones destroyed, in pane order")
            (assert-equal #:expect '(("v3" (0 0 1280 400)) ("v4" (0 400 1280 400)))
              #:got (shows conversation)
              #:name "each replacement is shown in the rectangle its pane already had")
            (assert-equal #:expect '(("v3" #t) ("v4" #f))
              #:got (focuses conversation)
              #:name "and focus stays on the pane that had it")
            (assert-equal #:expect '(("v3" "navigate") ("v3" "zoom")
                                     ("v4" "navigate") ("v4" "zoom"))
              #:got (list-tail (conversation-commands conversation) commands-before)
              #:name "each new view is navigated and given the buffer's zoom")
            (assert-equal #:expect (list (cons "url" %url))
              #:got (assoc-ref (cdr (car (filter
                                          (lambda (request)
                                            (equal? "view.command" (car request)))
                                          requests)))
                               "arguments")
              #:name "the navigation is the URL the buffer already had")
            (let ((next (length (conversation-requests conversation)))
                  (views (map window-view (frame-windows (session-frame session)))))
              (session-dispatch session 'switch-engine (list "mock"))
              (assert-equal #:expect next
                #:got (length (conversation-requests conversation))
                #:name "switching to the engine already in use sends nothing")
              (assert-equal #:expect views
                #:got (map window-view (frame-windows (session-frame session)))
                #:name "and leaves the panes on the views they have"))))))
    (test "a malformed view handle during a switch destroys what it created"
      ;; The create phase must clean up on any failure, not only a host refusal.
      ;; The second create answers an empty handle, so `create-view!' raises a
      ;; session-error; the first new view is destroyed and the buffer and both
      ;; old panes are left exactly as they were.
      (let* ((conversation (make-conversation))
             (answer (conversation-request conversation))
             (switching? #f)
             (switch-creates 0)
             (session
              (make-session
               #:request (lambda (method parameters)
                           (let ((value (answer method parameters)))
                             (if (equal? "view.create" method)
                               (begin
                                 (when switching?
                                   (set! switch-creates (+ switch-creates 1)))
                                 (if (and switching? (= switch-creates 2))
                                   (list (cons "view" ""))
                                   value))
                               value)))
               #:close (lambda () #t)
               #:send (conversation-send conversation))))
        (session-dispatch session 'open-url (list %url))
        (press session (key-scheme 'emacs) "C-x 2")
        (forget-sent! conversation)
        (set! switching? #t)
        (let ((before (length (conversation-requests conversation))))
          (assert-matches #:pattern (make-regexp "not a view handle")
            #:got (session-refusal-message
                   (lambda () (session-dispatch session 'switch-engine (list "mock"))))
            #:name "the malformed handle is the failure the command reports")
          (let ((requests (list-tail (conversation-requests conversation) before)))
            (assert-equal #:expect '("v3")
              #:got (map (lambda (request) (assoc-ref (cdr request) "view"))
                         (filter (lambda (request)
                                   (equal? "view.destroy" (car request)))
                                 requests))
              #:name "the new view created before the failure is destroyed"))
          (assert-equal #:expect "chromium"
            #:got (buffer-engine (session-buffer session))
            #:name "the buffer still names the engine it was using")
          (assert-equal #:expect '("v1" "v2")
            #:got (map window-view (frame-windows (session-frame session)))
            #:name "and both panes still hold the views they had"))))
    (test "switch-engine on an error page keeps the failure, not a retry"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-dispatch session 'open-url (list %url))
        (show-error-page session "v1" %url "connection refused")
        (session-dispatch session 'switch-engine (list "mock"))
        (let* ((buffer (session-buffer session))
               (navigation (last (filter (lambda (request)
                                           (equal? "view.command" (car request)))
                                         (conversation-requests conversation))))
               (params (cdr navigation)))
          (assert-equal #:expect 'error
            #:got (buffer-page buffer)
            #:name "the buffer is still on the error page")
          (assert-equal #:expect 'failed
            #:got (buffer-load-state buffer)
            #:name "and still records the failure, not a retry")
          (assert-equal #:expect %url
            #:got (buffer-url buffer)
            #:name "the address that failed is still the buffer's address")
          (assert-equal #:expect "failed"
            #:got (assoc-ref (assoc-ref params "arguments") "displayState")
            #:name "the new engine is told the address is still failed")
          (assert-equal #:expect %url
            #:got (assoc-ref (assoc-ref params "arguments") "display")
            #:name "while its chrome names the address a person asked for"))))

    (test "a host that cannot attach the engine refuses by name and changes nothing"
      (let* ((run (switch-refusal-run))
             (failure (assoc-ref run "failure")))
        (assert-true (string? failure)
          #:name "the host's refusal reaches the caller as the command's own refusal")
        (assert-matches #:pattern (make-regexp "mock.*chromium")
          #:got failure
          #:name "the sentence names both the engine that is there and the one asked for")
        (assert-matches #:pattern (make-regexp "\\(chromium\\)")
          #:got failure
          #:name "and keeps the host's reason, so the refusal is still named")
        (assert-true (assoc-ref run "buffer")
          #:name "the same buffer is still current")
        (assert-equal #:expect "mock"
          #:got (assoc-ref run "buffer-engine")
          #:name "it still names the engine that really renders it")
        (assert-equal #:expect %url
          #:got (assoc-ref run "buffer-url")
          #:name "its URL did not change")
        (assert-equal #:expect 'started
          #:got (assoc-ref run "buffer-load-state")
          #:name "its load state did not change")
        (assert-equal #:expect '("v1" "v2")
          #:got (assoc-ref run "views")
          #:name "every pane kept the view it had")
        (assert-equal #:expect '("v1" "v2")
          #:got (assoc-ref run "windows")
          #:name "the windows still hold them")
        (assert-equal #:expect '("view.create" "view.create" "view.destroy")
          #:got (map (lambda (request) (assoc-ref request "method"))
                     (assoc-ref run "requests"))
          #:name "the one view the host attached before refusing was destroyed")
        (assert-equal #:expect "v3"
          #:got (assoc-ref (assoc-ref (list-ref (assoc-ref run "requests") 2) "params")
                           "view")
          #:name "and it is the handle the host minted, not the one it never gave")
        (assert-equal #:expect '()
          #:got (assoc-ref run "new-events")
          #:name "nothing was shown or focused, because no pane was switched")))

    (test "a host refusal after the creates rolls the switch back"
      ;; The host accepts view.create and refuses the navigate, so the failure is
      ;; after the new views exist and after the panes were pointed at them.  The
      ;; command must restore the old handles, keep the old engine, and destroy the
      ;; views it created; only then is the session safe to keep serving.
      (let* ((run (navigate-refusal-run))
             (failure (assoc-ref run "failure")))
        (assert-true (string? failure)
          #:name "the refusal reaches the caller as the command's own refusal")
        (assert-matches #:pattern (make-regexp "navigate")
          #:got failure
          #:name "with the reason naming the operation that was refused")
        (assert-equal #:expect "chromium"
          #:got (assoc-ref run "buffer-engine")
          #:name "the buffer still names the engine it was using")
        (assert-equal #:expect '("v1")
          #:got (assoc-ref run "windows")
          #:name "the pane still holds the view it had")
        (assert-equal #:expect '("view.create" "view.command" "view.destroy")
          #:got (assoc-ref run "requests")
          #:name "the new view was created, refused, and then destroyed")))

    (test "open-url in a split forks a buffer, so the other pane keeps its page"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (keymap (key-scheme 'emacs)))
        (session-dispatch session 'open-url (list %url))
        (press session keymap "C-x 2")
        (let ((before (length (conversation-commands conversation))))
          (session-dispatch session 'open-url (list "https://example.org/second"))
          (assert-equal #:expect '(("v1" "navigate"))
            #:got (list-tail (conversation-commands conversation) before)
            #:name "only the focused pane's view is navigated"))
        (let ((windows (frame-windows (session-frame session))))
          (assert-equal #:expect "https://example.org/second"
            #:got (buffer-url (window-buffer (car windows)))
            #:name "the focused pane has a new buffer on the new address")
          (assert-equal #:expect %url
            #:got (buffer-url (window-buffer (cadr windows)))
            #:name "and the other pane keeps the page it was reading")
          (assert-true (not (eq? (window-buffer (car windows))
                                 (window-buffer (cadr windows))))
            #:name "the two panes now hold different buffers"))
        (assert-true (and (member '("v1" "b2") (shown-buffers conversation)) #t)
          #:name "and view.show names the forked buffer for the focused pane")))

    (test "a navigation to the page already showing keeps the shared buffer"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (keymap (key-scheme 'emacs)))
        (session-dispatch session 'open-url (list %url))
        (press session keymap "C-x 2")
        (let ((before (length (conversation-commands conversation))))
          (session-dispatch session 'open-url (list %url))
          (assert-equal #:expect '(("v1" "navigate") ("v2" "navigate"))
            #:got (list-tail (conversation-commands conversation) before)
            #:name "both views are told the URL they already show"))
        (let ((windows (frame-windows (session-frame session))))
          (assert-true (eq? (window-buffer (car windows))
                            (window-buffer (cadr windows)))
            #:name "and both panes still share one buffer"))))

    (test "split-buffer independent gives the new pane its own buffer copy"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation #:split-buffer 'independent))
             (keymap (key-scheme 'emacs)))
        (session-dispatch session 'open-url (list %url))
        (press session keymap "C-x 2")
        (let ((windows (frame-windows (session-frame session))))
          (assert-true (not (eq? (window-buffer (car windows))
                                 (window-buffer (cadr windows))))
            #:name "the new pane shows a buffer of its own")
          (assert-equal #:expect %url
            #:got (buffer-url (window-buffer (cadr windows)))
            #:name "and it starts on the page the split was on"))
        (assert-true (and (member '("v1" "b1") (shown-buffers conversation))
                       (member '("v2" "b2") (shown-buffers conversation))
                       #t)
          #:name "view.show names a different buffer for each pane")
        (let ((before (length (conversation-commands conversation))))
          (session-dispatch session 'open-url (list "https://example.org/second"))
          (assert-equal #:expect '(("v1" "navigate"))
            #:got (list-tail (conversation-commands conversation) before)
            #:name "navigating the focused pane moves only its view"))
        (let ((windows (frame-windows (session-frame session))))
          (assert-equal #:expect %url
            #:got (buffer-url (window-buffer (cadr windows)))
            #:name "and the independent pane keeps its own page"))))

    (test "back in a split forks so the other pane stays on the newer page"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (keymap (key-scheme 'emacs)))
        (session-dispatch session 'open-url (list "https://example.org/one"))
        (session-dispatch session 'open-url (list "https://example.org/two"))
        (press session keymap "C-x 2")
        (press session keymap "H")
        (let ((windows (frame-windows (session-frame session))))
          (assert-equal #:expect "https://example.org/one"
            #:got (buffer-url (window-buffer (car windows)))
            #:name "the focused pane walks back to the previous visit")
          (assert-equal #:expect "https://example.org/two"
            #:got (buffer-url (window-buffer (cadr windows)))
            #:name "and the other pane keeps the page the buffer was on"))))

    (test "new-buffer gives the focused pane a fresh buffer"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (keymap (key-scheme 'emacs)))
        (session-dispatch session 'open-url (list %url))
        (press session keymap "C-x 2")
        (press session keymap "C-x 4 n")
        (let ((windows (frame-windows (session-frame session))))
          (assert-equal #:expect "anansi:start"
            #:got (buffer-url (window-buffer (car windows)))
            #:name "the focused pane shows the start page in its new buffer")
          (assert-equal #:expect %url
            #:got (buffer-url (window-buffer (cadr windows)))
            #:name "and the other pane keeps the buffer it was showing")
          (assert-true (not (eq? (window-buffer (car windows))
                                 (window-buffer (cadr windows))))
            #:name "the new buffer is not the one the pane shared"))))

    (test "open-url-new-buffer opens a URL in a new buffer in the focused pane"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (keymap (key-scheme 'emacs)))
        (session-dispatch session 'open-url (list %url))
        (press session keymap "C-x 2")
        (session-dispatch session 'open-url-new-buffer
                          (list "https://example.org/other"))
        (let ((windows (frame-windows (session-frame session))))
          (assert-equal #:expect "https://example.org/other"
            #:got (buffer-url (window-buffer (car windows)))
            #:name "the focused pane shows the new buffer's URL")
          (assert-equal #:expect %url
            #:got (buffer-url (window-buffer (cadr windows)))
            #:name "while the other pane's buffer is untouched"))))

    (test "switch-buffer-here points the focused pane at an existing buffer"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (keymap (key-scheme 'emacs)))
        (session-dispatch session 'open-url (list %url))
        (press session keymap "C-x 2")
        (session-dispatch session 'open-url-new-buffer
                          (list "https://example.org/other"))
        (let ((prompt (call-interactively session 'switch-buffer-here)))
          (assert-equal #:expect "Switch buffer here"
            #:got (prompt-title prompt)
            #:name "the prompt names the command")
          (session-submit-prompt! session #:row-id "b1"))
        (assert-equal #:expect "b1"
          #:got (buffer-id (session-buffer session))
          #:name "the focused pane now shows the chosen buffer")
        (assert-equal #:expect %url
          #:got (buffer-url (session-buffer session))
          #:name "on the page that buffer is on")
        (let ((windows (frame-windows (session-frame session))))
          (assert-true (eq? (window-buffer (car windows))
                            (window-buffer (cadr windows)))
            #:name "and the pane was pointed at it without moving anything else"))))

    (test "reload in a split refreshes every pane, not only the focused one"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (keymap (key-scheme 'emacs)))
        (session-dispatch session 'open-url (list %url))
        (press session keymap "C-x 3")
        (let ((before (length (conversation-commands conversation))))
          (session-dispatch session 'reload '())
          (assert-equal #:expect '(("v1" "reload") ("v2" "reload"))
            #:got (list-tail (conversation-commands conversation) before)
            #:name "both engine views reload the page the buffer is on"))
        (assert-equal #:expect 'started
          #:got (buffer-load-state (session-buffer session))
          #:name "and the shared buffer says a load was asked for")))

    (test "a split of the error page keeps the failure, not a retry"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (keymap (key-scheme 'emacs))
             (buffer (session-dispatch session 'open-url (list %url))))
        (press session keymap "C-x 2")
        (show-error-page session "v2" %url "connection refused")
        (press session keymap "C-x 2")
        (assert-equal #:expect 'error
          #:got (buffer-page buffer)
          #:name "the new pane shows the error document, like the other two")
        (assert-equal #:expect 'failed
          #:got (buffer-load-state buffer)
          #:name "and the buffer still reports the failure, not a fresh load")))

    (test "a split inherits the buffer's zoom"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (keymap (key-scheme 'emacs)))
        (session-dispatch session 'open-url (list %url))
        (session-dispatch session 'zoom '(1.5))
        (let* ((before (length (conversation-requests conversation)))
               (commands (conversation-commands conversation)))
          (press session keymap "C-x 2")
          (let ((requests (list-tail (conversation-requests conversation) before))
                (split-commands (list-tail (conversation-commands conversation)
                                           (length commands))))
            (assert-equal #:expect '(("v2" "navigate") ("v2" "zoom"))
              #:got split-commands
              #:name "the new view is loaded and then given the buffer's factor")
            (assert-equal #:expect 1.5
              #:got (assoc-ref (assoc-ref (cdr (last requests)) "arguments") "factor")
              #:name "so the two panes do not show the same page at different sizes")))))

    (test "an error page reaches every pane showing the buffer"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (keymap (key-scheme 'emacs))
             (buffer (session-dispatch session 'open-url (list %url))))
        (press session keymap "C-x 2")
        (let ((before (length (conversation-requests conversation))))
          (show-error-page session "v2" %url "connection refused")
          (let ((requests (list-tail (conversation-requests conversation) before)))
            (assert-equal #:expect '(("v1" "navigate") ("v2" "navigate"))
              #:got (map (lambda (request)
                           (list (assoc-ref (cdr request) "view")
                                 (assoc-ref (cdr request) "command")))
                         requests)
              #:name "both views are navigated to the error page")
            (assert-equal #:expect 'error
              #:got (buffer-page buffer)
              #:name "and the buffer owns the internal page for both of them")))))

    (test "page scroll commands move 90% of the focused pane's height"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-dispatch session 'open-url (list %url))
        (forget-requests! conversation)
        (let ((window (session-window session)))
          (assert-true (eq? window (session-dispatch session 'scroll-page-down '()))
            #:name "scroll-page-down answers the focused window")
          (let* ((params (cdr (last (conversation-requests conversation))))
                 (arguments (assoc-ref params "arguments")))
            (assert-equal #:expect "v1"
              #:got (assoc-ref params "view")
              #:name "the command addresses the focused window's view")
            (assert-equal #:expect "scroll"
              #:got (assoc-ref params "command")
              #:name "the engine's command is scroll")
            (assert-equal #:expect 0
              #:got (assoc-ref arguments "deltaX")
              #:name "a page scroll has no horizontal component")
            (assert-equal #:expect 720
              #:got (assoc-ref arguments "deltaY")
              #:name "the step is 90% of the 800-pixel pane, positive down"))
          (session-dispatch session 'scroll-page-up '())
          (let ((arguments (assoc-ref (cdr (last (conversation-requests conversation)))
                                      "arguments")))
            (assert-equal #:expect -720
              #:got (assoc-ref arguments "deltaY")
              #:name "scroll-page-up sends the same step upward"))
          (session-dispatch session 'split-window-below '())
          (forget-requests! conversation)
          (session-dispatch session 'scroll-page-down '())
          (assert-equal #:expect 360
            #:got (assoc-ref (assoc-ref (cdr (last (conversation-requests conversation)))
                                        "arguments")
                             "deltaY")
            #:name "after a split, the focused pane's own height decides the step")
          (session-dispatch session 'other-window '())
          (forget-requests! conversation)
          (session-dispatch session 'scroll-page-down '())
          (assert-equal #:expect "v2"
            #:got (assoc-ref (cdr (last (conversation-requests conversation))) "view")
            #:name "the command follows focus to the other pane"))))

    (test "page scroll refuses a window with no view before asking the host"
      (let ((session (quiet-session)))
        (assert-matches #:pattern (make-regexp "has nothing to scroll")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'scroll-page-down '())))
          #:name "a window with no page says so by name")
        (assert-matches #:pattern (make-regexp "scroll-page-up")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'scroll-page-up '())))
          #:name "and the upward twin refuses naming itself")
        (assert-matches #:pattern (make-regexp "scroll-to-top")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'scroll-to-top '())))
          #:name "scroll-to-top refuses in the same sentence, naming itself")
        (assert-matches #:pattern (make-regexp "scroll-to-end")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'scroll-to-end '())))
          #:name "and scroll-to-end names itself too")))

    (test "scroll-to-top and scroll-to-end evaluate one page scroll script"
      (let* ((recorded (make-requests))
             (session (page-script-session recorded)))
        (session-dispatch session 'open-url (list %url))
        (forget-requests! recorded)
        (let ((window (session-window session)))
          (assert-true (eq? window (session-dispatch session 'scroll-to-top '()))
            #:name "scroll-to-top answers the focused window"))
        (let* ((request (car (recorded-requests recorded)))
               (params (cdr request))
               (script (assoc-ref (assoc-ref params "arguments") "script")))
          (assert-equal #:expect "v7"
            #:got (assoc-ref params "view")
            #:name "the script is evaluated in the focused window's view")
          (assert-equal #:expect "evaluate"
            #:got (assoc-ref params "command")
            #:name "the page command is evaluate")
          (assert-true (and (string-contains script "window.scrollTo") #t)
            #:name "the script scrolls the window rather than stepping pixels")
          (assert-true (and (string-contains script "window.scrollX||0,0") #t)
            #:name "scroll-to-top goes to the vertical top and keeps the column"))
        (forget-requests! recorded)
        (session-dispatch session 'scroll-to-end '())
        (let* ((request (car (recorded-requests recorded)))
               (params (cdr request))
               (script (assoc-ref (assoc-ref params "arguments") "script")))
          (assert-equal #:expect "evaluate"
            #:got (assoc-ref params "command")
            #:name "scroll-to-end is one evaluate as well")
          (assert-true (and (string-contains script "scrollHeight") #t)
            #:name "the end reads the scrolling element's full height")
          (assert-true
            (and (string-contains
                  script
                  "window.scrollTo(window.scrollX||0,bottom)")
              #t)
            #:name "and scrolls there without touching the horizontal position"))))

    (test "zoom asks the engine for the factor and remembers it per buffer"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (buffer (session-dispatch session 'open-url (list %url)))
             (zoomed (session-dispatch session 'zoom '(1.5)))
             (params (cdr (last (conversation-requests conversation)))))
        (assert-true (eq? buffer zoomed)
          #:name "zoom answers the buffer it zoomed")
        (assert-equal #:expect "v1"
          #:got (assoc-ref params "view")
          #:name "it addresses the focused window's view")
        (assert-equal #:expect "zoom"
          #:got (assoc-ref params "command")
          #:name "the engine's command is zoom")
        (assert-equal #:expect 1.5
          #:got (assoc-ref (assoc-ref params "arguments") "factor")
          #:name "the factor travels in the command's own arguments")
        (assert-equal #:expect 1.5
          #:got (cdr (assq 'zoom (buffer-variables buffer)))
          #:name "the buffer remembers the factor for the next pane")
        (assert-equal #:expect %url
          #:got (buffer-url buffer)
          #:name "zoom is not navigation: the URL is untouched")
        (assert-equal #:expect 'started
          #:got (buffer-load-state buffer)
          #:name "and it is not a load: the state is untouched")))

    (test "M-x zoom asks for a number and passes the parsed factor on"
      (let* ((recorded (make-requests))
             (script (make-prompt-script (list "1.25")))
             (session (scripted-session recorded script)))
        (show-start-page session)
        (let ((buffer (call-interactively session 'zoom)))
          (let ((params (cdr (last (recorded-requests recorded)))))
            (assert-equal #:expect '((factor number "Number"))
              #:got (prompt-questions script)
              #:name "the question is named for the argument and uses the number kind")
            (assert-equal #:expect 1.25
              #:got (assoc-ref (assoc-ref params "arguments") "factor")
              #:name "the numeric string the prompt returned is the number the engine gets")
            (assert-equal #:expect 1.25
              #:got (cdr (assq 'zoom (buffer-variables buffer)))
              #:name "and the buffer records the parsed factor")))))

    (test "zoom refuses a factor outside the core's range before it asks"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (buffer (session-dispatch session 'open-url (list %url)))
             (before (length (conversation-requests conversation))))
        (assert-matches #:pattern (make-regexp "0.25 to 5")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'zoom '(0.1))))
          #:name "a factor below a quarter is refused by name")
        (assert-matches #:pattern (make-regexp "0.25 to 5")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'zoom '(6))))
          #:name "and so is one above five")
        (assert-equal #:expect before
          #:got (length (conversation-requests conversation))
          #:name "no engine was asked to apply a factor the core refused")
        (assert-equal #:expect %url
          #:got (buffer-url buffer)
          #:name "and the buffer keeps its URL")))

    (test "a split with nothing to split is refused by name"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (window (session-window session)))
        ;; The session starts with the start buffer, so empty the pane first:
        ;; this property is about the refusal's own logic, not about startup.
        (set-window-buffer! window #f)
        (assert-matches #:pattern (make-regexp "split-window-right")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'split-window-right '())))
          #:name "the refusal names the command")
        (assert-matches #:pattern (make-regexp "nothing to split yet")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'split-window-right '())))
          #:name "and says why: the focused pane shows no buffer")
        (assert-length #:expect 1
          #:got (frame-windows (session-frame session))
          #:name "so the frame is left with the one pane it had")
        (assert-length #:expect 0
          #:got (conversation-requests conversation)
          #:name "and the host was asked nothing")))

    (test "a split whose view.create is refused leaves the frame with one pane"
      ;; The frame is split only after the new view exists.  A host refusal must
      ;; leave one pane with its page, not two panes and an empty rectangle.
      (let* ((conversation (make-conversation))
             (creates 0)
             (session
              (refusing-session
               conversation
               (lambda (method parameters)
                 (and (equal? "view.create" method)
                   (begin
                     (set! creates (+ creates 1))
                     (= creates 2))))))
             (keymap (key-scheme 'emacs)))
        (session-dispatch session 'open-url (list %url))
        (forget-sent! conversation)
        (let ((failure (caught (lambda () (press session keymap "C-x 2")))))
          (assert-true (ipc-error? failure)
            #:name "the refusal reaches the caller as the transport failure it is")
          (assert-length #:expect 1
            #:got (frame-windows (session-frame session))
            #:name "the frame still has the one pane it had")
          (assert-equal #:expect '("v1")
            #:got (map window-view (frame-windows (session-frame session)))
            #:name "and that pane still shows its page")
          (assert-length #:expect 0
            #:got (conversation-events conversation "view.show")
            #:name "nothing was shown for a pane that does not exist")
          (assert-length #:expect 0
            #:got (conversation-events conversation "view.focus")
            #:name "and focus never moved"))))

    (test "a failure after the switch commits is not rolled back"
      ;; The old view is destroyed only after the buffer names the new engine.
      ;; A refusal there is a transport failure on a switch that already
      ;; happened: the core must keep the new engine and the new view, and it
      ;; must not turn that refusal into the command's recoverable error.
      (let* ((conversation (make-conversation))
             (session
              (refusing-session
               conversation
               (lambda (method parameters)
                 (and (equal? "view.destroy" method)
                   (equal? "v1" (assoc-ref parameters "view")))))))
        (session-dispatch session 'open-url (list %url))
        (let ((failure
               (caught
                (lambda ()
                  (session-dispatch session 'switch-engine (list "mock"))))))
          (assert-true (ipc-error? failure)
            #:name "the destroy refusal stays the transport's ipc-error")
          (assert-equal #:expect 'capability-missing
            #:got (and failure (ipc-error-kind failure))
            #:name "with the host's own kind")
          (assert-equal #:expect "mock"
            #:got (buffer-engine (session-buffer session))
            #:name "the buffer keeps the engine the switch committed")
          (assert-equal #:expect '("v2")
            #:got (map window-view (frame-windows (session-frame session)))
            #:name "the pane keeps the new view, because it is the live one")
          (assert-equal #:expect #f
            #:got (member "view.destroy" (conversation-methods conversation))
            #:name "and the old view was not destroyed after the commit"))))

    ;; ====== Tabs (M1-09) ======

    (test "tab-new opens a child tab, hides the old tab and shows the new one"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (forget-sent! conversation)
        (let* ((requests (length (conversation-requests conversation)))
               (tab (session-dispatch session 'tab-new (list "https://b.example/"))))
          (assert-equal #:expect 2
            #:got (workspace-tab-count workspace)
            #:name "the workspace holds the old tab and the new one")
          (assert-equal #:expect 1
            #:got (tab-parent tab)
            #:name "the new tab is a child of the tab it was opened from")
          (assert-equal #:expect (tab-id tab)
            #:got (tab-id (workspace-active-tab workspace))
            #:name "and it is the active tab")
          (assert-equal #:expect "https://b.example/"
            #:got (buffer-url (tab-buffer tab))
            #:name "its buffer holds the requested URL")
          (assert-equal #:expect (tab-buffer tab)
            #:got (session-buffer session)
            #:name "so commands now act on the new tab's buffer")
          (assert-equal #:expect '(("v2" (0 0 1280 800)))
            #:got (shows conversation)
            #:name "the new tab's view is placed")
          (assert-equal #:expect '(("v1" #f) ("v2" #t))
            #:got (focuses conversation)
            #:name "focus leaves the old view and lands on the new one")
          (assert-length #:expect 1
            #:got (conversation-events conversation "view.hide")
            #:name "the old tab's view is hidden, and the new one was attached hidden")
          (assert-equal #:expect (+ requests 2)
            #:got (length (conversation-requests conversation))
            #:name "one create and one navigate bought the tab"))))

    (test "the start page cards render recent visits and bookmarks by configuration"
      (call-with-config-file
       (string-append
        "(anansi! 'start-page-show-recent #t)\n"
        "(anansi! 'start-page-recent-limit 1)\n"
        "(anansi! 'start-page-show-bookmarks #t)\n"
        "(anansi! 'start-page-bookmark-limit 1)\n")
       (lambda (path)
         (let* ((session (make-session
                          #:request (lambda (method parameters) '())
                          #:close (lambda () #t)
                          #:send (lambda (message) #t)
                          #:config (load-config-file path)
                          #:config-file path))
                (html
                 (begin
                   (history-visit! (session-history session) #f
                                   "https://example.org/old"
                                   #:title "Old Page"
                                   #:engine 'chromium #:at 100)
                   (history-visit! (session-history session) #f
                                   "https://example.org/new"
                                   #:title "New <Page>"
                                   #:engine 'chromium #:at 200)
                   (session-add-bookmark! session
                                          "https://example.org/bookmark-one"
                                          #:title "Bookmark One")
                   (session-add-bookmark! session
                                          "https://example.org/bookmark-two"
                                          #:title "Bookmark Two")
                   (start-page-html session))))
           (assert-true (and (string-contains html "<h2>Recent visits</h2>") #t)
             #:name "the recent card is drawn when its row is on")
           (assert-true (and (string-contains html "New &lt;Page&gt;") #t)
             #:name "the newest visit's title is escaped into the card")
           (assert-equal #:expect #f
             #:got (and (string-contains html "Old Page") #t)
             #:name "the configured limit keeps only the newest visit")
           (assert-true (and (string-contains html "<h2>Bookmarks</h2>") #t)
             #:name "the bookmarks card is drawn when its row is on")
           (assert-equal #:expect 1
             #:got (count-occurrences html "href=\"https://example.org/bookmark")
             #:name "the bookmark limit keeps one of two links")))))

    (test "the start page cards are off by default and absent when empty"
      (call-with-config-file
       "(anansi! 'modes '())\n"
       (lambda (path)
         (let* ((session (make-session
                          #:request (lambda (method parameters) '())
                          #:close (lambda () #t)
                          #:send (lambda (message) #t)
                          #:config (load-config-file path)
                          #:config-file path)))
           (history-visit! (session-history session) #f
                           "https://example.org/visited" #:title "Visited"
                           #:engine 'chromium #:at 100)
           (session-add-bookmark! session "https://example.org/bookmarked"
                                  #:title "Bookmarked")
           (let ((html (start-page-html session)))
             (assert-equal #:expect #f
               #:got (and (string-contains html "Recent visits") #t)
               #:name "recent visits are not rendered without the row")
             (assert-equal #:expect #f
               #:got (and (string-contains html "Bookmarks") #t)
               #:name "bookmarks are not rendered without the row")))))
      (call-with-config-file
       (string-append
        "(anansi! 'start-page-show-recent #t)\n"
        "(anansi! 'start-page-show-bookmarks #t)\n")
       (lambda (path)
         (let ((session (make-session
                         #:request (lambda (method parameters) '())
                         #:close (lambda () #t)
                         #:send (lambda (message) #t)
                         #:config (load-config-file path)
                         #:config-file path)))
           (let ((html (start-page-html session)))
             (assert-equal #:expect #f
               #:got (and (string-contains html "Recent visits") #t)
               #:name "an empty history draws no recent-visits section")
             (assert-equal #:expect #f
               #:got (and (string-contains html "Bookmarks") #t)
               #:name "an empty bookmark tree draws no bookmarks section"))))))

    (test "new-tab opens a tab on the configured start page, and a reload updates it"
      (call-with-config-file
       (string-append "(anansi! 'start-page-heading \"Home\")\n"
                      "(anansi! 'start-page-message \"Welcome\")\n"
                      "(anansi! 'start-page-links\n"
                      "           '(\"Docs = https://example.org/\"))\n"
                      "(anansi! 'start-page-show-keys #f)\n")
       (lambda (path)
         (let* ((conversation (make-conversation))
                (session (conversation-session
                          conversation
                          #:config (load-config-file path)
                          #:config-file path))
                (workspace (session-workspace session)))
           (session-dispatch session 'open-url (list "https://a.example/"))
           (forget-sent! conversation)
           (let* ((tab (session-dispatch session 'new-tab '()))
                  (buffer (tab-buffer tab))
                  (params (cdr (last (conversation-requests conversation))))
                  (url (assoc-ref (assoc-ref params "arguments") "url")))
             (assert-equal #:expect 2
               #:got (workspace-tab-count workspace)
               #:name "new-tab adds a tab")
             (assert-equal #:expect 1
               #:got (tab-parent tab)
               #:name "under the active tab by policy")
             (assert-equal #:expect (tab-id tab)
               #:got (tab-id (workspace-active-tab workspace))
               #:name "and makes it active")
             (assert-equal #:expect "anansi:start"
               #:got (buffer-url buffer)
               #:name "the buffer has the readable start address")
             (assert-equal #:expect 'start
               #:got (buffer-page buffer)
               #:name "and is marked as an internal start page")
             (assert-true (and (string-contains url "Home") #t)
               #:name "the navigation carries the configured heading")
             (assert-true (and (string-contains url "example.org") #t)
               #:name "and the configured quick link")
             (assert-equal #:expect "anansi:start"
               #:got (assoc-ref (assoc-ref params "arguments") "display")
               #:name "while the chrome is told the readable address")
             (write-text path "(anansi! 'start-page-heading \"Reloaded\")\n")
             (assert-true (session-reload-config! session)
               #:name "a reload applies the edited start page")
             (let* ((next (session-dispatch session 'new-tab '()))
                    (next-params
                     (cdr (last (conversation-requests conversation))))
                    (next-url (assoc-ref (assoc-ref next-params "arguments")
                                         "url")))
               (assert-equal #:expect 3
                 #:got (workspace-tab-count workspace)
                 #:name "another new-tab opens")
               (assert-true (and (string-contains next-url "Reloaded") #t)
                 #:name "with the new heading")
               (assert-equal #:expect #f
                 #:got (string-contains next-url "Home")
                 #:name "and not the old one")
               (assert-equal #:expect "anansi:start"
                 #:got (buffer-url (tab-buffer next))
                 #:name "still as a start-page buffer")))))))

    (test "the strip reaches the host only when a row changes"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (forget-sent! conversation)
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (assert-length #:expect 1
          #:got (conversation-events conversation "tab.strip")
          #:name "one tab operation and one activation send one snapshot")
        (assert-equal #:expect (workspace-strip-revision workspace)
          #:got (assoc-ref (car (conversation-events conversation "tab.strip"))
                           "revision")
          #:name "the snapshot names the revision the workspace is at")
        (let ((rows (car (strips conversation))))
          (assert-length #:expect 2 #:got rows
            #:name "the snapshot has a row for each tab")
          (assert-equal #:expect 2
            #:got (assoc-ref (second rows) "id")
            #:name "in strip order, the child after its parent")
          (assert-true (assoc-ref (second rows) "active")
            #:name "the active row is the one the core made current")
          (assert-equal #:expect 1
            #:got (assoc-ref (second rows) "depth")
            #:name "and its depth is the forest's"))
        (forget-sent! conversation)
        (resize-frame! session 800 600)
        (assert-length #:expect 0
          #:got (conversation-events conversation "tab.strip")
          #:name "a layout change is not a strip change")
        (forget-sent! conversation)
        (note-title! session (session-buffer session) "B")
        (assert-length #:expect 1
          #:got (conversation-events conversation "tab.strip")
          #:name "a title change is a row change and sends the snapshot")
        (forget-sent! conversation)
        (note-title! session (session-buffer session) "B")
        (assert-length #:expect 0
          #:got (conversation-events conversation "tab.strip")
          #:name "the same title again is not a row change")
        (forget-sent! conversation)
        (note-url! session (session-buffer session) "https://b.example/next")
        (assert-length #:expect 0
          #:got (conversation-events conversation "tab.strip")
          #:name "a URL change under a title is not a row change")
        (forget-sent! conversation)
        (note-title! session (session-buffer session) #f)
        (assert-length #:expect 1
          #:got (conversation-events conversation "tab.strip")
          #:name "dropping the title changes the row, whose text falls back to the URL")
        (forget-sent! conversation)
        (note-url! session (session-buffer session) "https://b.example/next")
        (assert-length #:expect 0
          #:got (conversation-events conversation "tab.strip")
          #:name "the same URL again falls back to the same text")))

    (test "a refused tab switch puts the old tab back on screen"
      ;; A host can refuse the view.show that would complete a switch.  The
      ;; workspace has already made the new tab active; the session must undo that
      ;; and show the tab it left, or a failed tab-new would leave a blank window.
      (let* ((conversation (make-conversation))
             (failed? (vector #f))
             (send (lambda (message)
                     (if (and (not (vector-ref failed? 0))
                           (equal? "view.show" (assoc-ref message "event"))
                           (equal? "v2" (assoc-ref message "view")))
                       (begin
                         (vector-set! failed? 0 #t)
                         (throw 'ipc-error
                                (make-ipc-error 'capability-missing
                                                "this host refuses the request"
                                                "test")))
                       ((conversation-send conversation) message))))
             (session (make-session #:request (conversation-request conversation)
                                    #:close (lambda () #t)
                                    #:send send)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (forget-sent! conversation)
        (let ((failure
               (caught
                (lambda () (session-dispatch session 'tab-new (list "https://b.example/"))))))
          (assert-true (ipc-error? failure)
            #:name "the refusal reaches the command as a transport failure")
          (assert-equal #:expect 1
            #:got (workspace-tab-count (session-workspace session))
            #:name "the tab that could not be shown is gone")
          (assert-equal #:expect 1
            #:got (tab-id (workspace-active-tab (session-workspace session)))
            #:name "and the old tab is active again")
          (assert-equal #:expect "https://a.example/"
            #:got (buffer-url (session-buffer session))
            #:name "so commands act on the page that is still on screen")
          (assert-equal #:expect '("v1" (0 0 1280 800))
            #:got (last (shows conversation))
            #:name "the old view was placed again after the rollback")
          (assert-equal #:expect '("v1" #t)
            #:got (last (focuses conversation))
            #:name "and took the keyboard back"))))

    (test "a tab switch keeps the hidden tab's split and scroll"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'split-window-below '())
        (let* ((frame-a (session-frame session))
               (panes (frame-windows frame-a))
               (bottom (second panes)))
          (set-window-scroll! bottom 240)
          (let ((created (length (conversation-requests conversation))))
            (session-dispatch session 'tab-new (list "https://b.example/"))
            (session-dispatch session 'split-window-right '())
            (assert-equal #:expect 2
              #:got (length (frame-windows (session-frame session)))
              #:name "the second tab has its own split")
            (forget-sent! conversation)
            (let ((before (length (conversation-requests conversation))))
              (session-dispatch session 'tab-previous '())
              (assert-equal #:expect frame-a
                #:got (session-frame session)
                #:name "the first tab's frame is the one that comes back")
              (assert-equal #:expect 2
                #:got (length (frame-windows (session-frame session)))
                #:name "with both its panes")
              (assert-equal #:expect 240
                #:got (window-scroll (second (frame-windows (session-frame session))))
                #:name "and the scroll anchor its pane had")
              (assert-equal #:expect before
                #:got (length (conversation-requests conversation))
                #:name "a switch creates no views")
              (assert-equal #:expect 1
                #:got (tab-id (workspace-active-tab workspace))
                #:name "the first tab is active again")
              (assert-true (> created 0) #:name "the scenario made views to begin with"))))))

    (test "a target=_blank request lands as a child tab, foreground or background"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (let ((foreground (note-new-tab-request! session "v1"
                                                 "https://b.example/" 'foreground)))
          (assert-equal #:expect 1
            #:got (tab-parent foreground)
            #:name "the page's tab is the parent")
          (assert-equal #:expect (tab-id foreground)
            #:got (tab-id (workspace-active-tab workspace))
            #:name "a foreground request becomes active")
          (let ((background (note-new-tab-request! session "v1"
                                                   "https://c.example/" 'background)))
            (assert-equal #:expect 1
              #:got (tab-parent background)
              #:name "a background request is the same tab's child")
            (assert-equal #:expect (tab-id foreground)
              #:got (tab-id (workspace-active-tab workspace))
              #:name "but it does not steal the keyboard")
            (assert-equal #:expect #f
              #:got (member "v3"
                            (map (lambda (message) (assoc-ref message "view"))
                                 (conversation-events conversation "view.show")))
              #:name "and its view was never shown, so it cannot paint")))))

    (test "the sibling policy puts a requested tab beside the asking one"
      (let* ((conversation (make-conversation))
             (session (make-session #:request (conversation-request conversation)
                                    #:close (lambda () #t)
                                    #:send (conversation-send conversation)
                                    #:open-new-tab-policy 'sibling)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (let* ((child (session-dispatch session 'tab-new (list "https://b.example/")))
               (child-view (window-view (session-window session)))
               (sibling (note-new-tab-request! session child-view
                                               "https://c.example/" 'background)))
          (assert-equal #:expect #f
            #:got (tab-parent child)
            #:name "a tab opened from a root is a root under this policy")
          (assert-equal #:expect (tab-parent child)
            #:got (tab-parent sibling)
            #:name "and the requested tab joins it at the same level")
          (assert-equal #:expect #f
            #:got (tab-parent sibling)
            #:name "not as a child of the tab that asked")
          (assert-equal #:expect 'sibling
            #:got (session-open-new-tab-policy session)
            #:name "the policy is readable"))))

    (test "the window policy refuses a request without creating a tab"
      (let* ((conversation (make-conversation))
             (session (make-session #:request (conversation-request conversation)
                                    #:close (lambda () #t)
                                    #:send (conversation-send conversation)
                                    #:open-new-tab-policy 'window)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (assert-matches #:pattern (make-regexp "one window")
          #:got (refusal-message
                 (lambda ()
                   (note-new-tab-request! session "v1" "https://b.example/" 'foreground)))
          #:name "the policy refuses by name")
        (assert-equal #:expect 1
          #:got (workspace-tab-count (session-workspace session))
          #:name "and no tab was added")
        (assert-equal #:expect #f
          #:got (note-new-tab-request! session "v99" "https://b.example/" 'foreground)
          #:name "an unknown view answers #f rather than inventing a parent")
        (assert-equal #:expect #f
          #:got (note-new-tab-request! session "v1" "https://b.example/" 'sideways)
          #:name "and so does an unknown disposition")))

    (test "closing a tab destroys its views and shows the one that remains"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (forget-sent! conversation)
        (let ((survivor (session-dispatch session 'tab-close '())))
          (assert-equal #:expect 1
            #:got (workspace-tab-count workspace)
            #:name "the workspace keeps one tab")
          (assert-equal #:expect (tab-id survivor)
            #:got (tab-id (workspace-active-tab workspace))
            #:name "which is the survivor")
          (assert-equal #:expect '("v2")
            #:got (map (lambda (request) (assoc-ref (cdr request) "view"))
                       (filter (lambda (request) (equal? "view.destroy" (car request)))
                               (conversation-requests conversation)))
            #:name "the closed tab's view is destroyed")
          (assert-equal #:expect '(("v1" (0 0 1280 800)))
            #:got (shows conversation)
            #:name "the survivor is placed again")
          (assert-equal #:expect '(("v2" #f) ("v1" #t))
            #:got (focuses conversation)
            #:name "the closed view gives up the keyboard and the survivor takes it")
          (assert-equal #:expect '(1280 . 800)
            #:got (frame-size (tab-frame survivor))
            #:name "the survivor takes the window size the closed tab had")
          (assert-length #:expect 1
            #:got (conversation-events conversation "tab.strip")
            #:name "the close publishes the new shape once")
          (let ((rows (car (strips conversation))))
            (assert-length #:expect 1 #:got rows
              #:name "the strip has the one tab that remains")
            (assert-equal #:expect 1 #:got (assoc-ref (car rows) "id")
              #:name "which is the survivor")
            (assert-true (assoc-ref (car rows) "active")
              #:name "marked active in the same snapshot")))))

    (test "a refused strip after the close still destroys the closed views"
      ;; Once the workspace close commits, a later strip refusal cannot roll it
      ;; back.  The command reports the failure, but every hidden view of the
      ;; closed tab is still destroyed: a failed publication must not leak views.
      (let* ((conversation (make-conversation))
             (armed? (vector #f))
             (send (lambda (message)
                     (if (and (vector-ref armed? 0)
                           (equal? "tab.strip" (assoc-ref message "event")))
                       (throw 'ipc-error
                              (make-ipc-error 'capability-missing
                                              "this host refuses the request"
                                              "test"))
                       ((conversation-send conversation) message))))
             (session (make-session #:request (conversation-request conversation)
                                    #:close (lambda () #t)
                                    #:send send))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (forget-sent! conversation)
        (vector-set! armed? 0 #t)
        (let ((failure (caught (lambda () (session-dispatch session 'tab-close '())))))
          (assert-true (ipc-error? failure)
            #:name "the publish refusal reaches the command")
          (assert-equal #:expect 1
            #:got (workspace-tab-count workspace)
            #:name "the close itself committed")
          (assert-equal #:expect 1
            #:got (tab-id (workspace-active-tab workspace))
            #:name "and the survivor is active")
          (assert-equal #:expect '("v2")
            #:got (map (lambda (request) (assoc-ref (cdr request) "view"))
                       (filter (lambda (request)
                                 (equal? "view.destroy" (car request)))
                               (conversation-requests conversation)))
            #:name "while the closed tab's view is destroyed anyway")
          (assert-equal #:expect '("v1" (0 0 1280 800))
            #:got (last (shows conversation))
            #:name "and the survivor stays on screen")
          (assert-length #:expect 0
            #:got (conversation-events conversation "tab.strip")
            #:name "the host keeps its previous strip until a publication succeeds"))))

    (test "closing a tab with a split destroys every pane's view"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (session-dispatch session 'split-window-below '())
        (let ((closed-views (map window-view
                                 (frame-windows (session-frame session)))))
          (assert-length #:expect 2 #:got closed-views
            #:name "the tab being closed has two pane views")
          (session-dispatch session 'tab-close '())
          (assert-equal #:expect closed-views
            #:got (sort (map (lambda (request)
                               (assoc-ref (cdr request) "view"))
                             (filter (lambda (request)
                                       (equal? "view.destroy" (car request)))
                                     (conversation-requests conversation)))
                        string<?)
            #:name "both are destroyed, not only the focused pane"))))

    (test "a refused survivor show leaves the closing tab and its views intact"
      ;; The survivor is shown before the closing tab's views are destroyed.  If
      ;; the host refuses that show, the close must not have happened: the old tab
      ;; stays active and visible, and no view.destroy was sent.
      (let* ((conversation (make-conversation))
             (armed? (vector #f))
             (send (lambda (message)
                     (if (and (vector-ref armed? 0)
                           (equal? "view.show" (assoc-ref message "event"))
                           (equal? "v1" (assoc-ref message "view")))
                       (throw 'ipc-error
                              (make-ipc-error 'capability-missing
                                              "this host refuses the request"
                                              "test"))
                       ((conversation-send conversation) message))))
             (session (make-session #:request (conversation-request conversation)
                                    #:close (lambda () #t)
                                    #:send send))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (vector-set! armed? 0 #t)
        (forget-sent! conversation)
        (let ((failure (caught (lambda () (session-dispatch session 'tab-close '())))))
          (assert-true (ipc-error? failure)
            #:name "the refusal reaches the command as a transport failure")
          (assert-equal #:expect 2
            #:got (workspace-tab-count workspace)
            #:name "the tab that could not be left is still in the workspace")
          (assert-equal #:expect 2
            #:got (tab-id (workspace-active-tab workspace))
            #:name "and it is still the active tab")
          (assert-equal #:expect "https://b.example/"
            #:got (buffer-url (session-buffer session))
            #:name "so commands still act on the page that is on screen")
          (assert-equal #:expect '()
            #:got (filter (lambda (request) (equal? "view.destroy" (car request)))
                          (conversation-requests conversation))
            #:name "no view was destroyed for a close that did not happen")
          (assert-equal #:expect '("v2" (0 0 1280 800))
            #:got (last (shows conversation))
            #:name "the old view was placed again by the activation rollback")
          (assert-length #:expect 0
            #:got (conversation-events conversation "tab.strip")
            #:name "and the strip did not announce a close that did not happen"))))

    (test "a refused strip publication puts the old tab back on screen"
      ;; The switch commits before the strip is sent.  If the strip send fails, the
      ;; activation must roll the old tab back, and tab-new must then remove the
      ;; tab it could not keep -- otherwise the window is blank with the old tab
      ;; still active.
      (let* ((conversation (make-conversation))
             (armed? (vector #f))
             (send (lambda (message)
                     (if (and (vector-ref armed? 0)
                           (equal? "tab.strip" (assoc-ref message "event")))
                       (throw 'ipc-error
                              (make-ipc-error 'capability-missing
                                              "this host refuses the request"
                                              "test"))
                       ((conversation-send conversation) message))))
             (session (make-session #:request (conversation-request conversation)
                                    #:close (lambda () #t)
                                    #:send send))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (forget-sent! conversation)
        (vector-set! armed? 0 #t)
        (let ((failure (caught (lambda () (session-dispatch session 'tab-new
                                                            (list "https://b.example/"))))))
          (assert-true (ipc-error? failure)
            #:name "the refusal reaches the command as a transport failure")
          (assert-equal #:expect 1
            #:got (workspace-tab-count workspace)
            #:name "the tab that could not be published is gone")
          (assert-equal #:expect 1
            #:got (tab-id (workspace-active-tab workspace))
            #:name "and the old tab is active again")
          (assert-equal #:expect "https://a.example/"
            #:got (buffer-url (session-buffer session))
            #:name "with the page that was already on screen")
          (assert-equal #:expect '("v1" (0 0 1280 800))
            #:got (last (shows conversation))
            #:name "the old view was shown again by the activation rollback")
          (assert-equal #:expect '("v2")
            #:got (map (lambda (request) (assoc-ref (cdr request) "view"))
                       (filter (lambda (request)
                                 (equal? "view.destroy" (car request)))
                               (conversation-requests conversation)))
            #:name "and the new view is destroyed rather than leaked"))))

    (test "tab-close closes a parent's whole subtree and destroys its views"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (session-dispatch session 'tab-new (list "https://c.example/"))
        (session-dispatch session 'tab-previous '())
        (assert-equal #:expect 2
          #:got (tab-id (workspace-active-tab workspace))
          #:name "the middle tab is active and has a child")
        (forget-sent! conversation)
        (let ((closing (session-dispatch session 'tab-close '())))
          (assert-equal #:expect 1
            #:got (tab-id closing)
            #:name "the tab before the branch takes over")
          (assert-equal #:expect 1
            #:got (workspace-tab-count workspace)
            #:name "the parent and its child are both closed")
          (assert-equal #:expect '(("v2" "v3"))
            #:got (list (sort (map (lambda (request)
                                     (assoc-ref (cdr request) "view"))
                                   (filter (lambda (request)
                                             (equal? "view.destroy" (car request)))
                                           (conversation-requests conversation)))
                             string<?))
            #:name "both views of the closed branch are destroyed"))
        (let ((reopened (session-dispatch session 'tab-reopen '())))
          (assert-equal #:expect 3
            #:got (workspace-tab-count workspace)
            #:name "tab-reopen brings the whole branch back")
          (assert-equal #:expect "https://b.example/"
            #:got (buffer-url (session-buffer session))
            #:name "with the active tab of the closed branch active again")
          (assert-equal #:expect 1
            #:got (tab-parent reopened)
            #:name "under the parent it hung from"))))

    (test "tab-new reports the window policy before a missing send capability"
      ;; A sendless core can still say why the policy forbids the tab; the
      ;; domain refusal is not hidden behind the transport capability.
      (let ((session (make-session #:request (lambda (method parameters)
                                               (error "no host"))
                                   #:close (lambda () #t)
                                   #:open-new-tab-policy 'window)))
        (assert-matches #:pattern (make-regexp "one window")
          #:got (refusal-message
                 (lambda ()
                   (session-dispatch session 'tab-new
                                     (list "https://b.example/"))))
          #:name "the policy is the refusal a caller reads")))

    (test "tab-close reports the tab rule before a missing view.destroy capability"
      ;; A close that cannot happen is a tab-rule refusal, not "this core cannot
      ;; talk to the host".  The domain check runs before the capability check.
      (let ((session (quiet-session)))
        (assert-matches #:pattern (make-regexp "one tab")
          #:got (refusal-message (lambda () (session-dispatch session 'tab-close '())))
          #:name "the last tab is refused by the rule that knows it")))

    (test "a tab click activates the tab it names"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (forget-sent! conversation)
        (let ((first (car (workspace-tabs workspace))))
          (tab-click! session (tab-id first) "activate")
          (assert-equal #:expect (tab-id first)
            #:got (tab-id (workspace-active-tab workspace))
            #:name "the clicked tab becomes active")
          (assert-length #:expect 1
            #:got (conversation-events conversation "tab.strip")
            #:name "the switch publishes one strip")
          (assert-equal #:expect (tab-id first)
            #:got (assoc-ref (car (car (strips conversation))) "id")
            #:name "with the clicked tab marked active")
          (tab-click! session 99 "activate")
          (assert-equal #:expect (tab-id first)
            #:got (tab-id (workspace-active-tab workspace))
            #:name "an id the workspace does not hold changes nothing"))))

    (test "a tab click closes the tab it names even when it is not active"
      (let* ((conversation (make-conversation))
             (session (make-session #:request (conversation-request conversation)
                                    #:close (lambda () #t)
                                    #:send (conversation-send conversation)
                                    #:open-new-tab-policy 'sibling))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (forget-sent! conversation)
        (let* ((first (car (workspace-tabs workspace)))
               (active (workspace-active-tab workspace))
               (closed-id (tab-id first)))
          (tab-click! session closed-id "close")
          (assert-equal #:expect 1
            #:got (workspace-tab-count workspace)
            #:name "the clicked tab is gone")
          (assert-equal #:expect (tab-id active)
            #:got (tab-id (workspace-active-tab workspace))
            #:name "the active tab stays active")
          (assert-length #:expect 1
            #:got (conversation-events conversation "tab.strip")
            #:name "the close publishes one strip")
          (assert-equal #:expect '("v1")
            #:got (map (lambda (request) (assoc-ref (cdr request) "view"))
                       (filter (lambda (request)
                                 (equal? "view.destroy" (car request)))
                               (conversation-requests conversation)))
            #:name "the closed tab's view is destroyed"))))

    (test "pin, move and switch each publish exactly one strip snapshot"
      (let* ((conversation (make-conversation))
             (session (make-session #:request (conversation-request conversation)
                                    #:close (lambda () #t)
                                    #:send (conversation-send conversation)
                                    #:open-new-tab-policy 'sibling))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (session-dispatch session 'tab-new (list "https://c.example/"))
        (session-dispatch session 'tab-previous '())
        (assert-equal #:expect 2
          #:got (tab-id (workspace-active-tab workspace))
          #:name "the middle sibling is active")
        (forget-sent! conversation)
        (session-dispatch session 'tab-pin '())
        (assert-length #:expect 1
          #:got (conversation-events conversation "tab.strip")
          #:name "pinning publishes one snapshot")
        (let ((rows (car (strips conversation))))
          (assert-equal #:expect '((2 #t) (1 #f) (3 #f))
            #:got (map (lambda (row)
                         (list (assoc-ref row "id")
                               (assoc-ref row "pinned")))
                       rows)
            #:name "with the pinned root first and its pin stated"))
        (session-dispatch session 'tab-pin '())
        (forget-sent! conversation)
        (session-dispatch session 'tab-move (list 1))
        (assert-length #:expect 1
          #:got (conversation-events conversation "tab.strip")
          #:name "moving publishes one snapshot")
        (assert-equal #:expect '(1 3 2)
          #:got (map (lambda (row) (assoc-ref row "id"))
                     (car (strips conversation)))
          #:name "in the order the move made")
        (forget-sent! conversation)
        (session-dispatch session 'tab-next '())
        (assert-length #:expect 1
          #:got (conversation-events conversation "tab.strip")
          #:name "a switch publishes one snapshot")
        (assert-equal #:expect 1
          #:got (assoc-ref (car (car (strips conversation))) "id")
          #:name "marked active in strip order")
        (assert-equal #:expect '(1)
          #:got (map (lambda (row) (assoc-ref row "id"))
                     (filter (lambda (row) (assoc-ref row "active"))
                             (car (strips conversation))))
          #:name "and only that row is active")))

    (test "the strip revision moves on a switch and on a page's title"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (let ((before (workspace-strip-revision workspace)))
          (workspace-strip workspace)
          (assert-equal #:expect before
            #:got (workspace-strip-revision workspace)
            #:name "reading the strip redraws nothing")
          (note-title! session (session-buffer session) "Example Domain")
          (assert-equal #:expect (+ before 1)
            #:got (workspace-strip-revision workspace)
            #:name "a title the page reports moves it")
          (session-dispatch session 'tab-previous '())
          (assert-equal #:expect (+ before 1)
            #:got (workspace-strip-revision workspace)
            #:name "switching to the only tab changes nothing"))))

    (test "tab-unload releases every view and keeps the page, layout and cursor"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session))
             (tab-a (workspace-active-tab workspace)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'split-window-below '())
        (let* ((panes (frame-windows (tab-frame tab-a)))
               (bottom (second panes)))
          (set-window-scroll! bottom 240)
          (session-dispatch session 'zoom '(1.5))
          (note-title! session (session-buffer session) "A")
          (session-dispatch session 'tab-new (list "https://b.example/"))
          (session-dispatch session 'tab-previous '())
          (let ((url (buffer-url (tab-buffer tab-a)))
                (cursor (buffer-visit-cursor (tab-buffer tab-a)))
                (variables (buffer-variables (tab-buffer tab-a)))
                (frame (tab-frame tab-a))
                (old-views (map window-view panes)))
            (forget-sent! conversation)
            (let ((unloaded (session-dispatch session 'tab-unload '())))
              (assert-true (eq? unloaded tab-a)
                #:name "unload answers the tab it unloaded")
              (assert-equal #:expect 'unloaded
                #:got (tab-lifecycle tab-a)
                #:name "the tab records that its views are gone")
              (assert-equal #:expect 2
                #:got (workspace-tab-count workspace)
                #:name "the tab is still in the workspace")
              (assert-equal #:expect 2
                #:got (tab-id (workspace-active-tab workspace))
                #:name "the tab before it is active while it is unloaded")
              (assert-equal #:expect frame
                #:got (tab-frame tab-a)
                #:name "its frame and split tree are the same values")
              (assert-equal #:expect old-views
                #:got (map window-view panes)
                #:name "every pane keeps the handle its view will resume under")
              (assert-equal #:expect old-views
                #:got (suspends conversation)
                #:name "both pane surfaces are released, not only the focused one")
              (assert-equal #:expect url
                #:got (buffer-url (tab-buffer tab-a))
                #:name "the URL is kept for the next activation")
              (assert-equal #:expect cursor
                #:got (buffer-visit-cursor (tab-buffer tab-a))
                #:name "and so is its place in the visit tree")
              (assert-equal #:expect variables
                #:got (buffer-variables (tab-buffer tab-a))
                #:name "zoom and every other buffer variable survive")
              (assert-equal #:expect 240
                #:got (window-scroll bottom)
                #:name "the pane's scroll anchor is kept too")
              (assert-length #:expect 0
                #:got (filter (lambda (request)
                                (equal? "view.destroy" (car request)))
                              (conversation-requests conversation))
                #:name "an unload destroys no view handle")
              (assert-length #:expect 1
                #:got (conversation-events conversation "tab.strip")
                #:name "the unload publishes one strip snapshot")
              (let ((rows (car (strips conversation))))
                (assert-equal #:expect '("unloaded" "live")
                  #:got (map (lambda (row) (assoc-ref row "lifecycle")) rows)
                  #:name "the strip tells the host which tab is unloaded")
                (assert-equal #:expect '(#f #t)
                  #:got (map (lambda (row) (assoc-ref row "active")) rows)
                  #:name "and the unloaded tab is not the active one")))
            (forget-sent! conversation)
            (forget-requests! conversation)
            (session-dispatch session 'tab-previous '())
            (assert-equal #:expect 'live
              #:got (tab-lifecycle tab-a)
              #:name "activating the unloaded tab makes it live again")
            (assert-equal #:expect url
              #:got (buffer-url (tab-buffer tab-a))
              #:name "with the URL it kept")
            (assert-equal #:expect cursor
              #:got (buffer-visit-cursor (tab-buffer tab-a))
              #:name "and the visit it was on")
            (assert-equal #:expect variables
              #:got (buffer-variables (tab-buffer tab-a))
              #:name "and the variables it was using")
            (assert-equal #:expect 240
              #:got (window-scroll bottom)
              #:name "and the scroll anchor it had")
            (assert-length #:expect 2
              #:got (frame-windows (tab-frame tab-a))
              #:name "the split is still two panes")
            (assert-equal #:expect old-views
              #:got (map window-view panes)
              #:name "every pane comes back under the handle it kept")
            (assert-equal #:expect old-views
              #:got (resumes conversation)
              #:name "and each of those handles is resumed once")
            (assert-equal #:expect `(("navigate" ,url) ("navigate" ,url))
              #:got (map (lambda (request)
                           (list (assoc-ref (cdr request) "command")
                                 (assoc-ref (assoc-ref (cdr request) "arguments") "url")))
                         (filter (lambda (request)
                                   (and (equal? "view.command" (car request))
                                     (equal? "navigate"
                                             (assoc-ref (cdr request) "command"))))
                                 (conversation-requests conversation)))
              #:name "each resumed view is navigated back to the stored page")
            (assert-length #:expect 1
              #:got (conversation-events conversation "tab.strip")
              #:name "the resume publishes the row change once")))))

    (test "a resumed Tor tab is routed again before it navigates"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'proxy-tor '())
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (session-dispatch session 'tab-previous '())
        (forget-requests! conversation)
        (session-dispatch session 'tab-unload '())
        (session-dispatch session 'tab-previous '())
        (assert-equal #:expect '(("v1" "proxy") ("v1" "navigate"))
          #:got (filter (lambda (pair) (equal? (car pair) "v1"))
                        (conversation-commands conversation))
          #:name "the route is given before the page is loaded again")))

    (test "tab-unload refuses the last tab and a pinned tab"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session)))
        (forget-sent! conversation)
        (assert-matches #:pattern (make-regexp "one tab")
          #:got (refusal-message (lambda () (session-dispatch session 'tab-unload '())))
          #:name "the last tab has no survivor and is refused by name")
        (assert-length #:expect 0
          #:got (conversation-requests conversation)
          #:name "and nothing was sent")
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (session-dispatch session 'tab-previous '())
        (session-dispatch session 'tab-pin '())
        (forget-sent! conversation)
        (assert-matches #:pattern (make-regexp "pinned")
          #:got (refusal-message (lambda () (session-dispatch session 'tab-unload '())))
          #:name "a pinned tab is never evicted")
        (assert-equal #:expect 'live
          #:got (tab-lifecycle (workspace-active-tab workspace))
          #:name "so it keeps its views")
        (assert-length #:expect 0
          #:got (filter (lambda (request)
                          (equal? "view.destroy" (car request)))
                        (conversation-requests conversation))
          #:name "and the refusal sent no view.destroy")))

    (test "a crashed tab is marked and restart makes it live again"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session))
             (tab (workspace-active-tab workspace)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (show-crash-page session "v1" "the renderer process crashed")
        (assert-equal #:expect 'crashed
          #:got (tab-lifecycle tab)
          #:name "the tab showing the crash page says so")
        (assert-equal #:expect "crashed"
          #:got (assoc-ref (car (last (strips conversation))) "lifecycle")
          #:name "and the strip row carries the state")
        (assert-equal #:expect #f
          #:got (show-error-page session "v1" "https://a.example/"
                                 "a late load failure")
          #:name "a load failure after the crash cannot replace the crash page")
        (assert-equal #:expect 'crash
          #:got (buffer-page (tab-buffer tab))
          #:name "the crash marker stays, so restart still knows where it is")
        (forget-sent! conversation)
        (session-dispatch session 'restart '())
        (assert-equal #:expect 'live
          #:got (tab-lifecycle tab)
          #:name "restarting the page makes the tab live again")
        (assert-equal #:expect "live"
          #:got (assoc-ref (car (last (strips conversation))) "lifecycle")
          #:name "and the strip says so in the same snapshot as the title")
        (assert-length #:expect 1
          #:got (conversation-events conversation "tab.strip")
          #:name "recovery publishes once, not once for the state and once for the title")))

    (test "a refused crash-page navigation still marks the tab crashed"
      (let* ((conversation (make-conversation))
             (fail? #f)
             (session (refusing-session
                       conversation
                       (lambda (method parameters)
                         (and fail?
                           (equal? "view.command" method)
                           (equal? "navigate"
                                   (assoc-ref parameters "command"))))))
             (workspace (session-workspace session))
             (tab (workspace-active-tab workspace)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (set! fail? #t)
        (let ((failure (caught (lambda ()
                                 (show-crash-page session "v1"
                                                  "the renderer process crashed")))))
          (assert-true (ipc-error? failure)
            #:name "the refused crash document reaches the event loop")
          (assert-equal #:expect 'crash
            #:got (buffer-page (tab-buffer tab))
            #:name "the page marker says what the renderer did")
          (assert-equal #:expect 'crashed
            #:got (tab-lifecycle tab)
            #:name "and the lifecycle was refreshed before the refusal")
          (assert-equal #:expect "crashed"
            #:got (assoc-ref (car (last (strips conversation))) "lifecycle")
            #:name "the strip never says live while the page says crash"))))

    (test "a crash in a background tab marks that tab, not the active one"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session))
             (first (workspace-active-tab workspace)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (let ((second (session-dispatch session 'tab-new (list "https://b.example/"))))
          (show-crash-page session "v1" "the renderer process crashed")
          (assert-equal #:expect 'crashed
            #:got (tab-lifecycle first)
            #:name "the tab that owned the dead view is marked")
          (assert-equal #:expect 'live
            #:got (tab-lifecycle second)
            #:name "the active tab is not blamed for another tab's crash")
          (assert-equal #:expect '("crashed" "live")
            #:got (map (lambda (row) (assoc-ref row "lifecycle"))
                       (last (strips conversation)))
            #:name "the strip states each tab's own lifecycle"))))

    (test "an unloaded crash page resumes as crashed, and restart makes it live"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session))
             (tab-a (workspace-active-tab workspace)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (show-crash-page session "v1" "the renderer process crashed")
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (session-dispatch session 'tab-previous '())
        (assert-equal #:expect 'crashed
          #:got (tab-lifecycle tab-a)
          #:name "the crash page marks its tab before the unload")
        (session-dispatch session 'tab-unload '())
        (assert-equal #:expect 'unloaded
          #:got (tab-lifecycle tab-a)
          #:name "unloading keeps the crash page in the buffer, not the view")
        (session-dispatch session 'tab-previous '())
        (assert-equal #:expect tab-a
          #:got (workspace-active-tab workspace)
          #:name "activating the unloaded tab resumes it")
        (assert-equal #:expect 'crashed
          #:got (tab-lifecycle tab-a)
          #:name "and it is still crashed, because the page is still a crash page")
        (assert-equal #:expect 'crash
          #:got (buffer-page (tab-buffer tab-a))
          #:name "the restored page is the crash document")
        (assert-equal #:expect '("crashed" "live")
          #:got (map (lambda (row) (assoc-ref row "lifecycle"))
                     (last (strips conversation)))
          #:name "the strip never calls a crash page live")
        (session-dispatch session 'restart '())
        (assert-equal #:expect 'live
          #:got (tab-lifecycle tab-a)
          #:name "restarting the restored page makes it live")
        (assert-equal #:expect #f
          #:got (buffer-page (tab-buffer tab-a))
          #:name "and the crash marker is gone")))

    (test "late crash and failure reports do not revive an unloaded tab"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session))
             (tab-a (workspace-active-tab workspace)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (session-dispatch session 'tab-previous '())
        (session-dispatch session 'tab-unload '())
        (forget-sent! conversation)
        (assert-equal #:expect #f
          #:got (show-crash-page session "v1" "a late renderer report")
          #:name "a crash report for a suspended view is ignored")
        (assert-equal #:expect 'unloaded
          #:got (tab-lifecycle tab-a)
          #:name "and cannot mark the tab crashed")
        (assert-equal #:expect #f
          #:got (buffer-page (tab-buffer tab-a))
          #:name "the buffer does not gain a crash page it never showed")
        (assert-equal #:expect #f
          #:got (show-error-page session "v1" "https://a.example/" "a late failure")
          #:name "a failure report for the same suspended view is ignored")
        (assert-equal #:expect 'unloaded
          #:got (tab-lifecycle tab-a)
          #:name "and cannot make the tab live again")
        (assert-length #:expect 0
          #:got (conversation-sent conversation)
          #:name "neither report sent a command to a view that has no surface")
        (session-dispatch session 'tab-previous '())
        (assert-equal #:expect 'live
          #:got (tab-lifecycle tab-a)
          #:name "activation resumes the tab normally")
        (assert-equal #:expect '("v1")
          #:got (resumes conversation)
          #:name "under the handle the tab kept")))

    (test "leaving a tab counts as using it for the idle policy"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation #:idle-seconds 10))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (session-dispatch session 'tab-previous '())
        (session-idle-tick! session 1000)
        ;; A was active from the baseline until this switch, at 20 seconds.  Its
        ;; old baseline stamp would make it look idle for 19 seconds already.
        (session-dispatch session 'tab-previous '())
        (forget-sent! conversation)
        (assert-equal #:expect '()
          #:got (session-idle-tick! session 21000)
          #:name "the tab just left is not unloaded on the next tick")
        (assert-equal #:expect '(live live)
          #:got (map tab-lifecycle (workspace-tabs workspace))
          #:name "both tabs keep their surfaces")
        (assert-length #:expect 0
          #:got (suspends conversation)
          #:name "and nothing was suspended")))

    (test "a failed resume destroys its new views and leaves the tab unloaded"
      (let* ((conversation (make-conversation))
             (fail? #f)
             (navigations 0)
             (session (refusing-session
                       conversation
                       (lambda (method parameters)
                         (and fail?
                           (equal? "view.command" method)
                           (equal? "navigate"
                                   (assoc-ref parameters "command"))
                           (begin
                             (set! navigations (+ navigations 1))
                             (= navigations 2))))))
             (workspace (session-workspace session))
             (tab-a (workspace-active-tab workspace)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'split-window-below '())
        (set-buffer-load-state! (tab-buffer tab-a) 'finished)
        (let ((tab-b (session-dispatch session 'tab-new
                                       (list "https://b.example/"))))
          (session-dispatch session 'tab-previous '())
          (session-dispatch session 'tab-unload '())
          (forget-sent! conversation)
          (set! fail? #t)
          (let ((failure (caught (lambda () (session-dispatch session 'tab-previous '())))))
            (assert-true (ipc-error? failure)
              #:name "the host's refusal reaches the caller")
            (assert-equal #:expect 'unloaded
              #:got (tab-lifecycle tab-a)
              #:name "the tab stays unloaded when its views cannot be prepared")
            (assert-equal #:expect tab-b
              #:got (workspace-active-tab workspace)
              #:name "the tab that was on screen is active again")
            (assert-equal #:expect '("v1" "v2")
              #:got (map window-view (frame-windows (tab-frame tab-a)))
              #:name "the unloaded tab keeps its own handles, not half a new layout")
            (assert-equal #:expect '("v3")
              #:got (map window-view (frame-windows (tab-frame tab-b)))
              #:name "and the old tab still shows the view it had")
            (assert-equal #:expect 'finished
              #:got (buffer-load-state (tab-buffer tab-a))
              #:name "the buffer keeps the load state it had before the resume")
            (assert-length #:expect 0
              #:got (filter (lambda (request)
                              (equal? "view.destroy" (car request)))
                            (conversation-requests conversation))
              #:name "a failed resume destroys no handle the tab still owns")
            (assert-equal #:expect '("v1" "v2")
              #:got (resumes conversation)
              #:name "both handles were resumed before the refusal reached them")
            (assert-equal #:expect '("v1" "v2")
              #:got (suspends conversation)
              #:name "and released again when the resume rolls back"))
          (set! fail? #f)
          (forget-sent! conversation)
          (forget-requests! conversation)
          (session-dispatch session 'tab-previous '())
          (assert-equal #:expect 'live
            #:got (tab-lifecycle tab-a)
            #:name "a later activation resumes the tab normally")
          (assert-length #:expect 2
            #:got (frame-windows (tab-frame tab-a))
            #:name "the split is still two panes")
          (assert-equal #:expect '("v1" "v2")
            #:got (map window-view (frame-windows (tab-frame tab-a)))
            #:name "with the same handles in every pane")
          (assert-equal #:expect '("v1" "v2")
            #:got (resumes conversation)
            #:name "resuming an already-live handle is the host's no-op"))))

    (test "tab-unload uses the close survivor, not a wrap to the last tab"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session))
             (first (workspace-active-tab workspace)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (session-dispatch session 'tab-new (list "https://c.example/"))
        (press session (key-scheme 'emacs) "C-x t O")
        (press session (key-scheme 'emacs) "C-x t O")
        (assert-equal #:expect first
          #:got (workspace-active-tab workspace)
          #:name "the first of three tabs is active")
        (session-dispatch session 'tab-unload '())
        (assert-equal #:expect "https://b.example/"
          #:got (buffer-url (tab-buffer (workspace-active-tab workspace)))
          #:name "the tab before it takes over, not the one at the end")
        (assert-equal #:expect 'unloaded
          #:got (tab-lifecycle first)
          #:name "the first tab is unloaded")
        (assert-equal #:expect 'live
          #:got (tab-lifecycle (workspace-active-tab workspace))
          #:name "and its successor keeps its views")))

    (test "a refused restart restores the crash page and a later retry succeeds"
      (let* ((conversation (make-conversation))
             (fail? #f)
             (session (refusing-session
                       conversation
                       (lambda (method parameters)
                         (and fail?
                           (equal? "view.command" method)
                           (equal? "navigate"
                                   (assoc-ref parameters "command"))
                           (begin (set! fail? #f) #t)))))
             (workspace (session-workspace session))
             (tab (workspace-active-tab workspace)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (show-crash-page session "v1" "the renderer process crashed")
        (let* ((buffer (tab-buffer tab))
               (crash-url (buffer-page-url buffer)))
          (set! fail? #t)
          (assert-true (ipc-error? (caught (lambda () (session-dispatch session 'restart '()))))
            #:name "the refused navigation reaches the caller")
          (assert-equal #:expect 'crash
            #:got (buffer-page buffer)
            #:name "the crash marker is restored, not cleared")
          (assert-equal #:expect crash-url
            #:got (buffer-page-url buffer)
            #:name "with the crash document the pane is still showing")
          (assert-equal #:expect "Renderer crashed"
            #:got (buffer-title buffer)
            #:name "and the title that explains it")
          (assert-equal #:expect 'crashed
            #:got (tab-lifecycle tab)
            #:name "the tab lifecycle stays crashed")
          (assert-equal #:expect 'failed
            #:got (buffer-load-state buffer)
            #:name "and the load is still the dead page's failure")
          (let ((params (cdr (last (conversation-requests conversation)))))
            (assert-equal #:expect crash-url
              #:got (assoc-ref (assoc-ref params "arguments") "url")
              #:name "the failed pane was navigated back to the crash page"))
          (session-dispatch session 'reload '())
          (assert-equal #:expect #f
            #:got (buffer-page buffer)
            #:name "a later reload recovers the page")
          (assert-equal #:expect 'live
            #:got (tab-lifecycle tab)
            #:name "and makes the tab live"))))

    (test "the idle policy unloads only a hidden, unpinned, live tab past its interval"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation
                                            #:idle-seconds 10
                                            #:open-new-tab-policy 'sibling))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://one.example/"))
        (session-dispatch session 'tab-new (list "https://two.example/"))
        (session-dispatch session 'tab-new (list "https://three.example/"))
        (session-dispatch session 'tab-new (list "https://four.example/"))
        (let* ((tabs (workspace-tabs workspace))
               (one (list-ref tabs 0))
               (two (list-ref tabs 1))
               (three (list-ref tabs 2))
               (four (list-ref tabs 3)))
          (workspace-pin! workspace (tab-id two))
          (show-crash-page session "v1" "the renderer process crashed")
          ;; The first tick is the baseline: it must not unload the tabs that
          ;; were already open when the session started.
          (assert-equal #:expect '()
            #:got (session-idle-tick! session 1000)
            #:name "the first tick only starts every tab's clock")
          (assert-equal #:expect '()
            #:got (session-idle-tick! session 10999)
            #:name "one millisecond before the interval nothing is unloaded")
          (forget-sent! conversation)
          (assert-equal #:expect (list three)
            #:got (session-idle-tick! session 11000)
            #:name "the hidden live tab is the one the policy unloads")
          (assert-equal #:expect 'unloaded
            #:got (tab-lifecycle three)
            #:name "the chosen tab is marked unloaded")
          (assert-equal #:expect 'crashed
            #:got (tab-lifecycle one)
            #:name "a crashed tab keeps its crash page for recovery")
          (assert-equal #:expect 'live
            #:got (tab-lifecycle two)
            #:name "a pinned tab is never evicted")
          (assert-equal #:expect 'live
            #:got (tab-lifecycle four)
            #:name "and the active tab is never evicted")
          (assert-equal #:expect '("v3")
            #:got (suspends conversation)
            #:name "only the chosen tab's surface is released")
          (assert-length #:expect 1
            #:got (conversation-events conversation "tab.strip")
            #:name "all policy unloads in one tick publish one strip")
          (assert-equal #:expect '()
            #:got (session-idle-tick! session 12000)
            #:name "a tab already unloaded is not unloaded twice")
          (forget-sent! conversation)
          (session-dispatch session 'tab-previous '())
          (assert-equal #:expect 'live
            #:got (tab-lifecycle three)
            #:name "activating the idle-unloaded tab resumes it")
          (assert-equal #:expect '("v3")
            #:got (resumes conversation)
            #:name "under the handle it kept"))))

    (test "one idle tick unloads every eligible tab and publishes one strip"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation
                                            #:idle-seconds 10
                                            #:open-new-tab-policy 'sibling))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://one.example/"))
        (session-dispatch session 'tab-new (list "https://two.example/"))
        (session-dispatch session 'tab-new (list "https://three.example/"))
        (let* ((tabs (workspace-tabs workspace))
               (one (list-ref tabs 0))
               (two (list-ref tabs 1))
               (three (list-ref tabs 2)))
          (session-idle-tick! session 1000)
          (forget-sent! conversation)
          (assert-equal #:expect (list one two)
            #:got (session-idle-tick! session 11000)
            #:name "both hidden live tabs cross the threshold in one tick")
          (assert-equal #:expect '(unloaded unloaded live)
            #:got (map tab-lifecycle tabs)
            #:name "the two hidden tabs are unloaded and the active one stays live")
          (assert-equal #:expect 'live
            #:got (tab-lifecycle three)
            #:name "the active tab keeps its engine surface")
          (assert-equal #:expect '("v1" "v2")
            #:got (suspends conversation)
            #:name "both surfaces are released")
          (assert-length #:expect 1
            #:got (conversation-events conversation "tab.strip")
            #:name "the whole tick is one strip snapshot"))))

    (test "the idle policy can be disabled, and a bad interval is refused"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation #:idle-seconds #f)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (session-dispatch session 'tab-previous '())
        (assert-equal #:expect '()
          #:got (session-idle-tick! session 1000000)
          #:name "a disabled policy unloads nothing, however long the wait")
        (assert-equal #:expect 'live
          #:got (tab-lifecycle (workspace-active-tab (session-workspace session)))
          #:name "the hidden tab stays live"))
      (assert-matches #:pattern (make-regexp "whole number of seconds")
        #:got (session-refusal-message
               (lambda () (make-session #:request (lambda (method parameters) '())
                                        #:close (lambda () #t)
                                        #:idle-seconds -1)))
        #:name "a negative interval is refused by name"))

    (test "consult combines sources, labels their rows and annotates commands"
      (let* ((session (quiet-session))
             (prompt (consult session)))
        (assert-equal #:expect "Consult"
          #:got (prompt-title prompt)
          #:name "the command opens the consult prompt")
        (assert-true (prompt-open? prompt)
          #:name "the prompt is open for the session to read")
        (assert-true (pair? (prompt-rows prompt))
          #:name "the command source offers rows even with no page open")
        (prompt-set-input! prompt "execute extended")
        (let* ((rows (prompt-rows prompt))
               (row (find (lambda (candidate)
                            (equal? (prompt-row-title candidate)
                                    "execute-extended-command"))
                          rows)))
          (assert-true (and row #t)
            #:name "the command is found by words in any order")
          (assert-equal #:expect "command-command-execute-extended-command"
            #:got (prompt-row-id row)
            #:name "the row's id names its source")
          (assert-true (and (string-contains (prompt-row-annotation row) "M-x") #t)
            #:name "the command's key is its annotation"))
        (prompt-set-input! prompt "M-x")
        (assert-true (and (find (lambda (candidate)
                                  (equal? (prompt-row-title candidate)
                                          "execute-extended-command"))
                                (prompt-rows prompt))
                       #t)
          #:name "the key in the annotation finds the command by itself")
        (prompt-set-input! prompt "C-x C-f")
        (assert-true (and (find (lambda (candidate)
                                  (equal? (prompt-row-title candidate) "open"))
                                (prompt-rows prompt))
                       #t)
          #:name "a key sequence finds the command it runs")))

    (test "consult-open offers the places to open, and no commands"
      (let* ((session (quiet-session))
             (prompt (call-interactively session 'consult-open)))
        (assert-equal #:expect "Consult open"
          #:got (prompt-title prompt)
          #:name "the command opens its own prompt")
        (let ((ids (map prompt-row-id (prompt-rows prompt))))
          (assert-true (and (find (lambda (id) (string-prefix? "buffer-" id)) ids) #t)
            #:name "the openable places are offered")
          (assert-equal #:expect '()
            #:got (filter (lambda (id) (string-prefix? "command-" id)) ids)
            #:name "and the command source is left out"))
        (prompt-set-input! prompt "C-x C-f")
        (assert-false (find (lambda (row)
                              (string-prefix? "command-" (prompt-row-id row)))
                            (prompt-rows prompt))
          #:name "so a key annotation cannot turn it into the M-x palette")))

    (test "consult-search adds the web row for a query and searches commands too"
      (let* ((session (quiet-session))
             (prompt (call-interactively session 'consult-search)))
        (assert-equal #:expect "Consult search"
          #:got (prompt-title prompt)
          #:name "the command opens the interactive search prompt")
        (assert-equal #:expect '()
          #:got (filter (lambda (row)
                          (equal? (prompt-row-id row) "search-search-web"))
                        (prompt-rows prompt))
          #:name "an empty query offers no web-search row")
        (prompt-set-input! prompt "guile scheme")
        (let ((search (find (lambda (row)
                              (equal? (prompt-row-id row) "search-search-web"))
                            (prompt-rows prompt))))
          (assert-true (and search #t)
            #:name "a non-empty query adds one web-search row")
          (assert-matches #:pattern (make-regexp "guile scheme")
            #:got (prompt-row-title search)
            #:name "whose title names the query")
          (assert-equal #:expect "https://duckduckgo.com/?q=guile%20scheme"
            #:got (prompt-row-preview search)
            #:name "and whose preview is the search URL the row would open"))
        (prompt-set-input! prompt "execute extended")
        (assert-true (and (find (lambda (row)
                                  (equal? (prompt-row-title row)
                                          "execute-extended-command"))
                                (prompt-rows prompt))
                       #t)
          #:name "the command source is searched as it is in consult")))

    (test "the context menu is a prompt of ordinary commands (M6 context menu)"
      (let* ((session (quiet-session))
             (prompt (context-menu session))
             (rows (prompt-rows prompt))
             (ids (map prompt-row-id rows)))
        (assert-equal #:expect "Context menu"
          #:got (prompt-title prompt)
          #:name "the command opens the menu prompt")
        (assert-equal #:expect 'prompt
          #:got (prompt-presentation prompt)
          #:name "M-x context-menu is the ordinary bottom prompt, with no pointer to anchor at")
        (assert-equal #:expect #f
          #:got (prompt-anchor prompt)
          #:name "and it carries no frame anchor")
        (assert-true (and (member "context:back" ids)
                       (member "context:reload" ids)
                       (member "context:find" ids)
                       (member "context:devtools" ids)
                       (member "context:commands" ids)
                       #t)
          #:name "with page actions, devtools and the whole command registry")
        (assert-equal #:expect '()
          #:got (filter (lambda (id)
                          (member id '("context:open-link-new-tab"
                                       "context:search-selection")))
                        ids)
          #:name "a keyboard menu has no target rows, because it has no target")
        (assert-true (and (session-command session 'context-menu) #t)
          #:name "and M-x can run the command itself")
        (let ((reload (find (lambda (row)
                              (equal? "context:reload" (prompt-row-id row)))
                            rows)))
          (assert-equal #:expect "Reload"
            #:got (prompt-row-title reload)
            #:name "a row is titled by what it does")
          (assert-equal #:expect "load this page again"
            #:got (prompt-row-detail reload)
            #:name "and says what that is"))
        (assert-equal #:expect '()
          #:got (filter (lambda (id) (equal? id "context:reader")) ids)
          #:name "a mode toggle is absent when the mode is not installed")))

    (test "a right-click target adds a link row and a selection row that act"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (start (session-buffer session))
             (link "https://example.org/linked")
             (selection "guile scheme"))
        (session-dispatch session 'open-url (list "https://example.org/start"))
        (let* ((prompt (context-menu session #:link link #:selection selection))
               (rows (prompt-rows prompt))
               (ids (map prompt-row-id rows))
               (link-row (find (lambda (row)
                                 (equal? "context:open-link-new-tab"
                                         (prompt-row-id row)))
                               rows))
               (selection-row (find (lambda (row)
                                      (equal? "context:search-selection"
                                              (prompt-row-id row)))
                                    rows)))
          (assert-equal #:expect '("context:open-link-new-tab"
                                   "context:search-selection")
            #:got (take ids 2)
            #:name "the target rows come first")
          (assert-equal #:expect "Open link in new tab"
            #:got (and link-row (prompt-row-title link-row))
            #:name "the link row says what it does")
          (assert-equal #:expect link
            #:got (and link-row (prompt-row-detail link-row))
            #:name "and names the address the page gave")
          (assert-equal #:expect "Search selected text"
            #:got (and selection-row (prompt-row-title selection-row))
            #:name "the selection row says what it does")
          (assert-equal #:expect selection
            #:got (and selection-row (prompt-row-detail selection-row))
            #:name "and names the text the page selected"))
        (session-submit-prompt! session #:row-id "context:open-link-new-tab")
        (assert-equal #:expect 2 #:got (length (session-buffers session))
          #:name "the link row leaves the original tab and opens a second")
        (assert-equal #:expect #t #:got (and (memq start (session-buffers session)) #t)
          #:name "the page the click was on is still open")
        (assert-equal #:expect link
          #:got (buffer-url (session-buffer session))
          #:name "the new tab shows the link")
        (context-menu session #:selection selection)
        (session-submit-prompt! session #:row-id "context:search-selection")
        (assert-equal #:expect "https://duckduckgo.com/?q=guile%20scheme"
          #:got (buffer-url (session-buffer session))
          #:name "the selection row searches the selected text")
        (context-menu session #:selection "example.org")
        (session-submit-prompt! session #:row-id "context:search-selection")
        (assert-equal #:expect "https://duckduckgo.com/?q=example.org"
          #:got (buffer-url (session-buffer session))
          #:name "a selection that looks like an address is still a search")))

    (test "a right-click opens a traditional menu at the pointer by default"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (buffer (session-dispatch session 'open-url (list %url)))
             (window (session-window session))
             (view (window-view window))
             (rect ((@@ (anansi session) window-rect) session window))
             (prompt (context-menu-for-view session view #:point (cons 12 34))))
        (assert-eq #:expect buffer
          #:got (session-buffer session)
          #:name "the menu is about the clicked view's buffer")
        (assert-equal #:expect 'menu
          #:got (prompt-presentation prompt)
          #:name "the default context menu is a traditional menu")
        (assert-equal #:expect (cons (+ (list-ref rect 0) 12)
                                     (+ (list-ref rect 1) 34))
          #:got (prompt-anchor prompt)
          #:name "anchored at the click converted to frame coordinates")
        (let* ((event (prompt-event prompt))
               (anchor (assoc-ref event "anchor")))
          (assert-equal #:expect "menu"
            #:got (assoc-ref event "style")
            #:name "the prompt event asks the chrome for a menu")
          (assert-equal #:expect (+ (list-ref rect 0) 12)
            #:got (assoc-ref anchor "x")
            #:name "and carries the frame x")
          (assert-equal #:expect (+ (list-ref rect 1) 34)
            #:got (assoc-ref anchor "y")
            #:name "and carries the frame y"))
        (session-prompt-input! session "hover" "context:reload")
        (assert-equal #:expect "context:reload"
          #:got (prompt-row-id (prompt-selected-row prompt))
          #:name "hovering a row selects it")
        (let* ((events (filter (lambda (message)
                                 (equal? (assoc-ref message "event") "prompt"))
                               (conversation-sent conversation)))
               (published (car (reverse events))))
          (assert-equal #:expect (prompt-selected-index prompt)
            #:got (assoc-ref published "selected")
            #:name "the selected index is republished to the chrome"))
        (session-prompt-input! session "text" "xyz")
        (assert-equal #:expect ""
          #:got (prompt-input prompt)
          #:name "typing cannot filter the traditional menu away")
        (session-prompt-input! session "key" "BS")
        (assert-equal #:expect ""
          #:got (prompt-input prompt)
          #:name "backspace leaves the menu input empty")))

    (test "the emacs context-menu setting keeps the bottom Vertico prompt"
      (call-with-config-file "(anansi! 'context-menu 'emacs)\n"
                             (lambda (path)
                               (let* ((conversation (make-conversation))
                                      (request (conversation-request conversation))
                                      (session
                                       (let ((session (make-session
                                                       #:request request
                                                       #:close (lambda () #t)
                                                       #:send (conversation-send conversation)
                                                       #:config (load-config-file path))))
                                         (session-dispatch session 'open-url (list %url))
                                         session))
                                      (view (window-view (session-window session)))
                                      (prompt (context-menu-for-view session view
                                                                     #:point (cons 12 34))))
                                 (assert-equal #:expect 'prompt
                                   #:got (prompt-presentation prompt)
                                   #:name "the emacs setting opens the ordinary bottom prompt")
                                 (assert-equal #:expect #f
                                   #:got (prompt-anchor prompt)
                                   #:name "without a menu anchor")
                                 (let ((event (prompt-event prompt)))
                                   (assert-equal #:expect #f
                                     #:got (assoc-ref event "style")
                                     #:name "the event has no menu style")
                                   (assert-equal #:expect #f
                                     #:got (assoc-ref event "anchor")
                                     #:name "and no anchor"))
                                 (let ((before (prompt-selected-index prompt)))
                                   (session-prompt-input! session "hover" "context:reload")
                                   (assert-equal #:expect before
                                     #:got (prompt-selected-index prompt)
                                     #:name "the bottom prompt ignores pointer hover"))
                                 (session-prompt-input! session "text" "reload")
                                 (assert-equal #:expect "reload"
                                   #:got (prompt-input prompt)
                                   #:name "and typing filters it as every prompt does")))))

    (test "the context menu ignores an empty or non-string target"
      (let* ((session (quiet-session))
             (rows ((@@ (anansi session) context-menu-actions)
                    session #:link "  " #:selection 42))
             (ids (map prompt-row-id rows)))
        (assert-equal #:expect '()
          #:got (filter (lambda (id)
                          (member id '("context:open-link-new-tab"
                                       "context:search-selection")))
                        ids)
          #:name "a target that is not text adds no row")))

    (test "a session publishes, ticks and closes its prompt through #:send"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (prompt (make-prompt #:title "Open URL" #:limit 10))
             (deliver! #f)
             (source (lambda (query deliver)
                       (set! deliver! deliver)
                       #f)))
        (prompt-add-source! prompt 'async source)
        (prompt-refresh! prompt)
        (session-show-prompt! session prompt)
        (let ((first (car (conversation-sent conversation))))
          (assert-equal #:expect "prompt"
            #:got (assoc-ref first "event")
            #:name "showing a prompt publishes the prompt event")
          (assert-equal #:expect "Open URL"
            #:got (assoc-ref first "title")
            #:name "the event carries the prompt's title"))
        (deliver! (list (make-prompt-row #:id "row" #:title "Result")))
        (session-prompt-tick! session)
        (let* ((events (conversation-sent conversation))
               (latest (car (reverse events))))
          (assert-equal #:expect 2
            #:got (length events)
            #:name "a delivery publishes one new snapshot")
          (assert-equal #:expect "Result"
            #:got (assoc-ref (vector-ref (assoc-ref latest "rows") 0) "title")
            #:name "the snapshot contains the delivered row"))
        (session-close-prompt! session)
        (assert-equal #:expect "prompt.close"
          #:got (assoc-ref (car (reverse (conversation-sent conversation))) "event")
          #:name "closing publishes prompt.close")
        (assert-equal #:expect #f
          #:got (session-prompt-buffer session)
          #:name "the session keeps no closed prompt")))

    (test "a session refuses a closed prompt and closes one it replaces"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (closed (make-prompt #:title "Closed")))
        (prompt-close! closed)
        (assert-matches #:pattern (make-regexp "closed prompt")
          #:got (session-refusal-message
                 (lambda () (session-show-prompt! session closed)))
          #:name "a closed prompt is refused before it can be stored")
        (assert-equal #:expect #f
          #:got (session-prompt-buffer session)
          #:name "the refusal leaves the session with no prompt")
        (let ((first (make-prompt #:title "First"))
              (second (make-prompt #:title "Second")))
          (session-show-prompt! session first)
          (session-show-prompt! session second)
          (assert-equal #:expect #f
            #:got (prompt-open? first)
            #:name "showing another prompt closes the one it replaces")
          (assert-eq #:expect second
            #:got (session-prompt-buffer session)
            #:name "and the session keeps the newest prompt"))))

    (test "M-3 open asks for a location, searches text, and opens a URL unchanged"
      (let ((recorded (make-requests)))
        (let* ((session (scripted-session recorded (make-prompt-script '())))
               (prompt (call-interactively session 'open)))
          (assert-true (prompt? prompt)
            #:name "open answers with the prompt it showed")
          (assert-equal #:expect "Open URL or search"
            #:got (prompt-title prompt)
            #:name "the prompt names what it is for")
          (assert-length #:expect 0
            #:got (prompt-rows prompt)
            #:name "an empty location offers no row to run")
          (prompt-set-input! prompt "guile scheme")
          (assert-equal #:expect "Search"
            #:got (prompt-row-detail (prompt-selected-row prompt))
            #:name "plain text is labelled as a search")
          (assert-equal #:expect "https://duckduckgo.com/?q=guile%20scheme"
            #:got (prompt-preview prompt)
            #:name "the row previews the URL that will open")
          (session-submit-prompt! session)
          (assert-equal #:expect "https://duckduckgo.com/?q=guile%20scheme"
            #:got (last-navigate-url recorded)
            #:name "Return opens the search URL")
          (assert-false (session-prompt-buffer session)
            #:name "and submitting closes the prompt"))
        (let* ((session (scripted-session recorded (make-prompt-script '())))
               (prompt (call-interactively session 'open)))
          (prompt-set-input! prompt "codeberg.org/x")
          (assert-equal #:expect "URL"
            #:got (prompt-row-detail (prompt-selected-row prompt))
            #:name "a host-shaped token is labelled as a URL")
          (session-submit-prompt! session)
          (assert-equal #:expect "codeberg.org/x"
            #:got (last-navigate-url recorded)
            #:name "and the URL is opened verbatim, with no search prefix"))))

    (test "the search-engine row chooses the engine plain text is searched on"
      ;; The `open' command classifies text the same way whatever the setting says;
      ;; the row only chooses where a search goes, so a person who prefers another
      ;; engine does not have to paste URLs by hand.
      (let ((searched (string-append "https://en.wikipedia.org/w/index.php?search="
                                     "guile%20scheme")))
        (call-with-config-file "(anansi! 'search-engine 'wikipedia)\n"
                               (lambda (path)
                                 (let ((recorded (make-requests)))
                                   (let* ((session (make-session
                                                    #:request (recording-request recorded)
                                                    #:close (lambda () #t)
                                                    #:send (lambda (message) #t)
                                                    #:config (load-config-file path)
                                                    #:config-file path))
                                          (prompt (call-interactively session 'open)))
                                     (prompt-set-input! prompt "guile scheme")
                                     (assert-equal #:expect searched
                                       #:got (prompt-preview prompt)
                                       #:name "the preview is the configured engine's search")
                                     (session-submit-prompt! session)
                                     (assert-equal #:expect searched
                                       #:got (last-navigate-url recorded)
                                       #:name "Return opens the configured engine's search")
                                     ;; A URL is still a URL: the row chooses the
                                     ;; engine for searches and nothing else.
                                     (let ((prompt (call-interactively session 'open)))
                                       (prompt-set-input! prompt "codeberg.org/x")
                                       (assert-equal #:expect "codeberg.org/x"
                                         #:got (prompt-preview prompt)
                                         #:name "the preview of a URL is the URL itself"))))))
        ;; A row outside the closed set is a finding, not a silent fallback.
        (call-with-config-file "(anansi! 'search-engine 'altavista)\n"
                               (lambda (path)
                                 (let ((config (load-config-file path)))
                                   (assert-false (config-ok? config)
                                     #:name "an engine outside the four is refused")
                                   (assert-equal #:expect 'duckduckgo
                                     #:got (config-value config 'search-engine)
                                     #:name "and the default engine stands"))))))

    (test "a search-engine-url template replaces the preset in open and consult-search"
      (let ((searched "https://kagi.com/search?q=guile%20scheme&lang=en"))
        (call-with-config-file
         "(anansi! 'search-engine-url \"https://kagi.com/search?q=%s&lang=en\")\n"
         (lambda (path)
           (let* ((recorded (make-requests))
                  (session (make-session
                            #:request (recording-request recorded)
                            #:close (lambda () #t)
                            #:send (lambda (message) #t)
                            #:config (load-config-file path)
                            #:config-file path))
                  (prompt (call-interactively session 'open)))
             (prompt-set-input! prompt "guile scheme")
             (assert-equal #:expect searched
               #:got (prompt-preview prompt)
               #:name "the open preview uses the configured template")
             (session-submit-prompt! session)
             (assert-equal #:expect searched
               #:got (last-navigate-url recorded)
               #:name "Return opens the template's search URL")
             (let ((prompt (call-interactively session 'consult-search)))
               (prompt-set-input! prompt "guile scheme")
               (let ((search (find (lambda (row)
                                     (equal? (prompt-row-id row)
                                             "search-search-web"))
                                   (prompt-rows prompt))))
                 (assert-true (and search #t)
                   #:name "consult-search still adds its web row")
                 (assert-equal #:expect searched
                   #:got (prompt-row-preview search)
                   #:name "with the template's search URL as preview")))
             ;; A URL is still a URL: the template only shapes searches.
             (let ((prompt (call-interactively session 'open)))
               (prompt-set-input! prompt "codeberg.org/x")
               (assert-equal #:expect "codeberg.org/x"
                 #:got (prompt-preview prompt)
                 #:name "a URL is still opened as itself")))))))

    (test "M-3 prompt.input appends text, removes it, selects and submits"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (define prompt (call-interactively session 'open))
        (session-prompt-input! session "text" "guile")
        (session-prompt-input! session "text" " scheme")
        (assert-equal #:expect "guile scheme"
          #:got (prompt-input prompt)
          #:name "typed text accumulates in the prompt")
        (assert-equal #:expect "https://duckduckgo.com/?q=guile%20scheme"
          #:got (prompt-preview prompt)
          #:name "and each edit refreshes the row and its preview")
        (session-prompt-input! session "key" "BS")
        (assert-equal #:expect "guile schem"
          #:got (prompt-input prompt)
          #:name "BS removes one character")
        (session-prompt-input! session "text" "e")
        (session-prompt-input! session "key" "RET")
        (assert-equal #:expect "https://duckduckgo.com/?q=guile%20scheme"
          #:got (last-request-url conversation "view.command")
          #:name "RET opens the URL the prompt showed")
        (assert-false (session-prompt-buffer session)
          #:name "and closes the prompt")))

    (test "a prompt row input runs exactly the row a pointer clicked"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (ran '())
             (prompt (make-prompt #:title "Click")))
        (prompt-add-source!
         prompt 'rows
         (lambda (query deliver)
           (list (make-prompt-row
                  #:id "first"
                  #:title "First"
                  #:action (lambda (row)
                             (set! ran (cons 'first ran))))
                 (make-prompt-row
                  #:id "second"
                  #:title "Second"
                  #:action (lambda (row)
                             (set! ran (cons 'second ran)))))))
        (prompt-refresh! prompt)
        (session-show-prompt! session prompt)
        (session-prompt-input! session "row" "second")
        (assert-equal #:expect '(second)
          #:got ran
          #:name "the clicked id runs that row, not the selected first row")
        (assert-false (session-prompt-buffer session)
          #:name "and the prompt closes after the action")
        (session-prompt-input! session "row" "first")
        (assert-equal #:expect '(second)
          #:got ran
          #:name "a row input after the close is ignored, not an error")))

    (test "M-3 M-x lists every reachable command and runs a chosen one"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (prompt (call-interactively session 'execute-extended-command)))
        (assert-equal #:expect "Execute command"
          #:got (prompt-title prompt)
          #:name "M-x opens the command palette")
        (assert-equal #:expect 10
          #:got (prompt-limit prompt)
          #:name "and shows the ten rows its documentation promises")
        ;; Which commands open on screen follows the alphabet, not a list a person
        ;; has in mind: the core now has more than ten, and the palette shows a
        ;; window of ten that scrolls.  The asserts below filter to the two names
        ;; rather than assuming they sort into the opening rows, because the rows
        ;; a new command pushes down are not a promise the registry makes.
        (prompt-set-input! prompt "history")
        (assert-true (and (find (lambda (row) (equal? (prompt-row-title row)
                                                      "history-search"))
                                (prompt-rows prompt))
                       #t)
          #:name "the history command is offered")
        (prompt-set-input! prompt "bookmark")
        (assert-true (and (find (lambda (row) (equal? (prompt-row-title row)
                                                      "bookmark-jump"))
                                (prompt-rows prompt))
                       #t)
          #:name "and the bookmark command is offered")
        (prompt-set-input! prompt "")
        ;; The palette keeps every command and scrolls its window: ten steps down
        ;; reach the row past the ten it first showed.
        (assert-true (> (prompt-total prompt) 10)
          #:name "the palette holds more commands than its window")
        (do ((step 0 (+ step 1))) ((= step 10))
          (session-prompt-input! session "key" "DOWN"))
        (assert-equal #:expect 1
          #:got (assoc-ref (prompt-event prompt) "offset")
          #:name "ten steps down scroll the palette past its first window")
        (assert-equal #:expect 9
          #:got (prompt-selected-index prompt)
          #:name "and the selection sits on the window's last row")
        (prompt-set-input! prompt "open-url")
        (let ((open-url (prompt-selected-row prompt)))
          (assert-true (and open-url
                         (string-contains (prompt-row-detail open-url)
                                          "type its URL after the name")
                         #t)
            #:name "an argument command is listed and says what to type after it"))
        (prompt-set-input! prompt "find-in-page")
        (assert-true (and (memq 'find-in-page
                                (map (lambda (row)
                                       (string->symbol (prompt-row-title row)))
                                     (prompt-rows prompt)))
                       #t)
          #:name "and the page search the core just gained is offered too")
        (prompt-set-input! prompt "open")
        (assert-equal #:expect "open"
          #:got (prompt-row-title (prompt-selected-row prompt))
          #:name "an exact command name is selected ahead of its longer prefix")
        (prompt-set-input! prompt "switch-buffer")
        (assert-equal #:expect "switch-buffer"
          #:got (prompt-row-title (prompt-selected-row prompt))
          #:name "typing a name outside the first ten rows reaches its command")
        (prompt-set-input! prompt "open-url")
        (session-prompt-input! session "key" "RET")
        (assert-true (and (session-prompt-buffer session)
                       (string-contains (car (session-echo session))
                                        "after its name")
                       #t)
          #:name "choosing it by name alone refuses and keeps the palette open")
        (assert-true (and (string-contains (car (session-echo session)) "URL")
                       #t)
          #:name "and the refusal names the argument the command needs")
        (prompt-set-input! prompt "switch-buffer")
        (session-prompt-input! session "key" "RET")
        (assert-equal #:expect "Switch buffer"
          #:got (prompt-title (session-prompt-buffer session))
          #:name "choosing a no-argument command opens the command's own prompt")
        (for-each
         (lambda (name title)
           (let ((palette (call-interactively session
                                              'execute-extended-command)))
             (prompt-set-input! palette name)
             (session-prompt-input! session "key" "RET")
             (assert-equal #:expect title
               #:got (prompt-title (session-prompt-buffer session))
               #:name (string-append "M-x reaches " name " through its prompt"))))
         '("open" "switch-buffer" "history-search" "bookmark-jump")
         '("Open URL or search" "Switch buffer" "History" "Bookmark"))))

    (test "M-3 M-x reads an argument-taking command's answers from its own line"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (prompt (call-interactively session 'execute-extended-command)))
        (session-prompt-input! session "text" "tab-new")
        (session-prompt-input! session "text" " https://example.org/")
        (assert-length #:expect 1
          #:got (prompt-rows prompt)
          #:name "a name and its argument are one row, not a filter that matches nothing")
        (assert-equal #:expect "tab-new https://example.org/"
          #:got (prompt-row-title (prompt-selected-row prompt))
          #:name "and the row is the line that will run, arguments and all")
        (session-prompt-input! session "key" "RET")
        (assert-false (session-prompt-buffer session)
          #:name "RET runs the command and closes the palette")
        (assert-equal #:expect 1
          #:got (length (conversation-events conversation "view.show"))
          #:name "the new tab's pane is placed, so tab-new ran with the argument typed")
        (assert-equal #:expect "https://example.org/"
          #:got (last-request-url conversation "view.command")
          #:name "and the URL the engine was told to load is the argument typed")
        (assert-equal #:expect 2
          #:got (workspace-tab-count (session-workspace session))
          #:name "the workspace holds the tab the command made")))

    (test "M-3 M-x refuses an argument of the wrong count or the wrong kind"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (prompt (call-interactively session 'execute-extended-command)))
        (session-prompt-input! session "text" "tab-move 1 2")
        (session-prompt-input! session "key" "RET")
        (assert-true (and (string-contains (car (session-echo session))
                                           "asks for its Number after its name")
                       #t)
          #:name "two words for one argument is refused by name, with a line that works")
        (prompt-set-input! prompt "switch-engine frobnicate")
        (session-prompt-input! session "key" "RET")
        (assert-true (and (string-contains (last (session-echo session))
                                           "is not one")
                       #t)
          #:name "an answer of the wrong kind is refused before the command runs")
        (assert-true (prompt-open? prompt)
          #:name "and the palette stays open so the line can be corrected")
        (assert-length #:expect 0
          #:got (conversation-requests conversation)
          #:name "neither refusal sent the host anything")))

    (test "M-3 call-interactively runs a command with arguments a caller read"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (assert-equal #:expect "https://example.org/"
          #:got (buffer-url (call-interactively session 'open-url
                                                #:arguments
                                                (list "https://example.org/")))
          #:name "the arguments a caller already read are the command's arguments")
        (assert-equal #:expect "https://example.org/"
          #:got (last-request-url conversation "view.command")
          #:name "and the host was asked to load the same URL")))

    (test "M-3 a refusing row keeps the prompt open and reports in the echo"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (prompt (make-prompt #:title "Refusing")))
        (prompt-add-source!
         prompt 'rows
         (lambda (query deliver)
           (list (make-prompt-row
                  #:id "refusing"
                  #:title "Refuse"
                  #:action
                  (lambda (row)
                    (throw 'command-error 'row "the row refused ~a" (list 7) '()))))))
        (prompt-refresh! prompt)
        (session-show-prompt! session prompt)
        (session-prompt-input! session "key" "RET")
        (assert-true (prompt-open? prompt)
          #:name "a refused action leaves the prompt open for a retry")
        (assert-equal #:expect (list "the row refused 7")
          #:got (session-echo session)
          #:name "and the refusal is reported where a command refusal goes")))

    (test "M-3 prompt.input moves the selection and ESC closes without running"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (show-start-page session)
        (session-dispatch session 'open-url (list "https://one.example/"))
        (let ((prompt (call-interactively session 'history-search)))
          (assert-equal #:expect 0
            #:got (prompt-selected-index prompt)
            #:name "the history prompt starts on its first row")
          (session-prompt-input! session "key" "DOWN")
          (assert-equal #:expect 1
            #:got (prompt-selected-index prompt)
            #:name "DOWN selects the next row")
          (session-prompt-input! session "key" "UP")
          (assert-equal #:expect 0
            #:got (prompt-selected-index prompt)
            #:name "UP selects the previous row")
          (let ((before (length (conversation-requests conversation))))
            (session-prompt-input! session "key" "ESC")
            (assert-false (session-prompt-buffer session)
              #:name "ESC closes the prompt")
            (assert-equal #:expect before
              #:got (length (conversation-requests conversation))
              #:name "and sends no navigation")))))

    (test "M-3 prompt.input accepts Emacs, CUA and Vi navigation keys and C-g aborts"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (prompt (make-prompt #:title "Keys" #:limit 2)))
        (prompt-add-source!
         prompt 'rows
         (lambda (query deliver)
           (list (make-prompt-row #:id "a" #:title "Alpha")
                 (make-prompt-row #:id "b" #:title "Beta")
                 (make-prompt-row #:id "c" #:title "Gamma")
                 (make-prompt-row #:id "d" #:title "Delta")
                 (make-prompt-row #:id "e" #:title "Epsilon"))))
        (prompt-refresh! prompt)
        (session-show-prompt! session prompt)
        (define (selected) (prompt-row-id (prompt-selected-row prompt)))
        (session-prompt-input! session "key" "C-n")
        (assert-equal #:expect "b"
          #:got (selected)
          #:name "C-n selects the next match")
        (session-prompt-input! session "key" "C-p")
        (assert-equal #:expect "a"
          #:got (selected)
          #:name "C-p selects the previous match")
        (session-prompt-input! session "key" "TAB")
        (assert-equal #:expect "b"
          #:got (selected)
          #:name "TAB selects the next match, as in CUA and Vertico")
        (session-prompt-input! session "key" "S-TAB")
        (assert-equal #:expect "a"
          #:got (selected)
          #:name "S-TAB selects the previous match")
        (session-prompt-input! session "key" "M-n")
        (assert-equal #:expect "b"
          #:got (selected)
          #:name "M-n is an Emacs alias for next")
        (session-prompt-input! session "key" "M-p")
        (assert-equal #:expect "a"
          #:got (selected)
          #:name "M-p is an Emacs alias for previous")
        (session-prompt-input! session "key" "PGDN")
        (assert-equal #:expect "c"
          #:got (selected)
          #:name "PGDN moves one page down")
        (session-prompt-input! session "key" "PGUP")
        (assert-equal #:expect "a"
          #:got (selected)
          #:name "PGUP moves one page up")
        (session-prompt-input! session "key" "C-v")
        (assert-equal #:expect "c"
          #:got (selected)
          #:name "C-v moves one page down")
        (session-prompt-input! session "key" "M-v")
        (assert-equal #:expect "a"
          #:got (selected)
          #:name "M-v moves one page up")
        (session-prompt-input! session "key" "END")
        (assert-equal #:expect "e"
          #:got (selected)
          #:name "END selects the last row")
        (session-prompt-input! session "key" "HOME")
        (assert-equal #:expect "a"
          #:got (selected)
          #:name "HOME selects the first row")
        (let ((before (length (conversation-requests conversation))))
          (session-prompt-input! session "key" "C-g")
          (assert-false (session-prompt-buffer session)
            #:name "C-g aborts the prompt")
          (assert-equal #:expect before
            #:got (length (conversation-requests conversation))
            #:name "and runs no command"))))

    (test "M-3 switch-buffer lists every tab's buffer and activates its tab"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session))
             (first-tab (car (workspace-tabs workspace))))
        (session-dispatch session 'open-url (list "https://one.example/"))
        (session-dispatch session 'tab-new (list "https://two.example/"))
        (assert-equal #:expect 2
          #:got (length (session-buffers session))
          #:name "the two tabs contribute two buffers")
        (let ((prompt (call-interactively session 'switch-buffer)))
          (assert-equal #:expect "Switch buffer"
            #:got (prompt-title prompt)
            #:name "the prompt names the command")
          (prompt-set-input! prompt "one.example")
          (assert-equal #:expect "https://one.example/"
            #:got (prompt-row-detail (prompt-selected-row prompt))
            #:name "the query narrows the rows to the first tab's buffer")
          (session-submit-prompt! session)
          (assert-equal #:expect "https://one.example/"
            #:got (buffer-url (session-buffer session))
            #:name "Return focuses the buffer whose row was chosen")
          (assert-equal #:expect (tab-id first-tab)
            #:got (tab-id (workspace-active-tab workspace))
            #:name "and activates the tab that buffer belongs to"))))

    (test "tab-activate and buffer-activate reach a tab or buffer by id"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://one.example/"))
        (session-dispatch session 'tab-new (list "https://two.example/"))
        (let* ((tabs (workspace-tabs workspace))
               (first-tab (first tabs))
               (second-tab (second tabs))
               (first-id (tab-id first-tab))
               (second-id (tab-id second-tab))
               (first-buffer (tab-buffer first-tab))
               (second-buffer (tab-buffer second-tab)))
          (assert-equal #:expect second-id
            #:got (tab-id (workspace-active-tab workspace))
            #:name "the new tab is active to start")
          (tab-activate session first-id)
          (assert-equal #:expect first-id
            #:got (tab-id (workspace-active-tab workspace))
            #:name "tab-activate makes the tab named by its number active")
          (tab-activate session (number->string second-id))
          (assert-equal #:expect second-id
            #:got (tab-id (workspace-active-tab workspace))
            #:name "and the same tab is named by its decimal text")
          (buffer-activate session (buffer-id first-buffer))
          (assert-equal #:expect (buffer-id first-buffer)
            #:got (buffer-id (session-buffer session))
            #:name "buffer-activate focuses the buffer named by its string id")
          (assert-equal #:expect first-id
            #:got (tab-id (workspace-active-tab workspace))
            #:name "and activates the tab that shows it")
          (buffer-activate session (string->number
                                    (substring (buffer-id second-buffer) 1)))
          (assert-equal #:expect (buffer-id second-buffer)
            #:got (buffer-id (session-buffer session))
            #:name "a buffer's id may also be given as its number")
          (assert-matches #:pattern (make-regexp "no tab with id")
            #:got (refusal-message (lambda () (tab-activate session 9999)))
            #:name "an unknown tab id is refused by name")
          (assert-matches #:pattern (make-regexp "no buffer with id")
            #:got (refusal-message
                   (lambda () (buffer-activate session "b9999")))
            #:name "an unknown buffer id is refused by name"))))

    (test "M-3 history-search lists the visit tree and navigates to a chosen visit"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-dispatch session 'open-url (list "https://one.example/"))
        (session-dispatch session 'tab-new (list "https://two.example/"))
        (let ((prompt (call-interactively session 'history-search)))
          (assert-equal #:expect "History"
            #:got (prompt-title prompt)
            #:name "the prompt names the history")
          (prompt-set-input! prompt "one.example")
          (assert-equal #:expect "https://one.example/"
            #:got (prompt-row-detail (prompt-selected-row prompt))
            #:name "a visit is found by its URL")
          (session-submit-prompt! session)
          (assert-equal #:expect "https://one.example/"
            #:got (last-request-url conversation "view.command")
            #:name "Return navigates the focused buffer to that visit"))))

    (test "M-3 history-search opens the start page as its document, not as a scheme URL"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (show-start-page session)
        (session-dispatch session 'open-url (list "https://one.example/"))
        (let ((prompt (call-interactively session 'history-search)))
          (prompt-set-input! prompt "anansi:start")
          (assert-equal #:expect "anansi:start"
            #:got (prompt-row-detail (prompt-selected-row prompt))
            #:name "the start visit is a row")
          (session-submit-prompt! session)
          (assert-equal #:expect 'start
            #:got (buffer-page (session-buffer session))
            #:name "choosing it shows the start document again")
          (assert-false (equal? "anansi:start"
                                (last-request-url conversation "view.command"))
            #:name "and the engine is never asked to load the readable name"))))

    (test "history-list shows every visit, newest first, in the *History* buffer"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-dispatch session 'open-url (list "https://one.example/"))
        (session-dispatch session 'open-url (list "https://two.example/"))
        (let ((buffer (session-dispatch session 'history-list '())))
          (assert-equal #:expect "*History*"
            #:got (buffer-title buffer)
            #:name "the command shows a buffer named *History*")
          (assert-equal #:expect "anansi:history"
            #:got (buffer-url buffer)
            #:name "addressed by a name of its own, so reload can rebuild it")
          (assert-true (eq? buffer (session-buffer session))
            #:name "in the focused window, keeping the page in its tab")
          (let ((rows (history-list-rows (session-history session))))
            (assert-true (>= (length rows) 2)
              #:name "one row per visit the session made")
            (assert-equal #:expect "https://two.example/"
              #:got (car rows)
              #:name "the newest visit is the first row")
            (assert-equal #:expect "https://one.example/"
              #:got (cadr rows)
              #:name "and the older visit follows it")))))

    (test "M-3 bookmark-jump lists bookmarks and opens the chosen one"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-add-bookmark! session "https://book.example/"
                               #:title "A bookmark")
        (let ((prompt (call-interactively session 'bookmark-jump)))
          (assert-equal #:expect "Bookmark"
            #:got (prompt-title prompt)
            #:name "the prompt names the bookmark list")
          (assert-equal #:expect "A bookmark"
            #:got (prompt-row-title (prompt-selected-row prompt))
            #:name "the row carries the title the bookmark was given")
          (session-submit-prompt! session)
          (assert-equal #:expect "https://book.example/"
            #:got (last-request-url conversation "view.command")
            #:name "Return opens the bookmark's URL"))))

    (test "unloading nineteen of twenty tabs releases their views and keeps every page"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://tab-1.example/"))
        (do ((index 2 (+ index 1)))
          ((> index 20))
          (session-dispatch session 'tab-new
                            (list (format #f "https://tab-~a.example/" index))))
        (assert-equal #:expect 20
          #:got (workspace-tab-count workspace)
          #:name "the scenario has twenty tabs")
        (do ((index 0 (+ index 1)))
          ((= index 19))
          (session-dispatch session 'tab-unload '()))
        (let ((tabs (workspace-tabs workspace)))
          (assert-equal #:expect 19
            #:got (length (filter (lambda (tab) (eq? (tab-lifecycle tab) 'unloaded))
                                  tabs))
            #:name "nineteen tabs are unloaded")
          (assert-equal #:expect 1
            #:got (length (filter (lambda (tab) (eq? (tab-lifecycle tab) 'live)) tabs))
            #:name "one tab still has its view")
          (assert-equal #:expect (tab-id (car tabs))
            #:got (tab-id (workspace-active-tab workspace))
            #:name "the first tab is the one left on screen")
          (assert-equal #:expect 19
            #:got (length (suspends conversation))
            #:name "one view surface was released for each unloaded tab")
          (assert-length #:expect 0
            #:got (filter (lambda (request)
                            (equal? "view.destroy" (car request)))
                          (conversation-requests conversation))
            #:name "and no tab lost the handle it will resume under")
          (assert-equal #:expect (map (lambda (index)
                                        (format #f "https://tab-~a.example/" index))
                                      (iota 20 1))
            #:got (map (lambda (tab) (buffer-url (tab-buffer tab))) tabs)
            #:name "every buffer still names the page it was on"))))

    ;; ====== M-4: finding in the page ======

    (test "M-4 find-in-page opens a prompt that carries the buffer's last query"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-dispatch session 'open-url (list "https://example.org/"))
        (let* ((first (session-dispatch session 'find-in-page '()))
               (buffer (session-buffer session)))
          (assert-true (prompt? first)
            #:name "the command answers the prompt it opened")
          (assert-equal #:expect "Find in page"
            #:got (prompt-title first)
            #:name "the prompt says what it is for")
          (assert-equal #:expect ""
            #:got (prompt-input first)
            #:name "a buffer that has never searched starts on no query")
          (assert-eq #:expect first
            #:got (session-find-prompt session)
            #:name "the session records it as its find prompt")
          (assert-length #:expect 0
            #:got (find-requests conversation)
            #:name "opening the prompt with no query sends no search")
          (session-prompt-input! session "text" "anansi")
          (assert-equal #:expect "anansi"
            #:got (prompt-input first)
            #:name "typing into the find prompt is the query, not a filter")
          (session-prompt-input! session "key" "RET")
          (assert-false (session-prompt-buffer session)
            #:name "RET accepts the search and closes the prompt")
          (assert-false (session-find-prompt session)
            #:name "and the session no longer calls it its find prompt")
          (assert-true (find-open? (buffer-find-state buffer))
            #:name "while the buffer keeps the search open")
          (let ((again (session-dispatch session 'find-in-page '())))
            (assert-equal #:expect "anansi"
              #:got (prompt-input again)
              #:name "running the command again starts from the stored query")
            (assert-equal #:expect "anansi"
              #:got (assoc-ref (last-find-arguments conversation) "query")
              #:name "and sends it first, the way a repeated search key does")
            (assert-equal #:expect #t
              #:got (assoc-ref (last-find-arguments conversation) "forward")
              #:name "as a forward search")))))

    (test "M-4 C-r opens reverse search, and C-s/C-r move inside the prompt"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-dispatch session 'open-url (list "https://example.org/"))
        (let ((prompt (session-dispatch session 'find-in-page '())))
          (session-prompt-input! session "text" "anansi")
          (assert-equal #:expect #t
            #:got (assoc-ref (last-find-arguments conversation) "forward")
            #:name "typing in the forward prompt searches forward")
          (session-prompt-input! session "key" "C-r")
          (assert-equal #:expect #f
            #:got (assoc-ref (last-find-arguments conversation) "forward")
            #:name "C-r in the prompt moves to the previous match")
          (assert-true (prompt-open? prompt)
            #:name "while leaving the prompt open")
          (session-prompt-input! session "key" "C-s")
          (assert-equal #:expect #t
            #:got (assoc-ref (last-find-arguments conversation) "forward")
            #:name "C-s turns the same search forward again")
          (assert-true (prompt-open? prompt)
            #:name "and the prompt is still open")
          (session-prompt-input! session "key" "RET")
          (assert-false (session-prompt-buffer session)
            #:name "RET closes the prompt"))
        (let ((reverse (session-dispatch session 'find-in-page-backward '())))
          (assert-equal #:expect "Find in page (reverse)"
            #:got (prompt-title reverse)
            #:name "find-in-page-backward opens a reverse find prompt")
          (assert-equal #:expect "anansi"
            #:got (assoc-ref (last-find-arguments conversation) "query")
            #:name "running it again sends the stored query")
          (assert-equal #:expect #f
            #:got (assoc-ref (last-find-arguments conversation) "forward")
            #:name "as a backward search")
          (session-prompt-input! session "text" "x")
          (assert-equal #:expect "anansix"
            #:got (prompt-input reverse)
            #:name "typing extends the stored query")
          (assert-equal #:expect #f
            #:got (assoc-ref (last-find-arguments conversation) "forward")
            #:name "and each new character keeps searching backward")
          (session-prompt-input! session "key" "C-s")
          (assert-equal #:expect "anansix"
            #:got (assoc-ref (last-find-arguments conversation) "query")
            #:name "C-s keeps the query while turning forward")
          (assert-equal #:expect #t
            #:got (assoc-ref (last-find-arguments conversation) "forward")
            #:name "and searches for the next match")
          (session-prompt-input! session "key" "C-g")
          (assert-false (session-prompt-buffer session)
            #:name "C-g closes the reverse prompt")
          (assert-equal #:expect ""
            #:got (assoc-ref (last-find-arguments conversation) "query")
            #:name "and cancels the search like ESC"))
        (let ((forward (session-dispatch session 'find-in-page '())))
          (assert-equal #:expect "Find in page"
            #:got (prompt-title forward)
            #:name "the next forward find starts with the forward title again")
          (session-prompt-input! session "text" "z")
          (assert-equal #:expect #t
            #:got (assoc-ref (last-find-arguments conversation) "forward")
            #:name "and the direction resets to forward after the cancel"))))

    (test "M-4 typing in the find prompt sends the search the protocol spells"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-dispatch session 'open-url (list "https://example.org/"))
        (session-dispatch session 'find-in-page '())
        (session-prompt-input! session "text" "anansi")
        (let ((requests (find-requests conversation))
              (arguments (last-find-arguments conversation)))
          (assert-length #:expect 1
            #:got requests
            #:name "one typed query is one view.command find")
          (assert-equal #:expect "v1"
            #:got (car (car requests))
            #:name "and it is addressed to the pane's own view")
          (assert-equal #:expect "anansi"
            #:got (assoc-ref arguments "query")
            #:name "the query is the text as it was typed")
          (assert-equal #:expect #t
            #:got (assoc-ref arguments "forward")
            #:name "typing searches forward")
          (assert-equal #:expect #f
            #:got (assoc-ref arguments "matchCase")
            #:name "and case-insensitively, which is the default")
          (assert-equal #:expect #f
            #:got (assoc-ref arguments "regex")
            #:name "as literal text, which is the other default"))
        ;; A second view of the same buffer: every pane is told, as a search is a
        ;; property of the page.
        (forget-requests! conversation)
        (press session (key-scheme 'emacs) "C-x 2")
        (session-prompt-input! session "text" "x")
        (assert-equal #:expect '("v1" "v2")
          #:got (map car (find-requests conversation))
          #:name "a buffer in two panes is searched in both")))

    (test "M-4 a view.find-changed report stores the count and says it once"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-dispatch session 'open-url (list "https://example.org/"))
        (session-dispatch session 'find-in-page '())
        (session-prompt-input! session "text" "anansi")
        (session-prompt-input! session "key" "RET")
        (let* ((buffer (session-buffer session))
               (view (window-view (session-window session)))
               (applied (note-find-report! session view "anansi" 17 3 #t)))
          (assert-eq #:expect buffer
            #:got applied
            #:name "the report is applied to the buffer the view shows")
          (assert-equal #:expect 17
            #:got (find-matches (buffer-find-state buffer))
            #:name "the engine's count is the buffer's")
          (assert-equal #:expect 3
            #:got (find-active (buffer-find-state buffer))
            #:name "and so is the match it moved to")
          (assert-equal #:expect (list "3 of 17 matches for \"anansi\"")
            #:got (session-echo session)
            #:name "the final report leaves its sentence in the echo area")
          (clear-session-echo! session)
          (note-find-report! session view "anansi" 20 4 #f)
          (assert-equal #:expect 20
            #:got (find-matches (buffer-find-state buffer))
            #:name "a partial report is still the count so far")
          (assert-equal #:expect '()
            #:got (session-echo session)
            #:name "but it says nothing until the engine has finished counting")
          (assert-false (note-find-report! session view "navi" 4 1 #t)
            #:name "a report for another query is dropped")
          (assert-equal #:expect 20
            #:got (find-matches (buffer-find-state buffer))
            #:name "and the buffer keeps the count it had")
          (assert-equal #:expect '()
            #:got (session-echo session)
            #:name "with nothing said about a search nobody is looking at")
          (assert-false (note-find-report! session view "anansi" "17" 3 #t)
            #:name "a malformed report is ignored rather than raised")
          (assert-false (note-find-report! session "v99" "anansi" 17 3 #t)
            #:name "and so is a report for a view no window shows")
          (assert-equal #:expect 20
            #:got (find-matches (buffer-find-state buffer))
            #:name "neither of them changed the buffer"))))

    (test "M-4 find-next and find-previous move the same query, and refuse alone"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-dispatch session 'open-url (list "https://example.org/"))
        (assert-matches #:pattern (make-regexp "no page search to move to")
          #:got (caught-command (lambda () (session-dispatch session 'find-next '())))
          #:name "find-next refuses by name when the buffer has no search")
        (assert-matches #:pattern (make-regexp "no page search to move to")
          #:got (caught-command (lambda ()
                                  (session-dispatch session 'find-previous '())))
          #:name "and so does find-previous")
        (session-dispatch session 'find-in-page '())
        (session-prompt-input! session "text" "anansi")
        (session-prompt-input! session "key" "RET")
        (forget-requests! conversation)
        (session-dispatch session 'find-next '())
        (assert-equal #:expect "anansi"
          #:got (assoc-ref (last-find-arguments conversation) "query")
          #:name "find-next sends the query the buffer stored")
        (assert-equal #:expect #t
          #:got (assoc-ref (last-find-arguments conversation) "forward")
          #:name "forward")
        (session-dispatch session 'find-previous '())
        (assert-equal #:expect "anansi"
          #:got (assoc-ref (last-find-arguments conversation) "query")
          #:name "find-previous sends the same query")
        (assert-equal #:expect #f
          #:got (assoc-ref (last-find-arguments conversation) "forward")
          #:name "the other way round, which is how the engine walks back")
        (assert-length #:expect 2
          #:got (find-requests conversation)
          #:name "two moves, two searches: a move never starts a third")))

    (test "M-4 the two option toggles flip the buffer's option and re-send the query"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-dispatch session 'open-url (list "https://example.org/"))
        (session-dispatch session 'find-in-page '())
        (session-prompt-input! session "text" "anansi")
        (session-prompt-input! session "key" "RET")
        (forget-requests! conversation)
        (session-dispatch session 'find-toggle-case '())
        (let ((state (buffer-find-state (session-buffer session))))
          (assert-true (find-match-case? state)
            #:name "the case option is flipped on")
          (assert-equal #:expect "anansi"
            #:got (find-query state)
            #:name "the query is kept")
          (assert-equal #:expect 0
            #:got (find-matches state)
            #:name "and the count is the new search's, which is no count yet"))
        (assert-equal #:expect '()
          #:got (session-echo session)
          #:name
          (string-append "the echo area stays silent, because the count the "
                         "engine reports next is the sentence a person reads"))
        (assert-equal #:expect #t
          #:got (assoc-ref (last-find-arguments conversation) "matchCase")
          #:name "the search the toggle sent carries the new option")
        (session-dispatch session 'find-toggle-regex '())
        (assert-true (find-regex? (buffer-find-state (session-buffer session)))
          #:name "the regex option is flipped on too")
        (assert-equal #:expect '()
          #:got (session-echo session)
          #:name "and nothing is claimed before the engine has counted")
        (let ((arguments (last-find-arguments conversation)))
          (assert-equal #:expect #t
            #:got (assoc-ref arguments "regex")
            #:name "the search carries the regex option")
          (assert-equal #:expect #t
            #:got (assoc-ref arguments "matchCase")
            #:name "and keeps the case option the first toggle set"))))

    (test "M-4 a toggle with no search running says what the options now are"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-dispatch session 'open-url (list "https://example.org/"))
        (forget-requests! conversation)
        (session-dispatch session 'find-toggle-case '())
        (assert-equal #:expect (list "find: case-sensitive, literal text")
          #:got (session-echo session)
          #:name "there is no count to state, so the echo names the options")
        (assert-equal #:expect '()
          #:got (find-requests conversation)
          #:name "and nothing is sent, because there is no query to send")
        (session-dispatch session 'find-toggle-regex '())
        (assert-equal #:expect "find: case-sensitive, regular expressions"
          #:got (car (reverse (session-echo session)))
          #:name "the same order, with the expression option on")))

    (test "M-4 ESC on the find prompt stops the search and closes it"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (buffer (session-buffer session)))
        (session-dispatch session 'open-url (list "https://example.org/"))
        (session-dispatch session 'find-in-page '())
        (session-prompt-input! session "text" "anansi")
        (session-prompt-input! session "key" "ESC")
        (assert-equal #:expect ""
          #:got (assoc-ref (last-find-arguments conversation) "query")
          #:name "cancelling sends the empty query, which is the protocol's stop")
        (assert-false (find-open? (buffer-find-state (session-buffer session)))
          #:name "and the buffer keeps no open search")
        (assert-false (session-prompt-buffer session)
          #:name "the prompt is closed")
        (assert-false (session-find-prompt session)
          #:name "and the session forgets it was a find prompt")
        (assert-matches #:pattern (make-regexp "no page search to move to")
          #:got (caught-command (lambda () (session-dispatch session 'find-next '())))
          #:name "so a next after a cancel refuses by name")
        ;; Backspace down to nothing is the same stop, and the query is stored as
        ;; empty the moment it becomes empty rather than when ESC follows it.
        (session-dispatch session 'find-in-page '())
        (session-prompt-input! session "text" "ab")
        (session-prompt-input! session "key" "BS")
        (session-prompt-input! session "key" "BS")
        (assert-equal #:expect ""
          #:got (assoc-ref (last-find-arguments conversation) "query")
          #:name "BS down to an empty input sends the stop")
        (assert-false (find-open? (buffer-find-state (session-buffer session)))
          #:name "and leaves no open search to move through")
        (assert-eq #:expect buffer
          #:got (session-buffer session)
          #:name "the session is still on the page it was searching")))

    (test "M-4 a host that cannot find makes the command refuse by name"
      (let* ((conversation (make-conversation))
             (session (refusing-session
                       conversation
                       (lambda (method parameters)
                         (and (equal? "view.command" method)
                           (equal? "find"
                                   (assoc-ref parameters "command"))))))
             (prompt #f))
        (session-dispatch session 'open-url (list "https://example.org/"))
        (set! prompt (session-dispatch session 'find-in-page '()))
        (session-prompt-input! session "text" "anansi")
        (assert-true (prompt-open? prompt)
          #:name "a refused search leaves the find prompt open for the next key")
        (assert-matches #:pattern (make-regexp "the command find could not search")
          #:got (car (session-echo session))
          #:name "and the refusal names the command the host could not run")
        (assert-matches #:pattern (make-regexp "this host refuses the request")
          #:got (car (session-echo session))
          #:name "in the host's own words")
        (let ((failure (caught-command
                        (lambda () (session-dispatch session 'find-next '())))))
          (assert-matches #:pattern (make-regexp "the command find could not search")
            #:got failure
            #:name "a next the host refuses is a named command error, not a dead core"))
        (assert-true (find-open? (buffer-find-state (session-buffer session)))
          #:name "the buffer keeps the search it typed, so the key can be pressed again")
        (session-prompt-input! session "key" "RET")
        (assert-false (session-prompt-buffer session)
          #:name "and the session still answers its own prompt")
        (session-dispatch session 'reload '())
        (assert-equal #:expect "reload"
          #:got (assoc-ref (cdr (last (conversation-requests conversation)))
                           "command")
          #:name "the session keeps working: the next command reaches the host")))

    ;; ====== Modes (M3-01) ======
    (test "M-3-01 a mode is enabled on the focused buffer and its keys compose"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (registry (session-modes session))
             (calls '())
             (keys (let ((map (make-keymap 'reader)))
                     (define-key map "C-c a" 'read-page)))
             (reader (define-mode registry 'reader
                                  "Read the page as prose."
                                  #:keymap keys
                                  #:priority 10
                                  #:events '(view.load-changed)
                                  #:capabilities '(network)
                                  #:enable (lambda (session buffer mode)
                                             (set! calls
                                                   (cons (list 'enable
                                                               (mode-name mode)
                                                               (buffer-modes buffer))
                                                         calls)))
                                  #:disable (lambda (session buffer mode)
                                              (set! calls
                                                    (cons (list 'disable
                                                                (mode-name mode)
                                                                (buffer-modes buffer))
                                                          calls))))))
        (assert-equal #:expect '()
          #:got (buffer-modes (session-buffer session))
          #:name "a session starts with no mode on its start buffer")
        (assert-equal #:expect '("C-z")
          #:got (keymap-passthrough (session-keymap session))
          #:name "the composed map starts as the emacs scheme's, passthrough included")
        (assert-equal #:expect 0
          #:got (length (conversation-events conversation "keymap.changed"))
          #:name "nothing has been published yet: the cache is the handshake's snapshot")
        (assert-eq #:expect reader
          #:got (enable-mode session 'reader #:grant #t)
          #:name "enable-mode returns the mode it enabled")
        (assert-equal #:expect '(reader)
          #:got (buffer-modes (session-buffer session))
          #:name "the buffer records the mode by name")
        (assert-equal #:expect 'read-page
          #:got (keymap-ref (session-keymap session) "C-c a")
          #:name "the mode's key is in the composed map")
        (assert-equal #:expect '((enable reader ()))
          #:got (reverse calls)
          #:name "the enable callback ran before the buffer claimed the mode")
        (let ((published (last (conversation-events conversation "keymap.changed"))))
          (assert-equal #:expect "read-page"
            #:got (assoc-ref (assoc-ref published "bindings") "C-c a")
            #:name "the host was sent a keymap with the mode's key in it")
          (assert-equal #:expect "normal"
            #:got (assoc-ref published "mode")
            #:name "and the snapshot still says which engine mode it applies in")
          (assert-equal #:expect '(("enabled" . #t)
                                   ("delay-ms" . 600)
                                   ("max-chars" . 72)
                                   ("max-rows" . 12)
                                   ("max-lines" . 14))
            #:got (assoc-ref published "which-key")
            #:name "and carries which-key's default presentation and caps"))
        (disable-mode session 'reader)
        (assert-equal #:expect '()
          #:got (buffer-modes (session-buffer session))
          #:name "disabling removes the name from the buffer")
        (assert-equal #:expect #f
          #:got (keymap-ref (session-keymap session) "C-c a")
          #:name "and the scheme's map is the composed map again")
        (assert-equal #:expect '((enable reader ()) (disable reader (reader)))
          #:got (reverse calls)
          #:name "the disable callback ran while the buffer still claimed the mode")
        (assert-equal #:expect #f
          #:got (assoc-ref (assoc-ref (last (conversation-events conversation
                                                                 "keymap.changed"))
                                      "bindings")
                           "C-c a")
          #:name "the host was sent a map without the key, not left routing it")))

    (test "M-3-01 an unknown, twice-enabled or absent mode is refused by name"
      (let* ((session (quiet-session))
             (registry (session-modes session))
             (keys (let ((map (make-keymap 'reader)))
                     (define-key map "C-c a" 'read-page)))
             (reader (define-mode registry 'reader "Read the page as prose."
                                  #:keymap keys))
             (other (define-mode registry 'other "A mode that is never enabled.")))
        (assert-equal #:expect '(reader other)
          #:got (map mode-name (mode-registry-modes registry))
          #:name "the session lists the two modes the test defined")
        (assert-matches #:pattern (make-regexp "there is no mode named nope")
          #:got (caught-command (lambda () (enable-mode session 'nope #:grant #t)))
          #:name "an unknown name is refused and listed")
        (assert-matches #:pattern (make-regexp "this session has \\(reader other\\)")
          #:got (caught-command (lambda () (enable-mode session 'nope #:grant #t)))
          #:name "the refusal names the modes that do exist")
        (enable-mode session 'reader #:grant #t)
        (assert-matches #:pattern (make-regexp "already enabled")
          #:got (caught-command (lambda () (enable-mode session 'reader #:grant #t)))
          #:name "enabling a mode twice is refused")
        (assert-matches #:pattern (make-regexp "is not enabled")
          #:got (caught-command (lambda () (disable-mode session 'other)))
          #:name "disabling a mode that is not on is refused")
        (assert-matches #:pattern (make-regexp "there is no mode named")
          #:got (caught-command (lambda () (disable-mode session "missing")))
          #:name "a string name is looked up, and an unknown one refused")))

    (test "M7-06 R-3 a mode's capability is asked for, granted and described"
      ;; A mode that declares a capability is not enabled until a person allows
      ;; it: enabling it opens a prompt, Allow records the grant for the session
      ;; and enables the mode, Deny leaves the mode off, and describe-mode prints
      ;; what was granted beside what was declared (ADR-079).
      (let* ((session (conversation-session (make-conversation)))
             (buffer (session-buffer session))
             (registry (session-modes session))
             (reader (define-mode registry 'reader "Read the page as prose."
                                  #:capabilities '(network clipboard)))
             (quiet (define-mode registry 'quiet "A mode that asks for nothing.")))
        (assert-equal #:expect #f
          #:got (enable-mode session 'reader)
          #:name "an ungranted capability answers the prompt, not the mode")
        (assert-equal #:expect '()
          #:got (buffer-modes (session-buffer session))
          #:name "and the mode is not on the buffer while the question is open")
        (let ((prompt (session-prompt-buffer session)))
          (assert-true (prompt? prompt)
            #:name "the capability prompt is the session's open prompt")
          (assert-equal #:expect "The mode reader asks for network and clipboard"
            #:got (prompt-title prompt)
            #:name "the prompt names the mode and the capabilities it declared")
          (assert-equal #:expect '("allow" "deny")
            #:got (map prompt-row-id (prompt-rows prompt))
            #:name "the prompt offers Allow and Deny and nothing else"))
        ;; Allow: the grant is recorded and the mode is enabled now that nothing is
        ;; ungranted.  The prompt's own row runs this, which is the path a person
        ;; takes.
        (session-submit-prompt! session #:row-id "allow")
        (assert-equal #:expect '(reader)
          #:got (buffer-modes (session-buffer session))
          #:name "allowing enables the mode")
        (assert-true (session-mode-granted? session 'reader 'network)
          #:name "and the grant is recorded for the session")
        (assert-equal #:expect '((reader network clipboard))
          #:got (session-mode-grants session)
          #:name "the grant table holds the mode and both capabilities it asked for")
        (disable-mode session 'reader)
        ;; A granted mode is enabled again with no second question.
        (assert-eq #:expect reader
          #:got (enable-mode session 'reader)
          #:name "a granted mode is enabled without asking again")
        (assert-equal #:expect #f
          #:got (session-prompt-buffer session)
          #:name "and no prompt is open")
        ;; The description prints the grant beside the declaration in a buffer of
        ;; its own, not in the echo area.
        (let ((text (describe-mode session)))
          (assert-matches #:pattern (make-regexp "Declares capabilities: network, clipboard")
            #:got text
            #:name "describe-mode prints what the mode declared")
          (assert-matches #:pattern (make-regexp "Granted capabilities: network, clipboard")
            #:got text
            #:name "and what it was granted")
          (let ((report (find (lambda (candidate)
                                (equal? (buffer-url candidate) "anansi:mode"))
                              (session-buffers session))))
            (assert-equal #:expect "*Mode*"
              #:got (and report (buffer-title report))
              #:name "and opens the *Mode* buffer for a person to read")))
        (disable-mode session 'reader #:buffer buffer)
        ;; A mode that declares nothing is enabled with no question at all.
        (assert-eq #:expect quiet
          #:got (enable-mode session 'quiet #:buffer buffer)
          #:name "a mode with no capabilities needs no grant")
        ;; A grant outside the five is refused by name, whatever it asks.
        (assert-matches #:pattern
          (make-regexp "network, filesystem, clipboard, page-write, process")
          #:got (caught-command
                 (lambda () (grant-mode-capabilities! session 'quiet '(teletransport))))
          #:name "granting a capability outside the vocabulary is refused naming the five")))

    (test "M7-06 R-3 denying a capability leaves the mode off and says so"
      (let* ((session (quiet-session))
             (registry (session-modes session))
             (tracker (define-mode registry 'tracker "A mode that wants the network."
                                   #:capabilities '(network)
                                   #:enable (lambda (session buffer mode) #t))))
        (enable-mode session 'tracker)
        (session-submit-prompt! session #:row-id "deny")
        (assert-equal #:expect '()
          #:got (buffer-modes (session-buffer session))
          #:name "denying leaves the mode off the buffer")
        (assert-false (session-mode-granted? session 'tracker 'network)
          #:name "and records no grant")
        (assert-equal #:expect #f
          #:got (session-prompt-buffer session)
          #:name "the prompt closed on the answer")
        (assert-true (and (string-contains (string-join (session-echo session) "\n")
                                           "the mode tracker stays off")
                       #t)
          #:name "and the echo area says the mode stays off and why")
        ;; No grant means the same question the next time.
        (assert-equal #:expect #f
          #:got (enable-mode session 'tracker)
          #:name "a denied mode asks again when it is enabled again")))

    (test "M-3-01 a failing enable leaves its own mode off the buffer"
      (let* ((session (quiet-session))
             (registry (session-modes session))
             (keys (let ((map (make-keymap 'broken)))
                     (define-key map "C-c b" 'break-page)))
             (attempts (vector 0))
             (broken (define-mode registry 'broken "Break on purpose."
                                  #:keymap keys
                                  #:enable (lambda (session buffer mode)
                                             (vector-set! attempts 0
                                                          (+ 1 (vector-ref attempts 0)))
                                             (error "the mode's enable failed")))))
        (assert-eq #:expect broken
          #:got (mode-registry-ref registry 'broken)
          #:name "the failing mode is registered under its name")
        (assert-true (catch #t
                            (lambda () (enable-mode session 'broken #:grant #t) #f)
                            (lambda (key . arguments) #t))
          #:name "the callback's failure reaches the caller")
        (assert-equal #:expect '()
          #:got (buffer-modes (session-buffer session))
          #:name "the buffer did not record a mode whose enable failed")
        (assert-equal #:expect #f
          #:got (keymap-ref (session-keymap session) "C-c b")
          #:name "and the failed mode's key is not routed")
        (assert-true (catch #t
                            (lambda () (enable-mode session 'broken #:grant #t) #f)
                            (lambda (key . arguments) #t))
          #:name "a retry reaches the callback again, not a leftover marker")
        (assert-equal #:expect 2
          #:got (vector-ref attempts 0)
          #:name "the callback ran twice, so the failure cleaned up after itself")
        (assert-equal #:expect '()
          #:got (buffer-modes (session-buffer session))
          #:name "and the second failure left the buffer as bare as the first")))

    (test "M-3-01 a callback that enables a companion keeps it on the buffer"
      (let* ((session (quiet-session))
             (registry (session-modes session))
             (reader (define-mode registry 'reader
                                  "Read the page as prose."
                                  #:enable (lambda (session buffer mode)
                                             (enable-mode session 'companion
                                                          #:buffer buffer))))
             (companion (define-mode registry 'companion
                                     "Travel with the reader.")))
        (assert-eq #:expect companion
          #:got (mode-registry-ref registry 'companion)
          #:name "the companion mode is registered before either is enabled")
        (enable-mode session 'reader #:grant #t)
        (assert-equal #:expect '(companion reader)
          #:got (buffer-modes (session-buffer session))
          #:name "the callback's mode stays, and the mode that ran it is added after")
        (assert-matches #:pattern (make-regexp "already enabled")
          #:got (caught-command (lambda () (enable-mode session 'companion #:grant #t)))
          #:name "the callback's mode was recorded once, not twice")))

    (test "M-3-01 a disable callback can turn off a companion mode"
      (let ((session (quiet-session)))
        (define registry (session-modes session))
        (define reader (define-mode registry 'reader "Read the page as prose."))
        (define companion
          (define-mode registry 'companion
                       "Goes away with the reader."
                       #:disable (lambda (session buffer mode)
                                   (disable-mode session 'reader
                                                 #:buffer buffer))))
        (assert-eq #:expect companion
          #:got (mode-registry-ref registry 'companion)
          #:name "the companion is the mode the callback belongs to")
        (enable-mode session 'reader #:grant #t)
        (enable-mode session 'companion #:grant #t)
        (disable-mode session 'companion)
        (assert-equal #:expect '()
          #:got (buffer-modes (session-buffer session))
          #:name "the callback removed the reader, and the companion went too")))

    (test "M-3-01 a failing disable callback leaves the mode enabled"
      (let* ((session (quiet-session))
             (registry (session-modes session))
             (keys (let ((map (make-keymap 'sticky)))
                     (define-key map "C-c s" 'stick-page)))
             (attempts (vector 0))
             (sticky (define-mode registry 'sticky
                                  "Refuse to go away."
                                  #:keymap keys
                                  #:disable (lambda (session buffer mode)
                                              (vector-set! attempts 0
                                                           (+ 1 (vector-ref attempts 0)))
                                              (error "the mode's disable failed")))))
        (enable-mode session 'sticky #:grant #t)
        (assert-true (catch #t
                            (lambda () (disable-mode session 'sticky) #f)
                            (lambda (key . arguments) #t))
          #:name "the callback's failure reaches the caller")
        (assert-equal #:expect '(sticky)
          #:got (buffer-modes (session-buffer session))
          #:name "the buffer still records the mode it could not disable")
        (assert-equal #:expect 'stick-page
          #:got (keymap-ref (session-keymap session) "C-c s")
          #:name "and the mode's key is still routed")
        (assert-true (catch #t
                            (lambda () (disable-mode session 'sticky) #f)
                            (lambda (key . arguments) #t))
          #:name "a retry reaches the callback again, not a leftover marker")
        (assert-equal #:expect 2
          #:got (vector-ref attempts 0)
          #:name "the disable callback ran twice across the two attempts")
        (assert-equal #:expect '(sticky)
          #:got (buffer-modes (session-buffer session))
          #:name "and the mode is still enabled after the retry failed")))

    (test "M-3-01 a callback that enables its own mode is refused, not recursive"
      (let ((session (quiet-session)))
        (define registry (session-modes session))
        (define self
          (define-mode registry 'self
                       "Enable itself, which would recurse."
                       #:enable (lambda (session buffer mode)
                                  (enable-mode session 'self #:buffer buffer #:grant #t))))
        (assert-eq #:expect self
          #:got (mode-registry-ref registry 'self)
          #:name "the self-enabling mode is registered")
        (assert-matches #:pattern (make-regexp "already being enabled")
          #:got (caught-command (lambda () (enable-mode session 'self #:grant #t)))
          #:name "the callback's second enable is refused by name")
        (assert-equal #:expect '()
          #:got (buffer-modes (session-buffer session))
          #:name "and the failed enable left the mode off the buffer")))

    (test "M-3-01 a callback that disables its own mode is refused, not recursive"
      (let ((session (quiet-session)))
        (define registry (session-modes session))
        (define sticky
          (define-mode registry 'sticky
                       "Disable itself, which would recurse."
                       #:disable (lambda (session buffer mode)
                                   (disable-mode session 'sticky #:buffer buffer))))
        (enable-mode session 'sticky #:grant #t)
        (assert-matches #:pattern (make-regexp "already being disabled")
          #:got (caught-command (lambda () (disable-mode session 'sticky)))
          #:name "the callback's second disable is refused by name")
        (assert-equal #:expect '(sticky)
          #:got (buffer-modes (session-buffer session))
          #:name "and the mode stays enabled when its callback recursed")))

    (test "M-3-01 the in-progress guard names a buffer as well as a mode"
      (let* ((session (quiet-session))
             (registry (session-modes session))
             (other (make-buffer #:id "b2" #:url "https://other.example/"))
             (reader (define-mode registry 'reader
                                  "Enable itself on the other buffer once."
                                  #:enable (lambda (session buffer mode)
                                             (unless (eq? buffer other)
                                               (enable-mode session 'reader
                                                            #:buffer other))))))
        (enable-mode session 'reader #:grant #t)
        (assert-equal #:expect '(reader)
          #:got (buffer-modes (session-buffer session))
          #:name "the focused buffer records the mode that was enabled")
        (assert-equal #:expect '(reader)
          #:got (buffer-modes other)
          #:name "and the other buffer takes the same mode, so the marker is per buffer")))

    (test "M-3-01 enabling on a hidden buffer publishes when it is focused"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (registry (session-modes session))
             (keys (let ((map (make-keymap 'reader)))
                     (define-key map "C-c a" 'read-page)))
             (reader (define-mode registry 'reader "Read the page as prose."
                                  #:keymap keys))
             (hidden #f))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (set! hidden (session-buffer session))
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (forget-sent! conversation)
        (enable-mode session 'reader #:buffer hidden #:grant #t)
        (assert-equal #:expect 0
          #:got (length (conversation-events conversation "keymap.changed"))
          #:name "a mode on a buffer without the keyboard sends no snapshot")
        (session-dispatch session 'tab-previous '())
        (assert-equal #:expect "read-page"
          #:got (assoc-ref (assoc-ref (last (conversation-events conversation
                                                                 "keymap.changed"))
                                      "bindings")
                           "C-c a")
          #:name "focusing the buffer publishes the mode's composed map")
        (assert-eq #:expect hidden
          #:got (session-buffer session)
          #:name "the buffer that was hidden is the one now focused")))

    (test "M-3-01 a focus change publishes the buffer's composed map"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (registry (session-modes session))
             (keys (let ((map (make-keymap 'reader)))
                     (define-key map "C-c a" 'read-page)))
             (reader (define-mode registry 'reader "Read the page as prose."
                                  #:keymap keys)))
        (assert-eq #:expect reader
          #:got (mode-registry-ref registry 'reader)
          #:name "the mode to publish is registered under its name")
        (session-dispatch session 'open-url (list "https://a.example/"))
        (enable-mode session 'reader #:grant #t)
        (forget-sent! conversation)
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (assert-equal #:expect #f
          #:got (assoc-ref (assoc-ref (last (conversation-events conversation
                                                                 "keymap.changed"))
                                      "bindings")
                           "C-c a")
          #:name "the new tab's buffer has no modes, so the scheme's map is published")
        (session-dispatch session 'tab-previous '())
        (assert-equal #:expect "read-page"
          #:got (assoc-ref (assoc-ref (last (conversation-events conversation
                                                                 "keymap.changed"))
                                      "bindings")
                           "C-c a")
          #:name "coming back to the mode's buffer publishes its composed map again")
        (assert-equal #:expect 2
          #:got (length (conversation-events conversation "keymap.changed"))
          #:name "two focus changes with different maps are exactly two publications")))

    (test "M-3-01 describe-mode reports the modes and the conflict"
      (let* ((session (conversation-session (make-conversation)))
             (registry (session-modes session))
             (lower-keys (let ((map (make-keymap 'reader)))
                           (define-key map "C-c a" 'read-page)))
             (higher-keys (let ((map (make-keymap 'dark)))
                            (define-key map "C-c a" 'darken-page)))
             (reader (define-mode registry 'reader
                                  "Read the page as prose."
                                  #:keymap lower-keys
                                  #:priority 10
                                  #:capabilities '(network)))
             (dark (define-mode registry 'dark
                                "Darken the page."
                                #:keymap higher-keys
                                #:priority 20))
             (text #f))
        (assert-equal #:expect '(reader dark)
          #:got (map mode-name (mode-registry-modes registry))
          #:name "the registry lists both modes in definition order")
        (assert-true (and (session-command session 'describe-mode) #t)
          #:name "describe-mode is a command M-x can reach")
        (assert-equal #:expect '()
          #:got (command-interactive-spec (session-command session 'describe-mode))
          #:name "and it asks for nothing")
        (enable-mode session 'reader #:grant #t)
        (enable-mode session 'dark #:grant #t)
        (set! text (session-dispatch session 'describe-mode '()))
        (assert-matches #:pattern (make-regexp "2 modes are enabled")
          #:got text
          #:name "the report counts the enabled modes")
        (assert-matches #:pattern (make-regexp "reader \\(priority 10\\)")
          #:got text
          #:name "each mode is listed with its priority")
        (assert-matches #:pattern (make-regexp "Darken the page")
          #:got text
          #:name "and with its documentation")
        (assert-matches #:pattern (make-regexp "Declares capabilities: network")
          #:got text
          #:name "the capabilities a mode declares are shown")
        (assert-matches #:pattern
          (make-regexp
           "C-c a: dark \\(priority 20\\) over reader \\(priority 10\\)")
          #:got text
          #:name "the conflict names the key and both modes")
        (let ((buffer (find (lambda (candidate)
                              (equal? (buffer-url candidate) "anansi:mode"))
                            (session-buffers session))))
          (assert-equal #:expect "*Mode*"
            #:got (and buffer (buffer-title buffer))
            #:name "the report opens in the *Mode* buffer, not the echo area")
          (assert-equal #:expect '()
            #:got (session-echo session)
            #:name "and leaves the echo area clear for messages"))))

    (test "M-3-03 a session sends the active engine mode's map and escapes to normal"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (modes (session-modes session))
             (keys (let ((map (make-keymap 'reader)))
                     (define-key map "C-c a" 'read-page))))
        (define-mode modes 'reader "Read the page as prose." #:keymap keys)
        (enable-mode session 'reader #:grant #t)
        (assert-equal #:expect 'normal
          #:got (session-key-mode session)
          #:name "a session starts in normal mode")
        (assert-equal #:expect 'read-page
          #:got (keymap-ref (session-keymap session) "C-c a")
          #:name "normal mode composes the enabled mode's key")
        (session-dispatch session 'insert-mode '())
        (assert-equal #:expect 'insert
          #:got (session-key-mode session)
          #:name "insert-mode switches the engine mode")
        (let ((published (last (conversation-events conversation "keymap.changed"))))
          (assert-equal #:expect "insert"
            #:got (assoc-ref published "mode")
            #:name "the host is told the snapshot is an insert map")
          (assert-equal #:expect '()
            #:got (assoc-ref published "bindings")
            #:name "an insert page has no browser bindings, not even a mode's")
          (assert-equal #:expect '#()
            #:got (assoc-ref published "prefixes")
            #:name "and no prefix holds the page's typing"))
        (session-dispatch session 'escape '())
        (assert-equal #:expect 'normal
          #:got (session-key-mode session)
          #:name "escape returns to normal mode")
        (let ((published (last (conversation-events conversation "keymap.changed"))))
          (assert-equal #:expect "normal"
            #:got (assoc-ref published "mode")
            #:name "and publishes the normal map again")
          (assert-equal #:expect "read-page"
            #:got (assoc-ref (assoc-ref published "bindings") "C-c a")
            #:name "with the mode's key back in it"))
        (session-dispatch session 'passthrough-mode '())
        (assert-equal #:expect 'passthrough
          #:got (session-key-mode session)
          #:name "passthrough-mode hands the page the keyboard")
        (assert-equal #:expect "passthrough"
          #:got (assoc-ref (last (conversation-events conversation "keymap.changed"))
                           "mode")
          #:name "and the host switches to the passthrough row")
        (session-dispatch session 'normal-mode '())
        (assert-equal #:expect 'normal
          #:got (session-key-mode session)
          #:name "normal-mode returns without the leader")))

    (test "M-3-03 describe-key asks for a sequence and names the command"
      (let* ((session (conversation-session (make-conversation)))
             (prompt (call-interactively session 'describe-key)))
        (assert-equal #:expect
          "Describe key: type a sequence such as C-x C-f, then Return"
          #:got (prompt-title prompt)
          #:name "C-h k opens the core's prompt buffer, not a missing capability")
        (assert-equal #:expect 1
          #:got (length (prompt-rows prompt))
          #:name "and before anything is typed it shows how to answer")
        (session-prompt-input! session "text" "C-x C-f")
        (let ((row (prompt-selected-row prompt)))
          (assert-equal #:expect "C-x C-f"
            #:got (prompt-row-title row)
            #:name "the typed sequence is the row")
          (assert-matches #:pattern (make-regexp "^C-x C-f runs open\\.")
            #:got (prompt-row-preview row)
            #:name "and its preview names the command before Return"))
        (session-submit-prompt! session)
        (assert-false (session-prompt-buffer session)
          #:name "Return closes the prompt and opens no second one")
        (let ((buffer (find (lambda (candidate)
                              (equal? (buffer-url candidate) "anansi:key"))
                            (session-buffers session))))
          (assert-equal #:expect "*Key*"
            #:got (and buffer (buffer-title buffer))
            #:name "the description opens in the *Key* buffer")
          (assert-equal #:expect 'transcript
            #:got (and buffer (buffer-page buffer))
            #:name "as the core's rows page, not the echo area"))
        (assert-equal #:expect '()
          #:got (session-echo session)
          #:name "and the echo area is not where the description went")))

    (test "M-3-03 describe-key previews the whole prefix subtree"
      (let* ((session (quiet-session))
             (prompt (call-interactively session 'describe-key)))
        (session-prompt-input! session "text" "C-x")
        (let ((preview (prompt-row-preview (prompt-selected-row prompt))))
          (assert-matches #:pattern (make-regexp "C-x is a prefix")
            #:got preview
            #:name "a prefix is named as one")
          (assert-matches #:pattern (make-regexp "C-x C-f runs open")
            #:got preview
            #:name "and the preview lists the bindings under it"))))

    (test "M-3-03 describe-key says what to type when Return arrives empty"
      (let* ((session (quiet-session))
             (prompt (call-interactively session 'describe-key)))
        (assert-matches #:pattern (make-regexp "type a key sequence")
          #:got (caught-command (lambda () (session-submit-prompt! session)))
          #:name "the placeholder row refuses with an instruction")
        (assert-true (eq? prompt (session-prompt-buffer session))
          #:name "and the prompt stays open instead of silently swallowing Return")))

    (test "M-3-03 describe-key refuses a typo without swallowing the prompt"
      (let* ((session (quiet-session))
             (prompt (call-interactively session 'describe-key)))
        (session-prompt-input! session "text" "bogus")
        (assert-matches #:pattern (make-regexp "is not a key")
          #:got (prompt-row-preview (prompt-selected-row prompt))
          #:name "the preview says a typo is not a key, without raising")
        (assert-matches #:pattern (make-regexp "is not a key")
          #:got (caught-command (lambda () (session-submit-prompt! session)))
          #:name "Return refuses with a command error, not a key error that escapes")
        (assert-true (eq? prompt (session-prompt-buffer session))
          #:name "and the prompt stays open so the typo can be corrected")))

    (test "M-3-03 C-h k is bound to describe-key and opens the prompt"
      (let* ((session (quiet-session))
             (binding (keymap-ref (key-scheme 'emacs) "C-h k"))
             (prompt (call-interactively session binding)))
        (assert-eq #:expect 'describe-key
          #:got binding
          #:name "C-h k is bound to the describe-key command")
        (assert-equal #:expect
          "Describe key: type a sequence such as C-x C-f, then Return"
          #:got (prompt-title prompt)
          #:name "and running that binding opens the description prompt")))

    (test "M-3-03 M-x reaches describe-key without an argument-prompt refusal"
      (let* ((session (quiet-session))
             (palette (call-interactively session 'execute-extended-command)))
        (prompt-set-input! palette "describe-key")
        (let ((row (prompt-selected-row palette)))
          (assert-equal #:expect "describe-key"
            #:got (prompt-row-title row)
            #:name "the command is listed under its name")
          (assert-false (string-contains (prompt-row-detail row)
                                         "argument prompt not available")
            #:name "and is not marked as an argument command the core cannot run"))
        (session-submit-prompt! session)
        (assert-equal #:expect
          "Describe key: type a sequence such as C-x C-f, then Return"
          #:got (prompt-title (session-prompt-buffer session))
          #:name "choosing it opens the description prompt")))

    ;; ====== Hooks (M3-02) ======
    (test "M-3-02 the session dispatches an event to its hook and reports a failure"
      (let* ((session (quiet-session))
             (registry (session-hooks session))
             (hook (define-hook registry 'view.load-changed
                                "React when a page's load state changes."))
             (seen '()))
        (assert-true (hook-registry? registry)
          #:name "a session starts with a hook registry of its own")
        (assert-equal #:expect '()
          #:got (hook-handlers hook)
          #:name "and nobody has hooked the event yet")
        (add-hook-handler! registry 'view.load-changed
                           (lambda (session event)
                             (set! seen (cons (assoc-ref event "state") seen))))
        (add-hook-handler! registry 'view.load-changed
                           (lambda (session event)
                             (error "the hook broke\nthe event")))
        (let ((reports
               (session-dispatch-hooks!
                session
                '(("event" . "view.load-changed") ("state" . "finished")))))
          (assert-equal #:expect '("finished")
            #:got seen
            #:name "the handler saw the event as the host sent it")
          (assert-equal #:expect 1
            #:got (length reports)
            #:name "the raising handler became one report, not an exception")
          (assert-matches #:pattern
            (make-regexp "the hook view.load-changed handler 2 failed")
            #:got (car reports)
            #:name "the report names the hook and the handler's position")
          (assert-equal #:expect
            '("the hook view.load-changed handler 2 failed: the hook broke"
              "the event")
            #:got (session-echo session)
            #:name "a multi-line report is split into one echo row per line"))
        (assert-equal #:expect '()
          #:got (session-dispatch-hooks! session
                                         '(("event" . "view.unhooked")))
          #:name "an event nobody hooked is silent")))

    (test "M-3-02 an event may name its hook with a symbol, as Scheme sends it"
      (let* ((session (quiet-session))
             (registry (session-hooks session))
             (seen '()))
        (define-hook registry 'view.crashed "A renderer ended.")
        (add-hook-handler! registry 'view.crashed
                           (lambda (session event)
                             (set! seen (assoc-ref event "reason"))))
        (assert-equal #:expect '()
          #:got (session-dispatch-hooks!
                 session
                 '(("event" . view.crashed) ("reason" . "crashed")))
          #:name "a symbol event name dispatches the same hook")
        (assert-equal #:expect "crashed"
          #:got seen
          #:name "and the handler saw the reason")))

    (test "M-3-05 a reload applies the file and keeps the session's prompt and layout"
      (call-with-config-file
       "(anansi! 'key-scheme 'emacs)\n"
       (lambda (path)
         (let* ((sent (make-log))
                (session (reloading-session
                          path
                          #:send (lambda (message) (log! sent message))))
                (buffer (session-buffer session))
                (tabs (workspace-tabs (session-workspace session)))
                (prompt (make-prompt #:title "Probe")))
           (prompt-set-input! prompt "half typed")
           (session-show-prompt! session prompt)
           (write-text
            path
            (string-append "(anansi! 'key-scheme 'vi)\n"
                           "(anansi! 'tab-unload-idle 90)\n"
                           "(anansi! 'open-new-tab-policy 'sibling)\n"))
           ;; The reload's budget is a budget for the reload, not for the heap
           ;; 388 earlier tests left behind: collect first, so a GC pause cannot
           ;; land inside the one timed sample and fail a reload that took 20 ms.
           (gc)
           (let* ((started (get-internal-real-time))
                  (applied? (session-reload-config! session))
                  (milliseconds
                   (/ (* 1000.0 (- (get-internal-real-time) started))
                      internal-time-units-per-second)))
             (assert-true applied?
               #:name "the reload applied the file it read")
             (assert-true (< milliseconds 100)
               #:name "a successful reload stays inside 100 ms with a prompt open")
             (assert-equal #:expect "tab-next"
               #:got (snapshot-binding session "j")
               #:name "the file's vi map is the grammar the session now compiles")
             (assert-equal #:expect 90
               #:got (session-idle-seconds session)
               #:name "the file's idle policy reached the session")
             (assert-equal #:expect 'sibling
               #:got (session-open-new-tab-policy session)
               #:name "the file's new-tab policy reached the session")
             (assert-true (eq? prompt (session-prompt-buffer session))
               #:name "the prompt that was open is the prompt that is open")
             (assert-equal #:expect "half typed"
               #:got (prompt-input (session-prompt-buffer session))
               #:name "and it still holds what the person typed")
             (assert-true (eq? buffer (session-buffer session))
               #:name "the buffer the session shows is the same buffer")
             (assert-equal #:expect tabs
               #:got (workspace-tabs (session-workspace session))
               #:name "the tab forest is untouched")
             (assert-true
               (and (string-contains (car (session-echo session)) "reloaded") #t)
               #:name "the reload left a row in the echo area")
             (assert-equal #:expect 2
               #:got (length (session-messages session))
               #:name "and the *Messages* log holds it and the policy report")
             (assert-equal #:expect "policy changed: keys"
               #:got (cadr (session-messages session))
               #:name "the report names the sections the file changed")
             (assert-equal #:expect 1
               #:got (length (filter (lambda (message)
                                       (equal? (assoc-ref message "event")
                                               "keymap.changed"))
                                     (vector-ref sent 0)))
               #:name "the host was sent the new grammar exactly once"))))))

    (test "M-3-05 a failed reload keeps the old configuration and names the form"
      (call-with-config-file
       "(anansi! 'key-scheme 'vi)\n"
       (lambda (path)
         (let* ((session (reloading-session path #:key-scheme 'vi))
                (before (session-config session)))
           (write-text path "(car 1)\n(anansi! 'theme 'dark)\n")
           (assert-equal #:expect #f
             #:got (session-reload-config! session)
             #:name "a file whose form raises is not applied")
           (assert-true (eq? before (session-config session))
             #:name "the configuration in force is the one that was in force")
           (assert-equal #:expect "tab-next"
             #:got (snapshot-binding session "j")
             #:name "the scheme the host routes with did not change")
           (let ((rows (session-echo session)))
             (assert-true
               (and (find (lambda (row) (string-contains row "line 1")) rows) #t)
               #:name "the report names the line the form is on")
             (assert-true
               (and (find (lambda (row) (string-contains row "(car 1)")) rows) #t)
               #:name "the report quotes the form that raised"))))))

    (test "M-3-05 the monitor reloads a saved file once it has settled"
      (call-with-config-file
       "(anansi! 'key-scheme 'emacs)\n"
       (lambda (path)
         (let ((session (reloading-session path)))
           (assert-equal #:expect #f
             #:got (session-config-tick! session (config-file-stamp path))
             #:name "the first tick is a baseline, not a reload")
           (write-text path
                       (string-append "(anansi! 'key-scheme 'vi)\n"
                                      "(anansi! 'tab-unload-idle 5)\n"))
           (let ((stamp (config-file-stamp path)))
             (assert-equal #:expect #f
               #:got (session-config-tick! session stamp)
               #:name "a change is pending rather than read while being written")
             (assert-true (session-config-tick! session stamp)
               #:name "a second tick that sees the same stamp reloads")
             (assert-equal #:expect "tab-next"
               #:got (snapshot-binding session "j")
               #:name "the saved file's scheme is the one in force")
             (assert-equal #:expect 5
               #:got (session-idle-seconds session)
               #:name "the saved file's idle policy is the one in force"))))))

    (test "proxy-tor sends the Tor endpoint as SOCKS5 and stores the context"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (buffer (session-dispatch session 'open-url (list %url))))
        (forget-requests! conversation)
        (let ((after (session-dispatch session 'proxy-tor '())))
          (assert-true (eq? after buffer)
            #:name "the command answers the buffer whose route it changed")
          (assert-equal #:expect '(("v1" ("kind" . "socks5")
                                    ("host" . "127.0.0.1")
                                    ("port" . 9050)))
            #:got (proxy-requests conversation)
            #:name "the engine is told the endpoint, as a SOCKS5 route")
          (assert-equal #:expect 'tor
            #:got (proxy-context-kind (session-proxy-context session))
            #:name "the buffer keeps Tor as the name of the route")
          (assert-true (and (string? (car (session-echo session)))
                         (string-contains (car (session-echo session)) "Tor")
                         #t)
            #:name "the echo names the route the page now uses"))))

    (test "proxy-direct clears the context and proxy-state reports it"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-dispatch session 'open-url (list %url))
        (session-dispatch session 'proxy-tor '())
        (forget-requests! conversation)
        (session-dispatch session 'proxy-direct '())
        (assert-equal #:expect '(("v1" ("kind" . "direct")))
          #:got (proxy-requests conversation)
          #:name "the engine is told the direct route, with no endpoint")
        (assert-true (proxy-context-direct? (session-proxy-context session))
          #:name "the buffer's context is direct")
        (clear-session-echo! session)
        (session-dispatch session 'proxy-state '())
        (assert-true (and (string? (car (session-echo session)))
                       (string-contains (car (session-echo session))
                                        "direct connection")
                       #t)
          #:name "the state command reports the direct route")))

    (test "a split's new view receives the buffer's route before it navigates"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-dispatch session 'open-url (list %url))
        (session-dispatch session 'proxy-tor '())
        (forget-requests! conversation)
        (session-dispatch session 'split-window-below '())
        (let* ((commands (conversation-commands conversation))
               (proxy-index (list-index (lambda (command)
                                          (and (equal? (car command) "v2")
                                            (equal? (cadr command) "proxy")))
                                        commands))
               (navigate-index (list-index (lambda (command)
                                             (and (equal? (car command) "v2")
                                               (equal? (cadr command) "navigate")))
                                           commands)))
          (assert-true (and proxy-index navigate-index
                         (< proxy-index navigate-index)
                         #t)
            #:name "the new pane is given the route before its first page")
          (assert-equal #:expect '(("kind" . "socks5")
                                   ("host" . "127.0.0.1")
                                   ("port" . 9050))
            #:got (cdr (assoc "v2" (proxy-requests conversation)))
            #:name "with the endpoint the buffer stored"))))

    (test "proxy-state says no context is set before a route is chosen"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-dispatch session 'open-url (list %url))
        (clear-session-echo! session)
        (session-dispatch session 'proxy-state '())
        (assert-true (and (string? (car (session-echo session)))
                       (string-contains (car (session-echo session))
                                        "no proxy context is set")
                       #t)
          #:name "a page that never chose a route says so")))

    (test "an engine without proxy refuses by name and the buffer stays direct"
      (let* ((conversation (make-conversation))
             (session (refusing-session
                       conversation
                       (lambda (method params)
                         (and (equal? method "view.command")
                           (equal? (assoc-ref params "command") "proxy"))))))
        (session-dispatch session 'open-url (list %url))
        (let ((sentence (refusal-message
                         (lambda () (session-dispatch session 'proxy-tor '())))))
          (assert-true (and (string? sentence)
                         (string-contains sentence "could not use Tor")
                         #t)
            #:name "the refusal says which route the engine could not use")
          (assert-true (proxy-context-direct? (session-proxy-context session))
            #:name "the buffer keeps the direct route it had"))))

    (test "the three proxy commands take no argument and are registered"
      (let* ((session (quiet-session))
             (commands (command-registry-commands (session-registry session))))
        (assert-equal #:expect '(proxy-tor proxy-direct proxy-state)
          #:got (filter-map (lambda (command)
                              (and (memq (command-name command)
                                         '(proxy-tor proxy-direct proxy-state))
                                (command-name command)))
                            commands)
          #:name "every proxy command is registered")
        (assert-equal #:expect '(() () ())
          #:got (map (lambda (name)
                       (command-arguments (session-command session name)))
                     '(proxy-tor proxy-direct proxy-state))
          #:name "and none asks an argument")))

    (test "M-3-02 hooks are session-wide, so enable and disable do not own a handler"
      (let* ((session (quiet-session))
             (hooks (session-hooks session))
             (modes (session-modes session))
             (runs (vector 0))
             (handler (lambda (session event)
                        (vector-set! runs 0 (+ 1 (vector-ref runs 0)))))
             (hook (define-hook hooks 'view.load-changed "A load changed.")))
        (define-mode modes 'watcher "Watch loads.")
        ;; The mode's file adds its handler once, when it loads; enable/disable
        ;; only manage the mode on a buffer.
        (add-hook-handler! hooks 'view.load-changed handler)
        (enable-mode session 'watcher #:grant #t)
        (session-dispatch-hooks! session '(("event" . "view.load-changed")))
        (assert-equal #:expect 1
          #:got (vector-ref runs 0)
          #:name "the handler ran while the mode was enabled")
        (disable-mode session 'watcher)
        (assert-equal #:expect 1
          #:got (length (hook-handlers hook))
          #:name "disabling the mode on its buffer leaves the handler alone")
        (session-dispatch-hooks! session '(("event" . "view.load-changed")))
        (assert-equal #:expect 2
          #:got (vector-ref runs 0)
          #:name "the session-wide hook still hears the event")
        (remove-hook-handler! hooks 'view.load-changed handler)
        (session-dispatch-hooks! session '(("event" . "view.load-changed")))
        (assert-equal #:expect 2
          #:got (vector-ref runs 0)
          #:name "only removing the handler, as unload will, stops it")))))

;; ====== The faces (M3-06) ======

;; A session that records every event it sends, for the tests that are about
;; what reaches the window rather than what the session holds.
(define (sending-session)
  (let ((sent (vector '())))
    (cons (make-session #:request (lambda (method parameters) '())
                        #:close (lambda () #t)
                        #:send (lambda (message)
                                 (vector-set! sent 0
                                              (cons message (vector-ref sent 0)))))
          sent)))

;; The events SENT recorded, oldest first.
(define (sent-events sent)
  (reverse (vector-ref sent 0)))

;; A send procedure that records every message a session publishes, newest
;; first, in the vector the caller handed it.
(define (recording-send sent)
  (lambda (message)
    (vector-set! sent 0 (cons message (vector-ref sent 0)))))

;; The `faces.changed' events SENT recorded, oldest first.
(define (sent-faces sent)
  (filter (lambda (message)
            (equal? (assoc-ref message "event") "faces.changed"))
          (sent-events sent)))

;; The `chrome.rows' events SENT recorded, oldest first.
(define (sent-chrome-rows sent)
  (filter (lambda (message)
            (equal? (assoc-ref message "event") "chrome.rows"))
          (sent-events sent)))

(define faces-suite
  (suite
    "faces and the theme"

    (test "M3-06 a session starts with the default faces and the key table's theme"
      (let ((session (quiet-session)))
        (assert-equal #:expect 'system
          #:got (session-theme session)
          #:name "the theme is the key table's default until a config row says otherwise")
        (assert-true (face? (face-registry-ref (session-faces session) 'mode-line-url))
          #:name "the chrome's faces are defined before the first page")
        (assert-true (face? (face-registry-ref (session-faces session) 'tab-active))
          #:name "including the ones the strip draws with")))

    (test "M3-06 the faces message carries the theme and both stylesheets"
      (let* ((session (quiet-session))
             (message (session-faces-message session)))
        (assert-equal #:expect "faces.changed"
          #:got (assoc-ref message "event")
          #:name "the event is the one the host routes")
        (assert-equal #:expect "system"
          #:got (assoc-ref message "theme")
          #:name "system is published as itself, because the window answers it")
        (assert-matches #:pattern (make-regexp "\\.anansi-url \\{")
          #:got (assoc-ref message "light")
          #:name "the light stylesheet is the one the faces render to")
        (assert-matches #:pattern (make-regexp "\\.anansi-tab-active \\{")
          #:got (assoc-ref message "dark")
          #:name "and the dark one is its own, not the light one again")
        (assert-true (not (string=? (assoc-ref message "light")
                                    (assoc-ref message "dark")))
          #:name "the two sheets differ, so the theme is a real choice")))

    (test "M3-06 a reload that changes the theme publishes one new stylesheet"
      (call-with-config-file
       "(anansi! 'theme 'dark)\n"
       (lambda (path)
         (let* ((sent (vector '()))
                (session (reloading-session
                          path
                          #:send (lambda (message)
                                   (vector-set! sent 0
                                                (cons message (vector-ref sent 0)))))))
           (assert-equal #:expect 'system
             #:got (session-theme session)
             #:name "the session starts on the table's theme, not the file's")
           (session-dispatch session 'reload-config '())
           (assert-equal #:expect 'dark
             #:got (session-theme session)
             #:name "the reload applies the theme row")
           (assert-length #:expect 1
             #:got (sent-faces sent)
             #:name "and publishes one stylesheet, not one per face")
           (assert-equal #:expect "dark"
             #:got (assoc-ref (car (sent-faces sent)) "theme")
             #:name "the message names the theme the file chose")
           (session-dispatch session 'reload-config '())
           (assert-length #:expect 1
             #:got (sent-faces sent)
             #:name "a reload that changed nothing sends nothing")))))

    (test "the chrome's layout follows the interface row"
      (let* ((session (quiet-session))
             (message (session-layout-message session)))
        (assert-equal #:expect "chrome.layout"
          #:got (assoc-ref message "event")
          #:name "the event is the one the host applies")
        (assert-equal #:expect "browser"
          #:got (assoc-ref message "interface")
          #:name "the browser interface is the default")
        (assert-equal #:expect "horizontal"
          #:got (assoc-ref message "strip-position")
          #:name "with the strip above the page")
        (assert-equal #:expect 20
          #:got (assoc-ref message "strip-width")
          #:name "and the table's strip width")
        (assert-equal #:expect "off"
          #:got (assoc-ref message "back-button")
          #:name "the back button is off until the file places it")
        (assert-equal #:expect "off"
          #:got (assoc-ref message "forward-button")
          #:name "and so is the forward button")
        (call-with-config-file "(anansi! 'interface 'emacs)\n"
                               (lambda (path)
                                 (let* ((emacs (reloading-session path))
                                        (layout (session-layout-message emacs)))
                                   (assert-equal #:expect "emacs"
                                     #:got (assoc-ref layout "interface")
                                     #:name "the Emacs interface is published as itself")
                                   (assert-equal #:expect "off"
                                     #:got (assoc-ref layout "strip-position")
                                     #:name "and hides the strip unless the file names one"))))
        (call-with-config-file
         (string-append
          "(anansi! 'interface 'emacs 'strip-position 'left 'strip-width 28\n"
          "             'back-button 'strip-start 'forward-button 'mode-line-end)\n")
         (lambda (path)
           (let* ((emacs (reloading-session path))
                  (layout (session-layout-message emacs)))
             (assert-equal #:expect "left"
               #:got (assoc-ref layout "strip-position")
               #:name "a strip row named in the file wins over the preset")
             (assert-equal #:expect 28
               #:got (assoc-ref layout "strip-width")
               #:name "and the width travels with it")
             (assert-equal #:expect "strip-start"
               #:got (assoc-ref layout "back-button")
               #:name "the back button travels at the strip start")
             (assert-equal #:expect "mode-line-end"
               #:got (assoc-ref layout "forward-button")
               #:name "and the forward button at the mode line's end"))))))

    (test "a reload that changes the appearance rebuilds the faces and the layout"
      (call-with-config-file "(anansi! 'interface 'browser)\n"
                             (lambda (path)
                               (let* ((sent (vector '()))
                                      (s (reloading-session
                                          path
                                          #:send (recording-send sent)))
                                      (default (session-faces-message s))
                                      (first-sheet (assoc-ref default "light")))
                                 (assert-false (string-contains first-sheet "backdrop-filter")
                                   #:name "the default sheet has no glass blur")
                                 (write-text
                                  path
                                  (string-append
                                   "(anansi! 'interface 'emacs 'frosted-glass #t\n"
                                   "         'blur 8 'chrome-opacity 70\n"
                                   "         'accent-color \"#ff6600\" 'theme 'dark)\n"))
                                 (session-dispatch s 'reload-config '())
                                 (let* ((layout (session-layout-message s))
                                        (faces (session-faces-message s))
                                        (light (assoc-ref faces "light"))
                                        (layouts (lambda ()
                                                   (filter (lambda (message)
                                                             (equal? (assoc-ref message "event")
                                                                     "chrome.layout"))
                                                           (sent-events sent)))))
                                   (assert-equal #:expect "emacs"
                                     #:got (assoc-ref layout "interface")
                                     #:name "the layout is recomputed from the reloaded rows")
                                   (assert-equal #:expect "off"
                                     #:got (assoc-ref layout "strip-position")
                                     #:name "and the Emacs preset still hides the strip")
                                   (assert-matches #:pattern
                                     (make-regexp "backdrop-filter: blur\\(8px\\)")
                                     #:got light
                                     #:name "the frosted glass blur reaches the stylesheet")
                                   (assert-matches #:pattern
                                     (make-regexp "rgba\\(255, 255, 255, 0\\.7\\)")
                                     #:got light
                                     #:name "the opacity row becomes the surfaces' alpha")
                                   (assert-matches #:pattern
                                     (make-regexp "\\.anansi-url \\{ color: #ff6600; \\}")
                                     #:got light
                                     #:name "and the accent colour replaces the URL's")
                                   (assert-length #:expect 1
                                     #:got (layouts)
                                     #:name "one layout message is sent for the reload")
                                   (assert-length #:expect 1
                                     #:got (sent-faces sent)
                                     #:name "and one stylesheet, not one per row")
                                   (session-dispatch s 'reload-config '())
                                   (assert-length #:expect 1
                                     #:got (layouts)
                                     #:name "an unchanged reload sends no second layout")
                                   (assert-length #:expect 1
                                     #:got (sent-faces sent)
                                     #:name "and no second stylesheet"))))))

    (test "the ui-preset command offers the presets and switches the shape at once"
      (let* ((session (quiet-session))
             (prompt (call-interactively session 'ui-preset))
             (rows (prompt-rows prompt)))
        (assert-equal #:expect "UI preset"
          #:got (prompt-title prompt)
          #:name "the command opens the preset prompt")
        (assert-equal #:expect '("emacs" "emacs-glass" "emacs-vertical"
                                 "chrome" "chrome-glass" "chrome-vertical"
                                 "vi" "vi-glass" "vi-vertical" "minimal")
          #:got (map prompt-row-title rows)
          #:name "the shipped presets are offered in the order they were defined")
        (assert-equal #:expect '("" "" "" "" "" "" "" "" "" "")
          #:got (map prompt-row-annotation rows)
          #:name "and no row is marked current until a shape is in force")
        (let ((chrome (find (lambda (row)
                              (equal? (prompt-row-title row) "chrome"))
                            rows)))
          (assert-equal #:expect
            (string-append
             "key-scheme cua, interface browser, strip-position horizontal, "
             "which-key #f, frosted-glass #f")
            #:got (prompt-row-detail chrome)
            #:name "a row says the settings the preset would set")
          (assert-matches #:pattern (make-regexp "Browser-shaped")
            #:got (prompt-row-preview chrome)
            #:name "and its preview says what the shape is for"))
        (prompt-set-input! prompt "chrome")
        (session-submit-prompt! session)
        (let ((layout (session-layout-message session)))
          (assert-equal #:expect "browser"
            #:got (assoc-ref layout "interface")
            #:name "choosing chrome applies the browser interface")
          (assert-equal #:expect "horizontal"
            #:got (assoc-ref layout "strip-position")
            #:name "with tabs across the top")
          (assert-equal #:expect "open"
            #:got (snapshot-binding session "C-o")
            #:name "and the CUA keys the preset names")
          (assert-matches #:pattern (make-regexp "^ui preset: chrome")
            #:got (car (session-echo session))
            #:name "the echo area says which preset is now in force"))
        (let* ((again (call-interactively session 'ui-preset))
               (ordered (prompt-rows again)))
          (assert-equal #:expect '("emacs" "emacs-glass" "emacs-vertical"
                                   "chrome-glass" "chrome-vertical"
                                   "vi" "vi-glass" "vi-vertical" "minimal"
                                   "chrome")
            #:got (map prompt-row-title ordered)
            #:name "the preset in force is offered last")
          (assert-equal #:expect '("" "" "" "" "" "" "" "" "" "current")
            #:got (map prompt-row-annotation ordered)
            #:name "and its row is marked current")
          (session-submit-prompt! session)
          (assert-equal #:expect "emacs"
            #:got (assoc-ref (session-layout-message session) "interface")
            #:name "so Return on an empty query flips to another shape")
          (assert-equal #:expect "open"
            #:got (snapshot-binding session "C-x C-f")
            #:name "and the keys flip back with it"))))

    (test "the ui-preset row is a base layer under the rows the file writes"
      (call-with-config-file
       "(anansi! 'ui-preset 'chrome 'strip-position 'left 'strip-width 33)\n"
       (lambda (path)
         (let* ((session (reloading-session path))
                (layout (session-layout-message session)))
           (assert-equal #:expect "browser"
             #:got (assoc-ref layout "interface")
             #:name "the preset fills the interface the file did not name")
           (assert-equal #:expect "left"
             #:got (assoc-ref layout "strip-position")
             #:name "an explicit row wins over the preset's")
           (assert-equal #:expect 33
             #:got (assoc-ref layout "strip-width")
             #:name "and a row the preset does not set is the file's")
           (assert-equal #:expect "open"
             #:got (snapshot-binding session "C-o")
             #:name "the preset's key scheme is in force"))))
      (call-with-config-file
       "(anansi! 'ui-preset 'emacs 'key-scheme 'cua)\n"
       (lambda (path)
         (let ((session (reloading-session path)))
           (assert-equal #:expect "open"
             #:got (snapshot-binding session "C-o")
             #:name "a key scheme the file names wins over the preset's")
           (assert-equal #:expect "emacs"
             #:got (assoc-ref (session-layout-message session) "interface")
             #:name "while the preset's other rows still apply")))))

    (test "a reload reads the ui-preset row again and puts a switched shape back"
      (call-with-config-file
       "(anansi! 'ui-preset 'chrome)\n"
       (lambda (path)
         (let ((session (reloading-session path)))
           (assert-equal #:expect "open"
             #:got (snapshot-binding session "C-o")
             #:name "start-up applies the preset the row names")
           (session-dispatch session 'reload-config '())
           (assert-equal #:expect "open"
             #:got (snapshot-binding session "C-o")
             #:name "a reload applies it again, so the shape stays")
           (assert-equal #:expect '()
             #:got (filter (lambda (row) (string-contains row "policy changed"))
                           (session-messages session))
             #:name "and the unchanged reload reports no policy change"))))
      (call-with-config-file
       "(anansi! 'theme 'dark)\n"
       (lambda (path)
         (let ((session (reloading-session path)))
           (ui-preset-apply! session 'chrome)
           (assert-equal #:expect "open"
             #:got (snapshot-binding session "C-o")
             #:name "a chosen preset applies at once")
           (session-dispatch session 'reload-config '())
           (assert-equal #:expect #f
             #:got (snapshot-binding session "C-o")
             #:name "and the next reload puts the file's own shape back")
           (assert-equal #:expect 'dark
             #:got (session-theme session)
             #:name "with the rows the file names")))))

    (test "a preset the session does not have is a message, not a failed start"
      (call-with-config-file
       "(anansi! 'ui-preset 'chrome)\n"
       (lambda (path)
         (let* ((session (make-session
                          #:request (lambda (method parameters) '())
                          #:close (lambda () #t)
                          #:config (load-config-file path)
                          #:ui-presets (make-ui-preset-registry)))
                (layout (session-layout-message session)))
           (assert-true (and (find (lambda (row)
                                     (string-contains row "ui preset chrome"))
                                   (session-messages session))
                          #t)
             #:name "the missing preset is named in *Messages*")
           (assert-equal #:expect "browser"
             #:got (assoc-ref layout "interface")
             #:name "and the session starts on the table's own shape")
           (assert-equal #:expect "open"
             #:got (snapshot-binding session "C-x C-f")
             #:name "with the default keys the host can route")
           (assert-matches #:pattern (make-regexp "no ui preset named nope")
             #:got (refusal-message (lambda () (ui-preset-apply! session 'nope)))
             #:name "applying a name the session has is refused by name")))))

    (test "a preset a mode defines joins the prompt and applies like the shipped three"
      (let* ((session (quiet-session))
             (registry (session-ui-presets session)))
        (define-ui-preset registry 'zen "No strip, no key hints, just the page."
                          '((strip-position . off) (which-key . #f)))
        (let ((prompt (call-interactively session 'ui-preset)))
          (assert-equal #:expect '("emacs" "emacs-glass" "emacs-vertical"
                                   "chrome" "chrome-glass" "chrome-vertical"
                                   "vi" "vi-glass" "vi-vertical" "minimal"
                                   "zen")
            #:got (map prompt-row-title (prompt-rows prompt))
            #:name "the mode's preset is offered after the shipped presets"))
        (ui-preset-apply! session 'zen)
        (let ((layout (session-layout-message session)))
          (assert-equal #:expect "off"
            #:got (assoc-ref layout "strip-position")
            #:name "choosing it applies the rows it declared")
          (assert-equal #:expect "browser"
            #:got (assoc-ref layout "interface")
            #:name "and leaves a row it did not set where it was"))))

    (test "the frosted glass commands change the row and republish the faces"
      (let* ((session (quiet-session))
             (default (assoc-ref (session-faces-message session) "light")))
        (assert-equal #:expect #f
          #:got (string-contains default "backdrop-filter")
          #:name "the default sheet has no glass blur")
        (call-interactively session 'enable-frosted-glass)
        (let ((light (assoc-ref (session-faces-message session) "light")))
          (assert-matches #:pattern (make-regexp "backdrop-filter: blur\\(12px\\)")
            #:got light
            #:name "enabling the glass republishes the stylesheet with the blur")
          (assert-matches #:pattern (make-regexp "rgba\\(255, 255, 255, 0\\.85\\)")
            #:got light
            #:name "and the default opacity"))
        (assert-matches #:pattern (make-regexp "^frosted glass: on")
          #:got (car (reverse (session-echo session)))
          #:name "the echo area says the glass is on")
        (call-interactively session 'set-blur #:arguments '(20))
        (assert-matches #:pattern (make-regexp "backdrop-filter: blur\\(20px\\)")
          #:got (assoc-ref (session-faces-message session) "light")
          #:name "set-blur changes the radius at once")
        (assert-matches #:pattern (make-regexp "blur: 20px")
          #:got (car (reverse (session-echo session)))
          #:name "and says the radius it set")
        (assert-matches #:pattern (make-regexp "above the maximum 64")
          #:got (refusal-message
                 (lambda () (call-interactively session 'set-blur #:arguments '(99))))
          #:name "a radius outside the row's bounds is refused by name")
        (call-interactively session 'set-chrome-opacity #:arguments '(70))
        (assert-matches #:pattern (make-regexp "rgba\\(255, 255, 255, 0\\.7\\)")
          #:got (assoc-ref (session-faces-message session) "light")
          #:name "set-chrome-opacity changes the alpha at once")
        (let ((prompt (call-interactively session 'set-accent-color)))
          (assert-equal #:expect "Accent colour (CSS; empty for the built-in one)"
            #:got (prompt-title prompt)
            #:name "set-accent-color opens the core's input prompt")
          (session-prompt-input! session "text" "#ff6600")
          (session-prompt-input! session "key" "RET"))
        (assert-matches #:pattern (make-regexp "\\.anansi-url \\{ color: #ff6600; \\}")
          #:got (assoc-ref (session-faces-message session) "light")
          #:name "and the accent reaches the URL face")
        (call-interactively session 'toggle-frosted-glass)
        (assert-equal #:expect #f
          #:got (string-contains (assoc-ref (session-faces-message session) "light")
                                 "backdrop-filter")
          #:name "toggling the glass off restores the opaque sheet")
        (assert-matches #:pattern (make-regexp "^frosted glass: off")
          #:got (car (reverse (session-echo session)))
          #:name "and the echo area says so")
        (call-interactively session 'toggle-frosted-glass)
        (assert-true (and (string-contains
                           (assoc-ref (session-faces-message session) "light")
                           "backdrop-filter")
                       #t)
          #:name "and toggling it again turns it back on")))

    (test "set-ui-scale changes the scale row and republishes the faces"
      (let* ((session (quiet-session))
             (default (assoc-ref (session-faces-message session) "light")))
        (assert-true (and (string-contains default "font: bold 12px monospace") #t)
          #:name "the default sheet is at scale 100")
        (call-interactively session 'set-ui-scale #:arguments '(125))
        (let ((light (assoc-ref (session-faces-message session) "light")))
          (assert-true (and (string-contains light "font: bold 15px monospace") #t)
            #:name "set-ui-scale scales the font at once")
          (assert-true (and (string-contains light "border-radius: 12.5px") #t)
            #:name "and the prompt's radius"))
        (assert-matches #:pattern (make-regexp "^ui scale: 125%")
          #:got (car (reverse (session-echo session)))
          #:name "and says the scale it set")
        (assert-matches #:pattern (make-regexp "above the maximum 300")
          #:got (refusal-message
                 (lambda ()
                   (call-interactively session 'set-ui-scale #:arguments '(400))))
          #:name "a scale outside the row's bounds is refused by name")
        (assert-matches #:pattern (make-regexp "below the minimum 50")
          #:got (refusal-message
                 (lambda ()
                   (call-interactively session 'set-ui-scale #:arguments '(10))))
          #:name "and so is one below the floor")
        (call-interactively session 'set-ui-scale #:arguments '(100))
        (assert-true (and (string-contains
                           (assoc-ref (session-faces-message session) "light")
                           "font: bold 12px monospace")
                       #t)
          #:name "setting it back to 100 restores the default heights")))

    (test "toggle-which-key and set-theme change their rows and publish them"
      (let* ((session (quiet-session))
             (before (assoc-ref (session-keymap-snapshot session) "which-key")))
        (assert-equal #:expect '(("enabled" . #t)
                                 ("delay-ms" . 600)
                                 ("max-chars" . 72)
                                 ("max-rows" . 12)
                                 ("max-lines" . 14))
          #:got before
          #:name "which-key starts on by default")
        (call-interactively session 'toggle-which-key)
        (assert-equal #:expect '(("enabled" . #f)
                                 ("delay-ms" . 600)
                                 ("max-chars" . 72)
                                 ("max-rows" . 12)
                                 ("max-lines" . 14))
          #:got (assoc-ref (session-keymap-snapshot session) "which-key")
          #:name "toggle-which-key flips the compiled snapshot")
        (assert-matches #:pattern (make-regexp "^which-key: off")
          #:got (car (session-echo session))
          #:name "and the echo area says which way it went")
        (let* ((prompt (call-interactively session 'set-theme))
               (rows (prompt-rows prompt)))
          (assert-equal #:expect "Theme"
            #:got (prompt-title prompt)
            #:name "set-theme opens a prompt of the three themes")
          (assert-equal #:expect '("light" "dark" "system")
            #:got (map prompt-row-title rows)
            #:name "in the order the row lists them")
          (let ((system (find (lambda (row)
                                (equal? (prompt-row-title row) "system"))
                              rows)))
            (assert-equal #:expect "current"
              #:got (prompt-row-annotation system)
              #:name "the theme in force is marked current"))
          (prompt-set-input! prompt "dark")
          (session-submit-prompt! session)
          (assert-equal #:expect 'dark
            #:got (session-theme session)
            #:name "choosing one applies the theme row at once"))))

    (test "M3-06 describe-face asks for a name and opens the *Face* buffer"
      (let* ((session (conversation-session (make-conversation)))
             (prompt (call-interactively session 'describe-face)))
        (assert-equal #:expect "Describe face: type a name, then Return"
          #:got (prompt-title prompt)
          #:name "the command opens the core's prompt buffer")
        (session-prompt-input! session "text" "mode-line-url")
        (let ((row (prompt-selected-row prompt)))
          (assert-equal #:expect "mode-line-url"
            #:got (prompt-row-title row)
            #:name "the typed name is the row")
          (assert-matches #:pattern (make-regexp "Light: :foreground")
            #:got (prompt-row-preview row)
            #:name "and its preview is the whole description before Return"))
        (session-submit-prompt! session)
        (let ((buffer (find (lambda (candidate)
                              (equal? (buffer-url candidate) "anansi:face"))
                            (session-buffers session))))
          (assert-equal #:expect "*Face*"
            #:got (and buffer (buffer-title buffer))
            #:name "Return opens the description in the *Face* buffer")
          (assert-equal #:expect 'transcript
            #:got (and buffer (buffer-page buffer))
            #:name "as the core's rows page, not the echo area"))
        (assert-equal #:expect '()
          #:got (session-echo session)
          #:name "and the echo area stays clear for messages")))

    (test "M3-06 list-faces opens one row per face in the *Faces* buffer"
      (let* ((session (conversation-session (make-conversation)))
             (rows (session-dispatch session 'list-faces '())))
        (assert-true (> (length rows) 20)
          #:name "every default face is a row")
        (assert-matches #:pattern (make-regexp "^default -- ")
          #:got (car rows)
          #:name "the first row is the first face, with its documentation")
        (assert-true (not (null? (member "tab-active -- The tab the core made current."
                                         rows)))
          #:name "and a face a person would look for is there by name")
        (let ((buffer (find (lambda (candidate)
                              (equal? (buffer-url candidate) "anansi:faces"))
                            (session-buffers session))))
          (assert-equal #:expect "*Faces*"
            #:got (and buffer (buffer-title buffer))
            #:name "the report opens in the *Faces* buffer"))
        (assert-equal #:expect '()
          #:got (session-echo session)
          #:name "and not in the echo area")))))

;; ====== The echo area on the wire (M3-06) ======

(define chrome-rows-suite
  (suite
    "the chrome's echo rows"

    (test "M3-06 a command's echo rows are published to the window from their start"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        ;; One page with twenty-five children: each child is opened from the root
        ;; and `back' returns to it, so the visit tree has more rows than a window
        ;; draws.
        (session-dispatch session 'open-url (list "https://example.org/"))
        (for-each (lambda (index)
                    (session-dispatch session 'open-url
                                      (list (format #f "https://example.org/~a" index)))
                    (session-dispatch session 'back '()))
                  (iota 25))
        (let ((rows (session-dispatch session 'visit-tree '())))
          (assert-true (> (length rows) 20)
            #:name "the visit tree writes more rows than a window may draw")
          (assert-equal #:expect '()
            #:got (conversation-events conversation "chrome.rows")
            #:name "dispatching alone sends nothing, because the echo may not be drawn")
          (session-publish-echo! session)
          (let* ((messages (conversation-events conversation "chrome.rows"))
                 (message (car messages))
                 (wire (vector->list (assoc-ref message "rows"))))
            (assert-length #:expect 1
              #:got messages
              #:name "one message carries the whole echo area")
            (assert-length #:expect 20
              #:got wire
              #:name "the window is sent the most rows it may draw")
            (assert-equal #:expect (car rows)
              #:got (car wire)
              #:name "a long report is sent from its beginning, not its end")
            (assert-equal #:expect (take rows 19)
              #:got (take wire 19)
              #:name "the first rows are the report's own, in its order")
            (assert-equal #:expect
              (format #f
                      "~a more rows not shown; a windowless session prints all of them"
                      (- (length rows) 19))
              #:got (list-ref wire 19)
              #:name "and the last row says exactly how many are not sent"))
          (session-publish-echo! session)
          (assert-length #:expect 1
            #:got (conversation-events conversation "chrome.rows")
            #:name "the same rows again send nothing, so a repaint is not a message"))))

    (test "M3-06 a short echo area is sent whole and an empty one is no message"
      (let* ((pair (sending-session))
             (session (car pair))
             (sent (cdr pair)))
        (session-dispatch session 'toggle-which-key '())
        (assert-true (and (pair? (session-echo session))
                       (<= (length (session-echo session)) 20))
          #:name "the which-key sentence is a short report")
        (session-publish-echo! session)
        (let* ((message (car (sent-chrome-rows sent)))
               (wire (vector->list (assoc-ref message "rows"))))
          (assert-equal #:expect (session-echo session)
            #:got wire
            #:name "a short report is sent row for row, with no marker"))
        (clear-session-echo! session)
        (session-publish-echo! session)
        (assert-length #:expect 1
          #:got (sent-chrome-rows sent)
          #:name "clearing the echo sends nothing; the window keeps the last message")))

    (test "M3-06 a face description with a blank line and a long row is still wire-ready"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (defface (session-faces session) 'two-paragraph
          (string-append "One line.\n\nSecond paragraph. "
                         (make-string 4500 #\a))
          #:class "anansi-two-paragraph"
          #:light '((:foreground . "black"))
          #:dark '((:foreground . "white")))
        (call-interactively session 'describe-face)
        (session-prompt-input! session "text" "two-paragraph")
        (session-submit-prompt! session)
        (let* ((buffer (find (lambda (candidate)
                               (equal? (buffer-url candidate) "anansi:face"))
                             (session-buffers session)))
               (page (and buffer (buffer-page-url buffer))))
          (assert-true (and page (string-prefix? "data:text/html" page) #t)
            #:name "the description is an internal page the engine can load")
          (assert-true (and page (<= (string-length page) 8192) #t)
            #:name "a long description is abbreviated so the URL fits the protocol")
          (assert-equal #:expect page
            #:got (last-request-url conversation "view.command")
            #:name "and the page the buffer holds is the one the host was told to open"))))

    (test "M3-06 a session with no host publishes its echo rows and sends nothing"
      (let* ((session (quiet-session)))
        (session-dispatch session 'toggle-which-key '())
        (assert-true (pair? (session-echo session))
          #:name "the command still leaves its sentence in the echo area")
        (session-publish-echo! session)
        (assert-equal #:expect (session-echo session)
          #:got (session-echo-rows session)
          #:name "publishing without a send keeps the rows where a caller reads them")))))

;; ====== The policy bundle's reload report (M3-06) ======

;; The number of ROWS that are exactly SENTENCE, so a test can say "the first
;; reload added one and the second added none" without the first row hiding the
;; second run's silence.
(define (row-count rows sentence)
  (length (filter (lambda (row) (string=? row sentence)) rows)))

(define policy-reload-suite
  (suite "policy reload"
    (test "the policy bundle reaches the host as policy.set (M6-01)"
      (let* ((recorded (make-requests))
             (session (make-session #:request (recording-request recorded)
                                    #:close (lambda () #t))))
        (session-publish-policy! session)
        (let* ((requests (filter (lambda (request)
                                   (equal? "policy.set" (car request)))
                                 (recorded-requests recorded)))
               (params (and (pair? requests) (cdr (car requests)))))
          (assert-length #:expect 1 #:got requests
            #:name "the bundle is one policy.set request")
          (assert-equal #:expect 3 #:got (assoc-ref params "version")
            #:name "it carries the bundle's version")
          (assert-true (vector? (assoc-ref params "intercept"))
            #:name "and its intercept rules, which are the blocklist's wire form")
          (assert-true (vector? (assoc-ref params "content"))
            #:name "with the rest of the eight sections"))))

    (test "M6-01 a mode that compiles rules republishes the bundle when enabled"
      (let* ((recorded (make-requests))
             (session (make-session #:request (recording-request recorded)
                                    #:close (lambda () #t)
                                    #:send (lambda (message) #t)))
             (registry (session-modes session)))
        (define-mode registry 'blocker
                     "Block one host."
                     #:intercept (lambda (session buffer mode)
                                   (list (list (cons "action" "block")
                                               (cons "pattern" "ads.example.com")))))
        (enable-mode session 'blocker #:grant #t)
        (let* ((requests (filter (lambda (request)
                                   (equal? "policy.set" (car request)))
                                 (recorded-requests recorded)))
               (params (and (pair? requests) (cdr (car requests))))
               (rules (and params (assoc-ref params "intercept"))))
          (assert-length #:expect 1 #:got requests
            #:name "enabling the mode sends one more policy.set")
          (assert-equal #:expect "ads.example.com"
            #:got (assoc-ref (vector-ref rules 0) "pattern")
            #:name "and the new rule is in the bundle the host receives"))))

    (test "M6-05 a mode that compiles only content still republishes the bundle"
      (let* ((recorded (make-requests))
             (session (make-session #:request (recording-request recorded)
                                    #:close (lambda () #t)
                                    #:send (lambda (message) #t)))
             (registry (session-modes session)))
        (define-mode registry 'quiet
                     "Give the page a quiet sheet."
                     #:content (lambda (session buffer mode)
                                 (list (list (cons "kind" "css")
                                             (cons "text" "body { color: #222; }")))))
        (enable-mode session 'quiet #:grant #t)
        (let* ((requests (filter (lambda (request)
                                   (equal? "policy.set" (car request)))
                                 (recorded-requests recorded)))
               (params (and (pair? requests) (cdr (car requests))))
               (rules (and params (assoc-ref params "content"))))
          (assert-length #:expect 1 #:got requests
            #:name "enabling a content mode sends the bundle, although it blocks nothing")
          (assert-equal #:expect "body { color: #222; }"
            #:got (assoc-ref (vector-ref rules 0) "text")
            #:name "and the new sheet is in the bundle the host receives"))))

    (test "M-3-06 a reload reports the policy sections it changed"
      (call-with-config-file
       "(anansi! 'theme 'light)\n"
       (lambda (path)
         (let ((session (reloading-session path)))
           (write-text path "(anansi! 'theme 'dark)\n")
           (session-reload-config! session)
           (assert-equal #:expect 1
             #:got (row-count (session-messages session)
                              "policy changed: chrome")
             #:name "a theme change is one row naming the chrome section")
           (session-reload-config! session)
           (assert-equal #:expect 1
             #:got (row-count (session-messages session)
                              "policy changed: chrome")
             #:name "a reload that changed nothing adds no policy row")))))))

;; The `chrome.mode-line' events SENT recorded, oldest first.
(define (sent-mode-lines sent)
  (filter (lambda (message)
            (equal? (assoc-ref message "event") "chrome.mode-line"))
          (sent-events sent)))

;; A mode line message's spans, as `(role text)` lists, in drawing order.
(define (mode-line-row message)
  (map (lambda (span)
         (list (assoc-ref span "role") (assoc-ref span "text")))
       (vector->list (assoc-ref message "spans"))))

(define mode-line-suite
  (suite
    "the window's mode line is the core's (ADR-051)"

    (test "a session publishes its mode line once, and only when a span changed"
      (let* ((recorder (sending-session))
             (session (car recorder))
             (sent (cdr recorder)))
        (assert-equal #:expect '(("mode" "b1") ("load" "unloaded")
                                 ("title" "") ("url" "anansi:start"))
          #:got (mode-line-row (session-mode-line-message session))
          #:name "the row is the buffer's name, load state, title and address")
        (session-publish-mode-line! session)
        (assert-length #:expect 0
          #:got (sent-mode-lines sent)
          #:name "a row the handshake already carried is not sent again")
        (note-title! session (session-buffer session) "Example Domain")
        (session-publish-mode-line! session)
        (assert-length #:expect 1
          #:got (sent-mode-lines sent)
          #:name "a title the page reported is one message")
        (assert-equal #:expect '(("mode" "b1") ("load" "unloaded")
                                 ("title" "Example Domain") ("url" "anansi:start"))
          #:got (mode-line-row (car (sent-mode-lines sent)))
          #:name "and the span that changed is the title's")
        (session-publish-mode-line! session)
        (assert-length #:expect 1
          #:got (sent-mode-lines sent)
          #:name "publishing the same row again sends nothing")
        (session-dispatch session 'insert-mode '())
        (session-publish-mode-line! session)
        (assert-length #:expect 2
          #:got (sent-mode-lines sent)
          #:name "and the key mode is a change a window is told about")))

    (test "the window's title is the core's, beside the mode line's spans (ADR-095)"
      (let* ((recorder (sending-session))
             (session (car recorder))
             (sent (cdr recorder)))
        (assert-equal #:expect "anansi"
          #:got (assoc-ref (session-mode-line-message session) "title")
          #:name "a start page names the browser alone")
        (note-title! session (session-buffer session) "GNU Guile")
        (session-publish-mode-line! session)
        (assert-length #:expect 1
          #:got (sent-mode-lines sent)
          #:name "a title change is one mode-line message")
        (assert-equal #:expect "GNU Guile — anansi"
          #:got (assoc-ref (car (sent-mode-lines sent)) "title")
          #:name "and the window's title follows the focused page's title")
        (note-title! session (session-buffer session) "   ")
        (assert-equal #:expect "anansi"
          #:got (session-window-title session)
          #:name "a blank title names the browser alone, not an empty page")
        (note-title! session (session-buffer session) "Tabs")
        (session-publish-mode-line! session)
        (assert-length #:expect 2
          #:got (sent-mode-lines sent)
          #:name "and a second page is a second message")))

    (test "the key mode is a span of the session's, and normal is the one it hides"
      (let ((session (quiet-session)))
        (assert-equal #:expect '(mode load title url)
          #:got (map car (session-mode-line session))
          #:name "a normal session's row starts with the buffer, not with a key mode")
        (session-dispatch session 'insert-mode '())
        (assert-equal #:expect '(mode mode load title url)
          #:got (map car (session-mode-line session))
          #:name "an insert session says so in front of the buffer's own spans")
        (assert-equal #:expect '(mode . "insert")
          #:got (car (session-mode-line session))
          #:name "with the mode the keyboard is in, by name")
        (session-dispatch session 'normal-mode '())
        (assert-equal #:expect '(mode . "b1")
          #:got (car (session-mode-line session))
          #:name "and normal is the one mode a row does not need to say")))

    (test "an event that changed nothing visible publishes nothing"
      (let* ((recorder (sending-session))
             (session (car recorder))
             (sent (cdr recorder)))
        (session-publish-mode-line! session)
        (let ((before (length (sent-mode-lines sent))))
          ;; The prompt's input is the event that reaches the loop most often while
          ;; nothing visible changed; it may not redraw the line.
          (session-prompt-input! session "text" "x")
          (session-publish-mode-line! session)
          (assert-equal #:expect before
            #:got (length (sent-mode-lines sent))
            #:name "typing into no prompt leaves the mode line where it was"))))))

;; ====== The tab tree (M2-08) ======

(define tab-tree-suite
  (suite "the tab tree: groups, collapse, switch, re-parent and subtree reopen"
    (test "tab-group, rename, collapse and tab-switch work on the tree"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (let* ((tab-b (workspace-active-tab workspace))
               (tid (tab-id tab-b)))
          (assert-true (and (session-dispatch session 'tab-group '()) #t)
            #:name "tab-group opens its name prompt")
          (session-prompt-input! session "text" "Work")
          (session-prompt-input! session "key" "RET")
          (let* ((group (car (workspace-groups workspace)))
                 (gid (tab-group-id group)))
            (assert-equal #:expect "Work"
              #:got (tab-group-name group)
              #:name "the group takes the typed name")
            (assert-equal #:expect "blue"
              #:got (tab-group-color group)
              #:name "the first group takes the first palette colour")
            (assert-equal #:expect 1
              #:got (tab-group-parent group)
              #:name "the group sits where the tab hung before")
            (assert-equal #:expect gid
              #:got (tab-parent tab-b)
              #:name "the tab becomes a child of the group")
            (assert-equal #:expect 1
              #:got (workspace-group-count workspace)
              #:name "the workspace counts one group")
            (assert-equal #:expect '(0 1 2)
              #:got (list (workspace-node-depth workspace
                                                 (workspace-node workspace 1))
                          (workspace-node-depth workspace group)
                          (workspace-node-depth workspace tab-b))
              #:name "the tree depths say tab, group, tab")
            (let* ((rows (workspace-strip workspace))
                   (group-row (find (lambda (row)
                                      (eqv? (strip-row-tab-id row) gid))
                                    rows))
                   (tab-row (find (lambda (row)
                                    (eqv? (strip-row-tab-id row) tid))
                                  rows)))
              (assert-equal #:expect 'group
                #:got (strip-row-kind group-row)
                #:name "the strip carries a group row")
              (assert-equal #:expect "Work"
                #:got (strip-row-title group-row)
                #:name "with the group's name as its title")
              (assert-equal #:expect "blue"
                #:got (strip-row-color group-row)
                #:name "and the group's colour")
              (assert-true (strip-row-has-children? group-row)
                #:name "the group row says it has children")
              (assert-false (strip-row-collapsed? group-row)
                #:name "and starts expanded")
              (assert-equal #:expect gid
                #:got (strip-row-group-id tab-row)
                #:name "the tab row names its enclosing group")
              (assert-equal #:expect "Work"
                #:got (strip-row-group-name tab-row)
                #:name "and the group's name")
              (assert-equal #:expect "blue"
                #:got (strip-row-group-color tab-row)
                #:name "and the group's colour"))
            ;; Rename the tab and then the group through their prompts.
            (session-dispatch session 'tab-rename '())
            (session-prompt-input! session "text" "Inbox")
            (session-prompt-input! session "key" "RET")
            (assert-equal #:expect "Inbox"
              #:got (tab-title tab-b)
              #:name "tab-rename gives the tab a custom title")
            (assert-equal #:expect "Inbox"
              #:got (tab-name tab-b)
              #:name "and stores it on the tab")
            (session-dispatch session 'tab-group-rename '())
            (session-prompt-input! session "text" "Projects")
            (session-prompt-input! session "key" "RET")
            (assert-equal #:expect "Projects"
              #:got (tab-group-name group)
              #:name "tab-group-rename renames the nearest group")
            (assert-equal #:expect "blue"
              #:got (tab-group-color group)
              #:name "and keeps the group's colour")
            ;; Collapse the group with a strip click; the active hidden tab stays active.
            (forget-sent! conversation)
            (tab-click! session gid "collapse")
            (assert-true (tab-group-collapsed? group)
              #:name "a collapse click folds the group")
            (assert-equal #:expect '((1))
              #:got (list (map tab-id (workspace-visible-tabs workspace)))
              #:name "the collapsed group hides its tab from the visible strip")
            (assert-equal #:expect 2
              #:got (workspace-tab-count workspace)
              #:name "while the workspace still holds both tabs")
            (assert-length #:expect 1
              #:got (conversation-events conversation "tab.strip")
              #:name "the collapse publishes one strip")
            ;; tab-switch lists every tab, including the hidden one, and reveals it.
            (let ((prompt (session-dispatch session 'tab-switch '())))
              (assert-equal #:expect "Switch to tab"
                #:got (prompt-title prompt)
                #:name "tab-switch opens its prompt")
              (let ((row (find (lambda (row)
                                 (equal? (prompt-row-id row)
                                         (number->string tid)))
                               (prompt-rows prompt))))
                (assert-true (and row #t)
                  #:name "the hidden tab is offered")
                (assert-equal #:expect "under https://a.example/, in group Projects"
                  #:got (prompt-row-detail row)
                  #:name "with where it sits in the tree"))
              (session-submit-prompt! session
                                      #:row-id (number->string tid)))
            (assert-equal #:expect tid
              #:got (tab-id (workspace-active-tab workspace))
              #:name "choosing the row makes that tab active")
            (assert-false (tab-group-collapsed? group)
              #:name "and reveals the collapsed group")
            (assert-equal #:expect '(1 2)
              #:got (map tab-id (workspace-visible-tabs workspace))
              #:name "so the tab is visible in the strip again")))))

    (test "tab-reparent and a strip drag move a branch to a new parent and order"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (session-dispatch session 'tab-new (list "https://c.example/"))
        (let* ((tabs (workspace-tabs workspace))
               (tab1 (first tabs))
               (tab2 (second tabs))
               (tab3 (third tabs))
               (id1 (tab-id tab1))
               (id2 (tab-id tab2))
               (id3 (tab-id tab3)))
          (assert-equal #:expect id2
            #:got (tab-parent tab3)
            #:name "the newest tab starts under the middle tab")
          ;; Keyboard equivalent: tab-reparent prompt offers top level and other nodes.
          (let ((prompt (session-dispatch session 'tab-reparent '())))
            (assert-equal #:expect "Move active tab under:"
              #:got (prompt-title prompt)
              #:name "tab-reparent opens its prompt")
            (assert-false (find (lambda (row)
                                  (equal? (prompt-row-id row) (number->string id3)))
                                (prompt-rows prompt))
              #:name "the active tab's own branch is not offered")
            (assert-true (and (find (lambda (row)
                                      (equal? (prompt-row-id row) "root"))
                                    (prompt-rows prompt))
                              #t)
              #:name "the top level is offered")
            (session-submit-prompt! session #:row-id (number->string id1)))
          (assert-equal #:expect id1
            #:got (tab-parent tab3)
            #:name "choosing a row makes the tab a child of that node")
          ;; Drag tab 3 before tab 2 among tab 1's children.
          (tab-click! session id3 "move" #:target id2 #:placement "before")
          (assert-equal #:expect (list id1 id3 id2)
            #:got (map tab-id (workspace-visible-tabs workspace))
            #:name "a drag before a sibling reorders the branch")
          ;; Drag tab 2 to the top-level end.
          (tab-click! session id2 "move" #:target #f #:placement "after")
          (assert-equal #:expect #f
            #:got (tab-parent tab2)
            #:name "a drag with no target makes the tab a root")
          (assert-equal #:expect (list id1 id3 id2)
            #:got (map tab-id (workspace-visible-tabs workspace))
            #:name "the root run keeps the dragged tab in tree order")
          ;; A drag onto a group puts the tab inside it.
          (session-dispatch session 'tab-new (list "https://d.example/"))
          (let* ((active (workspace-active-tab workspace))
                 (dragged-id (tab-id active)))
            (session-dispatch session 'tab-group '())
            (session-prompt-input! session "text" "Work")
            (session-prompt-input! session "key" "RET")
            (let ((gid (tab-group-id (car (workspace-groups workspace)))))
              (tab-click! session dragged-id "move"
                          #:target gid #:placement "into")
              (assert-equal #:expect gid
                #:got (tab-parent active)
                #:name "a drag into a group makes the tab its child"))))))

    (test "closing a branch with confirmation and reopening restores the group"
      (call-with-config-file
       "(anansi! 'tab-close-subtree-confirm #t)\n"
       (lambda (path)
         (let* ((conversation (make-conversation))
                (session (conversation-session conversation
                                               #:config (load-config-file path)
                                               #:config-file path))
                (workspace (session-workspace session)))
           (session-dispatch session 'open-url (list "https://a.example/"))
           (session-dispatch session 'tab-new (list "https://b.example/"))
           (let* ((tab-b (workspace-active-tab workspace))
                  (tid (tab-id tab-b)))
             (session-dispatch session 'tab-group '())
             (session-prompt-input! session "text" "Work")
             (session-prompt-input! session "key" "RET")
             (session-dispatch session 'tab-rename '())
             (session-prompt-input! session "text" "Inbox")
             (session-prompt-input! session "key" "RET")
             (let* ((group (car (workspace-groups workspace)))
                    (gid (tab-group-id group)))
               (tab-click! session gid "collapse")
               ;; Close the collapsed group: confirmation is on and it has a child.
               (let ((prompt (tab-click! session gid "close")))
                 (assert-true (and prompt #t)
                   #:name "closing a branch prompts when the configuration asks")
                 (assert-matches #:pattern (make-regexp "Close 1 tab\\?")
                   #:got (prompt-title prompt)
                   #:name "the question names how many tabs the branch holds")
                 (assert-equal #:expect (list "close-subtree" "cancel-subtree")
                   #:got (map prompt-row-id (prompt-rows prompt))
                   #:name "the prompt offers close and cancel")
                 (session-submit-prompt! session #:row-id "cancel-subtree"))
               (assert-equal #:expect 2
                 #:got (workspace-tab-count workspace)
                 #:name "cancel leaves both tabs open")
               (assert-equal #:expect 1
                 #:got (workspace-group-count workspace)
                 #:name "and leaves the group in place")
               (let ((prompt (tab-click! session gid "close")))
                 (assert-true (and prompt #t)
                   #:name "the close click asks again")
                 (forget-sent! conversation)
                 (session-submit-prompt! session #:row-id "close-subtree"))
               (assert-equal #:expect 1
                 #:got (workspace-tab-count workspace)
                 #:name "confirmed close closes the group and its tab")
               (assert-equal #:expect 0
                 #:got (workspace-group-count workspace)
                 #:name "the group row is gone")
               (assert-true (and (find (lambda (message)
                                         (and (equal? "view.destroy" (car message))
                                              (equal? "v2" (assoc-ref (cdr message)
                                                                      "view"))))
                                       (conversation-requests conversation))
                                 #t)
                 #:name "the closed branch's view is destroyed")
               ;; Reopen restores the group, custom name, collapse and active tab.
               (session-dispatch session 'tab-reopen '())
               (assert-equal #:expect 2
                 #:got (workspace-tab-count workspace)
                 #:name "reopen brings the whole branch back")
               (let ((restored (car (workspace-groups workspace))))
                 (assert-true (and restored #t)
                   #:name "with its group")
                 (assert-equal #:expect "Work"
                   #:got (tab-group-name restored)
                   #:name "the group's name comes back")
                 (assert-equal #:expect "blue"
                   #:got (tab-group-color restored)
                   #:name "the group's colour comes back")
                 (assert-true (tab-group-collapsed? restored)
                   #:name "the group's collapsed state comes back")
                 (let ((reopened (workspace-active-tab workspace)))
                   (assert-equal #:expect "Inbox"
                     #:got (tab-title reopened)
                     #:name "the tab's custom name comes back")
                   (assert-equal #:expect (tab-group-id restored)
                     #:got (tab-parent reopened)
                     #:name "the tab is still the group's child")
                   (assert-equal #:expect (tab-id reopened)
                     #:got (tab-id (workspace-active-tab workspace))
                     #:name "and the branch's active tab is active again")))))))))

    (test "tab-reopen builds the branch lazily and resumes only its active tab"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (session-dispatch session 'tab-new (list "https://c.example/"))
        (session-dispatch session 'tab-previous '())
        (session-dispatch session 'tab-close '())
        (forget-requests! conversation)
        (session-dispatch session 'tab-reopen '())
        (assert-equal #:expect 1
          #:got (length (filter (lambda (request)
                                  (equal? "view.create" (car request)))
                                (conversation-requests conversation)))
          #:name "reopen creates one view, for the active tab only")
        (let* ((reopened (workspace-active-tab workspace))
               (child (find (lambda (tab)
                              (eqv? (tab-parent tab) (tab-id reopened)))
                            (workspace-tabs workspace))))
          (assert-equal #:expect 3
            #:got (workspace-tab-count workspace)
            #:name "the whole branch is back")
          (assert-equal #:expect "https://b.example/"
            #:got (buffer-url (session-buffer session))
            #:name "the branch's active tab is active and loaded")
          (assert-true (and child #t)
            #:name "the child tab is back too")
          (assert-equal #:expect 'unloaded
            #:got (tab-lifecycle child)
            #:name "the child comes back unloaded")
          (forget-requests! conversation)
          (session-dispatch session 'tab-next '())
          (assert-equal #:expect 1
            #:got (length (filter (lambda (request)
                                    (equal? "view.create" (car request)))
                                  (conversation-requests conversation)))
            #:name "activating the child creates its view then")
          (assert-equal #:expect 'live
            #:got (tab-lifecycle child)
            #:name "and resumes it"))))

    (test "tab-reopen appends when the remembered sibling moved under another parent"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation
                                            #:open-new-tab-policy 'sibling))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (session-dispatch session 'tab-new (list "https://c.example/"))
        (session-dispatch session 'tab-previous '())
        (session-dispatch session 'tab-close '())
        (session-dispatch session 'tab-next '())
        (session-dispatch session 'tab-group '())
        (session-prompt-input! session "text" "Moved")
        (session-prompt-input! session "key" "RET")
        (let ((reopened (session-dispatch session 'tab-reopen '())))
          (assert-equal #:expect #f
            #:got (tab-parent reopened)
            #:name "the reopened root returns to the top level")
          (assert-equal #:expect (tab-id reopened)
            #:got (tab-id (last (workspace-tabs workspace)))
            #:name "at the end of the root run because the old sibling moved"))))

    (test "closing the last visible tab survives to a hidden tab and reveals it"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation
                                            #:open-new-tab-policy 'sibling))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (let ((hidden (workspace-active-tab workspace)))
          (session-dispatch session 'tab-group '())
          (session-prompt-input! session "text" "Hidden")
          (session-prompt-input! session "key" "RET")
          (session-dispatch session 'tab-toggle-collapse '())
          (session-dispatch session 'tab-previous '())
          (let ((group (car (workspace-groups workspace))))
            (session-dispatch session 'tab-close '())
            (assert-equal #:expect 1
              #:got (workspace-tab-count workspace)
              #:name "the visible root closes")
            (assert-equal #:expect (tab-id hidden)
              #:got (tab-id (workspace-active-tab workspace))
              #:name "the hidden tab becomes active instead of crashing")
            (assert-false (tab-group-collapsed? group)
              #:name "and its collapsed group is revealed")
            (assert-equal #:expect (list (tab-id hidden))
              #:got (map tab-id (workspace-visible-tabs workspace))
              #:name "so the surviving tab is visible in the strip")))))

    (test "a drag after the immediate predecessor is a clean no-op"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation
                                            #:open-new-tab-policy 'sibling))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (session-dispatch session 'tab-new (list "https://c.example/"))
        (let ((ids (map tab-id (workspace-tabs workspace))))
          (tab-click! session (second ids) "move"
                      #:target (first ids) #:placement "after")
          (assert-equal #:expect ids
            #:got (map tab-id (workspace-tabs workspace))
            #:name "dropping a row after its immediate predecessor changes nothing")
          (tab-click! session (second ids) "move"
                      #:target (second ids) #:placement "before")
          (assert-equal #:expect ids
            #:got (map tab-id (workspace-tabs workspace))
            #:name "dropping a row on itself changes nothing"))))

    (test "an empty group is pruned on move and returns with a reopened last tab"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (session-dispatch session 'tab-group '())
        (session-prompt-input! session "text" "First")
        (session-prompt-input! session "key" "RET")
        (assert-equal #:expect 1
          #:got (workspace-group-count workspace)
          #:name "the group starts around the active tab")
        (session-dispatch session 'tab-reparent '())
        (session-submit-prompt! session #:row-id "root")
        (assert-equal #:expect 0
          #:got (workspace-group-count workspace)
          #:name "moving the only tab out prunes the empty group")
        (session-dispatch session 'tab-group '())
        (session-prompt-input! session "text" "Again")
        (session-prompt-input! session "key" "RET")
        (session-dispatch session 'tab-close '())
        (assert-equal #:expect 0
          #:got (workspace-group-count workspace)
          #:name "closing the only tab prunes its empty group too")
        (session-dispatch session 'tab-reopen '())
        (let ((group (car (workspace-groups workspace)))
              (reopened (workspace-active-tab workspace)))
          (assert-equal #:expect 1
            #:got (workspace-group-count workspace)
            #:name "reopen brings the pruned group back with the tab")
          (assert-equal #:expect "Again"
            #:got (tab-group-name group)
            #:name "with its name")
          (assert-equal #:expect (tab-group-id group)
            #:got (tab-parent reopened)
            #:name "and the tab inside it"))))

    (test "a strip row's group id is an integer or the wire's null, never false"
      ;; The host decodes `group-id' as an integer or null and the IPC encoder
      ;; writes JSON `false' for `#f'.  A row outside a group whose id went out
      ;; as `#f' was a message the host refused -- and it disconnected the core
      ;; on the first strip a page's title touched.
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (let ((tab-a (workspace-active-tab workspace)))
          (session-dispatch session 'tab-new (list "https://b.example/"))
          (let ((tab-b (workspace-active-tab workspace)))
            (forget-sent! conversation)
            (session-dispatch session 'tab-group '())
            (session-prompt-input! session "text" "Work")
            (session-prompt-input! session "key" "RET")
            (let* ((group (car (workspace-groups workspace)))
                   (gid (tab-group-id group))
                   (message (car (conversation-events conversation "tab.strip")))
                   (rows (vector->list (assoc-ref message "tabs")))
                   (encoded (scm->json-string message))
                   (wire (vector->list
                          (assoc-ref (json->scm (open-input-string encoded))
                                     "tabs")))
                   (row-of (lambda (rows id)
                             (find (lambda (row)
                                     (eqv? (assoc-ref row "id") id))
                                   rows)))
                   (outside (row-of rows (tab-id tab-a)))
                   (inside (row-of rows (tab-id tab-b)))
                   (outside-wire (row-of wire (tab-id tab-a)))
                   (inside-wire (row-of wire (tab-id tab-b))))
              (assert-equal #:expect 'null
                #:got (assoc-ref outside "group-id")
                #:name "a row outside a group carries the symbol null")
              (assert-true (and (string-contains encoded "\"group-id\":null") #t)
                #:name "which the encoder writes as JSON null, not as false")
              (assert-equal #:expect gid
                #:got (assoc-ref inside "group-id")
                #:name "and a row inside a group names the group's id")
              (assert-equal #:expect 'null
                #:got (assoc-ref outside-wire "group-id")
                #:name "a JSON reader reads the absent group back as null")
              (assert-equal #:expect gid
                #:got (assoc-ref inside-wire "group-id")
                #:name "and the group's id as the integer it was sent as"))))))


))

;; ====== Privacy: permissions and certificate exceptions (M5) ======

;; A session with a real privacy file, and the file removed after.  The path is
;; per process, so two tests running in parallel do not share a store.
(define (call-with-privacy-session thunk)
  (let* ((path (format #f "~a/anansi-session-privacy-~a-~a.scm"
                       (temporary-directory) (getpid) (current-time)))
         (session (make-session
                   #:request (lambda (method parameters) #f)
                   #:close (lambda () #t)
                   #:privacy-file path)))
    (dynamic-wind*
     (lambda () #t)
     (lambda () (thunk session path))
     (lambda () (when (file-exists? path) (delete-file path))))))

(define %privacy-command-names
  '(permission-decision permissions permission-revoke
                        certificate-exceptions certificate-exception-add
                        certificate-exception-remove))

(define privacy-suite
  (suite
    "the session's privacy store (M5)"
    (test "a session starts with an empty store and no file unless its caller names one"
      (let ((session (quiet-session)))
        (assert-true (privacy-store? (session-privacy session))
          #:name "the store is a privacy store")
        (assert-equal #:expect #f
          #:got (session-privacy-path session)
          #:name "and a session with no file keeps its decisions in memory")))

    (test "a grant is written, read by the next session, and revoked"
      (call-with-privacy-session
       (lambda (session path)
         (session-permission-grant! session "https://a.example/" 'camera 'always)
         (assert-true (file-exists? path)
           #:name "an always decision writes the privacy file")
         (let ((next (make-session
                      #:request (lambda (method parameters) #f)
                      #:close (lambda () #t)
                      #:privacy-file path)))
           (assert-equal #:expect 'allow
             #:got (permission-answer! (session-privacy-for-writing next)
                                       "https://a.example/" 'camera)
             #:name "the next session reads the decision back"))
         (assert-true
           (session-permission-revoke! session "https://a.example/" 'camera)
           #:name "revoking removes the one decision")
         (assert-equal #:expect '()
           #:got (permission-entries (session-privacy session))
           #:name "and the store is empty afterwards"))))

    (test "a certificate exception is valid until it expires, then is removed"
      (let ((session (quiet-session))
            (now (current-time)))
        (session-certificate-exception-add! session "https://self.example/"
                                            (+ now 100))
        (assert-equal #:expect #t
          #:got (certificate-exception-valid? (session-privacy session)
                                              "https://self.example/" now)
          #:name "the exception accepts the origin before its deadline")
        (assert-equal #:expect #f
          #:got (certificate-exception-valid? (session-privacy session)
                                              "https://self.example/" (+ now 200))
          #:name "and refuses it after")
        (assert-true
          (session-certificate-exception-remove! session "https://self.example/")
          #:name "removing it takes the one exception away")
        (assert-equal #:expect #f
          #:got (certificate-exception-valid? (session-privacy session)
                                              "https://self.example/" now)
          #:name "and the origin is no longer excepted")))

    (test "a certificate exception must expire in the future"
      (let* ((session (quiet-session))
             (sentence
              (or (refusal-message
                   (lambda ()
                     (session-certificate-exception-add!
                      session "https://self.example/" 1)))
                "")))
        (assert-true (and (string-contains sentence "expire in the future") #t)
          #:name "a past expiry is refused before anything is saved")))

    (test "a permission command refuses a page with no origin"
      (let* ((session (quiet-session))
             (sentence
              (or (refusal-message
                   (lambda () (session-dispatch session 'permission-decision '())))
                "")))
        (assert-true (and (string-contains sentence
                                           "not on an http or https page")
                       #t)
          #:name "the start page has no origin to ask about")))

    (test "the six privacy commands take no argument and are in the registry"
      (let* ((session (quiet-session))
             (commands (command-registry-commands (session-registry session))))
        (assert-equal
          #:expect '(permission-decision permissions permission-revoke
                                         certificate-exceptions
                                         certificate-exception-add
                                         certificate-exception-remove)
          #:got (filter-map (lambda (command)
                              (and (memq (command-name command)
                                         %privacy-command-names)
                                (command-name command)))
                            commands)
          #:name "every privacy command is registered")))))

;; ====== the engine capability matrix's named refusals (M6-01) ======

;; Three engine operations -- an inspector, an accessibility export and a
;; permission handler -- have no adapter in this build, so each is a command that
;; asks the focused view's engine and refuses with the engine's own sentence when
;; the answer is `capability-missing' (README.md, the engine capability matrix).  These
;; properties
;; read the protocol for each one: what was sent, with which arguments, and what a
;; person was told when the engine said no.  The stored permission is the point of
;; the third: the record is kept whether or not the engine could apply it, so an
;; engine without the capability costs a sentence and not a decision.
;;
;; `session-permission-choose!' is the one procedure the permission prompt's six
;; rows call, and it is not in `(anansi session)'s export list, so the properties
;; that need it on its own reach it with `@@', the way this file already reaches
;; `context-menu-actions'.  One property also drives the two prompts
;; `permission-decision' opens, which is the route a person takes.

;; The `view.command' requests with COMMAND, oldest first, as
;; `(view . arguments)' pairs.  A named-refusal command is read by the view it was
;; addressed to and the arguments it sent, the way `proxy-requests' is read.
(define (view-command-requests conversation command)
  (filter-map (lambda (request)
                (and (equal? "view.command" (car request))
                  (equal? command (assoc-ref (cdr request) "command"))
                  (cons (assoc-ref (cdr request) "view")
                        (assoc-ref (cdr request) "arguments"))))
              (conversation-requests conversation)))

;; The subr a `command-error' names -- the command whose refusal it is -- or `#f'
;; when THUNK raised none.  `refusal-message' answers the sentence; the engine capability matrix
;; asks for a refusal by *name* as well, and the name is this.
(define (refusal-subr thunk)
  (catch 'command-error
         (lambda () (thunk) #f)
         (lambda (key subr message arguments data) subr)))

;; A session over the scripted host that records one command's `view.command' and
;; then refuses it with `capability-missing' and SENTENCE, which is what a real
;; engine without the capability answers.  The request is recorded *before* the
;; refusal, so a property can read both what was asked and what the answer cost.
;; The transport value is built here rather than through a socket because these
;; properties are about what a command does with a refusal, not how it arrives.
(define (view-refusing-session conversation command sentence)
  (let ((request (conversation-request conversation)))
    (make-session
     #:request (lambda (method parameters)
                 (if (and (equal? "view.command" method)
                       (equal? command (assoc-ref parameters "command")))
                   (begin
                     (vector-set! conversation 0
                                  (cons (cons method parameters)
                                        (vector-ref conversation 0)))
                     (throw 'ipc-error
                            (make-ipc-error 'capability-missing sentence command)))
                   (request method parameters)))
     #:close (lambda () #t)
     #:send (conversation-send conversation))))

;; A session over the scripted host that records one `view.command' and answers it
;; with ANSWER, the object a host that *has* the capability answers; every other
;; request is the recording host's.  The request is recorded before the answer for
;; the reason `view-refusing-session' records it before its refusal: a property
;; reads what was asked as well as what came back.
(define (view-answering-session conversation command answer)
  (let ((request (conversation-request conversation)))
    (make-session
     #:request (lambda (method parameters)
                 (if (and (equal? "view.command" method)
                       (equal? command (assoc-ref parameters "command")))
                   (begin
                     (vector-set! conversation 0
                                  (cons (cons method parameters)
                                        (vector-ref conversation 0)))
                     answer)
                   (request method parameters)))
     #:close (lambda () #t)
     #:send (conversation-send conversation))))

;; The permission choose path the prompt's six rows call, named once because it is
;; not exported and a property should say what it is doing rather than spell `@@'
;; at every step.
(define (choose-permission! session origin kind verdict duration)
  ((@@ (anansi session) session-permission-choose!)
   session origin kind verdict duration))

;; Select the row ID in PROMPT, so a property names the answer a person chose
;; instead of counting rows whose order is the core's.
(define (prompt-select-id! prompt id)
  (let ((index (list-index (lambda (row) (equal? id (prompt-row-id row)))
                           (prompt-rows prompt))))
    (unless index
      (error "the prompt offers no row named" id))
    (prompt-select! prompt index)))

(define capabilities-suite
  (suite
    "the engine capability matrix's named refusals (M6-01)"

    (test "M-6-01 devtools sends one view.command and says what it opened"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-dispatch session 'open-url (list %url))
        (forget-requests! conversation)
        (clear-session-echo! session)
        (let ((view (window-view (session-window session))))
          (session-dispatch session 'devtools '())
          (assert-equal #:expect (list (cons view '()))
            #:got (view-command-requests conversation "devtools")
            #:name "the focused view is told once, with no arguments")
          (assert-length #:expect 1
            #:got (conversation-commands conversation)
            #:name "and devtools sends no other view.command")
          (assert-equal #:expect (list "opened the page's inspector")
            #:got (session-echo session)
            #:name "the echo says the inspector was opened"))))

    (test "M-6-01 an engine without an inspector makes devtools refuse with its sentence"
      (let* ((conversation (make-conversation))
             (sentence "this engine exposes no inspector endpoint")
             (session (view-refusing-session conversation "devtools" sentence)))
        (session-dispatch session 'open-url (list %url))
        (forget-requests! conversation)
        (clear-session-echo! session)
        (assert-raises (lambda () (session-dispatch session 'devtools '()))
          #:on 'command-error
          #:name "the host's capability-missing is the command's own error")
        (let ((said (refusal-message
                     (lambda () (session-dispatch session 'devtools '())))))
          (assert-true (and (string? said) (string-contains said sentence) #t)
            #:name "the refusal repeats the host's sentence")
          (assert-eq #:expect 'devtools
            #:got (refusal-subr (lambda () (session-dispatch session 'devtools '())))
            #:name "and it is devtools's refusal, not a generic one")
          (assert-false (and (string? said)
                          (string-contains said "the focused window has no page view"))
            #:name "and not the sentence for a window with no view"))
        (assert-equal #:expect '()
          #:got (session-echo session)
          #:name "a refused devtools claims nothing was opened")))

    (test "M-6-01 devtools refuses by name when the focused window has no view"
      (let* ((session (quiet-session))
             (said (refusal-message
                    (lambda () (session-dispatch session 'devtools '())))))
        (assert-true (and (string? said)
                       (string-contains said "the focused window has no page view")
                       #t)
          #:name "the refusal is about the pane, and it says which command failed")
        (assert-eq #:expect 'devtools
          #:got (refusal-subr (lambda () (session-dispatch session 'devtools '())))
          #:name "the refusal names devtools")))

    (test "M-6-01 accessibility-tree sends one view.command and counts the tree"
      (let* ((conversation (make-conversation))
             (session (view-answering-session conversation
                                              "accessibility-tree"
                                              (list (cons "tree" "{}")))))
        (session-dispatch session 'open-url (list %url))
        (forget-requests! conversation)
        (clear-session-echo! session)
        (let ((view (window-view (session-window session))))
          (session-dispatch session 'accessibility-tree '())
          (assert-equal #:expect (list (cons view '()))
            #:got (view-command-requests conversation "accessibility-tree")
            #:name "the focused view is told once, with no arguments")
          (assert-length #:expect 1
            #:got (conversation-commands conversation)
            #:name "and accessibility-tree sends no other view.command")
          (assert-equal #:expect (list "the page's accessibility tree is 2 characters")
            #:got (session-echo session)
            #:name "the echo reports the tree the engine exported, in characters"))))

    (test "M-6-01 accessibility-tree says the tree is empty when it exports none"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-dispatch session 'open-url (list %url))
        (clear-session-echo! session)
        (session-dispatch session 'accessibility-tree '())
        (assert-equal #:expect (list "the page's accessibility tree is empty")
          #:got (session-echo session)
          #:name "an answer with no tree string is reported as empty, not as zero characters")))

    (test "M-6-01 an engine without an export makes accessibility-tree refuse with its sentence"
      (let* ((conversation (make-conversation))
             (sentence "this engine declares no accessibility export")
             (session (view-refusing-session conversation
                                             "accessibility-tree"
                                             sentence)))
        (session-dispatch session 'open-url (list %url))
        (forget-requests! conversation)
        (clear-session-echo! session)
        (let ((said (refusal-message
                     (lambda () (session-dispatch session 'accessibility-tree '())))))
          (assert-true (and (string? said) (string-contains said sentence) #t)
            #:name "the refusal repeats the host's sentence")
          (assert-eq #:expect 'accessibility-tree
            #:got (refusal-subr
                   (lambda () (session-dispatch session 'accessibility-tree '())))
            #:name "and it is accessibility-tree's refusal, not a generic one"))
        (assert-equal #:expect '()
          #:got (session-echo session)
          #:name "a refused export says nothing about a tree")))

    (test "M-6-01 a stored decision is offered to the focused view, and a refusal keeps it"
      (let* ((conversation (make-conversation))
             (origin "https://example.org")
             (sentence "this engine has no permission handler")
             (session (view-refusing-session conversation "permission" sentence)))
        (session-dispatch session 'open-url (list %url))
        (forget-requests! conversation)
        (clear-session-echo! session)
        (let* ((view (window-view (session-window session)))
               (decision (choose-permission! session origin 'camera 'allow 'always)))
          (assert-equal #:expect 'allow
            #:got (permission-verdict decision)
            #:name "the choose answers the decision it stored")
          (let ((entries (permission-entries (session-privacy-for-writing session))))
            (assert-length #:expect 1
              #:got entries
              #:name "the store holds one decision although the engine refused it")
            (assert-equal #:expect (list origin 'camera 'allow 'always)
              #:got (list (permission-origin (car entries))
                          (permission-kind (car entries))
                          (permission-verdict (car entries))
                          (permission-duration (car entries)))
              #:name "with the canonical origin, the kind, the verdict and the duration"))
          (assert-equal #:expect (list (cons view (list (cons "origin" origin)
                                                        (cons "kind" "camera")
                                                        (cons "verdict" "allow"))))
            #:got (view-command-requests conversation "permission")
            #:name "the engine is offered the decision once, as protocol data")
          (let ((rows (session-echo session)))
            (assert-true
              (and (find (lambda (row)
                           (string-contains
                            row
                            (string-append "the camera decision for " origin
                                           " is remembered, but this engine cannot apply it")))
                         rows)
                #t)
              #:name "the echo says the decision is remembered whatever the engine said")
            (assert-true (and (find (lambda (row) (string-contains row sentence)) rows) #t)
              #:name "and repeats the host's sentence after the colon")
            (assert-true
              (and (find (lambda (row)
                           (string-contains row "cannot apply it"))
                         (session-messages session))
                #t)
              #:name "*Messages* keeps the sentence, so it can be read again")))))

    (test "M-6-01 the permission prompt stores the answer and offers it to the engine"
      (let* ((conversation (make-conversation))
             (sentence "this engine has no permission handler")
             (session (view-refusing-session conversation "permission" sentence)))
        (session-dispatch session 'open-url (list %url))
        (forget-requests! conversation)
        (clear-session-echo! session)
        (session-dispatch session 'permission-decision '())
        (prompt-select-id! (session-prompt-buffer session) "camera")
        (prompt-run! (session-prompt-buffer session))
        (prompt-select-id! (session-prompt-buffer session) "allow-always")
        (let ((results (prompt-run! (session-prompt-buffer session))))
          (assert-equal #:expect 'allow
            #:got (permission-verdict (car results))
            #:name "the duration row that was run chose the verdict the store holds")
          (assert-length #:expect 1
            #:got (permission-entries (session-privacy-for-writing session))
            #:name "the decision the prompt ran is in the store")
          (assert-equal #:expect (list (cons (window-view (session-window session))
                                             (list (cons "origin" "https://example.org")
                                                   (cons "kind" "camera")
                                                   (cons "verdict" "allow"))))
            #:got (view-command-requests conversation "permission")
            #:name "the page's canonical origin, the kind and the verdict reach the engine")
          (assert-true
            (and (find (lambda (row)
                         (string-contains
                          row
                          "but this engine cannot apply it"))
                       (session-echo session))
              #t)
            #:name "and an engine that cannot apply it costs the sentence, not the decision"))))

    (test "M-6-01 with no view the decision is stored and nothing is asked"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (origin "https://example.org"))
        (assert-false (window-view (session-window session))
          #:name "a fresh session shows the start page, which has no view")
        (let ((decision (choose-permission! session origin 'microphone 'deny 'session)))
          (assert-equal #:expect 'deny
            #:got (permission-verdict decision)
            #:name "the denial is the decision the store returned")
          (assert-equal #:expect 'deny
            #:got (permission-verdict
                   (permission-entry (session-privacy-for-writing session)
                                     origin
                                     'microphone))
            #:name "and it is in the store")
          (assert-equal #:expect '()
            #:got (conversation-requests conversation)
            #:name "no request reached the host, so no view.command was sent")
          (assert-false
            (and (find (lambda (row) (string-contains row "cannot apply it"))
                       (session-echo session))
              #t)
            #:name "and nothing is said about an engine nobody asked"))))

    (test "M-6-01c a stored decision answers a page's request without a prompt"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-dispatch session 'open-url (list %url))
        (let ((view (window-view (session-window session)))
              (origin "https://example.org"))
          (session-permission-grant! session origin 'notifications 'session)
          (forget-sent! conversation)
          (let ((answer (session-permission-request!
                         session view "https://Example.ORG:443/path" "notifications")))
            (assert-equal #:expect 'allow
              #:got answer
              #:name "the stored session verdict answers the request")
            (assert-false (session-prompt-buffer session)
              #:name "no prompt is opened for a stored decision")
            (let ((decisions (conversation-events conversation "view.permission-decision")))
              (assert-length #:expect 1
                #:got decisions
                #:name "one decision event is sent")
              (assert-equal #:expect (list view origin "notifications" "allow")
                #:got (list (assoc-ref (car decisions) "view")
                            (assoc-ref (car decisions) "origin")
                            (assoc-ref (car decisions) "kind")
                            (assoc-ref (car decisions) "verdict"))
                #:name "with the canonical origin, kind and verdict for the requesting view")))
          (forget-sent! conversation)
          (session-permission-request! session view origin "notifications")
          (assert-false (session-prompt-buffer session)
            #:name "the second request uses the stored decision without a prompt again")
          (assert-length #:expect 1
            #:got (conversation-events conversation "view.permission-decision")
            #:name "and sends it once more")
          (session-permission-grant! session origin 'camera 'always)
          (session-permission-grant! session origin 'microphone 'always)
          (session-permission-deny! session origin 'notifications 'always)
          (forget-sent! conversation)
          (session-permission-request! session view origin "geolocation")
          (assert-true (prompt? (session-prompt-buffer session))
            #:name "a kind with no decision opens the prompt")
          (assert-length #:expect 6
            #:got (prompt-rows (session-prompt-buffer session))
            #:name "with the six duration rows only")
          (assert-false
            (and (find (lambda (row) (equal? (prompt-row-id row) "revoke"))
                       (prompt-rows (session-prompt-buffer session)))
              #t)
            #:name "and no revoke row")
          (session-close-prompt! session)
          (session-permission-grant! session origin 'geolocation 'once)
          (forget-sent! conversation)
          (session-permission-request! session view origin "geolocation")
          (assert-false (session-prompt-buffer session)
            #:name "a once decision answers without a prompt")
          (assert-length #:expect 1
            #:got (conversation-events conversation "view.permission-decision")
            #:name "the once decision was sent once")
          (session-permission-request! session view origin "geolocation")
          (assert-true (prompt? (session-prompt-buffer session))
            #:name "and is consumed, so the next request asks again"))))

    (test "M-6-01c a page's prompt sends its choice to the requesting view"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-dispatch session 'open-url (list %url))
        (let ((view (window-view (session-window session))))
          (forget-sent! conversation)
          (let ((prompt (session-permission-request!
                         session view "https://example.org/" "camera")))
            (assert-eq #:expect prompt
              #:got (session-prompt-buffer session)
              #:name "the request opened the duration prompt")
            (prompt-select-id! prompt "allow-session")
            (session-submit-prompt! session)
            (assert-false (session-prompt-buffer session)
              #:name "choosing a row closes the prompt")
            (let ((decisions (conversation-events conversation "view.permission-decision")))
              (assert-length #:expect 1
                #:got decisions
                #:name "exactly one decision event is sent, not a second denial on close")
              (assert-equal #:expect (list view "https://example.org" "camera" "allow")
                #:got (list (assoc-ref (car decisions) "view")
                            (assoc-ref (car decisions) "origin")
                            (assoc-ref (car decisions) "kind")
                            (assoc-ref (car decisions) "verdict"))
                #:name "the page's view receives the chosen allow"))
            (assert-equal #:expect 'allow
              #:got (permission-answer! (session-privacy-for-writing session)
                                        "https://example.org" 'camera)
              #:name "and the session decision is stored"))
          (forget-sent! conversation)
          (session-permission-request! session view "https://example.org" "camera")
          (assert-false (session-prompt-buffer session)
            #:name "the second request is answered from the session store without a prompt")
          (assert-length #:expect 1
            #:got (conversation-events conversation "view.permission-decision")
            #:name "and gets the stored allow"))))

    (test "M-6-01c closing or replacing a page prompt denies the held request"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-dispatch session 'open-url (list %url))
        (let ((view (window-view (session-window session))))
          (forget-sent! conversation)
          (session-permission-request! session view "https://example.org" "microphone")
          (session-prompt-input! session "key" "ESC")
          (assert-false (session-prompt-buffer session)
            #:name "ESC closes the permission prompt")
          (let ((decisions (conversation-events conversation "view.permission-decision")))
            (assert-length #:expect 1
              #:got decisions
              #:name "and sends one denial")
            (assert-equal #:expect (list view "https://example.org" "microphone" "deny")
              #:got (list (assoc-ref (car decisions) "view")
                          (assoc-ref (car decisions) "origin")
                          (assoc-ref (car decisions) "kind")
                          (assoc-ref (car decisions) "verdict"))
              #:name "for the view, origin and kind that asked"))
          (forget-sent! conversation)
          (session-permission-request! session view "https://example.org" "geolocation")
          (session-dispatch session 'permission-decision '())
          (let ((decisions (conversation-events conversation "view.permission-decision")))
            (assert-length #:expect 1
              #:got decisions
              #:name "replacing the prompt denies the old request")
            (assert-equal #:expect (list view "https://example.org" "geolocation" "deny")
              #:got (list (assoc-ref (car decisions) "view")
                          (assoc-ref (car decisions) "origin")
                          (assoc-ref (car decisions) "kind")
                          (assoc-ref (car decisions) "verdict"))
              #:name "with the replaced request's details")))))

    (test "M-6-01c a malformed permission request is refused and sends nothing"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation)))
        (session-dispatch session 'open-url (list %url))
        (let ((view (window-view (session-window session))))
          (forget-sent! conversation)
          (assert-raises
            (lambda ()
              (session-permission-request! session view "https://example.org" "media"))
            #:on 'command-error
            #:name "a kind outside the core's vocabulary is refused")
          (assert-raises
            (lambda ()
              (session-permission-request! session view "ftp://example.org" "camera"))
            #:on 'command-error
            #:name "an origin outside http and https is refused")
          (assert-false (session-prompt-buffer session)
            #:name "no prompt is opened for a malformed request")
          (assert-length #:expect 0
            #:got (conversation-events conversation "view.permission-decision")
            #:name "and nothing is sent to the host"))))

    (test "M-6-01 the three commands are registered, take no argument and are documented"
      (let* ((session (quiet-session))
             (registered (map command-name
                              (command-registry-commands (session-registry session))))
             (names '(devtools accessibility-tree permission-decision)))
        (assert-equal #:expect '()
          #:got (filter (lambda (name) (not (memq name registered))) names)
          #:name "every named-refusal command is in the registry")
        (assert-equal #:expect '(() () ())
          #:got (map (lambda (name)
                       (command-arguments (session-command session name)))
                     names)
          #:name "and none asks an argument")
        (assert-equal #:expect '(() () ())
          #:got (map (lambda (name)
                       (command-interactive-spec (session-command session name)))
                     names)
          #:name "so M-x reaches each of them with the empty spec")
        (for-each (lambda (name)
                    (let ((documentation
                           (command-documentation (session-command session name))))
                      (assert-true
                        (and (string? documentation)
                          (> (string-length documentation) 0))
                        #:name (format #f "~a records a docstring" name))))
                  names)))))

;; ====== Passwords (M5-03) ======

;; A recording session with a fake password backend and a page already open.
;; EVALUATE is the answer `view.command evaluate' gives; every other request is
;; the empty object the recording host gives, except `view.create'.  The session
;; is returned with the requests it recorded, so a property can read the script.
(define* (password-session #:key backend (evaluate "filled"))
  (let ((recorded (make-requests)))
    (cons
     (make-session
      #:request (lambda (method parameters)
                  (vector-set! recorded 0
                               (cons (cons method parameters) (vector-ref recorded 0)))
                  (cond
                    [(equal? "view.create" method) (list (cons "view" %view))]
                    [(and (equal? "view.command" method)
                       (equal? "evaluate" (assoc-ref parameters "command")))
                     ;; The host wraps every `view.command' result in an object;
                     ;; `evaluate`'s member is `value`.
                     (list (cons "value" evaluate))]
                    [else '()]))
      #:close (lambda () #t)
      #:prompt (scripted-prompt (make-prompt-script (list %url)))
      #:send (lambda (message) #t)
      #:password-backend backend)
     recorded)))

;; The newest `view.command' request's arguments alist.
(define (last-command-arguments recorded)
  (let ((request (last (recorded-requests recorded))))
    (assoc-ref (cdr request) "arguments")))

(define* (fake-backend credentials #:optional (save #f))
  (make-password-backend #:name "fake"
                         #:list (lambda (origin) credentials)
                         #:save save))

;; The JSON object the extraction script builds, as the host would deliver it.
(define %form-json
  "{\"username\":\"alice\",\"password\":\"s3cret\"}")

(define password-suite
  (suite
    "the password commands (M5-03)"
    (test "fill sends one evaluate with the credential and never echoes the secret"
      (let* ((backend (fake-backend
                       (list (make-credential #:origin "https://example.org/"
                                              #:username "alice" #:secret "s3cret"))))
             (pair (password-session #:backend backend))
             (session (car pair))
             (recorded (cdr pair)))
        (call-interactively session 'open-url)
        (let ((filled (session-dispatch session 'password-fill '())))
          (assert-equal #:expect "alice" #:got (credential-username filled)
            #:name "the one saved login is filled")
          (assert-equal #:expect %view
            #:got (assoc-ref (cdr (last (recorded-requests recorded))) "view")
            #:name "the script is addressed to the focused view")
          (assert-equal #:expect "evaluate"
            #:got (assoc-ref (cdr (last (recorded-requests recorded))) "command")
            #:name "the host's evaluate command carries it")
          (let ((script (assoc-ref (last-command-arguments recorded) "script")))
            (assert-true (and (string-contains script "s3cret") #t)
              #:name "the secret reaches the page script")
            (assert-false (string-contains script "form.submit")
              #:name "and the script never submits the form"))
          (assert-true (and (string-contains (car (session-echo session)) "alice") #t)
            #:name "the echo names the user, not the secret")
          (assert-false (string-contains (car (session-echo session)) "s3cret")
            #:name "the secret is not in the echo"))))

    (test "choosing one of several saved logins fills that login"
      (let* ((backend (fake-backend
                       (list (make-credential #:origin "https://example.org/"
                                              #:username "alice" #:secret "alice-secret")
                             (make-credential #:origin "https://example.org/"
                                              #:username "bob" #:secret "bob-secret"))))
             (pair (password-session #:backend backend))
             (session (car pair))
             (recorded (cdr pair)))
        (call-interactively session 'open-url)
        (session-dispatch session 'password-fill '())
        (let ((prompt (session-prompt-buffer session)))
          (assert-true (and prompt (= 2 (length (prompt-rows prompt))))
            #:name "both saved logins are offered")
          (prompt-select! prompt 1)
          (let ((results (prompt-run! prompt)))
            (assert-equal #:expect '("bob")
              #:got (map credential-username results)
              #:name "the row that was run fills its own login")
            (let ((script (assoc-ref (last-command-arguments recorded) "script")))
              (assert-true (and (string-contains script "bob-secret") #t)
                #:name "the chosen secret reaches the page")
              (assert-false (string-contains script "alice-secret")
                #:name "and the other login's secret does not"))
            (assert-true (and (string-contains (car (session-echo session)) "bob") #t)
              #:name "the echo names the login that was filled")))))

    (test "save reads the form, gives the credential to the backend, and echoes no secret"
      (let* ((saved (vector '()))
             (backend (fake-backend
                       '()
                       (lambda (credential)
                         (vector-set! saved 0 (cons credential (vector-ref saved 0)))
                         credential)))
             (pair (password-session #:backend backend #:evaluate %form-json))
             (session (car pair))
             (recorded (cdr pair)))
        (call-interactively session 'open-url)
        (let ((credential (session-dispatch session 'password-save '())))
          (assert-equal #:expect "alice" #:got (credential-username credential)
            #:name "the page's user name is the credential's")
          (assert-equal #:expect "s3cret" #:got (credential-secret credential)
            #:name "and its secret is the page's")
          (assert-equal #:expect 1 #:got (length (vector-ref saved 0))
            #:name "the backend was asked once")
          (assert-equal #:expect "https://example.org"
            #:got (credential-origin (car (vector-ref saved 0)))
            #:name "the credential is for the page's origin")
          (let ((script (assoc-ref (last-command-arguments recorded) "script")))
            (assert-true (and (string-contains script "querySelector") #t)
              #:name "the extraction is the session's own script"))
          (assert-false (string-contains (car (session-echo session)) "s3cret")
            #:name "the echo does not repeat the secret"))))

    (test "save refuses a page with no form before it calls the backend"
      (let* ((saved (vector '()))
             (backend (fake-backend
                       '()
                       (lambda (credential)
                         (vector-set! saved 0 (cons credential (vector-ref saved 0)))
                         credential)))
             (pair (password-session
                    #:backend backend
                    #:evaluate "{\"error\":\"no-login-form\"}"))
             (session (car pair)))
        (call-interactively session 'open-url)
        (let ((sentence (refusal-message
                         (lambda () (session-dispatch session 'password-save '())))))
          (assert-true (and (string? sentence)
                         (string-contains sentence "no username and password form")
                         #t)
            #:name "the refusal is the page's missing form")
          (assert-false (string-contains sentence "password store refused")
            #:name "and it is not blamed on the password store")
          (assert-equal #:expect 0 #:got (length (vector-ref saved 0))
            #:name "the backend was not asked to save nothing"))))

    (test "a credential for another origin cannot fill this page"
      (let* ((pair (password-session
                    #:backend (fake-backend '())))
             (session (car pair)))
        (call-interactively session 'open-url)
        (let ((sentence
               (refusal-message
                (lambda ()
                  (session-password-fill!
                   session
                   (make-credential #:origin "https://other.example/"
                                    #:username "alice" #:secret "s3cret"))))))
          (assert-true (and (string? sentence)
                         (string-contains sentence "not https://example.org")
                         #t)
            #:name "the refusal names the page's origin")
          (assert-false (string-contains sentence "s3cret")
            #:name "and does not repeat the secret"))))

    (test "a locked store is a named refusal that the dispatcher can report"
      (let* ((backend (make-password-backend
                       #:name "locked"
                       #:list (lambda (origin)
                                (throw 'password-error 'fake
                                       "the password store is locked" '() #f))))
             (pair (password-session #:backend backend))
             (session (car pair)))
        (call-interactively session 'open-url)
        (let ((sentence (refusal-message
                         (lambda () (session-dispatch session 'password-fill '())))))
          (assert-true (and (string? sentence)
                         (string-contains sentence "password store is locked")
                         #t)
            #:name "the command error keeps the backend's sentence")
          (assert-true (and (string? sentence)
                         (string-contains sentence "password-fill")
                         #t)
            #:name "and names the command that was refused"))))

    (test "a session with no backend refuses the command by name"
      (let* ((pair (password-session #:backend #f))
             (session (car pair)))
        (call-interactively session 'open-url)
        (assert-equal #:expect #f
          #:got (session-password-backend session)
          #:name "the accessor says the session has no backend")
        (let ((sentence (refusal-message
                         (lambda () (session-dispatch session 'password-fill '())))))
          (assert-true (and (string? sentence)
                         (string-contains sentence "#:password-backend")
                         #t)
            #:name "the sentence says what to pass where"))))

    (test "the three password commands take no argument and are registered"
      (let* ((session (quiet-session))
             (commands (command-registry-commands (session-registry session))))
        (assert-equal #:expect '(password-fill password-save password-list)
          #:got (filter-map (lambda (command)
                              (and (memq (command-name command)
                                         '(password-fill password-save password-list))
                                (command-name command)))
                            commands)
          #:name "every password command is registered")
        (assert-equal #:expect '(() () ())
          #:got (map (lambda (name)
                       (command-arguments (session-command session name)))
                     '(password-fill password-save password-list))
          #:name "and none asks an argument")))))

;; ====== The sitemap reading is a job and a prompt (M6-07) ======
;;
;; The two halves are driven separately, as the host drives them: the command
;; sends `job.start` and records the outline path it was given, and the finished
;; event is what makes the core read that path.  The file is a real one, written
;; by `(anansi outline-file)' to the path the command recorded -- so a core that
;; recorded a different path from the one it asked for would fail here, and the
;; reader's digest is checked by the same write and read a real run does.

;; The seeds the sitemap properties open.  One host per property that writes an
;; outline, because an outline is one file per host: a property that shared a host
;; with another would write the file the other reads.  The names are the property's
;; own, so a failure says which one it was.
(define %sitemap-url
  "https://sitemap.example/")

(define %crawl-url
  "https://crawl.example/")

(define %exited-url
  "https://exited.example/")

(define %empty-url
  "https://empty.example/")

(define %torn-url
  "https://torn.example/")

;; The data directory these properties write their outlines under.  It is named
;; once, while this file is being loaded, rather than inside a property: `setenv`
;; while fibers are running is something Guile warns about, and a directory a
;; later property re-derived could differ from the one an earlier property's
;; command recorded.  Nothing is restored -- every outline of this file goes to
;; one temporary directory, so no property can write into a person's home.
(define %sitemap-data-directory
  (let* ((now (gettimeofday))
         (nanoseconds (+ (* (car now) 1000000) (cdr now)))
         (path (format #f "~a/anansi-session-sitemaps-~a-~a"
                       (temporary-directory) (getpid) nanoseconds)))
    (ensure-directory path)
    (setenv "XDG_DATA_HOME" path)
    path))

;; A conversation with a host that also mints job ids: the requests recorded, the
;; events sent, how many views and how many jobs it has answered.  The shape is
;; `make-conversation''s plus the job counter, because a sitemap command's first
;; request is `job.start` and the id it answers with is what a property drives.
(define (make-job-conversation)
  (vector '() '() 0 0))

;; The host side of a sitemap session: `job.start` answers j1, j2, ..., and
;; `view.create` answers a fresh handle the way `conversation-request` does.
(define (job-request conversation)
  (lambda (method parameters)
    (vector-set! conversation 0
                 (cons (cons method parameters) (vector-ref conversation 0)))
    (cond
      [(equal? "job.start" method)
       (let ((number (+ 1 (vector-ref conversation 3))))
         (vector-set! conversation 3 number)
         (list (cons "job" (format #f "j~a" number))))]
      [(equal? "view.create" method)
       (let ((number (+ 1 (vector-ref conversation 2))))
         (vector-set! conversation 2 number)
         (list (cons "view" (format #f "v~a" number))))]
      [else '()])))

;; A session over that host.
(define (sitemap-session conversation)
  (make-session #:request (job-request conversation)
                #:close (lambda () #t)
                #:send (conversation-send conversation)))

;; The parameters of the newest `job.start` a session sent, or #f.
(define (last-job-start conversation)
  (let ((starts (filter (lambda (request) (equal? "job.start" (car request)))
                        (conversation-requests conversation))))
    (and (pair? starts) (cdr (last starts)))))

;; The outline path a session recorded for job ID, read from the slot the command
;; writes.  The slot is deliberately not exported, and a property that re-derived
;; the path would prove nothing about what the command recorded.
(define (recorded-outline session id)
  (hash-ref ((@@ (anansi session) %session-sitemap-jobs) session) id))

;; An outline as the crawl's child writes one: a root for the seed, carrying the
;; reading's SOURCE, and one child per page.  PAGES is a list of `(url . title)`
;; pairs, and a title of #f is a page the reading named only by its address.
(define* (sitemap-outline #:key (source "sitemap") (pages '()))
  (let* ((outline (make-tree #:kind 'anansi-outline))
         (root (tree-add! outline #f
                          (list (cons 'url %sitemap-url)
                                (cons 'title "sitemap.example")
                                (cons 'depth 0)
                                (cons 'discovered-from #f)
                                (cons 'source source)))))
    (for-each
     (lambda (page)
       (tree-add! outline (tree-node-id root)
                  (list (cons 'url (car page))
                        (cons 'title (or (cdr page) (car page)))
                        (cons 'depth 1)
                        (cons 'discovered-from %sitemap-url))))
     pages)
    outline))

;; A `job.finished` for ID with STATUS, in the shape the host sends one.
(define (finished-event id status)
  (list (cons "event" "job.finished")
        (cons "job" id)
        (cons "kind" "crawl")
        (cons "status" status)))

;; ====== Character and emoji pickers (C-x 8) ======

(define picker-suite
  (suite "the C-x 8 character and emoji pickers insert at the page's caret"
    (test "insert-char offers curated rows and a code point typed by hand"
      (let* ((session (quiet-session))
             (prompt (call-interactively session 'insert-char)))
        (assert-equal #:expect "Insert character"
          #:got (prompt-title prompt)
          #:name "the command opens the character prompt")
        (prompt-set-input! prompt "em dash")
        (let ((row (car (prompt-rows prompt))))
          (assert-equal #:expect "—  EM DASH"
            #:got (prompt-row-title row)
            #:name "a name finds the em dash")
          (assert-equal #:expect "U+2014"
            #:got (prompt-row-annotation row)
            #:name "with its code point in the annotation"))
        (prompt-set-input! prompt "2014")
        (assert-true (and (find (lambda (row)
                                  (equal? "—  EM DASH" (prompt-row-title row)))
                                (prompt-rows prompt))
                       #t)
          #:name "plain hex finds the same character")
        (prompt-set-input! prompt "#x2014")
        (assert-true (and (find (lambda (row)
                                  (equal? "—  EM DASH" (prompt-row-title row)))
                                (prompt-rows prompt))
                       #t)
          #:name "and the #x spelling survives the prompt's own filter")
        (prompt-set-input! prompt "U+4E2D")
        (let ((row (find (lambda (candidate)
                           (equal? "中  U+4E2D" (prompt-row-title candidate)))
                         (prompt-rows prompt))))
          (assert-true (and row #t)
            #:name "a code point outside the table is offered by its label")
          (assert-equal #:expect "U+4E2D"
            #:got (prompt-row-annotation row)
            #:name "with its label as the annotation"))))

    (test "insert-char inserts the chosen character with one evaluate"
      (let* ((pair (password-session #:evaluate "inserted"))
             (session (car pair))
             (recorded (cdr pair)))
        (call-interactively session 'open-url)
        (let ((prompt (call-interactively session 'insert-char)))
          (prompt-set-input! prompt "em dash")
          (session-submit-prompt! session))
        (assert-equal #:expect "evaluate"
          #:got (assoc-ref (cdr (last (recorded-requests recorded))) "command")
          #:name "the picker runs one evaluate command")
        (let ((script (assoc-ref (last-command-arguments recorded) "script")))
          (assert-true (and (string-contains script "—") #t)
            #:name "the chosen character travels in the script")
          (assert-true (and (string-contains script "setRangeText") #t)
            #:name "and the script inserts it at the caret"))
        (assert-matches #:pattern (make-regexp "^inserted — EM DASH \\(U\\+2014\\)")
          #:got (car (reverse (session-echo session)))
          #:name "the echo area names the glyph, name and code point")
        (assert-equal #:expect #f
          #:got (session-prompt-buffer session)
          #:name "and a successful insert closes the prompt")))

    (test "insert-emoji searches by name and inserts the chosen emoji"
      (let* ((pair (password-session #:evaluate "inserted"))
             (session (car pair))
             (recorded (cdr pair)))
        (call-interactively session 'open-url)
        (let ((prompt (call-interactively session 'insert-emoji)))
          (assert-equal #:expect "Insert emoji"
            #:got (prompt-title prompt)
            #:name "the command opens the emoji prompt")
          (prompt-set-input! prompt "heart love")
          (assert-true (and (find (lambda (row)
                                    (equal? "❤️  red heart"
                                            (prompt-row-title row)))
                                  (prompt-rows prompt))
                         #t)
            #:name "words in any order find a heart")
          (prompt-set-input! prompt "😀")
          (session-submit-prompt! session #:row-id "picker-1F600"))
        (let ((script (assoc-ref (last-command-arguments recorded) "script")))
          (assert-true (and (string-contains script "😀") #t)
            #:name "the chosen emoji travels in the insert script"))
        (assert-matches #:pattern (make-regexp "^inserted 😀 grinning face \\(U\\+1F600\\)")
          #:got (car (reverse (session-echo session)))
          #:name "and the echo area says what was inserted")))

    (test "a page with no editable element refuses and keeps the prompt open"
      (let* ((pair (password-session #:evaluate "no-editable"))
             (session (car pair)))
        (session-dispatch session 'open-url (list %url))
        (let ((prompt (call-interactively session 'insert-char)))
          (prompt-set-input! prompt "em dash")
          (assert-matches #:pattern (make-regexp "no focused text field")
            #:got (refusal-message (lambda () (session-submit-prompt! session)))
            #:name "the refusal names the missing focused field")
          (assert-true (eq? prompt (session-prompt-buffer session))
            #:name "and the prompt stays open for another try"))))

    (test "a session with no page view refuses the insert by name"
      (let ((session (quiet-session)))
        (let ((prompt (call-interactively session 'insert-char)))
          (prompt-set-input! prompt "em dash")
          (assert-matches #:pattern (make-regexp "no page view")
            #:got (refusal-message (lambda () (session-submit-prompt! session)))
            #:name "session-page-view names the missing view"))))))

;; ====== Element hints, headings, reopen and the binding sheet (ADR-094) ======

;; The JSON the page sends back for the collect script: one link and one field.
(define %hint-json
  (string-append
   "[{\"label\":\"a\",\"kind\":\"link\",\"text\":\"GNU Guile\","
   "\"url\":\"https://gnu.org/\"},"
   "{\"label\":\"b\",\"kind\":\"field\",\"text\":\"Search\",\"url\":null}]"))

;; The JSON the page sends back for the heading script: a title and a section.
(define %heading-json
  "[{\"level\":1,\"text\":\"anansi\"},{\"level\":3,\"text\":\"Tabs\"}]")

;; A recording session whose page answers the scripts `(anansi hint)' builds: the
;; hint collect script answers HINTS, the heading collect script HEADINGS, the
;; follow script FOLLOW, the scroll script SCROLL, and the clear script "cleared".
;; Every request is recorded, so a property reads the script the page was given
;; rather than trusting the command.  The page is chosen with `open-url', which is
;; what asks the host for the session's first view.
(define (last-evaluated-script recorded needle)
  "The script of the newest `evaluate' RECORDED that holds NEEDLE, or #f."
  (let ((matches (filter-map (lambda (request)
                               (let ((script (and (equal? "view.command" (car request))
                                               (equal? "evaluate"
                                                       (assoc-ref (cdr request) "command"))
                                               (assoc-ref (assoc-ref (cdr request) "arguments")
                                                          "script"))))
                                 (and script (string-contains script needle) script)))
                             (recorded-requests recorded))))
    (and (pair? matches) (last matches))))

(define* (hint-session #:key (hints %hint-json) (headings %heading-json)
                       (follow "followed") (scroll "scrolled")
                       (theme 'system))
  (let ((recorded (make-requests))
        (views 0))
    (cons
     (make-session
      #:request (lambda (method parameters)
                  (vector-set! recorded 0
                               (cons (cons method parameters) (vector-ref recorded 0)))
                  (cond
                    [(equal? "view.create" method)
                     (set! views (+ views 1))
                     (list (cons "view" (format #f "v~a" views)))]
                    [(and (equal? "view.command" method)
                       (equal? "evaluate" (assoc-ref parameters "command")))
                     (let ((script (assoc-ref (assoc-ref parameters "arguments")
                                              "script")))
                       (list (cons "value"
                                   (cond
                                     [(string-contains script "JSON.stringify")
                                      (if (string-contains script "aria-level")
                                        headings
                                        hints)]
                                     [(string-contains script "click()") follow]
                                     [(string-contains script "scrollIntoView") scroll]
                                     [(string-contains script "'cleared'") "cleared"]
                                     [else "unknown"]))))]
                    [else '()]))
      #:theme theme
      #:close (lambda () #t)
      #:send (lambda (message) #t))
     recorded)))

(define hints-suite
  (suite "element hints, headings, reopening a tab and the binding sheet (ADR-094)"
    (test "hint labels the page's elements and follows the chosen label"
      (let* ((pair (hint-session))
             (session (car pair))
             (recorded (cdr pair)))
        (session-dispatch session 'open-url (list %url))
        (let ((prompt (call-interactively session 'hint)))
          (assert-equal #:expect "Hints"
            #:got (prompt-title prompt)
            #:name "the command opens the hint prompt")
          (assert-equal #:expect 2
            #:got (length (prompt-rows prompt))
            #:name "one row per element the page showed")
          (let ((row (car (prompt-rows prompt))))
            (assert-equal #:expect "a"
              #:got (prompt-row-title row)
              #:name "the label the page drew is the row's title")
            (assert-equal #:expect "GNU Guile"
              #:got (prompt-row-detail row)
              #:name "the words the element shows are the detail")
            (assert-equal #:expect "link · gnu.org"
              #:got (prompt-row-annotation row)
              #:name "the annotation says what kind of element it is and its site")
            (assert-equal #:expect "https://gnu.org/"
              #:got (prompt-row-preview row)
              #:name "and the preview is the address a link would open"))
          (prompt-set-input! prompt "a")
          (assert-equal #:expect "a"
            #:got (prompt-row-title (prompt-selected-row prompt))
            #:name "typing the label selects that row")
          (session-submit-prompt! session)
          ;; The close after the action clears the labels, so the follow script is
          ;; the evaluate that clicked rather than the newest request.
          (let ((script (last-evaluated-script recorded "click()")))
            (assert-true (and script (string-contains script "\"a\"") #t)
              #:name "the chosen row runs one evaluate naming the label"))
          (assert-equal #:expect "followed hint a"
            #:got (car (session-echo session))
            #:name "the echo says which hint was followed")
          (assert-equal #:expect #f
            #:got (session-prompt-buffer session)
            #:name "and the prompt closed"))))

    (test "closing a hint prompt takes the labels out of the page"
      (let* ((pair (hint-session))
             (session (car pair))
             (recorded (cdr pair)))
        (session-dispatch session 'open-url (list %url))
        (call-interactively session 'hint)
        (forget-requests! recorded)
        (session-close-prompt! session)
        (let ((script (assoc-ref (last-command-arguments recorded) "script")))
          (assert-equal #:expect "evaluate"
            #:got (assoc-ref (cdr (last (recorded-requests recorded))) "command")
            #:name "closing the prompt asks the page to run one script")
          (assert-true (and script (string-contains script "'cleared'") #t)
            #:name "and that script is the one that removes the labels"))
        (assert-equal #:expect 1
          #:got (length (filter (lambda (request)
                                  (and (equal? "view.command" (car request))
                                    (equal? "evaluate"
                                            (assoc-ref (cdr request) "command"))))
                                (recorded-requests recorded)))
          #:name "and it is one request, not a request per label")))

    (test "a stale hint is named rather than acted on"
      (let* ((pair (hint-session #:follow "stale"))
             (session (car pair)))
        (session-dispatch session 'open-url (list %url))
        (call-interactively session 'hint)
        (session-submit-prompt! session)
        (assert-equal
          #:expect "hint a is stale: the page changed under the labels"
          #:got (car (session-echo session))
          #:name "the echo says the page changed under the labels")))

    (test "hint-new-tab offers the links alone and opens one in a new tab"
      (let* ((pair (hint-session))
             (session (car pair))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list %url))
        (let ((prompt (call-interactively session 'hint-new-tab)))
          (assert-equal #:expect "Hints (new tab)"
            #:got (prompt-title prompt)
            #:name "the command opens its own hint prompt")
          (assert-equal #:expect '("a")
            #:got (map prompt-row-title (prompt-rows prompt))
            #:name "only the link the page offered is on the list")
          (session-submit-prompt! session)
          (assert-equal #:expect 2
            #:got (workspace-tab-count workspace)
            #:name "the chosen link opened a second tab")
          (assert-equal #:expect "https://gnu.org/"
            #:got (buffer-url (session-buffer session))
            #:name "and the new tab is on the link's address"))))

    (test "asking for hints again replaces the labels without clearing the new ones"
      (let* ((pair (hint-session))
             (session (car pair))
             (recorded (cdr pair)))
        (session-dispatch session 'open-url (list %url))
        (let ((first (call-interactively session 'hint)))
          (forget-requests! recorded)
          (let ((second (call-interactively session 'hint)))
            (assert-true (and second (not (eq? first second)) (prompt-open? second) #t)
              #:name "the second hint opens a fresh prompt")
            (assert-equal #:expect second
              #:got (session-prompt-buffer session)
              #:name "and that prompt is the session's prompt")
            (let ((newest (assoc-ref (last-command-arguments recorded) "script")))
              (assert-true (and newest (string-contains newest "JSON.stringify") #t)
                #:name "the newest page request is the fresh collection, not a clear"))
            (assert-equal #:expect 2
              #:got (length (prompt-rows second))
              #:name "the fresh prompt keeps its rows")))))

    (test "a page with nothing to hint says so and opens no prompt"
      (let* ((pair (hint-session #:hints "[]"))
             (session (car pair)))
        (session-dispatch session 'open-url (list %url))
        (assert-equal #:expect '()
          #:got (call-interactively session 'hint)
          #:name "the command answers nothing")
        (assert-equal #:expect #f
          #:got (session-prompt-buffer session)
          #:name "and opens no prompt")
        (assert-matches #:pattern (make-regexp "nothing to hint")
          #:got (car (session-echo session))
          #:name "the echo says why")))

    (test "a mode's hint policy and the hint-label face reach the collect script"
      (let* ((pair (hint-session #:theme 'dark))
             (session (car pair))
             (recorded (cdr pair)))
        (define-mode (session-modes session) 'annotator
          "Hint annotated elements and skip login fields."
          #:hints (list (list (cons "action" "include")
                              (cons "selector" "[data-hint]"))
                        (list (cons "action" "exclude")
                              (cons "selector" ".login input"))))
        (session-dispatch session 'open-url (list %url))
        (enable-mode session 'annotator #:grant #t)
        (call-interactively session 'hint)
        (let ((script (last-evaluated-script recorded "JSON.stringify")))
          (assert-true (and script (string-contains script "[data-hint]") #t)
            #:name "the mode's include selector joins the hintable set")
          (assert-true (and script (string-contains script "\".login input\"") #t)
            #:name "the mode's exclude selector reaches the exclude list")
          (assert-true (and script (string-contains script ".anansi-hint-label") #t)
            #:name "the sheet the hint-label face renders is embedded in the script")
          (assert-true (and script (string-contains script "background-color: #ffd479;") #t)
            #:name "and the dark theme's face is the one the session chose"))))

    (test "a redefined hint-label face supplies the label class and its sheet"
      (let* ((pair (hint-session #:theme 'light))
             (session (car pair))
             (recorded (cdr pair)))
        (session-dispatch session 'open-url (list %url))
        (defface (session-faces session) 'hint-label
          "A restyled hint label."
          #:class "my-hint"
          #:light '((:background . "#000000"))
          #:dark '((:background . "#ffffff")))
        (call-interactively session 'hint)
        (let ((script (last-evaluated-script recorded "JSON.stringify")))
          (assert-true (and script (string-contains script "const CLASS=\"my-hint\";") #t)
            #:name "the boxes wear the class the redefined face names")
          (assert-true (and script
                         (string-contains script ".my-hint { background-color: #000000; }")
                         #t)
            #:name "and the injected sheet targets that same class"))))

    (test "a cross-origin frame the hint script could not read is named in the echo"
      (let* ((pair (hint-session
                    #:hints (string-append
                             "{\"hints\":[{\"label\":\"a\",\"kind\":\"link\","
                             "\"text\":\"GNU Guile\",\"url\":\"https://gnu.org/\"}],"
                             "\"frames\":[\"https://ads.example/\"]}")))
             (session (car pair)))
        (session-dispatch session 'open-url (list %url))
        (call-interactively session 'hint)
        (assert-true (and (find (lambda (line)
                                  (and (string-contains line "cross-origin frame")
                                    (string-contains line "https://ads.example/")))
                                (session-echo session))
                       #t)
          #:name "the skipped frame is named in the echo area"))
      (let* ((pair (hint-session
                    #:hints "{\"hints\":[],\"frames\":[\"https://ads.example/\"]}"))
             (session (car pair)))
        (session-dispatch session 'open-url (list %url))
        (assert-equal #:expect '()
          #:got (call-interactively session 'hint)
          #:name "a page whose only content is in a skipped frame opens no prompt")
        (assert-true (and (find (lambda (line)
                                  (and (string-contains line "nothing to hint")
                                    (string-contains line "cross-origin frame")))
                                (session-echo session))
                       #t)
          #:name "and the echo says both why and which frame was skipped")))

    (test "jump-heading lists the headings and scrolls to the chosen one"
      (let* ((pair (hint-session))
             (session (car pair))
             (recorded (cdr pair)))
        (session-dispatch session 'open-url (list %url))
        (let ((prompt (call-interactively session 'jump-heading)))
          (assert-equal #:expect "Headings"
            #:got (prompt-title prompt)
            #:name "the command opens the heading prompt")
          (assert-equal #:expect '(("anansi" "h1" "#") ("Tabs" "h3" "###"))
            #:got (map (lambda (row)
                         (list (prompt-row-title row)
                               (prompt-row-detail row)
                               (prompt-row-annotation row)))
                       (prompt-rows prompt))
            #:name "each heading keeps its words, its level and its marks")
          (prompt-set-input! prompt "tabs")
          (session-submit-prompt! session)
          (let ((script (assoc-ref (last-command-arguments recorded) "script")))
            (assert-true (and script (string-contains script "store[1]") #t)
              #:name "the chosen heading is the one the scroll script names"))
          (assert-equal #:expect "scrolled to Tabs"
            #:got (car (session-echo session))
            #:name "and the echo says which heading was reached"))))

    (test "tab-reopen brings back the tab a close took away, under its old parent"
      (let* ((conversation (make-conversation))
             (session (conversation-session conversation))
             (workspace (session-workspace session)))
        (session-dispatch session 'open-url (list "https://a.example/"))
        (session-dispatch session 'tab-new (list "https://b.example/"))
        (assert-equal #:expect 2
          #:got (workspace-tab-count workspace)
          #:name "two tabs before the close")
        (session-dispatch session 'tab-close '())
        (assert-equal #:expect 1
          #:got (workspace-tab-count workspace)
          #:name "closing leaves the parent tab")
        (let ((reopened (session-dispatch session 'tab-reopen '())))
          (assert-equal #:expect 2
            #:got (workspace-tab-count workspace)
            #:name "reopening brings a tab back")
          (assert-equal #:expect "https://b.example/"
            #:got (buffer-url (session-buffer session))
            #:name "on the address the closed tab showed")
          (assert-equal #:expect 1
            #:got (tab-parent reopened)
            #:name "and hanging from the tab it hung from")
          (assert-equal #:expect (tab-id reopened)
            #:got (tab-id (workspace-active-tab workspace))
            #:name "with the reopened tab active"))
        (assert-matches #:pattern (make-regexp "nothing to reopen")
          #:got (refusal-message (lambda () (session-dispatch session 'tab-reopen '())))
          #:name "a second reopen refuses by name: the stack is empty")))

    (test "describe-bindings is the cheat sheet of the grammar in force"
      (let* ((session (conversation-session (make-conversation)))
             (rows (call-interactively session 'describe-bindings)))
        (assert-matches
          #:pattern (make-regexp "^the effective grammar in normal mode, [0-9]+ bindings$")
          #:got (car rows)
          #:name "the first row names the grammar and counts its bindings")
        (assert-true (and (find (lambda (row)
                                  (and (string-contains row "C-c h")
                                    (string-contains row "hint")))
                                rows)
                       #t)
          #:name "a binding and its command are one row")
        (assert-true (and (find (lambda (row) (string-contains row "M-x")) rows) #t)
          #:name "and the palette itself is on the list")
        (let ((buffer (find (lambda (candidate)
                              (equal? (buffer-url candidate) "anansi:bindings"))
                            (session-buffers session))))
          (assert-equal #:expect "*Bindings*"
            #:got (and buffer (buffer-title buffer))
            #:name "the cheat sheet opens in the *Bindings* buffer"))
        (assert-equal #:expect '()
          #:got (session-echo session)
          #:name "and not in the echo area")))))

;; Drive a sitemap job to its end: start it, write the outline the child would
;; have written, and report the job finished with STATUS.  The answer is the prompt
;; the session opened, or #f.  A job that did not end cleanly leaves no file, which
;; is what the host does too: the child writes its outline on the way out.
(define* (finish-sitemap-job! session #:key (id "j1") (status "done")
                              (source "sitemap") (pages '()))
  (session-dispatch session 'sitemap '())
  (unless (member status '("failed" "cancelled" "budget"))
    (write-outline-file! (recorded-outline session id)
                         (sitemap-outline #:source source #:pages pages)))
  (note-job-finished! session (finished-event id status))
  (session-prompt-buffer session))

;; One row as a property spells it: what it is titled and where it goes.
(define (sitemap-row-pair row)
  (cons (prompt-row-title row) (prompt-row-detail row)))

(define sitemap-suite
  (suite "a sitemap is read as a job and offered as a prompt"
    (test "M6-07 sitemap starts a sitemap-first crawl and records its outline"
      (let* ((conversation (make-job-conversation))
             (session (sitemap-session conversation)))
        (session-dispatch session 'open-url (list %sitemap-url))
        (session-dispatch session 'sitemap '())
        (let ((parameters (last-job-start conversation)))
          (assert-equal #:expect "crawl"
            #:got (assoc-ref parameters "kind")
            #:name "the job it starts is the crawl kind")
          (assert-equal
            #:expect (list (cons "url" %sitemap-url)
                           (cons "outline" (default-outline-file %sitemap-url))
                           (cons "sitemap-first" "1"))
            #:got (assoc-ref parameters "arguments")
            #:name
            (string-append "with exactly the seed, the outline file and "
                           "sitemap-first"))
          (assert-equal #:expect (default-outline-file %sitemap-url)
            #:got (recorded-outline session "j1")
            #:name "and the id the host minted is recorded beside that path")
          (assert-true (string-prefix? %sitemap-data-directory
                                       (recorded-outline session "j1"))
            #:name "a path under the data directory this file writes into")
          (assert-true (and (any (lambda (message) (string-contains message "sitemap"))
                                 (session-echo session))
                         #t)
            #:name "the echo area says a sitemap is being read as a job"))))

    (test "M6-07 a finished sitemap job offers the pages its outline lists"
      (let* ((conversation (make-job-conversation))
             (session (sitemap-session conversation)))
        (session-dispatch session 'open-url (list %sitemap-url))
        (let ((prompt
               (finish-sitemap-job! session
                                    #:pages '(("https://sitemap.example/one" . "One")
                                              ("https://sitemap.example/two" . "Two")))))
          (assert-true (prompt? prompt)
            #:name "the finished job opens a prompt")
          (assert-equal #:expect "Pages (sitemap)"
            #:got (prompt-title prompt)
            #:name "whose title names the reading that produced the outline")
          (assert-equal #:expect '(("One" . "https://sitemap.example/one")
                                   ("Two" . "https://sitemap.example/two"))
            #:got (map sitemap-row-pair (prompt-rows prompt))
            #:name "with one row per page, titled and addressed")
          (assert-equal #:expect #f
            #:got (recorded-outline session "j1")
            #:name "and the recorded id is forgotten once its outline is read")
          (prompt-set-input! prompt "two")
          (session-submit-prompt! session)
          (assert-equal #:expect "https://sitemap.example/two"
            #:got (last-request-url conversation "view.command")
            #:name "choosing a row navigates the focused buffer to that page"))))

    (test "M6-07 an outline the crawl wrote titles the prompt with the crawl"
      (let* ((conversation (make-job-conversation))
             (session (sitemap-session conversation)))
        (session-dispatch session 'open-url (list %crawl-url))
        (let ((prompt
               (finish-sitemap-job! session
                                    #:source "crawl"
                                    #:pages '(("https://crawl.example/one" . #f)))))
          (assert-equal #:expect "Pages (crawl)"
            #:got (prompt-title prompt)
            #:name "the title names the crawl the child had to fall back to")
          (assert-equal #:expect '(("https://crawl.example/one" . "https://crawl.example/one"))
            #:got (map sitemap-row-pair (prompt-rows prompt))
            #:name "and a page the reading named only by address is its own title"))))

    ;; The contract spells the successful end `done`; the protocol closes the set
    ;; of job statuses at exited, failed, cancelled and budget, and a real host
    ;; reports a clean end as `exited`.  Both words are driven here, because a
    ;; reader of this file should see which of them the core accepts and why.
    (test "M6-07 a clean end named exited opens the prompt too"
      (let* ((conversation (make-job-conversation))
             (session (sitemap-session conversation)))
        (session-dispatch session 'open-url (list %exited-url))
        (let ((prompt (finish-sitemap-job! session
                                           #:status "exited"
                                           #:pages '(("https://exited.example/one" . "One")))))
          (assert-equal #:expect "Pages (sitemap)"
            #:got (and prompt (prompt-title prompt))
            #:name "the protocol's word for a clean end is read the same way"))))

    (test "M6-07 a failed sitemap job says how it ended and opens no prompt"
      (let* ((conversation (make-job-conversation))
             (session (sitemap-session conversation)))
        (session-dispatch session 'open-url (list %sitemap-url))
        (assert-false (finish-sitemap-job! session #:status "failed")
          #:name "a job that failed opens no prompt")
        (assert-true (and (any (lambda (message) (string-contains message "-- failed"))
                               (session-messages session))
                       #t)
          #:name "the job's own sentence is left in *Messages*")
        (assert-equal #:expect #f
          #:got (recorded-outline session "j1")
          #:name "and its outline is never read")))

    (test "M6-07 an outline with no page says so instead of opening an empty prompt"
      (let* ((conversation (make-job-conversation))
             (session (sitemap-session conversation)))
        (session-dispatch session 'open-url (list %empty-url))
        (assert-false (finish-sitemap-job! session)
          #:name "an outline whose root has no child opens no prompt")
        (assert-true (any (lambda (message)
                            (equal? message "the sitemap listed no pages"))
                          (session-messages session))
          #:name "and the echo area says the sitemap listed no pages")))

    (test "M6-07 an outline the reader refuses is reported by the reader's sentence"
      (let* ((conversation (make-job-conversation))
             (session (sitemap-session conversation)))
        (session-dispatch session 'open-url (list %torn-url))
        (session-dispatch session 'sitemap '())
        (let ((path (recorded-outline session "j1")))
          ;; A file that is not an outline at all -- the shape a child killed mid
          ;; write would leave -- is refused by the reader rather than loaded.
          (ensure-directory (dirname path))
          (call-with-output-file path
                                 (lambda (port) (display "(not an outline" port)))
          (note-job-finished! session (finished-event "j1" "done"))
          (assert-false (session-prompt-buffer session)
            #:name "a torn outline opens no prompt")
          (assert-true (and (any (lambda (message)
                                   (and (string? message)
                                     (string-contains message path)))
                                 (session-messages session))
                         #t)
            #:name "and the reader's sentence, which names the file, is said"))))

    (test "M6-07 the sitemap command refuses a page that is not on the web"
      (let* ((conversation (make-job-conversation))
             (session (sitemap-session conversation)))
        (assert-matches
          #:pattern (make-regexp "no address to read a sitemap for")
          #:got (refusal-message (lambda () (session-dispatch session 'sitemap '())))
          #:name "a session on its start page has no site to read a sitemap for")
        (assert-equal #:expect '()
          #:got (conversation-methods conversation)
          #:name "and the refusal started no job")))))

(define (spec)
  (veritas-run session-suite privacy-suite capabilities-suite password-suite
    picker-suite hints-suite faces-suite chrome-rows-suite policy-reload-suite
    mode-line-suite sitemap-suite tab-tree-suite))
