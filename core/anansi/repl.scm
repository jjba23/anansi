;; anansi -- the read-eval-print loop, over an opt-in socket
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; A live Scheme prompt into the running browser (README.md, the REPL; task
;; M3-07).
;;
;; The REPL asks for four things, and each one is a decision this module makes
;; rather than an accident of how it was written:
;;
;; *Opt-in, on a Unix socket, mode 0600, in the runtime directory.*  The socket is
;; only opened when the configuration's `repl' row (or `ANANSI_REPL') asks for it,
;; it lives beside the IPC socket in the directory the launcher created 0700, and
;; the file itself is 0600.  A browser does not open a programming-language
;; listener on a machine where nobody asked for one.
;;
;; *The REPL never touches the UI thread.*  The socket's I/O runs in a thread of
;; its own -- accepting a client, reading a line, writing an answer -- and every
;; form it reads is *queued* for the event loop.  The loop evaluates it (through
;; `repl-drain!') and hands the answer back.  So a form that changes browser or
;; chrome state runs on the loop that owns that state, and a form that blocks
;; blocks nothing but the person typing it; there is no second writer of a buffer,
;; a tab or a frame, which is invariant 4 applied to the one feature that would
;; otherwise break it.
;;
;; *One line in, one line out.*  A form is one line of text; the answer is one
;; line of JSON, `{"ok":true,"value":"#t"}` or `{"ok":false,"error":"..."}`.  No
;; ids are needed because a connection has exactly one form outstanding at a time
;; -- the thread reads the next only after writing the answer to the last -- and a
;; protocol a person can drive with `socat' is the point of a REPL socket.
;;
;; *`anansi repl' is the client.*  It is the launcher's (`launcher.rs`), and it
;; speaks this protocol: standard input to the socket, the answer's value to
;; standard output.  Nothing in the core knows that a client exists.
;;
;; Nothing here puts Scheme on the input or frame path (invariant 2): a form is
;; read at a human's speed, not a keystroke's, and no path here runs while a page
;; is rendering.  Nothing here names an OS, an absolute path or a platform service
;; either (invariant 12): the socket's path is given by the caller, which is the
;; program that already knows where the launcher put the runtime directory.

(define-module (anansi repl)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (ice-9 rdelim)
  #:use-module (ice-9 poll)
  #:use-module (ice-9 threads)
  #:use-module (json)
  #:use-module (anansi api)
  #:use-module ((anansi pages) #:select (rows-page-url))
  #:use-module ((anansi session)
                #:select (show-internal-page show-input-prompt!))
  #:export (repl-socket-name
            make-repl
            repl?
            repl-socket-path
            repl-open
            repl-close
            repl-serving?
            repl-serve!
            repl-drain!
            repl-tick-milliseconds
            repl-evaluate
            session-module
            eval-expression
            show-repl
            install-repl!))

;; The file name of the socket, beside the IPC socket in the launcher's runtime
;; directory.  It is a name and not a path: a module that named a directory would
;; be a second answer to where a user's runtime files live (the configuration's rule,
;; applied to the runtime side).
(define (repl-socket-name)
  "Return the file name of the REPL socket, which the launcher's runtime holds.

It is @code{repl.sock}: the launcher appends it to the directory it created 0700,
and this module appends nothing of its own."
  "repl.sock")

;; How often the event loop drains the queue while a REPL is open, in
;; milliseconds.  It is the price of the round-trip budget: the loop sleeps in
;; `poll' until either the host says something or this interval passes, so a form
;; waits at most one interval for the loop.  One millisecond keeps a round trip
;; well inside the 5 ms REPL round-trip budget of the budgets table in
;; `docs/quality.md`, and costs a syscall per millisecond only while somebody has
;; asked for a REPL.
(define %tick-milliseconds
  1)

(define (repl-tick-milliseconds)
  "Return how often the event loop drains the REPL queue while it is open.

A whole number of milliseconds: the loop takes the smaller of this and its other
maintenance intervals, so a session with a REPL wakes at least this often."
  %tick-milliseconds)

;; One queued form: the text the client sent, whether the loop has answered, the
;; answer, and the mutex and condition the client waits on.  A vector because it
;; is written by two threads and read by one, and a record would need four
;; accessors nobody else uses.
(define %entry-form 0)
(define %entry-done? 1)
(define %entry-answer 2)
(define %entry-mutex 3)
(define %entry-condition 4)

(define (make-entry form)
  (vector form #f #f (make-mutex) (make-condition-variable)))

(define-record-type <repl>
  (%make-repl path listener queue queue-mutex module closed?)
  %repl?
  (path %repl-socket-path)
  (listener repl-listener set-repl-listener!)
  ;; The forms the socket's thread has read and the loop has not evaluated,
  ;; oldest first.  Guarded by QUEUE-MUTEX, because the thread pushes and the
  ;; loop takes.
  (queue repl-queue set-repl-queue!)
  (queue-mutex repl-queue-mutex)
  ;; The module forms are evaluated in, built on the first form: `(anansi api)`
  ;; and the session, and nothing else.  A REPL that could reach an internal
  ;; module would be a second public API.
  (module repl-module set-repl-module!)
  (closed? repl-closed? set-repl-closed?!))

(define (repl? value)
  "Return @code{#t} when @var{value} is a REPL server."
  (%repl? value))

(define (repl-socket-path repl)
  "Return the path of the Unix socket @var{repl} listens on."
  (%repl-socket-path repl))

(define (refuse procedure message . arguments)
  (apply scm-error 'repl-error procedure message arguments (list #f)))

;; A refusal a command's caller reports is a `command-error', the key `M-x' and a
;; key binding already know how to show.  It is spelled here rather than imported
;; because `(anansi session)' keeps its own copy internal: two modules that refuse
;; commands share a key, not a helper.
(define (refuse-command procedure message . arguments)
  (apply scm-error 'command-error procedure message arguments (list #f)))

(define* (make-repl #:key path)
  "Return a closed REPL value that would listen on @var{path}.

Nothing is bound until `repl-open' is called, so constructing a value is free and
a test can name a path it made.  @var{path} is the socket's full path; the
launcher's program is what composes it from the runtime directory."
  (unless (and (string? path) (> (string-length path) 0))
    (refuse 'make-repl "a REPL's socket path is a non-empty string, not ~s" path))
  (%make-repl path #f '() (make-mutex) #f #f))

(define (check-open procedure repl)
  (unless (repl? repl)
    (refuse procedure "a REPL is a value `make-repl' made, not ~s" repl))
  (unless (repl-listener repl)
    (refuse procedure "the REPL at ~a is not open" (repl-socket-path repl)))
  repl)

(define (repl-serving? repl)
  "Return @code{#t} when @var{repl} has a listening socket."
  (and (repl? repl) (repl-listener repl) #t))

(define (repl-open repl)
  "Bind @var{repl}'s socket, listen, and answer the REPL it opened.

The socket file is created 0600 in its directory, and a stale file at the path is
removed first: a core that was killed leaves the socket behind, and refusing to
start because of a dead process's file would be a browser that cannot recover.  The
directory is the caller's: it exists, and it is the launcher that made it 0700."
  (unless (repl? repl)
    (refuse 'repl-open "a REPL is opened, not ~s" repl))
  (let* ((path (repl-socket-path repl))
         (endpoint (socket AF_UNIX SOCK_STREAM 0)))
    (when (file-exists? path)
      (delete-file path))
    (catch #t
           (lambda ()
             (bind endpoint AF_UNIX path)
             (listen endpoint 4)
             ;; The mode is set here and not left to the umask: a socket whose
             ;; permissions depend on the caller's shell is a socket anybody on
             ;; the machine may talk to.
             (chmod path #o600))
           (lambda (key . arguments)
             (catch #t (lambda () (close-port endpoint)) (lambda rest #t))
             (refuse 'repl-open
                     "the REPL socket ~a could not be bound: ~a"
                     path
                     (if (eq? key 'system-error)
                       (car (cddr arguments))
                       key))))
    ;; The record is filled in place, not copied: the thread that serves the
    ;; socket holds this value, and a close has to be visible to it.
    (set-repl-listener! repl endpoint)
    (set-repl-closed?! repl #f)
    repl))

(define (repl-close repl)
  "Close @var{repl}'s socket and remove its file, and answer the closed REPL.

Closing twice is not an error: the event loop closes on every way out, and a
socket somebody else closed first is the same fact."
  (unless (repl? repl)
    (refuse 'repl-close "a REPL is closed, not ~s" repl))
  (set-repl-closed?! repl #t)
  (when (repl-listener repl)
    (catch #t (lambda () (close-port (repl-listener repl))) (lambda rest #t))
    (set-repl-listener! repl #f))
  (when (file-exists? (repl-socket-path repl))
    (catch #t (lambda () (delete-file (repl-socket-path repl))) (lambda rest #t)))
  repl)

;; ====== The socket's side: read a line, queue the form, wait ======

(define (queue-push! repl entry)
  (lock-mutex (repl-queue-mutex repl))
  (dynamic-wind (lambda () #t)
    (lambda ()
      (set-repl-queue! repl (append (repl-queue repl) (list entry))))
    (lambda () (unlock-mutex (repl-queue-mutex repl))))
  entry)

(define (queue-take! repl)
  (lock-mutex (repl-queue-mutex repl))
  (dynamic-wind (lambda () #t)
    (lambda ()
      (let ((queued (repl-queue repl)))
        (set-repl-queue! repl '())
        queued))
    (lambda () (unlock-mutex (repl-queue-mutex repl)))))

;; Ask the loop to evaluate FORM and answer the answer.
;;
;; The wait has no timeout on purpose.  The only thing that can end it is the
;; event loop, and the event loop's end is the process's end: a client that is
;; still waiting then sees its socket close, which is a fact it can report without
;; this side inventing a second one.  A timeout here would mean a form could be
;; answered twice -- once by the loop and once by the clock -- and a REPL that
;; guesses is worse than a REPL that waits.
(define (ask-the-loop repl form)
  (let ((entry (queue-push! repl (make-entry form))))
    (lock-mutex (vector-ref entry %entry-mutex))
    (let loop ()
      (unless (vector-ref entry %entry-done?)
        (wait-condition-variable (vector-ref entry %entry-condition)
                                 (vector-ref entry %entry-mutex))
        (loop)))
    (unlock-mutex (vector-ref entry %entry-mutex))
    (vector-ref entry %entry-answer)))

;; The line the client reads: one JSON object, on one line, like every other
;; message this tree writes.
(define (answer-line answer)
  (let ((ok? (car answer)))
    (scm->json-string
     (if ok?
       (list (cons "ok" #t) (cons "value" (cadr answer)))
       (list (cons "ok" #f) (cons "error" (cadr answer)))))))

;; The value a client's read answers when the connection is gone.  A symbol and
;; not the end-of-file object, because this module reads from a socket and wants
;; one spelling for "there is nothing more", whatever the port said.
(define %closed
  'repl-client-closed)

;; Read one client's forms until it hangs up.  A line that is not a form is
;; answered with the reader's own sentence and the connection stays open: a typo
;; is what a REPL is for.
(define (serve-client! repl client)
  (let loop ()
    (let ((line (catch #t
                       (lambda () (read-line client))
                       (lambda (key . arguments) %closed))))
      (unless (or (eq? line %closed) (eof-object? line))
        (let ((answer (answer-for repl line)))
          (catch #t
                 (lambda ()
                   (display (answer-line answer) client)
                   (newline client)
                   (force-output client))
                 (lambda (key . arguments) %closed))
          (loop))))))

;; One line of client text, as the answer the client reads.  A blank line answers
;; an empty value, a line whose first form does not read answers the reader's
;; sentence, and anything else is queued for the loop.
(define (answer-for repl line)
  (let ((text (string-trim-both line)))
    (cond
      [(string-null? text) (list #t "")]
      [else
        (let ((failure (cons #f #f)))
          (let ((form (catch #t
                             (lambda () (call-with-input-string text read))
                             (lambda (key . arguments)
                               (set-car! failure #t)
                               (set-cdr! failure (error-sentence key arguments))
                               #f))))
            (cond
              [(car failure) (list #f (cdr failure))]
              [(eof-object? form) (list #f "the line holds no form")]
              [else (ask-the-loop repl text)])))])))

(define %serve-poll-milliseconds
  100)

;; Wait until the listener has a client, answering #t, or a tick passed with none,
;; answering #f.  A closed listener answers #f: the poll reports an error, and a
;; REPL somebody closed must stop serving rather than spin.
(define (client-waiting? poll-set)
  (catch #t
         (lambda () (> (poll poll-set %serve-poll-milliseconds) 0))
         (lambda (key . arguments) #f)))

(define (repl-serve! repl)
  "Accept clients on @var{repl}'s socket and serve them, until it is closed.

It is meant to run in a thread of its own (`call-with-new-thread'), so the event
loop never waits on a client.  Each client gets an answer per line and is served
until it hangs up; a client that goes away is not an error, and one that breaks the
connection does not end the loop.

The listener is polled rather than blocked on, so `repl-close' ends this loop: a
thread stuck inside `accept' would outlive the socket it was accepting for, and a
process that closed its REPL would still have a thread for it."
  (check-open 'repl-serve! repl)
  (let ((poll-set (make-empty-poll-set)))
    (poll-set-add! poll-set (repl-listener repl) POLLIN)
    (let loop ()
      (unless (repl-closed? repl)
        (when (client-waiting? poll-set)
          (let ((client (catch #t
                               (lambda () (car (accept (repl-listener repl))))
                               (lambda (key . arguments) #f))))
            (when client
              (catch #t
                     (lambda () (serve-client! repl client))
                     (lambda (key . arguments) #t))
              (catch #t (lambda () (close-port client)) (lambda rest #t)))))
        (loop)))))

;; ====== The loop's side: evaluate what the thread queued ======

;; The module a form is evaluated in: the public API, and the session bound as
;; `session'.  It is built once per session and kept (see `session-module'),
;; because a form that defined something should still be there for the next one --
;; that is what a REPL is.
(define (repl-module-for session)
  (let ((module (make-module)))
    (module-use! module (resolve-module '(guile)))
    (module-use! module (resolve-module '(anansi api)))
    (module-define! module 'session session)
    module))

;; One raised value, as one line: an error is a sentence a person reads, not a
;; stack trace they have to parse.  `print-exception' writes the sentence and the
;; frame list on separate lines, and the sentence is the first non-empty one.
(define (error-sentence key arguments)
  (let* ((rendered
          (call-with-output-string
            (lambda (port) (print-exception port #f key arguments))))
         (lines (remove string-null? (string-split rendered #\newline))))
    (if (null? lines) (format #f "~a" key) (car lines))))

(define (repl-evaluate session form)
  "Evaluate FORM for SESSION, answering @code{(OK? TEXT)}.

@var{form} is the text a client sent, evaluated in the module this session's REPL
keeps -- `(anansi api)` and the session as @code{session}, and whatever earlier
forms defined.  The answer is the value printed as Scheme source, or the sentence of
the exception that ended it.  Evaluation happens here, on the event loop's thread,
and never in the socket's: the session is the loop's."
  (catch #t
         (lambda ()
           (let ((result (eval (call-with-input-string form read)
                               (session-module session))))
             (list #t (format #f "~s" result))))
         (lambda (key . arguments)
           (list #f (error-sentence key arguments)))))

;; ====== The REPL as a buffer and a command (M3-07) ======

;; The address, and the name, of the buffer the transcript is shown in.  A person
;; asks for it by name (`M-x repl'), the mode line shows the buffer's title, and
;; the address is what makes a second request find the same buffer.
(define %repl-address
  "anansi:repl")

(define %repl-buffer-name
  "*REPL*")

;; Where a session's transcript lives: in the *REPL* buffer's own variables, beside
;; the other per-page values (M1-08).  It is the buffer's because the transcript is
;; a property of the page the person is looking at, and a buffer that is closed and
;; asked for again starts empty -- which is what a transcript is.
(define %transcript-variable
  'repl-transcript)

;; How many entries the transcript keeps.  A REPL is where a person loops over a
;; list; five hundred answers already outlive the terminal they were typed into.
(define %transcript-limit
  500)

;; The module a session's forms are evaluated in, cached by session.  It is a weak
;; table so that a session that is gone -- every test that made one -- takes its
;; module with it, and so that two sessions in one process cannot see each other's
;; definitions.  A module *is* the REPL's state: a form that defines something is
;; still there for the next form, which is the difference between a REPL and an
;; evaluator.
(define %modules
  (make-weak-key-hash-table))

(define (session-module session)
  "Return the module @var{session}'s REPL evaluates forms in, making it once."
  (or (hash-ref %modules session)
    (let ((module (repl-module-for session)))
      (hash-set! %modules session module)
      module)))

;; The *REPL* buffer, when the session has one.
(define (repl-buffer session)
  (and (session? session)
    (find (lambda (candidate)
            (equal? (buffer-url candidate) %repl-address))
          (session-buffers session))))

;; The transcript's rows, oldest last, as the two lines a pair makes: the form
;; prefixed by the arrow a REPL types at, and the answer.
(define (transcript-rows session)
  (let ((buffer (repl-buffer session)))
    (if buffer
      (append-map (lambda (entry)
                    (list (string-append "> " (car entry))
                          (cdr entry)))
                  (buffer-variable buffer %transcript-variable '()))
      '())))

;; Add one form and its answer to the transcript, keeping the newest entries.
(define (note-transcript! session form answer)
  (let ((buffer (repl-buffer session)))
    (when buffer
      (let* ((entries (append (buffer-variable buffer %transcript-variable '())
                              (list (cons form answer))))
             (kept (if (> (length entries) %transcript-limit)
                     (list-tail entries (- (length entries) %transcript-limit))
                     entries)))
        (set-buffer-variable! buffer %transcript-variable kept)))
    session))

(define (show-repl session)
  "Show the session's *REPL* buffer, creating it when the session has none.

This is the `repl' command: it opens the buffer the transcript is written to, in the
focused window, so a person can read what the last forms answered without a
terminal.  It works whether or not the socket is open -- the buffer and the socket
are two doors onto the same module -- and a session with no window sends nothing,
which is what a headless test wants."
  (let* ((rows (transcript-rows session))
         (url (rows-page-url %repl-buffer-name rows)))
    (show-internal-page session %repl-address %repl-buffer-name url)))

;; What Return in the REPL's prompt does: evaluate the line, remember it in the
;; transcript, and show the buffer.  A form that raises is reported by name with the
;; prompt still open, so a typo is corrected rather than retyped.
(define (evaluate-line session text)
  (if (string-null? (string-trim-both text))
    (refuse-command 'eval-expression "there is no form to evaluate")
    (let ((answer (repl-evaluate session text)))
      (note-transcript! session text (cadr answer))
      (show-repl session)
      (unless (car answer)
        (refuse-command 'eval-expression "the form raised: ~a" (cadr answer)))
      (cadr answer))))

(define (eval-expression session)
  "Read a form in a prompt, evaluate it in the session's REPL, and show the result.

This is the `eval-expression' command, which the emacs scheme binds to
@code{C-x C-e}.  The form is typed into a single-line prompt (M3-07's input prompt)
and evaluated by `repl-evaluate' on the event loop's thread, in the same module the
REPL socket evaluates in; the value and the form are added to the *REPL* buffer's
transcript and the buffer is shown.  A malformed form or a raised one is refused by
name, and the prompt stays open so the text can be corrected."
  (show-input-prompt! session
                      "Evaluate: type a Scheme form, then Return"
                      (lambda (session text) (evaluate-line session text))))

(define (install-repl! session)
  "Define the REPL's two commands in @var{session}, and answer @var{session}.

The *socket* is not opened here: a session that installs the commands has a REPL
buffer and `C-x C-e`, and the socket is what the configuration's `repl' row asks
for.  Defining the commands always is what lets the key exist in every session and
the row decide only whether the outside world may talk to it."
  (define-command (session-registry session) 'repl '()
    "Show the *REPL* buffer: the forms evaluated and what they answered."
    show-repl
    #:interactive '())
  (define-command (session-registry session) 'eval-expression '()
    "Read a Scheme form in a prompt, evaluate it, and show the *REPL* buffer."
    eval-expression
    #:interactive '())
  session)

;; Answer ENTRY with what the evaluation said, and wake the client.  The answer is
;; stored before the flag is set, and both inside the mutex, so a client that
;; wakes sees both.
(define (answer-entry! entry answer)
  (lock-mutex (vector-ref entry %entry-mutex))
  (dynamic-wind (lambda () #t)
    (lambda ()
      (vector-set! entry %entry-answer answer)
      (vector-set! entry %entry-done? #t)
      (signal-condition-variable (vector-ref entry %entry-condition)))
    (lambda () (unlock-mutex (vector-ref entry %entry-mutex)))))

(define (repl-drain! repl session)
  "Evaluate every form the socket has queued for @var{session}, and answer them.

This is what the event loop calls, once per `repl-tick-milliseconds': the forms
arrive in the socket's thread, are evaluated here on the loop that owns the
session, and the answers wake the clients.  An empty queue costs one lock and no
evaluation, which is the common case.  Answers the number of forms evaluated."
  (unless (repl? repl)
    (refuse 'repl-drain! "a REPL is drained, not ~s" repl))
  (let ((queued (queue-take! repl)))
    (for-each
     (lambda (entry)
       (answer-entry! entry (repl-evaluate session (vector-ref entry %entry-form))))
     queued)
    (length queued)))
