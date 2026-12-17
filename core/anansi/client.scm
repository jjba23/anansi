;; anansi -- the editor client socket: a projection of the session for a remote control
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The core's half of the editor client wire (ADR-049; task M13-01, M13-02).
;;
;; ADR-049 decided that an editor client is a *remote control*, not a second
;; browser: the page stays in anansi's window and keeps its keys, and the client
;; reads the browser's own state and runs the browser's own commands.  This module
;; is the core's side of that decision -- a separate endpoint the core serves, on
;; a Unix socket beside the host's, mode 0600, with a protocol version of its own.
;;
;; Four decisions shape the code below, each a line of ADR-049 rather than taste.
;;
;; *Opt-in, and its own socket.*  The listener is bound only when the run asked for
;; it (the configuration's `client` row or @code{ANANSI_CLIENT}), it lives in the
;; runtime directory the launcher created 0700, and the file is 0600.  It is a
;; separate endpoint with a separate protocol version, so an old client and a new
;; core disagree by name instead of misreading a field; the host's socket keeps its
;; own contract and is untouched.
;;
;; *The loop owns the session; threads own the sockets.*  Every request is queued
;; for the event loop that owns the session and answered there, so a command a
;; client runs is the same command a keypress reaches (`call-interactively') and
;; there is no second writer of a buffer, a tab or a frame.  A client that blocks,
;; floods or vanishes costs a thread and never the loop: the loop's drain only
;; reads a queue and writes into a fixed pending slot, and it never waits on a
;; socket.
;;
;; *One pending snapshot per client, replaced, never queued.*  The state and
;; registry projections are coalescible: a client has one slot per projection and
;; a newer snapshot replaces an unwritten older one, so a client that stops reading
;; loses intermediate states and never delays the browser (ADR-047's rule pointed at
;; the other pipe).  Answers to requests are reliable and are not coalesced.
;;
;; *The protocol is a projection, never an API.*  @code{client.state} publishes
;; what the chrome already renders (workspace, tabs with depth and lifecycle,
;; buffers, the focused frame's windows, the mode line, the echo, the prompt), and
;; @code{client.registry} publishes the live command registry with its docstrings
;; and the keys the current scheme binds.  @code{client.command} runs a name
;; through the same `call-interactively' a keypress reaches, and @code{client.search}
;; searches the visit tree, the bookmarks and the buffers.  No method exists so an
;; editor can read a core internal, and no fact gets a method of its own.
;;
;; *v0 carries no interactive argument collection.*  A command that needs arguments
;; is refused by name (@code{needs-arguments}) unless the client passes them, which
;; is what the palette must refuse too: the answers are collected where the person
;; is typing (ADR-049).
;;
;; Nothing here names an OS, an absolute path or an environment variable: the
;; socket path and the handshake token come from the caller, which is the program
;; that already knows where the launcher put the runtime directory.

(define-module (anansi client)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (ice-9 format)
  #:use-module (ice-9 poll)
  #:use-module (ice-9 threads)
  #:use-module (json)
  #:use-module (anansi api)
  #:use-module ((anansi command)
                #:select (command-documentation-summary))
  #:use-module ((anansi session)
                #:select (session-mode-line session-echo-rows))
  #:use-module ((anansi history)
                #:select (history-roots history-children history-node-visits))
  #:use-module ((anansi bookmark)
                #:select (bookmark-tree-links
                          bookmark-link-url
                          bookmark-link-name
                          bookmark-path-parent
                          bookmark-path-label))
  #:export (client-socket-name
            client-token-name
            client-protocol-version
            make-client
            client?
            client-socket-path
            client-open
            client-close
            client-serving?
            client-serve!
            client-drain!
            client-tick-milliseconds
            client-touch!
            client-state
            client-registry
            client-search
            client-answer))

;; ====== The protocol this endpoint speaks ======

;; The one client protocol version this core speaks, separate from the host's
;; (protocol/schema.json's `protocolVersion').  It is compared with the client's
;; hello and never parsed: a peer that declares another number is refused by
;; closing the connection, so an old client and a new core disagree by name instead
;; of misreading a field.
(define %protocol-version
  1)

(define (client-protocol-version)
  "Return the client protocol version this core speaks.

It is a whole number, and it is the `protocol' a client's @code{hello} must
declare and the @code{hello-ack} agrees to.  It belongs to the editor client
endpoint and is separate from the host/core socket's protocol version, so the two
wires can move independently."
  %protocol-version)

;; The name this core gives itself in the client handshake, so a client's log and
;; the core agree about who is on the other end.
(define %name
  "anansi-core")

;; The longest line this endpoint reads, in characters.  A client request is a
;; method name, a command name and a few arguments; a line past this bound is not a
;; request this core will read whatever it claims to be.  The bound is enforced
;; where the characters are kept, so a peer that never sends a newline cannot make
;; this process hold an unbounded line.
(define %max-line-length
  (* 1024 1024))

;; How often the event loop drains the client's queue while a client is attached,
;; in milliseconds.  It is the price of the round-trip budget: the loop sleeps in
;; `poll' until either the host says something or this interval passes, so a
;; request waits at most one interval for the loop.  One millisecond keeps a client
;; round trip inside the 5 ms budget the REPL established and costs a syscall per
;; millisecond only while somebody asked for a client.
(define %tick-milliseconds
  1)

;; ====== The socket and token file names ======

(define (client-socket-name)
  "Return the file name of the client socket, which the launcher's runtime holds.

It is @code{client.sock}: the launcher puts the runtime directory in the
environment, and this module appends nothing of its own."
  "client.sock")

(define (client-token-name)
  "Return the file name the launcher's client token is published under.

It is @code{client.token}, written mode 0600 beside the socket when the client
endpoint opens, by the core that already holds the token.  A same-user client
process reads it to speak the token-checked handshake; another user cannot, because
the runtime directory is mode 0700."
  "client.token")

;; ====== Refusing with a sentence ======

(define (refuse procedure message . arguments)
  (apply scm-error 'client-error procedure message arguments (list #f)))

(define (token? value)
  (and (string? value)
    (= 64 (string-length value))
    (string-every (lambda (character)
                    (memv character (string->list "0123456789abcdef")))
                  value)))

;; ====== The connection to one client ======

;; One connected client: its socket, the mutex that serialises writes (a response
;; from the reader and a coalesced snapshot from the writer share one socket), the
;; mutex and condition the two snapshot slots are guarded by, the two pending slots
;; (each either #f or the message to send), and the two last-published projections
;; the loop compares against.
;;
;; `pending-state' and `pending-registry' are the *only* queue this endpoint has
;; for a client: a newer projection replaces an unwritten older one, which is how a
;; slow reader loses intermediate states instead of making the browser wait.
(define-record-type <client-connection>
  (%make-connection socket write-mutex push-mutex push-condition
                    pending-state pending-registry
                    last-state last-registry ready? closed?)
  connection?
  (socket connection-socket)
  (write-mutex connection-write-mutex)
  (push-mutex connection-push-mutex)
  (push-condition connection-push-condition)
  (pending-state connection-pending-state set-connection-pending-state!)
  (pending-registry connection-pending-registry set-connection-pending-registry!)
  (last-state connection-last-state set-connection-last-state!)
  (last-registry connection-last-registry set-connection-last-registry!)
  ;; The handshake's gate: a connection is added to the endpoint when it is
  ;; accepted, before the token is checked, so a projection must not be sent until
  ;; `hello-ack' has been written -- otherwise a `client.state' event could arrive
  ;; ahead of the handshake answer the protocol promises first.
  (ready? connection-ready? set-connection-ready?!)
  (closed? connection-closed? set-connection-closed?!))

(define (make-connection socket-port)
  (%make-connection socket-port (make-mutex) (make-mutex) (make-condition-variable)
                    #f #f #f #f #f #f))

;; ====== The endpoint ======

;; One endpoint: the path it listens on, the token a client must prove, the
;; listener, the requests queued for the loop, the connected clients, and whether
;; the endpoint is closed.
;;
;; `requests' is a list of entries the socket threads pushed and the loop has not
;; answered yet, guarded by its mutex.  `connections' is guarded by its own mutex,
;; because the accept thread appends and the loop snapshots it.
(define-record-type <client>
  (%make-client path token listener requests requests-mutex
                connections connections-mutex dirty? closed?)
  client?
  (path %client-path)
  (token %client-token)
  (listener %client-listener %set-client-listener!)
  (requests %client-requests %set-client-requests!)
  (requests-mutex %client-requests-mutex)
  (connections %client-connections %set-client-connections!)
  (connections-mutex %client-connections-mutex)
  (dirty? %client-dirty? %set-client-dirty?!)
  (closed? %client-closed? %set-client-closed?!))

;; One queued request: the id, the method, the params, whether the loop answered,
;; the answer, and the mutex and condition the reading thread waits on.
(define %entry-id 0)
(define %entry-method 1)
(define %entry-params 2)
(define %entry-done? 3)
(define %entry-answer 4)
(define %entry-mutex 5)
(define %entry-condition 6)

(define (make-entry id method params)
  (vector id method params #f #f (make-mutex) (make-condition-variable)))

(define* (make-client #:key path token)
  "Return a closed client endpoint that would listen on @var{path}.

Nothing is bound until `client-open' is called, so constructing a value is free
and a test can name a path it made.  @var{path} is the socket's full path;
@var{token} is the 64 lowercase hex characters the client's @code{hello} must
carry, which the launcher minted and passed to the core."
  (unless (and (string? path) (> (string-length path) 0))
    (refuse 'make-client "a client endpoint's socket path is a non-empty string, not ~s" path))
  (unless (token? token)
    (refuse 'make-client
            "a client endpoint's token is 64 lowercase hex characters, not ~s"
            token))
  (%make-client path token #f '() (make-mutex) '() (make-mutex) #f #f))

(define (client-socket-path client)
  "Return the path of the Unix socket @var{client} listens on."
  (%client-path client))

(define (check-open procedure client)
  (unless (client? client)
    (refuse procedure "a client endpoint is a value `make-client' made, not ~s" client))
  (unless (%client-listener client)
    (refuse procedure "the client endpoint at ~a is not open" (%client-path client)))
  client)

(define (client-serving? client)
  "Return @code{#t} when @var{client} has a listening socket."
  (and (client? client) (%client-listener client) (not (%client-closed? client)) #t))

(define (client-token-path path)
  (let ((slash (string-rindex path #\/)))
    (if slash
      (string-append (substring path 0 slash) "/" (client-token-name))
      (client-token-name))))

(define (client-open client)
  "Bind @var{client}'s socket, listen, publish its token file, and answer @var{client}.

The socket file is created 0600 in its directory, and a stale file at the path is
removed first: a core that was killed leaves the socket behind, and refusing to
start because of a dead process's file would be a browser that cannot recover.  The
token the launcher minted is written mode 0600 beside the socket as
@code{client.token}, so a same-user editor process can read it to complete the
handshake.  The directory is the caller's: it exists, and it is the launcher that
made it 0700."
  (unless (client? client)
    (refuse 'client-open "a client endpoint is opened, not ~s" client))
  (let* ((path (%client-path client))
         (token-path (client-token-path path))
         (endpoint (socket AF_UNIX SOCK_STREAM 0)))
    (when (file-exists? path)
      (delete-file path))
    (catch #t
           (lambda ()
             (bind endpoint AF_UNIX path)
             (listen endpoint 4)
             ;; The mode is set here and not left to the umask: a socket whose
             ;; permissions depend on the caller's shell is a socket anybody on the
             ;; machine may talk to.
             (chmod path #o600))
           (lambda (key . arguments)
             (catch #t (lambda () (close-port endpoint)) (lambda rest #t))
             (refuse 'client-open
                     "the client socket ~a could not be bound: ~a"
                     path
                     (if (eq? key 'system-error)
                       (car (cddr arguments))
                       key))))
    (catch #t
           (lambda ()
             (call-with-output-file token-path
                                    (lambda (port)
                                      (display (%client-token client) port)
                                      (newline port)))
             (chmod token-path #o600))
           (lambda (key . arguments)
             (catch #t (lambda () (close-port endpoint)) (lambda rest #t))
             (when (file-exists? path)
               (catch #t (lambda () (delete-file path)) (lambda rest #t)))
             (refuse 'client-open
                     "the client token file ~a could not be written: ~a"
                     token-path
                     (if (eq? key 'system-error)
                       (car (cddr arguments))
                       key))))
    ;; The record is filled in place, not copied: the threads that serve the socket
    ;; hold this value, and a close has to be visible to them.
    (%set-client-listener! client endpoint)
    (%set-client-closed?! client #f)
    client))

(define (client-close client)
  "Close @var{client}'s socket, close its clients, remove its files, and answer it.

Closing twice is not an error: the event loop closes on every way out, and a
socket somebody else closed first is the same fact.  Every connected client is
marked closed and its socket closed so its threads end; a client that was waiting
for a snapshot wakes and stops."
  (unless (client? client)
    (refuse 'client-close "a client endpoint is closed, not ~s" client))
  (%set-client-closed?! client #t)
  (for-each close-connection! (client-connections client))
  (when (%client-listener client)
    (catch #t (lambda () (close-port (%client-listener client))) (lambda rest #t))
    (%set-client-listener! client #f))
  (let* ((path (%client-path client))
         (token-path (client-token-path path)))
    (when (file-exists? path)
      (catch #t (lambda () (delete-file path)) (lambda rest #t)))
    (when (file-exists? token-path)
      (catch #t (lambda () (delete-file token-path)) (lambda rest #t))))
  client)

;; ====== Managing the connected clients ======

(define (client-connections client)
  (lock-mutex (%client-connections-mutex client))
  (dynamic-wind
    (lambda () #t)
    (lambda () (list-copy (%client-connections client)))
    (lambda () (unlock-mutex (%client-connections-mutex client)))))

(define (client-add-connection! client connection)
  (lock-mutex (%client-connections-mutex client))
  (dynamic-wind
    (lambda () #t)
    (lambda ()
      (%set-client-connections! client
                                (cons connection (%client-connections client))))
    (lambda () (unlock-mutex (%client-connections-mutex client))))
  connection)

;; ====== Reading one bounded line ======

;; A line from PORT, holding at most LIMIT characters.  The answer is one of:
;;   `(line . TEXT)' -- one line without its newline (a partial line at EOF too);
;;   `(too-long . COUNT)' -- the line was over LIMIT; the rest is discarded so the
;;      stream stays on a line boundary;
;;   the eof object -- there was nothing left to read.
;; The bound is enforced where characters are written, so a peer that never sends a
;; newline cannot make this process hold an unbounded line.
(define (read-bounded-line port limit)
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

(define (discard-line port)
  (let loop ()
    (let ((character (read-char port)))
      (cond
        [(eof-object? character) #t]
        [(char=? character #\newline) #t]
        [else (loop)]))))

;; ====== Writing one message ======

;; Send MESSAGE to CONNECTION as one line of JSON, serialised against CONNECTION's
;; write mutex so a response and a coalesced snapshot cannot interleave.  A write
;; that fails marks the connection closed: a client that is gone is a fact, not a
;; reason to take the browser down.
(define (write-to-connection! connection message)
  (unless (connection-closed? connection)
    (lock-mutex (connection-write-mutex connection))
    (dynamic-wind
      (lambda () #t)
      (lambda ()
        (catch #t
               (lambda ()
                 (let ((port (connection-socket connection)))
                   (display (scm->json-string message) port)
                   (newline port)
                   (force-output port)))
               (lambda (key . arguments)
                 (close-connection! connection))))
      (lambda () (unlock-mutex (connection-write-mutex connection))))))

(define (close-connection! connection)
  (unless (connection-closed? connection)
    (set-connection-closed?! connection #t)
    (lock-mutex (connection-push-mutex connection))
    (dynamic-wind
      (lambda () #t)
      (lambda () (signal-condition-variable (connection-push-condition connection)))
      (lambda () (unlock-mutex (connection-push-mutex connection))))
    (catch #t
           (lambda () (close-port (connection-socket connection)))
           (lambda (key . arguments) #t))))

;; ====== The handshake ======

;; Decode one line into an association list, or #f when it is not a JSON object.
(define (decode-line line)
  (catch #t
         (lambda ()
           (let ((message (json->scm (open-input-string line))))
             (and (list? message) (every pair? message) message)))
         (lambda (key . arguments) #f)))

(define (core-version)
  ;; Resolved at run time, not through the import: a warm cache could inline an old
  ;; version into the hello-ack.
  ((module-ref (resolve-module '(anansi api) #t) 'anansi-version)))

;; The first line a client sends: which protocol it speaks, who it is, and the
;; token the launcher minted.  A value that is not the hello this endpoint expects --
;; wrong token, wrong protocol, wrong shape -- is refused by closing the connection,
;; which is how the host socket refuses one too: there is no id to answer and no
;; peer to trust yet.
(define (client-handshake! client connection port)
  (let ((read (read-bounded-line port %max-line-length)))
    (if (and (pair? read) (eq? (car read) 'line))
      (let* ((message (decode-line (cdr read)))
             (hello (and message (assoc-ref message "hello")))
             (token (and (list? hello) (assoc-ref hello "token")))
             (protocol (and (list? hello) (assoc-ref hello "protocol"))))
        (if (and (list? hello)
              (equal? token (%client-token client))
              (equal? protocol %protocol-version))
          (begin
            (write-to-connection!
             connection
             (list (cons "hello-ack"
                         (list (cons "protocol" %protocol-version)
                               (cons "name" %name)
                               (cons "version" (core-version))))))
            (set-connection-ready?! connection #t)
            (client-touch! client)
            #t)
          #f))
      #f)))

;; ====== Requests: from a socket thread to the loop and back ======

(define (queue-push! client entry)
  (lock-mutex (%client-requests-mutex client))
  (dynamic-wind
    (lambda () #t)
    (lambda ()
      (%set-client-requests! client
                             (append (%client-requests client) (list entry))))
    (lambda () (unlock-mutex (%client-requests-mutex client))))
  entry)

(define (queue-take! client)
  (lock-mutex (%client-requests-mutex client))
  (dynamic-wind
    (lambda () #t)
    (lambda ()
      (let ((queued (%client-requests client)))
        (%set-client-requests! client '())
        queued))
    (lambda () (unlock-mutex (%client-requests-mutex client)))))

;; Ask the loop to answer a request and wait for its answer.
;;
;; The wait has no timeout on purpose: the only thing that can end it is the loop,
;; and the loop's end is the process's end, so a client still waiting sees its socket
;; close -- a fact it can report without this side inventing a second one.
(define (ask-the-loop client id method params)
  (let ((entry (queue-push! client (make-entry id method params))))
    (lock-mutex (vector-ref entry %entry-mutex))
    (let loop ()
      (unless (vector-ref entry %entry-done?)
        (wait-condition-variable (vector-ref entry %entry-condition)
                                 (vector-ref entry %entry-mutex))
        (loop)))
    (unlock-mutex (vector-ref entry %entry-mutex))
    (vector-ref entry %entry-answer)))

(define (answer-entry! entry answer)
  (lock-mutex (vector-ref entry %entry-mutex))
  (dynamic-wind
    (lambda () #t)
    (lambda ()
      (vector-set! entry %entry-answer answer)
      (vector-set! entry %entry-done? #t)
      (signal-condition-variable (vector-ref entry %entry-condition)))
    (lambda () (unlock-mutex (vector-ref entry %entry-mutex)))))

;; ====== The exception a command's caller reports ======

;; One raised value as one line: an error is a sentence a person reads, not a stack
;; trace they have to parse.  Same rule as the REPL's (`print-exception' writes the
;; sentence and the frame list on separate lines; the sentence is the first one).
(define (error-sentence key arguments)
  (let* ((rendered
          (call-with-output-string
            (lambda (port) (print-exception port #f key arguments))))
         (lines (remove string-null? (string-split rendered #\newline))))
    (if (null? lines) (format #f "~a" key) (car lines))))

;; ====== Serving one client ======

;; The reader thread: prove the handshake, then read requests one at a time, each
;; answered by the loop and written back as a response.  A line that is not a
;; request, or a request without an id, is answered with a `malformed' error and
;; the connection is closed: the protocol cannot resynchronise a conversation in
;; which one end cannot tell where the next message starts.
(define (client-reader! client connection)
  (catch #t
         (lambda ()
           (let ((port (connection-socket connection)))
             (when (client-handshake! client connection port)
               (let loop ()
                 (unless (connection-closed? connection)
                   (let ((read (read-bounded-line port %max-line-length)))
                     (cond
                       [(eof-object? read)
                        (close-connection! connection)]
                       [(eq? (car read) 'too-long)
                        (write-error-response!
                         connection 0 "malformed"
                         (format #f
                                 "the line is longer than ~a characters"
                                 %max-line-length)
                         #f)
                        (close-connection! connection)]
                       [else
                         (let ((message (decode-line (cdr read))))
                           (if message
                             (when (answer-request! client connection message)
                               (loop))
                             (begin
                               (write-error-response!
                                connection 0 "malformed"
                                "the line is not a JSON object" #f)
                               (close-connection! connection))))])))))))
         (lambda (key . arguments)
           (close-connection! connection))))

;; Answer one decoded request MESSAGE on CONNECTION, answering #t when the
;; connection should keep reading.  A request without an integer id and a method
;; string earns a `malformed' error and closes the connection.
(define (answer-request! client connection message)
  (let* ((raw-id (assoc-ref message "id"))
         (id (if (integer? raw-id) raw-id 0))
         (method (assoc-ref message "method"))
         (params (assoc-ref message "params")))
    (if (and (>= id 1) (string? method))
      (let ((answer (ask-the-loop client id method
                                  (if (list? params) params '()))))
        (write-response! connection id answer)
        #t)
      (begin
        (write-error-response! connection id "malformed"
                               "a request needs an integer id and a method string"
                               #f)
        (close-connection! connection)
        #f))))

(define (write-response! connection id answer)
  (if (car answer)
    (write-to-connection! connection
                          (list (cons "id" id)
                                (cons "ok" #t)
                                (cons "value" (cdr answer))))
    (write-to-connection! connection
                          (list (cons "id" id)
                                (cons "ok" #f)
                                (cons "error" (cdr answer))))))

(define (write-error-response! connection id kind message reason)
  (write-response! connection id
                   (cons #f (error-object kind message reason))))

;; ====== The writer thread: coalesced snapshots ======

;; Wait for a pending snapshot on CONNECTION and take both slots atomically.  It
;; answers `(cons state registry)' with either slot `#f' when there is nothing to
;; send, and `(cons #f #f)' when the connection closed.  The condition variable is
;; what lets the loop hand a snapshot over without waiting for a socket: the slot is
;; replaced in O(1), and this thread is the one that pays for a slow read.
(define (take-pending! connection)
  (let loop ()
    (cond
      [(connection-closed? connection) (cons #f #f)]
      [else
        (lock-mutex (connection-push-mutex connection))
        (let ((state (connection-pending-state connection))
              (registry (connection-pending-registry connection)))
          (cond
            [(or state registry)
             (set-connection-pending-state! connection #f)
             (set-connection-pending-registry! connection #f)
             (unlock-mutex (connection-push-mutex connection))
             (cons state registry)]
            [else
              (wait-condition-variable (connection-push-condition connection)
                                       (connection-push-mutex connection))
              (unlock-mutex (connection-push-mutex connection))
              (loop)]))])))

(define (client-writer! connection)
  (catch #t
         (lambda ()
           (let loop ()
             (unless (connection-closed? connection)
               (let ((pending (take-pending! connection)))
                 (when (or (car pending) (cdr pending))
                   (when (car pending)
                     (write-to-connection!
                      connection
                      (list (cons "event" "client.state")
                            (cons "state" (car pending)))))
                   (when (cdr pending)
                     (write-to-connection!
                      connection
                      (list (cons "event" "client.registry")
                            (cons "registry" (cdr pending))))))
                 (unless (connection-closed? connection)
                   (loop))))))
         (lambda (key . arguments)
           (close-connection! connection))))

;; ====== Accepting clients ======

(define (client-accept-waiting? poll-set)
  (catch #t
         (lambda () (> (poll poll-set 100) 0))
         (lambda (key . arguments) #f)))

(define (client-serve! client)
  "Accept clients on @var{client}'s socket and serve them, until it is closed.

It is meant to run in a thread of its own (`call-with-new-thread'), so the event
loop never waits on a client.  Each accepted connection gets a reader thread and a
writer thread: the reader proves the handshake and carries requests to the loop, the
writer carries coalesced snapshots back.  A client that goes away is not an error,
and one that breaks its connection does not end the loop.

The listener is polled rather than blocked on, so `client-close' ends this loop: a
thread stuck inside `accept' would outlive the socket it was accepting for."
  (check-open 'client-serve! client)
  (let ((poll-set (make-empty-poll-set)))
    (poll-set-add! poll-set (%client-listener client) POLLIN)
    (let loop ()
      (unless (%client-closed? client)
        (when (client-accept-waiting? poll-set)
          (let ((socket-port (catch #t
                                    (lambda () (car (accept (%client-listener client))))
                                    (lambda (key . arguments) #f))))
            (when socket-port
              (let ((connection (make-connection socket-port)))
                (client-add-connection! client connection)
                (call-with-new-thread (lambda () (client-reader! client connection)))
                (call-with-new-thread (lambda () (client-writer! connection)))))))
        (loop)))))

;; ====== The loop's side ======

(define (client-tick-milliseconds)
  "Return how often the event loop drains the client queue while a client is attached.

A whole number of milliseconds: the loop takes the smaller of this and its other
maintenance intervals, so a session with a client wakes at least this often."
  %tick-milliseconds)

(define (client-touch! client)
  "Mark @var{client}'s projections as possibly changed, so the next drain publishes them.

The loop calls this after anything that can change what a client sees -- an applied
event, a prompt tick, an idle unload, a configuration reload -- and the drain
compares the freshly built projections against the last ones it sent, so a client
receives a snapshot only when one is actually different.  It is a single
non-blocking assignment and a wakeup of the condition variable."
  (when (client? client)
    (%set-client-dirty?! client #t))
  client)

(define (offer-projection! connection slot value)
  (lock-mutex (connection-push-mutex connection))
  (dynamic-wind
    (lambda () #t)
    (lambda ()
      (cond
        [(eq? slot 'state) (set-connection-pending-state! connection value)]
        [else (set-connection-pending-registry! connection value)])
      (signal-condition-variable (connection-push-condition connection)))
    (lambda () (unlock-mutex (connection-push-mutex connection)))))

(define (client-publish! client session)
  (let ((connections (client-connections client)))
    (when (pair? connections)
      (let ((state (client-state session))
            (registry (client-registry session)))
        (for-each
         (lambda (connection)
           (when (and (connection-ready? connection)
                   (not (connection-closed? connection)))
             (unless (equal? state (connection-last-state connection))
               (set-connection-last-state! connection state)
               (offer-projection! connection 'state state))
             (unless (equal? registry (connection-last-registry connection))
               (set-connection-last-registry! connection registry)
               (offer-projection! connection 'registry registry))))
         connections)))))

(define (client-drain! client session)
  "Answer every request the socket threads queued for @var{client}, and answer them.

This is what the event loop calls, once per `client-tick-milliseconds': the requests
arrive in the socket threads, are evaluated here on the loop that owns the session
(so a command runs the same `call-interactively' path a keypress reaches), and the
answers wake the reading threads.  After answering, the state and registry
projections are compared against what each client was last sent and a changed one is
offered to its pending slot -- replaced, never queued.  Answers the number of
requests answered; never waits on a socket."
  (unless (client? client)
    (refuse 'client-drain! "a client endpoint is drained, not ~s" client))
  (let* ((queued (queue-take! client))
         (answered (length queued)))
    (for-each
     (lambda (entry)
       (let* ((method (vector-ref entry %entry-method))
              (params (vector-ref entry %entry-params))
              (answer (client-answer session method params)))
         (answer-entry! entry answer)))
     queued)
    (when (or (> answered 0) (%client-dirty? client))
      (client-publish! client session)
      (%set-client-dirty?! client #f))
    answered))

;; ====== The projections ======

(define (string-or-empty value)
  (if (string? value) value ""))

(define (symbol-or-string value)
  (cond
    [(symbol? value) (symbol->string value)]
    [(string? value) value]
    [else (format #f "~a" value)]))

(define (client-tab-object workspace tab active)
  (let* ((buffer (tab-buffer tab))
         (buffer-id (or (and buffer (buffer-id buffer)) ""))
         (url (or (and buffer (buffer-url buffer)) "")))
    (list (cons "id" (tab-id tab))
          (cons "title" (tab-title tab))
          (cons "depth" (workspace-tab-depth workspace tab))
          (cons "active" (eq? tab active))
          (cons "pinned" (if (tab-pinned? tab) #t #f))
          (cons "lifecycle" (symbol->string (tab-lifecycle tab)))
          (cons "load-state" (symbol->string (tab-load-state tab)))
          (cons "buffer" buffer-id)
          (cons "url" url))))

(define (client-buffer-object buffer focused)
  (list (cons "id" (buffer-id buffer))
        (cons "title" (or (buffer-title buffer) ""))
        (cons "url" (or (buffer-url buffer) ""))
        (cons "load-state" (symbol->string (buffer-load-state buffer)))
        (cons "engine" (string-or-empty (buffer-engine buffer)))
        (cons "modes" (list->vector (map symbol-or-string (buffer-modes buffer))))
        (cons "focused" (eq? buffer focused))))

(define (client-window-object frame window index)
  (let* ((buffer (window-buffer window))
         (rect (find (lambda (entry) (eq? (car entry) window)) (frame-layout frame)))
         (view (window-view window)))
    (list (cons "index" index)
          (cons "focus" (if (window-focus? window) #t #f))
          (cons "buffer" (or (and buffer (buffer-id buffer)) ""))
          (cons "title" (or (and buffer (buffer-title buffer)) ""))
          (cons "url" (or (and buffer (buffer-url buffer)) ""))
          (cons "rect" (if rect (list->vector (cdr rect)) (list->vector (list 0 0 0 0))))
          (cons "scroll" (window-scroll window))
          (cons "view" (or view "")))))

(define (client-mode-line session)
  (list->vector
   (map (lambda (span)
          (list (cons "role" (symbol-or-string (car span)))
                (cons "text" (cdr span))))
        (session-mode-line session))))

(define (client-prompt session)
  (let ((prompt (session-prompt-buffer session)))
    (if (or (not prompt) (not (prompt-open? prompt)))
      (list (cons "open" #f))
      (list (cons "open" #t)
            (cons "title" (prompt-title prompt))
            (cons "input" (prompt-input prompt))
            (cons "selected" (prompt-selected-index prompt))
            (cons "total" (prompt-total prompt))
            (cons "rows"
                  (list->vector
                   (map (lambda (row)
                          (list (cons "id" (prompt-row-id row))
                                (cons "title" (or (prompt-row-title row) ""))
                                (cons "detail" (or (prompt-row-detail row) ""))
                                (cons "annotation" (or (prompt-row-annotation row) ""))
                                (cons "preview" (or (prompt-row-preview row) ""))))
                        (prompt-rows prompt))))))))

(define (client-state session)
  "Return @var{session}'s chrome state as the JSON value `client.state' answers.

The projection is what the chrome already renders -- workspace and its tabs with
depth and lifecycle, the session's buffers, the focused frame's windows and their
rectangles, the mode line spans, the echo rows and the open prompt -- and nothing a
mode could not already read from the public API.  It is the same diff the window is
fed, so a fact an editor wants is a field here and not a method of its own (ADR-049)."
  (let* ((workspace (session-workspace session))
         (active (workspace-active-tab workspace))
         (tabs (workspace-tabs workspace))
         (frame (session-frame session))
         (size (frame-size frame))
         (windows (frame-windows frame))
         (focused (session-buffer session)))
    (list
     (cons "protocol" %protocol-version)
     (cons "workspace"
           (list (cons "active" (tab-id active))
                 (cons "revision" (workspace-strip-revision workspace))
                 (cons "tabs"
                       (list->vector
                        (map (lambda (tab)
                               (client-tab-object workspace tab active))
                             tabs)))))
     (cons "buffers"
           (list->vector
            (map (lambda (buffer) (client-buffer-object buffer focused))
                 (session-buffers session))))
     (cons "frame"
           (list (cons "focus" (or (and focused (buffer-id focused)) ""))
                 (cons "size" (list->vector (list (car size) (cdr size))))
                 (cons "windows"
                       (list->vector
                        (map (lambda (window index)
                               (client-window-object frame window index))
                             windows
                             (iota (length windows)))))))
     (cons "mode-line" (client-mode-line session))
     (cons "echo" (list->vector (session-echo-rows session)))
     (cons "prompt" (client-prompt session)))))

(define (client-command-object command)
  (let ((kinds (command-interactive-spec command)))
    (list (cons "name" (symbol->string (command-name command)))
          (cons "summary"
                (command-documentation-summary (command-documentation command)))
          (cons "documentation" (command-documentation command))
          (cons "arguments"
                (list->vector
                 (map symbol->string (command-arguments command))))
          (cons "interactive"
                (list->vector
                 (map symbol->string (if (list? kinds) kinds '())))))))

(define (client-registry session)
  "Return @var{session}'s live command registry and keys as the JSON `client.registry' answers.

Every interactive command the session's registry holds is published with its first
line, its full docstring, its argument names and its interactive kinds, so an
editor can offer `completing-read' over the live registry without a second copy of
any docstring.  The keymap section carries the current mode and the bindings and
prefixes the current scheme composes, as strings, so an editor can annotate a
command with the keys that run it.  A command with no interactive spec is not
offered, which is the same filter `M-x' applies."
  (let ((registry (session-registry session))
        (keymap (session-keymap session)))
    (list
     (cons "commands"
           (list->vector
            (map client-command-object
                 (filter (lambda (command)
                           (command-interactive-spec command))
                         (command-registry-commands registry)))))
     (cons "keymap"
           (list (cons "mode" (symbol->string (session-key-mode session)))
                 (cons "bindings"
                       (list->vector
                        (map (lambda (entry)
                               (list (cons "key" (car entry))
                                     (cons "command" (symbol-or-string (cdr entry)))))
                             (keymap-bindings keymap))))
                 (cons "prefixes" (list->vector (keymap-prefixes keymap))))))))

;; ====== Search ======

(define (client-search-row source id title detail annotation url)
  (list (cons "id" id)
        (cons "source" source)
        (cons "title" (or title ""))
        (cons "detail" (or detail ""))
        (cons "annotation" (or annotation ""))
        (cons "url" (or url ""))))

;; The visit tree walked depth first and oldest first.  It recurses through
;; `walk', so the binding is a `letrec': a `let*' binding is not in scope in its
;; own initialiser and the lambda would not see itself.
(define (history-nodes-walked history)
  (letrec ((walk (lambda (node)
                   (cons node
                         (append-map walk
                                     (history-children history
                                                       (history-node-id node)))))))
    (append-map walk (history-roots history))))

(define (bookmark-search-rows session)
  (let ((entries (bookmark-tree-links (session-bookmarks session))))
    (map (lambda (entry index)
           (let ((path (car entry))
                 (link (cdr entry)))
             (client-search-row
              "bookmark"
              (format #f "bookmark-~a" index)
              (bookmark-link-name link)
              (bookmark-path-label (bookmark-path-parent path))
              (marginalia-domain (bookmark-link-url link))
              (bookmark-link-url link))))
         entries
         (iota (length entries)))))

(define (buffer-search-rows session)
  (map (lambda (buffer)
         (client-search-row
          "buffer"
          (format #f "buffer-~a" (buffer-id buffer))
          (or (buffer-title buffer) (buffer-url buffer) "New buffer")
          (or (buffer-url buffer) "")
          (string-or-empty (buffer-engine buffer))
          (or (buffer-url buffer) "")))
       (session-buffers session)))

(define (client-search session query sources)
  "Return @var{session}'s visit tree, bookmarks and buffers ranked for @var{query}.

Each row is a JSON object with an @code{id}, a @code{source}
(@code{history}, @code{bookmark} or @code{buffer}), a @code{title}, a
@code{detail}, an @code{annotation} and the @code{url} it would open.  Matching is
the prompt's orderless matcher with the same field weights (title 300, detail 200,
annotation 100), so an editor's search and the browser's own rank the same way; a
row is returned when it matches and sorted by score.  @var{sources} is a list of
source names; an empty list searches all three."
  (let* ((terms (orderless-parse (or query "")))
         (wanted (if (pair? sources) sources '("history" "bookmark" "buffer")))
         (candidates
          (append
           (if (member "history" wanted)
             (map (lambda (node)
                    (let ((url (history-node-url node)))
                      (client-search-row
                       "history"
                       (format #f "history-~a" (history-node-id node))
                       (or (history-node-title node) url)
                       url
                       (marginalia-join
                        (list (marginalia-domain url)
                              (marginalia-count (history-node-visits node)
                                                "visit" "visits")))
                       url)))
                  (history-nodes-walked (session-history session)))
             '())
           (if (member "bookmark" wanted) (bookmark-search-rows session) '())
           (if (member "buffer" wanted) (buffer-search-rows session) '())))
         (scored
          (filter-map
           (lambda (row)
             (let* ((title (assoc-ref row "title"))
                    (detail (assoc-ref row "detail"))
                    (annotation (assoc-ref row "annotation"))
                    (score (orderless-score terms
                                            (list (cons 300 title)
                                                  (cons 200 detail)
                                                  (cons 100 annotation)))))
               (and score (cons score row))))
           candidates)))
    (map cdr (stable-sort scored
                          (lambda (left right) (> (car left) (car right)))))))

;; ====== Answering one request ======

(define (error-object kind message reason)
  (append (list (cons "kind" kind) (cons "message" message))
          (if reason (list (cons "reason" reason)) '())))

(define (client-search-answer session params)
  (let* ((query (let ((value (assoc-ref params "query")))
                  (if (string? value) value "")))
         (sources-value (assoc-ref params "sources"))
         (sources (if (and (vector? sources-value) (> (vector-length sources-value) 0))
                    (vector->list sources-value)
                    '())))
    (cons #t
          (list (cons "rows"
                      (list->vector (client-search session query sources)))))))

(define (client-command-answer session params)
  (let* ((given (assoc-ref params "name"))
         (arguments (assoc-ref params "arguments"))
         (name (if (string? given) (string->symbol given) #f))
         (supplied? (vector? arguments))
         (args (if supplied? (vector->list arguments) '())))
    (cond
      [(not (and (string? given) (> (string-length given) 0)))
       (cons #f (error-object "malformed" "client.command needs a command name" #f))]
      [(not (session-command session name))
       (cons #f (error-object "unknown-command"
                              (format #f "there is no command named ~s" name)
                              #f))]
      [(not (command-interactive-spec (session-command session name)))
       (cons #f (error-object
                 "command-error"
                 (format #f
                         (string-append
                          "the command ~s is not interactive: "
                          "it has no interactive spec, so M-x cannot run it")
                         name)
                 #f))]
      [(and (pair? (command-interactive-spec (session-command session name)))
         (not supplied?))
       (cons #f (error-object
                 "needs-arguments"
                 (format #f
                         "the command ~s takes ~a argument~a; pass them in \"arguments\""
                         name
                         (length (command-arguments (session-command session name)))
                         (if (= 1 (length (command-arguments (session-command session name))))
                           ""
                           "s"))
                 #f))]
      [else
        (catch #t
               (lambda ()
                 (if supplied?
                   (call-interactively session name #:arguments args)
                   (call-interactively session name))
                 (cons #t (list (cons "status" "ok"))))
               (lambda (key . rest)
                 (if (eq? key 'ipc-error)
                   (apply throw key rest)
                   (cons #f (error-object "command-error"
                                          (error-sentence key rest)
                                          #f)))))])))

(define (client-answer session method params)
  "Answer one request METHOD with PARAMS against @var{session}, as `(ok? . payload)'.

When the first element is @code{#t} the payload is the response's `value'; when it
is @code{#f} the payload is the error object (`kind', `message' and optional
`reason').

@code{client.state}, @code{client.registry}, @code{client.command} and
@code{client.search} are the four methods this version knows; anything else is
refused with kind @code{unknown-method}, which is an error even though an unknown
field is not.  @code{client.command} refuses a command that needs arguments with
kind @code{needs-arguments} unless they were supplied, refuses a name the registry
does not hold with @code{unknown-command}, and reports a command's own refusal as
@code{command-error}."
  (cond
    [(string=? method "client.state") (cons #t (client-state session))]
    [(string=? method "client.registry") (cons #t (client-registry session))]
    [(string=? method "client.command") (client-command-answer session params)]
    [(string=? method "client.search") (client-search-answer session params)]
    [else
      (cons #f (error-object "unknown-method"
                             (format #f "there is no client method named ~s" method)
                             #f))]))
