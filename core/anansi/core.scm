;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The program the launcher starts: the core's own process (README.md, the processes).
;;
;; `anansi-core' is a Guile 3 process that the launcher starts beside the host
;; and restarts when it dies.  It finds the socket the launcher bound, proves who
;; it is with the handshake token, and then *is the browser*: with
;; =ANANSI_OPEN_URL= set it opens that URL through the real command registry,
;; and it applies every =view.*= event the engine reports to the buffer those
;; commands act on.
;;
;; That is the smallest end-to-end path the project has: =maak demo= starts this
;; process beside a host driving the scripted double, and the transcript is the
;; real protocol -- handshake, =view.create=, =view.command= =navigate=,
;; =view.load-changed=, =view.title-changed=, the mode line -- with no browser
;; installed and no display.  Nothing in the file knows which engine answered,
;; which is invariant 2 as a property of the code: the core sees a view handle,
;; the engine's reports, and the compiled keymap it hands the host, exactly as it
;; will when M0-06 puts Chromium behind the same messages.
;;
;; What this module is not.  The records and the commands are their own modules:
;; `(anansi buffer)', `(anansi window)', `(anansi command)' and
;; `(anansi session)' arrived with M0-07, and this file builds one session
;; after the handshake and holds nothing else.  It also routes the command event a
;; key produced through the same registry the open-url path uses; the event loop of
;; The event loop is M0-09 and later, so there is still no timer driving commands.  A
;; keymap is pushed at startup, commands run, and an event's hooks are run after
;; the core applies it; the visit tree is the session's (M1-08) -- a command that renders
;; chrome rows (`C-x h') leaves them in the session's echo, and this file writes
;; them to the transcript, the smallest chrome a headless core has.  The one thing
;; this file does own is the shape of a *failure*: the
;; process reports it in a single sentence and exits non-zero, which is what the
;; launcher's restart policy and `*Messages*' are built on (the failure model).
;;
;; Invocation.  The launcher runs the core through the Guile that carries the
;; core's dependencies, and takes the exit status from `main':
;;
;;   guile -L /path/to/core -c '(exit ((@ (anansi core) main)))'
;;
;; `main' returns an exit code rather than calling `exit' itself, so that a test
;; can run it in this process and look at what it said and what it returned.  A
;; zero is a clean end: the host closed the socket, or asked the core to quit.  A
;; non-zero is one sentence on stderr naming what failed -- an unset variable, a
;; socket nobody is listening on, a token the host refused, or a deadline that
;; passed -- and no attempt to paper over it.
;;
;; Two variables are the whole of the environment contract, and they are read
;; here rather than in `(anansi ipc)' so that the transport stays a library
;; that takes its socket as an argument:
;;
;;   ANANSI_IPC_SOCKET  the absolute path of the socket the host bound
;;   ANANSI_IPC_TOKEN   the lowercase hex handshake token the host minted
;;
;; Nothing here runs on a frame or an input path, and nothing here names an OS,
;; an absolute home directory or a platform service: the file is the same on
;; every tier (invariant 12, "Portability is structural").

(define-module (anansi core)
  #:declarative? #t
  #:use-module (anansi ipc)
  #:use-module (ice-9 format)
  #:use-module (ice-9 popen)
  #:use-module (ice-9 textual-ports)
  ;; The REPL's socket I/O runs in a thread of its own (M3-07).
  #:use-module (ice-9 threads)
  ;; The policy bundle is printed as JSON by `--dump-policy' (M3-06), so the
  ;; program reads `(json)' itself: the bundle's own encoder is in
  ;; `(anansi policy)' and this is the one call that turns its value into the
  ;; text a person or the host's decoder reads.
  #:use-module (json)
  ;; Only the constructor, not the whole module: what this program needs from a
  ;; session is to build one.  `#:select' is also how a module says it wants
  ;; nothing to do with the names it does not use -- `quit-session' is one of
  ;; them here, because the transport's `ipc-close' is what ends this
  ;; conversation.
  #:use-module (anansi config)
  ;; M4-02: the visit tree as a file.  `main' loads it before it connects and
  ;; writes it back when the run ends, and the two flags `--export-history' and
  ;; `--import-history' are the same reader and writer without a socket.
  #:use-module ((anansi bookmark)
                #:select (load-bookmarks make-bookmark-tree
                                         bookmark-tree-datum))
  #:use-module ((anansi checks)
                #:select (checks-file write-checks! checks-summary
                                      checks-failing))
  ;; M6-06: the crawl is the core's job child, and the outline file is the
  ;; core's writer; `main' only chooses the paths and reports what happened.
  #:use-module ((anansi crawl)
                #:select (crawl-site crawl-counter crawl-summary
                                     crawl-default-max-urls
                                     crawl-result-outline
                                     crawl-result-sitemap-path))
  #:use-module ((anansi outline-file)
                #:select (write-outline-file! default-outline-file))
  ;; M6-07: a site's sitemap is read by the crawl child, before any page is
  ;; fetched; the outline it writes is the same file a crawl writes.
  #:use-module ((anansi sitemap)
                #:select (sitemap-outline sitemap-result-outline
                                          sitemap-result-count))
  ;; M3-08 / issue #60: the filter-list refresh job child.  The child downloads
  ;; the rows it is handed atomically and the pure compiler reads the file later.
  #:use-module ((anansi list-refresh)
                #:select (refresh-lists refresh-summary))
  #:use-module ((anansi internal lenkesamler)
                #:select (check-links link-addresses))
  #:use-module ((anansi history) #:select (make-history))
  #:use-module ((anansi download) #:select (make-download-registry))
  #:use-module ((anansi download-file)
                #:select (load-downloads-file write-downloads-file!
                                              default-downloads-file))
  #:use-module ((anansi privacy) #:select (default-privacy-file))
  #:use-module ((anansi password)
                #:select (make-pass-backend make-keepassxc-backend
                                            make-onepassword-backend))
  #:use-module ((anansi session-file)
                #:select (load-session-file write-session-file!
                                            default-session-file))
  #:use-module ((anansi session)
                #:select (session-restore! session-resume!))
  #:use-module ((anansi history-file)
                #:select (load-history-file read-history-file
                                            write-history-file!
                                            history-file-text
                                            default-history-file))
  #:use-module ((config key-specs) #:select (key-spec-ref key-spec-default))
  #:use-module ((anansi tree) #:select (tree-node-count))
  #:use-module ((anansi session)
                #:select (make-session call-interactively session-dispatch session-buffer
                                       context-menu-for-view
                                       session-permission-request!
                                       session-history
                                       session-downloads
                                       session-buffer-for-view
                                       session-view-tab-unloaded?
                                       resize-frame!
                                       apply-buffer-zoom!
                                       apply-auto-rules!
                                       note-view-load! note-title! note-url!
                                       note-new-tab-request! note-find-report!
                                       tab-click!
                                       show-start-page
                                       show-error-page show-crash-page
                                       session-echo session-publish-echo!
                                       clear-session-echo!
                                       session-say!
                                       ;; ADR-051: the mode line is the core's, so
                                       ;; the loop publishes it after every event
                                       ;; and the handshake sends the first one.
                                       session-publish-mode-line!
                                       session-mode-line-message
                                       ;; M3-05: the file the session reads its
                                       ;; settings from, and the tick that decides
                                       ;; a save has settled.  The loop watches and
                                       ;; the session decides, as the idle policy
                                       ;; does; both names are selected here so a
                                       ;; missing one is a load error and not a
                                       ;; `unbound-variable' the loop's catch hides.
                                       session-config-file session-config-tick!
                                       ;; M3-06: the stylesheet the window draws
                                       ;; with.  `send-faces!' is the second write
                                       ;; after the handshake, so the name is
                                       ;; selected here for the same reason.
                                       session-faces-message
                                       session-layout-message
                                       session-prompt-input!
                                       ;; The loop polls the prompt's asynchronous
                                       ;; deliveries on its own clock (M2-01), so the
                                       ;; tick and the open-prompt test that picks the
                                       ;; interval are as necessary here as the input
                                       ;; path is.  Both were missing from this list
                                       ;; until M2-04: reaching one raised
                                       ;; `unbound-variable`, and the loop's own catch
                                       ;; swallowed it, so in a running browser a slow
                                       ;; source's rows never arrived and a session
                                       ;; with the idle policy off could not shorten
                                       ;; its tick.  `(veritas unit core)' now resolves
                                       ;; each name the loop calls, so a `#:select'
                                       ;; list cannot drift again without a red gate.
                                       session-prompt-tick!
                                       session-prompt-buffer
                                       session-idle-seconds session-idle-tick!
                                       ;; M3-01: the keymap the host routes with is
                                       ;; the session's composed map, not the bare
                                       ;; scheme, so the program asks the session
                                       ;; for the snapshot instead of compiling
                                       ;; one here.
                                       session-keymap-snapshot
                                       ;; M3-06: the policy bundle the host
                                       ;; executes, printed by `--dump-policy'.
                                       ;; The bundle is compiled by the same
                                       ;; session the window would run, so the
                                       ;; printed value and the one on the wire
                                       ;; cannot disagree.
                                       session-policy
                                       ;; M6-01: the bundle's intercept rules
                                       ;; must reach the engine before a page does.
                                       session-publish-policy!
                                       ;; M3-09: what a job's events do to the
                                       ;; session, and the *Jobs* buffer's rows.
                                       note-job-progress! note-job-finished!
                                       ;; M4-09: the same for a download, whose row
                                       ;; outlives the page that started it.
                                       note-download-progress! note-download-finished!
                                       session-dispatch-hooks!))
  #:use-module ((anansi tab) #:select (tab-id tab-parent))
  #:use-module ((anansi keys) #:select (key-schemes))
  ;; M3-08: the modes this tree ships.  The *program* installs them, not the
  ;; session, so a test's session starts with an empty mode registry and a
  ;; browser's starts with the five files plus whatever else its program installs.
  #:use-module ((anansi modes) #:select (install-shipped-modes!))
  ;; M3-07: the REPL.  The commands are always installed; the socket is opened
  ;; only when the configuration's `repl' row asks for it.
  #:use-module ((anansi repl)
                #:select (install-repl! make-repl repl-open repl-close
                                        repl-serve! repl-drain!
                                        repl-tick-milliseconds repl-serving?
                                        repl-socket-name))
  ;; M13-01: the editor client endpoint.  The socket is opened only when the
  ;; configuration's `client' row (or ANANSI_CLIENT) asks for it, and the projection
  ;; is the same chrome state the window is fed.
  #:use-module ((anansi client)
                #:select (make-client client-open client-close client-serve!
                                      client-drain! client-tick-milliseconds
                                      client-serving? client-touch!
                                      client-socket-name))
  ;; M3-06: the bundle's wire form.  `--dump-policy' prints exactly the alist
  ;; the host's decoder reads, which is why the core does not format it itself.
  #:use-module ((anansi policy) #:select (policy->alist))
  #:use-module ((anansi buffer)
                #:select (buffer-id
                          buffer-url
                          buffer-title
                          buffer-load-state
                          buffer-engine
                          buffer-page
                          buffer-page-url
                          buffer-retired-page
                          set-buffer-load-state!))
  ;; `pinned-sibling-rows' is exported for the version action's own spec: the
  ;; sibling pins are a file, and a packaged run that has no file must print the
  ;; version and nothing else (M8-01).
  #:export (main pinned-sibling-rows))

;; The variable that names the socket the host bound.
(define %socket-variable
  "ANANSI_IPC_SOCKET")

;; The variable that carries the handshake token.
(define %token-variable
  "ANANSI_IPC_TOKEN")

;; The variable that names the URL this session opens once it is connected.
;;
;; It is the one thing a browser needs that the IPC variables do not carry, and the
;; launcher passes whatever the user started the browser with.  Unset means a core
;; that connects and waits: a window shows the SXML start page (M1-04), and a
;; headless session with nobody to show it to simply stays on the connection.
(define %open-url-variable
  "ANANSI_OPEN_URL")

;; The variable that sets the tab idle policy when the settings file is silent.
;;
;; It is whole seconds, or `off' to keep every tab live.  Unset keeps the key
;; table's 1800-second default, because a browser that unloaded tabs without
;; being asked would be a policy its user never chose.  The core parses it before
;; connecting, so a typo is one sentence and no host is bothered.  This variable
;; remains the override for a run whose file is silent, which is what the demo
;; and the tests use.
(define %idle-variable
  "ANANSI_TAB_UNLOAD_IDLE")

;; The table's default, asked rather than restated: this program and the
;; inventory must not drift about what "unset" means.
(define %default-idle-seconds
  (key-spec-default (key-spec-ref 'tab-unload-idle)))

;; The variable that turns the REPL socket on for a run whose file is silent
;; (M3-07).  `on` opens it, `off` -- the default -- does not; the configuration's
;; `repl' row wins when it has one.  It is an environment variable and not a
;; command-line flag for the same reason `ANANSI_KEYS' is: it is a property of the
;; run, and the launcher already passes the run's properties as variables.
(define %repl-variable
  "ANANSI_REPL")

;; The variable that turns the editor client endpoint on for a run whose file is
;; silent (M13-01).  `on` opens it, `off` -- the default -- does not; the
;; configuration's `client' row wins when it has one.  It is an environment variable
;; and not a command-line flag for the same reason `ANANSI_REPL' is: it is a
;; property of the run, and the launcher already passes the run's properties as
;; variables.
(define %client-variable
  "ANANSI_CLIENT")

;; The variable the launcher uses to name the client socket it minted a path for,
;; and the variable that carries the client handshake token.  They are the client
;; endpoint's half of `ANANSI_IPC_SOCKET' and `ANANSI_IPC_TOKEN': the launcher sets
;; both for the core, the core binds the socket and publishes the token file, and a
;; same-user client reads that file to complete the handshake.
(define %client-socket-variable
  "ANANSI_CLIENT_SOCKET")

(define %client-token-variable
  "ANANSI_CLIENT_TOKEN")

;; The variable that names the key scheme when the settings file is silent.
;;
;; It is one of `key-schemes` -- `emacs`, `cua` or `vi` -- and unset means
;; `emacs`, which is the grammar the manual's tables are written in.  A scheme is
;; a *keymap*, not a mode: it is compiled once and pushed to the host as one
;; snapshot, and nothing about routing a key comes back to the core (invariant
;; 2).  The core parses the name before connecting, so a typo is one sentence and
;; no host is bothered.  A settings file overrides this variable; it stays for a
;; run without one.
(define %keys-variable
  "ANANSI_KEYS")

;; The variable the launcher uses to name the configuration file it resolved.
;;
;; It is a path, and its absence means "no file": the session starts on the
;; table's defaults.  The launcher, not the core, is what knows the platform's
;; config directory (README.md, the configuration); a core that guessed would be a
;; second answer to where a user's file lives.
(define %config-variable
  "ANANSI_CONFIG")

;; The variable the launcher uses to name the configuration directory, which
;; holds the drop-in `modes/` directory user mode files are loaded from (ADR-106).
;;
;; It is a directory, not a file.  A run with a configuration file uses the file's
;; own directory; a run without one can still have a config directory, and this is
;; how the launcher passes it.  Absent in both places means no user mode directory.
(define %config-directory-variable
  "ANANSI_CONFIG_DIR")

;; The variable that turns a run into a diagnostic action instead of a session.
;;
;; `check` prints the findings and returns non-zero when there are any; `print`
;; prints the effective settings; `dump` prints the starter file.  None of the
;; three connects a socket, which is what makes them usable before a display
;; exists.
(define %config-action-variable
  "ANANSI_CONFIG_ACTION")

;; The scheme a session starts on when nothing names one.
(define %default-key-scheme
  (key-spec-default (key-spec-ref 'key-scheme)))

;; Read the key scheme from the environment: a scheme this build has, or
;; `'invalid` for a name it will not guess at.
;;
;; The name is compared as a symbol against `key-schemes`, so `emacs`, `cua` and
;; `vi` are the only three words that mean anything here, and a refusal can list
;; them.  Case matters: a shell that sets `EMACS` meant something else.
(define (key-scheme-from-environment)
  (let ((given (getenv %keys-variable)))
    (if given
      (let ((name (string->symbol given)))
        (if (memq name (key-schemes)) name 'invalid))
      %default-key-scheme)))

;; The value a file gave NAME, or #f when the file was silent about it.
;;
;; The distinction between "the file said the default" and "the file said
;; nothing" is what lets the environment remain the fallback: a default is not an
;; instruction to ignore the run's own variable.
(define (configured-value config name)
  (assq name (config-explicit config)))

;; The configuration directory for a run: the directory of the configuration file
;; when the launcher named one, else `ANANSI_CONFIG_DIR` when the launcher set it,
;; else #f.  The core never guesses a platform path (README.md, the
;; configuration); the launcher resolves it.
(define (run-config-directory config-file)
  (cond
    [(and (string? config-file) (not (string-null? config-file)))
     (dirname config-file)]
    [else
      (let ((directory (getenv %config-directory-variable)))
        (and directory (not (string-null? directory)) directory))]))

;; The drop-in mode directory inside a run's configuration directory, or #f when
;; the run has no configuration directory.
(define (run-mode-directory config-directory)
  (and config-directory (in-vicinity config-directory "modes")))

;; The effective key scheme: the file's row when it has one, else the variable,
;; else the table's default.
(define (effective-key-scheme config)
  (let ((entry (configured-value config 'key-scheme)))
    (if entry (cdr entry) (key-scheme-from-environment))))

;; The effective REPL setting: #t when this run should listen, #f when not.
;;
;; The file's row wins, then @code{ANANSI_REPL}, then the table's default.  A value
;; the table does not know is refused by name rather than guessed at: @code{on} and
;; @code{off} are the whole vocabulary, and a run that said @code{yes} meant
;; something to the person who wrote it.
(define (effective-repl config)
  (let ((entry (configured-value config 'repl)))
    (cond
      [entry (eq? (cdr entry) 'on)]
      [else
        (let ((given (getenv %repl-variable)))
          (cond
            [(not given) #f]
            [(member given '("on" "1" "yes")) #t]
            [(member given '("off" "0" "no" "")) #f]
            [else 'invalid]))])))

;; The REPL's socket path: @code{repl.sock} beside the IPC socket the launcher
;; named.  The core composes it from the file name and the directory it was given,
;; so it never names a platform directory of its own.
(define (repl-socket-path)
  (let ((socket (getenv %socket-variable)))
    (and socket
      (string-append (dirname socket) "/" (repl-socket-name)))))

;; The effective editor client setting: #t when this run should listen, #f when not.
;;
;; The file's row wins, then @code{ANANSI_CLIENT}, then the table's default.  A value
;; the table does not know is refused by name rather than guessed at, exactly as
;; `effective-repl' refuses one.
(define (effective-client config)
  (let ((entry (configured-value config 'client)))
    (cond
      [entry (eq? (cdr entry) 'on)]
      [else
        (let ((given (getenv %client-variable)))
          (cond
            [(not given) #f]
            [(member given '("on" "1" "yes")) #t]
            [(member given '("off" "0" "no" "")) #f]
            [else 'invalid]))])))

;; The editor client's socket path: the launcher's @code{ANANSI_CLIENT_SOCKET} when
;; it set one, else @code{client.sock} beside the IPC socket, so a core launched by
;; an older launcher still finds a directory for it.  The token travels separately.
(define (client-socket-path)
  (let ((named (getenv %client-socket-variable)))
    (cond
      [(and named (> (string-length named) 0)) named]
      [else
        (let ((socket (getenv %socket-variable)))
          (and socket
            (string-append (dirname socket) "/" (client-socket-name))))])))

;; The client handshake token the launcher minted, or #f when it set none.  A run
;; with the row on and no token is refused by name at start-up rather than opened
;; with an empty secret.
(define (client-token)
  (let ((given (getenv %client-token-variable)))
    (and given (> (string-length given) 0) given)))

;; The effective idle policy: #f for off, a whole number of seconds otherwise.
(define (effective-idle-seconds config)
  (let ((entry (configured-value config 'tab-unload-idle)))
    (if entry
      (let ((value (cdr entry))) (if (eq? value 'off) #f value))
      (idle-seconds-from-environment))))

;; The effective new-tab policy: the file's row when it has one, else the
;; session's documented default.
(define (effective-open-new-tab-policy config)
  (let ((entry (configured-value config 'open-new-tab-policy)))
    (if entry
      (cdr entry)
      (key-spec-default (key-spec-ref 'open-new-tab-policy)))))

;; The effective split-buffer policy: the file's row when it has one, else the
;; session's documented default (`same`).
(define (effective-split-buffer config)
  (let ((entry (configured-value config 'split-buffer)))
    (if entry
      (cdr entry)
      (key-spec-default (key-spec-ref 'split-buffer)))))

;; Read the idle policy from the environment.  `#f` is the disabled policy,
;; `'invalid` is a word this parser will not guess at, and a non-negative integer
;; is the interval in seconds.
(define (idle-seconds-from-environment)
  (let ((given (getenv %idle-variable)))
    (cond
      [(not given) %default-idle-seconds]
      [(member given '("off" "no" "false")) #f]
      [else
        (let ((seconds (string->number given)))
          (if (and (integer? seconds) (>= seconds 0))
            seconds
            'invalid))])))

;; The variable that says the host has a window, and the value that says so.
;;
;; A window means a user is at the browser, and a browser waits for its user: with a
;; window this session does not end when the page settles, because the end now comes
;; from the window being closed (the host closes the socket, which is the clean end
;; below).  The host reads the same variable and the same value -- `1' is the only yes
;; (`anansi-host/src/serve.rs' has the other half) -- so the two processes cannot
;; disagree about whether anybody is there.
(define %window-variable
  "ANANSI_WINDOW")

;; The value of %window-variable that asks for a window.
(define %window-requested
  "1")

;; How long the host has to answer hello, in milliseconds.  A host that cannot
;; agree on a protocol version in five seconds is not going to agree later, and a
;; core that waits forever behind a window that will never appear is worse than
;; one that says so and lets the launcher retry.
(define %handshake-timeout
  5000)

;; How often the event loop wakes to apply the tab idle policy.  A second is
;; frequent enough for a policy measured in minutes and cheap enough that an idle
;; browser's wakeup is noise.  An open prompt uses the shorter interval below,
;; because a slow source has no other way to wake the core; with both off, the
;; wait is unbounded.
(define %idle-tick-milliseconds
  1000)

;; How often an open prompt's asynchronous deliveries are applied when nothing
;; else wakes the loop.  A source writes from another thread, so the prompt has
;; no wakeup of its own; ten polls a second is cheap and keeps a slow source's
;; result visibly prompt rather than waiting for the next key or host event.
(define %prompt-tick-milliseconds
  100)

;; How often the core looks at its configuration file (M3-05).  A save is noticed
;; within half a second, which is less time than it takes to look back at the
;; editor; a shorter interval would only make an idle browser wake more often, and
;; the reload it triggers is measured against its own 100 ms budget, not this one.
;; A session with no configuration file is not watched at all, so this interval
;; costs nothing for a run on the table's defaults.
(define %monitor-tick-milliseconds
  500)

;; The event the core sends once, after the handshake, to give the host the grammar
;; it routes keys with.  The key routing says the core pushes a compiled snapshot; the
;; host never reads Scheme, and a key route does not wait for a request.
(define %keymap-event
  "keymap.changed")

;; The event the host sends when a routed key names a command.  It is the other end
;; of the same contract: the host decides *where* a key goes without asking the core,
;; and the core decides what the command it names does.
(define %command-event
  "command")

;; The event the host sends when a person types into the core's open prompt.
;; It is its own event rather than a command: text is not a command name, and a
;; dropped RET is a command that never ran, so both travel reliably.
(define %prompt-input-event
  "prompt.input")

;; The event the host sends while and after it counts a page search (M2-04).  The
;; count is the engine's answer and it arrives as an event rather than in the
;; request's reply, because an engine counts a page it is still searching; the
;; query is echoed so a report for text the person has typed past can be dropped.
(define %find-changed-event
  "view.find-changed")

;; The event the host sends when a page asks for a permission (M6-01c).  The
;; engine is holding the page's callback until the core answers with
;; `view.permission-decision', so this event is reliable and never coalesced.
(define %permission-request-event
  "view.permission-request")

;; The event the host sends when the window's page area changed size.  The core
;; owns the frame's layout, so the window reports the space it has and the core
;; resizes the frame to fill it (`resize-frame!' sends the new view.show).
(define %window-resized-event
  "window.resized")

;; The events a supervised job reports (M3-09): its progress while it runs, and its
;; one end.  They are the protocol's `job.progress` and `job.finished`, spelled once
;; here so a typo is a failing test rather than a report nobody applies.
(define %job-progress-event
  "job.progress")

(define %job-finished-event
  "job.finished")

;; The events a download reports (M4-09): the host's progress while it writes the file,
;; and the one end.  They are the protocol's `download.progress` and
;; `download.finished`, spelled once here for the reason the job events are.
(define %download-progress-event
  "download.progress")

(define %download-finished-event
  "download.finished")

;; The event name that ends the process cleanly.
;;
;; It is a courtesy to a later host: v0's event table (README.md, the IPC)
;; carries the view events, and a host asks the core to stop by closing the
;; socket, which is also a clean end below.  An event named `quit' is honoured
;; because the alternative -- ignoring something that plainly means "stop" -- is
;; the silent no-op this project refuses (the engine capability matrix).
(define %quit-event
  "quit")

;; Write one sentence to stderr and return the exit code that goes with it.
;;
;; One sentence, because the launcher prints it and a user reads it: the first
;; line is the whole report, and every further line would be a stack trace in
;; disguise.  The reason, when the transport has one, travels in parentheses
;; inside that same sentence.
(define (stop-with message)
  (format (current-error-port) "anansi-core stopped: ~a.~%" message)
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
;; The three procedures handed over are the whole of the session's host access --
;; `(anansi session)' deliberately does not import the transport, because the
;; transport imports the API for the version string and Guile will not compile a
;; cycle -- and they are the real ones, not a stub: `ipc-request' mints the id,
;; waits with its own bounded deadline and re-raises the host's own error kinds,
;; `ipc-send' writes one event with no answer to wait for (which is what
;; `view.show', `view.focus', `view.hide' and `tab.strip' are), and `ipc-close'
;; is safe to call twice, which
;; `quit-session' relies on.
;;
;; The engine is the one the host named in `hello-ack' when it named one, so the
;; first buffer starts on the adapter that is really attached.  A host that said
;; nothing leaves the default in place, which is what an older host and a core
;; without an engine both expect.  `make-session' checks the name against the
;; protocol's vocabulary, so a host cannot make the core record an engine the
;; schema does not define.
;; Run one program for a password backend.  `open-pipe*' takes an argument
;; vector and no shell, so a host name or a user name cannot become a command;
;; a secret goes on standard input.  `write' writes standard input and returns
;; no output (the historical pass/KeePassXC path); `write-read' writes standard
;; input, closes it and returns the command's standard output, which `op item
;; create' needs for the new item's ID.  `open-pipe*' with OPEN_BOTH cannot
;; half-close standard input, so `write-read' uses Guile's underlying separate
;; read and write ports from `open-process'.  A missing executable is status
;; 127, which the backend reports as a refused store rather than a crash.  The
;; runner is the only place the core names the external program.
(define (program-runner-write-read executable arguments stdin)
  (call-with-values
   (lambda ()
     (apply (@@ (ice-9 popen) open-process)
            OPEN_BOTH executable arguments))
   (lambda (input output pid)
     (when stdin
       (display stdin output)
       (force-output output))
     (close-port output)
     (let* ((output-text (get-string-all input))
            (status (cdr (waitpid pid))))
       (close-port input)
       (cons (or (status:exit-val status) 1) output-text)))))

(define* (program-runner mode arguments stdin executable)
  (catch 'system-error
         (lambda ()
           (if (eq? mode 'write-read)
             (program-runner-write-read executable arguments stdin)
             (let ((port (apply open-pipe*
                                (if (eq? mode 'write) OPEN_WRITE OPEN_READ)
                                executable
                                arguments)))
               (if (eq? mode 'write)
                 (begin
                   (when stdin
                     (display stdin port)
                     (force-output port))
                   (let ((status (status:exit-val (close-pipe port))))
                     (cons (or status 1) "")))
                 (let ((output (get-string-all port))
                       (status (status:exit-val (close-pipe port))))
                   (cons (or status 1) output))))))
         (lambda (key . arguments)
           (cons 127 ""))))

(define* (pass-runner mode arguments stdin #:optional (executable "pass"))
  (program-runner mode arguments stdin executable))

;; The KeePassXC adapter is stateless like `pass': every command opens the
;; database, reads its password from standard input and exits.  The runner is
;; the only place the core names `keepassxc-cli'.
(define* (keepassxc-runner mode arguments stdin
                           #:optional (executable "keepassxc-cli"))
  (program-runner mode arguments stdin executable))

;; The 1Password adapter uses `op' with its own sign-in (the desktop app, a
;; service-account token or `op signin').  The runner is the only place the core
;; names `op'.
(define* (op-runner mode arguments stdin #:optional (executable "op"))
  (program-runner mode arguments stdin executable))

;; The configured password backend.  A KeePassXC database path selects the
;; KeePassXC adapter; otherwise a non-empty 1Password vault selects the
;; 1Password adapter; without either the shipped `pass` adapter is used.  The
;; password command is run with no shell and no arguments, and its first stdout
;; line is the database password.  A command that fails or prints nothing
;; answers #f, which the adapter reports as a refusal instead of starting a
;; command with an empty password.
(define (password-command-password command)
  (and (string? command) (not (string-null? command))
    (lambda ()
      (catch 'system-error
             (lambda ()
               (let* ((port (open-pipe* OPEN_READ command))
                      (line (get-line port))
                      (status (status:exit-val (close-pipe port))))
                 (and (zero? (or status 1)) line)))
             (lambda (key . arguments) #f)))))

(define (configured-password-backend config)
  (let ((database (config-value config 'keepassxc-database))
        (vault (config-value config 'onepassword-vault)))
    (cond
      [(and (string? database) (not (string-null? database)))
       (let ((key-file (config-value config 'keepassxc-key-file)))
         (make-keepassxc-backend
          keepassxc-runner database
          #:password (password-command-password
                      (config-value config 'keepassxc-password-command))
          #:key-file (and (string? key-file) (not (string-null? key-file))
                       key-file)))]
      [(and (string? vault) (not (string-null? vault)))
       (make-onepassword-backend op-runner #:vault vault)]
      [else (make-pass-backend pass-runner)])))

(define* (connection-session connection window?
                             #:key (config #f) (config-file #f) (mode-directory #f)
                             (history (make-history))
                             (bookmarks (make-bookmark-tree))
                             (downloads (make-download-registry))
                             (download-file #f)
                             (privacy-file #f)
                             (password-backend #f)
                             (session-datum #f)
                             (theme (key-spec-default (key-spec-ref 'theme)))
                             (idle-seconds %default-idle-seconds)
                             (key-scheme
                              (key-spec-default (key-spec-ref 'key-scheme)))
                             (open-new-tab-policy
                              (key-spec-default
                               (key-spec-ref 'open-new-tab-policy)))
                             (split-buffer
                              (key-spec-default
                               (key-spec-ref 'split-buffer))))
  (let ((session
         (make-session
          #:request (lambda (method params) (ipc-request connection method params))
          ;; The strip and the prompt are chrome, and a session with no window has
          ;; nothing to draw them in.  A headless run has no host consumer for
          ;; `tab.strip', `prompt' or `prompt.close' (the launcher never asks for one),
          ;; so those events stop here while every view event -- which a headless host
          ;; still applies -- travels.
          #:send (lambda (message)
                   (let ((event (assoc-ref message "event")))
                     (when (or window?
                             (not (member event '("tab.strip" "prompt" "prompt.close"))))
                       (ipc-send connection message))))
          #:close (lambda () (ipc-close connection))
          #:engine (or (ipc-host-engine connection) "chromium")
          ;; The configuration and the file `main' read it from travel with the session
          ;; so `reload-config' and the monitor have one thing to read again and no path
          ;; of their own (M3-05).
          #:config config
          #:config-file config-file
          ;; ADR-106: the drop-in directory user mode files load from.
          #:mode-directory mode-directory
          ;; M4-02: the visit tree this run loaded from its history file, so the
          ;; session navigates the tree the person already had rather than a new
          ;; one; `main' writes the same tree back when the run ends.
          #:history history
          ;; M4-05: the bookmark tree this run loaded from its file.  The tree is
          ;; the truth and its file is the tree's own serialisation; a mutation
          ;; saves it, so a run that only reads never rewrites the file.
          #:bookmarks bookmarks
          ;; M4-09's persistence: the download rows loaded from the session's
          ;; downloads file, and the file new rows are written to.
          #:downloads downloads
          #:download-file download-file
          ;; M5: the privacy file this run reads and writes.  `main` names the
          ;; XDG state file; a caller that names none keeps decisions in memory.
          #:privacy-file privacy-file
          ;; M5-03: the password backend this run asks.  `main` supplies the
          ;; shipped `pass` adapter; a caller that names none has no password
          ;; commands that can run, and they say so.
          #:password-backend password-backend
          ;; M3-08: the modes the program ships are defined before the session is used,
          ;; so the configuration's `modes' row can enable one by name and the first
          ;; keymap the host is sent already carries the mode's keys.
          #:install-modes install-shipped-modes!
          ;; The theme the chrome draws with (M3-06).  It travels from the config row
          ;; through `main' to the session, which publishes it with the stylesheet.
          #:theme theme
          #:idle-seconds idle-seconds
          #:key-scheme key-scheme
          #:split-buffer split-buffer
          #:open-new-tab-policy open-new-tab-policy)))
    ;; M3-07: the REPL's commands are in every session -- the buffer and `C-x C-e` --
    ;; whether or not the socket is open.  The socket is the run's decision.
    (install-repl! session)
    ;; M4-08: the tabs and layouts the file held.  A restore happens after the
    ;; session exists -- it replaces the workspace, not the registry, the
    ;; history or the hooks -- and before the first keymap is sent, so the strip
    ;; the host draws is the restored forest.
    (when session-datum
      (session-restore! session session-datum))
    session))

;; ====== The transcript, and what an event does to a buffer ======

;; Print one line of the demo's transcript, and make sure it has left.
;;
;; The transcript exists because `maak demo` is how a person sees the walking
;; skeleton walk: every line is one message that crossed the socket, named the way
;; the protocol names it.  It goes to stdout, which the launcher lets children
;; inherit, so the host's own lines and these read as one record of one session.
(define (trace format-string . arguments)
  (apply format #t (string-append "anansi: " format-string "~%") arguments)
  (force-output))

;; The chrome rows a command left for the echo area, if any: sent to the window
;; as `chrome.rows', written to the transcript, and then forgotten.
;;
;; The session owns the echo -- `visit-tree' is the first command that writes
;; there (M1-08) -- and this is the one place the rows leave it.  A windowed
;; session has the host's chrome, which draws the rows below the page (M3-06); a
;; windowless run writes one `chrome' line per row instead.  The rows are cleared
;; after the publication so an unrelated event cannot repeat them, which is what
;; makes the echo a message and not a log.
(define (print-echo session)
  (for-each (lambda (row) (trace "chrome ~a" row))
            (session-echo session))
  (session-publish-echo! session)
  (clear-session-echo! session))

;; The mode line, as one line of text.
;;
;; M0-08 draws the real one in the chrome, from the same three facts -- the URL, the
;; title and the load state -- and this is the same sentence without a font.  It is
;; printed when the load settles rather than on every event, which is the repaint
;; rule M0-08's test asserts: a mode line is drawn on a change of what it *shows*,
;; not on every message.
(define (print-mode-line session)
  (let ((buffer (session-buffer session)))
    (when buffer
      (trace "mode-line ~a  [~a]  ~a  ~a  ~a"
             (buffer-id buffer)
             (buffer-title buffer)
             (buffer-url buffer)
             (buffer-load-state buffer)
             (buffer-engine buffer)))))

;; Run the command a `command' event names.  It returns `#f' because a command is
;; not a load report: it never makes a windowless session look settled.
;;
;; The host only sends a name its compiled snapshot bound, and the snapshot is
;; compiled from this core's registry, so a name here is normally in the registry.
;; It can still be stale after a redefinition; that is a `command-error', reported
;; as a trace line and a `#f' rather than a dead core, because a refused command is
;; a command the user can run again and a core that exited is a browser that did not.
;;
;; The host's own refusal is the second kind of answer a command can get, and it
;; is caught for the one command that rolls back before raising it:
;; `switch-engine' (M1-05).  Its refusal leaves the buffer and every pane exactly
;; as they were, so the core can report the named reason and keep serving.  Every
;; other command's transport failure -- a closed socket, a timeout, a malformed
;; line, a capability it did not prepare for -- propagates: a global catch would
;; leave a half-applied command alive, and a core that went on after a host went
;; away would be pretending it was there.
(define (apply-command! session event)
  (let ((command (assoc-ref event "command")))
    (if (string? command)
      (begin
        (trace "command ~a" command)
        (catch 'command-error
               (lambda ()
                 ;; A key runs a command the way `M-x' does: the command's own
                 ;; interactive spec decides what it needs.  reload, stop and quit
                 ;; need nothing; a command that needs a prompt refuses when this
                 ;; core has none, and that refusal is caught below rather than
                 ;; killing the core.  A host refusal that the command rolled back
                 ;; reaches this point as the command's own `command-error'; a
                 ;; transport failure after a switch committed is an `ipc-error'
                 ;; and ends the session, as any dead host does.
                 (call-interactively session (string->symbol command))
                 (print-echo session)
                 #f)
               (lambda (key procedure message arguments data)
                 (trace "command ~a was refused: ~a"
                        command
                        (apply format #f message arguments))
                 #f)))
      #f)))

;; Apply one event to the session, and answer whether the load it is about settled.
;;
;; The `view.*' events are the protocol's view reports (README.md, the IPC) and
;; each writes exactly what it is about: a URL change is the URL, a title change is
;; the title, a load change is the load state -- and, because the event repeats it,
;; the URL the load is for -- and a crash is the crash page.  Writing one thing keeps
;; a coalesced event harmless: the host may drop an older title but never invents one.
;;
;; An event about a known view but no buffer, or an event this version does not know,
;; is ignored rather than refused: the host may send something a newer milestone added,
;; and a core that died on an unknown event would be a browser an upgrade could brick.
(define (apply-event-body! session event)
  (let ((name (assoc-ref event "event"))
        (view (assoc-ref event "view"))
        (buffer (and (assoc-ref event "view")
                  (session-buffer-for-view session (assoc-ref event "view")))))
    (cond
      ;; A command is not about a buffer: `quit' must work before one is open, and
      ;; `reload' names the buffer the session already shows.
      [(equal? name %command-event) (apply-command! session event)]
      [(equal? name %prompt-input-event)
       (session-prompt-input! session
                              (assoc-ref event "kind")
                              (assoc-ref event "value"))
       ;; A refused row reports in the echo area, the same place a refused
       ;; command does; print it once and clear it, as the command path does.
       (print-echo session)
       #f]
      ;; A job's progress and end (M3-09).  Neither is about a view, so both are
      ;; answered before the `(not buffer)' arm: a job is the session's work, not
      ;; a page's, and a session with no buffer still watches one.  Progress is
      ;; coalescible and says nothing worth a line; the end is reliable and leaves
      ;; a sentence in the echo area, because a person may not be looking at the
      ;; *Jobs* buffer when a crawl finishes.
      [(equal? name %job-progress-event)
       (note-job-progress! session event)
       #f]
      [(equal? name %job-finished-event)
       (note-job-finished! session event)
       (print-echo session)
       (trace "job.finished ~a ~a"
              (assoc-ref event "job")
              (assoc-ref event "status"))
       #f]
      ;; A download's progress and end (M4-09).  Neither is about a view: a download
      ;; outlives the page that started it, so both are answered before the `(not
      ;; buffer)' arm.  Progress is coalescible and says nothing worth a line; the end
      ;; is reliable and leaves a sentence in the echo area, because a person may not be
      ;; looking at the *Downloads* buffer when a file lands.
      [(equal? name %download-progress-event)
       (note-download-progress! session event)
       #f]
      [(equal? name %download-finished-event)
       (note-download-finished! session event)
       (print-echo session)
       (trace "download.finished ~a ~a"
              (assoc-ref event "download")
              (assoc-ref event "status"))
       #f]
      ;; The person clicked a tab in the strip (M1-09's mouse path).  The window's
      ;; tab labels hit-test the click and the host names the core's tab id and the
      ;; action; the core owns tab order and which tab is active, so the click takes
      ;; the same switch and close paths the keyboard commands use.  A refused close
      ;; (a tab with children, or the last tab) is reported as a sentence in the
      ;; transcript, not the end of the session; an id the workspace no longer holds
      ;; changes nothing.
      [(equal? name "tab.click")
       (catch 'command-error
              (lambda ()
                (tab-click! session
                            (assoc-ref event "tab")
                            (assoc-ref event "action")
                            #:target (assoc-ref event "target")
                            #:placement (assoc-ref event "placement")))
              (lambda (key procedure message arguments data)
                (trace "tab.click was refused: ~a"
                       (apply format #f message arguments))))
       #f]
      ;; The window's page area changed size: the core owns the frame's layout, so it
      ;; resizes the frame to the space it was given and tells the host each view's new
      ;; rectangle (`resize-frame!' sends view.show).  Neither field is about a view, so
      ;; this arm precedes the `(not buffer)' one.
      [(equal? name %window-resized-event)
       (let ((width (assoc-ref event "width"))
             (height (assoc-ref event "height")))
         (if (and (integer? width) (positive? width)
               (integer? height) (positive? height))
           (catch 'command-error
                  (lambda ()
                    (resize-frame! session width height)
                    (trace "window.resized ~a ~a" width height))
                  (lambda (key procedure message arguments data)
                    (trace "window.resized ~a ~a was refused: ~a"
                           width height
                           (apply format #f message arguments))))
           (trace "window.resized ignored a size that is not positive: ~s ~s"
                  width height)))
       #f]
      ;; A suspended view has no engine and cannot report anything fresh.  Its
      ;; host destroyed the surface, so every event naming it was queued before
      ;; that; applying one would rewrite the page a later resume brings back.
      [(and view (session-view-tab-unloaded? session view))
       (trace "~a ~a (unloaded tab, report ignored)" name view)
       #f]
      ;; The engine's count for a page search (M2-04).  The session owns the whole
      ;; decision -- which buffer the view shows, whether the report is for the
      ;; query that buffer is searching, and whether it is final -- so this arm only
      ;; hands the four fields over and says what crossed the socket.  It answers
      ;; `#f`: a count is never a load report, so a windowless demo does not quit
      ;; because a page was searched.
      [(equal? name %find-changed-event)
       (note-find-report! session
                          view
                          (assoc-ref event "query")
                          (assoc-ref event "matches")
                          (assoc-ref event "active")
                          (assoc-ref event "final"))
       (trace "view.find-changed ~a ~s ~a of ~a~a"
              view
              (assoc-ref event "query")
              (assoc-ref event "active")
              (assoc-ref event "matches")
              (if (assoc-ref event "final") " (final)" ""))
       #f]
      [(not buffer) #f]
      ;; A page's permission request (M6-01c).  The engine holds the request's
      ;; callback until the core answers; the session consults the privacy store
      ;; and either sends the stored verdict or opens the duration prompt for the
      ;; requesting view.  A refusal from a malformed request is traced rather
      ;; than ending the core.
      [(equal? name %permission-request-event)
       (catch 'command-error
              (lambda ()
                (let ((result (session-permission-request!
                               session
                               view
                               (assoc-ref event "origin")
                               (assoc-ref event "kind"))))
                  (trace "view.permission-request ~a ~a ~a (~a)"
                         view
                         (assoc-ref event "origin")
                         (assoc-ref event "kind")
                         (if (symbol? result) result "prompt"))))
              (lambda (key procedure message arguments data)
                (trace "view.permission-request ~a was refused: ~a"
                       view
                       (apply format #f message arguments))))
       #f]
      [(equal? name "view.url-changed")
       (let ((url (assoc-ref event "url")))
         ;; The protocol's URL is non-empty.  CEF used to report a blank one
         ;; before it knew where it was going; dropping it here keeps an older
         ;; engine from erasing a readable start page the core already has.
         (cond
           [(or (not (string? url)) (string=? url ""))
            (trace "view.url-changed ~a (empty URL ignored)" view)]
           ;; A recovery navigation leaves its internal document behind.  A URL
           ;; report from that document is not the page the buffer is waiting for;
           ;; accepting it would put the crash page's data URL in the mode line.
           [(equal? url (buffer-retired-page buffer))
            (trace "view.url-changed ~a ~a (retired internal document, ignored)"
                   view
                   url)]
           ;; An internal page is the buffer's whole state.  The engine reports
           ;; the document's data URL, and CEF reports `about:blank' before it;
           ;; a late report from the page that failed, from the page the start
           ;; page replaced, or from the renderer that crashed is equally not
           ;; about what the buffer shows.  Only the
           ;; internal page's own URL is its address; everything else is a
           ;; document nobody is looking at, and it must not overwrite the
           ;; readable `anansi:start' or the URL that failed.
           [(buffer-page buffer)
            (if (equal? url (buffer-page-url buffer))
              (begin
                ;; The internal document has committed, so this is the moment a
                ;; zoom aimed at it can land.  A buffer keeps its factor across
                ;; a failed load too.
                (apply-buffer-zoom! session buffer view)
                (trace "view.url-changed ~a ~a (internal page)" view url))
              (trace "view.url-changed ~a ~a (not this internal page, ignored)"
                     view
                     url))]
           ;; Every navigation starts at `about:blank` before the requested
           ;; document.  It is not a place the buffer went, and writing it would
           ;; flash in the mode line and give M1-08's visit tree a node nobody
           ;; visited.  A buffer explicitly opened at about:blank still accepts it.
           [(and (equal? url "about:blank")
              (not (equal? (buffer-url buffer) "about:blank")))
            (trace "view.url-changed ~a about:blank (blank, ignored)" view)]
           [else
             ;; The URL report is also when the engine has committed the new
             ;; document, and therefore the first moment a zoom aimed at the
             ;; document's site can land.  `navigate-buffer!' already sent the
             ;; factor with the request; sending it again here is what makes it
             ;; survive a navigation to another site.
             (note-url! session buffer url)
             (apply-buffer-zoom! session buffer view)
             (trace "view.url-changed ~a ~a" view url)])
         #f)]
      [(equal? name "view.title-changed")
       (let ((title (assoc-ref event "title")))
         (if (memq (buffer-page buffer) '(error crash))
           ;; The internal page's title is the one the core put there; a late title
           ;; from the failed or dead page belongs to a document nobody is seeing.
           (trace "view.title-changed ~a ~s (internal page, ignored)" view title)
           (begin
             (note-title! session buffer (or title ""))
             (trace "view.title-changed ~a ~s" view title)))
         #f)]
      [(equal? name "view.load-changed")
       (let* ((state (assoc-ref event "state"))
              (url (assoc-ref event "url"))
              (error (assoc-ref event "error"))
              (page (buffer-page buffer))
              (internal? (and page (equal? url (buffer-page-url buffer)))))
         (cond
           ;; A report from the internal document a recovery left behind is not
           ;; the load the buffer is waiting for.  In particular, CEF reports the
           ;; abort of the crash page's own load after `R'; treating that as the
           ;; retried page's failure would replace a successful restart with the
           ;; error page.
           [(equal? url (buffer-retired-page buffer))
            (trace
             "view.load-changed ~a ~a ~a (retired internal document, ignored)"
             view
             state
             url)
            #f]
           ;; A `stop' is a command, and the engine ends the cancelled load with
           ;; `failed'.  That is not a page error: what the engine painted is
           ;; still the page the user was reading, so the error page would be a
           ;; lie about a load they chose to cancel.  The session's mark is
           ;; one-shot, so a genuine failure after a stop is still an error.
           [(note-view-load! session view state)
            (set-buffer-load-state! buffer 'failed)
            (trace "view.load-changed ~a ~a ~a (stopped by the user, no error page)"
                   view
                   state
                   url)
            #t]
           [(or (not (string? url)) (string=? url ""))
            (trace "view.load-changed ~a ~a (empty URL ignored)" view state)
            #f]
           ;; While an internal page is what the buffer shows, only its own
           ;; document may settle it.  CEF reports `about:blank' at the start of
           ;; a navigation and a failed page can finish draining after the error
           ;; page replaced it; neither is this buffer's load.
           [(and page (not internal?))
            (trace "view.load-changed ~a ~a ~a (not this internal page, ignored)"
                   view
                   state
                   url)
            #f]
           [internal?
             ;; The engine is reporting the internal page's own load.  The start
             ;; page settles like any page; the error page does not, because the
             ;; buffer's honest state is the failure that produced it and its URL
             ;; is the place that failed, not the document that explains it.
             (begin
               (unless (memq page '(error crash))
                 (set-buffer-load-state! buffer (string->symbol state)))
               (apply-buffer-zoom! session buffer view)
               (trace "view.load-changed ~a ~a ~a (internal page)"
                      (assoc-ref event "view")
                      state
                      url)
               (and (eq? page 'start)
                 (or (equal? state "finished") (equal? state "failed"))))]
           ;; The blank a navigation passes through before its document commits
           ;; is not this buffer's load; the real report follows it.
           [(and (equal? url "about:blank")
              (not (equal? (buffer-url buffer) "about:blank")))
            (trace "view.load-changed ~a ~a about:blank (blank, ignored)" view state)
            #f]
           [else
             (begin
               (note-url! session buffer url)
               (set-buffer-load-state! buffer (string->symbol state))
               ;; A load that starts for an ordinary page is a second chance to
               ;; put the factor on the new site, for engines that commit later
               ;; than their URL report.
               (when (equal? state "started")
                 (apply-buffer-zoom! session buffer view))
               (trace "view.load-changed ~a ~a ~a~a"
                      view
                      state
                      url
                      (if error (format #f " (~a)" error) ""))
               ;; A failed load is the one event that changes what the pane shows:
               ;; the error page is SXML the core builds, and the buffer keeps the
               ;; URL that failed so `reload' can retry it.
               (when (equal? state "failed")
                 (show-error-page session view url error))
               ;; ADR-109: a page that finished committing is the moment the
               ;; auto-rules act on it.  The rules are the configuration's and the
               ;; session's, so the buffer gets the modes its address asks for and
               ;; loses the ones a rule turned on for a page it has left.  What a
               ;; mode callback raised is a row in *Messages*: a rule that failed
               ;; is a report, not a broken load.
               (when (equal? state "finished")
                 (for-each (lambda (row) (session-say! session row))
                           (apply-auto-rules! session buffer)))
               (or (equal? state "finished") (equal? state "failed")))]))]
      ;; A renderer's death is not a load state: the page is gone, and the core's
      ;; answer is the crash page built from the URL the buffer keeps.  The view
      ;; handle stays valid, so `R' is a navigation on the same view rather than a
      ;; new one; a second crash while the crash page is up is ignored there.
      [(equal? name "view.crashed")
       (let ((reason (assoc-ref event "reason")))
         (show-crash-page session view reason)
         (trace "view.crashed ~a ~s" view reason)
         #f)]
      ;; A page asked for a tab.  The core owns the tab tree, so the event is
      ;; routed through the session's policy; a refusal (the window policy has
      ;; no second window in v0) is reported and the page keeps running, rather
      ;; than ending the session over a popup.  A live host that refuses the
      ;; view.create or navigation behind the tab is the same kind of page-level
      ;; failure: report it and keep the page that asked.  Only a closed socket
      ;; ends the session, because that is the host going away, not a popup.
      [(equal? name "view.new-tab-request")
       (let ((url (assoc-ref event "url"))
             (disposition (let ((value (assoc-ref event "disposition")))
                            (and (string? value) (string->symbol value)))))
         (catch 'ipc-error
                (lambda ()
                  (catch 'command-error
                         (lambda ()
                           (let ((tab (note-new-tab-request! session view url disposition)))
                             ;; The tab and the parent are the core's own records: the
                             ;; transcript says the request became a child, not only
                             ;; that a view was created.  An invalid request has no
                             ;; tab, and still gets the one-line report.
                             (if tab
                               (trace "view.new-tab-request ~a ~a ~a tab ~a parent ~a"
                                      view url disposition
                                      (tab-id tab) (tab-parent tab))
                               (trace "view.new-tab-request ~a ~a ~a"
                                      view url disposition))))
                         (lambda (key procedure message arguments data)
                           (trace "view.new-tab-request ~a was refused: ~a"
                                  view
                                  (apply format #f message arguments)))))
                (lambda (key error)
                  (if (eq? (ipc-error-kind error) 'closed)
                    (throw key error)
                    (trace "view.new-tab-request ~a failed: ~a"
                           view
                           (ipc-error-message error)))))
         #f)]
      ;; The host consumed a secondary click and reported where it happened.  The
      ;; core owns the menu's rows and their actions, so the event opens the same
      ;; prompt `M-x context-menu` opens; a page action that fails is a sentence in
      ;; the echo area, not the end of the session.
      [(equal? name "view.context-menu")
       (let ((link (assoc-ref event "link"))
             (selection (assoc-ref event "selection"))
             (x (assoc-ref event "x"))
             (y (assoc-ref event "y")))
         (catch 'command-error
                (lambda ()
                  (context-menu-for-view session view
                                         #:link link
                                         #:selection selection
                                         #:point (and (number? x)
                                                   (number? y)
                                                   (cons (inexact->exact (round x))
                                                         (inexact->exact (round y))))))
                (lambda (key procedure message arguments data)
                  (trace "view.context-menu ~a was refused: ~a"
                         view
                         (apply format #f message arguments)))))
       #f]
      [else #f])))

;; Apply one event and then run the hooks named for it.  The core's own work comes
;; first, so a handler sees the state the event produced; the session's dispatch
;; isolates every handler, so a hook can never abort the operation or change what
;; this procedure answers.  The reports -- a failed handler, an over-budget hook --
;; are left in the echo area, which the loop prints after the event and
;; `settle-title!' prints after its late title.
(define (apply-event! session event)
  (let ((settled (apply-event-body! session event)))
    (session-dispatch-hooks! session event)
    ;; The mode line is the core's, so it is published after whatever an event
    ;; did rather than by each writer: a title, an address, a load state, a focus
    ;; change, a tab switch and a mode enabled or disabled are all the effect of an
    ;; event or of a command, and one publication point is what keeps a new writer
    ;; from having to remember to publish (ADR-051).  An event that changed nothing
    ;; visible costs one comparison and no message.
    (session-publish-mode-line! session)
    settled))

;; Give the host the grammar it routes keys with.  The snapshot is the session's
;; composed keymap -- the scheme it chose (`emacs` unless =ANANSI_KEYS= names
;; another) with any mode the focused buffer has enabled laid over it (M3-01) --
;; and the emacs scheme binds both `g' and `F5' to reload, so the window can
;; dispatch the command without a per-key core request.  One snapshot, one
;; grammar: the host replaces its router wholesale, so a prefix half-typed against
;; another scheme has no meaning here.
(define (send-keymap connection session)
  (ipc-send connection
            (cons (cons "event" %keymap-event)
                  (session-keymap-snapshot session))))

;; Send the keymap, treating a host that has already gone as the clean end `serve'
;; would report a line later.  The write is the first thing after the handshake, so a
;; host that hangs up immediately meets it rather than a request.
;; Open the REPL's socket and start the thread that serves it (M3-07).
;;
;; The thread is what keeps the event loop free: it accepts clients, reads their
;; forms and writes their answers, and the loop evaluates them.  A failure to bind
;; is reported and the session runs without a REPL -- a socket somebody else holds
;; must not stop the browser -- and answers #f so `serve' skips the drain.
(define (open-repl! session)
  (let ((path (repl-socket-path)))
    (cond
      [(not path)
       (trace "no IPC socket is set, so the REPL has no directory to listen in")
       #f]
      [else
        (catch #t
               (lambda ()
                 (let ((repl (repl-open (make-repl #:path path))))
                   (call-with-new-thread (lambda () (repl-serve! repl)))
                   (trace "repl listening on ~a" path)
                   repl))
               (lambda (key . arguments)
                 (trace "the REPL could not listen on ~a: ~a"
                        path
                        (if (pair? arguments) (car arguments) key))
                 #f))])))

;; The editor client endpoint's thread: it accepts clients, serves their requests
;; and pushes the coalesced state projections, while the event loop drains their
;; requests on the session it owns.  A missing path or token is reported and the
;; session runs without a client -- a socket somebody else holds, or a launcher that
;; minted no token, must not stop the browser -- and answers #f so `serve' skips
;; the drain.
(define (open-client! session)
  (let ((path (client-socket-path))
        (token (client-token)))
    (cond
      [(not path)
       (trace "no client socket path is set, so the editor client endpoint is off")
       #f]
      [(not token)
       (trace "no client token is set, so the editor client endpoint is off")
       #f]
      [else
        (catch #t
               (lambda ()
                 (let ((client (client-open (make-client #:path path #:token token))))
                   (call-with-new-thread (lambda () (client-serve! client)))
                   (trace "editor client listening on ~a" path)
                   client))
               (lambda (key . arguments)
                 (trace "the editor client endpoint could not listen on ~a: ~a"
                        path
                        (if (pair? arguments) (car arguments) key))
                 #f))])))

(define (send-keymap! connection session)
  (catch 'ipc-error
         (lambda () (send-keymap connection session))
         (lambda (key error)
           (unless (eq? (ipc-error-kind error) 'closed)
             (throw key error)))))

;; Give the host the stylesheet the chrome draws with.  It follows the keymap
;; because both are what the window needs before it can draw anything: the
;; grammar routes a key, and the faces say what the result looks like.  The
;; message carries both themes, so a window that follows the system picks the
;; dark sheet without asking the core again (M3-06).
(define (send-faces connection session)
  (ipc-send connection (session-faces-message session)))

;; Send the faces, treating a host that has already gone as the clean end
;; `send-keymap!' does: the write is the second thing after the handshake, and a
;; host that hangs up immediately meets it rather than a request.
(define (send-faces! connection session)
  (catch 'ipc-error
         (lambda () (send-faces connection session))
         (lambda (key error)
           (unless (eq? (ipc-error-kind error) 'closed)
             (throw key error)))))

;; Give the host the chrome's layout: the interface (browser or emacs) and where
;; the tab strip goes.  It follows the faces because the window needs both before
;; it can draw anything: the sheet styles the classes and the layout places the
;; areas those classes belong to.
(define (send-layout! connection session)
  (catch 'ipc-error
         (lambda () (ipc-send connection (session-layout-message session)))
         (lambda (key error)
           (unless (eq? (ipc-error-kind error) 'closed)
             (throw key error)))))

;; Give the host the mode line the window draws, as spans (ADR-051).  It follows
;; the faces because the window needs both before it is worth looking at: the
;; stylesheet says what the text looks like and the row says what it says.  The
;; keymap routes a key, the faces paint it, and the mode line is what the person
;; reads while nothing happens.
(define (send-mode-line! connection session)
  (catch 'ipc-error
         (lambda () (ipc-send connection (session-mode-line-message session)))
         (lambda (key error)
           (unless (eq? (ipc-error-kind error) 'closed)
             (throw key error)))))

;; Hand the host the bundle its engine executes.  It is a request, so unlike the
;; three snapshots above it waits for an answer; a host that hung up right after
;; the handshake is the clean end `send-keymap!' already treats as one, and a host
;; that answered with a refusal is not swallowed (M6-01).
(define (send-policy! session)
  (catch 'ipc-error
         (lambda () (session-publish-policy! session))
         (lambda (key error)
           (unless (eq? (ipc-error-kind error) 'closed)
             (throw key error)))))

;; ====== Staying on the connection ======

;; Stay on the connection until the host is done with the core, applying every event
;; to the session as it arrives.
;;
;; "Done" has two shapes, and both are a clean end: the host sends the quit event, or
;; the host closes the socket.  Neither is a failure -- a host that exits has ended the
;; session -- so both return zero, and the launcher decides whether to start another.
;;
;; OPEN? says this session was given a URL to open, and WINDOW? says a user is at a
;; window.  Together they change one thing: when the page settles (finished, or failed
;; with a reason) and there is no window, the session *quits* instead of waiting.  It
;; quits through the same `quit` command `M-x` runs -- so the last two messages of
;; `maak demo` are the ones a user's own `C-x C-c` will send -- and that is the demo's
;; shape and not a browser's: a browser waits for its user, and the user arrives with
;; the window (M0-08's chrome, `maak window`).  With a window the settle prints the mode
;; line and the loop waits for the next event; the user closes the window, the host
;; closes the socket, and the `closed' branch below ends this process cleanly.  Saying so
;; here keeps the shortcut out of the code that has no shortcut to make.
(define (settle-title! connection session)
  "Apply the title event an engine may report just after a load finishes.

The mode line has three facts -- state, title and URL -- and CEF can report the
finished state before the title.  A windowed session would apply the title on its
next turn, but the windowless demo quits on the settle, so it reads one more event
before printing.  A timeout is normal: a page without a title has none to report."
  (catch 'ipc-error
         (lambda ()
           (let ((event (ipc-next-event connection #:timeout 100)))
             (when event
               (apply-event! session event)
               ;; The title is applied after the loop's own print for the settle,
               ;; so a hook that reported on it would otherwise write a row nobody
               ;; draws before the demo quits.
               (print-echo session))))
         (lambda (key error)
           (unless (eq? (ipc-error-kind error) 'timeout)
             (throw key error)))))

;; Milliseconds from the system's real-time clock, for the idle policy.  The same
;; clock the transport uses for deadlines, read here because the session
;; deliberately knows no clock: `session-idle-tick!' is handed a moment and decides
;; policy against it.  Guile exposes no portable monotonic clock here, so a
;; backwards adjustment of the wall clock can only delay an idle unload until the
;; clock catches up; the policy treats the values as differences, never as dates.
(define (now-milliseconds)
  (inexact->exact (round (/ (* 1000 (get-internal-real-time))
                            internal-time-units-per-second))))

;; The wait before the next maintenance tick, or `#f` when the session has nothing
;; to maintain.  A prompt asks for the short interval because a slow source has no
;; other wakeup; the idle policy and the configuration monitor ask for theirs only
;; while they are on, and the shortest wins, because one tick runs every policy
;; that is due.
(define (maintenance-milliseconds session repl client)
  (let loop ((wanted (list
                      (and repl (repl-serving? repl) (repl-tick-milliseconds))
                      (and client (client-serving? client)
                        (client-tick-milliseconds))
                      (and (session-prompt-buffer session)
                        %prompt-tick-milliseconds)
                      (and (session-idle-seconds session)
                        %idle-tick-milliseconds)
                      (and (session-config-file session)
                        %monitor-tick-milliseconds)))
             (answer #f))
    (cond
      [(null? wanted) answer]
      [(car wanted) (loop (cdr wanted)
                          (if answer (min answer (car wanted)) (car wanted)))]
      [else (loop (cdr wanted) answer)])))

;; The next event, or `#f` when a maintenance tick elapsed first.  The transport
;; reports a timeout as an `ipc-error`; that is a normal wakeup here, and every
;; other kind is re-raised so the caller's `closed` handling is unchanged.
(define (next-event-or-idle connection session repl client)
  (catch 'ipc-error
         (lambda ()
           (ipc-next-event connection
                           #:timeout (maintenance-milliseconds session repl client)))
         (lambda (key error)
           (if (eq? (ipc-error-kind error) 'timeout)
             #f
             (throw key error)))))

;; Ask the session whether its configuration file changed, and let it reload what
;; it changed to.  The core's whole part is the stamp: the session decides what a
;; different stamp means, which is what makes the debounce testable without a
;; clock or a sleeping test (M3-05, `session-config-tick!').  A reload leaves what
;; it said in the echo area, so this prints the rows and clears them, exactly as a
;; command's own report is printed.
(define (run-config-monitor! session)
  (let ((file (session-config-file session)))
    (when (string? file)
      (when (session-config-tick! session (config-file-stamp file))
        (print-echo session)))
    session))

;; Apply the idle policy and report what it did.  A refusal is reported and the
;; session keeps serving: an idle unload is background maintenance, and a host
;; that refused one surface must not take the browser down.  A closed socket is
;; the one failure that ends the session, exactly as it does for an event.
(define (run-idle-policy! session)
  (catch 'command-error
         (lambda ()
           (catch 'ipc-error
                  (lambda ()
                    (let ((unloaded (session-idle-tick! session (now-milliseconds))))
                      (when (pair? unloaded)
                        (trace "idle unloaded ~a tab(s)" (length unloaded)))))
                  (lambda (key error)
                    (if (eq? (ipc-error-kind error) 'closed)
                      (throw key error)
                      (trace "idle unload failed: ~a" (ipc-error-message error))))))
         (lambda (key procedure message arguments data)
           (trace "idle unload was refused: ~a"
                  (apply format #f message arguments)))))

(define (run-prompt-tick! session)
  ;; A prompt's sources are caller code and a preview can throw; a broken one is
  ;; reported and the session keeps serving, like a refused idle unload.  A
  ;; transport failure is not a prompt failure, though: it still ends the loop.
  (catch #t
         (lambda () (session-prompt-tick! session))
         (lambda (key . arguments)
           (if (memq key '(command-error ipc-error))
             (apply throw key arguments)
             (trace "prompt tick failed: ~a"
                    (if (pair? arguments) (car arguments) key))))))

;; Evaluate whatever the REPL's socket thread has queued, and hand the answers
;; back.  It runs on every idle wake, so a client's form is evaluated by the loop
;; that owns the session and never by the thread that read it (M3-07).  A form can
;; raise and it cannot take the loop down: `repl-evaluate' catches its own errors,
;; and the only thing that reaches here is a broken queue.
(define (run-repl! repl session)
  (when (and repl (repl-serving? repl))
    (catch #t
           (lambda () (repl-drain! repl session))
           (lambda (key . arguments)
             (trace "the REPL could not answer a form: ~a"
                    (if (pair? arguments) (car arguments) key)))))
  session)

;; Answer whatever the editor client threads queued, and push changed state
;; projections to the clients.  It runs on every idle wake like `run-repl!', so a
;; client's command runs on the loop that owns the session and never on the thread
;; that read it (M13-01).  A broken queue is reported and cannot take the loop down.
(define (run-client! client session)
  (when (and client (client-serving? client))
    (catch #t
           (lambda () (client-drain! client session))
           (lambda (key . arguments)
             (trace "the editor client endpoint could not answer a request: ~a"
                    (if (pair? arguments) (car arguments) key)))))
  session)

(define (serve connection session open? window? repl client)
  (catch 'ipc-error
         (lambda ()
           (let loop ()
             (run-prompt-tick! session)
             (run-repl! repl session)
             (run-client! client session)
             (let ((event (next-event-or-idle connection session repl client)))
               (cond
                 [(not event)
                  (run-idle-policy! session)
                  (run-config-monitor! session)
                  (client-touch! client)
                  (loop)]
                 [(equal? %quit-event (assoc-ref event "event")) 0]
                 [else
                   (let ((settled (apply-event! session event)))
                     ;; A client projection can change with any event, so the next
                     ;; wake compares it against what each client was last sent.
                     (client-touch! client)
                     ;; A row an *event* wrote is drawn once and cleared, exactly
                     ;; as a command's rows are: a find's final count is written by
                     ;; `view.find-changed', and the command path is not the only
                     ;; writer of the echo area any more.  The rows a command or a
                     ;; prompt already printed were cleared by their own call, so
                     ;; this prints nothing twice.
                     (print-echo session)
                     (when (and settled open? (not window?)
                             (not (buffer-title (session-buffer session))))
                       (settle-title! connection session))
                     (when settled (print-mode-line session))
                     (if (and open? (not window?) settled)
                       (begin
                         (trace "the page settled, so the demo quits")
                         (session-dispatch session 'quit '())
                         0)
                       (loop)))]))))
         (lambda (key error)
           (if (eq? (ipc-error-kind error) 'closed)
             0
             (throw key error)))))

;; The history file a run reads and writes (M4-02): the one the launcher named,
;; or the default when a session's own file already exists.  A run that has never
;; had a history does not create one by being started -- a first `maak demo' should
;; not leave a file in the user's state directory -- but a run that is given a
;; file, or finds one, keeps it.
(define %history-variable
  "ANANSI_HISTORY_FILE")

;; The bookmarks file a check reads and the file it writes its reading to
;; (M4-07).  The launcher sets both from the job's arguments; a person running
;; `anansi check-bookmarks' by hand may set the first and let the core derive
;; the second beside it.
(define %check-file-variable
  "ANANSI_CHECK_FILE")

(define %check-results-variable
  "ANANSI_CHECK_RESULTS")

;; The session file a run reads at start and writes when it ends (M4-08).  The
;; launcher does not set it: like the history, it is a state file the core owns,
;; named by the person when they want another.
(define %session-variable
  "ANANSI_SESSION_FILE")

;; The file `--import-history' writes to when it is not the file it read.  The
;; launcher sets it to the session's own history path, so importing another
;; browser's tree does not overwrite the file it came from.
(define %history-target-variable
  "ANANSI_HISTORY_TARGET")

(define (named-history-file)
  "The history file this run was told to use, or #f when it was told nothing."
  (let ((named (getenv %history-variable)))
    (and named (not (string-null? named)) named)))

(define (run-history-file)
  "The history file this run owns, or #f when it has none.

The variable wins; otherwise the XDG default is used only when it already exists.
A named file that does not exist yet is the file this run will create, which is
what @code{ANANSI_HISTORY_FILE=/tmp/history.scm anansi ...} means.
"
  (or (named-history-file)
    (let ((default (default-history-file)))
      (and default (file-exists? default) default))))

(define (report-torn-history message)
  "Report MESSAGE, the sentence for a history file that was ignored."
  (format (current-error-port) "anansi: history: ~a~%" message))

(define (run-session-file)
  "The session file this run reads and writes, or #f when it has none.

The variable wins; otherwise the XDG default is used only when it already exists,
so the first run of a browser leaves no session file behind.  A named file that
does not exist yet is the one this run will create.
"
  (or (let ((named (getenv %session-variable)))
        (and named (not (string-null? named)) named))
    (let ((default (default-session-file)))
      (and default (file-exists? default) default))))

(define (report-torn-session message)
  "Report MESSAGE, the sentence for a session file that was ignored."
  (format (current-error-port) "anansi: session: ~a~%" message))

(define (save-session! path session)
  "Write SESSION to PATH, reporting a failure without ending the run.

A browser that closed normally did what the person asked; a session that could
not be saved is a sentence on standard error, not a non-zero status.
"
  (when path
    (catch #t
           (lambda () (write-session-file! path session))
           (lambda (key . arguments)
             (format (current-error-port)
                     "anansi: session: ~a could not be saved~%"
                     path)))))

(define (report-torn-bookmarks message)
  "Report MESSAGE, the sentence for a bookmarks file that was ignored."
  (format (current-error-port) "anansi: bookmarks: ~a~%" message))

;; The downloads file a run reads at start and writes when a download starts or
;; ends.  Like the session file, the variable wins and the XDG default is used
;; even before it exists: the first download creates it.
(define %downloads-variable
  "ANANSI_DOWNLOADS_FILE")

(define (named-downloads-file)
  (let ((named (getenv %downloads-variable)))
    (and named (not (string-null? named)) named)))

(define (run-downloads-file)
  "The downloads file this run owns, or #f when it has none.

The variable wins; otherwise the XDG state default is used, creating it on the
first write.  A machine with neither answers #f, and the session keeps its rows
in memory only."
  (or (named-downloads-file) (default-downloads-file)))

(define (report-torn-downloads message)
  "Report MESSAGE, the sentence for a downloads file that was ignored."
  (format (current-error-port) "anansi: downloads: ~a~%" message))

(define (save-downloads! path downloads)
  "Write DOWNLOADS to PATH, reporting a failure without ending the run.

A session that ends cleanly has done what the person asked; a disk that could not
record the download rows is a sentence on standard error, not a non-zero status.
"
  (when path
    (catch #t
           (lambda () (write-downloads-file! path downloads))
           (lambda (key . arguments)
             (format (current-error-port)
                     "anansi: downloads: ~a could not be saved~%"
                     path)))))

(define (save-history! path history)
  "Write HISTORY to PATH, reporting a failure without ending the run.

A session that ends cleanly has done what the person asked; a disk that filled up
while saving the history is a sentence on standard error, not a non-zero status
for a browser that closed normally.
"
  (when path
    (catch #t
           (lambda () (write-history-file! path history))
           (lambda (key . arguments)
             (format (current-error-port)
                     "anansi: history: ~a could not be saved~%"
                     path)))))

;; The tree's version, resolved when it is asked for.
;;
;; `(anansi api)' is the one owner of the string, but reading it through an
;; imported binding lets Guile inline the constant into this module's compiled
;; file.  A warm cache then keeps the old version after only `api.scm' changes --
;; which is how `anansi --version' answered 0.16.0 for a 0.18.1 tree.  Resolving
;; the module here keeps the answer the source's, cache or no cache.
(define (tree-version)
  ((module-ref (resolve-module '(anansi api) #t) 'anansi-version)))

(define (config-action)
  "The diagnostic action this run was asked for, #f for a session, or 'invalid."
  (let ((action (getenv %config-action-variable)))
    (cond
      [(not action) #f]
      [(member action '("check" "print" "dump" "policy" "version"
                        "export-history" "import-history" "check-bookmarks"
                        "crawl" "fetch-list"))
       action]
      [else 'invalid])))

;; ====== The policy bundle, printed (M3-06) ======

;; A session with no host at all, for the values that are compiled without one.
;;
;; The two capabilities the constructor requires answer by refusing: the bundle is
;; a value, so nothing here creates a view, asks the host for anything or reads a
;; socket.  Building the real session -- and not a second, smaller compiler -- is
;; what makes `--dump-policy' print the bundle the window would actually run.
(define (hostless-session config config-file key-scheme idle-seconds
                          open-new-tab-policy theme)
  (make-session #:request (lambda (method parameters)
                            (error "the policy bundle asks no host" method parameters))
                #:close (lambda () #t)
                #:config config
                #:config-file config-file
                #:key-scheme key-scheme
                #:idle-seconds idle-seconds
                #:open-new-tab-policy open-new-tab-policy
                #:theme theme))

(define (policy-dump-text config config-file key-scheme idle-seconds
                          open-new-tab-policy theme)
  "The effective policy bundle as the JSON the host's decoder reads.

It is one line, like every message this tree writes: the version first, then the
seven sections in README.md compiled policy's order.  `--dump-policy' prints it, the
launcher's decoder validates it before the text reaches a person, and
`protocol/fixtures/policy.json' is the same bytes for the default session."
  (let ((session (hostless-session config config-file key-scheme idle-seconds
                                   open-new-tab-policy theme)))
    (string-append (scm->json-string (policy->alist (session-policy session)))
                   "\n")))

;; ====== The crawl action (M6-06) ======

;; The launcher sets these from `anansi crawl's flags; a person running the
;; action by hand may set only the first and let the other paths derive.  The
;; names are the launcher's, so the flag and the core cannot mean two files.
(define %crawl-url-variable
  "ANANSI_CRAWL_URL")

(define %crawl-outline-variable
  "ANANSI_CRAWL_OUTLINE")

(define %crawl-sitemap-variable
  "ANANSI_CRAWL_SITEMAP")

(define %crawl-max-urls-variable
  "ANANSI_CRAWL_MAX_URLS")

(define %crawl-max-depth-variable
  "ANANSI_CRAWL_MAX_DEPTH")

(define %crawl-delay-variable
  "ANANSI_CRAWL_DELAY")

(define %crawl-include-variable
  "ANANSI_CRAWL_INCLUDE")

(define %crawl-exclude-variable
  "ANANSI_CRAWL_EXCLUDE")

(define %crawl-subdomains-variable
  "ANANSI_CRAWL_SUBDOMAINS")

(define %crawl-robots-variable
  "ANANSI_CRAWL_ROBOTS")

;; M6-07: read the site's sitemap before walking it.  The flag is the launcher's
;; `--sitemap-first'; the child reads robots.txt and the sitemaps it names and
;; writes the outline without fetching a page, and falls back to the bounded walk
;; when there is no sitemap to read.
(define %crawl-sitemap-first-variable
  "ANANSI_CRAWL_SITEMAP_FIRST")

;; A named value, or #f when the variable is unset or empty.  An empty string is
;; how a caller says "none" for the sitemap, which is different from "unset, so
;; use the default".
(define (crawl-named name)
  (let ((value (getenv name)))
    (and value (not (string-null? value)) value)))

;; A non-negative number, 'invalid for a value that is not one, and 'unset when
;; the variable is absent.  The three cases stay distinct so the action can tell
;; "no budget" from "a budget the caller typed wrong".
(define (crawl-number name)
  (let ((value (crawl-named name)))
    (cond
      [(not value) 'unset]
      [else
        (let ((number (string->number value)))
          (if (and number (>= number 0)) number 'invalid))])))

(define (crawl-whole-number name)
  (let ((value (crawl-number name)))
    (if (and (number? value) (not (exact? value))) 'invalid value)))

(define (crawl-pattern-list name)
  (let ((value (crawl-named name)))
    (if value (string-split value #\,) '())))

(define (crawl-boolean name default)
  (let ((value (crawl-named name)))
    (cond
      [(not value) default]
      [(member value '("1" "true" "yes" "on")) #t]
      [(member value '("0" "false" "no" "off")) #f]
      [else 'invalid])))

(define (default-crawl-sitemap outline)
  "The sitemap path beside @var{outline}: its stem with `.sitemap.xml'."
  (let ((length (string-length outline)))
    (if (and (>= length 4) (string=? ".scm" (substring outline (- length 4))))
      (string-append (substring outline 0 (- length 4)) ".sitemap.xml")
      (string-append outline ".sitemap.xml"))))

(define (report-crawl-progress fraction urls message)
  "Print one progress line for the host's job supervisor."
  (display (scm->json-string
            (list (cons 'fraction (exact->inexact fraction))
                  (cons 'urls urls)
                  (cons 'message message))))
  (newline)
  (force-output))

;; ====== The filter-list refresh action (issue #60) ======
;;
;; The child of the `fetch-list` job, and the same program a person runs by hand.
;; The sources, per-URL timeout and size cap travel as the variables the core
;; reads, the same way a crawl's bounds do; the job's kind table names the flags.
(define %fetch-list-sources-variable
  "ANANSI_FETCH_LIST_SOURCES")

(define %fetch-list-timeout-variable
  "ANANSI_FETCH_LIST_TIMEOUT")

(define %fetch-list-max-bytes-variable
  "ANANSI_FETCH_LIST_MAX_BYTES")

;; The source rows the launcher put in one newline-separated variable.  Empty
;; lines are skipped, so a trailing newline does not create an empty row.
(define (fetch-list-rows)
  (let ((value (crawl-named %fetch-list-sources-variable)))
    (if value
      (filter (lambda (row) (not (string-null? row)))
              (map string-trim-both (string-split value #\newline)))
      '())))

(define (fetch-list-bound variable setting label minimum maximum)
  "Read a filter-list bound from VARIABLE, falling back to SETTING's default.

A value outside [MINIMUM, MAXIMUM] or not a whole number is refused by name.
@var{label} is the unit a person reads in the refusal sentence."
  (let ((value (crawl-whole-number variable)))
    (cond
      [(eq? value 'unset)
       (key-spec-default (key-spec-ref setting))]
      [(not (and (integer? value) (>= value minimum) (<= value maximum)))
       (stop-with
        (format #f
                "~a is ~s, and ~a is a whole number from ~a through ~a"
                variable (getenv variable) label minimum maximum))]
      [else value])))

(define (report-fetch-list-progress done total result)
  "Print one progress line for the host's job supervisor."
  (let ((detail (or (assq-ref result 'detail) "done"))
        (path (assq-ref result 'path)))
    (display (scm->json-string
              (list (cons 'fraction (if (zero? total)
                                      1.0
                                      (exact->inexact (/ done total))))
                    (cons 'message (if path
                                     (format #f "~a: ~a" path detail)
                                     detail)))))
    (newline)
    (force-output)))

(define (run-fetch-list-action)
  "Download the configured filter lists atomically and return an exit code.

The rows are @code{ANANSI_FETCH_LIST_SOURCES}, one @code{\"URL = PATH\"} per
line; @code{ANANSI_FETCH_LIST_TIMEOUT} bounds each request's seconds and
@code{ANANSI_FETCH_LIST_MAX_BYTES} bounds its body bytes.  Each row is fetched
by the pinned araneola through @code{(anansi list-refresh)}, written only after
its whole response arrived and the previous file kept on any refusal.  A person's
cancel stops between rows and keeps the lists already finished; a failed row
makes the status non-zero and the last sentence names every failure."
  (let ((rows (fetch-list-rows))
        (timeout (fetch-list-bound %fetch-list-timeout-variable
                                   'adblock-timeout "a filter-list timeout" 1 600))
        (max-bytes (fetch-list-bound %fetch-list-max-bytes-variable
                                     'adblock-max-bytes
                                     "a filter-list size cap"
                                     1024 104857600)))
    (cond
      [(null? rows)
       (stop-with
        (format #f "~a names no filter-list sources to refresh"
                %fetch-list-sources-variable))]
      [else
        (let ((cancelled? #f))
          (sigaction SIGINT (lambda (signal) (set! cancelled? #t)))
          (sigaction SIGTERM (lambda (signal) (set! cancelled? #t)))
          (let* ((results (refresh-lists
                           rows
                           #:timeout timeout
                           #:max-bytes max-bytes
                           #:progress report-fetch-list-progress
                           #:cancelled? (lambda () cancelled?)))
                 (summary (if cancelled?
                            (format #f "cancelled after ~a of ~a filter lists"
                                    (length results)
                                    (length rows))
                            (refresh-summary results)))
                 (failed? (and (member 'failed
                                       (map (lambda (result)
                                              (assq-ref result 'status))
                                            results))
                               #t)))
            (display (scm->json-string
                      (list (cons 'fraction 1.0)
                            (cons 'message summary))))
            (newline)
            (force-output)
            (format (current-error-port) "anansi: fetch-list: ~a~%" summary)
            (cond
              [cancelled? 0]
              [failed? 1]
              [else 0])))])))

(define (run-crawl-action)
  "Crawl one site, write its outline and sitemap, and return an exit code.

The seed is @code{ANANSI_CRAWL_URL}; the outline is @code{ANANSI_CRAWL_OUTLINE}
when named and the XDG default for the seed otherwise.  The sitemap is
@code{ANANSI_CRAWL_SITEMAP} when named, the path beside the outline when the
variable is unset, and no sitemap at all when it is empty.  Cancellation is a
signal, not an exception: SIGINT and SIGTERM set a flag the walk polls between
pages, and the finish path still writes the pages it has."
  (let* ((url (crawl-named %crawl-url-variable))
         (outline (or (crawl-named %crawl-outline-variable)
                    (and url (default-outline-file url))))
         (sitemap (let ((named (getenv %crawl-sitemap-variable)))
                    (cond
                      [(not named) (and outline (default-crawl-sitemap outline))]
                      [(string-null? named) #f]
                      [else named])))
         (max-urls (crawl-whole-number %crawl-max-urls-variable))
         (max-depth (crawl-whole-number %crawl-max-depth-variable))
         (delay (crawl-number %crawl-delay-variable))
         (include (crawl-pattern-list %crawl-include-variable))
         (exclude (crawl-pattern-list %crawl-exclude-variable))
         (subdomains? (crawl-boolean %crawl-subdomains-variable #f))
         (robots? (crawl-boolean %crawl-robots-variable #t))
         (sitemap-first (crawl-boolean %crawl-sitemap-first-variable #f)))
    (cond
      [(not url)
       (stop-with (format #f "~a names no URL to crawl" %crawl-url-variable))]
      [(not outline)
       (stop-with
        (string-append
         "there is no outline file to write: name one with --outline, or "
         "set XDG_DATA_HOME or HOME"))]
      [(eq? max-urls 'invalid)
       (stop-with
        (format #f "~a is ~s, and a URL budget is a whole number of pages"
                %crawl-max-urls-variable (getenv %crawl-max-urls-variable)))]
      [(eq? max-depth 'invalid)
       (stop-with
        (format #f "~a is ~s, and a depth is a whole number of links"
                %crawl-max-depth-variable (getenv %crawl-max-depth-variable)))]
      [(eq? delay 'invalid)
       (stop-with
        (format #f "~a is ~s, and a delay is a non-negative number of seconds"
                %crawl-delay-variable (getenv %crawl-delay-variable)))]
      [(eq? subdomains? 'invalid)
       (stop-with
        (format #f "~a is ~s, and it is on or off"
                %crawl-subdomains-variable
                (getenv %crawl-subdomains-variable)))]
      [(eq? robots? 'invalid)
       (stop-with
        (format #f "~a is ~s, and it is on or off"
                %crawl-robots-variable (getenv %crawl-robots-variable)))]
      [(eq? sitemap-first 'invalid)
       (stop-with
        (format #f "~a is ~s, and it is on or off"
                %crawl-sitemap-first-variable
                (getenv %crawl-sitemap-first-variable)))]
      [else
        (let* ((cancelled? #f)
               (bound (if (eq? max-urls 'unset)
                        (crawl-default-max-urls)
                        max-urls))
               ;; M6-07: a sitemap that cannot be read is not a reason to fail
               ;; the command; the fallback walks the site as M6-06 does.
               (offered (and sitemap-first
                          (catch #t
                                 (lambda ()
                                   (sitemap-outline url #:max-urls bound))
                                 (lambda (key . arguments) #f)))))
          ;; The handler only sets a flag; the walk polls it between pages, so a
          ;; signal never unwinds a fetch or leaves a half-written sitemap.
          (sigaction SIGINT (lambda (signal) (set! cancelled? #t)))
          (sigaction SIGTERM (lambda (signal) (set! cancelled? #t)))
          (if offered
            ;; The sitemap named the pages, so no page was fetched.  The outline
            ;; is the same file a crawl writes, with `source' saying `sitemap'.
            (catch #t
                   (lambda ()
                     (write-outline-file!
                      outline (sitemap-result-outline offered))
                     (report-crawl-progress
                      1.0
                      (sitemap-result-count offered)
                      (format #f "sitemap ~a; outline ~a"
                              (sitemap-result-count offered) outline))
                     (format (current-error-port)
                             "anansi: sitemap: ~a page~a from ~a; outline ~a~%"
                             (sitemap-result-count offered)
                             (if (= (sitemap-result-count offered) 1) "" "s")
                             url
                             outline)
                     0)
                   (lambda (key . arguments)
                     (stop-with
                      (format
                       #f
                       "the outline could not be written to ~a: ~a"
                       outline
                       (if (and (>= (length arguments) 2)
                             (string? (cadr arguments)))
                         (apply format #f (cadr arguments) (caddr arguments))
                         "the operating system refused it")))))
            (catch 'crawl-error
                   (lambda ()
                     (let ((result
                            (crawl-site url
                                        #:max-urls bound
                                        #:max-depth (if (eq? max-depth 'unset)
                                                      #f
                                                      max-depth)
                                        #:delay (if (eq? delay 'unset) 0 delay)
                                        #:include include
                                        #:exclude exclude
                                        #:subdomains? subdomains?
                                        #:robots? robots?
                                        #:sitemap sitemap
                                        #:source "crawl"
                                        #:progress report-crawl-progress
                                        #:cancelled? (lambda () cancelled?))))
                       (catch #t
                              (lambda ()
                                (write-outline-file!
                                 outline (crawl-result-outline result))
                                (report-crawl-progress
                                 1.0
                                 (crawl-counter result 'attempted)
                                 (format #f "outline ~a; sitemap ~a"
                                         outline
                                         (or (crawl-result-sitemap-path result)
                                           "none")))
                                (format (current-error-port) "anansi: ~a~%"
                                        (crawl-summary result))
                                (format (current-error-port)
                                        "anansi: outline ~a~%" outline)
                                (when (crawl-result-sitemap-path result)
                                  (format (current-error-port)
                                          "anansi: sitemap ~a~%"
                                          (crawl-result-sitemap-path result)))
                                0)
                              (lambda (key . arguments)
                                (stop-with
                                 (format
                                  #f
                                  "the outline could not be written to ~a: ~a"
                                  outline
                                  (if (and (>= (length arguments) 2)
                                        (string? (cadr arguments)))
                                    (apply format #f (cadr arguments)
                                           (caddr arguments))
                                    "the operating system refused it")))))))
                   (lambda (key . arguments)
                     (stop-with
                      (if (and (>= (length arguments) 2)
                            (string? (cadr arguments)))
                        (apply format #f (cadr arguments) (caddr arguments))
                        "the crawl refused the request"))))))])))

(define* (pinned-sibling-rows #:optional (module '(siblings pins)))
  "Return the pinned siblings as @code{(NAME TAG)} rows, or @code{()} when there are none.

@code{anansi --version} prints the core's own version and then the two sibling
pins it was built against, because the siblings are Scheme and the core is the
half that knows which tags it expects.  The pins are a *file* -- @code{siblings/
pins.scm}, which a checkout has and which the packages install onto Guile's site
path -- so a run that has neither (a store path built without it, a shell that
unset the load path) has no rows, and the version prints only what it is.

@code{resolve-module} makes a module object for a name it cannot find, so the
lookup of @code{sibling-pins} is what has to be guarded: the whole answer is
caught, and the catch turns every one of those cases into @code{()}.  A version
that crashed because the file was absent would be a packaged browser that cannot
say its own version (M8-01)."
  (catch #t
         (lambda ()
           (let* ((resolved (resolve-module module #t #f))
                  ;; The pin list is a procedure call in the module: `sibling-pins'
                  ;; answers the list, and a module that has no such procedure has
                  ;; no pins to name.
                  (pins (and resolved (module-ref resolved 'sibling-pins)))
                  (rows (and pins (pins))))
             (if rows
               (map (lambda (pin)
                      (list ((module-ref resolved 'pin-name) pin)
                            ((module-ref resolved 'pin-tag) pin)))
                    rows)
               '())))
         (lambda _ '())))

(define (main)
  "Run the core and return the process's exit code.

The socket path and the handshake token are read from @code{ANANSI_IPC_SOCKET}
and @code{ANANSI_IPC_TOKEN}, which the launcher sets; the URL to open, when
there is one, comes from @code{ANANSI_OPEN_URL}.  The core connects, completes
the handshake, builds the session its commands act on, opens that URL through the
real command registry -- @code{session-dispatch} on @code{open-url}, the same registry
a key binding now names in a @code{command} event -- and then applies every
@code{view.*} event to
the buffer until the page settles or the host goes away.
The configuration file is named by @code{ANANSI_CONFIG} and read before
the connection; its key scheme, idle policy and new-tab policy build the
session.  User mode files come from the `modes` directory beside that file, or
from `ANANSI_CONFIG_DIR` when no file is named (ADR-106).
@code{ANANSI_CONFIG_ACTION} turns the run into =check=, =print=
or =dump= instead, which reads the same file and exits without a socket.

With no URL it is a core that waits on the connection.  If a window is open
(@code{ANANSI_WINDOW=1}) it shows the start page first; a headless session with
no URL has nobody to show it to and simply waits.  With a URL and no window it is
the demo: the page settles, the mode line is printed, and the process ends with
@code{0}, so that @code{maak demo} is a run and not a session to interrupt.  With a
window it is a browser: the page settles, the mode line is printed, and the session
waits for the user to close the window, which closes the socket and ends this
process through the clean `closed' path.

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
  (let* ((action (config-action))
         (config-file (getenv %config-variable))
         (config (load-config-file config-file))
         (config-directory (run-config-directory config-file))
         (mode-directory (run-mode-directory config-directory))
         (history-path (run-history-file))
         (history (load-history-file history-path #:on-torn report-torn-history))
         (bookmarks (load-bookmarks #:on-torn report-torn-bookmarks))
         (downloads-path (run-downloads-file))
         (downloads (load-downloads-file downloads-path
                                         #:on-torn report-torn-downloads))
         (session-path (run-session-file))
         (session-datum (load-session-file session-path
                                           #:on-torn report-torn-session))
         (socket-path (getenv %socket-variable))
         (token (getenv %token-variable))
         (open-url (let ((given (getenv %open-url-variable)))
                     (and given (> (string-length given) 0) given)))
         (window? (equal? %window-requested (getenv %window-variable)))
         (idle-seconds (effective-idle-seconds config))
         (keys (effective-key-scheme config))
         (repl? (effective-repl config))
         (client? (effective-client config))
         (split-buffer (effective-split-buffer config))
         (open-new-tab-policy (effective-open-new-tab-policy config)))
    (cond
      [(eq? action 'invalid)
       (stop-with
        (format #f
                (string-append
                 "~a is ~s, and the actions are check, print, dump, policy, "
                 "version, export-history, import-history, check-bookmarks, "
                 "crawl or fetch-list")
                %config-action-variable (getenv %config-action-variable)))]
      [(equal? action "version")
       ;; The core's own name and the pins it was built against.  The siblings are
       ;; Scheme, so the core is the half that can say which tags it expects; the
       ;; launcher prints this, and a checkout with no pin file (a packaged run)
       ;; says only what it is.
       (display (string-append "anansi-core " (tree-version)))
       (newline)
       (for-each
        (lambda (row)
          (display (string-append "  sibling "
                                  (car row)
                                  " "
                                  (cadr row)))
          (newline))
        (pinned-sibling-rows))
       0]
      [(equal? action "dump")
       (display (config-default-text))
       0]
      [(equal? action "policy")
       ;; The bundle needs the configuration to be readable: a file that could not
       ;; be read whole is a fatal finding, and a bundle compiled around it would
       ;; be a policy the user never wrote.  `--check-config' is the flag that
       ;; reports the finding itself, so this one names it on stderr and exits 1.
       ;; The two rows the session validates are refused with the same sentences
       ;; a session's `main' gives, because the bundle is compiled by a session.
       (cond
         [(and config (config-fatal? config))
          (display (config-diagnostics-text config) (current-error-port))
          1]
         [(eq? idle-seconds 'invalid)
          (stop-with
           (format #f "~a is ~s, and the tab idle policy is a whole number of seconds or off"
                   %idle-variable (getenv %idle-variable)))]
         [(eq? keys 'invalid)
          (stop-with
           (format #f "~a is ~s, and the key schemes are ~s"
                   %keys-variable
                   (getenv %keys-variable)
                   (key-schemes)))]
         [else
           (display (policy-dump-text config
                                      config-file
                                      keys
                                      idle-seconds
                                      open-new-tab-policy
                                      (config-value config 'theme)))
           0])]
      [(equal? action "fetch-list")
       ;; Issue #60's job child: download the configured HTTP(S) filter lists,
       ;; print one JSON progress line per list, write each destination
       ;; atomically only on success, and answer the shell with zero when every
       ;; row refreshed -- a named refusal or a failed download is non-zero.
       (run-fetch-list-action)]
      [(equal? action "crawl")
       ;; M6-06's job child: walk one site, print one JSON progress line per
       ;; page, write the outline and sitemap, and answer the shell with zero
       ;; when the crawl finished -- including a person's cancellation.
       (run-crawl-action)]
      [(equal? action "check-bookmarks")
       ;; M4-07's job child: ask every address the bookmarks file holds where it
       ;; leads now, print one JSON report per address for the host to coalesce,
       ;; write the reading beside the file, and answer the shell with the
       ;; lenkesamler rule -- a gone or not-a-page link is a non-zero status, so
       ;; a pipeline can hear it.  The check itself is the wrapper's, which uses
       ;; the pinned sibling's checker.
       (let* ((source (let ((named (getenv %check-file-variable)))
                        (and named (not (string-null? named)) named)))
              (results (or (let ((named (getenv %check-results-variable)))
                             (and named (not (string-null? named)) named))
                         (checks-file source))))
         (cond
           [(not source)
            (stop-with
             (format #f
                     "no bookmarks file is named, and ~a is unset"
                     %check-file-variable))]
           [(not (file-exists? source))
            (stop-with (format #f "the bookmarks file ~a does not exist" source))]
           [(not results)
            (stop-with "there is no file the check could write its reading to")]
           [else
             (catch 'bookmark-error
                    (lambda ()
                      (catch 'lenkesamler-error
                             (lambda ()
                               (let* ((tree (load-bookmarks #:file source))
                                      (bookmarks (bookmark-tree-datum tree))
                                      (total (length (link-addresses bookmarks)))
                                      (checks
                                       (check-links
                                        bookmarks
                                        #:progress
                                        (lambda (done total reading)
                                          (format #t "{\"fraction\":~a,\"urls\":~a}~%"
                                                  (if (zero? total)
                                                    1.0
                                                    (/ done total))
                                                  done)))))
                                 (write-checks! results checks)
                                 (format (current-error-port)
                                         "anansi: ~a~%"
                                         (checks-summary checks))
                                 (if (null? (checks-failing checks)) 0 1)))
                             (lambda (key . arguments)
                               (stop-with
                                (if (and (>= (length arguments) 2)
                                      (string? (cadr arguments)))
                                  (apply format #f (cadr arguments) (caddr arguments))
                                  "the link checker refused the bookmarks file")))))
                    (lambda (key . arguments)
                      (stop-with
                       (if (and (>= (length arguments) 2) (string? (cadr arguments)))
                         (apply format #f (cadr arguments) (caddr arguments))
                         (format #f "~a could not be read" source)))))]))]
      [(equal? action "export-history")
       ;; The tree as the file it is.  A named file is read strictly, because a
       ;; person asking to export something wants to hear that it is torn rather
       ;; than receive an empty history as the answer.
       (let ((source (or (named-history-file) (default-history-file))))
         (cond
           [(not source)
            (stop-with
             (format #f
                     "no history file is named and no HOME is set, so there is ~
                      nothing to export"))]
           [else
             (catch 'history-file-error
                    (lambda ()
                      (display (history-file-text (read-history-file source)))
                      0)
                    (lambda (key . arguments)
                      (stop-with
                       (if (and (>= (length arguments) 2) (string? (cadr arguments)))
                         (apply format #f (cadr arguments) (caddr arguments))
                         (format #f "~a could not be read" source)))))]))]
      [(equal? action "import-history")
       ;; Reading is strict and writing is the session's own file: an import that
       ;; half-worked is a file the next run would refuse by digest.
       (let ((source (named-history-file))
             (target (or (let ((named (getenv %history-target-variable)))
                           (and named (not (string-null? named)) named))
                       (default-history-file))))
         (cond
           [(not source)
            (stop-with
             (format #f "--import-history needs a file to read, and ~a is unset"
                     %history-variable))]
           [(not target)
            (stop-with
             (format #f
                     "no history file is named and no HOME is set, so there is ~
                      nothing to write"))]
           [else
             (catch 'history-file-error
                    (lambda ()
                      (let ((imported (read-history-file source)))
                        (write-history-file! target imported)
                        (format #t "anansi: imported ~a visits from ~a into ~a~%"
                                (tree-node-count imported)
                                source
                                target)
                        0))
                    (lambda (key . arguments)
                      (stop-with
                       (if (and (>= (length arguments) 2) (string? (cadr arguments)))
                         (apply format #f (cadr arguments) (caddr arguments))
                         (format #f "~a could not be imported" source)))))]))]
      [(equal? action "check")
       (display (config-diagnostics-text config))
       (if (config-ok? config) 0 1)]
      [(equal? action "print")
       (display (config-print-text config))
       (newline)
       (display (config-diagnostics-text config) (current-error-port))
       (if (config-ok? config) 0 1)]
      [else
        (unless (config-ok? config)
          (display (config-diagnostics-text config) (current-error-port)))
        (cond
          [(eq? idle-seconds 'invalid)
           (stop-with
            (format #f "~a is ~s, and the tab idle policy is a whole number of seconds or off"
                    %idle-variable (getenv %idle-variable)))]
          [(eq? keys 'invalid)
           (stop-with
            (format #f "~a is ~s, and the key schemes are ~s"
                    %keys-variable
                    (getenv %keys-variable)
                    (key-schemes)))]
          [(eq? repl? 'invalid)
           (stop-with
            (format #f "~a is ~s, and the REPL is on or off"
                    %repl-variable
                    (getenv %repl-variable)))]
          [(eq? client? 'invalid)
           (stop-with
            (format #f "~a is ~s, and the editor client endpoint is on or off"
                    %client-variable
                    (getenv %client-variable)))]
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
                       ;; Close on every real exit without `dynamic-wind': a suite
                       ;; runs this program inside a fiber, and a fiber suspends by
                       ;; unwinding to the scheduler.  A plain wind would run its
                       ;; after-guard -- closing the socket -- on every suspension,
                       ;; so a read would resume against a closed port.  `catch'
                       ;; runs its handler only on an exit, and `ipc-close' is safe
                       ;; twice, so the normal and the failing path share it.
                       (catch #t
                              (lambda ()
                                (let ((code
                                       (let ((session
                                              (connection-session
                                               connection window?
                                               #:config config
                                               #:config-file config-file
                                               #:mode-directory mode-directory
                                               #:history history
                                               ;; M4-05: the bookmark tree this run
                                               ;; loaded from its file.  The tree is
                                               ;; the truth and its file is the
                                               ;; tree's own serialisation; a
                                               ;; mutation saves it, so a run that
                                               ;; only reads never rewrites the file.
                                               #:bookmarks bookmarks
                                               #:downloads downloads
                                               #:download-file downloads-path
                                               #:privacy-file (default-privacy-file)
                                               #:password-backend
                                               (configured-password-backend config)
                                               #:theme (config-value config 'theme)
                                               #:idle-seconds idle-seconds
                                               #:key-scheme keys
                                               #:split-buffer split-buffer
                                               #:open-new-tab-policy
                                               open-new-tab-policy)))
                                         (send-keymap! connection session)
                                         (send-faces! connection session)
                                         (send-layout! connection session)
                                         (send-mode-line! connection session)
                                         ;; The blocklist is the bundle's intercept
                                         ;; section; the host needs it before the
                                         ;; first page is opened (M6-01).
                                         (send-policy! session)
                                         (cond
                                           [open-url
                                             (trace "opening ~a" open-url)
                                             (session-dispatch session 'open-url
                                                               (list open-url))]
                                           [session-datum
                                             ;; M4-08: a restored session loads
                                             ;; only its active tab; every other
                                             ;; tab stays unloaded with its page,
                                             ;; layout and cursor.
                                             (trace "resuming the saved session")
                                             (session-resume! session)]
                                           [window?
                                             (trace "showing the start page")
                                             (show-start-page session)])
                                         ;; The REPL's socket, when this run asked
                                         ;; for one (M3-07).  It is opened after
                                         ;; the handshake and the two snapshots,
                                         ;; so a client that connects at once
                                         ;; finds a session that is already
                                         ;; serving, and it is closed on the way
                                         ;; out below.
                                         (let ((repl (and repl? (open-repl! session)))
                                               (client (and client?
                                                         (open-client! session))))
                                           (let ((code (serve connection session
                                                              (and open-url #t)
                                                              window?
                                                              repl
                                                              client)))
                                             (when client (client-close client))
                                             (when repl (repl-close repl))
                                             (save-history! history-path
                                                            (session-history session))
                                             (save-downloads! downloads-path
                                                              (session-downloads session))
                                             (save-session! session-path session)
                                             code)))))
                                  (ipc-close connection)
                                  code))
                              (lambda (key . arguments)
                                (ipc-close connection)
                                (apply throw key arguments)))))
                   (lambda (key error) (stop-with (failure-sentence error))))])])))
