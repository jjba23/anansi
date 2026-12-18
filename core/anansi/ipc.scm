;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The core's half of the IPC contract (README.md, the IPC).
;;
;; The core and the host are two processes that speak one language: UTF-8,
;; newline-delimited JSON, exactly one message per line.  `protocol/schema.json'
;; is the language; this module is the core's reader and writer of it, and
;; nothing more.  It knows how to open the socket the launcher pointed it at,
;; prove who it is with the handshake token, send a request and wait for the
;; reply that carries the same id, hand back the events the host pushes, and
;; report every failure as a named kind rather than as silence.
;;
;; Four decisions shape the code below, and each of them is a consequence of the
;; design document rather than of taste.
;;
;; One connection, one writer, one reader.  The launcher starts exactly one core
;; and one host, and v0 opens exactly one socket (the processes).  Nothing here
;; pools, retries or reconnects: a reconnect loses the conversation the core was
;; having with a live browser, so it is a policy decision for the launcher and
;; the event loop, not something a transport module may invent.  The connection
;; is therefore a value with the socket in it, and this module keeps no state of
;; its own outside that value -- the one exception is the process's SIGPIPE
;; disposition, which is set once, for a reason spelled out where it happens.
;;
;; The core owns the ids and the deadlines.  `protocol/schema.json' gives the id
;; to the core (`$defs.requestId') because the id is bookkeeping and the host
;; only echoes it; this module mints them, one at a time, and matches the reply
;; to the request by that number instead of by arrival order.  A response whose
;; id answers nothing in flight is a protocol fault, never a message to guess
;; about, and a request that times out is forgotten rather than waited on: an
;; engine that hangs must cost the core one abandoned request, not the whole
;; connection (the failure model).
;;
;; Timeouts are real.  Every wait here has a deadline and asks the operating
;; system to sleep until the socket is readable or the deadline passes, so a
;; host that says nothing costs the core no CPU, and a host that says nothing
;; forever is reported as `timeout' at roughly the moment the caller asked for.
;; The wait is `(ice-9 poll)' over the socket *port* rather than over its file
;; descriptor: a descriptor-only poll would report "nothing yet" for a line the
;; port had already read out of the kernel and was holding in its own buffer,
;; which is how a poll loop deadlocks against its own reader.
;;
;; The line bound is held *before* the allocation, not after it.  A line is read
;; one character at a time into a ceiling of `%max-line-length' characters, plus
;; the single character that proves a line is longer than that; the rest of a
;; refused line is discarded up to its newline, so the buffer a peer can make
;; this process hold is fixed no matter what it sends.  The reader this replaced
;; read the whole line and then checked its length, which had already paid the
;; allocation the bound exists to refuse -- so the bound is a property of the
;; reader now, and `next-message' is only where it is reported.
;;
;; Nothing here runs on a frame or an input path.  This module is on the command
;; path only (the three paths): a keystroke, a scroll or a frame may not wait on it,
;; which is the same reason the module opens no thread and offers no callback.
;; A caller with several things to watch belongs in the event loop of
;; `docs/core.md`, and that loop will want `ipc-next-event' with a deadline of
;; its own.
;;
;; The module needs guile-json, which is where the two processes' shared
;; notation is decoded.  Objects arrive as association lists with string keys,
;; arrays as vectors, JSON null as the symbol `null' and numbers as numbers;
;; that is what every value that crosses here looks like, and it is stated once,
;; in the docstrings, so no caller has to rediscover it.

(define-module (anansi ipc)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-1)
  #:use-module (ice-9 q)
  #:use-module (ice-9 poll)
  #:use-module (json)
  #:use-module (anansi api)
  #:use-module ((anansi engines) #:select (engine-names engine-name?))
  #:use-module ((anansi failures)
                #:select (make-ipc-error
                          ipc-error?
                          ipc-error-kind
                          ipc-error-message
                          ipc-error-reason))
  #:export (ipc-connect
            ipc-request
            ipc-next-event
            ipc-send
            ipc-close
            ipc-connection?
            ipc-host-engine)
  ;; The failure accessors are the failures module's; this module re-exports them
  ;; because a caller that catches `ipc-error' imports its vocabulary from the
  ;; transport that raised it.
  #:re-export (ipc-error?
               ipc-error-kind
               ipc-error-message
               ipc-error-reason))

;; ====== The protocol this module speaks ======

;; The one protocol version this core speaks, as `protocol/schema.json' declares
;; it in `$defs.protocolVersion'.  It is compared with the host's answer and
;; never parsed: a peer that declares another number is a named failure
;; (`unsupported-version'), not a reason to try anyway.
(define %protocol-version
  1)

;; The name the core gives itself in the handshake, so that a host's log and a
;; process listing agree about who is on the other end of the socket.
(define %name
  "anansi-core")

;; How long a handshake, a request or an event wait may take, in milliseconds,
;; when the caller does not say.  A command is a human action (the processes), so
;; five seconds is generous for an answer and short enough that a broken host is
;; reported while the user is still looking at the window.
(define %default-timeout
  5000)

;; The longest line this module will read, in characters.  The schema asks for
;; messages to be size-bounded (the IPC); a message that names a buffer, a
;; view and a script is a few kilobytes, so a line past this bound is not a
;; message this core is going to read whatever it claims to be.
;;
;; It is a bound on what this module *holds*, not only on what it accepts: see
;; `read-line-bounded' below, which stops at this many characters and reports the
;; one that proved the line was longer instead of keeping the rest of it.
(define %max-line-length
  (* 1024 1024))

;; ====== Time ======

;; Milliseconds from an arbitrary origin, for deadlines.  Monotonic in practice
;; and immune to the wall clock being corrected under a running browser, which
;; is why it is preferred to `current-time' here.
(define (now)
  (inexact->exact (round (/ (* 1000 (get-internal-real-time))
                            internal-time-units-per-second))))

;; The absolute deadline a `#:timeout' of TIMEOUT milliseconds stands for, or
;; `#f' when the caller asked to wait without one.  A `#f' deadline is what an
;; event loop wants and a request never should; a negative or non-integral
;; timeout is a caller's bug and is named as such rather than rounded.
(define (deadline-of procedure timeout)
  (cond
    [(not timeout) #f]
    [(and (integer? timeout) (>= timeout 0)) (+ (now) timeout)]
    [else
      (raise-error
       'malformed
       (format #f
               "~a was given a timeout of ~s, which is not a whole number of milliseconds"
               procedure
               timeout)
       #f)]))

;; The sentence a timed-out wait reports.  It names the budget the caller set,
;; because "nothing arrived" and "nothing arrived in 5 seconds" send a reader to
;; two different places.
(define (timeout-message budget what)
  (if budget
    (format #f "~a did not arrive within ~a milliseconds" what budget)
    (format #f "~a did not arrive" what)))

;; ====== The connection ======

;; One failure is `(anansi failures)'s record, re-exported below; it lives
;; there so a command can recognise one without importing this transport.
;;
;; One connection to the host: the socket, the poll set that waits on it, the
;; events nobody has read yet, the next id to mint, the ids whose caller gave up
;; at its deadline, the engine the host said it drives (or `#f' when it said
;; nothing), and the two flags that say the conversation is over and why.
;;
;; ABANDONED holds the ids of requests that timed out, so that a late answer to
;; one of them is dropped instead of being mistaken for the answer to the
;; request that is waiting now.  It is a short bounded list because a request
;; that timed out will not be answered in an hour either, and a core that has
;; been up for a week must not remember every timeout it ever had.
(define-record-type <ipc-connection>
  (%make-connection socket poll-set abandoned events next-id host-engine closed fault)
  %ipc-connection?
  (socket connection-socket)
  (poll-set connection-poll-set)
  (abandoned connection-abandoned set-connection-abandoned!)
  (events connection-events)
  (next-id connection-next-id set-connection-next-id!)
  (host-engine connection-host-engine set-connection-host-engine!)
  (closed connection-closed set-connection-closed!)
  (fault connection-fault set-connection-fault!))

;; How many abandoned request ids one connection remembers.  The list exists to
;; recognise a late answer, and a late answer comes within the host's own timeout
;; or not at all.
(define %abandoned-limit
  64)

;; ====== Raising and catching ======

;; Raise the failure KIND (a symbol) with MESSAGE and REASON.
;;
;; The condition is thrown with the key `ipc-error' and the record as its single
;; value, so a caller catches it with `(catch 'ipc-error thunk handler)' and the
;; handler receives the record.  A bare record cannot be `raise'd in Guile 3 --
;; the runtime expects an exception object there -- so `throw' is the honest
;; way to hand a typed value to a caller without inventing a condition type for
;; four fields.
(define (raise-error kind message reason)
  (throw 'ipc-error (make-ipc-error kind message reason)))

;; Record a permanent protocol fault and raise it.  A line that is not a message
;; means the two sides no longer agree about what they are saying, and there is
;; no way to resynchronise a conversation in which one end cannot tell where the
;; next message starts; so the fault is remembered and every later call on this
;; connection reports it, instead of skipping the line and hoping.
(define (report-fault connection kind message reason)
  (let ((error (make-ipc-error kind message reason)))
    (set-connection-fault! connection error)
    (throw 'ipc-error error)))

;; The `strerror' text of a caught `system-error', or `#f' when the details do
;; not carry an errno to translate (a port that is already closed, say).
(define (system-error-detail arguments)
  (let ((errno (and (list? arguments)
                 (>= (length arguments) 4)
                 (list-ref arguments 3))))
    (and (pair? errno)
      (integer? (car errno))
      (strerror (car errno)))))

;; ====== The socket ======

;; A host that has gone away is a normal failure (the failure model), and writing to
;; its socket would otherwise raise SIGPIPE and kill the core outright instead
;; of reporting `closed' to the caller.  The disposition is process-wide, so it
;; is set once, on the first connection, and a failure to set it is not fatal.
(define (ignore-sigpipe!)
  (catch #t
         (lambda () (sigaction SIGPIPE SIG_IGN) #t)
         (lambda (key . arguments) #f)))

;; Close SOCKET whatever state it is in, and say nothing when the close fails: a
;; socket that is already gone is what the close was asking for.
(define (close-quietly! socket)
  (catch #t
         (lambda () (close-port socket))
         (lambda (key . arguments) #f)))

;; Connect to the host's Unix domain socket at SOCKET-PATH, or raise `closed'
;; naming the path and the operating system's own reason.  Both halves matter:
;; the path is what the launcher can check, and the reason is what tells a
;; missing socket from a refused one.
(define (open-socket socket-path)
  (let ((endpoint (socket AF_UNIX SOCK_STREAM 0)))
    (catch 'system-error
           (lambda ()
             (connect endpoint AF_UNIX socket-path)
             endpoint)
           (lambda (key . arguments)
             (close-quietly! endpoint)
             (raise-error
              'closed
              (format #f "the host is not listening on ~a" socket-path)
              (system-error-detail arguments))))))

;; ====== Reading one message ======

;; Wait until the connection has something to read, or until DEADLINE (an
;; absolute millisecond count, or `#f' for no deadline) passes.  Returns `#t'
;; when the socket is readable and `#f' on a timeout; it never busy-waits, since
;; the time is spent inside the operating system's poll.
;;
;; The poll set holds the socket port, not its file descriptor, on purpose:
;; Guile's poll then counts the bytes the port has already buffered as readable,
;; which is what keeps a line that arrived with the previous one from looking
;; like a line that has not arrived.
(define (wait-readable connection deadline)
  (let ((left (if deadline (max 0 (- deadline (now))) -1)))
    (> (poll (connection-poll-set connection) left) 0)))

;; Is NAME a field of this message?  Presence is asked separately from value
;; because `protocol/schema.json' distinguishes the two: a request whose params
;; is absent is malformed, and `#f' is a legitimate value in a response.
(define (has-field? message name)
  (and (assoc name message) #t))

;; The value of NAME in MESSAGE, or `#f' when the message does not carry it.
(define (field message name)
  (let ((pair (assoc name message)))
    (and pair (cdr pair))))

;; Everyone a message may be addressed to: the four envelopes the schema
;; discriminates on (the IPC).  JSON that carries none of them is an object,
;; not a message, and saying so is more useful than reporting it as an answer to
;; the wrong question.
(define %envelopes
  '("hello" "hello-ack" "id" "event"))

;; Is MESSAGE an association list with one of the protocol's envelopes in it?
(define (enveloped? message)
  (and (list? message)
    (every pair? message)
    (any (lambda (name) (assoc name message)) %envelopes)))

;; Decode one line into an association list, or fault: the line is not JSON, or
;; it is JSON that is not a message.  The offending line travels in the reason so
;; that a log and a bug report can quote what actually arrived.
(define (decoded-line connection line)
  (let ((message (catch #t
                        (lambda () (json->scm (open-input-string line)))
                        (lambda (key . arguments)
                          (report-fault connection
                                        'malformed
                                        "the host sent a line that is not JSON"
                                        line)))))
    (if (enveloped? message)
      message
      (report-fault connection
                    'malformed
                    "the host sent JSON that is not an anansi message"
                    line))))

;; Read one line from PORT, holding at most LIMIT characters of it.
;;
;; The answer is one of three things, and the caller decides what each means:
;;
;; - `(cons 'line TEXT)' -- one line, without its newline, which is exactly what
;;   `read-line' returned.  At end of file a partial line is still a line,
;;   because that is what the reader this replaced did: a caller that receives a
;;   truncated frame should hear it from the JSON reader, which names the line it
;;   could not read;
;; - `(cons 'too-long COUNT)' -- the line was longer than LIMIT characters.
;;   COUNT is LIMIT + 1, the bound plus the one character that proved the line
;;   was over it, and that character is the only part of an oversize line this
;;   reader keeps; the rest is discarded (see `discard-line') so the stream is
;;   left on a line boundary;
;; - the eof object -- there was nothing left to read.
;;
;; The order of the conditions is the whole point: a character is written only
;; when it is known to fit, so the buffer never grows past LIMIT, and the one
;; character past the bound is held as a number rather than as memory.  A reader
;; that collected the line and checked `string-length' afterwards -- the shape
;; this replaced -- would have allocated the whole line first, which is the
;; allocation a peer that never sends a newline is asking for.
;;
;; `(ice-9 rdelim)' is no longer imported here for the same reason: `read-line'
;; has no bound, so a bounded line is a different reader and not a checked call
;; to that one.
(define (read-line-bounded port limit)
  (let ((text (open-output-string)))
    (let loop ((held 0))
      (let ((character (read-char port)))
        (cond
          [(eof-object? character)
           (if (zero? held)
             character
             (cons 'line (get-output-string text)))]
          [(char=? character #\newline)
           (cons 'line (get-output-string text))]
          [(>= held limit)
           (discard-line port)
           (cons 'too-long (+ limit 1))]
          [else
            (write-char character text)
            (loop (+ held 1))])))))

;; Read and drop characters up to and including the next newline, or until the
;; peer stops talking.
;;
;; A refused line must not leave the stream in the middle of itself: the next
;; line is a new message, and a reader that stopped at the bound would hand the
;; remains of the refused line to whoever read next.  The drain is why an
;; oversize line costs a named fault and not a desynchronised conversation.  It
;; holds one character at a time and nothing else, so a line that never ends
;; costs memory of a constant size; it can still cost *time*, which is exactly
;; the wait the unbounded reader this replaced had, against a peer the launcher
;; started on a socket only its owner can open.
(define (discard-line port)
  (let loop ()
    (let ((character (read-char port)))
      (cond
        [(eof-object? character) #t]
        [(char=? character #\newline) #t]
        [else (loop)]))))

;; Read the next message from the host, waiting at most until DEADLINE for it and
;; naming BUDGET in the message a timeout reports.
;;
;; This is the one place that turns the wire into values, so it is also the one
;; place that can say the conversation is over: a remembered fault, a closed
;; socket and a line past the size bound are all reported here, and every caller
;; above only has to decide what the message means.
(define (next-message connection deadline budget what)
  (let ((fault (connection-fault connection)))
    (cond
      [fault (throw 'ipc-error fault)]
      [(connection-closed connection)
       (raise-error 'closed "the connection to the host is closed" #f)]
      [(not (wait-readable connection deadline))
       (raise-error 'timeout (timeout-message budget what) #f)]
      [else
        ;; The socket can be closed between the poll and the read -- by a
        ;; concurrent `ipc-close' in another thread or fiber.  Guile then raises
        ;; its own port error, which is not this transport's vocabulary; a
        ;; caller that catches `ipc-error' would miss it.  The close is the
        ;; fact to report, so every failure to read an open-at-poll socket is
        ;; the named `closed' above.
        ;;
        ;; The bounded reader runs inside that catch, and it is the only reader
        ;; this module has: the bound is enforced where the characters are kept,
        ;; so there is no second path that could collect a line first and ask
        ;; how long it was afterwards.
        (let ((read (catch #t
                           (lambda ()
                             (read-line-bounded (connection-socket connection)
                                                %max-line-length))
                           (lambda (key . arguments)
                             (unless (connection-closed connection)
                               (set-connection-closed! connection #t))
                             (raise-error
                              'closed
                              "the host's socket could not be read"
                              (system-error-detail arguments))))))
          (cond
            [(eof-object? read)
             (set-connection-closed! connection #t)
             (raise-error
              'closed
              "the host closed the connection without answering" #f)]
            [(eq? (car read) 'too-long)
             ;; The sentence names the bound rather than the line's true length,
             ;; because the true length is the one number this core declined to
             ;; learn: knowing it would mean holding the line it refused.  The
             ;; reason says where reading stopped, so a log line distinguishes
             ;; "the peer sent a wall of bytes" from "the peer sent a frame this
             ;; side cannot parse".
             (report-fault
              connection
              'malformed
              (format #f "the host sent a line longer than ~a characters"
                      %max-line-length)
              (format #f
                      "the core stopped reading it at its ~a-character bound"
                      %max-line-length))]
            [else (decoded-line connection (cdr read))]))])))

;; ====== Writing one message ======

;; Send one association list to the host as one line of JSON.  A message that
;; cannot be serialised is a bug in the caller, so it is reported as `malformed'
;; with a sentence saying so instead of arriving at the host as half a line.
(define (write-message connection message)
  (when (connection-closed connection)
    (raise-error 'closed "the connection to the host is closed" #f))
  (let ((line (catch #t
                     (lambda () (scm->json-string message))
                     (lambda (key . arguments)
                       (raise-error
                        'malformed
                        "the message handed to the core is not representable as JSON"
                        #f)))))
    (catch #t
           (lambda ()
             (display line (connection-socket connection))
             (newline (connection-socket connection))
             (force-output (connection-socket connection)))
           (lambda (key . arguments)
             (set-connection-closed! connection #t)
             (raise-error
              'closed
              "the host's socket refused the message"
              (if (eq? key 'system-error)
                (system-error-detail arguments)
                #f))))))

;; ====== Events ======

;; Queue one event for `ipc-next-event'.  The queue is the reason an event that
;; arrives while a request is waiting for its answer is delivered afterwards
;; instead of being lost: the caller asked for a value, and the host owes it one
;; whether or not a page retitled itself in the meantime.
(define (enqueue-event! connection message)
  (q-push! (connection-events connection) message))

;; ====== The handshake ======

;; The first line the core sends: which protocol it speaks, who it is, and the
;; token the launcher minted.  The token is compared byte for byte by the host
;; and never interpreted (the IPC); the core does not keep it after the
;; handshake, because nothing later needs it.
(define (hello-message token)
  (list (cons "hello"
              (list (cons "protocol" %protocol-version)
                    (cons "name" %name)
                    ;; Resolved at runtime, not through the import: the compiler
                    ;; can inline the API's constant, and a warm cache would keep
                    ;; an old hello after only `api.scm' changed.
                    (cons "version"
                          ((module-ref (resolve-module '(anansi api) #t)
                                       'anansi-version)))
                    (cons "token" token)))))

;; The protocol version the host agreed to, or `#f' when the ack does not say.
(define (agreed-protocol message)
  (let ((ack (field message "hello-ack")))
    (and (list? ack) (field ack "protocol"))))

;; Check the host's answer to hello, or fault.  A version this core does not
;; speak is `unsupported-version' -- the failure the schema defines for exactly
;; this moment -- because the alternative is to proceed and misread every line
;; that follows.
;;
;; The ack may also name the engine the host drives (M1-05).  It is optional: a
;; host with no engine, or one written before the field existed, still completes
;; the handshake and the core keeps its own default.  A value that is present but
;; is not one of `engine-names' is malformed, for the same reason every other
;; field is: a core that guessed what `"engine": "foo"' meant would be guessing
;; later too.
(define (check-agreement connection message)
  (let* ((ack (field message "hello-ack"))
         (agreed (agreed-protocol message))
         (engine (and (list? ack) (field ack "engine"))))
    (cond
      [(not (integer? agreed))
       (report-fault connection
                     'malformed
                     "the host's hello-ack does not name a protocol version"
                     #f)]
      [(not (= agreed %protocol-version))
       (report-fault connection
                     'unsupported-version
                     (format #f "the host agreed to protocol ~a and this core speaks ~a"
                             agreed
                             %protocol-version)
                     #f)]
      [(and engine (not (engine-name? engine)))
       (report-fault connection
                     'malformed
                     (format #f
                             "the host's hello-ack names an engine that is not one of ~s"
                             engine-names)
                     #f)]
      [else
        (when engine (set-connection-host-engine! connection engine))
        #t])))

;; Send hello and wait for hello-ack until DEADLINE.  An event that arrives
;; before the ack is queued rather than dropped: the handshake decides whether
;; the two sides may talk, not which order the host chose to say things in.
(define (handshake! connection token deadline budget)
  (write-message connection (hello-message token))
  (let loop ()
    (let ((message (next-message connection
                                 deadline
                                 budget
                                 "the host's answer to hello")))
      (cond
        [(has-field? message "hello-ack") (check-agreement connection message)]
        [(has-field? message "event") (enqueue-event! connection message) (loop)]
        [(has-field? message "id")
         (report-fault connection
                       'malformed
                       "the host answered with a response before the handshake finished"
                       #f)]
        [else
          (report-fault connection
                        'malformed
                        "the host sent a message that is not part of the handshake"
                        #f)]))))

;; ====== Waiting for one answer ======

;; The response to ID, which is in flight, or the next interesting message.
;;
;; A response whose id answers nothing in flight is a fault, not something to
;; skip: the id is the whole of the matching scheme (the IPC), so a reply
;; that answers nothing means the two sides have lost track of the same
;; conversation.  A response to a request this core abandoned at its deadline is
;; the one exception -- it is dropped, because that answer has nobody left to
;; tell and the host is allowed to be slow.
(define (await-response connection id deadline budget)
  (let loop ()
    (let ((message (next-message connection
                                 deadline
                                 budget
                                 (format #f "the answer to request ~a" id))))
      (cond
        [(has-field? message "event") (enqueue-event! connection message) (loop)]
        [(not (has-field? message "id"))
         (report-fault
          connection
          'malformed
          (format #f "the host sent a message that answers neither request ~a nor any other"
                  id)
          #f)]
        [(member (field message "id") (connection-abandoned connection))
         (set-connection-abandoned!
          connection
          (delq (field message "id") (connection-abandoned connection)))
         (loop)]
        [(not (equal? (field message "id") id))
         (report-fault
          connection
          'malformed
          (format #f "the host answered request ~a while request ~a was waiting"
                  (field message "id")
                  id)
          #f)]
        [else (response-value connection message)]))))

;; The value of a successful response, or the failure of an unsuccessful one.
;;
;; A response has to say `ok' one way or the other and has to carry what `ok'
;; promises: a value for success, and a kind and a message for failure, both of
;; which the schema requires.  Anything else is a fault, so that a caller never
;; receives `#f' where it expected a value and mistakes a broken host for an
;; empty answer.
(define (response-value connection message)
  (let ((ok (field message "ok")))
    (cond
      [(eq? ok #t)
       (if (has-field? message "value")
         (field message "value")
         (report-fault connection
                       'malformed
                       "the host's response reported success without a value"
                       #f))]
      [(eq? ok #f) (response-error connection (field message "error"))]
      [else
        (report-fault connection
                      'malformed
                      "the host's response said neither ok nor not ok"
                      #f)])))

;; Raise the failure an `"ok": false' response describes, keeping the kind, the
;; message and the reason the host gave: those three are the host's account of
;; what went wrong, and rewriting them would lose the only copy of it.
(define (response-error connection error)
  (let ((kind (and (list? error) (field error "kind")))
        (message (and (list? error) (field error "message")))
        (reason (and (list? error) (field error "reason"))))
    (unless (and (string? kind) (> (string-length kind) 0))
      (report-fault connection
                    'malformed
                    "the host's failed response named no error kind"
                    #f))
    (unless (and (string? message) (> (string-length message) 0))
      (report-fault connection
                    'malformed
                    (format #f "the host's ~a response carried no message" kind)
                    #f))
    (raise-error (string->symbol kind) message (and (string? reason) reason))))

;; ====== Exports ======

(define* (ipc-connect socket-path token #:key (timeout %default-timeout))
  "Connect to the host's socket and complete the protocol handshake.

@var{socket-path} is the absolute path of the Unix domain socket the host
bound, as the launcher passed it in @code{ANANSI_IPC_SOCKET}.  @var{token} is
the lowercase hex string the launcher minted and passed in
@code{ANANSI_IPC_TOKEN}; it is echoed in @code{hello} so the host can prove the
core is the process it started, and this procedure never keeps it afterwards.
@var{timeout} is how many milliseconds the host has to answer @code{hello} with
@code{hello-ack}.

The result is a connection to pass to @code{ipc-request},
@code{ipc-next-event}, @code{ipc-send} and @code{ipc-close}.

Failure is an @code{ipc-error}, thrown with the key @code{ipc-error}, whose
kind is:

@itemize
@item @code{closed} -- the socket refused the connection, or the host closed it
before answering @code{hello}, which is what a token the host does not know
looks like from here;
@item @code{timeout} -- nothing answered within @var{timeout} milliseconds;
@item @code{malformed} -- a line arrived that is not a message, or the
handshake answer named no protocol version;
@item @code{unsupported-version} -- the host agreed to a protocol version this
core does not speak.
@end itemize

A connection is one socket for the life of the process: v0 opens exactly one,
and reconnecting is the launcher's decision rather than this procedure's."
  (unless (and (string? socket-path) (> (string-length socket-path) 0))
    (raise-error 'malformed
                 "the socket path handed to ipc-connect is not a string"
                 #f))
  (unless (and (string? token)
            (= 64 (string-length token))
            (string-every (lambda (character)
                            (memv character (string->list "0123456789abcdef")))
                          token))
    (raise-error
     'malformed
     "the handshake token is not 64 lowercase hex characters, which is what
the protocol and the launcher use"
     #f))
  (ignore-sigpipe!)
  (let* ((deadline (deadline-of "ipc-connect" timeout))
         (socket-port (open-socket socket-path))
         (connection (%make-connection socket-port
                                       (make-empty-poll-set)
                                       '()
                                       (make-q)
                                       1
                                       #f
                                       #f
                                       #f)))
    (poll-set-add! (connection-poll-set connection) socket-port POLLIN)
    (catch #t
           (lambda ()
             (handshake! connection token deadline timeout)
             connection)
           (lambda (key . arguments)
             (close-quietly! socket-port)
             (apply throw key arguments)))))

(define (ipc-send connection message)
  "Send one message to the host and return nothing.

@var{message} is an association list of string keys to values, the shape
@code{ipc-next-event} hands back: @code{((\"event\" . \"tree.append\")
(\"tree\" . \"visit\") ...)}.  It is written as one line of JSON, so an object
becomes an association list, a vector becomes an array and the symbol
@code{null} becomes JSON null.

This is the primitive @code{ipc-request} is built from, and it is exported for
the messages that expect no answer: the core's own notifications, such as
@code{tree.append} and @code{view.show} (the IPC).  A message that cannot be
written as JSON raises @code{ipc-error} with kind @code{malformed}; a message
sent to a host that has gone away raises kind @code{closed}.  There is no
deadline keyword because there is nothing to wait for: a message that expects an
answer is a request, and @code{ipc-request} is what mints its id and waits."
  (write-message connection message))

(define* (ipc-request connection method params #:key (timeout %default-timeout))
  "Send one request to the host and return the value it answers with.

@var{method} is a method name from @code{protocol/schema.json}
(@code{\"view.create\"}, @code{\"quit\"}, ...).  @var{params} is an association
list of the parameters that method takes, and it is always sent, as an empty
object when the method has none, so the host never has to read an absent field
as \"the defaults\".  @var{timeout} is how many milliseconds the host has to
answer.

The result is the @code{value} of the host's response, in the shape the JSON
decoder gives: an association list with string keys for an object, a vector for
an array, the symbol @code{null} for null, and numbers as numbers.  A response
with @code{\"ok\": true} and a @code{null} value returns @code{null}.

Failure is an @code{ipc-error} thrown with the key @code{ipc-error}:

@itemize
@item an error response from the host is re-raised with the kind, message and
reason the host gave, so a caller can switch on @code{unknown-method} or
@code{capability-missing} exactly as the schema spells them;
@item @code{timeout} -- no answer arrived within @var{timeout} milliseconds.  The
request is abandoned, not cancelled: a late answer to it is dropped when it
arrives, and the connection stays usable;
@item @code{closed} -- the host closed the socket;
@item @code{malformed} -- the answer was not a response, or it answered a
request id this core never sent.
@end itemize

Events that arrive while the answer is in flight are queued for
@code{ipc-next-event} rather than dropped: a busy page must not be able to lose
the reply to a command."
  (unless (and (string? method) (> (string-length method) 0))
    (raise-error 'malformed "ipc-request needs a method name" #f))
  (unless (and (list? params) (every pair? params))
    (raise-error
     'malformed
     (format #f "the parameters of ~a are not an association list" method)
     #f))
  (let* ((deadline (deadline-of "ipc-request" timeout))
         (id (connection-next-id connection)))
    (set-connection-next-id! connection (+ id 1))
    (write-message connection
                   (list (cons "id" id)
                         (cons "method" method)
                         (cons "params" params)))
    (catch 'ipc-error
           (lambda () (await-response connection id deadline timeout))
           (lambda (key error)
             (when (eq? (ipc-error-kind error) 'timeout)
               (set-connection-abandoned!
                connection
                (let ((abandoned (cons id (delq id (connection-abandoned connection)))))
                  (if (> (length abandoned) %abandoned-limit)
                    (drop-right abandoned 1)
                    abandoned))))
             (throw key error)))))

(define* (ipc-next-event connection #:key (timeout %default-timeout))
  "Return the next event the host pushed, as an association list.

The result is the whole message, so @code{(assoc-ref event \"event\")} names it
and every other field is its payload: @code{((\"event\" .
\"view.load-changed\") (\"view\" . \"v7\") (\"state\" . \"finished\")
(\"url\" . \"https://example.org/\"))}.  Events that arrived while a request was
in flight are returned first, in the order they were sent.

@var{timeout} is how many milliseconds to wait for an event, or @code{#f} to
wait until one arrives, which is what an idle event loop wants.

Nothing arriving within @var{timeout} raises @code{ipc-error} with kind
@code{timeout}; a host that closed the socket raises kind @code{closed}, and a
message that is not an event raises kind @code{malformed}.

Note that a timeout is not a failure of the connection: the same connection
answers the next call.  The v0 host is not required to send anything at all
until the user does something, so an idle browser is a long sequence of
timeouts, and only the caller can decide whether that is normal."
  (let ((deadline (deadline-of "ipc-next-event" timeout)))
    (if (q-empty? (connection-events connection))
      (let ((message (next-message connection
                                   deadline
                                   timeout
                                   "an event from the host")))
        (when (has-field? message "id")
          (report-fault
           connection
           'malformed
           "the host sent a message that is both a response and an event"
           #f))
        (unless (and (has-field? message "event")
                  (string? (field message "event"))
                  (> (string-length (field message "event")) 0))
          (report-fault connection
                        'malformed
                        "the host sent a message that is not an event"
                        #f))
        message)
      (q-pop! (connection-events connection)))))

(define (ipc-close connection)
  "Close the connection to the host and release its socket.

Nothing is sent: the host learns that the core is done because the socket
closes, which is the signal the failure model gives it.  Calling this on a connection
that is already closed succeeds and does nothing, so a closure in an unwind path
can be written without a guard.  Any later call that needed the socket raises
@code{ipc-error} with kind @code{closed}.

The return value is unspecified; a closed connection is not a result."
  (unless (connection-closed connection)
    (set-connection-closed! connection #t)
    (catch #t
           (lambda () (shutdown (connection-socket connection) 2))
           (lambda (key . arguments) #f))
    (close-quietly! (connection-socket connection)))
  (values))

(define (ipc-host-engine connection)
  "Return the engine @var{connection}'s host said it drives, or @code{#f}.

The host names its engine in @code{hello-ack} (M1-05): it is the adapter every
view it attaches is served by, and the core starts its first buffer on it so
that the buffer records the engine that is really there instead of the default.
A host that drove no engine, or an older host, leaves the field out and this
answers @code{#f}; the caller keeps its own default.

@example
(ipc-host-engine connection)
@result{} \"mock\"
@end example"
  (connection-host-engine connection))

(define (ipc-connection? value)
  "Return @code{#t} when @var{value} is a connection to the host.

A connection is what @code{ipc-connect} returns and what every other procedure
in this module that talks to the host takes; nothing else in the core is one."
  (%ipc-connection? value))
