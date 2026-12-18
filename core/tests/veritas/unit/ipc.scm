;; anansi -- the core's side of the IPC contract, spec for `(anansi ipc)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec of the transport M0-02 asks for: a handshake, request ids, timeouts,
;; events, and a failure with a name for every way the wire can disappoint.
;;
;; The properties are proved against a fake host rather than against a mock of
;; the module, because what is tested *is* the conversation: a real Unix domain
;; socket, a real handshake line, real bytes in both directions.  The fake host is
;; a thread in this process (README.md, the testing and CI chapter's "fake host" layer); it
;; speaks JSON with `(json)' and nothing else, so it cannot share a bug with the
;; module under test.  Every socket path carries this process's pid and a
;; counter, and every one of them is unlinked in a `dynamic-wind*', so a failing
;; assertion leaves no file behind for the next run to trip over.
;;
;; A test says one property in a sentence.  What it asserts comes from a scenario
;; procedure above it -- `round-trip-run' and its siblings -- which holds the
;; conversation and returns the facts worth checking, so that the assertions in
;; the suite read as claims about a conversation rather than as a transcript of
;; one.  Each of them has been shown to fail when the property it claims is
;; broken; a test that cannot fail is a comment with extra steps.
;;
;; The timeout tests assert a *band* rather than an exact number: a deadline is a
;; lower bound a scheduler may miss upwards, so "not zero" and "not ten times the
;; budget" is the strongest true claim about a machine this suite does not
;; control.

(define-module (veritas unit ipc)
  #:use-module (veritas veritas)
  #:use-module (anansi ipc)
  #:use-module ((anansi engines) #:select (engine-names))
  #:use-module (json)
  #:use-module (ice-9 rdelim)
  #:use-module (ice-9 regex)
  #:use-module (ice-9 threads)
  #:use-module (srfi srfi-1)
  ;; `dynamic-wind*', for the two bracketing helpers below.  See the note on
  ;; `call-with-host' for why a plain `dynamic-wind' is not correct here.
  #:use-module (fibers scheduler)
  #:export (spec))

;; ====== The fixture ======

;; The handshake token a fake host expects: 64 lowercase hex characters, the
;; shape the launcher mints and the schema bounds.
(define %token
  "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")

;; A token a fake host does not expect.  A host that is handed an unexpected
;; token closes the socket instead of answering, which is the only failure mode
;; the protocol has for a handshake it refuses (README.md, the IPC).
(define %other-token
  "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff")

;; How long a fake host may take before a failure is the core's fault rather
;; than the machine's.  Every wait in the suite is bounded by a number, because a
;; test that can hang is worse than one that fails.
(define %generous
  5000)

;; The deadline the two timeout scenarios ask for, in milliseconds.  The bands
;; around it are wide enough for a loaded machine and narrow enough to catch a
;; wait that returns at once.
(define %deadline
  150)

;; ====== The module's line bound ======

;; The core's own line bound and its bounded reader, borrowed from the module
;; rather than copied: the tests that are *about* the bound have to name the
;; number the reader uses, or they would be checking a copy of it.  Both are
;; private.  The reader is reached for one property the connection cannot show --
;; where the stream stands after a refused line -- because an over-long line is a
;; permanent fault, so nothing reads that connection again.
(define (ipc-private name)
  (module-ref (resolve-module '(anansi ipc)) name))

;; The most characters one line may carry, as `(anansi ipc)' defines it.
(define %line-bound
  (ipc-private '%max-line-length))

;; ====== Small tools ======

;; Milliseconds from an arbitrary origin, for the elapsed-time bands.  The same
;; clock the module uses, so a band and a deadline are in the same units.
(define (milliseconds)
  (inexact->exact (round (/ (* 1000 (get-internal-real-time))
                            internal-time-units-per-second))))

;; Run THUNK and return the @code{ipc-error} it raised, or @code{#f} when it
;; returned normally.  Written out rather than using @code{assert-raises},
;; because every property here is about the *kind* inside the error and not about
;; the fact that something was raised.
(define (caught thunk)
  (catch 'ipc-error
         (lambda () (thunk) #f)
         (lambda (key error) error)))

;; The value THUNK returns, or the @code{ipc-error} it raised, told apart by the
;; car: the scenarios that check a connection *survived* a failure need both
;; answers and cannot use `caught', which reports only one of them.
(define (outcome thunk)
  (catch 'ipc-error
         (lambda () (cons #t (thunk)))
         (lambda (key error) (cons #f error))))

;; The directory the fixture sockets live in: the environment's temporary
;; directory when it names one, and @code{/tmp} otherwise.
(define (temporary-directory)
  (let ((from-environment (getenv "TMPDIR")))
    (if (and from-environment (> (string-length from-environment) 0))
      from-environment
      "/tmp")))

;; How many sockets this process has asked for, so that two tests never share a
;; path even when the previous one has not been cleaned up yet.
(define %sockets
  0)

;; A socket path nobody else is using: the pid keeps two suites apart, the
;; nanosecond clock keeps two *runs* apart, and the counter keeps two tests in one
;; process apart.  All three, because a path that repeats is a test that deletes
;; another test's live socket, and what that looks like is an ENOENT from a
;; `connect' that was correct -- an hour spent looking in the wrong place.  The
;; clock is the part that does not assume the counter survives a module reload.
;; (Uniqueness is not what keeps this suite green: the same ENOENT also comes from
;; a wind whose guard fires mid-scenario, which is the note on `call-with-host'.)
(define (fresh-socket-path)
  (set! %sockets (+ %sockets 1))
  (let* ((now (gettimeofday))
         (nanoseconds (+ (* (car now) 1000000) (cdr now))))
    (format #f "~a/anansi-ipc-~a-~a-~a.sock"
            (temporary-directory)
            (getpid)
            nanoseconds
            %sockets)))

;; Bind a listening Unix domain socket at PATH.  A path left behind by a run that
;; was killed is removed first: `bind' refuses an address that exists, and the
;; file is then a socket nobody is listening on.
(define (listen-at path)
  (when (file-exists? path) (delete-file path))
  (let ((listener (socket AF_UNIX SOCK_STREAM 0)))
    (bind listener AF_UNIX path)
    (listen listener 8)
    listener))

;; Read one line from PORT as a message, or @code{#f} at end of file.
(define (read-message port)
  (let ((line (read-line port)))
    (and (not (eof-object? line)) (json->scm (open-input-string line)))))

;; Write MESSAGE to PORT as one line, and make sure it has left.
(define (write-message port message)
  (display (scm->json-string message) port)
  (newline port)
  (force-output port))

;; Write one raw LINE to PORT, for the scenarios that have to send something that
;; is not a message at all.
(define (write-line port line)
  (display line port)
  (newline port)
  (force-output port))

;; ====== What the fake host saw ======

;; A one-element vector holding the messages a fake host has read, newest first.
;; It is a vector so that the host thread can extend the log the test thread
;; reads without either of them rebinding a variable.
(define (make-log)
  (vector '()))

;; Add MESSAGE to LOG.
(define (log! log message)
  (vector-set! log 0 (cons message (vector-ref log 0))))

;; The messages in LOG, oldest first.
(define (logged log)
  (reverse (vector-ref log 0)))

;; The requests in LOG, oldest first: the messages that carried a method name.
(define (logged-requests log)
  (filter (lambda (message) (and (list? message) (assoc "method" message)))
          (logged log)))

;; The token of the handshake in HELLO, or @code{#f} when it is not a handshake.
(define (token-of hello)
  (let ((handshake (and (list? hello) (assoc-ref hello "hello"))))
    (and (list? handshake) (assoc-ref handshake "token"))))

;; ====== The fake host ======

;; Answer hello with hello-ack, then hand the connection to SERVE.
;;
;; The token check is the host's, in the same place the host does it: before the
;; ack, so that a rejected handshake is a closed socket rather than an error
;; response.  A fake host that answered a token it does not expect would be
;; testing a protocol nobody wrote.
;;
;; ACCEPTED-TOKEN of @code{#f} is a host that has got no further than accepting
;; the connection: it reads hello and answers nothing, which is what a host still
;; starting looks like and what proves the handshake has a deadline of its own.
;;
;; PROTOCOL is the version the ack names, so that one scenario can disagree with
;; the core on purpose.  ENGINE is the engine the ack names, or `#f' for a host
;; that leaves the field out; the default is the mock, because that is what a
;; host driving the double would say.
(define (run-host listener accepted-token protocol engine serve log)
  (let ((port (car (accept listener))))
    (dynamic-wind
      (lambda () #t)
      (lambda ()
        (let ((hello (read-message port)))
          (log! log hello)
          (cond
            [(not accepted-token) (serve-silence port log)]
            [(not (equal? accepted-token (token-of hello))) (close-port port)]
            [else
              (write-message port
                             (list (cons "hello-ack"
                                         (append (list (cons "protocol" protocol))
                                                 (if engine
                                                   (list (cons "engine" engine))
                                                   '())))))
              (serve port log)])))
      (lambda ()
        (catch #t
               (lambda () (close-port port))
               (lambda (key . arguments) #f))))))

;; Bind a socket, run a fake host on it in a thread, and call THUNK with the path
;; and the log.  Everything is cleaned up whatever THUNK did, and the thread is
;; joined before the next scenario: every fake host here ends when the core closes
;; the connection, and a host still writing after its test has finished is how a
;; closed port shows up in another suite's output.
;;
;; The wind is `dynamic-wind*' rather than `dynamic-wind', and that distinction is
;; the whole of what makes this fixture deterministic.  `veritas-run' runs the
;; tests of a suite concurrently as fibers, and a fiber suspends by unwinding to
;; the scheduler and resumes by winding back in, so a plain `dynamic-wind' runs
;; its after-thunk *every time the task yields* -- and starting the fake host's
;; thread is enough to yield, because spawning waits for the new thread to be
;; ready.  A guard that closes the listener and unlinks the path would then fire
;; in the middle of the scenario, before the scenario had connected: the path it
;; was about to connect to would be gone, and `connect' would report ENOENT on a
;; socket that `bind' had created microseconds earlier.  `dynamic-wind*' skips the
;; guards during those round trips and runs them when the extent is really entered
;; and really left, which is what a bracketing helper inside a fiber needs; the
;; cleanup a failing assertion needs is unchanged, because a raise leaves the
;; extent for real.
(define* (call-with-host accepted-token serve thunk #:key (protocol 1)
                         (engine "mock"))
  (let* ((path (fresh-socket-path))
         (listener (listen-at path))
         (log (make-log)))
    ;; The fake host is only worth running on a socket that is there: a run that
    ;; connected to a path the bind had not left behind would be testing the
    ;; launcher's error path instead of the protocol, so the file's presence is
    ;; checked here rather than assumed.
    (unless (file-exists? path)
      (error "the fake host bound a socket that is not there" path))
    (let ((host-thread #f))
      (dynamic-wind*
       (lambda () #t)
       (lambda ()
         (set! host-thread
               (call-with-new-thread
                (lambda () (run-host listener accepted-token protocol engine serve log))))
         (thunk path log))
       (lambda ()
         (when host-thread
           (catch #t
                  (lambda () (join-thread host-thread))
                  (lambda (key . arguments) #f)))
         (catch #t
                (lambda () (close-port listener))
                (lambda (key . arguments) #f))
         (when (file-exists? path) (delete-file path)))))))

;; A host connection, closed however the body ends, and the body's value.  Every
;; scenario is one of these, which is what keeps a failed assertion from leaving
;; a socket open behind it.  `dynamic-wind*' for the reason given on
;; `call-with-host': with a plain `dynamic-wind' the close would run whenever the
;; fiber yielded inside the conversation, and the rest of that conversation would
;; be talking down a closed port.
(define (call-with-connection path thunk)
  (let ((connection (ipc-connect path %token #:timeout %generous)))
    (dynamic-wind*
     (lambda () #t)
     (lambda () (thunk connection))
     (lambda () (ipc-close connection)))))

;; ====== The scenarios a fake host can run ======

;; A response that succeeded.
(define (answer id value)
  (list (cons "id" id) (cons "ok" #t) (cons "value" value)))

;; A response that failed, as the host writes one.
(define (refusal id kind message reason)
  (list (cons "id" id)
        (cons "ok" #f)
        (cons "error"
              (list (cons "kind" kind)
                    (cons "message" message)
                    (cons "reason" reason)))))

;; The event a page retitling itself produces.
(define (title-event title)
  (list (cons "event" "view.title-changed")
        (cons "view" "v7")
        (cons "title" title)))

;; The event a finished load produces.
(define (load-event url)
  (list (cons "event" "view.load-changed")
        (cons "view" "v7")
        (cons "state" "finished")
        (cons "url" url)))

;; Answer every request with a value: a view handle for view.create and an empty
;; object for anything else, which is what the real host answers (the IPC).
(define (serve-answers port log)
  (let loop ()
    (let ((request (read-message port)))
      (when request
        (log! log request)
        (let ((id (assoc-ref request "id")))
          (write-message port
                         (if (equal? "view.create" (assoc-ref request "method"))
                           (answer id (list (cons "view" "v7")))
                           (answer id '()))))
        (loop)))))

;; Push an event and then answer the first request, then behave like
;; `serve-answers'.  The order is the point: the core is waiting for a response
;; when the event arrives, and the event has to be kept for `ipc-next-event'
;; instead of being lost or mistaken for the answer.
(define (serve-event-then-answers port log)
  (let ((request (read-message port)))
    (when request
      (log! log request)
      (write-message port (title-event "Example Domain"))
      (write-message port (answer (assoc-ref request "id") (list (cons "view" "v7"))))
      (serve-answers port log))))

;; Read everything the core says and answer nothing, which is what a host with a
;; hung engine looks like from the socket.
(define (serve-silence port log)
  (let loop ()
    (let ((request (read-message port)))
      (when request
        (log! log request)
        (loop)))))

;; Read everything the core says and answer each message with an event that
;; counts it.  It is how a scenario waits for the host to have *received*
;; something without polling for it: the event arrives when the message did.
(define (serve-echoing port log)
  (let loop ()
    (let ((message (read-message port)))
      (when message
        (log! log message)
        (write-message port
                       (list (cons "event" "received")
                             (cons "count" (length (logged log)))))
        (loop)))))

;; Refuse the first request with an error body, then answer everything else, so
;; that one scenario can prove both that the failure is delivered and that the
;; connection survives it.
(define (serve-one-refusal port log)
  (let ((request (read-message port)))
    (when request
      (log! log request)
      (write-message port
                     (refusal (assoc-ref request "id")
                              "unknown-method"
                              "the host has no such method"
                              "anansi.view.teleport"))
      (serve-answers port log))))

;; Send a line that is not JSON at all, then stay quiet.  A host cannot send this
;; by accident, but a corrupted stream or a peer that is not an anansi host
;; can, and the core has to name it rather than crash.
(define (serve-garbage port log)
  (write-line port "this line is not JSON")
  (serve-silence port log))

;; Send a line that is JSON but not a message: an object with no envelope in it.
(define (serve-non-message port log)
  (write-line port "{\"greeting\":\"hello\",\"count\":3}")
  (serve-silence port log))

;; Send a response to a request the core never made.
(define (serve-stranger-id port log)
  (let ((request (read-message port)))
    (when request
      (log! log request)
      (write-message port (answer 99 '()))
      (serve-silence port log))))

;; Send two events and then nothing, for the event properties.
(define (serve-two-events port log)
  (write-message port (title-event "First"))
  (write-message port (load-event "https://example.org/"))
  (serve-silence port log))

;; Hold the answer to the first request until a second one arrives, then send
;; both, oldest first: what a host whose engine finally answered looks like after
;; the core gave up on it.
(define (serve-late-answer port log)
  (let ((first (read-message port)))
    (when first
      (log! log first)
      (let ((second (read-message port)))
        (when second
          (log! log second)
          (write-message port (answer (assoc-ref first "id")
                                      (list (cons "view" "late"))))
          (write-message port (answer (assoc-ref second "id")
                                      (list (cons "view" "v8"))))
          (serve-silence port log))))))

;; Answer the first request with a legitimate response padded with spaces to
;; exactly the module's line bound.  JSON allows trailing whitespace, so this is
;; the largest line the core must still read: the bound is a limit, not an
;; off-by-one, and a message right at it is not a message to refuse.
(define (serve-answer-at-the-bound port log)
  (let ((request (read-message port)))
    (when request
      (log! log request)
      (let* ((line (scm->json-string (answer (assoc-ref request "id") '())))
             (padded (string-append line
                                    (make-string (- %line-bound (string-length line))
                                                 #\space))))
        (display padded port)
        (newline port)
        (force-output port))
      (serve-silence port log))))

;; Send one line one character past the bound -- not JSON, and not meant to be --
;; and then a normal response behind it.  A core that refused the first line
;; without draining it would read the tail of the refuse as the next message; the
;; answer behind it is what makes the boundary matter.
(define (serve-line-past-the-bound port log)
  (let ((request (read-message port)))
    (when request
      (log! log request)
      (display (make-string (+ %line-bound 1) #\x) port)
      (newline port)
      (force-output port)
      (write-message port (answer (assoc-ref request "id") '()))
      (serve-silence port log))))

;; ====== The scenarios the tests read ======

;; Round trip: one request of the shape view.create, one event pushed ahead of
;; the answer, and what each side said.
(define (round-trip-run)
  (call-with-host %token
                  serve-event-then-answers
                  (lambda (path log)
                    (call-with-connection
                     path
                     (lambda (connection)
                       (let ((value (ipc-request connection
                                                 "view.create"
                                                 '(("buffer" . "b7")
                                                   ("engine" . "chromium"))
                                                 #:timeout %generous))
                             (event (ipc-next-event connection #:timeout %generous))
                             (seen (car (logged-requests log))))
                         (list (cons "value" value)
                               (cons "event" event)
                               (cons "request" seen))))))))

;; A method that takes no parameters: the request on the wire and the value it
;; answers with.
(define (empty-params-run)
  (call-with-host %token
                  serve-answers
                  (lambda (path log)
                    (call-with-connection
                     path
                     (lambda (connection)
                       (let ((value (ipc-request connection
                                                 "quit"
                                                 '()
                                                 #:timeout %generous)))
                         (list (cons "value" value)
                               (cons "request" (car (logged-requests log))))))))))

;; A request to a host that never answers: how it failed and how long it took.
(define (silent-request-run)
  (call-with-host %token
                  serve-silence
                  (lambda (path log)
                    (call-with-connection
                     path
                     (lambda (connection)
                       (let* ((started (milliseconds))
                              (failure (caught
                                        (lambda ()
                                          (ipc-request connection
                                                       "quit"
                                                       '()
                                                       #:timeout %deadline))))
                              (elapsed (- (milliseconds) started)))
                         (list (cons "failure" failure)
                               (cons "elapsed" elapsed))))))))

;; A handshake with a host that never answers: how it failed and how long it took.
(define (silent-handshake-run)
  (call-with-host #f
                  serve-silence
                  (lambda (path log)
                    (let* ((started (milliseconds))
                           (failure (caught
                                     (lambda ()
                                       (ipc-connect path %token
                                                    #:timeout %deadline))))
                           (elapsed (- (milliseconds) started)))
                      (list (cons "failure" failure)
                            (cons "elapsed" elapsed))))))

;; A refused request, and then a request the same connection still answers.
(define (unknown-method-run)
  (call-with-host %token
                  serve-one-refusal
                  (lambda (path log)
                    (call-with-connection
                     path
                     (lambda (connection)
                       (let ((failure (caught
                                       (lambda ()
                                         (ipc-request connection
                                                      "anansi.view.teleport"
                                                      '()
                                                      #:timeout %generous)))))
                         (list (cons "failure" failure)
                               (cons "later"
                                     (outcome
                                      (lambda ()
                                        (ipc-request connection
                                                     "quit"
                                                     '()
                                                     #:timeout %generous)))))))))))

;; A host that answers with a line that is not JSON.
(define (garbage-run)
  (call-with-host %token
                  serve-garbage
                  (lambda (path log)
                    (call-with-connection
                     path
                     (lambda (connection)
                       (list (cons "failure"
                                   (caught
                                    (lambda ()
                                      (ipc-request connection
                                                   "quit"
                                                   '()
                                                   #:timeout %generous))))))))))

;; A host that answers with JSON that is not a message.
(define (non-message-run)
  (call-with-host %token
                  serve-non-message
                  (lambda (path log)
                    (call-with-connection
                     path
                     (lambda (connection)
                       (list (cons "failure"
                                   (caught
                                    (lambda ()
                                      (ipc-request connection
                                                   "quit"
                                                   '()
                                                   #:timeout %generous))))))))))

;; A host that answers a request id the core never sent.
(define (stranger-id-run)
  (call-with-host %token
                  serve-stranger-id
                  (lambda (path log)
                    (call-with-connection
                     path
                     (lambda (connection)
                       (list (cons "failure"
                                   (caught
                                    (lambda ()
                                      (ipc-request connection
                                                   "quit"
                                                   '()
                                                   #:timeout %generous))))))))))

;; A handshake the host agrees to at a version this core does not speak.
(define (wrong-version-run)
  (call-with-host %token
                  serve-silence
                  (lambda (path log)
                    (list (cons "failure"
                                (caught
                                 (lambda ()
                                   (ipc-connect path %token
                                                #:timeout %generous))))))
                  #:protocol 2))

;; A handshake the host refuses: how it failed and how long the core waited.
(define (wrong-token-run)
  (call-with-host %other-token
                  serve-answers
                  (lambda (path log)
                    (let* ((started (milliseconds))
                           (failure (caught
                                     (lambda ()
                                       (ipc-connect path %token
                                                    #:timeout %generous))))
                           (elapsed (- (milliseconds) started)))
                      (list (cons "failure" failure)
                            (cons "elapsed" elapsed))))))

;; Two events and an idle connection afterwards.
(define (two-events-run)
  (call-with-host %token
                  serve-two-events
                  (lambda (path log)
                    (call-with-connection
                     path
                     (lambda (connection)
                       (let ((first (ipc-next-event connection #:timeout %generous))
                             (second (ipc-next-event connection #:timeout %generous))
                             (idle (caught
                                    (lambda ()
                                      (ipc-next-event connection
                                                      #:timeout %deadline)))))
                         (list (cons "first" first)
                               (cons "second" second)
                               (cons "idle" idle))))))))

;; A request the core gives up on, whose answer then arrives while the next
;; request is waiting: the abandoned answer has to be dropped, not mistaken for
;; the answer the core is waiting for.
(define (late-answer-run)
  (call-with-host %token
                  serve-late-answer
                  (lambda (path log)
                    (call-with-connection
                     path
                     (lambda (connection)
                       (let ((failure (caught
                                       (lambda ()
                                         (ipc-request connection
                                                      "view.create"
                                                      '()
                                                      #:timeout %deadline)))))
                         (list (cons "failure" failure)
                               (cons "next"
                                     (outcome
                                      (lambda ()
                                        (ipc-request connection
                                                     "view.create"
                                                     '()
                                                     #:timeout %generous)))))))))))

;; A message the core sends on its own account, and what closing twice does.
(define (send-and-close-run)
  (call-with-host %token
                  serve-echoing
                  (lambda (path log)
                    (let ((connection (ipc-connect path %token #:timeout %generous)))
                      (ipc-send connection
                                (list (cons "event" "view.show")
                                      (cons "view" "v9")
                                      (cons "rect" #(0 48 1280 672))))
                      (let ((received (ipc-next-event connection #:timeout %generous))
                            (seen (cadr (logged log))))
                        (ipc-close connection)
                        (list (cons "received" received)
                              (cons "event-name" (assoc-ref seen "event"))
                              (cons "event-view" (assoc-ref seen "view"))
                              (cons "second-close"
                                    (caught (lambda () (ipc-close connection))))
                              (cons "after-close"
                                    (caught
                                     (lambda ()
                                       (ipc-request connection
                                                    "quit"
                                                    '()
                                                    #:timeout %deadline))))
                              ;; Reading is the other half of the contract: a
                              ;; closed connection must say so through the
                              ;; transport's own vocabulary, not through a raw
                              ;; port error from Guile.
                              (cons "after-close-event"
                                    (caught
                                     (lambda ()
                                       (ipc-next-event connection
                                                       #:timeout %deadline))))))))))

;; The engine a host named in its handshake, or `#f' when it left the field out.
(define (host-engine-run engine)
  (call-with-host %token
                  serve-answers
                  (lambda (path log)
                    (call-with-connection
                     path
                     (lambda (connection)
                       (list (cons "engine" (ipc-host-engine connection))))))
                  #:engine engine))

;; One request answered by a line padded to exactly the module's bound: the
;; value it returns, or the failure that refused it.
(define (at-the-bound-run)
  (call-with-host %token
                  serve-answer-at-the-bound
                  (lambda (path log)
                    (call-with-connection
                     path
                     (lambda (connection)
                       (list (cons "outcome"
                                   (outcome
                                    (lambda ()
                                      (ipc-request connection
                                                   "quit"
                                                   '()
                                                   #:timeout %generous))))))))))

;; One request answered by a line one character past the bound, with a normal
;; answer behind it: how the refusal is named.
(define (past-the-bound-run)
  (call-with-host %token
                  serve-line-past-the-bound
                  (lambda (path log)
                    (call-with-connection
                     path
                     (lambda (connection)
                       (list (cons "failure"
                                   (caught
                                    (lambda ()
                                      (ipc-request connection
                                                   "quit"
                                                   '()
                                                   #:timeout %generous))))))))))

;; A refused line, and where the stream stands afterwards.
;;
;; The reader is the module's own, given a bound small enough to read by eye: a
;; line of nine characters against a bound of eight, and a normal line behind it.
;; The second answer is the property -- the refused line is drained, so what
;; follows is a whole line and not the tail of the refuse -- and it is why the
;; reader is reached for directly: over the reader, an oversize line faults the
;; connection for good, so no caller above it can observe this.
(define (reader-past-the-bound-run)
  (let* ((ports (pipe))
         (reader (car ports))
         (writer (cdr ports))
         (read-line-bounded (ipc-private 'read-line-bounded)))
    (dynamic-wind*
     (lambda () #t)
     (lambda ()
       (display (string-append (make-string 9 #\x) "\n" "{\"id\":1}\n") writer)
       (force-output writer)
       (list (cons "first" (read-line-bounded reader 8))
             (cons "second" (read-line-bounded reader 8))))
     (lambda ()
       (catch #t (lambda () (close-port reader)) (lambda (key . arguments) #f))
       (catch #t (lambda () (close-port writer)) (lambda (key . arguments) #f))))))

;; ====== The suite ======

(define ipc-suite
  (suite "the core's connection to the host"
    (test "the core's engine vocabulary is the schema's"
      ;; The same list decides what a buffer may record, what the engine kind
      ;; accepts and what a hello-ack may announce; a schema change that did not
      ;; reach it would be a protocol the core speaks only partly.
      (let* ((document (call-with-input-file "protocol/schema.json" json->scm))
             (declared (assoc-ref (assoc-ref (assoc-ref document "$defs") "engine") "enum")))
        (assert-equal #:expect (vector->list declared)
          #:got engine-names
          #:name "$defs.engine and the core's list are the same names, in the same order")))
    (test "the host's engine in hello-ack is readable, and optional"
      (assert-equal #:expect "mock"
        #:got (assoc-ref (host-engine-run "mock") "engine")
        #:name "a host that names its engine is read as that engine")
      (assert-equal #:expect #f
        #:got (assoc-ref (host-engine-run #f) "engine")
        #:name "an older host that names none leaves the core's default alone")
      ;; A name outside the schema's enum is a malformed handshake, not a session
      ;; error later: the connection never becomes usable with an engine no
      ;; `view.create' could ask for.
      (let ((failure (caught (lambda () (host-engine-run "foo")))))
        (assert-true (ipc-error? failure)
          #:name "an engine outside the protocol's vocabulary fails the handshake")
        (assert-equal #:expect 'malformed
          #:got (and failure (ipc-error-kind failure))
          #:name "as the malformed handshake it is")
        (assert-true (and (string-contains (ipc-error-message failure) "engine") #t)
          #:name "the sentence says which field was wrong")))
    (test "a request returns the host's value, with the id and parameters the core sent"
      (let ((run (round-trip-run)))
        (assert-equal #:expect "v7"
          #:got (assoc-ref (assoc-ref run "value") "view")
          #:name "the response's value is returned")
        (assert-equal #:expect "view.create"
          #:got (assoc-ref (assoc-ref run "request") "method")
          #:name "the host saw the method the core sent")
        (assert-equal #:expect 1
          #:got (assoc-ref (assoc-ref run "request") "id")
          #:name "the first id the core mints is 1")
        (assert-equal #:expect "b7"
          #:got (assoc-ref (assoc-ref (assoc-ref run "request") "params") "buffer")
          #:name "the host saw the buffer parameter")
        (assert-equal #:expect "chromium"
          #:got (assoc-ref (assoc-ref (assoc-ref run "request") "params") "engine")
          #:name "the host saw the engine parameter")
        (assert-equal #:expect "view.title-changed"
          #:got (assoc-ref (assoc-ref run "event") "event")
          #:name
          "an event that arrived while a request was in flight is delivered afterwards")
        (assert-equal #:expect "Example Domain"
          #:got (assoc-ref (assoc-ref run "event") "title")
          #:name "the event's payload is delivered with it")))
    (test "a method that takes no parameters still carries an empty params object"
      (let ((run (empty-params-run)))
        (assert-equal #:expect '()
          #:got (assoc-ref run "value")
          #:name "an empty object answer is the empty list")
        (assert-equal #:expect '()
          #:got (assoc-ref (assoc-ref run "request") "params")
          #:name
          "the host received params as an empty object, not an absent field")))
    (test "a host that never answers makes a request fail as timeout, at the deadline"
      (let* ((run (silent-request-run))
             (failure (assoc-ref run "failure")))
        (assert-true (ipc-error? failure)
          #:name "the request failed with an ipc-error")
        (assert-equal #:expect 'timeout
          #:got (ipc-error-kind failure)
          #:name "the kind is timeout")
        (assert-in-range #:min (- %deadline 10)
          #:max (* 10 %deadline)
          #:got (assoc-ref run "elapsed")
          #:name
          "the wait lasted about the deadline, not nothing and not ten times it")))
    (test "a host that never answers makes the handshake fail as timeout"
      (let* ((run (silent-handshake-run))
             (failure (assoc-ref run "failure")))
        (assert-equal #:expect 'timeout
          #:got (ipc-error-kind failure)
          #:name "the handshake reports timeout")
        (assert-in-range #:min (- %deadline 10)
          #:max (* 10 %deadline)
          #:got (assoc-ref run "elapsed")
          #:name "the handshake waited about the deadline and then gave up")))
    (test "an unknown method is named by the host, and the connection survives it"
      (let* ((run (unknown-method-run))
             (failure (assoc-ref run "failure")))
        (assert-true (ipc-error? failure)
          #:name "the refusal is an ipc-error")
        (assert-equal #:expect 'unknown-method
          #:got (ipc-error-kind failure)
          #:name "the kind is the one the host named")
        (assert-equal #:expect "the host has no such method"
          #:got (ipc-error-message failure)
          #:name "the host's message survives")
        (assert-equal #:expect "anansi.view.teleport"
          #:got (ipc-error-reason failure)
          #:name "the host's reason survives")
        (assert-equal #:expect #t
          #:got (car (assoc-ref run "later"))
          #:name "a later request on the same connection still works")
        (assert-equal #:expect '()
          #:got (cdr (assoc-ref run "later"))
          #:name "and it answers with the empty object the host sent")))
    (test "a line that is not JSON is reported as malformed, not crashed on"
      (let ((failure (assoc-ref (garbage-run) "failure")))
        (assert-true (ipc-error? failure)
          #:name "the bad line is an ipc-error")
        (assert-equal #:expect 'malformed
          #:got (ipc-error-kind failure)
          #:name "the kind is malformed")
        (assert-equal #:expect "this line is not JSON"
          #:got (ipc-error-reason failure)
          #:name "the offending line is quoted in the reason")))
    (test "a line that is JSON but not a message is reported as malformed"
      (let ((failure (assoc-ref (non-message-run) "failure")))
        (assert-equal #:expect 'malformed
          #:got (ipc-error-kind failure)
          #:name "JSON that is not a message is named as malformed")
        (assert-equal #:expect "the host sent JSON that is not an anansi message"
          #:got (ipc-error-message failure)
          #:name "the message says the line was not a message")))
    (test "a response to a request the core never sent is malformed, not accepted"
      (let ((failure (assoc-ref (stranger-id-run) "failure")))
        (assert-equal #:expect 'malformed
          #:got (ipc-error-kind failure)
          #:name "an answer to no question is a protocol fault")
        (assert-matches #:pattern (make-regexp "99")
          #:got (ipc-error-message failure)
          #:name "the message names the id that answered nothing")))
    (test "a host that answers a protocol version this core does not speak is refused"
      (let ((failure (assoc-ref (wrong-version-run) "failure")))
        (assert-true (ipc-error? failure)
          #:name "the disagreement is an ipc-error")
        (assert-equal #:expect 'unsupported-version
          #:got (ipc-error-kind failure)
          #:name "the kind is the one the schema names for this moment")
        (assert-matches #:pattern (make-regexp "2")
          #:got (ipc-error-message failure)
          #:name "the sentence names the version the host agreed to")))
    (test "a host that rejects the token closes the socket instead of hanging"
      (let* ((run (wrong-token-run))
             (failure (assoc-ref run "failure")))
        (assert-true (ipc-error? failure)
          #:name "the refused handshake raises an ipc-error")
        (assert-equal #:expect 'closed
          #:got (ipc-error-kind failure)
          #:name "a handshake the host refuses is a closed socket")
        (assert-in-range #:min 0
          #:max (* 10 %deadline)
          #:got (assoc-ref run "elapsed")
          #:name "the failure arrives at once instead of at the deadline")))
    (test "a late answer to a request that timed out is dropped, not delivered"
      (let* ((run (late-answer-run))
             (failure (assoc-ref run "failure"))
             (next (assoc-ref run "next")))
        (assert-equal #:expect 'timeout
          #:got (ipc-error-kind failure)
          #:name "the first request timed out as asked")
        (assert-true (car next)
          #:name "the next request succeeded rather than faulting")
        (assert-equal #:expect "v8"
          #:got (assoc-ref (cdr next) "view")
          #:name "it got its own answer, not the abandoned one")))
    (test "a message that expects no answer is sent, and a closed connection stays closed"
      (let ((run (send-and-close-run)))
        (assert-equal #:expect "view.show"
          #:got (assoc-ref run "event-name")
          #:name "the host received the message the core sent")
        (assert-equal #:expect "v9"
          #:got (assoc-ref run "event-view")
          #:name "the message's fields arrived with it")
        (assert-equal #:expect "received"
          #:got (assoc-ref (assoc-ref run "received") "event")
          #:name "the connection still reads events after a send")
        (assert-false (ipc-error? (assoc-ref run "second-close"))
          #:name "closing a closed connection is not an error")
        (assert-equal #:expect 'closed
          #:got (ipc-error-kind (assoc-ref run "after-close"))
          #:name "a request on a closed connection names it closed")
        (assert-equal #:expect 'closed
          #:got (ipc-error-kind (assoc-ref run "after-close-event"))
          #:name "reading a closed connection names it closed, not a port error")))
    (test "events are delivered in order, and an idle connection times out"
      (let ((run (two-events-run)))
        (assert-equal #:expect "view.title-changed"
          #:got (assoc-ref (assoc-ref run "first") "event")
          #:name "the first event is the first one sent")
        (assert-equal #:expect "view.load-changed"
          #:got (assoc-ref (assoc-ref run "second") "event")
          #:name "the second event is the second one sent")
        (assert-equal #:expect "https://example.org/"
          #:got (assoc-ref (assoc-ref run "second") "url")
          #:name "an event's payload arrives with it")
        (assert-equal #:expect 'timeout
          #:got (ipc-error-kind (assoc-ref run "idle"))
          #:name "nothing left to read is a timeout, not a hang")))
    (test "a line at the length bound is read, and one character past it is refused by name"
      ;; Both directions at once, because a bound that refuses a legitimate
      ;; message at the limit and a check that accepts one past it are the same
      ;; bug seen from two sides.
      (let ((at (assoc-ref (at-the-bound-run) "outcome")))
        (assert-true (car at)
          #:name "a response padded to exactly the bound is read")
        (assert-equal #:expect '()
          #:got (cdr at)
          #:name "and the value it carried arrives"))
      (let ((failure (assoc-ref (past-the-bound-run) "failure")))
        (assert-true (ipc-error? failure)
          #:name "a line one character past the bound fails")
        (assert-equal #:expect 'malformed
          #:got (ipc-error-kind failure)
          #:name "as the malformed line it is")
        (assert-true (and (string-contains (ipc-error-message failure)
                                           (number->string %line-bound))
                       #t)
          #:name "the sentence names the bound the host crossed")
        (assert-matches #:pattern (make-regexp "stopped reading")
          #:got (ipc-error-reason failure)
          #:name "the reason says reading stopped at the bound")))
    (test "a refused line leaves the stream on the next line, not mid-line"
      (let ((run (reader-past-the-bound-run)))
        (assert-equal #:expect '(too-long . 9)
          #:got (assoc-ref run "first")
          #:name "a line past the bound is reported as the bound plus one character")
        (assert-equal #:expect '(line . "{\"id\":1}")
          #:got (assoc-ref run "second")
          #:name "the line behind it is read whole, not as the refused line's tail")))))

(define (spec)
  (veritas-run ipc-suite))
