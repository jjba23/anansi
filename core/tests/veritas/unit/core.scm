;; navigisto -- the program the launcher starts, spec for `(navigisto core)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec of the core's own process: it starts, shakes hands, ends cleanly and
;; says nothing; and when it cannot start it says why in one sentence and returns
;; a non-zero code (README.org, Section 6.5).
;;
;; `main' is run in this process rather than started as a child, because what the
;; test has to read is not only the exit code but the sentence: a process that
;; failed silently and one that failed with a reason return the same kind of
;; number, and the whole point of the sentence is that they are not the same
;; *failure*.  The two variables are set and restored in a `dynamic-wind', and
;; stderr is captured by rebinding `current-error-port', so nothing in this file
;; can leak into another test.
;;
;; Two tests need a host on a socket, and the fixture for it is miniature here:
;; this file proves that the handshake happens and that the two ways of ending
;; are clean, while the conversation itself is the spec of `(navigisto ipc)'.
;; What the *operating system* says about a refused socket is never asserted on:
;; `strerror' is localised, and a test that pinned an English message would fail
;; on a Dutch machine for no reason worth fixing.

(define-module (veritas unit core)
  #:use-module (veritas veritas)
  #:use-module (navigisto core)
  #:use-module (json)
  #:use-module (ice-9 rdelim)
  #:use-module (ice-9 regex)
  #:use-module (ice-9 threads)
  ;; `dynamic-wind*', for the two bracketing helpers below: a plain
  ;; `dynamic-wind' runs its guards again whenever the fiber inside it is
  ;; suspended, which for a guard that sets a variable or unlinks a socket is a
  ;; side effect in the middle of the work it is bracketing.  The note on
  ;; `call-with-host' has the whole of it.
  #:use-module (fibers scheduler)
  #:export (spec))

;; The name the launcher sets the socket path in.  It is a literal here because
;; the name *is* the contract, and a test that reached into the module for a
;; variable would agree with the module even about a misspelling.
(define %socket-variable
  "NAVIGISTO_IPC_SOCKET")

;; The name the launcher sets the handshake token in.
(define %token-variable
  "NAVIGISTO_IPC_TOKEN")

;; The name the launcher sets the window in, and the only value that asks for one.
;; It is a literal here for the same reason as the other two: the name is the
;; contract the host reads too.
(define %window-variable
  "NAVIGISTO_WINDOW")

;; The name the launcher sets the first URL in.  A core with no URL is a browser
;; waiting for its user and sends no view.create, so a fixture that serves a page
;; has to name one.
(define %open-url-variable
  "NAVIGISTO_OPEN_URL")

;; A token of the shape the launcher mints: 64 lowercase hex characters.
(define %token
  "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")

;; One sentence, in the shape every report here has: it names the program that
;; stopped and ends with a full stop.  A `.` does not match a newline, so a
;; two-line report cannot match this pattern either.
(define %sentence-regexp
  (make-regexp "^navigisto-core stopped: .+[.]$"))

;; ====== The environment ======

;; Set NAME to VALUE in the environment, or remove it when VALUE is `#f'.
(define (set-unless-false name value)
  (if value (setenv name value) (unsetenv name)))

;; Call THUNK with the two variables set as given -- `#f' means "not set" -- and
;; put the environment back afterwards, whatever THUNK did.  The suite runs in
;; one process, so a leaked variable would change the meaning of the next test.
;;
;; `dynamic-wind*' rather than `dynamic-wind': veritas runs a suite's tests as
;; fibers, and a fiber suspends by unwinding to the scheduler and resumes by
;; winding back in, so a plain `dynamic-wind' runs these guards again on every
;; suspension -- which would unset the variables in the middle of a `run-main'
;; that was suspended waiting for the host, and set them again on resume.  With
;; the fiber-safe wind the environment is written once, read by the core, and put
;; back when the test is really over.  (Writing the environment while other
;; threads exist still draws Guile's warning; that is what the fake hosts are,
;; and the write is now made once per test instead of once per suspension.)
(define (with-environment socket-path token thunk)
  (let ((socket-before (getenv %socket-variable))
        (token-before (getenv %token-variable)))
    (dynamic-wind*
     (lambda () #t)
     (lambda ()
       (set-unless-false %socket-variable socket-path)
       (set-unless-false %token-variable token)
       (thunk))
     (lambda ()
       (set-unless-false %socket-variable socket-before)
       (set-unless-false %token-variable token-before)))))

;; Call THUNK with NAVIGISTO_OPEN_URL set to a page, and put the environment back
;; afterwards.  The core opens it through the same command registry a key uses.
(define (with-open-url thunk)
  (let ((before (getenv %open-url-variable)))
    (dynamic-wind*
     (lambda () #t)
     (lambda ()
       (setenv %open-url-variable "https://example.org/")
       (thunk))
     (lambda () (set-unless-false %open-url-variable before)))))

;; Call THUNK with NAVIGISTO_WINDOW set to "1", and put the environment back
;; afterwards.  It is the one variable that tells this core a user is at a window,
;; and the test below is the rule that follows from it.
(define (with-window thunk)
  (let ((before (getenv %window-variable)))
    (dynamic-wind*
     (lambda () #t)
     (lambda ()
       (setenv %window-variable "1")
       (thunk))
     (lambda () (set-unless-false %window-variable before)))))

;; Run the core once and report what it returned and what it said: the exit code
;; under `code', and the whole of stderr under `stderr'.
(define (run-main)
  (let ((out (open-output-string))
        (err (open-output-string)))
    (let ((code (parameterize ((current-output-port out) (current-error-port err))
                  (main))))
      (list (cons "code" code)
            (cons "stdout" (get-output-string out))
            (cons "stderr" (get-output-string err))))))

;; The one line a run wrote, with its trailing newline removed.  A report is one
;; sentence, so a second line would arrive here as a newline inside the text.
(define (report-of run)
  (let* ((text (assoc-ref run "stderr"))
         (length (string-length text)))
    (if (and (> length 0) (char=? #\newline (string-ref text (- length 1))))
      (substring text 0 (- length 1))
      text)))

;; RUN with PATH recorded beside it, so that a test can look for the path in the
;; sentence it is checking.
(define (run-on path run)
  (append (list (cons "path" path)) run))

;; ====== The socket fixture ======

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

;; A socket path nobody else is using, named so that a report can be searched for
;; it: the pid keeps two suites apart, the nanosecond clock keeps two runs apart,
;; and the counter keeps two tests in one process apart -- see the same helper in
;; the IPC spec for why all three are needed rather than a counter alone.
(define (fresh-socket-path)
  (set! %sockets (+ %sockets 1))
  (let* ((now (gettimeofday))
         (nanoseconds (+ (* (car now) 1000000) (cdr now))))
    (format #f "~a/navigisto-core-~a-~a-~a.sock"
            (temporary-directory)
            (getpid)
            nanoseconds
            %sockets)))

;; Bind a listening Unix domain socket at PATH, removing a stale file first: a
;; path left behind by a run that was killed would make `bind' fail with an
;; address that is already in use.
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

;; Answer the handshake on PORT and then behave as AFTER-ACK says: the two clean
;; ends differ only in what a host does once the protocol has been agreed.
(define (greet port after-ack)
  (let ((hello (read-message port)))
    (if (and (list? hello) (assoc "hello" hello))
      (begin
        (write-message port (list (cons "hello-ack" (list (cons "protocol" 1)))))
        (after-ack port))
      (close-port port))))

;; A host that asks the core to quit, then waits for it to go away.
(define (host-says-quit port)
  (write-message port (list (cons "event" "quit")))
  (read-message port))

;; A host that closes the socket as soon as the handshake is done, which is what
;; a host that is shutting down looks like.
(define (host-hangs-up port)
  (close-port port))

;; A host that serves one page and then asks the core to stop.
;;
;; It answers the two requests a session makes -- `view.create' and the
;; `view.command' that navigates -- and then states the facts of a load that
;; finished, which is the moment the demo's shortcut is about.  An answer has the
;; shape `navigisto ipc' defines: the request's id, `"ok": true', and the value.
(define (host-with-a-page port)
  (define (answer message value)
    (write-message port (list (cons "id" (assoc-ref message "id"))
                              (cons "ok" #t)
                              (cons "value" value))))
  (let loop ()
    (let ((message (read-message port)))
      (when message
        (let ((method (assoc-ref message "method")))
          (cond
            [(equal? method "view.create")
             (answer message (list (cons "view" "v1")))
             (loop)]
            [(equal? method "view.command")
             (answer message '())
             ;; The page: a title, then the load that ends.  The title comes first
             ;; because the mode line is printed when the load settles, and a test
             ;; that wants to read the title there has to have sent it by then.
             (write-message port (list (cons "event" "view.title-changed")
                                       (cons "view" "v1")
                                       (cons "title" "Example Domain")))
             (write-message port (list (cons "event" "view.load-changed")
                                       (cons "view" "v1")
                                       (cons "state" "finished")
                                       (cons "url" "https://example.org/")
                                       (cons "error" #f)))
             ;; Then ask the core to quit.  A session with no window may already be
             ;; quitting by itself (the settle runs the quit command), so the host
             ;; stays to answer that request: a socket closed under a waiting core
             ;; is a dropped connection, not the clean end this fixture is about.
             (write-message port (list (cons "event" "quit")))
             (let drain ()
               (let ((next (read-message port)))
                 (when next
                   (answer next '())
                   (drain))))
             (close-port port)]
            [else (loop)])))))
  (close-port port))

;; What the keyboard host below saw: the keymap the core pushed and whether the
;; `g' it routed reached the core as a reload request.  The host runs on its own
;; thread, and these two variables are how the test reads its observations without
;; a second fixture protocol.
(define %keymap #f)
(define %reloaded? #f)

;; A host that records the keymap the core pushes, serves one page, and then routes
;; the `g' a window's router would send.  It proves both directions of M1-04's
;; live path: the core gives the host the grammar, and the host gives the core the
;; command a key selected, which the core runs as its own `view.command reload`.
(define (host-with-a-keyboard port)
  (define (answer message value)
    (write-message port (list (cons "id" (assoc-ref message "id"))
                              (cons "ok" #t)
                              (cons "value" value))))
  (define (page-finished)
    (write-message port (list (cons "event" "view.title-changed")
                              (cons "view" "v1")
                              (cons "title" "Example Domain")))
    (write-message port (list (cons "event" "view.load-changed")
                              (cons "view" "v1")
                              (cons "state" "finished")
                              (cons "url" "https://example.org/"))))
  ;; The first line after the handshake is the keymap, before any request: a
  ;; window that has a page to show already has a grammar to route its keys.
  (set! %keymap (read-message port))
  (let loop ()
    (let ((message (read-message port)))
      (when message
        (let ((method (assoc-ref message "method")))
          (cond
            [(equal? method "view.create")
             (answer message (list (cons "view" "v1")))
             (loop)]
            [(equal? method "view.command")
             (let* ((params (assoc-ref message "params"))
                    (command (assoc-ref params "command")))
               (answer message '())
               (cond
                 [(equal? command "navigate")
                  (page-finished)
                  ;; The chord `g' is the emacs reload binding; the host sends the
                  ;; command name, not the key, because that is what the snapshot
                  ;; compiled.
                  (write-message port (list (cons "event" "command")
                                            (cons "command" "reload")
                                            (cons "sequence" "g")))
                  (loop)]
                 [(equal? command "reload")
                  (set! %reloaded? #t)
                  (page-finished)
                  ;; The second routed key is the window's quit chord.  The core runs
                  ;; it through the same command path as reload and sends the `quit'
                  ;; request; the host answers it and closes, which is the clean end.
                  (write-message port (list (cons "event" "command")
                                            (cons "command" "quit")
                                            (cons "sequence" "C-x C-c")))
                  (loop)]
                 [else (loop)]))]
            [(equal? method "quit")
             (answer message '())
             (close-port port)]
            [else (loop)])))))
  (close-port port))

;; Bind a socket, run HOST on the first connection in a thread, call THUNK with
;; the path, and clean up whatever THUNK did.  The thread is not joined: every
;; host here ends when the core closes the connection, and a join would be a
;; second way for the suite to hang.
;;
;; `dynamic-wind*' rather than `dynamic-wind', because the guard here unlinks the
;; path and closes the listener: under a plain `dynamic-wind' it would run every
;; time the fiber carrying the test was suspended, and starting the host's thread
;; suspends it, so the socket file would be removed between the `bind' and the
;; core's `connect'.  See the same helper in the IPC spec for the full story.
(define (call-with-host host thunk)
  (let* ((path (fresh-socket-path))
         (listener (listen-at path)))
    (dynamic-wind*
     (lambda () #t)
     (lambda ()
       (call-with-new-thread
        (lambda ()
          (catch #t
                 (lambda ()
                   (let ((port (car (accept listener))))
                     (greet port host)
                     (close-port port)))
                 (lambda (key . arguments) #f))))
       (thunk path))
     (lambda ()
       (catch #t
              (lambda () (close-port listener))
              (lambda (key . arguments) #f))
       (when (file-exists? path) (delete-file path))))))

;; ====== The scenarios ======

;; The core with neither variable set: what a launcher that forgot both looks
;; like.
(define (missing-socket-run)
  (with-environment #f #f run-main))

;; The core with a socket named and no token.
(define (missing-token-run)
  (with-environment (fresh-socket-path) #f run-main))

;; The core pointed at a path nobody is listening on.
(define (refused-socket-run)
  (let ((path (fresh-socket-path)))
    (run-on path (with-environment path %token run-main))))

;; The core started against a host that handshakes and then asks it to quit.
(define (quit-run)
  (call-with-host host-says-quit
                  (lambda (path)
                    (run-on path (with-environment path %token run-main)))))

;; The core started against a host that handshakes and then goes away.
(define (hang-up-run)
  (call-with-host host-hangs-up
                  (lambda (path)
                    (run-on path (with-environment path %token run-main)))))

;; ====== The suite ======

(define core-suite
  (suite "the core's own process"
    (test "without a socket variable the core stops with a sentence naming it"
      (let* ((run (missing-socket-run))
             (code (assoc-ref run "code"))
             (report (report-of run)))
        (assert-in-range #:min 1
          #:max 255
          #:got code
          #:name "the exit code is a failure code")
        (assert-matches #:pattern %sentence-regexp
          #:got report
          #:name "the report is one sentence that names the program and ends")
        (assert-matches #:pattern (make-regexp %socket-variable)
          #:got report
          #:name "the sentence names the variable that was not set")))
    (test "without a token variable the core stops with a sentence naming it"
      (let* ((run (missing-token-run))
             (report (report-of run)))
        (assert-in-range #:min 1
          #:max 255
          #:got (assoc-ref run "code")
          #:name "the exit code is a failure code")
        (assert-matches #:pattern %sentence-regexp
          #:got report
          #:name "the report is one sentence that names the program and ends")
        (assert-matches #:pattern (make-regexp %token-variable)
          #:got report
          #:name "the sentence names the variable that was not set")))
    (test "a socket nobody is listening on is reported, not waited on"
      (let* ((run (refused-socket-run))
             (report (report-of run)))
        (assert-in-range #:min 1
          #:max 255
          #:got (assoc-ref run "code")
          #:name "the exit code is a failure code")
        (assert-matches #:pattern %sentence-regexp
          #:got report
          #:name "the report is one sentence that names the program and ends")
        (assert-matches #:pattern (make-regexp "not listening")
          #:got report
          #:name "the sentence says the host was not listening")
        (assert-true (and (string-contains report (assoc-ref run "path")) #t)
          #:name "the sentence names the socket the launcher gave it")))
    (test "a host that asks the core to quit ends it cleanly and silently"
      (let* ((run (quit-run))
             (code (assoc-ref run "code")))
        (assert-equal #:expect 0
          #:got code
          #:name "the exit code is zero")
        (assert-equal #:expect ""
          #:got (assoc-ref run "stderr")
          #:name "a clean end says nothing on stderr")))
    (test "with a window the core stays after the page settles"
      ;; The rule: a browser waits for its user, and the user arrives with the
      ;; window.  The proof is what the core does *not* print: the demo's last line
      ;; is the shortcut, and it must not run when NAVIGISTO_WINDOW=1.  The host
      ;; then asks it to quit, which a core that had already stopped could not do.
      (let* ((run (call-with-host host-with-a-page
                                  (lambda (path)
                                    (run-on path
                                            (with-environment
                                             path
                                             %token
                                             (lambda ()
                                               (with-open-url
                                                (lambda () (with-window run-main)))))))))
             (code (assoc-ref run "code"))
             (out (assoc-ref run "stdout")))
        (assert-equal #:expect 0
          #:got code
          #:name "the exit code is zero")
        (assert-equal #:expect ""
          #:got (assoc-ref run "stderr")
          #:name "a windowed session ends without a report")
        (assert-true (and (string-contains out "mode-line b1") #t)
          #:name "the page still printed its mode line")
        (assert-false (string-contains out "the page settled, so the demo quits")
          #:name "the demo's shortcut did not run, because a window is open")))
    (test "without a window the same session ends at the settle"
      ;; The control: the same host and the same page, one variable missing, and the
      ;; line that says the demo quit is there.  Without this the test above would
      ;; pass for a core that never quit at all.
      (let* ((run (call-with-host host-with-a-page
                                  (lambda (path)
                                    (run-on path
                                            (with-environment
                                             path
                                             %token
                                             (lambda () (with-open-url run-main)))))))
             (code (assoc-ref run "code"))
             (out (assoc-ref run "stdout")))
        (assert-equal #:expect 0
          #:got code
          #:name "the exit code is zero")
        (assert-true (and (string-contains out "the page settled, so the demo quits") #t)
          #:name "a session with no window still ends when the page settles")))
    (test "the core pushes a keymap and runs the commands the host routed"
      ;; M1-04's live path, at the real socket: the core sends keymap.changed
      ;; before its first request, then host-routed `g' and `C-x C-c' arrive as
      ;; `command' and the core turns them into its own reload and quit requests.
      (set! %keymap #f)
      (set! %reloaded? #f)
      (let* ((run (call-with-host host-with-a-keyboard
                                  (lambda (path)
                                    (run-on path
                                            (with-environment
                                             path
                                             %token
                                             (lambda ()
                                               (with-open-url
                                                (lambda () (with-window run-main)))))))))
             (code (assoc-ref run "code"))
             (out (assoc-ref run "stdout"))
             (bindings (and %keymap (assoc-ref %keymap "bindings"))))
        (assert-equal #:expect 0
          #:got code
          #:name "the session ends cleanly after the routed command")
        (assert-true (and (list? %keymap) #t)
          #:name "the host received a keymap before the first request")
        (assert-equal #:expect "normal"
          #:got (and %keymap (assoc-ref %keymap "mode"))
          #:name "the pushed snapshot names the mode its bindings apply in")
        (assert-equal #:expect "reload"
          #:got (and bindings (assoc-ref bindings "g"))
          #:name "the emacs reload key is in the snapshot the host routes")
        (assert-equal #:expect "reload"
          #:got (and bindings (assoc-ref bindings "F5"))
          #:name "the CUA reload key is in the same snapshot")
        (assert-true (and %reloaded? #t)
          #:name "the routed command became the core's own view.command reload")
        (assert-true (and (string-contains out "command reload") #t)
          #:name "the core reports the reload command it was given")
        (assert-true (and (string-contains out "command quit") #t)
          #:name "the core reports the quit command it was given")))
    (test "a host that closes the socket ends the core cleanly"
      (let* ((run (hang-up-run))
             (code (assoc-ref run "code")))
        (assert-equal #:expect 0
          #:got code
          #:name "the exit code is zero")
        (assert-equal #:expect ""
          #:got (assoc-ref run "stderr")
          #:name "a host that went away is not a failure to report")))))

(define (spec)
  (veritas-run core-suite))
