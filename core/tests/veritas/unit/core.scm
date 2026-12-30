;; anansi -- the program the launcher starts, spec for `(anansi core)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec of the core's own process: it starts, shakes hands, ends cleanly and
;; says nothing; and when it cannot start it says why in one sentence and returns
;; a non-zero code (README.md, the failure model).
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
;; are clean, while the conversation itself is the spec of `(anansi ipc)'.
;; What the *operating system* says about a refused socket is never asserted on:
;; `strerror' is localised, and a test that pinned an English message would fail
;; on a Dutch machine for no reason worth fixing.

(define-module (veritas unit core)
  #:use-module (veritas veritas)
  #:use-module (anansi core)
  #:use-module (anansi session)
  #:use-module ((anansi frame) #:select (frame-size))
  #:use-module (anansi window)
  #:use-module (anansi buffer)
  #:use-module (anansi hook)
  #:use-module ((anansi tab)
                #:select (tab-id workspace-active-tab workspace-tab-count))
  #:use-module (json)
  #:use-module (web uri)
  #:use-module (ice-9 ftw)
  #:use-module (ice-9 q)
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
  "ANANSI_IPC_SOCKET")

;; The name the launcher sets the handshake token in.
(define %token-variable
  "ANANSI_IPC_TOKEN")

;; The name that carries the tab idle policy until M3-04's settings file owns it.
(define %idle-variable
  "ANANSI_TAB_UNLOAD_IDLE")

;; The name that carries the key scheme until M3-04's settings file owns it.  It is
;; a literal here for the same reason the other two are: the name is the contract a
;; user's shell and the manual both spell.
(define %keys-variable
  "ANANSI_KEYS")

;; The last view a core's idle tick suspended, as the fixture host saw it.
(define %idle-suspend-seen #f)

;; Whether the core answered a late crash report for that suspended view with a
;; navigation.  It must stay false: a suspended view has no engine to navigate.
(define %late-report-navigated #f)

;; The name the launcher sets the window in, and the only value that asks for one.
;; It is a literal here for the same reason as the other two: the name is the
;; contract the host reads too.
(define %window-variable
  "ANANSI_WINDOW")

;; The name the launcher sets the first URL in.  A core with no URL is a browser
;; waiting for its user and sends no view.create, so a fixture that serves a page
;; has to name one.
(define %open-url-variable
  "ANANSI_OPEN_URL")

;; A token of the shape the launcher mints: 64 lowercase hex characters.
(define %token
  "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")

;; One sentence, in the shape every report here has: it names the program that
;; stopped and ends with a full stop.  A `.` does not match a newline, so a
;; two-line report cannot match this pattern either.
(define %sentence-regexp
  (make-regexp "^anansi-core stopped: .+[.]$"))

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

;; Call THUNK with ANANSI_OPEN_URL set to a page, and put the environment back
;; afterwards.  The core opens it through the same command registry a key uses.
(define (with-open-url thunk)
  (let ((before (getenv %open-url-variable)))
    (dynamic-wind*
     (lambda () #t)
     (lambda ()
       (setenv %open-url-variable "https://example.org/")
       (thunk))
     (lambda () (set-unless-false %open-url-variable before)))))

;; Call THUNK with ANANSI_WINDOW set to "1", and put the environment back
;; afterwards.  It is the one variable that tells this core a user is at a window,
;; and the test below is the rule that follows from it.
;; Call THUNK with ANANSI_OPEN_URL unset, so the core takes its no-URL path.
(define (with-no-open-url thunk)
  (let ((before (getenv %open-url-variable)))
    (dynamic-wind*
     (lambda () #t)
     (lambda ()
       (unsetenv %open-url-variable)
       (thunk))
     (lambda () (set-unless-false %open-url-variable before)))))

;; Call THUNK with the tab idle policy set to VALUE, and put the environment back.
(define (with-idle value thunk)
  (let ((before (getenv %idle-variable)))
    (dynamic-wind*
     (lambda () #t)
     (lambda ()
       (setenv %idle-variable value)
       (thunk))
     (lambda () (set-unless-false %idle-variable before)))))

;; Call THUNK with the key scheme set to VALUE, and put the environment back.
(define (with-keys value thunk)
  (let ((before (getenv %keys-variable)))
    (dynamic-wind*
     (lambda () #t)
     (lambda ()
       (setenv %keys-variable value)
       (thunk))
     (lambda () (set-unless-false %keys-variable before)))))

;; Call THUNK with ANANSI_CONFIG set to PATH, and put the environment back.
;; A test may also set an environment value, so that the file's precedence over
;; it is the thing being proved rather than assumed.
(define (with-config path thunk)
  (let ((before (getenv "ANANSI_CONFIG")))
    (dynamic-wind*
     (lambda () #t)
     (lambda ()
       (setenv "ANANSI_CONFIG" path)
       (thunk))
     (lambda () (set-unless-false "ANANSI_CONFIG" before)))))

;; Run the keyboard fixture once with the key scheme SCHEME, and record the
;; snapshot the core pushed in `%keymap'.  It is a helper and not a nested
;; definition because a `test' body is one expression: veritas wraps what it is
;; given, and a `define' in the middle of it is a syntax error rather than a scoping
;; decision.
(define* (run-with-keyboard body #:key (host host-with-a-keyboard))
  (set! %keymap #f)
  (call-with-host host
                  (lambda (path)
                    (run-on path
                            (with-environment
                             path
                             %token
                             (lambda ()
                               (with-open-url
                                 (lambda () (body)))))))))

;; Run the keyboard fixture once with the key scheme SCHEME, and record the
;; snapshot the core pushed in `%keymap'.
(define (run-with-a-key-scheme scheme)
  (run-with-keyboard
   (lambda () (with-keys scheme (lambda () (with-window run-main))))))

;; Run the keyboard fixture with a configuration file, and with the environment
;; naming a *different* scheme: the file's explicit row must win.
(define* (run-with-config-file path #:key (host host-with-a-keyboard))
  (run-with-keyboard
   (lambda ()
     (with-config path
                  (lambda ()
                    (with-keys "cua" (lambda () (with-window run-main))))))
   #:host host))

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
    (format #f "~a/anansi-core-~a-~a-~a.sock"
            (temporary-directory)
            (getpid)
            nanoseconds
            %sockets)))

;; How many configuration files this process has asked for, for the same reason
;; the socket counter exists: two tests must not share a path.
(define %config-files
  0)

;; Run THUNK with a real configuration file holding TEXT, and remove it after.
(define (call-with-config-file text thunk)
  (set! %config-files (+ %config-files 1))
  (let* ((now (gettimeofday))
         (nanoseconds (+ (* (car now) 1000000) (cdr now)))
         (path (format #f "~a/anansi-core-config-~a-~a-~a.scm"
                       (temporary-directory) (getpid) nanoseconds %config-files)))
    (call-with-output-file path (lambda (port) (display text port)))
    (dynamic-wind*
     (lambda () #t)
     (lambda () (thunk path))
     (lambda () (when (file-exists? path) (delete-file path))))))

;; Remove PATH and everything under it when it is a directory.
(define (remove-tree path)
  (when (file-exists? path)
    (if (file-is-directory? path)
      (begin
        (for-each (lambda (name)
                    (unless (member name '("." ".."))
                      (remove-tree (in-vicinity path name))))
                  (scandir path))
        (rmdir path))
      (delete-file path))))

;; Run THUNK with a configuration directory holding an empty `modes' drop-in
;; directory, and remove the whole tree after.  No `config.scm' is written: the
;; test is about the directory beside a file, even when there is no file.
(define (call-with-config-directory thunk)
  (set! %config-files (+ %config-files 1))
  (let* ((now (gettimeofday))
         (nanoseconds (+ (* (car now) 1000000) (cdr now)))
         (root (format #f "~a/anansi-core-modes-~a-~a-~a"
                       (temporary-directory) (getpid) nanoseconds %config-files))
         (modes (in-vicinity root "modes")))
    (mkdir root)
    (mkdir modes)
    (dynamic-wind*
     (lambda () #t)
     (lambda () (thunk root modes))
     (lambda () (remove-tree root)))))

;; Call THUNK with ANANSI_CONFIG unset and ANANSI_CONFIG_DIR set to PATH, and put
;; both back after.
(define (with-config-directory-variable path thunk)
  (let ((before-dir (getenv "ANANSI_CONFIG_DIR"))
        (before-config (getenv "ANANSI_CONFIG")))
    (dynamic-wind*
     (lambda () #t)
     (lambda ()
       (setenv "ANANSI_CONFIG_DIR" path)
       (unsetenv "ANANSI_CONFIG")
       (thunk))
     (lambda ()
       (set-unless-false "ANANSI_CONFIG_DIR" before-dir)
       (set-unless-false "ANANSI_CONFIG" before-config)))))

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

;; Whether the core sent its policy bundle, and whether it did so before it asked
;; for the first view.  Both are reset by the test that reads them; the host runs
;; on its own thread, so the variables are how it reports what it saw.
(define %policy-set-seen? #f)
(define %policy-set-before-view? #f)

;; A host that serves one page and then asks the core to stop.
;;
;; It answers the two requests a session makes -- `view.create' and the
;; `view.command' that navigates -- and then states the facts of a load that
;; finished, which is the moment the demo's shortcut is about.  An answer has the
;; shape `anansi ipc' defines: the request's id, `"ok": true', and the value.
(define* (host-with-a-page port #:key (quit-event? #t) (noise? #f))
  (define (answer message value)
    (write-message port (list (cons "id" (assoc-ref message "id"))
                              (cons "ok" #t)
                              (cons "value" value))))
  (let loop ()
    (let ((message (read-message port)))
      (when message
        (let ((method (assoc-ref message "method")))
          (when (equal? method "policy.set")
            (set! %policy-set-seen? #t))
          (cond
            [(equal? method "view.create")
             (set! %policy-set-before-view? %policy-set-seen?)
             (answer message (list (cons "view" "v1")))
             (loop)]
            [(equal? method "view.command")
             (answer message '())
             ;; The page: the load that ends, then a title.  A real engine can
             ;; report the title just after the finished state, and the windowless
             ;; demo has to read that last fact before it prints and quits.  The
             ;; load reports the URL the core actually asked for, so this host can
             ;; serve the start page's data URL as well as ordinary pages.
             (let ((url (or (assoc-ref (assoc-ref (assoc-ref message "params") "arguments")
                                       "url")
                          "https://example.org/")))
               ;; CEF reports `about:blank' at the start of a navigation, before
               ;; it knows where the navigation is going.  The start page keeps
               ;; its readable address only if the core ignores that report.
               (when noise?
                 (write-message port (list (cons "event" "view.url-changed")
                                           (cons "view" "v1")
                                           (cons "url" "about:blank")))
                 (write-message port (list (cons "event" "view.load-changed")
                                           (cons "view" "v1")
                                           (cons "state" "started")
                                           (cons "url" "about:blank")
                                           (cons "error" #f))))
               (write-message port (list (cons "event" "view.load-changed")
                                         (cons "view" "v1")
                                         (cons "state" "finished")
                                         (cons "url" url)
                                         (cons "error" #f)))
               (write-message port (list (cons "event" "view.title-changed")
                                         (cons "view" "v1")
                                         (cons "title" "Example Domain"))))
             ;; A windowed session needs the host to ask it to stop; a windowless
             ;; one quits on the settle itself, and the request it sends is what
             ;; this host answers.  Sending a quit event after the settle as well
             ;; would leave that event unread when the core closes, which is how a
             ;; clean socket turns into a reset under the next test.
             (if quit-event?
               (write-message port (list (cons "event" "quit")))
               #t)
             (let drain ()
               (let ((next (read-message port)))
                 (when next
                   ;; A request has an id; an event does not, and answering an
                   ;; event would be a response to nothing -- which is exactly the
                   ;; protocol error the core reports.  The visit delta the core
                   ;; sends now is one such event.
                   (when (assoc-ref next "id")
                     (answer next '()))
                   (drain))))
             (close-port port)]
            [(equal? method "policy.set")
             (answer message '())
             (loop)]
            [else (loop)])))))
  (close-port port))

;; What the failed-load host saw: the URL of the error page the core navigated to
;; after the engine said the page failed.  One test reads it; the host runs on its
;; own thread.
(define %error-page-url #f)

;; A host that serves one page whose load fails, then answers the navigate the core
;; makes to the error page, and finally the quit a windowless session asks for on
;; the settle.  After the error navigate it reports the old page once more: an
;; engine can finish draining the failed document after the error page is on
;; screen, and a windowed core must not let those late events rewrite it.  It
;; proves the automatic error path at the real socket: the core, not a key,
;; decides to replace the failed page, and the buffer keeps the address that
;; failed.
(define* (host-with-a-failed-page port #:key late?)
  (define (answer message value)
    (write-message port (list (cons "id" (assoc-ref message "id"))
                              (cons "ok" #t)
                              (cons "value" value))))
  (let loop ((failed? #f))
    (let ((message (read-message port)))
      (when message
        (let ((method (assoc-ref message "method")))
          (cond
            [(equal? method "view.create")
             (answer message (list (cons "view" "v1")))
             (loop failed?)]
            [(equal? method "view.command")
             (answer message '())
             (if failed?
               (begin
                 (set! %error-page-url
                       (assoc-ref (assoc-ref (assoc-ref message "params")
                                             "arguments")
                                  "url"))
                 ;; A windowed session would wait for these; a windowless one quits
                 ;; on the settle, so this path is only the late-report test.
                 (if late?
                   (begin
                     ;; The old page's last reports, after the error page loaded.
                     (write-message port (list (cons "event" "view.url-changed")
                                               (cons "view" "v1")
                                               (cons "url" "https://example.org/")))
                     (write-message port (list (cons "event" "view.title-changed")
                                               (cons "view" "v1")
                                               (cons "title" "Example Domain")))
                     (write-message port (list (cons "event" "view.load-changed")
                                               (cons "view" "v1")
                                               (cons "state" "finished")
                                               (cons "url" "https://example.org/")))
                     (write-message port (list (cons "event" "quit")))
                     (let drain ()
                       (let ((next (read-message port)))
                         (when next
                           (when (assoc-ref next "id")
                             (answer next '()))
                           (drain))))
                     (close-port port))
                   (loop #t)))
               (begin
                 (write-message port
                                (list (cons "event" "view.load-changed")
                                      (cons "view" "v1")
                                      (cons "state" "failed")
                                      (cons "url" "https://example.org/")
                                      (cons "error" "connection refused")))
                 (loop #t)))]
            [(equal? method "quit")
             (answer message '())
             ;; Wait for the core to close its side.  Closing first with an unread
             ;; event still in the socket turns the core's last read into a reset.
             (let drain ()
               (when (read-message port) (drain)))
             (close-port port)]
            [(equal? method "policy.set")
             (answer message '())
             (loop failed?)]
            [else (loop failed?)])))))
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
             ;; Wait for the core to close its side.  Closing first with an unread
             ;; event still in the socket turns the core's last read into a reset.
             (let drain ()
               (when (read-message port) (drain)))
             (close-port port)]
            [(equal? method "policy.set")
             (answer message '())
             (loop)]
            [else (loop)])))))
  (close-port port))

;; The keymap the reloading host read after it asked the core for
;; `reload-config' (M3-05).
(define %reloaded-keymap #f)

;; A host that serves one page, then changes the configuration file and sends the
;; `reload-config' command a key would route, and then records the keymap the core
;; publishes.  It proves the whole live path of a reload: the command reaches the
;; loop, the core reads the file again, applies it, and throws the host a new
;; grammar -- with no restart and no new view.
(define (host-with-a-config-reload port config)
  (define (answer message value)
    (write-message port (list (cons "id" (assoc-ref message "id"))
                              (cons "ok" #t)
                              (cons "value" value))))
  (define (send-command name sequence)
    (write-message port (list (cons "event" "command")
                              (cons "command" name)
                              (cons "sequence" sequence))))
  (define (page-finished)
    (write-message port (list (cons "event" "view.title-changed")
                              (cons "view" "v1")
                              (cons "title" "Example Domain")))
    (write-message port (list (cons "event" "view.load-changed")
                              (cons "view" "v1")
                              (cons "state" "finished")
                              (cons "url" "https://example.org/"))))
  (set! %keymap (read-message port))
  (let loop ((phase 'page))
    (let ((message (read-message port)))
      (when message
        (let ((method (assoc-ref message "method"))
              (event (assoc-ref message "event")))
          (cond
            [(equal? method "view.create")
             (answer message (list (cons "view" "v1")))
             (loop phase)]
            [(equal? method "view.command")
             (let ((command (assoc-ref (assoc-ref message "params") "command")))
               (answer message '())
               (cond
                 [(and (eq? phase 'page) (equal? command "navigate"))
                  (page-finished)
                  ;; The file the core started from names emacs; this save names
                  ;; vi, so a reload has something to change.
                  (call-with-output-file
                   config
                   (lambda (out) (display "(anansi! 'key-scheme 'vi)\n" out)))
                  (send-command "reload-config" "C-c C-r")
                  (loop 'reloading)]
                 [(equal? command "quit")
                  (answer message '())
                  (loop 'quitting)]
                 [else (loop phase)]))]
            [(equal? method "quit")
             (answer message '())
             (let drain ()
               (when (read-message port) (drain)))
             (close-port port)]
            [(and (eq? phase 'reloading) (equal? event "keymap.changed"))
             (set! %reloaded-keymap message)
             (send-command "quit" "C-x C-c")
             (loop 'quitting)]
            [(equal? method "policy.set")
             (answer message '())
             (loop phase)]
            [else (loop phase)]))))))

;; What the prompt host saw: each prompt snapshot the core published, oldest
;; first, and every URL the core navigated a view to.  Like the keyboard fixture,
;; these are how the test reads a thread's observations without a second protocol.
(define %prompt-snapshots '())
(define %prompt-navigations '())

;; What the C-h k host saw: the prompt that asked for a sequence and the URL of
;; the *Key* report page Return opened.  They are separate because the whole point
;; is that the answer outlives the input prompt.
(define %key-description-input #f)
(define %key-description-url #f)

;; A host that opens the core's prompt with the command a key would route, types
;; into it with `prompt.input', submits with `RET', and records the snapshot the
;; core refreshed and the navigation the action sent.  It is M2-03's live path at
;; the real socket: the host never edits the prompt itself, and the core's answer
;; to a row is an ordinary `view.command navigate'.
(define (host-with-a-prompt port)
  (define (answer message value)
    (write-message port (list (cons "id" (assoc-ref message "id"))
                              (cons "ok" #t)
                              (cons "value" value))))
  (define (page-finished url)
    (write-message port (list (cons "event" "view.title-changed")
                              (cons "view" "v1")
                              (cons "title" "Example Domain")))
    (write-message port (list (cons "event" "view.load-changed")
                              (cons "view" "v1")
                              (cons "state" "finished")
                              (cons "url" url))))
  (define (send-command name sequence)
    (write-message port (list (cons "event" "command")
                              (cons "command" name)
                              (cons "sequence" sequence))))
  (define (send-input kind value)
    (write-message port (list (cons "event" "prompt.input")
                              (cons "kind" kind)
                              (cons "value" value))))
  (set! %keymap (read-message port))
  (let loop ((phase 'page))
    (let ((message (read-message port)))
      (when message
        (let ((method (assoc-ref message "method")))
          (cond
            [(equal? method "view.create")
             (answer message (list (cons "view" "v1")))
             (loop phase)]
            [(equal? method "view.command")
             (let* ((params (assoc-ref message "params"))
                    (command (assoc-ref params "command"))
                    (arguments (assoc-ref params "arguments")))
               (answer message '())
               (when (equal? command "navigate")
                 (set! %prompt-navigations
                       (cons (assoc-ref arguments "url") %prompt-navigations)))
               (cond
                 [(and (eq? phase 'page) (equal? command "navigate"))
                  (page-finished "https://example.org/")
                  (send-command "open" "C-x C-f")
                  (loop 'opening)]
                 [(and (eq? phase 'submitting) (equal? command "navigate"))
                  (page-finished (assoc-ref arguments "url"))
                  (send-command "quit" "C-x C-c")
                  (loop 'quitting)]
                 [else (loop phase)]))]
            [(equal? method "quit")
             (answer message '())
             (let drain ()
               (when (read-message port) (drain)))
             (close-port port)]
            [(equal? method "policy.set")
             (answer message '())
             (loop phase)]
            [else
              (let ((event (assoc-ref message "event")))
                (cond
                  [(and (eq? phase 'opening) (equal? event "prompt"))
                   (set! %prompt-snapshots (cons message %prompt-snapshots))
                   (send-input "text" "guile scheme")
                   (loop 'typing)]
                  [(and (eq? phase 'typing) (equal? event "prompt")
                     (equal? (assoc-ref message "input") "guile scheme"))
                   (set! %prompt-snapshots (cons message %prompt-snapshots))
                   (send-input "key" "RET")
                   (loop 'submitting)]
                  [else (loop phase)]))])))))
  (close-port port))

;; A host that opens C-h k the way the window does -- a command event for the
;; key's command name -- types the sequence through `prompt.input', and records
;; both the asking prompt and the result prompt.  This is the production path the
;; session tests do not take: `apply-command!' runs the zero-argument command, the
;; core publishes the prompt, and Return opens the result rather than vanishing.
(define (host-with-a-key-description port)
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
  (define (send-command name sequence)
    (write-message port (list (cons "event" "command")
                              (cons "command" name)
                              (cons "sequence" sequence))))
  (define (send-input kind value)
    (write-message port (list (cons "event" "prompt.input")
                              (cons "kind" kind)
                              (cons "value" value))))
  (set! %keymap (read-message port))
  (let loop ((phase 'page))
    (let ((message (read-message port)))
      (when message
        (let ((method (assoc-ref message "method")))
          (cond
            [(equal? method "view.create")
             (answer message (list (cons "view" "v1")))
             (loop phase)]
            [(equal? method "view.command")
             (let* ((params (assoc-ref message "params"))
                    (command (assoc-ref params "command"))
                    (url (assoc-ref (assoc-ref params "arguments") "url")))
               (answer message '())
               (cond
                 [(and (eq? phase 'page) (equal? command "navigate"))
                  (page-finished)
                  (send-command "describe-key" "C-h k")
                  (loop 'asking)]
                 [(and (eq? phase 'sent) (equal? command "navigate") url)
                  (set! %key-description-url url)
                  (send-command "quit" "C-x C-c")
                  (loop 'quitting)]
                 [else (loop phase)]))]
            [(equal? method "quit")
             (answer message '())
             (let drain ()
               (when (read-message port) (drain)))
             (close-port port)]
            [(equal? method "policy.set")
             (answer message '())
             (loop phase)]
            [else
              (let ((event (assoc-ref message "event")))
                (cond
                  [(and (eq? phase 'asking) (equal? event "prompt"))
                   (set! %key-description-input message)
                   (send-input "text" "C-x C-f")
                   (loop 'typed)]
                  [(and (eq? phase 'typed) (equal? event "prompt")
                     (equal? (assoc-ref message "input") "C-x C-f"))
                   (send-input "key" "RET")
                   (loop 'sent)]
                  [else (loop phase)]))])))))
  (close-port port))

;; What the crash host saw: the arguments of the navigation to the crash page and
;; of the restart back to the page.  The host runs on its own thread, and these
;; two variables are how the test reads its observations.
(define %crash-navigation #f)
(define %restart-navigation #f)
;; Every URL the core asked a view to navigate to, newest first.
(define %navigation-urls '())

;; A host that serves a page, reports the renderer's end, records the crash page
;; the core navigates to, routes the `R' restart, records the navigation back, and
;; then quits.  It is M1-07's *done when* at the protocol level: a real crash event
;; (the shape CEF sends) reaches `apply-event!', the core shows its own crash page
;; without a key, and the restart key navigates the same view back to the address
;; the buffer kept.
(define (host-with-a-crash port)
  (define (answer message value)
    (write-message port (list (cons "id" (assoc-ref message "id"))
                              (cons "ok" #t)
                              (cons "value" value))))
  (define (page-finished url)
    (write-message port (list (cons "event" "view.title-changed")
                              (cons "view" "v1")
                              (cons "title" "Example Domain")))
    (write-message port (list (cons "event" "view.load-changed")
                              (cons "view" "v1")
                              (cons "state" "finished")
                              (cons "url" url)
                              (cons "error" #f))))
  ;; The keymap is the first line after the handshake, before any request.
  (set! %keymap (read-message port))
  (let loop ((phase 'page))
    (let ((message (read-message port)))
      (when message
        (let ((method (assoc-ref message "method")))
          (cond
            [(equal? method "view.create")
             (answer message (list (cons "view" "v1")))
             (loop phase)]
            [(equal? method "view.command")
             (let* ((params (assoc-ref message "params"))
                    (command (assoc-ref params "command"))
                    (arguments (assoc-ref params "arguments")))
               (answer message '())
               (when (equal? command "navigate")
                 (set! %navigation-urls
                       (cons (assoc-ref arguments "url") %navigation-urls)))
               (cond
                 [(and (eq? phase 'page) (equal? command "navigate"))
                  (page-finished "https://example.org/")
                  ;; What CEF's `on_render_process_terminated' reports.
                  (write-message port (list (cons "event" "view.crashed")
                                            (cons "view" "v1")
                                            (cons "reason"
                                                  "the renderer process crashed (status 1)")))
                  (loop 'crashed)]
                 [(and (eq? phase 'crashed) (equal? command "navigate"))
                  (set! %crash-navigation arguments)
                  ;; A crashed view can still report what the dead document was
                  ;; doing.  The host sends those late reports before R, and the
                  ;; core must ignore them: they belong to the document nobody is
                  ;; seeing, not to the crash page or the recovered page.
                  (write-message port (list (cons "event" "view.title-changed")
                                            (cons "view" "v1")
                                            (cons "title" "Late Title")))
                  (write-message port (list (cons "event" "view.url-changed")
                                            (cons "view" "v1")
                                            (cons "url" "https://example.org/late")))
                  (write-message port (list (cons "event" "view.load-changed")
                                            (cons "view" "v1")
                                            (cons "state" "failed")
                                            (cons "url" "https://example.org/")
                                            (cons "error" "late failure")))
                  (write-message port (list (cons "event" "command")
                                            (cons "command" "restart")
                                            (cons "sequence" "R")))
                  (loop 'restarting)]
                 [(and (eq? phase 'restarting) (equal? command "navigate"))
                  (set! %restart-navigation arguments)
                  ;; The crash document's own load can abort after R, because the
                  ;; renderer that was showing it is gone.  That report belongs
                  ;; to the retired page and must not turn the restart into the
                  ;; error page.
                  (write-message port (list (cons "event" "view.load-changed")
                                            (cons "view" "v1")
                                            (cons "state" "failed")
                                            (cons "url"
                                                  (assoc-ref %crash-navigation "url"))
                                            (cons "error" "ERR_ABORTED")))
                  (page-finished (assoc-ref arguments "url"))
                  (write-message port (list (cons "event" "command")
                                            (cons "command" "quit")
                                            (cons "sequence" "C-x C-c")))
                  (loop 'quitting)]
                 [else (loop phase)]))]
            [(equal? method "quit")
             (answer message '())
             ;; Wait for the core to close its side, so the last read is not a
             ;; reset caused by an unread event still in the socket.
             (let drain ()
               (when (read-message port) (drain)))
             (close-port port)]
            [(equal? method "policy.set")
             (answer message '())
             (loop phase)]
            [else (loop phase)])))))
  (close-port port))

;; A host that starts a load, routes the `C-g' command event, and then reports the
;; `failed' a real engine reports for a cancelled load.  It is the regression for
;; the stop command: that failure is the end of a request the user made, so the
;; core must keep the page it painted rather than replace it with the error page.
(define (host-stopping-a-load port)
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
             (let* ((params (assoc-ref message "params"))
                    (command (assoc-ref params "command"))
                    (arguments (assoc-ref params "arguments"))
                    (url (or (and arguments (assoc-ref arguments "url"))
                           "https://example.org/")))
               (answer message '())
               (cond
                 [(equal? command "navigate")
                  (write-message port (list (cons "event" "view.load-changed")
                                            (cons "view" "v1")
                                            (cons "state" "started")
                                            (cons "url" url)
                                            (cons "error" #f)))
                  ;; What the window's router sends when the user presses C-g.
                  (write-message port (list (cons "event" "command")
                                            (cons "command" "stop")
                                            (cons "sequence" "C-g")))
                  (loop)]
                 [(equal? command "stop")
                  ;; A real engine ends a cancelled load with `failed'.
                  (write-message port (list (cons "event" "view.load-changed")
                                            (cons "view" "v1")
                                            (cons "state" "failed")
                                            (cons "url" url)
                                            (cons "error" "cancelled")))
                  (write-message port (list (cons "event" "quit")))
                  (let drain ()
                    (let ((next (read-message port)))
                      (when next
                        ;; A request has an id and an event does not: answering an
                        ;; event would be a response to nothing, which the core
                        ;; reports as a protocol error -- and the events the core
                        ;; sends after the quit (its mode line, its strip) arrive
                        ;; in exactly this window.
                        (when (assoc-ref next "id")
                          (answer next '()))
                        (drain))))
                  (close-port port)]
                 [else (loop)]))]
            [(equal? method "quit")
             (answer message '())
             (let drain ()
               (when (read-message port) (drain)))
             (close-port port)]
            [(equal? method "policy.set")
             (answer message '())
             (loop)]
            [else (loop)])))))
  (close-port port))

;; A host that serves one page, routes the `C-x h' visit-tree command, and then
;; routes the quit chord.  It is M1-08's program-level proof: the rows the session
;; composes have to reach the transcript, because a headless core has no chrome
;; bar to draw them in.
(define (host-with-a-visit-tree port)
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
                              (cons "url" "https://example.org/")
                              (cons "error" #f))))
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
                  ;; The window's router sends the name the compiled snapshot
                  ;; carries; a static page has one visit, so the rows are the
                  ;; path and the marked root.
                  (write-message port (list (cons "event" "command")
                                            (cons "command" "visit-tree")
                                            (cons "sequence" "C-x h")))
                  (write-message port (list (cons "event" "command")
                                            (cons "command" "quit")
                                            (cons "sequence" "C-x C-c")))
                  (loop)]
                 [else (loop)]))]
            [(equal? method "quit")
             (answer message '())
             (let drain ()
               (when (read-message port) (drain)))
             (close-port port)]
            [(equal? method "policy.set")
             (answer message '())
             (loop)]
            [else (loop)])))))
  (close-port port))

;; A host that serves one page, asks for a second tab, and waits for the core's
;; own idle clock to suspend the first tab.
;;
;; It is M1-10's program-level proof of the automatic policy: no command unloads
;; anything, and no test calls `session-idle-tick!'; the core's event loop has to
;; wake on its timer, unload the hidden tab, and send `view.suspend` itself.  A
;; timer asks the core to quit if that does not happen, so a policy that stopped
;; working fails a test instead of hanging the suite.
(define (host-with-idle-tabs port)
  (define (answer message value)
    (write-message port (list (cons "id" (assoc-ref message "id"))
                              (cons "ok" #t)
                              (cons "value" value))))
  (define (page-finished view title url)
    (write-message port (list (cons "event" "view.title-changed")
                              (cons "view" view)
                              (cons "title" title)))
    (write-message port (list (cons "event" "view.load-changed")
                              (cons "view" view)
                              (cons "state" "finished")
                              (cons "url" url)
                              (cons "error" #f))))
  (define creates 0)
  (set! %idle-suspend-seen #f)
  (set! %late-report-navigated #f)
  (set! %keymap (read-message port))
  (call-with-new-thread
   (lambda ()
     (catch #t
            (lambda ()
              (sleep 5)
              (write-message port (list (cons "event" "quit"))))
            (lambda (key . arguments) #f))))
  (let loop ()
    (let ((message (read-message port)))
      (when message
        (let ((method (assoc-ref message "method"))
              (event (assoc-ref message "event")))
          (cond
            [(equal? event "view.suspend")
             (set! %idle-suspend-seen (assoc-ref message "view"))
             ;; A report that lost the race with the suspend names a view whose
             ;; engine is already gone.  The core must ignore it; if it does not,
             ;; the navigation for the crash page arrives as a request below.
             (write-message port
                            (list (cons "event" "view.crashed")
                                  (cons "view" (assoc-ref message "view"))
                                  (cons "reason" "a late renderer report")))
             ;; End the session through the clean path after the queued report.
             (write-message port (list (cons "event" "quit")))
             (loop)]
            [(equal? event "tab.strip")
             (loop)]
            [(equal? method "view.create")
             (set! creates (+ creates 1))
             (answer message (list (cons "view" (format #f "v~a" creates))))
             (loop)]
            [(equal? method "view.command")
             (when %idle-suspend-seen
               (set! %late-report-navigated #t))
             (let* ((params (assoc-ref message "params"))
                    (view (assoc-ref params "view"))
                    (command (assoc-ref params "command"))
                    (url (and (equal? command "navigate")
                           (assoc-ref (assoc-ref params "arguments") "url"))))
               (answer message '())
               (cond
                 [(equal? url "https://example.org/")
                  (page-finished view "Example Domain" url)
                  (write-message port
                                 (list (cons "event" "view.new-tab-request")
                                       (cons "view" view)
                                       (cons "url" "https://example.org/from-link")
                                       (cons "disposition" "foreground")))
                  (loop)]
                 [(equal? url "https://example.org/from-link")
                  (page-finished view "Popup Page" url)
                  (loop)]
                 [else (loop)]))]
            [(equal? method "policy.set")
             (answer message '())
             (loop)]
            [else (loop)])))))
  (close-port port))

;; A host that serves one page, then asks the core for a tab the way a
;; `target=_blank' link does, and serves that tab's page too.  It is M1-09's
;; program-level proof: the event has to become a second view, a navigation and
;; a switch, not merely a log line.
(define (host-with-a-popup port)
  (define (answer message value)
    (write-message port (list (cons "id" (assoc-ref message "id"))
                              (cons "ok" #t)
                              (cons "value" value))))
  (define creates 0)
  (define (page-finished view title url)
    (write-message port (list (cons "event" "view.title-changed")
                              (cons "view" view)
                              (cons "title" title)))
    (write-message port (list (cons "event" "view.load-changed")
                              (cons "view" view)
                              (cons "state" "finished")
                              (cons "url" url)
                              (cons "error" #f))))
  (set! %keymap (read-message port))
  (let loop ()
    (let ((message (read-message port)))
      (when message
        (let ((method (assoc-ref message "method")))
          (cond
            [(equal? method "view.create")
             (set! creates (+ creates 1))
             (answer message
                     (list (cons "view" (format #f "v~a" creates))))
             (loop)]
            [(equal? method "view.command")
             (let* ((params (assoc-ref message "params"))
                    (view (assoc-ref params "view"))
                    (command (assoc-ref params "command"))
                    (url (and (equal? command "navigate")
                           (assoc-ref (assoc-ref params "arguments") "url"))))
               (answer message '())
               (cond
                 [(equal? url "https://example.org/")
                  (page-finished view "Example Domain" url)
                  ;; The page asks for a foreground tab, as a `target=_blank'
                  ;; link without `noopener' would.
                  (write-message port
                                 (list (cons "event" "view.new-tab-request")
                                       (cons "view" view)
                                       (cons "url" "https://example.org/from-link")
                                       (cons "disposition" "foreground")))
                  (loop)]
                 [(and url (string=? url "https://example.org/from-link"))
                  (page-finished view "Popup Page" url)
                  (write-message port (list (cons "event" "quit")))
                  (let drain ()
                    (let ((next (read-message port)))
                      (when next
                        ;; A request has an id and an event does not: answering an
                        ;; event would be a response to nothing, which the core
                        ;; reports as a protocol error -- and the events the core
                        ;; sends after the quit (its mode line, its strip) arrive
                        ;; in exactly this window.
                        (when (assoc-ref next "id")
                          (answer next '()))
                        (drain))))
                  (close-port port)]
                 [else (loop)]))]
            [(equal? method "quit")
             (answer message '())
             (let drain ()
               (when (read-message port) (drain)))
             (close-port port)]
            [(equal? method "policy.set")
             (answer message '())
             (loop)]
            [else (loop)])))))
  (close-port port))

;; A host that refuses the view a `target=_blank' request asks for, then asks the
;; core to quit.  The popup is a page's request: a live host refusing it must not
;; end the session, and the trace must name what failed.
(define (host-that-refuses-a-popup-view port)
  (define (answer message value)
    (write-message port (list (cons "id" (assoc-ref message "id"))
                              (cons "ok" #t)
                              (cons "value" value))))
  (define (page-finished view title url)
    (write-message port (list (cons "event" "view.title-changed")
                              (cons "view" view)
                              (cons "title" title)))
    (write-message port (list (cons "event" "view.load-changed")
                              (cons "view" view)
                              (cons "state" "finished")
                              (cons "url" url)
                              (cons "error" #f))))
  (define creates 0)
  (set! %keymap (read-message port))
  (let loop ()
    (let ((message (read-message port)))
      (when message
        (let ((method (assoc-ref message "method")))
          (cond
            [(equal? method "view.create")
             (set! creates (+ creates 1))
             (if (= creates 2)
               (begin
                 (write-message port
                                (list (cons "id" (assoc-ref message "id"))
                                      (cons "ok" #f)
                                      (cons "error"
                                            (list (cons "kind" "capability-missing")
                                                  (cons "message" "no popup views here")
                                                  (cons "reason" "test")))))
                 ;; Still alive: ask it to end through the normal event.
                 (write-message port (list (cons "event" "quit")))
                 (loop))
               (begin
                 (answer message (list (cons "view" "v1")))
                 (loop)))]
            [(equal? method "view.command")
             (let* ((params (assoc-ref message "params"))
                    (view (assoc-ref params "view"))
                    (command (assoc-ref params "command"))
                    (url (and (equal? command "navigate")
                           (assoc-ref (assoc-ref params "arguments") "url"))))
               (answer message '())
               (when (equal? url "https://example.org/")
                 (page-finished view "Example Domain" url)
                 (write-message port
                                (list (cons "event" "view.new-tab-request")
                                      (cons "view" view)
                                      (cons "url" "https://example.org/from-link")
                                      (cons "disposition" "foreground"))))
               (loop))]
            [(equal? method "quit")
             (answer message '())
             (let drain ()
               (when (read-message port) (drain)))
             (close-port port)]
            [(equal? method "policy.set")
             (answer message '())
             (loop)]
            [else (loop)])))))
  (close-port port))

;; The URL the host was told to open for the *Faces* report after the routed
;; `list-faces' command, or #f.
(define %report-url #f)

;; A host that serves one page, routes `list-faces' as a key would, records the
;; URL of the report page the core navigates to, and asks the session to quit.
;; It is the live path a report takes to a window: the command builds the rows
;; page in a buffer of its own and the host is told to open it, so the report is
;; a page a person can scroll, not an echo row the next command replaces.
(define (host-with-report-page port)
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
  (define (send-command name sequence)
    (write-message port (list (cons "event" "command")
                              (cons "command" name)
                              (cons "sequence" sequence))))
  (set! %keymap (read-message port))
  (let loop ((phase 'page))
    (let ((message (read-message port)))
      (when message
        (let ((method (assoc-ref message "method")))
          (cond
            [(equal? method "view.create")
             (answer message (list (cons "view" "v1")))
             (loop phase)]
            [(equal? method "view.command")
             (let* ((params (assoc-ref message "params"))
                    (command (assoc-ref params "command"))
                    (url (assoc-ref (assoc-ref params "arguments") "url")))
               (answer message '())
               (cond
                 [(and (eq? phase 'page) (equal? command "navigate"))
                  (page-finished)
                  (send-command "list-faces" "l")
                  (loop 'reporting)]
                 [(and (eq? phase 'reporting) (equal? command "navigate") url)
                  (set! %report-url url)
                  (send-command "quit" "C-x C-c")
                  (loop 'quitting)]
                 [(equal? command "quit") (loop 'quitting)]
                 [else (loop phase)]))]
            [(equal? method "quit")
             (answer message '())
             (let drain ()
               (when (read-message port) (drain)))
             (close-port port)]
            [(equal? method "policy.set")
             (answer message '())
             (loop phase)]
            [else (loop phase)]))))))

;; Bind a socket, run HOST on the first connection in a thread, call THUNK with
;; the path, join that thread, and clean up whatever THUNK did.  Every host here
;; ends when the core closes the connection; joining before the next test keeps
;; that host from reading a fixture variable or the environment after its test
;; has stopped.
;;
;; `dynamic-wind*' rather than `dynamic-wind', because the guard here unlinks the
;; path and closes the listener: under a plain `dynamic-wind' it would run every
;; time the fiber carrying the test was suspended, and starting the host's thread
;; suspends it, so the socket file would be removed between the `bind' and the
;; core's `connect'.  See the same helper in the IPC spec for the full story.
(define (call-with-host host thunk)
  (let* ((path (fresh-socket-path))
         (listener (listen-at path))
         (host-thread #f))
    (dynamic-wind*
     (lambda () #t)
     (lambda ()
       (set! host-thread
             (call-with-new-thread
              (lambda ()
                (catch #t
                       (lambda ()
                         (let ((port (car (accept listener))))
                           (greet port host)
                           (close-port port)))
                       (lambda (key . arguments) #f)))))
       (thunk path))
     (lambda ()
       ;; The core closes its side before it returns, so a well-behaved fixture
       ;; reaches end of file here.  Joining keeps the next test from mutating the
       ;; environment or reading a fixture variable while this host is still alive;
       ;; the thread warnings and the seed-dependent socket failures came from that
       ;; overlap.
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
  ;; The tests here set process-wide environment variables and run the core in
  ;; this process.  Veritas runs a suite's children as concurrent fibers by
  ;; default, which would let one test's environment and socket stand while the
  ;; next is starting; these are sequential on purpose.
  (suite "the core's own process"
    #:concurrent? #f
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
      ;; is the shortcut, and it must not run when ANANSI_WINDOW=1.  The host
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
      (let* ((run (call-with-host
                   (lambda (port) (host-with-a-page port #:quit-event? #f))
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
          #:name "a session with no window still ends when the page settles")
        (assert-true (and (string-contains out "[Example Domain]") #t)
          #:name "and the title reported after the settle still reaches the mode line")))
    (test "the core sends the policy bundle before its first page"
      ;; M6-01's startup wire: the blocklist is the bundle's intercept section, so
      ;; a host must have it before the first view asks for a request.
      (set! %policy-set-seen? #f)
      (set! %policy-set-before-view? #f)
      (let ((run (call-with-host
                  (lambda (port) (host-with-a-page port #:quit-event? #f))
                  (lambda (path)
                    (run-on path
                            (with-environment
                             path
                             %token
                             (lambda () (with-open-url run-main))))))))
        (assert-equal #:expect 0
          #:got (assoc-ref run "code")
          #:name "the session ends at the settle")
        (assert-true %policy-set-seen?
          #:name "the host was asked to execute the bundle")
        (assert-true %policy-set-before-view?
          #:name "and the bundle came before the first view.create")))

    (test "a window with no URL starts on the SXML start page"
      ;; M1-04's other automatic page: the core, not a key, decides what a window
      ;; with nothing to open shows.  The mode line is the proof that the buffer
      ;; keeps the readable address while the engine loads a data URL.
      (let* ((run (call-with-host (lambda (port) (host-with-a-page port #:noise? #t))
                                  (lambda (path)
                                    (run-on path
                                            (with-environment
                                             path
                                             %token
                                             (lambda ()
                                               (with-window
                                                 (lambda ()
                                                   (with-no-open-url run-main)))))))))
             (code (assoc-ref run "code"))
             (out (assoc-ref run "stdout")))
        (assert-equal #:expect 0
          #:got code
          #:name "the windowed session ends cleanly when the host asks it to")
        (assert-equal #:expect ""
          #:got (assoc-ref run "stderr")
          #:name "showing the start page is not a failure")
        (assert-true (and (string-contains out "showing the start page") #t)
          #:name "the core chose the start page before waiting")
        (assert-true (and (string-contains out "anansi:start") #t)
          #:name "the mode line names the readable start address")
        (assert-false (string-contains out "]  about:blank")
          #:name "and CEF's about:blank report did not replace it")
        (assert-true (and (string-contains out "mode-line b1") #t)
          #:name "and the start page settles into a normal mode line")))
    (test "a failed load automatically shows the SXML error page"
      ;; The failure is an event, not a key: the core must replace what the pane
      ;; shows, keep the failed address for `reload', and say `failed' rather than
      ;; pretending a retry is loading.
      (set! %error-page-url #f)
      (let* ((run (call-with-host host-with-a-failed-page
                                  (lambda (path)
                                    (run-on path
                                            (with-environment
                                             path
                                             %token
                                             (lambda ()
                                               (with-open-url run-main)))))))
             (code (assoc-ref run "code"))
             (out (assoc-ref run "stdout")))
        (assert-equal #:expect 0
          #:got code
          #:name "the failed page settles the windowless session cleanly")
        (assert-equal #:expect ""
          #:got (assoc-ref run "stderr")
          #:name "a failed load is reported in the mode line, not on stderr")
        (assert-true (and (string? %error-page-url) #t)
          #:name "the core navigated the view to an error page")
        (assert-equal #:expect "data:text/html;charset=utf-8,"
          #:got (substring %error-page-url 0 29)
          #:name "whose URL is the encoded SXML document")
        (assert-true (and (string-contains out "Page could not be loaded") #t)
          #:name "the mode line names the failure")
        (assert-true (and (string-contains out "]  https://example.org/") #t)
          #:name "and keeps the address that failed, not the data document")))
    (test "a late report from the failed page cannot rewrite the error page"
      ;; The engine may still deliver the old document's URL, title and finished
      ;; state after the core has navigated to the error page.  A windowed session
      ;; applies every event, so the guards are what keep the mode line honest.
      (set! %error-page-url #f)
      (let* ((run (call-with-host
                   (lambda (port) (host-with-a-failed-page port #:late? #t))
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
          #:name "the windowed session ends cleanly when the host asks it to")
        (assert-true (and (string? %error-page-url) #t)
          #:name "the error page was navigated to")
        (assert-true (and (string-contains
                           out
                           (string-append "Page could not be loaded]  "
                                          "https://example.org/  failed"))
                       #t)
          #:name "the mode line still names the failure, not the old page")))
    (test "a stopped load keeps its page instead of showing the error page"
      (let* ((run (call-with-host host-stopping-a-load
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
          #:name "the stopped session ends cleanly")
        (assert-false (string-contains out "Page could not be loaded")
          #:name "the error page does not replace a page the user stopped")
        (assert-true (and (string-contains out "https://example.org/") #t)
          #:name "the page's address is still in the mode line")
        (assert-true (and (string-contains out "failed") #t)
          #:name "and the load ended as failed, which is what a stop did")))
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
    (test "the session's key scheme is chosen by ANANSI_KEYS"
      ;; The schemes are values, but a value nobody can select is not a feature: the
      ;; core reads =ANANSI_KEYS= before it connects and compiles the scheme it
      ;; names, so `cua' and `vi' are reachable from a shell today and from the
      ;; settings file M3-04 will add.  The host fixture routes its commands as
      ;; command events rather than through the snapshot, so the session ends the
      ;; same way whatever grammar it was given.
      (let* ((vi-run (run-with-a-key-scheme "vi"))
             (vi-bindings (and %keymap (assoc-ref %keymap "bindings")))
             (cua-run (run-with-a-key-scheme "cua"))
             (cua-bindings (and %keymap (assoc-ref %keymap "bindings"))))
        (assert-equal #:expect 0
          #:got (assoc-ref vi-run "code")
          #:name "a vi session runs to its clean end")
        (assert-equal #:expect "tab-next"
          #:got (and vi-bindings (assoc-ref vi-bindings "j"))
          #:name "and the host routes with the vi map, where j moves between tabs")
        (assert-equal #:expect #f
          #:got (and vi-bindings (assoc-ref vi-bindings "C-x C-f"))
          #:name "the emacs prefix is not in it: one scheme is one grammar")
        (assert-equal #:expect 0
          #:got (assoc-ref cua-run "code")
          #:name "a cua session runs to its clean end too")
        (assert-equal #:expect "find-in-page"
          #:got (and cua-bindings (assoc-ref cua-bindings "C-f"))
          #:name "and its snapshot is the cua scheme's, not the emacs one's")
        (assert-equal #:expect #f
          #:got (and cua-bindings (assoc-ref cua-bindings "C-x C-f"))
          #:name "which has no emacs prefix either")))

    (test "a config directory's user modes load when no config file is named"
      ;; The launcher passes the platform config directory even when there is
      ;; no config.scm, so a modes/ directory alone works (ADR-106).
      (call-with-config-directory
       (lambda (directory modes)
         (call-with-output-file (in-vicinity modes "90-user.scm")
           (lambda (port)
             (display
              (string-append
               "(define keys (make-keymap 'user))\n"
               "(define-key keys \"C-c U\" 'user-show)\n"
               "(define-command (session-registry session) 'user-show '()\n"
               "  \"Show the user mode.\"\n"
               "  (lambda (session) '()) #:interactive '())\n"
               "(define-mode (session-modes session) 'user-show-mode\n"
               "  \"A user mode from the config directory.\"\n"
               "  #:keymap keys)\n"
               "(enable-mode session 'user-show-mode #:grant #t)\n")
              port)))
         (set! %keymap #f)
         (let* ((run (run-with-keyboard
                      (lambda ()
                        (with-keys "emacs"
                          (lambda ()
                            (with-config-directory-variable
                             directory
                             (lambda () (with-window run-main))))))))
                (bindings (and %keymap (assoc-ref %keymap "bindings"))))
           (assert-equal #:expect 0
             #:got (assoc-ref run "code")
             #:name "the session runs to its clean end with no config file")
           (assert-equal #:expect "user-show"
             #:got (and bindings (assoc-ref bindings "C-c U"))
             #:name "the user mode's key reached the keymap the host routes")
           (assert-equal #:expect ""
             #:got (assoc-ref run "stderr")
             #:name "no file and a good modes directory is not a failure")))))

    (test "a configuration file chooses the key scheme the session compiles"
      ;; The environment in this run says cua; the file says vi.  A file row is
      ;; explicit and must win, and the snapshot is the proof that it reached the
      ;; session rather than only the reader.
      (call-with-config-file
       "(anansi! 'key-scheme 'vi)\n"
       (lambda (config)
         (let* ((run (run-with-config-file config))
                (bindings (and %keymap (assoc-ref %keymap "bindings"))))
           (assert-equal #:expect 0
             #:got (assoc-ref run "code")
             #:name "the configured session runs to its clean end")
           (assert-equal #:expect "tab-next"
             #:got (and bindings (assoc-ref bindings "j"))
             #:name "the file's vi map reached the snapshot the host routes")
           (assert-equal #:expect #f
             #:got (and bindings (assoc-ref bindings "C-x C-f"))
             #:name "the environment's cua map did not override the file")))))
    (test "a normal start reports a configuration finding and keeps going"
      (call-with-config-file
       "(anansi! 'nope 1)\n"
       (lambda (config)
         (let* ((run (run-with-config-file config))
                (err (assoc-ref run "stderr")))
           (assert-equal #:expect 0
             #:got (assoc-ref run "code")
             #:name "an unknown row does not stop a normal session")
           (assert-true (and (string-contains err "unknown setting nope") #t)
             #:name "the finding is reported to stderr")
           (assert-true (and (string-contains err "nope") #t)
             #:name "the report names the row the file misspelled")))))
    (test "a routed reload-config applies the file and republishes the grammar"
      (call-with-config-file
       "(anansi! 'key-scheme 'emacs)\n"
       (lambda (config)
         (set! %reloaded-keymap #f)
         (let* ((run (run-with-keyboard
                      (lambda () (with-config config (lambda () (with-window run-main))))
                      #:host (lambda (port) (host-with-a-config-reload port config))))
                (bindings (and %reloaded-keymap
                            (assoc-ref %reloaded-keymap "bindings"))))
           (assert-equal #:expect 0
             #:got (assoc-ref run "code")
             #:name "the session ends through the host's quit")
           (assert-equal #:expect "tab-next"
             #:got (and bindings (assoc-ref bindings "j"))
             #:name "the reloaded file's vi map reached the host without a restart")
           (assert-equal #:expect #f
             #:got (and bindings (assoc-ref bindings "C-x C-f"))
             #:name "and the emacs prefix it replaced is gone")
           (assert-true
             (and (string-contains (assoc-ref run "stdout") "reloaded") #t)
             #:name "the reload left its row in the echo the transcript prints")))))
    (test "a configuration file's idle interval reaches the core's clock"
      (call-with-config-file
       "(anansi! 'tab-unload-idle 0)\n"
       (lambda (config)
         (let* ((run (run-with-config-file config #:host host-with-idle-tabs))
                (out (assoc-ref run "stdout")))
           (assert-equal #:expect 0
             #:got (assoc-ref run "code")
             #:name "a configured zero interval still ends through the host")
           (assert-equal #:expect "v1"
             #:got %idle-suspend-seen
             #:name "the file's interval made the core suspend the hidden tab")
           (assert-true (and (string-contains out "tab 2 parent 1") #t)
             #:name "the configured run still opened the page's second tab")
           (assert-equal #:expect ""
             #:got (assoc-ref run "stderr")
             #:name "the configured idle policy is not a failure")))))
    (test "a configuration file's new-tab policy reaches the session"
      (call-with-config-file
       "(anansi! 'open-new-tab-policy 'sibling)\n"
       (lambda (config)
         (let* ((run (run-with-config-file config #:host host-with-a-popup))
                (out (assoc-ref run "stdout")))
           (assert-equal #:expect 0
             #:got (assoc-ref run "code")
             #:name "the configured policy still ends cleanly")
           (assert-true (and (string-contains out "tab 2 parent #f") #t)
             #:name "sibling put the requested tab beside the root, not under it")
           (assert-true (and (string-contains out "Popup Page") #t)
             #:name "the requested tab's page still became the active page")))))
    (test "an unknown key scheme stops the core before it connects"
      (let* ((run (with-environment
                    (fresh-socket-path)
                    %token
                    (lambda () (with-keys "vim" run-main))))
             (code (assoc-ref run "code"))
             (sentence (report-of run)))
        (assert-equal #:expect 1
          #:got code
          #:name "a scheme nobody has is a non-zero exit")
        (assert-true (and (string-contains sentence %keys-variable) #t)
          #:name "the sentence names the variable to fix")
        (assert-true (and (string-contains sentence "emacs cua vi") #t)
          #:name "and lists the schemes this build has, so a typo is one line")))

    (test "prompt.input refreshes the prompt and RET opens the row over the socket"
      ;; The wire path M2-03 adds: the host routes `C-x C-f` as a command, types
      ;; through `prompt.input`, and the core publishes the refreshed snapshot and
      ;; sends the row's navigation.  Neither side edits the other's prompt.
      (set! %prompt-snapshots '())
      (set! %prompt-navigations '())
      (let* ((run (call-with-host host-with-a-prompt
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
             (inputs (map (lambda (snapshot) (assoc-ref snapshot "input"))
                          (reverse %prompt-snapshots)))
             (urls (reverse %prompt-navigations)))
        (assert-equal #:expect 0
          #:got code
          #:name "the session ends cleanly after the prompt submits")
        (assert-true (and (member "guile scheme" inputs) #t)
          #:name "the core published the input the host typed")
        (assert-true (and (member "https://duckduckgo.com/?q=guile%20scheme" urls) #t)
          #:name "RET negotiated the row's URL as an ordinary navigation")
        (assert-true (and (string-contains out "command open") #t)
          #:name "the routed command opened the prompt in the core")
        (assert-true (and (string-contains out "command quit") #t)
          #:name "and the fixture's quit ended the same session")))

    (test "C-h k over the socket asks, previews and opens the *Key* page"
      ;; M3-03's product path: the host routes the command event, the core opens
      ;; its prompt (not a capability it does not have), and Return opens the
      ;; description in a buffer of its own instead of a vanishing echo row.
      (set! %key-description-input #f)
      (set! %key-description-url #f)
      (let* ((run (call-with-host host-with-a-key-description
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
             (input %key-description-input)
             (page (and %key-description-url (uri-decode %key-description-url))))
        (assert-equal #:expect 0
          #:got code
          #:name "the session ends cleanly after the report page opened")
        (assert-true (and input #t)
          #:name "the core published the prompt the command event opened")
        (assert-true (and (string-contains (assoc-ref input "title")
                                           "type a sequence")
                       #t)
          #:name "whose title says the sequence is typed in notation")
        (assert-true (and %key-description-url
                       (string-prefix? "data:text/html" %key-description-url)
                       #t)
          #:name "Return opened the description as the *Key* buffer's page")
        (assert-true (and page (string-contains page "C-x C-f runs open") #t)
          #:name "the page names the command the sequence runs")
        (assert-true (and page
                       (string-contains page "Interactively it takes no arguments")
                       #t)
          #:name "and carries the documentation")
        (assert-true (and (string-contains out "command describe-key") #t)
          #:name "the host's chord reached the command through `apply-command!'")))

    (test "list-faces reaches a window as the *Faces* page over the socket"
      ;; The user's flow end to end (M3-06): the host routes the command the key
      ;; compiled to, the core builds the report page in a buffer of its own and
      ;; asks the host to open it, and the page a person reads is the rows page
      ;; with every face, not a truncated echo row.
      (set! %report-url #f)
      (let* ((run (call-with-host host-with-report-page
                                  (lambda (path)
                                    (run-on path
                                            (with-environment
                                             path
                                             %token
                                             (lambda ()
                                               (with-open-url
                                                 (lambda () (with-window run-main)))))))))
             (code (assoc-ref run "code"))
             (page (and %report-url (uri-decode %report-url))))
        (assert-equal #:expect 0
          #:got code
          #:name "the session ends cleanly after the report page was opened")
        (assert-true (and %report-url
                       (string-prefix? "data:text/html" %report-url)
                       #t)
          #:name "the core navigated the window to the rows page")
        (assert-true (and page (string-contains page "default -- ") #t)
          #:name "starting with the first face, which a truncated tail would lose")
        (assert-true
          (and page
            (string-contains page "tab-active -- The tab the core made current.")
            #t)
          #:name "and carrying the whole list, not the twenty rows a window draws")))

    (test "an open prompt keeps the loop ticking with the idle policy off"
      ;; M2-01's promise is that the event loop polls a prompt's asynchronous
      ;; deliveries, and M2-04 found that the loop could not: the two session
      ;; procedures it reaches -- the tick itself, and the open-prompt test that
      ;; picks the interval -- were missing from this program's `#:select' list.
      ;; With the idle policy on, the interval is the idle one and the prompt
      ;; branch is never evaluated, so the tick failed silently under a catch and
      ;; a slow source's rows never arrived; with the policy off the same missing
      ;; name killed the session instead.  Both halves are asserted here, on a
      ;; real socket: the session survives, and nothing was swallowed as a
      ;; failure.
      (set! %prompt-snapshots '())
      (set! %prompt-navigations '())
      (let* ((run (call-with-host host-with-a-prompt
                                  (lambda (path)
                                    (run-on path
                                            (with-environment
                                             path
                                             %token
                                             (lambda ()
                                               (with-idle "off"
                                                          (lambda ()
                                                            (with-open-url
                                                              (lambda ()
                                                                (with-window
                                                                 run-main)))))))))))
             (code (assoc-ref run "code"))
             (out (assoc-ref run "stdout"))
             (err (assoc-ref run "stderr")))
        (assert-equal #:expect 0
          #:got code
          #:name
          "a session with the idle policy off and a prompt open ends cleanly")
        (assert-true (and (pair? %prompt-snapshots) #t)
          #:name
          "and the prompt stayed open long enough for the loop to poll it")
        (assert-false (and (string-contains out "prompt tick failed") #t)
          #:name "no poll of the prompt was swallowed as a failure")
        (assert-false (and err (string-contains err "Unbound variable") #t)
          #:name "and no name the loop calls was unbound")))

    (test "a renderer crash shows the crash page, and R navigates back to the address"
      ;; M1-07's *done when*, over the real protocol: the host reports a crash the
      ;; way CEF does, the core shows its crash page without being asked, and the
      ;; routed `R' turns into a navigate to the address the buffer kept.
      (set! %keymap #f)
      (set! %crash-navigation #f)
      (set! %restart-navigation #f)
      (set! %navigation-urls '())
      (let* ((run (call-with-host host-with-a-crash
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
          #:name "the session ends cleanly after the restart and quit")
        (assert-equal #:expect "restart"
          #:got (and bindings (assoc-ref bindings "R"))
          #:name "the snapshot the host routes carries R as restart")
        (assert-true (and %crash-navigation #t)
          #:name "the core navigated a view to its crash page when the renderer ended")
        (assert-equal #:expect "data:text/html;charset=utf-8,"
          #:got (substring (assoc-ref %crash-navigation "url") 0 29)
          #:name "the crash page is the core's own SXML document")
        (assert-equal #:expect "https://example.org/"
          #:got (assoc-ref %crash-navigation "display")
          #:name "while the chrome is still told the address that crashed")
        (assert-equal #:expect "failed"
          #:got (assoc-ref %crash-navigation "displayState")
          #:name "and that the address is still failed")
        (assert-true (and %restart-navigation #t)
          #:name "R sent a navigation back to the page")
        (assert-equal #:expect "https://example.org/"
          #:got (assoc-ref %restart-navigation "url")
          #:name "to the address the buffer kept, not the crash document")
        (assert-equal #:expect #f
          #:got (assoc-ref %restart-navigation "displayState")
          #:name "and the address is no longer reported as failed")
        (assert-true (and (string-contains out "Late Title") #t)
          #:name "the host reported a late title from the dead document")
        (assert-true (and (string-contains out "internal page, ignored") #t)
          #:name "and the core ignored it while the crash page was up")
        (assert-true (and (string-contains out "https://example.org/late") #t)
          #:name "the host also reported a late URL from the dead document")
        (assert-true (and (string-contains out "not this internal page, ignored") #t)
          #:name "which the crash page did not take as its own")
        (assert-true (and (string-contains out "retired internal document, ignored") #t)
          #:name "the aborted crash-document load after R was ignored too")
        (assert-length #:expect 3
          #:got %navigation-urls
          #:name (string-append "the run navigated only the page, the crash page and "
                                "the restart -- no error page"))
        (assert-true (and (string-contains out "view.crashed") #t)
          #:name "the core reports the crash event it applied")
        (assert-true (and (string-contains out "command restart") #t)
          #:name "and the restart command the host routed")
        (assert-equal #:expect ""
          #:got (assoc-ref run "stderr")
          #:name "a crash is reported to the user, not as a program failure")))
    (test "C-x h prints the visit tree's rows through the core"
      ;; The command composes rows and the session keeps them in its echo; this is
      ;; the program turning them into the transcript a headless session has.
      (let* ((run (call-with-host host-with-a-visit-tree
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
          #:name "the session ends cleanly after the visit tree and the quit chord")
        (assert-true (and (string-contains out "command visit-tree") #t)
          #:name "the host routed the key the snapshot binds to visit-tree")
        (assert-true (and (string-contains out "chrome path: Example Domain") #t)
          #:name "the path row reaches the transcript, labelled by the title")
        (assert-true (and (string-contains out "chrome > Example Domain") #t)
          #:name "and so does the marked root of the branch")
        (assert-equal #:expect ""
          #:got (assoc-ref run "stderr")
          #:name "showing the tree is not a failure")))
    (test "a host's target=_blank request opens a child tab in the core"
      (let* ((run (call-with-host host-with-a-popup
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
          #:name "the session ends cleanly after the requested tab")
        (assert-true (and (string-contains out "view.new-tab-request") #t)
          #:name "the core applied the page's new-tab event")
        (assert-true (and (string-contains out "tab 2 parent 1") #t)
          #:name "the transcript names the new tab and its parent")
        (assert-true
          (and (string-contains out "Popup Page") #t)
          #:name "the requested tab's page became the tab the mode line shows")
        (assert-equal #:expect ""
          #:got (assoc-ref run "stderr")
          #:name "a popup is a page's request, not a program failure")))
    (test "a host that refuses a popup view leaves the core running"
      (let* ((run (call-with-host host-that-refuses-a-popup-view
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
          #:name "the session ends only because the host asked it to")
        (assert-true (and (string-contains out "view.new-tab-request v1 failed") #t)
          #:name "the refused popup is reported as a page-level failure")
        (assert-equal #:expect ""
          #:got (assoc-ref run "stderr")
          #:name "a host refusal is not a program failure")))
    (test "the core's own clock suspends a hidden tab after the idle interval"
      (let* ((run (call-with-host host-with-idle-tabs
                                  (lambda (path)
                                    (run-on path
                                            (with-environment
                                             path
                                             %token
                                             (lambda ()
                                               (with-open-url
                                                 (lambda ()
                                                   (with-window
                                                     (lambda ()
                                                       (with-idle "0" run-main)))))))))))
             (code (assoc-ref run "code"))
             (out (assoc-ref run "stdout")))
        (assert-equal #:expect 0
          #:got code
          #:name "the session ends only because the host asked it to")
        (assert-equal #:expect "v1"
          #:got %idle-suspend-seen
          #:name "the idle policy suspended the hidden tab's view")
        (assert-true (and (string-contains out "tab 2 parent 1") #t)
          #:name "the second tab was created by the page's request")
        (assert-equal #:expect #f
          #:got %late-report-navigated
          #:name "a late crash report for the suspended view navigated nothing")
        (assert-equal #:expect ""
          #:got (assoc-ref run "stderr")
          #:name "an idle unload is not a failure")))

    (test "a malformed idle interval stops the core before it connects"
      (let* ((run (with-environment
                    (fresh-socket-path)
                    %token
                    (lambda () (with-idle "soon" run-main))))
             (code (assoc-ref run "code")))
        (assert-equal #:expect 1
          #:got code
          #:name "a typo is a non-zero exit")
        (assert-true (and (string-contains (report-of run) %idle-variable) #t)
          #:name "and the sentence names the variable to fix")))

    (test "a host that closes the socket ends the core cleanly"
      (let* ((run (hang-up-run))
             (code (assoc-ref run "code")))
        (assert-equal #:expect 0
          #:got code
          #:name "the exit code is zero")
        (assert-equal #:expect ""
          #:got (assoc-ref run "stderr")
          #:name "a host that went away is not a failure to report")))

    ;; ====== Hooks (M3-02) ======
    (test "M-3-02 an event reaching the core runs its hook after the buffer is written"
      ;; The one seam the hook module cannot prove: `apply-event!' is where the
      ;; loop hands a real host event to the session, and the dispatch there is
      ;; what makes a hook part of the browser rather than of a test.  The
      ;; private binding is deliberate: exporting it would widen `(anansi
      ;; core)' for a test, and the property is about the loop's own code.
      (let* ((session (make-session #:request (lambda (method parameters) '())
                                    #:close (lambda () #t)))
             (registry (session-hooks session))
             (seen '())
             (hook (define-hook registry 'view.title-changed
                                "Notice a title the engine reported.")))
        (set-window-view! (session-window session) "v1")
        (assert-eq #:expect hook
          #:got (hook-registry-ref registry 'view.title-changed)
          #:name "the session owns the hook the test defined")
        (add-hook-handler! registry 'view.title-changed
                           (lambda (session event)
                             (set! seen (list (buffer-title (session-buffer session))
                                              (assoc-ref event "title")))))
        (add-hook-handler! registry 'view.title-changed
                           (lambda (session event)
                             (error "the core hook broke")))
        (let ((settled ((@@ (anansi core) apply-event!)
                        session
                        '(("event" . "view.title-changed")
                          ("view" . "v1")
                          ("title" . "Example")))))
          (assert-equal #:expect #f
            #:got settled
            #:name "the event answers what the core said, not what the hook said")
          (assert-equal #:expect '("Example" "Example")
            #:got seen
            #:name "the handler saw the title the core had already written")
          (assert-equal #:expect 1
            #:got (length (session-echo session))
            #:name "and the raising handler left its report in the echo area"))))

    (test "a tab.click event reaches the session's switch and close, refusals included"
      (let* ((session (make-session #:request (lambda (method parameters) '())
                                    #:close (lambda () #t)))
             (workspace (session-workspace session))
             (id (tab-id (workspace-active-tab workspace))))
        (assert-equal #:expect #f
          #:got ((@@ (anansi core) apply-event!)
                 session
                 (list (cons "event" "tab.click")
                       (cons "tab" id)
                       (cons "action" "activate")))
          #:name "a click on the active tab answers without a load report")
        (assert-equal #:expect 1
          #:got (workspace-tab-count workspace)
          #:name "and activating the only tab changes nothing")
        ;; Closing the last tab is refused by the tab rule; the event catches the
        ;; refusal rather than ending the session.
        (assert-equal #:expect #f
          #:got ((@@ (anansi core) apply-event!)
                 session
                 (list (cons "event" "tab.click")
                       (cons "tab" id)
                       (cons "action" "close")))
          #:name "a refused close is a sentence, not the end of the session")
        (assert-equal #:expect 1
          #:got (workspace-tab-count workspace)
          #:name "and the last tab is still there")
        (assert-equal #:expect #f
          #:got ((@@ (anansi core) apply-event!)
                 session
                 (list (cons "event" "tab.click")
                       (cons "tab" 99)
                       (cons "action" "activate")))
          #:name "an unknown id changes nothing")))

    (test "a window.resized event resizes the core's frame and ignores a zero size"
      (let* ((session (make-session #:request (lambda (method parameters) '())
                                    #:close (lambda () #t)
                                    #:send (lambda (message) #t)))
             (frame (session-frame session)))
        (assert-equal #:expect #f
          #:got ((@@ (anansi core) apply-event!)
                 session
                 (list (cons "event" "window.resized")
                       (cons "width" 800)
                       (cons "height" 600)))
          #:name "the resize event is not a load report")
        (assert-equal #:expect '(800 . 600)
          #:got (frame-size frame)
          #:name "the core's frame takes the space the window reported")
        (assert-equal #:expect #f
          #:got ((@@ (anansi core) apply-event!)
                 session
                 (list (cons "event" "window.resized")
                       (cons "width" 0)
                       (cons "height" 600)))
          #:name "a zero width is ignored rather than refused into a dead session")
        (assert-equal #:expect '(800 . 600)
          #:got (frame-size frame)
          #:name "and the frame keeps the last valid size")))

    (test "M-6-01c a permission request answers with the stored decision"
      (let* ((sent (vector '()))
             (session (make-session
                       #:request (lambda (method parameters)
                                   (if (equal? "view.create" method)
                                     (list (cons "view" "v1"))
                                     '()))
                       #:close (lambda () #t)
                       #:send (lambda (message)
                                (vector-set! sent 0
                                             (cons message (vector-ref sent 0)))))))
        (session-dispatch session 'open-url (list "https://example.org/"))
        (session-permission-grant! session "https://example.org" 'notifications 'always)
        (vector-set! sent 0 '())
        (let ((settled #f))
          (with-output-to-string
            (lambda ()
              (set! settled
                    ((@@ (anansi core) apply-event!)
                     session
                     '(("event" . "view.permission-request")
                       ("view" . "v1")
                       ("origin" . "https://example.org")
                       ("kind" . "notifications"))))))
          (assert-equal #:expect #f
            #:got settled
            #:name "a permission request is not a load report")
          (let ((decisions
                 (filter (lambda (message)
                           (equal? "view.permission-decision"
                                   (assoc-ref message "event")))
                         (reverse (vector-ref sent 0)))))
            (assert-length #:expect 1
              #:got decisions
              #:name "the core sent one decision event")
            (assert-equal #:expect "allow"
              #:got (assoc-ref (car decisions) "verdict")
              #:name "with the stored verdict")
            (assert-equal #:expect "v1"
              #:got (assoc-ref (car decisions) "view")
              #:name "to the view that asked")))))

    (test "M-3-02 settle-title! prints a report the late title hook leaves"
      (let* ((session (make-session #:request (lambda (method parameters) '())
                                    #:close (lambda () #t)))
             (registry (session-hooks session))
             (queue (make-q))
             (connection ((@@ (anansi ipc) %make-connection)
                          #f #f '() queue 0 #f #f #f)))
        (set-window-view! (session-window session) "v1")
        (define-hook registry 'view.title-changed "Notice a title.")
        (add-hook-handler! registry 'view.title-changed
                           (lambda (session event)
                             (error "the title broke")))
        ((@@ (anansi ipc) enqueue-event!)
         connection
         '(("event" . "view.title-changed")
           ("view" . "v1")
           ("title" . "Example")))
        (let ((output (with-output-to-string
                        (lambda ()
                          ((@@ (anansi core) settle-title!)
                           connection
                           session)))))
          (assert-equal #:expect
            (string-append
             "anansi: view.title-changed v1 \"Example\"\n"
             "anansi: chrome the hook view.title-changed"
             " handler 1 failed: the title broke\n")
            #:got output
            #:name "the report was drawn before the demo quit")
          (assert-equal #:expect '()
            #:got (session-echo session)
            #:name "and the echo area was cleared, so it cannot print twice")
          (assert-equal #:expect "Example"
            #:got (buffer-title (session-buffer session))
            #:name "the title event was still applied"))))))

(define (spec)
  (veritas-run core-suite))
