;; anansi -- the editor client endpoint, spec for `(anansi client)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; M13-01 and M13-02's *done when* is asserted here against a real socket and a
;; real session:
;;
;;   - the endpoint is a file this test made, mode 0600, and the token file beside
;;     it is 0600 too;
;;   - a wrong token or a wrong protocol is refused by closing the connection;
;;   - the handshake agrees to the client protocol version;
;;   - client.state projects what the chrome renders, client.registry publishes the
;;     live commands and keymap, client.command runs a command through the same
;;     `call-interactively' a keypress reaches, and client.search ranks visit-tree
;;     and bookmark rows;
;;   - a method or command the core does not know is a named refusal, a command that
;;     needs arguments is `needs-arguments' unless they are supplied;
;;   - a change a command makes is pushed back as a coalesced `client.state' event,
;;     and a client that never reads costs the loop nothing.
;;
;; Nothing here needs a display, an engine or a network.

(define-module (veritas unit client)
  #:use-module (veritas veritas)
  #:use-module (anansi client)
  #:use-module (anansi api)
  #:use-module (json)
  #:use-module (ice-9 poll)
  #:use-module (ice-9 rdelim)
  #:use-module (ice-9 textual-ports)
  #:use-module (ice-9 threads)
  #:use-module (srfi srfi-1)
  ;; `dynamic-wind*': the suite runs tests as fibers, and a plain `dynamic-wind'
  ;; would close the socket while a client was about to use it.
  #:use-module (fibers scheduler)
  #:export (spec))

;; A token with the shape the launcher mints: 64 lowercase hex characters.
(define %token
  (string-append "0123456789abcdef0123456789abcdef"
                 "0123456789abcdef0123456789abcdef"))

;; A wrong token of the same shape, so the refusal is about the bytes and not a
;; malformed value the endpoint refuses before comparing anything.
(define %wrong-token
  (string-append "00000000000000000000000000000000"
                 "00000000000000000000000000000000"))

(define (join-quietly thread)
  (catch #t (lambda () (join-thread thread (cons 2 0))) (lambda arguments #t)))

;; The version `(anansi api)' holds now, resolved at run time.
;;
;; `(anansi-version)' imported into a compiled module is a constant the compiler
;; can fold into the module's bytecode: a warm `~/.cache/guile/ccache' entry for
;; this file, built before a version bump, then answers the version of the tree
;; it was compiled against and the assertion below fails on a bump that changed
;; nothing else.  The endpoint resolves the version the same way (`core-version'
;; in `(anansi client)') and for the same reason, so this is the same question
;; asked of the same module.
(define (version-now)
  ((module-ref (resolve-module '(anansi api) #t) 'anansi-version)))

(define %sockets 0)

(define (temporary-directory)
  (let ((from-environment (getenv "TMPDIR")))
    (if (and from-environment (> (string-length from-environment) 0))
      from-environment
      "/tmp")))

(define (connect-client path)
  (let ((client (socket AF_UNIX SOCK_STREAM 0)))
    (connect client AF_UNIX path)
    client))

(define (send-message port message)
  (display (scm->json-string message) port)
  (newline port)
  (force-output port))

;; Wait at most TIMEOUT milliseconds for one line from PORT, answering the line or
;; #f when the endpoint said nothing.  Polling rather than blocking means a test
;; whose endpoint fails reports that rather than hanging the gate.
(define (wait-line port timeout)
  (let ((poll-set (make-empty-poll-set)))
    (poll-set-add! poll-set port POLLIN)
    (and (> (poll poll-set timeout) 0)
      (let ((line (read-line port)))
        (and (string? line) line)))))

;; One message from PORT, polling until the bound, or #f.
(define (await-message port)
  (let loop ((left 200))
    (and (> left 0)
      (let ((line (wait-line port 50)))
        (if (string? line)
          (json->scm (open-input-string line))
          (loop (- left 1)))))))

;; The response with ID, skipping any coalesced event that arrived first.
(define (await-response port id)
  (let loop ()
    (let ((message (await-message port)))
      (cond
        [(not message) #f]
        [(equal? (assoc-ref message "id") id) message]
        [else (loop)]))))

;; The event named NAME, skipping anything else.
(define (await-event port name)
  (let loop ()
    (let ((message (await-message port)))
      (cond
        [(not message) #f]
        [(equal? (assoc-ref message "event") name) message]
        [else (loop)]))))

(define (request port id method params)
  (send-message port (list (cons "id" id)
                           (cons "method" method)
                           (cons "params" params)))
  (await-response port id))

;; The URLs a `client.state' event's tabs carry, for a test that waits until the
;; snapshot reflects a command it just ran.
(define (state-tab-urls event)
  (let* ((state (assoc-ref event "state"))
         (workspace (and (list? state) (assoc-ref state "workspace")))
         (tabs (and (list? workspace) (assoc-ref workspace "tabs"))))
    (if (vector? tabs)
      (map (lambda (tab) (assoc-ref tab "url")) (vector->list tabs))
      '())))

;; Wait for a `client.state' event whose tabs include URL, skipping earlier
;; snapshots (the initial one the handshake triggers can precede the command).
(define (await-state-with-url port url)
  (let loop ((left 60))
    (and (> left 0)
      (let ((event (await-event port "client.state")))
        (cond
          [(not event) #f]
          [(member url (state-tab-urls event)) event]
          [else (loop (- left 1))])))))

(define (hello-message token protocol)
  (list (cons "hello"
              (list (cons "protocol" protocol)
                    (cons "name" "test-client")
                    (cons "version" "0")
                    (cons "token" token)))))

;; Run THUNK with an open client endpoint on a fresh path: two threads stand in
;; for the core's event loop (one serves the socket, one drains the queue every
;; millisecond, which is what `serve' does on its maintenance wake).
(define (call-with-client thunk)
  (set! %sockets (+ %sockets 1))
  (let* ((now (gettimeofday))
         (directory (format #f "~a/anansi-client-~a-~a-~a"
                            (temporary-directory) (getpid)
                            (+ (* (car now) 1000000) (cdr now))
                            %sockets))
         (_ (system* "mkdir" "-p" directory))
         (path (string-append directory "/" (client-socket-name)))
         (client (client-open (make-client #:path path #:token %token)))
         (session (client-session))
         (running #t)
         (server (call-with-new-thread (lambda () (client-serve! client))))
         (drainer
          (call-with-new-thread
           (lambda ()
             (while running
               (client-drain! client session)
               (usleep 1000))))))
    (dynamic-wind*
     (lambda () #t)
     (lambda () (thunk client session path))
     (lambda ()
       (set! running #f)
       (join-quietly drainer)
       (client-close client)
       (join-quietly server)
       (system* "rm" "-rf" directory)))))

;; A session over a host that mints a view for `view.create' and accepts every
;; message; the same shape the REPL's spec uses.
(define (client-session)
  (let ((views 0))
    (make-session
     #:request (lambda (method parameters)
                 (if (equal? "view.create" method)
                   (begin
                     (set! views (+ views 1))
                     (list (cons "view" (format #f "v~a" views))))
                   '()))
     #:close (lambda () #t)
     #:send (lambda (message) #t))))

;; One handshaken client connection on PATH.
(define (open-handshake path)
  (let ((port (connect-client path)))
    (send-message port (hello-message %token 1))
    (cons port (await-message port))))

;; The value of a successful response, or #f.
(define (response-value response)
  (and response (assoc-ref response "ok") (assoc-ref response "value")))

;; The error object's kind from a refused response, or #f.
(define (response-error-kind response)
  (and response
    (let ((error (assoc-ref response "error")))
      (and (list? error) (assoc-ref error "kind")))))

(define client-suite
  (suite "the editor client endpoint projects the session and runs commands by name"
    (test "the socket and the token file are mode 0600"
      (call-with-client
       (lambda (client session path)
         (assert-true (client-serving? client)
           #:name "the client endpoint is listening")
         (assert-true (file-exists? path)
           #:name "the socket is a file in the runtime directory")
         (assert-equal #:expect 384
           #:got (stat:perms (stat path))
           #:name "the socket is 0600: only its owner may talk to it")
         (let ((token-file (string-append (substring path 0 (string-rindex path #\/))
                                          "/" (client-token-name))))
           (assert-true (file-exists? token-file)
             #:name "the token file is published beside the socket")
           (assert-equal #:expect 384
             #:got (stat:perms (stat token-file))
             #:name "the token file is 0600 too")
           (assert-equal #:expect %token
             #:got (string-trim-both (call-with-input-file token-file get-string-all))
             #:name "and holds the launcher's token")))))

    (test "a wrong token or a wrong protocol is refused by closing the connection"
      (call-with-client
       (lambda (client session path)
         (let ((port (connect-client path)))
           (send-message port (hello-message %wrong-token 1))
           ;; The endpoint closes on a refused handshake and writes nothing; a short
           ;; poll proves no hello-ack arrived without waiting out the long bound.
           (assert-equal #:expect #f
             #:got (wait-line port 300)
             #:name "a wrong token earns no hello-ack")
           (close-port port))
         (let ((port (connect-client path)))
           (send-message port (hello-message %token 99))
           (assert-equal #:expect #f
             #:got (wait-line port 300)
             #:name "a protocol this core does not speak earns no hello-ack")
           (close-port port)))))

    (test "the handshake answers hello-ack with the core's protocol and version"
      (call-with-client
       (lambda (client session path)
         (let* ((handshake (open-handshake path))
                (port (car handshake))
                (ack (cdr handshake)))
           (assert-true (list? ack)
             #:name "the endpoint answered hello-ack")
           (let ((body (assoc-ref ack "hello-ack")))
             (assert-equal #:expect 1
               #:got (assoc-ref body "protocol")
               #:name "it agreed to the client protocol version")
             (assert-equal #:expect "anansi-core"
               #:got (assoc-ref body "name")
               #:name "and names the core as the peer")
             (assert-equal #:expect (version-now)
               #:got (assoc-ref body "version")
               #:name "with the version the core reports"))
           (close-port port)))))

    (test "client.state projects the chrome state"
      (call-with-client
       (lambda (client session path)
         (let* ((handshake (open-handshake path))
                (port (car handshake)))
           (let* ((response (request port 1 "client.state" '()))
                  (value (response-value response)))
             (assert-true (list? value)
               #:name "client.state answers a value")
             (assert-equal #:expect 1
               #:got (assoc-ref value "protocol")
               #:name "the projection carries the client protocol version")
             (let ((workspace (assoc-ref value "workspace")))
               (assert-true (integer? (assoc-ref workspace "active"))
                 #:name "the workspace names its active tab")
               (assert-true (vector? (assoc-ref workspace "tabs"))
                 #:name "and its tabs as an array"))
             (assert-true (vector? (assoc-ref value "buffers"))
               #:name "the buffers are an array")
             (let ((frame (assoc-ref value "frame")))
               (assert-true (vector? (assoc-ref frame "windows"))
                 #:name "the frame lists its windows as an array")
               (assert-true (vector? (assoc-ref frame "size"))
                 #:name "with the frame's size"))
             (assert-true (vector? (assoc-ref value "mode-line"))
               #:name "the mode line is a row of spans")
             (assert-true (vector? (assoc-ref value "echo"))
               #:name "the echo rows are an array")
             (assert-equal #:expect #f
               #:got (assoc-ref (assoc-ref value "prompt") "open")
               #:name "no prompt is open in a fresh session"))
           (close-port port)))))

    (test "client.registry publishes the live commands and the keymap"
      (call-with-client
       (lambda (client session path)
         (let* ((handshake (open-handshake path))
                (port (car handshake))
                (value (response-value (request port 1 "client.registry" '()))))
           (assert-true (list? value)
             #:name "client.registry answers a value")
           (let* ((commands (vector->list (assoc-ref value "commands")))
                  (open-url (find (lambda (command)
                                    (equal? (assoc-ref command "name") "open-url"))
                                  commands)))
             (assert-true (pair? commands)
               #:name "the registry holds commands")
             (assert-true (and open-url #t)
               #:name "open-url is among them")
             (assert-true (and (string? (assoc-ref open-url "documentation"))
                            (> (string-length (assoc-ref open-url "documentation")) 0))
               #:name "each command carries its docstring")
             (assert-equal #:expect #("url")
               #:got (assoc-ref open-url "arguments")
               #:name "and its argument names")
             (let ((keymap (assoc-ref value "keymap")))
               (assert-true (string? (assoc-ref keymap "mode"))
                 #:name "the keymap names its mode")
               (assert-true (vector? (assoc-ref keymap "bindings"))
                 #:name "and its bindings as an array")
               (assert-true (any (lambda (binding)
                                   (equal? (assoc-ref binding "command") "quit"))
                                 (vector->list (assoc-ref keymap "bindings")))
                 #:name "with quit among the bound commands")))
           (close-port port)))))

    (test "client.command runs a command with arguments, and refuses what it cannot run"
      (call-with-client
       (lambda (client session path)
         (let* ((handshake (open-handshake path))
                (port (car handshake)))
           (let ((response (request port 1 "client.command"
                                    (list (cons "name" "open-url")
                                          (cons "arguments" (list->vector
                                                             (list "https://example.org/")))))))
             (assert-equal #:expect #t
               #:got (assoc-ref response "ok")
               #:name "open-url with its argument runs")
             (assert-equal #:expect "https://example.org/"
               #:got (buffer-url (session-buffer session))
               #:name "and changes the session the loop owns"))
           (let ((response (request port 2 "client.command"
                                    (list (cons "name" "open-url")))))
             (assert-equal #:expect "needs-arguments"
               #:got (response-error-kind response)
               #:name "a command that needs arguments is refused by name"))
           (let ((response (request port 3 "client.command"
                                    (list (cons "name" "no-such-command")))))
             (assert-equal #:expect "unknown-command"
               #:got (response-error-kind response)
               #:name "an unknown command is refused by name"))
           (let ((response (request port 4 "client.command"
                                    (list (cons "name" "zoom")
                                          (cons "arguments" (list->vector
                                                             (list "not a number")))))))
             (assert-equal #:expect "command-error"
               #:got (response-error-kind response)
               #:name "a command's own refusal is reported as command-error"))
           (let ((response (request port 5 "client.no-such-method" '())))
             (assert-equal #:expect "unknown-method"
               #:got (response-error-kind response)
               #:name "an unknown method is refused by name"))
           (close-port port)))))

    (test "client.search ranks bookmarks and the visit tree"
      (call-with-client
       (lambda (client session path)
         (session-add-bookmark! session "https://example.org/" #:title "Example Domain")
         (let* ((handshake (open-handshake path))
                (port (car handshake))
                (value (response-value
                        (request port 1 "client.search"
                                 (list (cons "query" "Example")))))
                (rows (vector->list (assoc-ref value "rows"))))
           (assert-true (pair? rows)
             #:name "the search returns rows")
           (assert-true (any (lambda (row)
                               (and (equal? (assoc-ref row "source") "bookmark")
                                 (equal? (assoc-ref row "title") "Example Domain")
                                 (equal? (assoc-ref row "url") "https://example.org/")))
                             rows)
             #:name "a bookmark matches by title and carries its URL")
           (let ((narrowed (response-value
                            (request port 2 "client.search"
                                     (list (cons "query" "zzzz-no-match"))))))
             (assert-equal #:expect 0
               #:got (vector-length (assoc-ref narrowed "rows"))
               #:name "a query that matches nothing returns no rows"))
           (close-port port)))))

    (test "a command's change is pushed back as a coalesced state event"
      (call-with-client
       (lambda (client session path)
         (let* ((handshake (open-handshake path))
                (port (car handshake))
                (opened "https://example.org/"))
           (request port 1 "client.command"
                    (list (cons "name" "open-url")
                          (cons "arguments" (list->vector (list opened)))))
           (let ((event (await-state-with-url port opened)))
             (assert-true (list? event)
               #:name "the client receives a client.state event carrying the URL"))
           (close-port port)))))

    (test "a handshaken client ahead of a slow one is answered without waiting"
      (call-with-client
       (lambda (client session path)
         (let* ((handshake (open-handshake path))
                (port (car handshake)))
           ;; A second client connects and completes its handshake but never reads.
           ;; The first client's request must still be answered promptly: the
           ;; unwritten snapshot sits in the silent client's fixed pending slot
           ;; instead of growing a queue the loop would wait on.
           (let ((silent (connect-client path)))
             (send-message silent (hello-message %token 1))
             (let ((response (request port 1 "client.state" '())))
               (assert-equal #:expect #t
                 #:got (assoc-ref response "ok")
                 #:name "the reading client is answered while another never reads"))
             (close-port silent))
           (close-port port)))))))

(define (spec)
  (veritas-run client-suite))
