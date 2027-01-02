;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The session: the state one core owns while it is running, and the commands the
;; core has to have (README.md, the object model; tasks M0-07 and M1-01).
;;
;; A session is the current buffer, the frame of windows it is shown in, the
;; command registry and the counter that mints buffer ids.  It exists as a module
;; of its own -- and not inside `(anansi buffer)' -- because the commands need
;; the connection *and* the browser state, and a buffer module that owned the
;; transport would be a value type that cannot be tested without a socket.
;; Buffers, windows, frames and commands therefore stay pure, and everything that
;; has to *ask the host* is in one file a reader can find.
;;
;; *Why the transport is injected.*  `make-session' takes the things a command
;; needs from the host -- a way to request, a way to close, a way to send an event
;; and a way to ask a user -- as procedures, and `main' hands it `ipc-request',
;; `ipc-close' and `ipc-send' over the connection it owns.  The reason is the
;; module graph: `(anansi ipc)' imports `(anansi api)' for the version string
;; in the handshake, so a session that imported the transport could not be imported
;; by the API a user reads -- Guile will not compile a cycle.  Injecting the
;; capabilities is not a test seam invented for a task; it is what keeps the stable
;; surface loadable without a socket, and it happens to make the command path
;; testable without one too.
;;
;; *`#:send` is the fourth capability, and it is what M1-01 needs.*  A
;; request has an answer the core must not lose; a `view.show` or a `view.focus`
;; has none -- it is the core telling the host where a view sits and whether the
;; keyboard belongs to it, and the newest one wins (the IPC).  So the session
;; takes a `#:send' procedure called with one association list message, exactly as
;; `ipc-send' takes one, and a core built without it refuses a command that has to
;; tell the host the layout or the focus *by name* -- the same way a core without a
;; prompt refuses a command that has to ask a question.  The refusal names the
;; event it could not send, because "this core cannot do that" is not an answer a
;; reader can act on.
;;
;; *`#:prompt` is the third, and it is what M1-02 needed.*  A command whose
;; arguments have to be *asked for* uses a `#:prompt` procedure exactly as it
;; takes `#:request` and `#:close`, and `call-interactively` is the one procedure
;; that uses it: it looks the command up by name, asks for one answer per entry
;; of the command's interactive spec, checks each answer against its kind, and
;; dispatches with the answers as arguments.  The native core does not supply
;; that procedure, so nothing asks a question this way yet; what `M-x` does
;; instead is read the answers from the line the person typed -- `M-x tab-new
;; example.org` -- and hand them to the same `call-interactively', which dispatches
;; them as they are.  A key-bound argument command still refuses with the
;; sentence that names the argument it needs.
;;
;; *`quit-session', not `quit'.*  The command is named `quit' -- that is what
;; `M-x' lists and what a key binding stores -- but the procedure is called
;; `quit-session', because `(guile)' already binds `quit' and a module that
;; exports a binding of that name makes every importer shadow the interpreter's
;; own exit path.  The name of the command is data; the name of the procedure is a
;; fact about Guile.  The API publishes it under the same name for the same
;; reason.
;;
;; *The visit tree is the session's (M1-08).*  One tree records every navigation
;; of every buffer, because a branch is a browser-wide record and a buffer's place
;; in it is a cursor, not a private list.  `open-url' and `show-start-page' append
;; a visit under the buffer's cursor; `back' and `forward' move the cursor without
;; appending; `visit-tree', which is `C-x h', renders the cursor's branch as chrome
;; rows.  A reload, an engine switch and a crash recovery leave the cursor alone,
;; because the visit is the same visit -- M1-07's recovery is a navigation to the
;; address the buffer kept, not a new place.
;;
;; *The echo area the core owns is one more feature of the session.*  A command
;; that has something to show writes rows of chrome text into `session-echo';
;; `visit-tree' is the first, and the window draws them from `chrome.rows' (M3-06)
;; while a windowless program prints and clears them.  The rest of the chrome tree
;; -- mode lines, prompt rows and hints -- is the policy bundle's and the prompt's
;; work, so the session carries the piece of it a command can reach; the tab
;; strip is M1-09's and travels as `tab.strip'.
;;
;; *The page search is the session's (M2-04).*  A buffer's find is a value of
;; `(anansi find)' kept in the buffer's variables, beside its zoom factor; the
;; session is what turns a command or a keystroke into the protocol's
;; `view.command' `find', and what takes the engine's `view.find-changed' report
;; and writes the count the echo area shows.  The find commands open a prompt like
;; M2-03's, but a find prompt is the session's own: it has no rows, so a typed
;; character in it is the query rather than a filter, and
;; `session-prompt-input!' recognises it by identity rather than by its title.
;; The search itself -- what a query and its options are, and the one sentence
;; they amount to -- is the find module's, because a value that needs no socket
;; should not need a session to be tested.
;;
;; *Tabs are the workspace's, and each one owns a frame (M1-09).*  The session
;; reads its current buffer and frame through the active tab instead of holding
;; them in slots of its own, so a tab switch cannot leave the two disagreeing.  A
;; switch hides the views of the tab being left and shows the new tab's, and the
;; strip is published as one `tab.strip` event only when a rendered row changes.
;;
;; *A sitemap reading is a job and a file (M6-07).*  `sitemap` starts the host's
;; `crawl` job with `sitemap-first` and the outline file `(anansi outline-file)`
;; derives for the focused page.  The job's id and that path are the session's,
;; so the finished event reads the file the child wrote rather than a path guessed
;; again, and the pages the outline lists open as one command prompt titled with
;; the outline's `source` -- `sitemap` or `crawl` -- so one command serves the site
;; that publishes a sitemap and the site that had to be walked.
;;
;; *What the session deliberately does not build.*  There is no event loop (M0-09+
;; owns the loop over the socket, the REPL socket and timers).  The prompt *model*
;; is M2-01's `(anansi prompt)'; the session owns the one open prompt and the
;; bridge that publishes, ticks and closes it, while M1-02's `#:prompt'
;; capability remains how `call-interactively' asks when a caller supplies one;
;; the native core does not, so `M-x` reads an argument-taking command's answers
;; from the same line as its name, and M2-03's commands open the buffer directly.
;; Nothing here is on a timer and
;; nothing here reads input: a command runs when somebody calls it, and
;; `open-url', `reload', `stop', `back', `forward', `switch-engine', the seven tab
;; commands and the three layout commands are the ones that produce the message
;; sequences the milestones ask for.
;;
;; *The configuration is the session's, and so is its reload (M3-05).*  The
;; session holds the value the reader answered, the file it came from and the
;; *Messages* log; `reload-config' reads the file again and swaps the policy it
;; names -- key scheme, idle policy, new-tab policy -- while the buffers, tabs,
;; visit tree and open prompt stay.  A file that cannot be read whole changes
;; nothing.  The monitor is a tick like the idle policy's: `session-config-tick!'
;; is handed a stamp the caller read from the file and decides when a save has
;; settled, so the debounce is testable without a clock or a sleeping test.
;;
;; Nothing here names an OS or an environment variable, nothing here resolves a
;; path (the configuration file is a value its caller gave), and nothing here
;; opens a socket: the session is browser policy, and the transport is somebody
;; else's (invariant 12).  The one file the session reads is the outline a job it
;; started wrote (`sitemap', M6-07): its path is the value `(anansi outline-file)'
;; answers, and reading it is how the pages a child found reach a prompt.

(define-module (anansi session)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (anansi buffer)
  #:use-module (anansi privacy)
  #:use-module (anansi password)
  #:use-module (anansi proxy)
  #:use-module (anansi hint)
  #:use-module ((anansi engines) #:select (engine-name?))
  #:use-module ((anansi failures)
                #:select (ipc-error?
                          ipc-error-kind
                          ipc-error-message
                          ipc-error-reason
                          exception-sentence))
  #:use-module (anansi window)
  #:use-module (anansi frame)
  #:use-module (anansi tab)
  #:use-module (anansi prompt)
  #:use-module (anansi characters)
  #:use-module (anansi find)
  #:use-module (anansi mode)
  #:use-module ((anansi mode-directory) #:select (load-mode-directory))
  #:use-module (anansi preset)
  #:use-module ((anansi hook)
                #:select (make-hook-registry dispatch-hook!
                                             hook-registry-snapshot
                                             restore-hook-registry!))
  #:use-module ((anansi keys)
                #:select (key-scheme key-schemes keymap-bindings keymap-name
                                     keymap-snapshot describe-key))
  #:use-module ((config key-specs) #:select (key-spec-ref key-spec-default))
  #:use-module ((anansi config)
                #:select (load-config-file
                          config-explicit
                          config-fatal?
                          config-value
                          config-overlay
                          config-diagnostics-text))
  #:use-module (anansi job)
  #:use-module (anansi download)
  #:use-module ((anansi download-file)
                #:select (write-downloads-file!))
  #:use-module (anansi marginalia)
  #:use-module (anansi face)
  #:use-module (anansi policy)
  #:use-module (anansi command)
  #:use-module ((anansi internal lenkesamler)
                #:select (absolute-url? search-url search-url-with
                                        search-url-template
                                        url-or-search url-or-search-with))
  ;; The bookmark tree and its two file ends (M4-05, M4-06).  The session owns one
  ;; tree and the commands below are its only writer, which is what the trees'
  ;; rule 3 asks for; the file itself is `(anansi bookmark)'s.
  #:use-module ((anansi bookmark)
                #:select (make-bookmark-tree
                          bookmark-tree?
                          bookmark-tree-file
                          bookmark-tree-attach!
                          bookmark-tree-add!
                          bookmark-tree-move!
                          bookmark-tree-rename!
                          bookmark-tree-delete!
                          bookmark-tree-nodes
                          bookmark-tree-links
                          bookmark-path-parent
                          bookmark-path-label
                          make-bookmark-folder
                          make-bookmark-link
                          bookmark-folder?
                          bookmark-folder-name
                          bookmark-link-url
                          bookmark-link-name
                          bookmark-link-tags
                          bookmark-file
                          save-bookmarks))
  #:use-module ((anansi bookmark-io)
                #:select (bookmark-export-modes
                          bookmark-export-mode?
                          bookmark-import-file!
                          bookmark-export-file))
  #:use-module ((anansi pages)
                #:select (start-page-address
                          rows-page-url
                          start-page-url
                          error-page-url
                          crash-page-url))
  #:use-module ((anansi checks)
                #:select (checks-file load-checks checks-rows checks-summary
                                      checks-failing))
  #:use-module ((anansi tree)
                #:select (tree-node-parent
                          tree-node-id
                          tree-node-field
                          tree-children
                          tree-roots))
  ;; The outline file a crawl writes and the sitemap reading reads (M6-06,
  ;; M6-07).  The core's half of a sitemap reading is a path and a reader: the
  ;; child the host owns writes the file, and `sitemap' below hands the path to
  ;; the job and reads what came back.
  #:use-module ((anansi outline-file)
                #:select (default-outline-file load-outline-file))
  ;; The page tree export (M7-03): the datum is the session's, and the file it is
  ;; written to -- an envelope with a version and a digest -- is `(anansi
  ;; page-tree)'s, the same split `outline-file' has.
  #:use-module ((anansi page-tree)
                #:select (default-page-tree-file write-page-tree!))
  ;; The auto-rules (ADR-109): what a row is, and which rules match a page.  The
  ;; matching is the module's; the applying -- which mode on which buffer -- is
  ;; this module's, exactly as `(anansi hint)' owns the scripts and the session
  ;; owns the commands.
  #:use-module ((anansi auto-rule)
                #:select (auto-rule?
                          auto-rule-pattern
                          auto-rule-modes
                          auto-rule-row
                          auto-rule-from-row
                          auto-rule-host-pattern?
                          auto-rule-matches?
                          auto-rule-mode-names
                          auto-rules-from-rows))
  #:use-module ((anansi history)
                #:select (make-history
                          history-chrome
                          history-children
                          history-newest-child
                          history-node-id
                          history-node-title
                          history-node-url
                          history-node-canonical
                          history-node-at
                          history-node-engine
                          history-node-visits
                          history-parent
                          history-roots
                          history-retitle!
                          history-visit!))
  #:export (make-session
            session?
            session-buffer
            session-window
            session-frame
            session-workspace
            session-open-new-tab-policy
            session-split-buffer
            session-modes
            session-hooks
            session-dispatch-hooks!
            session-keymap
            session-keymap-snapshot
            session-key-mode
            session-publish-keymap!
            enable-mode
            disable-mode
            describe-mode
            apply-auto-rules!
            apply-configured-auto-rules!
            session-auto-rules
            auto-rule-add
            auto-rule-delete
            list-auto-rules
            session-ui-presets
            ui-preset
            ui-preset-apply!
            enable-frosted-glass
            disable-frosted-glass
            toggle-frosted-glass
            set-blur
            set-chrome-opacity
            set-ui-scale
            set-accent-color
            toggle-which-key
            set-theme
            session-mode-grants
            session-mode-granted?
            grant-mode-capabilities!
            session-ungranted-capabilities
            session-prompt-buffer
            session-find-prompt
            session-show-prompt!
            show-input-prompt!
            session-input-prompt
            show-internal-page
            session-submit-prompt!
            session-prompt-input!
            session-close-prompt!
            session-prompt-tick!
            note-url!
            session-history
            session-buffers
            session-start-page-url
            session-add-bookmark!
            session-bookmarks
            bookmark-add
            bookmark-add-folder
            bookmark-delete
            bookmark-rename
            bookmark-move
            bookmark-list
            bookmark-save
            bookmark-import
            bookmark-export
            session-echo
            clear-session-echo!
            session-echo-rows
            session-echo-message
            session-say!
            session-mode-line
            session-mode-line-message
            session-publish-mode-line!
            session-window-title
            session-publish-echo!
            session-config
            session-config-file
            session-messages
            session-reload-config!
            session-config-tick!
            session-faces
            session-theme
            session-faces-message
            session-publish-faces!
            session-layout-message
            session-publish-layout!
            describe-face
            list-faces
            session-policy
            session-publish-policy!
            describe-policy
            session-buffer-for-view
            session-view-tab-unloaded?
            session-jobs
            session-start-job!
            note-job-progress!
            note-job-finished!
            jobs
            job-cancel
            session-downloads
            note-download-progress!
            note-download-finished!
            downloads
            download-cancel
            download-open
            download-reveal
            session-privacy
            session-privacy-path
            session-privacy-for-writing
            session-save-privacy!
            session-permission-grant!
            session-permission-deny!
            session-permission-revoke!
            session-permission-request!
            permission-decision
            permissions
            permission-revoke
            session-certificate-exception-add!
            session-certificate-exception-remove!
            certificate-exceptions
            certificate-exception-add
            certificate-exception-remove
            session-password-backend
            session-password-fill!
            session-password-save!
            password-fill
            password-save
            password-list
            session-proxy-context
            proxy-tor
            proxy-direct
            proxy-state
            clear-storage
            save-page
            devtools
            accessibility-tree
            page-tree
            session-page-tree
            check-bookmarks
            sitemap
            checks
            apply-buffer-zoom!
            note-view-load!
            note-title!
            session-registry
            session-command
            session-dispatch
            call-interactively
            open-url
            open-url-new-buffer
            open-location
            switch-buffer
            switch-buffer-here
            buffer-activate
            history-search
            history-list
            history-list-rows
            bookmark-jump
            consult
            consult-open
            consult-search
            insert-char
            insert-emoji
            context-menu
            context-menu-for-view
            hint
            hint-new-tab
            jump-heading
            tab-reopen
            describe-bindings
            execute-extended-command
            reload
            stop
            restart
            back
            forward
            visit-tree
            tab-new
            new-tab
            tab-close
            tab-next
            tab-previous
            tab-click!
            tab-move
            tab-pin
            tab-unload
            tab-switch
            tab-activate
            tab-group
            tab-group-rename
            tab-rename
            tab-toggle-collapse
            tab-reparent
            session->sexp
            session-restore!
            session-resume!
            session-default-idle-seconds
            session-idle-seconds
            session-idle-tick!
            note-new-tab-request!
            zoom
            scroll-page-down
            scroll-page-up
            scroll-to-top
            scroll-to-end
            switch-engine
            show-start-page
            show-error-page
            show-crash-page
            quit-session
            split-window-below
            split-window-right
            new-buffer
            other-window
            windmove-left
            windmove-right
            windmove-up
            windmove-down
            resize-frame!
            buffer-find-state
            set-buffer-find-state!
            note-find-report!
            find-in-page
            find-in-page-backward
            find-next
            find-previous
            find-toggle-case
            find-toggle-regex))

;; The engine a session starts on when its caller names none.  It is the schema's
;; required engine (`$defs.engine') and one constant on purpose: the core has no
;; engine branch (the processes).  A real host names the adapter it drives in
;; `hello-ack' and `make-session' starts there instead; `switch-engine' changes
;; the choice for a buffer, and a new buffer inherits it.
(define %engine
  "chromium")

;; The protocol's method names, spelled once each.  They are the closed
;; vocabulary of `protocol/schema.json' `$defs.methodName'; a typo here would be
;; answered with `unknown-method' by a correct host, which is a slow way to find
;; out that a string was misspelled.
(define %view-create
  "view.create")

(define %view-command
  "view.command")

(define %view-destroy
  "view.destroy")

;; The one method that carries the core's compiled policy to the host (M6-01).
;; It is a request with a reply, not an event: the host decodes the bundle with the
;; same reader `--dump-policy' uses, so a bundle it cannot execute is refused
;; before any rule is installed.
(define %policy-set
  "policy.set")

;; The events the core *sends* (the IPC).  They are here, next to the
;; methods, for the same reason: one spelling each, in the closed vocabulary of
;; `$defs.event`.  `view.show` replaces a view's rectangle and a second one is a
;; resize; `view.focus` says which view the keyboard belongs to, and both the view
;; gaining focus and the one losing it are told; `view.hide` takes a tab's views
;; out of the window without destroying them; `tab.strip` publishes the horizontal
;; strip when a rendered row differs from the last snapshot.
(define %view-show
  "view.show")

(define %view-focus
  "view.focus")

;; The compiled keymap the host routes with (M3-01).  It is sent after the
;; handshake and again whenever the focused buffer's composed map changes, so the
;; host never asks the core what a key means (invariant 2).
(define %keymap-changed
  "keymap.changed")

;; Taking a view out of the window without destroying it is how a tab switch
;; keeps the hidden tab's page alive (M1-09).  `view.show` puts it back.
(define %view-hide
  "view.hide")

;; Releasing a view's engine surface without losing its handle is how a tab is
;; unloaded (M1-10).  The host keeps the view id, so the core's frame, panes and
;; buffers can keep naming it, and `view.resume` rebuilds the surface under that
;; same id when the tab comes back.  A manual unload and the automatic idle policy
;; send the same pair; keeping the handle is what makes resume a navigation rather
;; than a new view.
(define %view-suspend
  "view.suspend")

(define %view-resume
  "view.resume")

;; The strip is chrome the host draws; the core sends it only when a rendered row
;; changes, so a host that compares values can skip an unchanged redraw (M1-09).
(define %tab-strip
  "tab.strip")

(define %quit
  "quit")

;; Raise a failure with one of the core's two keys: `session-error' for the
;; session itself (a procedure that is not one, a host answer that is not a view
;; handle) and `command-error' for everything about a command, which is the key
;; `(anansi command)' raises for a definition.  A caller that switches on
;; `command-error' catches both the command the registry refused to hold and the
;; call the dispatcher or the command refused to make.
(define (refuse kind procedure message . arguments)
  (apply scm-error kind procedure message arguments (list #f)))

(define (refuse-session procedure message . arguments)
  (apply refuse 'session-error procedure message arguments))

(define (refuse-command procedure message . arguments)
  (apply refuse 'command-error procedure message arguments))

;; ====== The record ======

;; One session: the four capabilities it asks through and tells through, the
;; registry it dispatches against, the workspace whose active tab owns the frame
;; this session shows (never empty: a core with no layout has nowhere to put a
;; page), the new-tab policy, and the number the next buffer id is minted from.
;;
;; The counter lives here because it is state, and state belongs to whoever owns
;; the session. A `(anansi buffer)' that counted ids in a module-level variable
;; would make every test's ids depend on the tests that ran before it.
(define-record-type <session>
  (%make-session request close prompt send registry workspace history bookmarks
                 echo next-id stopping policy strip idle-seconds clock stamps
                 recent prompt-buffer prompt-sent find-prompt find-forward
                 input-prompt input-action
                 ;; Modes (M3-01): the registry a buffer's names are looked up
                 ;; in, the scheme the composed keymap starts from, and the
                 ;; snapshot the host was last sent.  The last one is what makes
                 ;; a publication happen only when the compiled map changes;
                 ;; `#f` means nothing has been sent yet.
                 modes key-scheme key-mode keymap-sent
                 ;; The `(buffer-id . mode-name)` pairs whose enable or disable
                 ;; callback is running right now (M3-01).  A callback that
                 ;; reaches the same mode on the same buffer again would recurse
                 ;; until the stack dies; the marker makes that a named refusal.
                 mode-work
                 ;; The hook registry (M3-02): the handlers an event runs after
                 ;; the core has applied it.  It is the session's for the same
                 ;; reason the mode registry is: a value a test builds, and no
                 ;; global list outlives the session that owns it.
                 hooks
                 ;; The jobs this session is watching (M3-09): what the host
                 ;; reported, newest first.  It is the session's for the reason the
                 ;; hook registry is -- a value a test builds, and nothing global
                 ;; outlives the session that asked for the work.
                 jobs
                 ;; The downloads this session is watching (M4-09).  It is the
                 ;; session's for the reason the job registry is: a value a test
                 ;; builds, and a download's row outlives the page that started it.
                 downloads
                 ;; The downloads file the rows are persisted to, or #f for a
                 ;; session that keeps them in memory only.
                 download-file
                 ;; The configuration this session runs (M3-05): the value the
                 ;; reader answered, the file it came from (`#f` for a session on
                 ;; the table's defaults), and the *Messages* log a reload writes
                 ;; -- newest last, capped so a long session cannot grow it
                 ;; without a limit.  The file is a value a caller gives; the
                 ;; session never resolves a path of its own.
                 config config-file messages
                 ;; The monitor's memory (M3-05): the stamp the configuration is
                 ;; running against, and the newer one seen on the previous tick.
                 ;; `unseen` is the state before the first tick, which is what
                 ;; makes that tick a baseline instead of a reload.
                 config-seen config-pending
                 ;; The faces the chrome draws with (M3-06): the registry a mode
                 ;; may redefine, the theme the config row chose, and the message
                 ;; the host was last sent, so a publication happens only when the
                 ;; stylesheet really changed.
                 faces theme faces-sent
                 ;; The chrome's layout (M3-06's appearance work): the interface
                 ;; the config row chose (browser or emacs) and where the tab strip
                 ;; goes, plus the last layout message the host was sent, so a
                 ;; reload that changed none of it sends nothing.
                 layout layout-sent
                 ;; The echo rows the host was last sent, so a command that says
                 ;; the same thing twice does not redraw the window, and an empty
                 ;; echo area is never sent as a clear.
                 echo-sent
                 ;; The mode line the host was last sent (ADR-051), so an event
                 ;; that changed nothing visible sends nothing, and the
                 ;; handshake's copy is not repeated by the first event after it.
                 mode-line-sent
                 ;; Privacy (M5): the per-origin decisions and certificate
                 ;; exceptions this session owns, the file they came from (or
                 ;; `#f` when the session keeps them in memory only), and whether
                 ;; that file has been read.  The file is a value a caller gives;
                 ;; the session never resolves a path of its own.
                 privacy privacy-file privacy-loaded
                 ;; Password manager (M5-03): the backend the fill and save
                 ;; commands ask.  `#f` means this session has none, and the
                 ;; commands refuse by name instead of reading a file of their
                 ;; own or inventing a secret.
                 password-backend
                 ;; The intercept and content rules the host was last sent (M6-01,
                 ;; M6-05), so a focus move, mode or reload that compiles the same
                 ;; rules sends nothing.
                 policy-sent
                 ;; The outline file each sitemap job was told to write (M6-07),
                 ;; by the id the host minted for it.  It is a hash because a
                 ;; session may have two readings in flight, and it holds paths
                 ;; and not outlines: the child writes the file, and the core
                 ;; reads it once when the job ends.
                 sitemap-jobs
                 ;; The capability grants a person gave this session (M7-06's R-3):
                 ;; an alist of mode name to the capabilities allowed for it.  It is
                 ;; in memory and for the session only -- a grant is an answer to a
                 ;; question this session asked, and a reload of the configuration
                 ;; starts no session with somebody else's answer.
                 mode-grants
                 ;; The UI presets this session offers (the chrome's named shapes):
                 ;; a registry the session owns as it owns the mode registry, so a
                 ;; mode file can define one and a test builds one with exactly what
                 ;; it defined.
                 ui-presets
                 ;; What a split gives the new pane: `same' (the focused pane's
                 ;; buffer, Emacs's `C-x 2') or `independent' (a fresh clone of
                 ;; it, so navigating one pane never moves the other).  It is
                 ;; policy, like `open-new-tab-policy': a config row and a reload
                 ;; write it, and no command changes it.
                 split-buffer
                 ;; The page's permission prompt currently waiting for a person,
                 ;; as `(prompt view origin kind)', or `#f` when none is open.
                 ;; Closing or replacing that prompt without choosing a row sends
                 ;; the page a denial, because the engine is holding its callback
                 ;; and a prompt that vanished without an answer would leave the
                 ;; page waiting forever (M6-01c).
                 pending-permission
                 ;; The hint prompt that painted labels in the page, or `#f`,
                 ;; and the stack of tabs a close took out of the workspace, as
                 ;; the values `tab-reopen' brings back (ADR-094).
                 hint-prompt closed-tabs
                 ;; ADR-106: the user mode directory, the files already loaded and
                 ;; the mode names the configuration's row last managed.
                 mode-directory mode-files configured-modes
                 ;; ADR-109: the auto-rules the configuration's `auto-rules' row
                 ;; last gave, and the rules a command added to this session.
                 ;; Both are `(anansi auto-rule)' rules; the configuration's come
                 ;; first, so a session rule cannot shadow a row's pattern.
                 configured-auto-rules auto-rules)
  %session?
  (request %session-request)
  (close %session-close)
  (prompt %session-prompt)
  (send %session-send)
  (registry %session-registry)
  ;; The tab forest (M1-09).  One workspace holds every tab, and the active tab
  ;; owns the frame the session lays out; the current buffer is not a slot of the
  ;; session but a reading of that frame, so the two cannot disagree.
  (workspace %session-workspace %set-session-workspace!)
  ;; Where a `view.new-tab-request' lands: `child' (the default), `sibling' or
  ;; `window'.  It is policy, not state: a command never changes it, and a reload
  ;; of the configuration file is what does (M3-05).
  (policy %session-open-new-tab-policy %set-session-open-new-tab-policy!)
  ;; The strip rows the host was last sent, as the wire messages.  It is a copy
  ;; for comparison, not a second model: the rows are always `workspace-strip',
  ;; and `publish-strip!' sends only when the rendered rows differ.
  (strip %session-strip-sent %set-session-strip-sent!)
  ;; The visit tree every buffer of this session walks (M1-08).  One tree: a
  ;; buffer's place in it is a cursor, and opening a page appends a child of the
  ;; cursor, so a second buffer continues the same history rather than starting
  ;; a private one.
  (history %session-history)
  ;; The bookmark tree (M4-05): the one tree this session owns, in the lenkesamler
  ;; shape, where a folder may sit under another and a link under a folder.  A
  ;; session starts with an empty tree in memory and no path -- `make-session' must
  ;; not read a person's disk to exist, and a test's session must touch nothing --
  ;; so the first command that changes the tree attaches the default bookmarks file
  ;; and reads what is already there (see `bookmark-tree-for-writing'), and every
  ;; change after that writes it.  `session-add-bookmark!' adds to the root for a
  ;; caller that has a page and no prompt.
  (bookmarks %session-bookmarks %set-session-bookmarks!)
  ;; The chrome's echo area: the rows the last command wrote for it, oldest
  ;; first, and empty when nothing has been said.  A renderer takes them and
  ;; clears them, so a message is shown once.
  (echo %session-echo %set-session-echo!)
  (next-id %session-next-id %set-session-next-id!)
  ;; Views whose current load the user asked to stop.  The engine ends such a
  ;; load with `failed' -- its word for a load that did not finish -- and that is
  ;; not a failure the error page should explain.
  (stopping %session-stopping %set-session-stopping!)
  ;; The automatic unload policy (M1-10): how many seconds a hidden live tab may go
  ;; unused before its views are suspended, or `#f' when the policy is off.  It is
  ;; policy and not state, so the clock and the per-tab stamps below are the only
  ;; mutable parts.
  (idle-seconds %session-idle-seconds %set-session-idle-seconds!)
  ;; The last moment the session's clock was read, in milliseconds, or `#f' before
  ;; the first tick.  The first tick is a baseline: every tab starts with a stamp at
  ;; that moment, so a session cannot unload its background tabs the instant a
  ;; process starts merely because the clock's origin is far away.
  (clock %session-clock %set-session-clock!)
  ;; The last moment each tab was active, as `(id . milliseconds)` pairs.  It is
  ;; session policy, not tab state: the tab's lifecycle says unloaded, while this
  ;; says when the policy may make it so.  Kept as an alist because a workspace has
  ;; tens of tabs and the list is read on a one-second tick, not a frame.
  (stamps %session-idle-stamps %set-session-idle-stamps!)
  ;; Tabs used since the previous tick, as ids.  A switch can happen between
  ;; ticks, and this record has no clock to date it with; the next tick dates
  ;; every entry at NOW.  That gives a tab left just before a tick a full interval
  ;; from the moment the policy next ran, and makes back-and-forth switches safe.
  (recent %session-recent-uses %set-session-recent-uses!)
  (prompt-buffer %session-prompt-buffer %set-session-prompt-buffer!)
  (prompt-sent %session-prompt-sent %set-session-prompt-sent!)
  ;; The prompt the find commands opened, or `#f` (M2-04).  A find prompt is
  ;; recognised by identity and not by its title, because a title is text a mode
  ;; may reuse: this field is what lets `session-prompt-input!' tell a page
  ;; search's keystrokes from a prompt that answers something else.  It is the
  ;; record's last field because it is the newest, and a session that never
  ;; searched answers `#f` -- there is no such prompt to edit.
  (find-prompt %session-find-prompt %set-session-find-prompt!)
  ;; Whether the open find prompt searches forward (`#t`) or backward (`#f`).
  ;; It is the find prompt's own state: `find-in-page-backward' sets it before
  ;; it opens, `C-r' and `C-s' flip it while the prompt is open, and closing the
  ;; prompt restores the forward default.
  (find-forward %session-find-forward %set-session-find-forward!)
  ;; The single-line input prompt a command opened and the action its Return runs
  ;; (M3-07).  Like the find prompt it is the session's, because the host's
  ;; keystrokes arrive as one stream and something has to decide which reader a
  ;; character belongs to.
  (input-prompt %session-input-prompt %set-session-input-prompt!)
  (input-action %session-input-action %set-session-input-action!)
  (modes %session-modes)
  ;; The scheme the composed keymap starts from.  A reload that names another
  ;; scheme replaces it (M3-05), which is why this one has a setter.
  (key-scheme %session-key-scheme %set-session-key-scheme!)
  ;; The engine mode whose grammar the host routes with (M3-03): `normal',
  ;; `insert' or `passthrough'.  It is session-wide, because the keyboard is
  ;; one, and it is what makes the vi scheme's `i' and the leader meaningful.
  (key-mode %session-key-mode %set-session-key-mode!)
  (keymap-sent %session-keymap-sent %set-session-keymap-sent!)
  (mode-work %session-mode-work %set-session-mode-work!)
  (hooks %session-hooks)
  ;; The jobs this session is watching (M3-09): what the host reported, newest
  ;; first.  The session owns it for the reason it owns the hook registry: a value a
  ;; test builds, and nothing global outlives the session that asked for the work.
  (jobs %session-jobs)
  ;; The downloads this session is watching (M4-09): the rows the host's progress
  ;; and finished events fill, newest first.
  (downloads %session-downloads)
  ;; The file those rows are written to when a download starts or ends, or #f
  ;; when this session persists nothing.
  (download-file %session-download-file)
  ;; The configuration and its *Messages* log (M3-05).
  (config %session-config %set-session-config!)
  (config-file %session-config-file %set-session-config-file!)
  (messages %session-messages %set-session-messages!)
  ;; The file monitor's two stamps (M3-05).  See the note on the record fields.
  (config-seen %session-config-seen %set-session-config-seen!)
  (config-pending %session-config-pending %set-session-config-pending!)
  ;; The faces and the theme (M3-06).  The registry is the session's for the
  ;; reason the mode and hook registries are: a value a test builds, and no
  ;; global list outlives the session that owns it.
  (faces %session-faces %set-session-faces!)
  (theme %session-theme %set-session-theme!)
  (faces-sent %session-faces-sent %set-session-faces-sent!)
  (layout %session-layout %set-session-layout!)
  (layout-sent %session-layout-sent %set-session-layout-sent!)
  (echo-sent %session-echo-sent %set-session-echo-sent!)
  (policy-sent %session-policy-sent %set-session-policy-sent!)
  ;; The mode line the host was last sent (ADR-051), so an event that changed
  ;; nothing visible sends nothing, and the handshake's copy is not repeated by
  ;; the first event after it.
  (mode-line-sent %session-mode-line-sent %set-session-mode-line-sent!)
  (privacy %session-privacy %set-session-privacy!)
  (privacy-file %session-privacy-file %set-session-privacy-file!)
  (privacy-loaded %session-privacy-loaded? %set-session-privacy-loaded?!)
  (password-backend %session-password-backend %set-session-password-backend!)
  ;; The outline file each sitemap job was told to write (M6-07), by job id.  A
  ;; hash rather than an alist because a reading may be started for several
  ;; sites in one session and an id is what the finished event names; it holds
  ;; paths and not trees, because the file the child wrote is the truth.
  (sitemap-jobs %session-sitemap-jobs)
  ;; M7-06, R-3: the capability grants a person gave this session.
  (mode-grants %session-mode-grants %set-session-mode-grants!)
  ;; The UI presets: see the note on the record field.
  (ui-presets %session-ui-presets %set-session-ui-presets!)
  ;; What a split gives its new pane: `same' or `independent'.  See the note on
  ;; the record field.
  (split-buffer %session-split-buffer %set-session-split-buffer!)
  ;; The page's permission prompt waiting for an answer, or `#f` (M6-01c).
  (pending-permission %session-pending-permission %set-session-pending-permission!)
  ;; The prompt `hint` opened, or `#f`.  A hint prompt is recognised by identity,
  ;; as the find prompt is: the labels it painted in the page belong to it, and
  ;; closing it -- by Return, by ESC, or by another prompt replacing it -- is what
  ;; removes them.  A session that never hinted answers `#f`.
  (hint-prompt %session-hint-prompt %set-session-hint-prompt!)
  ;; The tabs `tab-close' closed, newest first, as the values `tab-reopen' brings
  ;; back: the address the tab showed, the id of the tab it hung from and whether
  ;; it was pinned.  Closing is undoable because this stack exists: without it a
  ;; closed tab's page was gone the moment its views were destroyed.
  (closed-tabs %session-closed-tabs %set-session-closed-tabs!)
  ;; The drop-in directory user mode files are read from (ADR-106), or `#f` when
  ;; the session has none.  It is a value the caller gave, never a path the
  ;; session resolves.
  (mode-directory %session-mode-directory)
  ;; Canonical paths of the user mode files already loaded, so a reload scans
  ;; the directory and loads only files that are new.
  (mode-files %session-mode-files %set-session-mode-files!)
  ;; The mode names the configuration's `modes` row last managed, so a reload
  ;; turns off the configured modes the row dropped and leaves manual modes on.
  (configured-modes %session-configured-modes %set-session-configured-modes!)
  ;; The auto-rules the `auto-rules` row last gave (ADR-109), re-read on a
  ;; reload, and the rules `auto-rule-add` put in this session.  Both are kept
  ;; because a reload must not silently drop a rule a command added, and a rule
  ;; a command added must not outlive a reload that dropped its row.
  (configured-auto-rules %session-configured-auto-rules
                         %set-session-configured-auto-rules!)
  (auto-rules %session-auto-rules %set-session-auto-rules!))

;; What each capability of a session is called with, in the words of the refusal
;; a caller that handed over something that is not a procedure reads.  A table
;; rather than an `if' chain, because every capability a later task adds would
;; otherwise have to guess where in the chain it belongs.
(define %capability-shapes
  '((request . "a method and its parameters")
    (close . "nothing")
    (prompt . "an argument name, an argument kind and the text to ask with")
    (send . "one association list message")))

(define (check-procedure procedure name value)
  (unless (procedure? value)
    (refuse-session procedure
                    "the session's ~a is a procedure taking ~a, not ~s"
                    name
                    (cdr (assq name %capability-shapes))
                    value))
  value)

;; ====== Building one ======

(define (session-default-idle-seconds)
  "Return the tab idle interval a session uses when its caller names none.

The answer is the key table's `tab-unload-idle' default, a whole number so that
`make-session' can validate it like any other interval.  It is a procedure rather
than a second constant so that the command line and the session cannot drift
apart: both ask this one place."
  (key-spec-default (key-spec-ref 'tab-unload-idle)))

;; ====== The chrome's layout and appearance ======

;; The interface row picks the shape of the chrome and, when the file did not
;; name `strip-position' itself, where the strip goes: the Emacs interface has no
;; tab strip unless a file asks for one, and the browser interface keeps the
;; horizontal strip above the page.  A named `strip-position' always wins, so a
;; person can run the Emacs interface with a vertical strip if they want one.
(define (session-strip-position config)
  (let* ((interface (config-value config 'interface))
         (named (and config (assq 'strip-position (config-explicit config)))))
    (if (and (eq? interface 'emacs) (not named))
      'off
      (config-value config 'strip-position))))

(define (layout-message-for config)
  "Return the `chrome.layout' message CONFIG describes.

It carries the interface, where the tab strip goes, its width in columns, the
strip's two drawing constants (the title's truncation width and the close mark's
glyph; ADR-098) and where the clickable back and forward buttons go (ADR-113):
the host draws the arrangement it names and decides none of it."
  (list (cons "event" "chrome.layout")
        (cons "interface" (symbol->string (config-value config 'interface)))
        (cons "strip-position" (symbol->string (session-strip-position config)))
        (cons "strip-width" (config-value config 'strip-width))
        (cons "strip-title-max-chars" (config-value config 'strip-title-max-chars))
        (cons "strip-close-glyph" (config-value config 'strip-close-glyph))
        (cons "back-button" (symbol->string (config-value config 'back-button)))
        (cons "forward-button"
              (symbol->string (config-value config 'forward-button)))))

;; The faces a session starts with for CONFIG: the chrome's default faces with
;; the configured frosted glass, opacity, blur, accent, interface and UI scale
;; applied.
(define (session-faces-for config)
  (apply-appearance! (define-default-faces! (make-face-registry))
                     #:glass? (config-value config 'frosted-glass)
                     #:blur (config-value config 'blur)
                     #:opacity (config-value config 'chrome-opacity)
                     #:accent (config-value config 'accent-color)
                     #:interface (config-value config 'interface)
                     #:scale (config-value config 'ui-scale)))

;; Copy the faces a mode added into a freshly built registry: a reload that
;; changes the appearance rebuilds the default faces, and a mode's own faces are
;; not defaults and must not vanish with the old sheet.  A redefinition of a
;; default face is deliberately not copied -- the rebuild is what makes turning
;; the glass back off restore the table's colours.
(define (copy-extra-faces! from to)
  (let ((known (map face-name (face-registry-faces to))))
    (for-each
     (lambda (face)
       (unless (memq (face-name face) known)
         (face-registry-add! to face)))
     (face-registry-faces from))
    to))

;; Rebuild the session's faces and layout from CONFIG, keeping the faces a mode
;; added.  Returns the new face registry and stores the new layout message.
(define (apply-session-appearance! session config)
  (let ((faces (session-faces-for config)))
    (copy-extra-faces! (%session-faces session) faces)
    (%set-session-faces! session faces)
    (%set-session-layout! session (layout-message-for config))
    session))

(define* (make-session #:key (request #f) (close #f) (prompt #f) (send #f)
                       (engine %engine)
                       (config #f) (config-file #f)
                       (history (make-history))
                       (bookmarks (make-bookmark-tree))
                       (downloads (make-download-registry))
                       (download-file #f)
                       (privacy (make-privacy-store)) (privacy-file #f)
                       (password-backend #f)
                       (install-modes #f)
                       (mode-directory #f)
                       (ui-presets (shipped-ui-preset-registry))
                       (theme (key-spec-default (key-spec-ref 'theme)))
                       (open-new-tab-policy
                        (key-spec-default (key-spec-ref 'open-new-tab-policy)))
                       (split-buffer
                        (key-spec-default (key-spec-ref 'split-buffer)))
                       (idle-seconds (session-default-idle-seconds))
                       (key-scheme
                        (key-spec-default (key-spec-ref 'key-scheme))))
  "Return a session, with the commands of the core registered in it.

@var{request} is the procedure the session asks the host through: it is called
as @code{(@var{request} METHOD PARAMS)} and returns the value of the host's
response, exactly as `ipc-request' does.  @var{close} takes no arguments and
closes the connection, exactly as `ipc-close' does.  They are arguments rather
than a connection so that this module does not depend on the transport, and so
that a caller can hand it the real ones (`main' does) or a pair that answers
from a script.

@var{send} is the procedure the session *tells* the host through: it is called
with one association list message -- @code{((\"event\" . \"view.show\") ...)} --
exactly as `ipc-send' takes one, and it answers nothing.  It is what the layout
and focus commands use, because their messages have no answer to lose.  @code{#f}
-- the default -- means this core cannot tell the host where a view sits or which
one has the keyboard, so `open-url', the two splits and `other-window' refuse by
name, naming the event they could not send, instead of silently laying out panes
the user cannot see.

@var{prompt} is the procedure the session asks a *user* through: it is called as
@code{(@var{prompt} NAME KIND TEXT)}, where @var{NAME} is the argument's name,
@var{KIND} one of @code{argument-kinds} and @var{TEXT} the words a prompt shows
(@code{\"URL\"}), and it returns the answer.  It is what `call-interactively'
reads a command's arguments with, and it is a capability for the same reason
@var{request} is: the prompt buffer of M2-01 is the real one, and a test hands
over a procedure that answers from a list.  @code{#f} -- the default -- means
this core has no prompt, so a command that asks for an argument cannot run
here yet, and `call-interactively' says so by name instead of guessing.

@var{engine} is the engine the session asks the host for: every view it creates
names it (the IPC), and a buffer that is created later inherits the current
buffer's engine, so a switch with `switch-engine' (M1-05) also decides what the
next buffer starts on.  It defaults to @code{\"chromium\"}, the required engine;
`main' passes the engine the host named in @code{hello-ack} instead, so a host
driving the mock double gets a first buffer that records the mock.

@var{config} and @var{config-file} are the configuration the session runs and the
file it was read from (M3-05).  `main' reads the file before it connects and hands
both over, so `reload-config' knows what to read again without resolving a path of
its own; a caller that names neither gets a session on the key table's defaults
that has nothing to reload and says so by name.

@var{install-modes} is the procedure that puts the modes a program ships into the
session's registry (M3-08).  It is called once, with the session, before the
configuration's `modes' row is enabled, so a mode file can define its mode, its
commands and its hooks where the session will find them.  The default -- no
installer -- leaves the registry empty, which is what a test wants: a registry
holds exactly what its caller put in it.

@var{mode-directory} is the drop-in directory user mode files are read from
(ADR-106), or @code{#f} for none.  Each `.scm` file there is evaluated in
filename order in a fresh module with `(anansi api)` available and the session
bound as `session`, after the program's installer has run and before the
configuration's `ui-preset` and `modes` rows apply.  A missing directory is not
a finding; a file that cannot be read or raises is left in *Messages* and the
rest still load.  The files are trusted Scheme, not configuration; the config
language's sandbox does not apply to them.

The `modes' row of @var{config} names modes to enable at start-up; a reload
applies the row to every open buffer.  A name the registry does not have is
appended to *Messages* as a finding and the start-up continues; a name it has is
enabled through `enable-mode', so its callback runs and its keys are in the first
keymap the host is sent.

@var{bookmarks} is the bookmark tree the session owns (M4-05), and the default --
an empty tree with no file -- is what a test wants and what a session that has not
met its bookmarks file yet has.  Nothing is read from disk here: a browser must
start without a data directory, and a session must not touch a person's files
merely by existing.  The first bookmark command that changes the tree attaches the
path `bookmark-file' answers and reads what is already there, and every change
after that writes it (the trees, rule 3: the file is the truth).

@var{theme} is the theme the chrome draws with: @code{light}, @code{dark} or
@code{system}.  It is the config row's value, and @code{system} is published as
itself rather than guessed at -- the window is what knows which theme the system
prefers.  The session's face registry starts with the chrome's default faces
(`define-default-faces!'), and a mode may redefine any of them.

The session starts with one tab, whose frame holds one focused window showing
the start buffer -- the page M1-04 renders from SXML -- which is the pane the
first URL opens in.  The buffer has a readable URL (@code{anansi:start}) and the data URL
the engine will load, but the view is created when `show-start-page' is called:
`make-session' holds the state, and the program with a connection is what tells
the host about it.  It is filled with @code{open-url}, @code{reload},
@code{stop}, @code{restart}, @code{back}, @code{forward}, @code{visit-tree},
@code{zoom}, @code{switch-engine}, @code{quit}, the six tab commands and the
three layout commands, and the next buffer id is at 2 because the start buffer is
b1.  The tab forest, the strip and the new-tab policy are M1-09's: the workspace
is reachable through `session-workspace' and the policy through
`session-open-new-tab-policy'.

@example
(make-session #:request (lambda (method params) (ipc-request connection method params))
              #:send (lambda (message) (ipc-send connection message))
              #:close (lambda () (ipc-close connection))
              #:prompt (lambda (name kind text) (read-a-URL-from-the-prompt text)))
@end example"
  (check-procedure 'make-session 'request request)
  (check-procedure 'make-session 'close close)
  (when prompt (check-procedure 'make-session 'prompt prompt))
  (when send (check-procedure 'make-session 'send send))
  (unless (engine-name? engine)
    (refuse-session 'make-session
                    "the session's engine is one of the protocol's engine names, not ~s"
                    engine))
  (unless (memq open-new-tab-policy '(child sibling window))
    (refuse-session 'make-session
                    "the session's open-new-tab-policy is child, sibling or window, not ~s"
                    open-new-tab-policy))
  (unless (memq split-buffer '(same independent))
    (refuse-session 'make-session
                    "the session's split-buffer is same or independent, not ~s"
                    split-buffer))
  (unless (or (not idle-seconds)
            (and (integer? idle-seconds) (>= idle-seconds 0)))
    (refuse-session 'make-session
                    (string-append "the session's idle-seconds is a whole number of "
                                   "seconds, or #f to keep every tab live, not ~s")
                    idle-seconds))
  (unless (memq key-scheme (key-schemes))
    (refuse-session 'make-session
                    "the session's key scheme is one of ~s, not ~s"
                    (key-schemes)
                    key-scheme))
  (unless (memq theme '(light dark system))
    (refuse-session 'make-session
                    "the session's theme is light, dark or system, not ~s"
                    theme))
  (unless (bookmark-tree? bookmarks)
    (refuse-session 'make-session
                    "the session's bookmarks are a bookmark tree, not ~s"
                    bookmarks))
  (unless (download-registry? downloads)
    (refuse-session 'make-session
                    "the session's downloads are a download registry, not ~s"
                    downloads))
  (unless (or (not download-file) (string? download-file))
    (refuse-session 'make-session
                    "the session's downloads file is a file name or #f, not ~s"
                    download-file))
  (unless (privacy-store? privacy)
    (refuse-session 'make-session
                    "the session's privacy is a privacy store, not ~s"
                    privacy))
  (unless (or (not privacy-file) (string? privacy-file))
    (refuse-session 'make-session
                    "the session's privacy file is a file name or #f, not ~s"
                    privacy-file))
  (when password-backend
    (unless (password-backend? password-backend)
      (refuse-session 'make-session
                      "the session's password backend is a password backend or #f, not ~s"
                      password-backend)))
  (unless (or (not mode-directory) (string? mode-directory))
    (refuse-session 'make-session
                    "the session's mode directory is a path or #f, not ~s"
                    mode-directory))
  (unless (ui-preset-registry? ui-presets)
    (refuse-session 'make-session
                    "the session's ui-presets are a preset registry, not ~s"
                    ui-presets))
  (let* ((faces (session-faces-for config))
         (layout (layout-message-for config))
         (buffer (make-buffer #:id (mint-buffer-id 1)
                              #:url (start-page-address)
                              #:engine engine))
         (frame (make-frame #:window (make-window #:buffer buffer)))
         (session (%make-session request close prompt send
                                 (make-command-registry)
                                 (make-workspace #:frame frame)
                                 history bookmarks '() 2 '() open-new-tab-policy '()
                                 idle-seconds #f '() '() #f #f
                                 ;; No find prompt: a session starts having
                                 ;; searched for nothing, and its next search
                                 ;; starts forward.  And no input prompt (M3-07):
                                 ;; nothing is being typed.
                                 #f #t #f #f
                                 ;; Modes (M3-01): an empty registry, the
                                 ;; scheme the keys compose with, and no
                                 ;; snapshot sent yet.  The snapshot is taken
                                 ;; once the session exists, so the cache holds
                                 ;; exactly what `main' is about to send.
                                 (make-mode-registry) key-scheme 'normal #f '()
                                 (make-hook-registry) (make-job-registry)
                                 downloads download-file
                                 config config-file '() 'unseen #f
                                 faces theme #f layout layout '() #f
                                 privacy privacy-file #f
                                 password-backend (list '() '())
                                 ;; M6-07: no sitemap reading is in flight yet.
                                 (make-hash-table)
                                 ;; M7-06, R-3: no capability has been granted yet;
                                 ;; a session asks the first time a mode that declares
                                 ;; one is enabled.
                                 '()
                                 ;; The UI presets: the registry the caller handed
                                 ;; over, the shipped presets by default.
                                 ui-presets
                                 split-buffer
                                 ;; No page permission prompt is waiting yet.
                                 #f
                                 ;; No hint prompt is open and no tab has been
                                 ;; closed: the label alphabet and the reopen
                                 ;; stack both start empty.
                                 #f '()
                                 ;; No user mode directory, no mode file loaded
                                 ;; yet and no configured modes applied yet.
                                 mode-directory '() '()
                                 ;; No auto-rule read from a configuration and
                                 ;; none added by a command yet (ADR-109).
                                 '() '())))
    (set-buffer-page! buffer 'start (session-start-page-url session))
    (register-built-in-commands! session)
    ;; A program installs the modes it ships here (M3-08): the installer is
    ;; called with the session, so a mode file can define its mode, its commands
    ;; and its hooks in the registry the session owns.  The registry is empty when
    ;; no installer is given, which is what keeps a test's registry exactly what
    ;; the test put in it -- and why the shipped modes are a program's choice and
    ;; not a session default.
    (when install-modes
      (check-procedure 'make-session 'install-modes install-modes)
      (install-modes session))
    ;; User mode files in the configuration directory are loaded next (ADR-106),
    ;; after the program's installer and before the configuration's rows are
    ;; applied, so a user file can define a mode the `modes` row names and a `ui`
    ;; preset the `ui-preset` row names.  A bad file is a finding in *Messages*
    ;; and the start-up continues.
    (append-messages! session (session-load-mode-directory! session))
    ;; The configuration's `ui-preset' row, applied as a base layer under the
    ;; rows the file wrote itself: a row the file named wins, and the preset fills
    ;; in the rest.  It runs after the modes are installed because a mode file can
    ;; define a preset of its own, and before anything is published because the
    ;; keymap, the faces and the layout are seeded from the settings below.
    (apply-configured-ui-preset! session)
    ;; The modes the configuration names are enabled now, before the keymap the
    ;; host is first sent, so a session starts routing the keys the file asked
    ;; for instead of publishing a second snapshot a moment later.  A name the
    ;; core does not have is left in *Messages* and does not stop the start-up: a
    ;; mode file that is missing is a finding, not a crash.
    (append-messages! session
                      (apply-configured-modes! session (%session-config session)))
    ;; ADR-109: the configuration's `auto-rules' row is read once here, so a page
    ;; that commits has rules to match against.  A row that is not a rule, and a
    ;; rule naming a mode this core lacks, are findings in *Messages* and stop
    ;; nothing -- the same rule the `modes' row above follows.
    (append-messages! session
                      (apply-configured-auto-rules!
                       session (%session-config session)))
    ;; The host is handed the compiled keymap once, right after the handshake;
    ;; the session records that value so a later focus or mode change only sends
    ;; when the map really differs.  A session with no `#:send' still records the
    ;; value; it is what the next `session-publish-keymap!' compares against.
    (%set-session-keymap-sent! session (session-keymap-snapshot session))
    ;; The faces are the second write after the handshake, for the same reason.
    ;; Recording the value here is what makes the first `reload-config' after a
    ;; start with an unchanged file send nothing, instead of a second copy of the
    ;; sheet the handshake already carried.
    (%set-session-faces-sent! session (session-faces-message session))
    ;; The layout travels with the sheet: the window needs to know which
    ;; arrangement the faces style before it draws them.
    (%set-session-layout-sent! session (session-layout-message session))
    ;; The mode line is the third write after the handshake, for the same reason:
    ;; the window draws a row from the first moment it is on screen, and recording
    ;; it here is what keeps the first event after the handshake from repeating it.
    (%set-session-mode-line-sent! session (session-mode-line-message session))
    session))

;; ====== What the configuration asks to be enabled (M3-08, ADR-106) ======

;; The mode names the configuration's `modes' row names, in row order, with
;; repeats dropped.  The reader stores a string-list as strings; a symbol written
;; by a caller of this module is accepted too, as `enable-mode' accepts either.
(define (configured-mode-names config)
  (delete-duplicates
   (filter-map (lambda (name)
                 (cond
                   [(symbol? name) name]
                   [(string? name) (string->symbol name)]
                   [else #f]))
               (or (config-value config 'modes) '()))))

;; A snapshot of the registries a user mode file can define into: modes,
;; commands, hooks (with their handler lists), UI presets and faces.  A file
;; that raises is rolled back to this state so a partial definition does not
;; block the fixed file on the next reload.
(define (snapshot-mode-registries session)
  (list (mode-registry-snapshot (session-modes session))
        (command-registry-snapshot (session-registry session))
        (hook-registry-snapshot (session-hooks session))
        (ui-preset-registry-snapshot (session-ui-presets session))
        (face-registry-snapshot (session-faces session))))

(define (restore-mode-registries! session snapshot)
  (restore-mode-registry! (session-modes session) (list-ref snapshot 0))
  (restore-command-registry! (session-registry session) (list-ref snapshot 1))
  (restore-hook-registry! (session-hooks session) (list-ref snapshot 2))
  (restore-ui-preset-registry! (session-ui-presets session) (list-ref snapshot 3))
  (restore-face-registry! (session-faces session) (list-ref snapshot 4))
  session)

;; Load any new user mode files from the session's mode directory.  The loader
;; answers the canonical paths it has loaded and its findings; the session keeps
;; the paths for the next reload and the caller writes the findings where they
;; belong (*Messages* at start-up, the reload's report on a reload).
(define (session-load-mode-directory! session)
  (let ((directory (%session-mode-directory session)))
    (if (not (string? directory))
      '()
      (call-with-values
       (lambda ()
         (load-mode-directory
          session directory (%session-mode-files session)
          #:snapshot (lambda () (snapshot-mode-registries session))
          #:restore! (lambda (snapshot)
                       (restore-mode-registries! session snapshot))))
       (lambda (loaded findings)
         (%set-session-mode-files! session loaded)
         findings)))))

;; Apply the configuration's `modes' row to every open buffer.  At start-up
;; this is the start buffer alone; on a reload it is all of them (ADR-106).
;;
;; A mode the row names and the registry lacks is one message, not a refusal.
;; A mode the row stopped naming is disabled on the buffers that still have it,
;; while a mode the user turned on by hand -- one the row never managed -- stays
;; on.  Enabling through the row is the person's instruction, so capabilities are
;; granted without a question (M7-06, R-3).  A callback that fails is reported as
;; one row and does not stop the other modes or the rest of the reload.
;;
;; Answers the finding and failure rows, in the order they happened; the caller
;; appends them to *Messages* or to the reload's report.
(define (apply-configured-modes! session config)
  (let* ((registry (%session-modes session))
         (desired (configured-mode-names config))
         (previous (%session-configured-modes session))
         (buffers (or (session-buffers session) '()))
         (rows '())
         (managed '())
         (kept '()))
    (define (note! row)
      (set! rows (append rows (list row))))
    (define (change-mode! buffer name action thunk)
      (catch #t
             (lambda () (thunk) #t)
             (lambda (key . arguments)
               (if (eq? key 'ipc-error)
                 (apply throw key arguments)
                 (begin
                   (note! (format #f
                                  "could not ~a the mode ~a on ~a: ~a"
                                  action
                                  name
                                  (buffer-id buffer)
                                  (exception-sentence key arguments)))
                   #f)))))
    ;; Turn off configured modes the row no longer names, where the buffer still
    ;; has them.  Manual modes are not in `previous`, so they stay on.  A disable
    ;; whose callback failed keeps its name managed, so the next reload tries
    ;; again instead of forgetting a mode that is still on.
    (for-each
     (lambda (name)
       (unless (memq name desired)
         (when (mode-registry-ref registry name)
           (for-each
            (lambda (buffer)
              (when (memq name (buffer-modes buffer))
                (unless (change-mode! buffer name "disable"
                                      (lambda ()
                                        (disable-mode session name #:buffer buffer)))
                  (unless (memq name kept)
                    (set! kept (append kept (list name)))))))
            buffers))))
     previous)
    ;; Enable every desired mode that a buffer does not already have.  Validate
    ;; the name once, so an unknown mode is one finding and not one per buffer.
    (for-each
     (lambda (name)
       (let ((mode (mode-registry-ref registry name)))
         (if (not mode)
           (note! (format #f
                          "the configuration enables the mode ~a, and this core has ~s"
                          name
                          (map mode-name (mode-registry-modes registry))))
           (begin
             (set! managed (append managed (list name)))
             (for-each
              (lambda (buffer)
                (unless (memq name (buffer-modes buffer))
                  ;; The configuration is the person's own instruction, so its
                  ;; mode rows are granted without a question (M7-06, R-3).
                  (change-mode! buffer name "enable"
                                (lambda ()
                                  (enable-mode session name
                                               #:buffer buffer
                                               #:grant #t)))))
              buffers)))))
     desired)
    (%set-session-configured-modes! session
                                    (delete-duplicates (append managed kept)))
    rows))

;; ====== Auto-rules: the modes a site turns on (ADR-109) ======
;;
;; A rule is a pattern and the modes it enables there: a host covers that host
;; and its subdomains, an absolute URL prefix covers everything under it.  The
;; rules come from two places -- the configuration's `auto-rules' row, and the
;; rules `auto-rule-add' puts in this session -- and `(anansi auto-rule)' is
;; where a row is parsed, validated and matched, with no session anywhere near
;; it.
;;
;; What the session owns is the applying.  When a page commits, the modes the
;; matching rules name are enabled on its buffer, and the modes a rule turned on
;; that no rule wants any more are turned off again.  A mode the *person*
;; turned on by hand is never turned off: the buffer variable below records the
;; modes auto-rules enabled, and only those are ever disabled.  That is the
;; difference between a rule and a mode the user enabled once, and it is why the
;; record is a buffer variable and not a recomputation.

;; The buffer variable that records the mode names auto-rules enabled on a
;; buffer.  It is the session's state, as the zoom factor is, and it lives in
;; the buffer's variables for the same reason: a buffer is where the state of a
;; page belongs, and a buffer that is closed takes it along.
(define %auto-rule-variable 'auto-rule-modes)

(define (buffer-auto-rule-modes buffer)
  "Return the mode names auto-rules enabled on @var{buffer}, in enable order.

@code{'()} for a buffer no rule has enabled anything on.  It is what tells a mode
a rule turned on -- which a page that matches no rule turns off again -- from a
mode the person enabled by hand, which no rule ever turns off."
  (or (buffer-variable buffer %auto-rule-variable) '()))

;; The whole variable list is replaced, as `set-buffer-variables!' requires: one
;; writer per state, and nothing has to know whether the old list was shared.
(define (set-buffer-auto-rule-modes! buffer names)
  (set-buffer-variables!
   buffer
   (cons (cons %auto-rule-variable names)
         (filter (lambda (entry) (not (eq? (car entry) %auto-rule-variable)))
                 (buffer-variables buffer))))
  buffer)

(define (session-auto-rules session)
  "Return the auto-rules in force in @var{session}, in the order they were added.

The configuration's @code{auto-rules} row first, then the rules a command added
to this session, as `(anansi auto-rule)' rules.  The list is a value: reading it
changes nothing, and `apply-auto-rules!' is what acts on it.  A session on the
key table's defaults has none, which is why a page matches nothing until a rule
names it."
  (append (%session-configured-auto-rules session)
          (%session-auto-rules session)))

;; The mode names of RULES this session has no mode for, as finding sentences.
;; A rule that names a mode the registry lacks would enable nothing, so it is
;; named rather than left to look like a rule that fired and did nothing.
(define (auto-rule-unknown-modes session rules)
  (let ((registry (%session-modes session)))
    (filter-map
     (lambda (rule)
       (let ((unknown (filter (lambda (name)
                                (not (mode-registry-ref registry name)))
                              (auto-rule-modes rule))))
         (and (pair? unknown)
           (format #f
                   "the auto-rule ~a names ~a, and this core has ~s"
                   (auto-rule-row rule)
                   (string-join (map symbol->string unknown) ", ")
                   (map mode-name (mode-registry-modes registry))))))
     rules)))

(define (apply-auto-rules! session buffer)
  "Enable the modes @var{session}'s auto-rules ask for on @var{buffer}'s page.

This is the whole of what a rule does, and it is called when a page commits, when
a reload changes the rules and by the two commands that edit them.  The rules
that match the buffer's URL name the modes the page should have: the ones the
buffer does not have yet are enabled (the rule is the person's instruction, so
their capabilities are granted rather than asked about), and the modes a rule
turned on for a page that no longer matches are disabled.  A mode the person
enabled by hand stays on, because only the names in the buffer's
@code{auto-rule-modes} variable are ever turned off.

A rule whose mode name this session does not have enables nothing, and a mode
callback that fails is a row rather than a refusal; answers those rows, oldest
first, and writes no echo of its own.

@example
(apply-auto-rules! session session-buffer)
@end example"
  (let* ((registry (%session-modes session))
         (rules (session-auto-rules session))
         (url (buffer-url buffer))
         (wanted (filter (lambda (name) (mode-registry-ref registry name))
                         (auto-rule-mode-names rules url)))
         (previous (buffer-auto-rule-modes buffer))
         (rows '())
         (kept '()))
    (define (note! row)
      (set! rows (append rows (list row))))
    ;; One mode change, answering #t when it happened.  A callback that fails is
    ;; one row and stops nothing else: the rule the configuration's `modes' row
    ;; follows, because a broken mode callback is not a reason to leave the rest
    ;; of the page unruled.
    (define (change! name action thunk)
      (catch #t
             (lambda () (thunk) #t)
             (lambda (key . arguments)
               (if (eq? key 'ipc-error)
                 (apply throw key arguments)
                 (begin
                   (note! (format #f "could not ~a the mode ~a on ~a: ~a"
                                  action
                                  name
                                  (buffer-id buffer)
                                  (exception-sentence key arguments)))
                   #f)))))
    ;; A mode a rule turned on that no rule wants here any more.  A disable that
    ;; fails keeps the name managed, so the next page tries again instead of
    ;; forgetting a mode that is still on.
    (for-each
     (lambda (name)
       (unless (memq name wanted)
         (when (and (memq name (buffer-modes buffer))
                 (mode-registry-ref registry name))
           (unless (change! name "disable"
                            (lambda ()
                              (disable-mode session name #:buffer buffer)))
             (set! kept (append kept (list name)))))))
     previous)
    ;; A mode a rule wants that the buffer does not have.  A mode the person
    ;; already turned on is left where it is and is not recorded as the rule's:
    ;; a page that stops matching must not take the person's own mode away.
    (let* ((still (filter (lambda (name)
                            (and (memq name wanted)
                              (memq name (buffer-modes buffer))))
                          previous))
           (enabled
            (filter-map
             (lambda (name)
               (and (not (memq name (buffer-modes buffer)))
                 ;; The configuration and a command are the person's own
                 ;; instruction, so a rule's modes are granted without a
                 ;; question (M7-06, R-3).
                 (change! name "enable"
                          (lambda ()
                            (enable-mode session name
                                         #:buffer buffer
                                         #:grant #t)))
                 name))
             wanted)))
      (set-buffer-auto-rule-modes!
       buffer
       (delete-duplicates (append kept still enabled) eq?)))
    rows))

(define (apply-configured-auto-rules! session config)
  "Read the configuration's `auto-rules' row and re-apply it to every buffer.

Answers the finding rows: a row that is not a rule, a rule that names a mode this
session does not have, and any row a mode change raised.  Every buffer the
session shows is re-armed, so a reload that added a rule turns its modes on
without a navigation and a reload that dropped one takes its modes away again --
the same rule `reload-config' applies the `modes' row by.

@example
(apply-configured-auto-rules! session (session-config session))
@end example"
  (call-with-values
    (lambda () (auto-rules-from-rows (config-value config 'auto-rules)))
    (lambda (rules findings)
      (%set-session-configured-auto-rules! session rules)
      (let ((rows (append findings (auto-rule-unknown-modes session rules))))
        (for-each (lambda (buffer)
                    (set! rows (append rows (apply-auto-rules! session buffer))))
                  (session-buffers session))
        rows))))

;; ====== Installing a configuration, and the UI presets that bundle one ======

;; Make CONFIG the session's settings and publish what the window draws from them.
;;
;; One writer for the settings a config file owns, so a reload and a preset
;; switch cannot disagree about which rows reach the session or which messages the
;; window is sent: a reload calls this with the file's config, the `ui-preset'
;; command calls it with the settings in force with a preset overlaid.  It does
;; not touch `config-file' -- a reload names the file it read, a preset names none.
(define (session-install-config! session config)
  "Make @var{config} @var{session}'s settings and publish what changed.

The key scheme, the idle policy, the new-tab policy, the theme and the
appearance rows are written in one step.  The faces and the layout follow the
rows that describe them: a changed appearance rebuilds the sheet from the default
faces with the new glass, blur, opacity, accent and interface, and a changed
strip row alone is a new layout message.  The keymap, the policy, the faces and
the layout are then published, each comparing what it would send against what it
sent, so a config that changed nothing the window draws sends nothing.

Answers the policy-bundle sections the change touched, as a list of symbols
(@code{keys}, @code{chrome}) -- what a reload's report names."
  (let* ((previous (%session-config session))
         (previous-scheme (%session-key-scheme session))
         (previous-which-key (config-value previous 'which-key))
         (previous-which-key-delay (config-value previous 'which-key-delay))
         (previous-which-key-max-chars (config-value previous 'which-key-max-chars))
         (previous-which-key-max-rows (config-value previous 'which-key-max-rows))
         (previous-which-key-max-lines (config-value previous 'which-key-max-lines))
         (previous-theme (%session-theme session))
         (previous-interface (config-value previous 'interface))
         (previous-appearance
          (map (lambda (name) (config-value previous name))
               '(frosted-glass blur chrome-opacity accent-color ui-scale)))
         (scheme (config-value config 'key-scheme))
         (which-key (config-value config 'which-key))
         (which-key-delay (config-value config 'which-key-delay))
         (which-key-max-chars (config-value config 'which-key-max-chars))
         (which-key-max-rows (config-value config 'which-key-max-rows))
         (which-key-max-lines (config-value config 'which-key-max-lines))
         (idle (config-value config 'tab-unload-idle))
         (policy (config-value config 'open-new-tab-policy))
         (split (config-value config 'split-buffer))
         (theme (config-value config 'theme))
         (interface (config-value config 'interface))
         (appearance
          (map (lambda (name) (config-value config name))
               '(frosted-glass blur chrome-opacity accent-color ui-scale))))
    (%set-session-key-scheme! session scheme)
    (%set-session-idle-seconds! session (if (eq? idle 'off) #f idle))
    (%set-session-open-new-tab-policy! session policy)
    (%set-session-split-buffer! session split)
    (%set-session-theme! session theme)
    (%set-session-config! session config)
    (if (or (not (eq? previous-interface interface))
          (not (equal? previous-appearance appearance)))
      (apply-session-appearance! session config)
      (%set-session-layout! session (layout-message-for config)))
    (session-publish-keymap! session)
    ;; The bundle's intercept rules are the blocklist's, and a reload or a preset
    ;; can change the config they compile from (M6-01).  A session with no window
    ;; has nobody to tell.
    (when (%session-send session)
      (session-publish-policy-if-changed! session))
    ;; A theme row that changed is a new stylesheet for the window; one that did
    ;; not sends nothing, because the message is compared before it is sent.
    (session-publish-faces! session)
    (session-publish-layout! session)
    (append
     (if (and (eq? previous-scheme scheme)
           (eq? previous-which-key which-key)
           (= previous-which-key-delay which-key-delay)
           (= previous-which-key-max-chars which-key-max-chars)
           (= previous-which-key-max-rows which-key-max-rows)
           (= previous-which-key-max-lines which-key-max-lines))
       '()
       '(keys))
     (if (and (eq? previous-theme theme)
           (eq? previous-interface interface)
           (equal? previous-appearance appearance)
           (equal? (layout-message-for previous) (layout-message-for config)))
       '()
       '(chrome)))))

;; The UI presets: a name, a docstring and a short alist of the chrome's rows
;; (`(anansi preset)').  A preset is a base layer of ordinary settings, so a
;; person can name one and still override a row, and the chrome learns no second
;; way to be configured.
(define (session-ui-presets session)
  "Return @var{session}'s UI-preset registry.

A session owns it as it owns the mode registry: the shipped presets start in
it, a mode file may add one, and a test builds a session with exactly the presets
it defined."
  (%session-ui-presets session))

;; The settings a preset is overlaid on: the session's own config, or the table's
;; defaults for a session that started without a file.
(define (session-preset-base session)
  (or (%session-config session) (load-config-file #f)))

;; Whether every row PRESET sets is the value SESSION has now.
(define (ui-preset-current? session preset)
  "Answer whether every row @var{preset} sets is the value @var{session} has now."
  (let ((config (session-preset-base session)))
    (every (lambda (entry)
             (equal? (config-value config (car entry)) (cdr entry)))
           (ui-preset-rows preset))))

(define (apply-ui-preset-underlay session config)
  "Return @var{config} with the `ui-preset' row it names applied as a base layer.

The preset's rows fill in what @var{config} did not name and the rows the file
wrote win, which is how a file says `ui-preset chrome' and still names a strip
width of its own.  A name the session has no preset for appends a message and
answers @var{config} as it was: the row is data a person typed, so an unknown name
is a message and not a refusal, as an unknown mode name is.  A configuration that
names no preset -- or the default `custom' -- is answered unchanged."
  (let* ((named (and config (config-value config 'ui-preset)))
         (name (and (symbol? named) (not (eq? named 'custom)) named)))
    (if name
      (let ((preset (ui-preset-ref (%session-ui-presets session) name)))
        (if preset
          (config-overlay config (ui-preset-rows preset) #:replace? #f)
          (begin
            (append-messages!
             session
             (list (format #f
                           "the configuration names the ui preset ~a, and this session has ~s"
                           name
                           (ui-preset-names (%session-ui-presets session)))))
            config)))
      config)))

(define (apply-configured-ui-preset! session)
  "Apply the `ui-preset' row @var{session}'s configuration names, if it names one.

Runs once, while the session is being built.  The preset's rows are a base layer
under the rows the file wrote: a row the file named wins, and the preset fills in
the rest, which is how a file says `ui-preset chrome' and still names a strip
width of its own.  A name the session has no preset for is a message and not a
refusal, the way an unknown mode name is: the row is data a person typed."
  (let* ((config (%session-config session))
         (applied (apply-ui-preset-underlay session config)))
    (unless (eq? applied config)
      (%set-session-config! session applied)
      (%set-session-key-scheme! session (config-value applied 'key-scheme))
      (%set-session-idle-seconds!
       session (let ((idle (config-value applied 'tab-unload-idle)))
                 (if (eq? idle 'off) #f idle)))
      (%set-session-open-new-tab-policy!
       session (config-value applied 'open-new-tab-policy))
      (%set-session-split-buffer! session (config-value applied 'split-buffer))
      (%set-session-theme! session (config-value applied 'theme))
      (apply-session-appearance! session applied)))
  session)

(define (ui-preset-apply! session name)
  "Apply the UI preset @var{name} to @var{session} now and return the preset.

This is what the `ui-preset' command runs.  The preset's rows are overlaid on the
settings in force -- here the preset wins, because choosing it is the
instruction -- and the keymap, the faces, the layout and the policy are rebuilt
and published the way a reload publishes them.  Everything else the session holds
-- its buffers, tabs, visit tree and an open prompt -- stays, and the settings
stay until the next reload or preset, which is what makes the switch reversible.
A name the session has no preset for is refused by name."
  (let ((preset (ui-preset-ref (%session-ui-presets session) name)))
    (unless preset
      (refuse-command 'ui-preset-apply!
                      "there is no ui preset named ~a; this session has ~s"
                      name
                      (ui-preset-names (%session-ui-presets session))))
    (let ((config (config-overlay (session-preset-base session)
                                  (ui-preset-rows preset))))
      (session-install-config! session config)
      (session-say! session
                    (format #f "ui preset: ~a (~a)"
                            (ui-preset-name preset)
                            (ui-preset-rows-text preset)))
      preset)))

;; One prompt row for PRESET: its name, the rows it sets, and whether it is the
;; shape already in force.
(define (ui-preset-row session preset)
  (make-prompt-row
   #:id (symbol->string (ui-preset-name preset))
   #:title (symbol->string (ui-preset-name preset))
   #:detail (ui-preset-rows-text preset)
   #:annotation (if (ui-preset-current? session preset) "current" "")
   #:preview (ui-preset-documentation preset)
   #:action (lambda (row)
              (ui-preset-apply! session (ui-preset-name preset)))))

;; The rows the `ui-preset' prompt offers.
;;
;; The presets that are not in force come first and the current one last, so
;; Return on an empty query chooses the next shape instead of the one already
;; applied: `M-x ui-preset' and Return flips between two presets without reading
;; the list.
(define (ui-preset-rows-for session)
  (let* ((presets (ui-preset-list (%session-ui-presets session)))
         (current (filter (lambda (preset) (ui-preset-current? session preset)) presets))
         (others (filter (lambda (preset) (not (ui-preset-current? session preset))) presets)))
    (map (lambda (preset) (ui-preset-row session preset))
         (append others current))))

(define (ui-preset session)
  "Choose a UI preset -- Emacs-shaped, Chrome-shaped, modal or a mode's own -- and apply it now.

This is the `ui-preset' command.  It opens one prompt listing the presets the
session has, each with the rows it would set, the one in force marked
@code{current} and last, and a preview of what the preset is for.  Choosing one
applies its settings at once: the keys, the interface, the tab strip, which-key
and the glass change without a restart and without editing the configuration, and
everything the session holds stays where it was.  The preset's rows win over the
settings in force until the next reload or preset, so choosing another one is all
it takes to switch back.

@example
(ui-preset session)
@end example"
  (show-command-prompt!
   session "UI preset"
   'preset
   (lambda (query) (ui-preset-rows-for session))
   #:limit 12))

;; ====== Privacy: permissions and certificate exceptions (M5) ======

;; The store the session reads decisions from.  It is the value `make-session`
;; was handed, or an empty one; reading it does not touch a file.  A command that
;; needs the file calls `session-privacy-for-writing` first, which is the one
;; place that reads it.
(define (session-privacy session)
  "Return the privacy store SESSION owns.

The store is the value the session was made with, or an empty one.  Reading it
does not read a file; `session-privacy-for-writing` loads the session's privacy
file once before a decision is changed.

@example
(session-privacy session)
@end example"
  (%session-privacy session))

(define (session-privacy-path session)
  "Return the privacy file SESSION reads and writes, or @code{#f} when it has none."
  (%session-privacy-file session))

(define (session-privacy-for-writing session)
  "Return SESSION's privacy store, loading its file once if it has one.

A missing file is the first run of a browser and is not an error.  A file this
build cannot read leaves the store empty and writes one sentence into *Messages*;
the bad file is not overwritten until a decision changes, exactly as a torn
bookmarks file is left alone.  A session with no file keeps its store in memory
and never touches the disk."
  (unless (%session-privacy-loaded? session)
    (when (%session-privacy-file session)
      (%set-session-privacy!
       session
       (load-privacy-file
        (%session-privacy-file session)
        #:on-torn (lambda (message)
                    (append-messages! session (list message))
                    #t))))
    (%set-session-privacy-loaded?! session #t))
  (%session-privacy session))

(define (session-save-privacy! session)
  "Write SESSION's privacy store to its file, if it has one, and return the store.

A session with no privacy file keeps the store in memory: a test and a session
that has not met its data directory must not create one merely by deciding
something.  The write is atomic and the file is mode 0600."
  (let ((path (%session-privacy-file session)))
    (when path
      (write-privacy-file! path (%session-privacy session))))
  (%session-privacy session))

;; Say one sentence in both places a person reads it: *Messages* keeps it, and
;; the echo area shows it once.  The download commands use the same pair of
;; writes; this is the small helper the privacy commands share.
(define (session-say! session text)
  (append-messages! session (list text))
  (%set-session-echo! session (append (%session-echo session) (list text)))
  text)

;; The origin of the focused page, or #f when it has none (a start page, an
;; internal page, or a buffer with no URL).  Every permission command starts
;; here, because a permission is for one origin and there is no origin to ask
;; about on a page that is not on the web.
(define (session-page-origin session)
  (let ((buffer (session-buffer session)))
    (and buffer (url-origin (buffer-url buffer)))))

(define (session-require-page-origin procedure session)
  (or (session-page-origin session)
    (refuse-command procedure
                    "the focused buffer is not on an http or https page")))

(define (session-require-https-origin procedure session)
  (let ((origin (session-require-page-origin procedure session)))
    (unless (string-prefix? "https://" origin)
      (refuse-command procedure
                      "certificate exceptions are for https pages, and this page is ~a"
                      origin))
    origin))

(define (session-permission-grant! session origin kind duration)
  "Record a grant of KIND for ORIGIN with DURATION and return the permission.

ORIGIN is canonicalised by `(anansi privacy)`.  `always` is written to the
session's privacy file when it has one; `once` and `session` stay in memory, and
`once` is consumed by `permission-answer!` when the page asks again.  A page's
request reaches this store through `session-permission-request!` (M6-01c)."
  (let ((permission (permission-grant! (session-privacy-for-writing session)
                                       origin kind duration)))
    (session-save-privacy! session)
    (session-say! session
                  (format #f "~a allowed for ~a (~a)"
                          (symbol->string kind) origin duration))
    permission))

(define (session-permission-deny! session origin kind duration)
  "Deny KIND for ORIGIN with DURATION, save the store, and return the permission."
  (let ((permission (permission-deny! (session-privacy-for-writing session)
                                      origin kind duration)))
    (session-save-privacy! session)
    (session-say! session
                  (format #f "~a denied for ~a (~a)"
                          (symbol->string kind) origin duration))
    permission))

(define (session-permission-revoke! session origin kind)
  "Revoke the decision for KIND at ORIGIN, save the store, and answer whether one was there."
  (let ((revoked? (permission-revoke! (session-privacy-for-writing session)
                                      origin kind)))
    (session-save-privacy! session)
    (session-say! session
                  (if revoked?
                    (format #f "revoked the ~a decision for ~a" kind origin)
                    (format #f "no ~a decision for ~a" kind origin)))
    revoked?))

(define (session-certificate-exception-add! session origin expires-at)
  "Record ORIGIN's certificate exception until EXPIRES-AT and return the exception.

EXPIRES-AT is a whole number of seconds since the epoch and must be after the
current second.  ORIGIN must be https; there is no global bypass.  The engine
adapter does not yet ask this store, so the exception is policy recorded for the
bridge rather than a certificate Chromium has already accepted."
  (unless (and (integer? expires-at) (> expires-at (current-time)))
    (refuse-command
     'session-certificate-exception-add!
     "a certificate exception must expire in the future, and ~a is not after ~a"
     expires-at
     (current-time)))
  (let ((exception (certificate-exception-add! (session-privacy-for-writing session)
                                               origin expires-at)))
    (session-save-privacy! session)
    (session-say! session
                  (format #f "certificate exception for ~a until ~a (engine bridge pending)"
                          origin expires-at))
    exception))

(define (session-certificate-exception-remove! session origin)
  "Remove ORIGIN's certificate exception, save the store, and answer whether one was there."
  (let ((removed? (certificate-exception-remove!
                   (session-privacy-for-writing session) origin)))
    (session-save-privacy! session)
    (session-say! session
                  (if removed?
                    (format #f "removed the certificate exception for ~a" origin)
                    (format #f "no certificate exception for ~a" origin)))
    removed?))

;; One prompt row per answer a person can choose.  The verdict and duration are
;; data, so the six rows and the action they run cannot drift apart.
(define %permission-choices
  '(("allow-once" "Allow once" "this request only" allow once)
    ("allow-session" "Allow for this session" "until anansi quits" allow session)
    ("allow-always" "Always allow" "saved in the privacy file" allow always)
    ("deny-once" "Deny once" "this request only" deny once)
    ("deny-session" "Deny for this session" "until anansi quits" deny session)
    ("deny-always" "Always deny" "saved in the privacy file" deny always)))

(define* (permission-duration-prompt session origin kind #:key (view #f))
  "Ask how long a decision for KIND at ORIGIN lasts.

With VIEW, the prompt belongs to a page's permission request: the six answers
are offered without the revoke row, and the chosen verdict goes back to that
view as `view.permission-decision`.  With no VIEW, `permission-decision` opened
the prompt for the focused page, so the revoke row stays and the answer goes
to the focused view as `view.command permission`."
  (show-command-prompt!
   session
   (format #f "~a permission for ~a" kind origin)
   'permission
   (lambda (query)
     (append
      (map (lambda (entry)
             (make-prompt-row
              #:id (list-ref entry 0)
              #:title (list-ref entry 1)
              #:detail (list-ref entry 2)
              #:action (lambda (row)
                         (session-permission-choose!
                          session origin kind
                          (list-ref entry 3)
                          (list-ref entry 4)
                          #:view view))))
           %permission-choices)
      (if view
        '()
        (list (make-prompt-row
               #:id "revoke"
               #:title "Revoke this decision"
               #:detail "remove every answer for this origin and kind"
               #:action (lambda (row)
                          (session-permission-revoke! session origin kind)))))))))

(define* (session-permission-choose! session origin kind verdict duration
                                     #:key (view #f))
  "Apply VERDICT for KIND at ORIGIN with DURATION and return the decision.

The prompt's six rows call this one procedure, so a command cannot grant while
the model says deny, or forget to save.  With VIEW the decision answers that
page's request and is sent as `view.permission-decision`; with no VIEW it is
offered to the focused page's engine as `view.command permission`.  The record
is saved either way, so an engine that cannot apply one costs a person the
sentence and not the decision (M6-01)."
  (let* ((canonical (or (url-origin origin) origin))
         (permission (if (eq? verdict 'allow)
                       (session-permission-grant! session origin kind duration)
                       (session-permission-deny! session origin kind duration))))
    (if view
      (begin
        ;; Choosing a row answers the request: clear the waiting marker before
        ;; the prompt closes so closing it does not send a second, denying
        ;; decision after this one.
        (let ((pending (%session-pending-permission session)))
          (when (and pending
                  (equal? (list-ref pending 1) view)
                  (equal? (list-ref pending 2) canonical)
                  (eq? (list-ref pending 3) kind))
            (%set-session-pending-permission! session #f)))
        (session-permission-deliver! session view canonical kind verdict))
      (session-permission-applied! session origin kind verdict))
    permission))

;; ====== the engine capability matrix's named refusals (M6-01) ======

;; Three engine operations have no adapter in this build: an inspector, an
;; accessibility export and a permission handler.  The engine capability matrix asks for each
;; row
;; to be implemented or to fail with a reason and a test, so each has a command.
;; The command asks the host, the host asks the engine, and an engine without the
;; capability answers capability-missing with the capability's own name; the
;; sentence reaches the echo area instead of a key that silently does nothing.
(define %devtools-command "devtools")
(define %accessibility-tree-command "accessibility-tree")
(define %permission-command "permission")

;; Send one command to one view and answer whatever the host answered.  A closed
;; socket is the host leaving and is re-raised; every other refusal is the
;; command's own sentence, which is the same rule the clear and proxy paths use.
(define (session-view-command! session procedure view command arguments)
  (catch 'ipc-error
         (lambda ()
           (ask session
                %view-command
                (list (cons "view" view)
                      (cons "command" command)
                      (cons "arguments" arguments))))
         (lambda (key error)
           (if (eq? (ipc-error-kind error) 'closed)
             (throw key error)
             (refuse-command procedure "~a" (ipc-error-message error))))))

;; The sentence a permission refusal is reported with.  It is a definition rather
;; than an inline format string so the line the linter reads stays under the limit
;; the report itself does not care about.
(define (permission-refusal-sentence kind origin why)
  (format #f
          "the ~a decision for ~a is remembered, but this engine cannot apply it: ~a"
          kind
          origin
          why))

;; Offer a stored permission decision to the focused view's engine.  There is no
;; refusal when the engine has no permission handler: the decision is already
;; stored, and the sentence says so, because failing the command would suggest
;; the record was lost too.
(define (session-permission-applied! session origin kind verdict)
  (let* ((window (session-window session))
         (view (and window (window-view window)))
         ;; The store canonicalises its key; the engine must be given the same
         ;; origin, so a decision for `https://Example.ORG:443/page' reaches the
         ;; site it was made for.
         (canonical (or (url-origin origin) origin)))
    (when view
      (catch 'ipc-error
             (lambda ()
               (ask session
                    %view-command
                    (list (cons "view" view)
                          (cons "command" %permission-command)
                          (cons "arguments"
                                (list (cons "origin" canonical)
                                      (cons "kind" (symbol->string kind))
                                      (cons "verdict"
                                            (if (eq? verdict 'allow) "allow" "deny")))))))
             (lambda (key error)
               (if (eq? (ipc-error-kind error) 'closed)
                 (throw key error)
                 (session-say!
                  session
                  (permission-refusal-sentence kind canonical (ipc-error-message error)))))))))

;; Send one `view.permission-decision' to the host for the view that asked.
(define (session-permission-decide! session view origin kind verdict)
  (send-event! session 'command-error 'session-permission-decide!
               "view.permission-decision"
               (list (cons "event" "view.permission-decision")
                     (cons "view" view)
                     (cons "origin" origin)
                     (cons "kind" (symbol->string kind))
                     (cons "verdict"
                           (if (eq? verdict 'allow) "allow" "deny")))))

;; Send a page's permission decision, keeping the store's record when the host
;; is still there.  A closed socket is the host leaving and is re-raised; any
;; other transport refusal leaves the sentence in the echo area.
(define (session-permission-deliver! session view origin kind verdict)
  (catch 'ipc-error
         (lambda ()
           (session-permission-decide! session view origin kind verdict))
         (lambda (key error)
           (if (eq? (ipc-error-kind error) 'closed)
             (throw key error)
             (session-say!
              session
              (format #f
                      "the ~a decision for ~a is remembered, but the host could not be told: ~a"
                      kind origin (ipc-error-message error)))))))

;; Cancel the pending page permission prompt, if any, by denying the request.
;; Closing or replacing the prompt sends the denial; a session with no sender
;; ignores that command-error, because a test's quiet session has no host to
;; tell and the pending marker has still been cleared.
(define (session-cancel-pending-permission! session)
  (let ((pending (%session-pending-permission session)))
    (when pending
      (%set-session-pending-permission! session #f)
      (catch 'command-error
             (lambda ()
               (session-permission-decide! session
                                           (list-ref pending 1)
                                           (list-ref pending 2)
                                           (list-ref pending 3)
                                           'deny))
             (lambda (key . arguments) #f)))))

(define (session-permission-request! session view origin kind)
  "Answer a page's permission request for VIEW, ORIGIN and KIND (M6-01c).

ORIGIN is canonicalised by `(anansi privacy)' and KIND is checked against the
core's vocabulary before the store is consulted.  A stored `allow' or `deny' is
sent back to VIEW without opening a prompt, and a `once' decision is consumed by
that answer.  With no stored decision the six-answer duration prompt opens for
VIEW; the pending marker makes ESC or a replacing prompt send a denial so the
engine never keeps a callback nobody answers."
  (unless (and (string? view) (not (string-null? view)))
    (refuse-command 'session-permission-request!
                    "a permission request needs a view handle, not ~s" view))
  (unless (string? origin)
    (refuse-command 'session-permission-request!
                    "a permission request needs an origin, not ~s" origin))
  (let ((canonical (url-origin origin)))
    (unless canonical
      (refuse-command 'session-permission-request!
                      "~s is not an http or https origin a site can be asked about"
                      origin))
    (unless (string? kind)
      (refuse-command 'session-permission-request!
                      "a permission request needs a kind, not ~s" kind))
    (let ((symbol (string->symbol kind)))
      (unless (permission-kind? symbol)
        (refuse-command 'session-permission-request!
                        "a permission kind is one of ~s, not ~s"
                        (permission-kinds) kind))
      (let ((answer (permission-answer! (session-privacy-for-writing session)
                                        canonical symbol)))
        (if answer
          (begin
            (session-permission-deliver! session view canonical symbol answer)
            answer)
          (let ((prompt (permission-duration-prompt
                         session canonical symbol #:view view)))
            (%set-session-pending-permission! session
                                              (list prompt view canonical symbol))
            prompt))))))

(define (devtools session)
  "Open the focused page's inspector, or say why this engine has none.

This is the `devtools` command.  The engine either opens its inspector or refuses
by name: Chromium opens CEF's native DevTools window with `ShowDevTools` and
WebKit shows `WebKitWebInspector`; an adapter without the capability answers
capability-missing with `devtools` as the reason and that sentence is this
command's refusal.  A refusal a person can read is the engine capability matrix's rule; a key
that
does nothing would leave them unsure the key arrived.

@example
(devtools session)
@end example"
  (let ((view (session-page-view session 'devtools)))
    (session-view-command! session 'devtools view %devtools-command '())
    (session-say! session "opened the page's inspector")))

(define (accessibility-tree session)
  "Show the focused page's accessibility tree, or say why this engine has none.

This is the `accessibility-tree` command.  The answer is the engine's own export,
reported as its size, because the tree is the page's and the core does not
re-render it.  Both real engines export one: WebKit reads the page from the
session's AT-SPI bus (ADR-067) and Chromium from CEF's windowless accessibility
handler (ADR-081).  An engine that cannot -- the scripted double -- makes the
host answer capability-missing with `accessibility-tree` as the reason and the
command refuses with that sentence (the engine capability matrix).

@example
(accessibility-tree session)
@end example"
  (let* ((view (session-page-view session 'accessibility-tree))
         (answer (session-view-command! session
                                        'accessibility-tree
                                        view
                                        %accessibility-tree-command
                                        '()))
         (tree (and (list? answer) (assoc-ref answer "tree"))))
    (session-say!
     session
     (if (string? tree)
       (format #f "the page's accessibility tree is ~a characters" (string-length tree))
       "the page's accessibility tree is empty"))))

;; ====== The page tree (M7-03) ======

(define (session-page-tree session)
  "Return @var{session}'s pages as an @code{anansi-page-tree} datum.

This is the browser's page tree: one node per tab, in the strip's order, with
its parent, its title, its pin and lifecycle, whether it is expanded (it has a
parent in the strip, which is how the strip draws a child), its depth, and the
panes of its frame -- each pane's focus and scroll and the buffer it shows.

It is a value, not a file: `page-tree' writes it and `(anansi page-tree)' owns
the envelope.  The page's *content* tree is the engine's and is
`accessibility-tree'; this one is the core's, and a screen reader or a test can
walk it without a display.

@example
(car (session-page-tree session))
@result{} anansi-page-tree
@end example"
  (let* ((workspace (%session-workspace session))
         (tabs (workspace-tabs workspace))
         (ids (map tab-id tabs)))
    (define (pane-datum window)
      (let ((buffer (window-buffer window)))
        (list 'pane
              (list 'focus (window-focus? window))
              (list 'scroll (window-scroll window))
              (list 'buffer
                    (and buffer
                      (list 'id (buffer-id buffer))
                      (list 'url (buffer-url buffer))
                      (list 'title (buffer-title buffer))
                      (list 'engine (buffer-engine buffer))
                      (list 'load (buffer-load-state buffer)))))))
    (define (tab-datum tab)
      (let ((parent (tab-parent tab)))
        (list 'tab
              (list 'id (tab-id tab))
              (list 'parent parent)
              (list 'title (tab-title tab))
              (list 'pinned (tab-pinned? tab))
              (list 'lifecycle (tab-lifecycle tab))
              (list 'depth (workspace-tab-depth workspace tab))
              (list 'expanded (and parent #t))
              (cons 'panes
                    (map pane-datum (frame-windows (tab-frame tab)))))))
    (list 'anansi-page-tree
          (list 'version 1)
          (list 'active-tab (tab-id (workspace-active-tab workspace)))
          (cons 'tabs (map tab-datum tabs)))))

(define (page-tree session)
  "Write the browser's page tree to its page tree file and say where it went.

This is the `page-tree` command: every tab in the strip, its children, and each
pane's buffer, written atomically to the XDG state file
@code{$XDG_STATE_HOME/anansi/page-tree.scm} (mode 0600) as a versioned
@code{anansi-page-tree} file with a digest.  A machine that names neither state
directory nor home refuses by name.  `accessibility-tree' is the page's own
tree; this is the browser's.

@example
(page-tree session)
@end example"
  (let ((path (default-page-tree-file)))
    (unless path
      (refuse-session 'page-tree
                      "no page tree file is named and this machine has no XDG state directory"))
    (write-page-tree! path (session-page-tree session))
    (let ((count (length (workspace-tabs (%session-workspace session)))))
      (session-say! session
                    (format #f "wrote the page tree (~a tabs) to ~a" count path))
      path)))

(define (permission-decision session)
  "Ask for a permission on the focused page and remember the answer (M5).

This is the `permission-decision` command.  The first prompt chooses a permission
kind; the second chooses allow or deny and whether the answer lasts once, for the
session or always.  A non-http page refuses by name, because a permission is for
an origin and an internal page has none.

@example
(permission-decision session)
@end example"
  (let ((origin (session-require-page-origin 'permission-decision session)))
    (show-command-prompt!
     session
     (format #f "Permission for ~a" origin)
     'permission
     (lambda (query)
       (map (lambda (kind)
              (make-prompt-row
               #:id (symbol->string kind)
               #:title (symbol->string kind)
               #:detail "choose allow or deny"
               #:action (lambda (row)
                          (permission-duration-prompt session origin kind))))
            (permission-kinds))))))

(define (permission-rows session)
  "Return one prompt row per decision SESSION remembers, sorted by origin and kind."
  (map (lambda (permission)
         (make-prompt-row
          #:id (format #f "~a|~a"
                       (permission-origin permission)
                       (permission-kind permission))
          #:title (symbol->string (permission-kind permission))
          #:detail (permission-origin permission)
          #:annotation (format #f "~a ~a"
                               (permission-verdict permission)
                               (permission-duration permission))
          #:action (lambda (row) #t)))
       (permission-entries (session-privacy-for-writing session))))

(define (permissions session)
  "Show every permission SESSION remembers, sorted by origin and kind (M5).

This is the `permissions` command.  The rows are the store's own order, so two
runs of the command show the same list.  A session with no decisions says so in
one sentence instead of opening an empty prompt.

@example
(permissions session)
@end example"
  (let ((rows (permission-rows session)))
    (if (null? rows)
      (session-say! session "no permissions remembered")
      (show-command-prompt! session "Permissions" 'permission
                            (lambda (query) rows)))))

(define (permission-revoke session)
  "Choose a remembered permission and revoke it (M5).

This is the `permission-revoke` command.  Revoking is not the same as denying:
it removes the decision, so the next request asks again."
  (let ((rows (permission-rows session)))
    (if (null? rows)
      (session-say! session "no permissions to revoke")
      (show-command-prompt!
       session "Revoke a permission" 'permission
       (lambda (query)
         (map (lambda (permission)
                (make-prompt-row
                 #:id (format #f "~a|~a"
                              (permission-origin permission)
                              (permission-kind permission))
                 #:title (format #f "~a at ~a"
                                 (permission-kind permission)
                                 (permission-origin permission))
                 #:detail (format #f "~a ~a"
                                  (permission-verdict permission)
                                  (permission-duration permission))
                 #:action (lambda (row)
                            (session-permission-revoke!
                             session
                             (permission-origin permission)
                             (permission-kind permission)))))
              rows))))))

(define %certificate-durations
  '(("1-day" "1 day" 1) ("7-days" "7 days" 7)
    ("30-days" "30 days" 30) ("1-year" "1 year" 365)))

(define (certificate-duration-prompt session origin)
  (show-command-prompt!
   session
   (format #f "Certificate exception for ~a" origin)
   'certificate
   (lambda (query)
     (map (lambda (entry)
            (make-prompt-row
             #:id (list-ref entry 0)
             #:title (list-ref entry 1)
             #:detail "accept this origin's certificate for that long"
             #:action (lambda (row)
                        (session-certificate-exception-add!
                         session origin
                         (+ (current-time)
                            (* (list-ref entry 2) 86400))))))
          %certificate-durations))))

(define (certificate-exception-add session)
  "Accept the focused https page's certificate for a chosen number of days (M5).

This is the `certificate-exception-add` command.  The exception is bound to the
page's origin and expires; there is no global bypass, and http pages refuse by
name because they have no certificate to accept."
  (let ((origin (session-require-https-origin 'certificate-exception-add session)))
    (certificate-duration-prompt session origin)))

(define (certificate-exception-rows session)
  (map (lambda (exception)
         (make-prompt-row
          #:id (certificate-exception-origin exception)
          #:title (certificate-exception-origin exception)
          #:detail "accepted certificate"
          #:annotation (format #f "~a; expires at ~a"
                               (if (certificate-exception-valid?
                                    (session-privacy session)
                                    (certificate-exception-origin exception)
                                    (current-time))
                                 "active" "expired")
                               (certificate-exception-expiry exception))
          #:action (lambda (row) #t)))
       (certificate-exception-entries (session-privacy-for-writing session))))

(define (certificate-exceptions session)
  "Show every certificate exception SESSION remembers (M5).

This is the `certificate-exceptions` command.  A session with none says so in one
sentence."
  (let ((rows (certificate-exception-rows session)))
    (if (null? rows)
      (session-say! session "no certificate exceptions remembered")
      (show-command-prompt! session "Certificate exceptions" 'certificate
                            (lambda (query) rows)))))

(define (certificate-exception-remove session)
  "Choose a certificate exception and remove it (M5)."
  (let ((rows (certificate-exception-rows session)))
    (if (null? rows)
      (session-say! session "no certificate exceptions to remove")
      (show-command-prompt!
       session "Remove a certificate exception" 'certificate
       (lambda (query)
         (map (lambda (exception)
                (make-prompt-row
                 #:id (certificate-exception-origin exception)
                 #:title (certificate-exception-origin exception)
                 #:detail "remove this exception"
                 #:annotation (format #f "expires at ~a"
                                      (certificate-exception-expiry exception))
                 #:action (lambda (row)
                            (session-certificate-exception-remove!
                             session
                             (certificate-exception-origin exception)))))
              rows))))))

;; ====== Passwords: fill and save (M5-03) ======

;; The backend the session was made with, or #f.  The accessor is public because
;; a mode may want to know which store a command will ask; the secret is not.
(define (session-password-backend session)
  "Return the password backend SESSION asks, or @code{#f} when it has none.

The backend is a value the caller passed to @code{make-session}; this session
never reads the password store itself.  A mode can inspect the backend without
touching a credential.
"
  (%session-password-backend session))

(define (require-password-backend session procedure)
  (or (%session-password-backend session)
    (refuse-command
     procedure
     (string-append "no password backend is configured: "
                    "pass #:password-backend to make-session"))))

;; A backend refusal is a named sentence, turned into the command's own error so
;; the dispatcher can keep serving.  A missing `pass' is status 127 from the
;; runner and reaches here as the same kind.
(define (password-backend-call procedure thunk)
  (catch 'password-error
         thunk
         (lambda (key subroutine message arguments data)
           (refuse-command procedure "~a: the password store refused: ~a"
                           procedure
                           (apply format #f message arguments)))))

;; A page-script refusal is the page's, not the store's: `parse-form-extraction`
;; raises `password-error`, but wrapping it in `password-backend-call` would tell a
;; person the password store refused when the page had no form.
(define (password-form-call thunk)
  (catch 'password-error
         thunk
         (lambda (key subroutine message arguments data)
           (apply refuse-command subroutine message arguments))))

(define (password-credentials session procedure origin)
  (let* ((backend (require-password-backend session procedure))
         (list (password-backend-list backend)))
    (unless (procedure? list)
      (refuse-command procedure "the password backend ~a cannot list entries"
                      (password-backend-name backend)))
    (password-backend-call procedure (lambda () (list origin)))))

(define (session-page-view session procedure)
  (let* ((window (session-window session))
         (view (and window (window-view window))))
    (or view
      (refuse-command procedure "the focused window has no page view"))))

;; One page script.  A host that refuses evaluate is a command refusal; a closed
;; socket is the host leaving, and it is re-raised rather than reported as a
;; password failure.  PURPOSE names the script in the refusal sentence, so a
;; password run and a character insert each say which script the page could not
;; run.
(define* (session-evaluate! session procedure view script #:key (purpose "page"))
  (let ((answer
         (catch 'ipc-error
                (lambda ()
                  (ask session
                       %view-command
                       (list (cons "view" view)
                             (cons "command" "evaluate")
                             (cons "arguments" (list (cons "script" script))))))
                (lambda (key error)
                  (if (eq? (ipc-error-kind error) 'closed)
                    (throw key error)
                    (refuse-command procedure
                                    "the page could not run the ~a script: ~a"
                                    purpose
                                    (ipc-error-message error)))))))
    ;; The host answers `{"value": VALUE}', not VALUE: the evaluate command is
    ;; one member of `view.command', and every member's result is an object.
    (let ((value (and (list? answer) (assoc-ref answer "value"))))
      (unless (string? value)
        (refuse-command procedure
                        "the page answered the ~a script without a string: ~s"
                        purpose
                        answer))
      value)))

(define (password-row credential action)
  (make-prompt-row
   #:id (format #f "~a|~a" (credential-origin credential)
                (credential-username credential))
   #:title (credential-username credential)
   #:detail (credential-origin credential)
   #:annotation (credential-name credential)
   #:action action))

(define (session-password-fill! session credential)
  "Fill CREDENTIAL's login form in SESSION's focused page and return the result.

The form is found by the conservative selector in `(anansi password)'; the
username and secret travel into the page as JSON literals.  A page with no form,
and a host that cannot evaluate a script, are refusals by name.  The form is not
submitted: the person signs in.
"
  (unless (credential? credential)
    (refuse-command 'session-password-fill!
                    "a credential is expected here, not ~s" credential))
  (let ((origin (session-require-page-origin 'session-password-fill! session)))
    (unless (credential-same-origin? credential origin)
      (refuse-command 'session-password-fill!
                      "the credential ~a is for ~a, not ~a"
                      (credential-username credential)
                      (credential-origin credential)
                      origin))
    (let ((view (session-page-view session 'session-password-fill!)))
      (let ((result (session-evaluate! session 'session-password-fill! view
                                       (credential-fill-script credential)
                                       #:purpose "password")))
        (cond
          [(equal? result "filled")
           (session-say! session
                         (format #f "filled the login for ~a at ~a"
                                 (credential-username credential)
                                 (credential-origin credential)))
           credential]
          [(equal? result "no-login-form")
           (refuse-command 'session-password-fill!
                           "the page has no username and password form to fill")]
          [else
            (refuse-command 'session-password-fill!
                            "the page answered the fill script with ~s" result)])))))

(define (session-password-save! session)
  "Read the focused page's login form, save it through the backend, and return the credential.

The page is read with one evaluate; the two values are parsed as the JSON object
the script builds.  An empty or missing value is refused before the backend is
called, and the secret is never put in an echo row, a prompt row or a message.
"
  (let* ((origin (session-require-page-origin 'password-save session))
         (view (session-page-view session 'password-save))
         (backend (require-password-backend session 'password-save))
         (text (session-evaluate! session 'password-save view
                                  (credential-extract-script)
                                  #:purpose "password"))
         (pair (password-form-call (lambda () (parse-form-extraction text))))
         (credential (make-credential #:origin origin
                                      #:username (car pair)
                                      #:secret (cdr pair)))
         (save (password-backend-save backend)))
    (unless (procedure? save)
      (refuse-command 'password-save "the password backend ~a is read-only"
                      (password-backend-name backend)))
    (let ((saved (password-backend-call 'password-save
                                        (lambda () (save credential)))))
      (session-say! session
                    (format #f "saved the login for ~a at ~a"
                            (credential-username credential) origin))
      (or saved credential))))

(define (password-fill session)
  "Fill a saved login for the focused page (M5-03).

This is the `password-fill` command.  With one saved credential it fills it
immediately; with several it opens a prompt over their user names.  With none it
says so.  A missing backend, a locked store and a page without a login form are
refused by name.

@example
(password-fill session)
@end example"
  (let* ((origin (session-require-page-origin 'password-fill session))
         (credentials (password-credentials session 'password-fill origin)))
    (cond
      [(null? credentials)
       (session-say! session (format #f "no saved login for ~a" origin))]
      [(null? (cdr credentials))
       (session-password-fill! session (car credentials))]
      [else
        (show-command-prompt!
         session
         (format #f "Login for ~a" origin)
         'password
         (lambda (query)
           (map (lambda (credential)
                  (password-row
                   credential
                   (lambda (row) (session-password-fill! session credential))))
                credentials)))])))

(define (password-save session)
  "Save the focused page's login through the password backend (M5-03).

This is the `password-save` command.  It reads the username and password values
from the page's form and gives them to the backend.  An http page is allowed:
passwords belong to the site, and a password form on http is a page the person
chose to use.  The secret is not echoed.
"
  (session-password-save! session))

(define (password-list session)
  "Show the saved logins for the focused page (M5-03).

This is the `password-list` command.  The rows show the user name and the
backend's entry name, never the secret.  A locked store and a missing backend
are refused by name.
"
  (let* ((origin (session-require-page-origin 'password-list session))
         (credentials (password-credentials session 'password-list origin)))
    (if (null? credentials)
      (session-say! session (format #f "no saved login for ~a" origin))
      (show-command-prompt!
       session
       (format #f "Logins for ~a" origin)
       'password
       (lambda (query) (map (lambda (credential)
                              (password-row credential (lambda (row) #t)))
                            credentials))))))

;; ====== Element hints and headings (ADR-094) ======
;;
;; Nyxt's answer to "which link is that?": press one key, every link, button and
;; field the page is showing gets a short label drawn over it, and typing the
;; label follows it.  The page is asked for its elements with one `evaluate'
;; script (`(anansi hint)` owns the scripts, the label alphabet and the parsers),
;; the answers become ordinary prompt rows, and a chosen row runs one script that
;; clicks the element -- or, for `hint-new-tab', opens a link's address in a tab
;; of its own.  The labels are cleared when the prompt closes, whichever way it
;; closes, because a label that outlived its prompt would name an element no
;; command is waiting for.

;; One page query that answers JSON: the script is evaluated in VIEW and the text
;; it answers is handed to PARSE.  A refusal from the module that wrote the script
;; -- `hint-error', the way `(anansi password)' raises `password-error' -- becomes
;; the command's own refusal, so a page that answered something the core cannot
;; read is a sentence in the echo area and not a dead core.
(define (session-page-json session procedure view script parse purpose)
  (let ((text (session-evaluate! session procedure view script #:purpose purpose)))
    (catch 'hint-error
           (lambda () (parse text))
           (lambda (key subroutine message arguments data)
             (apply refuse-command subroutine message arguments)))))

;; The CSS class a hint label wears: the class of the session's `hint-label'
;; face, or the default class when a face redefinition has no class.
(define (session-hint-class session)
  (let* ((registry (%session-faces session))
         (face (face-registry-ref registry 'hint-label))
         (class (and face (face-class face))))
    (or class "anansi-hint-label")))

;; The CSS a hint label wears: the `hint-label' face rendered for the session's
;; theme, with the other theme behind `prefers-color-scheme' when the theme is
;; `system'.  A mode that redefines the face restyles the next hint collection.
(define (session-hint-css session)
  (let* ((registry (%session-faces session))
         (light (face-css registry 'hint-label 'light))
         (dark (face-css registry 'hint-label 'dark)))
    (case (%session-theme session)
      [(light) (or light "")]
      [(dark) (or dark "")]
      [else
        (string-append
         (or light "")
         (if dark
           (string-append "\n@media (prefers-color-scheme: dark) { " dark " }")
           ""))])))

;; The include and exclude selectors the focused buffer's enabled modes add to
;; the hintable set, as two sorted lists without repeats.  Each mode's rules
;; are resolved once, so a producer procedure cannot disagree with itself
;; between the include and exclude questions.
(define (session-hint-selectors session)
  (let* ((buffer (session-buffer session))
         (rules (append-map
                 (lambda (mode) (mode-hint-rules mode session buffer))
                 (session-enabled-modes session)))
         (selectors
          (lambda (action)
            (sort (delete-duplicates
                   (filter-map
                    (lambda (rule)
                      (and (equal? (assoc-ref rule "action") action)
                        (assoc-ref rule "selector")))
                    rules))
                  string<?))))
    (values (selectors "include") (selectors "exclude"))))

;; The collect script `hint' evaluates: the face's stylesheet and class, the
;; focused buffer's modes' hint policy and the base hinting selector
;; `(anansi hint)' writes.
(define (session-hint-collect-script session)
  (call-with-values
    (lambda () (session-hint-selectors session))
    (lambda (include exclude)
      (hint-collect-script #:css (session-hint-css session)
                           #:class (session-hint-class session)
                           #:include include
                           #:exclude exclude))))

;; One hint collection: the hints the page in VIEW is showing, in document
;; order, and the names of any cross-origin frames the script could not read.
(define (session-hint-collection session procedure view)
  (let ((text (session-evaluate! session procedure view
                                 (session-hint-collect-script session)
                                 #:purpose "hint")))
    (catch 'hint-error
           (lambda () (values (parse-hints text) (parse-hint-frames text)))
           (lambda (key subroutine message arguments data)
             (apply refuse-command subroutine message arguments)))))

;; The hints the page in the focused view is showing, in document order.
(define (session-hints session procedure)
  (call-with-values
    (lambda ()
      (session-hint-collection session procedure
                               (session-page-view session procedure)))
    (lambda (hints frames) hints)))

;; The sentence the echo area says when a hint collection skipped a cross-origin
;; frame (ADR-094's update): the frame is named rather than left out silently.
(define (session-hint-frames-note frames)
  (format #f "hint skipped cross-origin ~a: ~a"
          (if (= (length frames) 1) "frame" "frames")
          (string-join frames ", ")))

;; The headings the page in the focused view shows, in document order.
(define (session-headings session procedure)
  (session-page-json session procedure
                     (session-page-view session procedure)
                     (heading-collect-script)
                     parse-headings
                     "heading"))

;; Remove the labels a hint prompt painted in the page and forget the prompt.
;; The clear script is best-effort by design: the prompt may close because the
;; page navigated, because the view was destroyed or because the host went away,
;; and a command that closed its prompt must not fail over a box that is already
;; gone.  The session's `hint-prompt' field is cleared whatever the page answers.
(define (session-clear-hints! session)
  (let ((window (session-window session)))
    (when (and window (window-view window))
      (catch #t
             (lambda ()
               (session-evaluate! session 'hint (window-view window)
                                  (hint-clear-script)
                                  #:purpose "hint"))
             (lambda (key . arguments) #f)))
    (values)))

(define (session-hint-prompt-closed! session prompt)
  (when (and prompt (eq? prompt (%session-hint-prompt session)))
    (%set-session-hint-prompt! session #f)
    (session-clear-hints! session))
  session)

;; One hint as a prompt row.  The row's title is the label the page drew, so
;; typing the label narrows the prompt to that one row and Return follows it; the
;; detail is the words the element shows, the annotation says what kind of element
;; it is and which site a link goes to, and the preview is the URL a link would
;; open.  The id is built from the label, so a refresh that reorders the rows
;; cannot make a click act on a different element.
(define (hint-choice-row session procedure view follow)
  (let ((label (hint-label-of follow))
        (kind (hint-kind follow))
        (text (hint-text follow))
        (url (hint-url follow)))
    (make-prompt-row
     #:id (format #f "hint-~a" label)
     #:title label
     #:detail (if (string-null? text) (symbol->string kind) text)
     #:annotation (marginalia-join
                   (list (symbol->string kind)
                         (and url (marginalia-domain url))))
     #:preview (or url text)
     ;; The action evaluates the follow script in the view the labels were painted
     ;; in -- not in whatever is focused when Return arrives, which a pane change
     ;; could have moved.
     #:action (lambda (row)
                (let ((outcome (session-evaluate! session procedure view
                                                  (hint-follow-script label)
                                                  #:purpose "hint")))
                  (if (equal? outcome "followed")
                    (session-say! session (format #f "followed hint ~a" label))
                    (session-say! session
                                  (format #f
                                          "hint ~a is stale: the page changed under the labels"
                                          label))))))))

;; The rows of a hint prompt: one per hint the page offered.  A source never
;; filters here -- the prompt's own orderless matcher searches the label, the
;; words and the annotation, which is what makes typing a label pick its row.
(define (hint-choice-rows session procedure view hints)
  (map (lambda (follow) (hint-choice-row session procedure view follow)) hints))

(define (hint session)
  "Label every link, button and field the focused page shows and follow the one you pick.

This is the @code{hint} command -- the keyboard answer to \"which link is that?\".
It evaluates one script in the page that paints a short label (a, b, ..., then aa,
ab, ...) over each visible link, button, form control, @code{summary} and ARIA
link or button, then opens a prompt with one row per label: the title is the
label itself, the detail is the words the element shows, the annotation names the
kind and the site, and the preview is the address a link would open.  Typing the
label narrows the prompt to that row, so the whole gesture is pressing the key,
reading the label off the page, typing it and pressing Return.  The chosen row
clicks the element through one more script -- a link follows, a button presses, a
field takes the caret -- and says which hint it followed.  The page's visible
same-origin frames are read with it, and a cross-origin frame is named in the
echo area rather than left out silently.  The labels wear the @code{hint-label}
face of the session's theme, and the focused buffer's modes may include or
exclude selectors from the hintable set.  A page that changed since the labels
were painted is refused by name as stale rather than acted on.  The labels are
removed when the prompt closes, whichever way it closes: Return, @code{ESC}, or
another prompt replacing it.  A page with nothing to hint says so and opens no
prompt, and a host that cannot evaluate a script refuses by name.

@example
(hint session)
@end example"
  (let ((view (session-page-view session 'hint)))
    ;; A previous hint prompt's close clears its labels; close it before the new
    ;; collection paints, or the close would erase the fresh labels it drew.
    (when (%session-hint-prompt session)
      (session-close-prompt! session))
    (call-with-values
      (lambda () (session-hint-collection session 'hint view))
      (lambda (hints frames)
        (if (null? hints)
          (begin
            (session-say! session
                          (if (null? frames)
                            "the page has nothing to hint: no link, button or field is showing"
                            (string-append
                             "the page has nothing to hint: no link, button "
                             "or field is showing; "
                             (session-hint-frames-note frames))))
            '())
          (let ((prompt (make-prompt #:title "Hints" #:limit 10)))
            (prompt-add-source! prompt 'hint
                                (lambda (query deliver)
                                  (hint-choice-rows session 'hint view hints)))
            (prompt-refresh! prompt)
            ;; The prompt is shown first and recorded second: showing it closes the
            ;; prompt it replaces, and a hint prompt being replaced has to still be
            ;; the recorded one when that close runs, or its labels would stay in the
            ;; page.
            (session-show-prompt! session prompt)
            (%set-session-hint-prompt! session prompt)
            (unless (null? frames)
              (session-say! session (session-hint-frames-note frames)))
            prompt))))))

(define (hint-new-tab session)
  "Label the focused page's links and open the one you pick in a new tab.

This is the @code{hint-new-tab} command: the same labels and the same prompt as
@code{hint}, over the links alone -- a button or a field has no address to open in
a tab -- and the chosen row opens its address through @code{tab-new}, so the new
tab is a child of this one by the session's @code{open-new-tab-policy}.  The
labels are removed before the tab opens, because the page they were painted on is
no longer the one the person is looking at.  A page with no links says so and
opens no prompt; a cross-origin frame the script could not read is named in the
echo area."
  (let ((view (session-page-view session 'hint-new-tab)))
    (when (%session-hint-prompt session)
      (session-close-prompt! session))
    (call-with-values
      (lambda () (session-hint-collection session 'hint-new-tab view))
      (lambda (hints frames)
        (let ((links (filter hint-link? hints)))
          (if (null? links)
            (begin
              (session-say! session
                            (if (null? frames)
                              "the page has no link to open in a new tab"
                              (string-append
                               "the page has no link to open in a new tab; "
                               (session-hint-frames-note frames))))
              '())
            (let ((prompt (make-prompt #:title "Hints (new tab)" #:limit 10)))
              (prompt-add-source!
               prompt 'hint
               (lambda (query deliver)
                 (map (lambda (follow)
                        (let ((label (hint-label-of follow))
                              (text (hint-text follow))
                              (url (hint-url follow)))
                          (make-prompt-row
                           #:id (format #f "hint-~a" label)
                           #:title label
                           #:detail (if (string-null? text) url text)
                           #:annotation (marginalia-join
                                         (list "link" (marginalia-domain url)))
                           #:preview url
                           #:action (lambda (row)
                                      (session-clear-hints! session)
                                      (tab-new session url)))))
                      links)))
              (prompt-refresh! prompt)
              (session-show-prompt! session prompt)
              (%set-session-hint-prompt! session prompt)
              (unless (null? frames)
                (session-say! session (session-hint-frames-note frames)))
              prompt)))))))

;; One heading of the page as a prompt row.  The title is the heading's words, the
;; detail says which level it is, and choosing it scrolls it to the top of the
;; page through the script the collect script's index names.
(define (heading-choice-row session view index heading)
  (let ((level (heading-level heading)))
    (make-prompt-row
     #:id (format #f "heading-~a" index)
     #:title (heading-text heading)
     #:detail (format #f "h~a" level)
     #:annotation (make-string level #\#)
     #:action (lambda (row)
                (let ((outcome (session-evaluate! session 'jump-heading view
                                                  (heading-scroll-script index)
                                                  #:purpose "heading")))
                  (if (equal? outcome "scrolled")
                    (session-say! session
                                  (format #f "scrolled to ~a" (heading-text heading)))
                    (session-say! session
                                  "the page changed since the headings were read")))))))

(define (jump-heading session)
  "List the focused page's headings and scroll to the one you pick.

This is the @code{jump-heading} command, nyxt's @code{jump-to-heading}: the
focused page's @code{h1} through @code{h6} and ARIA headings that are showing, in
document order, as one prompt.  Each row's title is the heading's words, its detail
is the level (@code{h2}), and its annotation is as many @code{#} as the level --
so a long article reads as its outline and a deep section is visible at a glance.
The prompt is orderless like every other one, so typing two words finds a section
whose title holds them in any order.  Choosing a row scrolls that heading to the
top of the page with @code{scrollIntoView} through one more script; the page keeps
its own scroll position until a row is chosen, and @code{ESC} leaves it alone.  A
page with no heading says so and opens no prompt."
  (let* ((view (session-page-view session 'jump-heading))
         (headings (session-headings session 'jump-heading)))
    (if (null? headings)
      (begin
        (session-say! session "the page has no heading to jump to")
        '())
      (let ((numbered (let loop ((rest headings) (index 0) (kept '()))
                        (if (null? rest)
                          (reverse kept)
                          (loop (cdr rest) (+ index 1)
                                (cons (cons index (car rest)) kept))))))
        (show-command-prompt!
         session "Headings" 'heading
         (lambda (query)
           (map (lambda (entry)
                  (heading-choice-row session view (car entry) (cdr entry)))
                numbered))
         #:limit 20)))))

;; ====== Proxy contexts (M5-04) ======

;; The buffer-variable a buffer's network route lives under, beside `zoom' and
;; `find'.  It is a variable and not a slot on the buffer record because a proxy
;; is a property of the page's network context and not of the buffer's identity:
;; a mode can read it, and the session carries it across a buffer's views.
(define %proxy-variable 'proxy)

(define (buffer-proxy-context buffer)
  "Return the proxy context @var{buffer}'s page is set to use, or @code{#f}.

@code{#f} means the buffer has no context of its own: its views use the engine's
direct route, and the session does not send a proxy command for them.  It is
different from a stored direct context, which is what a person chose after using
a proxy, and which a report can name."
  (let ((entry (assq %proxy-variable (buffer-variables buffer))))
    (and entry (cdr entry))))

(define (set-buffer-proxy-context! buffer context)
  "Set @var{buffer}'s proxy context to @var{context} and return @var{buffer}.

The whole variable list is replaced, as `set-buffer-zoom!' does: one writer per
state, and nothing has to know whether the old list was shared."
  (unless (proxy-context? context)
    (refuse-session 'set-buffer-proxy-context!
                    "a buffer's proxy context is what make-proxy-context answers, not ~s"
                    context))
  (set-buffer-variables!
   buffer
   (cons (cons %proxy-variable context)
         (filter (lambda (entry) (not (eq? (car entry) %proxy-variable)))
                 (buffer-variables buffer))))
  buffer)

(define (session-proxy-context session)
  "Return the proxy context the focused buffer uses.

A buffer with no stored context answers a direct context, because that is the
route its engine is on: a caller never has to test for @code{#f} before naming
the route.  A session whose focused window does not show a buffer also answers a
direct context; there is no page whose route could be anything else."
  (let ((buffer (session-buffer session)))
    (if buffer
      (or (buffer-proxy-context buffer) (proxy-direct-context))
      (proxy-direct-context))))

;; Send one proxy context to one view.
;;
;; A host that refuses the context answers `capability-missing' with `proxy' as
;; its reason; that refusal is raised as this command's own `command-error' and
;; names the engine's sentence, so a person learns why the page did not take the
;; route.  A *closed* socket is not a refusal: it is the host going away, and it
;; is re-raised because a core that carried on would be pretending a host was
;; there.
(define (proxy-send! session procedure view context)
  (catch 'ipc-error
         (lambda ()
           (ask session
                %view-command
                (list (cons "view" view)
                      (cons "command" "proxy")
                      (cons "arguments" (proxy-context-arguments context)))))
         (lambda (key error)
           (if (eq? (ipc-error-kind error) 'closed)
             (throw key error)
             (refuse-command procedure
                             "the engine could not use ~a: ~a"
                             (proxy-context-description context)
                             (ipc-error-message error))))))

;; Give a new view its buffer's stored route.  A buffer with no stored context
;; sends nothing: the view's request context starts direct, which is the route
;; the buffer is on.  A refusal propagates, because a view that quietly went
;; direct under a Tor buffer would be the one failure this feature must not hide.
(define (apply-buffer-proxy! session procedure buffer view)
  (let ((context (buffer-proxy-context buffer)))
    (when context
      (proxy-send! session procedure view context))
    context))

(define (proxy-apply! session procedure context)
  ;; Every view of the buffer is told, for the same reason zoom tells every view:
  ;; a buffer can be in two panes, and a page in one pane on Tor and the other
  ;; direct would be two answers to one question.  The contexts are stored only
  ;; after every engine accepted, so a refusal leaves the buffer where it was.
  (let ((buffer (session-buffer session)))
    (unless buffer
      (refuse-command procedure
                      (string-append "the focused window is not showing a page, "
                                     "so there is no network route to change")))
    (let ((views (views-showing session buffer))
          (previous (buffer-proxy-context buffer))
          (told '()))
      (when (null? views)
        (refuse-command procedure
                        "the focused buffer has no view, so there is no engine to tell"))
      (catch 'command-error
             (lambda ()
               (for-each (lambda (view)
                           (proxy-send! session procedure view context)
                           (set! told (cons view told)))
                         views))
             (lambda (key . arguments)
               ;; Put the views already told back on the route the buffer reports.
               ;; A rollback that fails is not allowed to hide the first refusal.
               (for-each (lambda (view)
                           (catch 'command-error
                                  (lambda ()
                                    (proxy-send! session procedure view
                                                 (or previous (proxy-direct-context))))
                                  (lambda ignored #f)))
                         told)
               (apply throw key arguments)))
      (set-buffer-proxy-context! buffer context)
      (session-say! session
                    (format #f "the page now uses ~a"
                            (proxy-context-description context)))
      buffer)))

(define (proxy-tor session)
  "Route the focused buffer's page through Tor (M5-04).

This is the `proxy-tor` command.  Tor is reached through the SOCKS5 endpoint
@code{127.0.0.1:9050}, where a Tor daemon listens by default; the route is a
context stored in the buffer and given to every view showing it, so a split does
not leave one pane going out directly.

The engine must be able to give the view its own request context.  An engine that
cannot refuses by name, naming @code{proxy}, and the buffer keeps the route it
had: a page is never quietly loaded outside Tor after the person asked for it.

@example
(proxy-tor session)
@end example"
  (proxy-apply! session 'proxy-tor (proxy-tor-context)))

(define (proxy-direct session)
  "Return the focused buffer's page to the engine's direct connection (M5-04).

This is the `proxy-direct` command.  Every view showing the buffer is told to
clear its proxy context, and the buffer stores the direct context, so a later
split starts direct too.  A buffer that was already direct is told again rather
than treated as an error: asking for the route it is already on is a request the
engine can accept."
  (proxy-apply! session 'proxy-direct (proxy-direct-context)))

(define (proxy-state session)
  "Say which network route the focused buffer's page uses (M5-04).

This is the `proxy-state` command.  It reports the stored context, or says that
no context is set and the engine's direct connection is in use.  It sends
nothing to the engine and opens no socket."
  (let ((buffer (session-buffer session)))
    (unless buffer
      (refuse-command 'proxy-state
                      "the focused window is not showing a page, so it has no route to report"))
    (let ((context (buffer-proxy-context buffer)))
      (session-say! session
                    (if context
                      (format #f "the page uses ~a"
                              (proxy-context-description context))
                      (string-append "the page uses the engine's direct connection; "
                                     "no proxy context is set"))))))

;; ====== Clearing site data (M5-05) ======

;; The protocol's command name, spelled once: the host answers an unknown command with
;; `malformed`, which is a slow way to find out that a string was misspelled.
(define %clear-storage
  "clear-storage")

;; One count with its noun, in the form a person reads: `1 cookie`, `2 cookies`.
(define (storage-count count singular plural)
  (format #f "~a ~a" count (if (= count 1) singular plural)))

;; A count from the host's report, or a refusal naming the field.  A missing or negative
;; count is not zero: a report the core cannot read is a report it must not print as a
;; clear that removed nothing.
(define (clear-storage-count report field)
  (let ((value (and (list? report) (assoc-ref report field))))
    (if (and (integer? value) (exact? value) (>= value 0))
      value
      (refuse-command 'clear-storage
                      "the host answered ~s, which is not a site-data report with a ~a count"
                      report
                      field))))

;; The one sentence a clear leaves in the echo area and *Messages*.  Each non-zero
;; store is named with its count; all four zero is one sentence, because "cleared
;; nothing" and "cleared two cookies" are different facts and a person deciding
;; whether to sign in again needs the right one.
(define (clear-storage-sentence origin report)
  (let ((cookies (clear-storage-count report "cookies"))
        (local (clear-storage-count report "localStorage"))
        (cache (clear-storage-count report "cache"))
        (workers (clear-storage-count report "serviceWorkers")))
    (if (and (zero? cookies) (zero? local) (zero? cache) (zero? workers))
      (format #f
              (string-append "cleared nothing for ~a: the engine had no cookies, "
                             "local storage, cache or service workers for it")
              origin)
      (format #f "cleared ~a for ~a"
              (string-join
               (append
                (if (> cookies 0)
                  (list (storage-count cookies "cookie" "cookies"))
                  '())
                (if (> local 0)
                  (list (storage-count local "local storage entry" "local storage entries"))
                  '())
                (if (> cache 0)
                  (list (storage-count cache "cache entry" "cache entries"))
                  '())
                (if (> workers 0)
                  (list (storage-count workers "service worker" "service workers"))
                  '()))
               ", ")
              origin))))

;; Send one clear to one view, and answer the host's report.  The error handling is the
;; proxy path's: a closed socket is the host going away and is re-raised, while a host
;; refusal becomes this command's own sentence, so a person reads why the engine could not
;; clear instead of a stack of layers.
(define (clear-storage-send! session procedure view origin)
  (catch 'ipc-error
         (lambda ()
           (ask session
                %view-command
                (list (cons "view" view)
                      (cons "command" %clear-storage)
                      (cons "arguments" (list (cons "origin" origin))))))
         (lambda (key error)
           (if (eq? (ipc-error-kind error) 'closed)
             (throw key error)
             (refuse-command procedure
                             "the engine could not clear ~a: ~a"
                             origin
                             (ipc-error-message error))))))

;; ====== Saving a page as a PDF or a screenshot (M6-01) ======

;; The protocol's command name, spelled once: the host answers an unknown command
;; with `malformed`, which is a slow way to learn that a string was misspelled.
(define %save-page
  "save-page")

;; The suffix chooses the format, before any engine is asked.  The core never opens
;; a file, but it does decide which of the two capture methods a path means; the
;; host checks the same suffix again, so a client cannot write a PDF named .bmp.
(define (save-page-kind procedure path)
  (when (string-null? path)
    (refuse-command procedure "saving a page needs a file name"))
  (let ((lower (string-downcase path)))
    (cond
      [(string-suffix? ".pdf" lower) "pdf"]
      [(string-suffix? ".bmp" lower) "screenshot"]
      [else
        (refuse-command procedure
                        (string-append
                         "save-page writes a PDF or a BMP screenshot: "
                         "end the path with .pdf or .bmp, not ~s")
                        path)])))

(define (save-page-send! session procedure view kind path)
  (catch 'ipc-error
         (lambda ()
           (ask session
                %view-command
                (list (cons "view" view)
                      (cons "command" %save-page)
                      (cons "arguments" (list (cons "kind" kind)
                                              (cons "path" path))))))
         (lambda (key error)
           (if (eq? (ipc-error-kind error) 'closed)
             (throw key error)
             (refuse-command procedure
                             "the page could not be saved to ~a: ~a"
                             path
                             (ipc-error-message error))))))

(define (save-page session)
  "Save the focused page as a PDF or a BMP screenshot.

This is the `save-page` command.  It asks for one destination path, and the
suffix chooses the format: `.pdf` prints the page with the engine's PDF writer,
while `.bmp` saves the next painted frame as a 24-bit bitmap.  Any other suffix
is refused before the engine is asked, because a file whose name promises a
format it does not hold is worse than no file.  The host writes the file; the
core never resolves the path or opens it (invariant 12).

The engine must claim the print/PDF/screenshot capability.  Chromium writes a
PDF and a BMP in a real page check (M6-01); the scripted double has no page to
save and refuses by name.  A window with no view has no page to save, so the
command refuses before it opens a prompt.

@example
(save-page session)
@end example"
  (let ((view (session-page-view session 'save-page)))
    (show-input-prompt!
     session
     "Save page to: a .pdf or .bmp path"
     (lambda (session text)
       (let* ((path (string-trim-both text))
              (kind (save-page-kind 'save-page path)))
         (save-page-send! session 'save-page view kind path)
         (session-say! session
                       (format #f "saved the page to ~a as a ~a"
                               path
                               (if (equal? kind "pdf") "PDF" "BMP screenshot"))))))))

(define (clear-storage session)
  "Clear the focused page's cookies, local storage, cache and service workers (M5-05).

This is the `clear-storage` command.  It names one origin -- the focused page's,
canonicalised by `(anansi privacy)` -- and asks the window's view to remove the four
stores a person means by clearing the site.  The answer names each store it
removed and gives its count, so an empty store is readable as empty and not as a
failure.  It signs the person out of the site, and it does not ask for
confirmation: the command is explicit.

The engine must claim the `storage` capability.  Chromium clears the focused
origin's cookies, local storage, Cache Storage and service workers and answers
the four counts (M6-01); an engine without the capability refuses by name.  An
internal page has no origin, so there is nothing to clear; a window with no view has no
engine to ask.

@example
(clear-storage session)
@end example"
  (let* ((origin (session-require-page-origin 'clear-storage session))
         (view (session-page-view session 'clear-storage))
         (report (clear-storage-send! session 'clear-storage view origin)))
    (session-say! session (clear-storage-sentence origin report))))

;; ====== Prompt commands (M2-03) ======

;; A prompt whose source is ROWS, a procedure of the query that answers the
;; rows for it.  Every command below uses this one path, so close, refresh and
;; publish cannot drift between commands.
(define* (show-command-prompt! session title source rows #:key (limit 10)
                               (presentation 'prompt) (anchor #f))
  (let ((prompt (make-prompt #:title title #:limit limit)))
    (unless (eq? presentation 'prompt)
      (prompt-set-presentation! prompt presentation anchor))
    (prompt-add-source! prompt source
                        (lambda (query deliver) (rows query)))
    (prompt-refresh! prompt)
    (session-show-prompt! session prompt)
    prompt))

;; The context menu's fixed rows.  Each is a command the core already ships, so a
;; row cannot drift from what it does; a mode's toggle is a row only when the
;; mode is installed, which is why every entry is filtered through the registry.
(define %context-menu-actions
  '(("context:back" "Back" "the visit before this page" back)
    ("context:forward" "Forward" "the visit after this page" forward)
    ("context:reload" "Reload" "load this page again" reload)
    ("context:stop" "Stop" "cancel the load in progress" stop)
    ("context:find" "Find in page" "search this page" find-in-page)
    ("context:devtools" "DevTools" "open the page inspector" devtools)
    ("context:bookmark" "Bookmark this page" "add this page to the bookmark tree" bookmark-add)
    ("context:open" "Open address…" "type an address or search text" open)
    ("context:reader" "Reader mode" "read the article in a quiet column" reader-toggle)
    ("context:small-web" "Small web" "a narrow, serif page" small-web-toggle)
    ("context:dark" "Dark mode" "dark colours on this page" dark-toggle)
    ("context:close-tab" "Close tab" "close this tab" tab-close)))

;; One row that runs COMMAND with no arguments.  The action is the ordinary
;; `session-dispatch', so a context menu is another way to run the command a key
;; or `M-x' runs, not a second implementation of it.
(define (context-menu-row session id title detail command)
  (make-prompt-row
   #:id id
   #:title title
   #:detail detail
   #:action (lambda (row) (session-dispatch session command '()))))

;; The longest link or selection the menu carries, matching the protocol's fields.
(define %context-target-limit 8192)

;; A target string from the host, trimmed and bounded.  The host already bounds it,
;; but the core does not trust a peer for a value it is about to put in a prompt:
;; whitespace is no target, and a whole-article selection is cut to a useful prefix.
(define (context-menu-target value)
  (and (string? value)
    (let ((text (string-trim-both value)))
      (and (not (string-null? text))
        (if (> (string-length text) %context-target-limit)
          (substring text 0 %context-target-limit)
          text)))))

(define* (context-menu-actions session #:key link selection)
  "Return the rows the context menu offers for SESSION's focused buffer.

LINK and SELECTION are what the right click found in the page: a link under the
point and the page's selected text.  A link becomes a row that opens that address
in a new tab; a selection becomes a row that searches for it in the focused tab.
They come first because they are about the page the person clicked.

A command the session does not know -- a mode toggle when that mode is not
installed -- is left out rather than offered and refused on Return.  A new tab
row carries the page's own address, because a context menu is about this page;
the browser's composed pages (`anansi:...') have no address to open in a tab."
  (let* ((buffer (session-buffer session))
         (url (and buffer (buffer-url buffer)))
         (link (context-menu-target link))
         (selection (context-menu-target selection))
         (target-rows
          (append
           (if (and link (session-command session 'tab-new))
             (list (make-prompt-row
                    #:id "context:open-link-new-tab"
                    #:title "Open link in new tab"
                    #:detail link
                    #:action (lambda (row)
                               (session-dispatch session 'tab-new (list link)))))
             '())
           (if (and selection (session-command session 'open-url))
             (list (make-prompt-row
                    #:id "context:search-selection"
                    #:title "Search selected text"
                    #:detail selection
                    #:action (lambda (row)
                               (session-dispatch session 'open-url
                                                 (list (search-url selection))))))
             '())))
         (fixed (filter-map
                 (lambda (entry)
                   (let ((id (list-ref entry 0))
                         (title (list-ref entry 1))
                         (detail (list-ref entry 2))
                         (command (list-ref entry 3)))
                     (and (session-command session command)
                       (context-menu-row session id title detail command))))
                 %context-menu-actions))
         (new-tab (and (string? url)
                    (not (string-prefix? "anansi:" url))
                    (session-command session 'tab-new)
                    (make-prompt-row
                     #:id "context:new-tab"
                     #:title "Open in new tab"
                     #:detail url
                     #:action (lambda (row)
                                (session-dispatch session 'tab-new (list url))))))
         (commands (make-prompt-row
                    #:id "context:commands"
                    #:title "All commands…"
                    #:detail "M-x"
                    #:action (lambda (row)
                               (call-interactively session 'execute-extended-command)))))
    (append target-rows fixed (if new-tab (list new-tab) '()) (list commands))))

(define* (context-menu session #:key link selection anchor)
  "Open the context menu for SESSION's focused page.

This is the `context-menu` command.  A secondary click opens it through the host's
`view.context-menu` event; `M-x context-menu` opens it from the keyboard.  The
rows are ordinary commands, so Back, Reload, Find in page, Reader mode and the
rest run exactly as their keys do.  A LINK under the click and a SELECTION in the
page become the first rows, because they act on what the person pointed at.
With ANCHOR, an @code{(x . y)} frame point, the prompt is presented as a menu at
that point; without one it is the ordinary prompt.  The menu rows can always be
run with the arrows, Return and ESC.

@example
(context-menu session)
@end example"
  (show-command-prompt! session "Context menu" 'context-menu
                        (lambda (query)
                          (context-menu-actions session #:link link #:selection selection))
                        #:limit 15
                        #:presentation (if anchor 'menu 'prompt)
                        #:anchor anchor))

(define* (context-menu-for-view session view #:key link selection point)
  "Open SESSION's context menu for the buffer shown in VIEW.

The host's @code{view.context-menu} event names the view the secondary click was in
and, when the page has them there, the LINK under the point and the SELECTION it
shows.  A split shows more than one page, so the buffer is focused first (its tab
becomes active and its pane focused when they were not), then the ordinary
`context-menu` opens the rows.  POINT, the click in the view's own coordinates,
becomes the frame point where a traditional menu opens; with the `context-menu`
row set to `emacs` the click opens the Vertico-style prompt instead.  An unknown
view falls back to the focused page rather than refusing the click: the view may
have closed between the click and the event, and a menu for the page that is
there beats no menu."
  (let* ((buffer (session-buffer-for-view session view))
         (traditional?
          (eq? (config-value (session-config session) 'context-menu)
               'traditional))
         (anchor
          (and point traditional?
            (let ((window (window-for-view session view)))
              (and window
                (let ((rect (window-rect session window)))
                  (cons (+ (list-ref rect 0) (car point))
                        (+ (list-ref rect 1) (cdr point)))))))))
    (when buffer
      (switch-to-buffer session buffer))
    (context-menu session #:link link #:selection selection #:anchor anchor)))

(define* (session-submit-prompt! session #:key row-id)
  "Run a row of SESSION's open prompt, close it, and return the action's results.

With no ROW-ID, a mark makes the prompt's own `prompt-run!' run every marked row;
with no mark it runs the selected one.  A ROW-ID runs exactly that row, whatever
is marked, because a pointer click names the row it chose and its id survives a
refresh that moves it.  A session with no open prompt refuses by name.  The prompt
is closed only after the action returns, so an action that navigates and then
throws leaves the prompt open for the person to retry rather than swallowing the
failure."
  (let ((prompt (%session-prompt-buffer session)))
    (unless prompt
      (refuse-command 'session-submit-prompt!
                      "there is no open prompt to submit"))
    (let ((results (if row-id
                     (prompt-run-id! prompt row-id)
                     (prompt-run! prompt))))
      ;; Close the prompt this call captured.  An action may have opened a new
      ;; one, and closing whatever is current would close that instead.
      (when (eq? prompt (%session-prompt-buffer session))
        (session-close-prompt! session))
      results)))

;; The visible-row index of the row with ID in PROMPT, or #f when it is not in
;; the window the prompt currently publishes.  Pointer hover names a row by its
;; core id, the same id a click uses, so a refresh that moved the row cannot
;; select a different one.
(define (prompt-visible-row-index prompt id)
  (let loop ((rows (prompt-rows prompt)) (index 0))
    (cond
      [(null? rows) #f]
      [(equal? id (prompt-row-id (car rows))) index]
      [else (loop (cdr rows) (+ index 1))])))

;; Apply one prompt edit the host routed.  KIND is "text" or "key"; a text value
;; is appended to what the person has typed, and a key names RET, ESC, C-g, BS,
;; UP, DOWN, PGUP, PGDN, HOME, END, C-r or C-s, with the Emacs/CUA/Vi aliases the
;; session also accepts directly.  An edit that arrives after the prompt closed
;; is ignored: it lost a race with the close, and reopening a prompt the user
;; dismissed would be worse than dropping one keystroke.
;;
;; A find prompt (M2-04) is the one prompt whose edits mean something else: it has
;; no rows, so text is the query itself and the session searches as it is typed.
;; It is recognised by identity against `session-find-prompt' -- not by its title,
;; which a mode may reuse -- and it is the first arm here, because every arm below
;; is about a prompt with rows to submit and a find prompt has none.
(define (session-prompt-input! session kind value)
  "Apply KIND and VALUE to SESSION's open prompt and answer SESSION.

KIND is @code{text} to append VALUE to the prompt's input, @code{key} with
VALUE naming a prompt key, @code{row} with VALUE the id of a visible row, or
@code{hover} with VALUE the id of a visible row of a menu prompt.  @code{RET}
runs the selected or marked rows and closes the prompt; @code{row} runs exactly
the row a pointer clicked; @code{hover} moves the selection to the row under
the pointer without running it; @code{ESC}, @code{C-g} and the host's other
abort chords close it; @code{BS} removes one character; @code{UP}, @code{C-p}
and @code{S-TAB} select the previous row; @code{DOWN}, @code{C-n}, @code{TAB}
and @code{M-n} select the next; @code{PGUP}/@code{M-v} and @code{PGDN}/@code{C-v}
move a page; @code{HOME}/@code{M-<} and @code{END}/@code{M->} move to the ends;
and in the find prompt @code{C-r} and @code{C-s} walk matches backward and
forward while the prompt stays open.  A menu prompt ignores text and @code{BS},
so typing cannot filter a traditional menu away.  A session with no open prompt
ignores the edit rather than refusing a keystroke that raced a close.  The
refreshed prompt is published, so the host draws the new rows and input from the
same value the core will act on.

The find prompt is the exception the session owns: it has no rows, so text and
@code{BS} edit the page search and send it as it changes, @code{RET} keeps the
search and closes, and @code{ESC} or @code{C-g} stops the search before closing.
Every other prompt is edited exactly as it was before M2-04."
  (unless (and (string? kind) (string? value))
    (refuse-command 'session-prompt-input!
                    "a prompt edit is a string kind and a string value, not ~s and ~s"
                    kind value))
  (let ((prompt (%session-prompt-buffer session)))
    (when prompt
      (cond
        [(eq? prompt (%session-find-prompt session))
         (find-prompt-input! session prompt kind value)]
        ;; A single-line prompt (M3-07) has no rows either: what is typed is the
        ;; line a command asked for, and Return is what runs the command.
        [(eq? prompt (%session-input-prompt session))
         (input-prompt-input! session prompt kind value)]
        [(equal? kind "text")
         (unless (eq? (prompt-presentation prompt) 'menu)
           (prompt-set-input! prompt (string-append (prompt-input prompt) value))
           (publish-prompt! session))]
        [(equal? kind "key")
         (cond
           [(equal? value "RET")
            ;; A row's action is an extension point: a mode's row may refuse by
            ;; name.  Keep the prompt open and put the refusal in the echo area,
            ;; the way a refused command is reported, rather than ending the core.
            (catch 'prompt-error
                   (lambda ()
                     (catch 'command-error
                            (lambda () (session-submit-prompt! session))
                            (lambda (key procedure message arguments data)
                              (%set-session-echo!
                               session
                               (append (%session-echo session)
                                       (list (apply format #f message arguments))))
                              #f)))
                   (lambda (key . arguments) #f))]
           [(member value '("ESC" "C-g")) (session-close-prompt! session)]
           [(equal? value "BS")
            (unless (eq? (prompt-presentation prompt) 'menu)
              (let ((input (prompt-input prompt)))
                (unless (string-null? input)
                  (prompt-set-input! prompt
                                     (substring input 0 (- (string-length input) 1)))
                  (publish-prompt! session))))]
           [(member value '("UP" "C-p" "S-TAB" "M-p"))
            (prompt-previous! prompt)
            (publish-prompt! session)]
           [(member value '("DOWN" "C-n" "TAB" "M-n"))
            (prompt-next! prompt)
            (publish-prompt! session)]
           [(member value '("PGUP" "M-v"))
            (prompt-previous-page! prompt)
            (publish-prompt! session)]
           [(member value '("PGDN" "C-v"))
            (prompt-next-page! prompt)
            (publish-prompt! session)]
           [(member value '("HOME" "M-<"))
            (prompt-first! prompt)
            (publish-prompt! session)]
           [(member value '("END" "M->"))
            (prompt-last! prompt)
            (publish-prompt! session)]
           [else #f])]
        [(equal? kind "hover")
         (when (eq? (prompt-presentation prompt) 'menu)
           (let ((index (prompt-visible-row-index prompt value)))
             (when index
               (prompt-select! prompt index)
               (publish-prompt! session))))]
        [(equal? kind "row")
         (catch 'prompt-error
                (lambda ()
                  (catch 'command-error
                         (lambda ()
                           (session-submit-prompt! session #:row-id value))
                         (lambda (key procedure message arguments data)
                           (%set-session-echo!
                            session
                            (append (%session-echo session)
                                    (list (apply format #f message arguments))))
                           #f)))
                (lambda (key . arguments) #f))]
        [else #f])))
  session)

;; Every buffer any tab shows, in tab and window order, once each.  A session has
;; no second buffer registry: the windows are where buffers live, and reading
;; them is what keeps the prompt's list from disagreeing with the layout.
(define (session-buffers session)
  "Return every buffer a window of SESSION shows, once each, in tab and window order."
  (delete-duplicates
   (filter-map window-buffer (workspace-windows session))
   eq?))

;; The tab whose frame shows BUFFER, or #f.
(define (tab-showing-buffer session buffer)
  (find (lambda (tab)
          (find (lambda (window) (eq? (window-buffer window) buffer))
                (frame-windows (tab-frame tab))))
        (workspace-tabs (%session-workspace session))))

;; Make BUFFER the focused buffer without navigating it.  A buffer in another tab
;; activates that tab first, because a buffer's page belongs to the frame it is
;; laid out in; moving it into the current frame would silently steal a pane from
;; the tab the person was reading.
(define* (switch-to-buffer session buffer #:key (command 'switch-buffer))
  (unless (buffer? buffer)
    (refuse-command command
                    "~a needs a buffer, not ~s" command buffer))
  (let ((tab (tab-showing-buffer session buffer)))
    (unless tab
      (refuse-command command
                      "the buffer ~s is not in any window" (buffer-id buffer)))
    (unless (eqv? (tab-id tab)
                  (tab-id (workspace-active-tab (%session-workspace session))))
      (activate-tab! session tab #:command command))
    (let* ((frame (session-frame session))
           (window (find (lambda (candidate)
                           (eq? (window-buffer candidate) buffer))
                         (frame-windows frame))))
      (unless window
        (refuse-command command
                        "the buffer ~s has no window in its tab" (buffer-id buffer)))
      (let ((old (frame-focus frame)))
        (frame-focus-window! frame window)
        (unless (eq? old window)
          (when (window-view old)
            (focus-window! session 'command-error command old #f))
          (when (window-view window)
            (focus-window! session 'command-error command window #t))))
      buffer)))

(define (buffer-activate-id id)
  "Return the buffer id ID names, or #f when ID cannot name a buffer.

A string is kept as it is written, unless it is written as the number
`mint-buffer-id' takes (`1' for `b1'), because a client's arguments arrive as
JSON strings or numbers and both spellings name the same buffer."
  (cond
    [(string? id)
     (let ((trimmed (string-trim-both id)))
       (cond
         [(string-null? trimmed) #f]
         [(let ((number (string->number trimmed)))
            (and (integer? number) (> number 0) number))
          => mint-buffer-id]
         [(string->number trimmed) #f]
         [else trimmed]))]
    [(and (integer? id) (> id 0)) (mint-buffer-id id)]
    [else #f]))

(define (buffer-activate session id)
  "Make the buffer ID the focused buffer, activating the tab that shows it.

This is the @code{buffer-activate} command.  It is the precise half of
@code{switch-buffer}: a client or a mode that already knows which buffer it
wants names it by id instead of choosing from a prompt.  ID is a buffer id such
as @code{\"b1\"} or its number (@code{1}); a buffer in another tab activates that
tab first, and an id no window shows is refused by name."
  (let* ((wanted (buffer-activate-id id))
         (buffer (and wanted
                      (find (lambda (candidate)
                              (equal? (buffer-id candidate) wanted))
                            (session-buffers session)))))
    (unless buffer
      (refuse-command 'buffer-activate "there is no buffer with id ~s" id))
    (switch-to-buffer session buffer #:command 'buffer-activate)))

;; The readable address a buffer prompt row shows: the buffer's own URL when it
;; has one -- `anansi:start' for the start page, the address that failed for an
;; error page -- and the data document only when a buffer somehow has no URL yet.
;; Building the row from the data document would print a percent-encoded page
;; where the mode line and the visit tree say a name a person recognises.
(define (buffer-row-address buffer)
  (or (buffer-url buffer) (buffer-address buffer)))

(define (buffer-choice-rows session)
  (map (lambda (buffer)
         (make-prompt-row
          #:id (buffer-id buffer)
          #:title (or (buffer-title buffer)
                    (buffer-row-address buffer)
                    "New buffer")
          #:detail (or (buffer-row-address buffer) "")
          #:annotation (marginalia-join
                        (list (buffer-engine buffer)
                              (marginalia-count (length (buffer-modes buffer))
                                                "mode" "modes")))
          #:preview (or (buffer-row-address buffer) "")
          #:action (lambda (row) (switch-to-buffer session buffer))))
       (session-buffers session)))

;; The rows `switch-buffer-here' lists: the same buffers and the same columns as
;; `buffer-choice-rows', but choosing a row points WINDOW at the buffer instead
;; of going to the pane that already shows it.  WINDOW is captured when the
;; prompt opens so the row acts on the pane the person was looking at.
(define (buffer-here-choice-rows session window)
  (map (lambda (buffer)
         (make-prompt-row
          #:id (buffer-id buffer)
          #:title (or (buffer-title buffer)
                    (buffer-row-address buffer)
                    "New buffer")
          #:detail (or (buffer-row-address buffer) "")
          #:annotation (marginalia-join
                        (list (buffer-engine buffer)
                              (marginalia-count (length (buffer-modes buffer))
                                                "mode" "modes")))
          #:preview (or (buffer-row-address buffer) "")
          #:action (lambda (row)
                     (show-buffer-in-window! session 'switch-buffer-here
                                             window buffer))))
       (session-buffers session)))

;; A buffer's visits, depth first and oldest first.  `history-roots' gives each
;; branch's first visit; walking `history-children' from there covers a tree that
;; has branched, which a linear list of URLs would not.
(define (history-nodes history)
  (define (walk node)
    (cons node
          (append-map walk (history-children history (history-node-id node)))))
  (append-map walk (history-roots history)))

(define (history-choice-rows session)
  (map (lambda (node)
         (let ((url (history-node-url node)))
           (make-prompt-row
            #:id (format #f "visit-~a" (history-node-id node))
            #:title (or (history-node-title node) url)
            #:detail url
            #:annotation (marginalia-join
                          (list (marginalia-domain url)
                                (marginalia-count (history-node-visits node)
                                                  "visit" "visits")))
            #:preview url
            #:action (lambda (row)
                       (if (equal? url (start-page-address))
                         (show-start-page session)
                         (open-url session url))))))
       (history-nodes (session-history session))))

;; The address and name of the *History* page: a report in a buffer of its own,
;; the shape *Bookmarks* and *Jobs* have.
(define %history-address
  "anansi:history")

(define %history-buffer-name
  "*History*")

;; The rows the *History* buffer shows: one per visit, newest first, a title and
;; its address, and how many times the visit was made when it was more than once.
(define (history-list-rows history)
  "Return the *History* buffer's rows for HISTORY, newest visit first.

A row names the title the engine reported when it had one (the address alone when
the title is the address), then the visit count when the visit was made more than
once.  The rows are the visits `history-search' offers, ordered by the time the
visit was made rather than by the tree's depth-first order, because a history
page is read newest first."
  (map (lambda (node)
         (let ((url (history-node-url node))
               (title (history-node-title node))
               (visits (history-node-visits node)))
           (string-append
            (if (and (string? title)
                  (not (string-null? title))
                  (not (equal? title url)))
              (string-append title " -- ")
              "")
            url
            (if (and (number? visits) (> visits 1))
              (format #f "  [~a visits]" visits)
              ""))))
       (let* ((nodes (history-nodes history))
              (indexed (map (lambda (node index) (cons node index))
                            nodes (iota (length nodes)))))
         (map car
              (sort indexed
                    (lambda (left right)
                      (let ((left-at (or (history-node-at (car left)) 0))
                            (right-at (or (history-node-at (car right)) 0)))
                        (if (= left-at right-at)
                          (> (cdr left) (cdr right))
                          (> left-at right-at)))))))))

(define (history-list session)
  "Show the *History* buffer: every visit this session remembers, newest first.

This is the @code{history-list} command.  The report is a buffer of its own
(`anansi:history') built from the same tree `history-search' offers: one row per
visit with its title and address, newest first, so a person can read where they
have been and keep it beside the page they are on.  Answers the buffer."
  (show-report-page session %history-address %history-buffer-name
                    (history-list-rows (session-history session))))

;; ====== Bookmarks (M4-05) ======
;;
;; The session owns one tree and these are its writers.  A bookmark is a path of
;; folder names plus a link's address, because the file gives a link no id
;; (`(anansi bookmark)' says why), and a row's detail is the folder the bookmark
;; sits in, which is what a person searching a list of bookmarks actually knows.

;; The address and buffer name of the *Bookmarks* page: the shape *Jobs* and the
;; REPL use, so the page a person asks for is a named internal one.
(define %bookmarks-address
  "anansi:bookmarks")

(define %bookmarks-buffer-name
  "*Bookmarks*")

;; Leave one sentence in the echo area and in *Messages*, and answer it.  A
;; bookmark command reports what it did rather than returning a value no one reads:
;; a window draws the echo area (M3-06), and a windowless run keeps the same
;; sentence in *Messages*.
(define (bookmark-say! session text)
  (%set-session-echo! session (append (%session-echo session) (list text)))
  (append-messages! session (list text))
  text)

;; The tree a bookmark command reads.  Reading never touches the disk: a session
;; starts with the tree it was given, and `bookmark-jump' works in a session that
;; has never named a bookmarks file.
(define (session-bookmark-tree session)
  (%session-bookmarks session))

;; The tree a bookmark command changes, with a file attached.
;;
;; A session starts with an in-memory tree and no path on purpose (see the record's
;; comment), so the first command that changes it attaches the default bookmarks
;; file here -- and `bookmark-tree-attach!' reads what the file holds before that
;; first write.  Reading before writing is the one order that cannot lose a
;; bookmark, and a torn file is reported where the session's other findings go
;; instead of stopping the start-up or the command.
(define (bookmark-tree-for-writing session)
  (let ((tree (session-bookmark-tree session)))
    (unless (bookmark-tree-file tree)
      (let ((file (bookmark-file)))
        (unless file
          (refuse-command
           'bookmark-save
           (string-append "no bookmarks file is named: set ANANSI_BOOKMARKS_FILE, "
                          "XDG_DATA_HOME or HOME")))
        (bookmark-tree-attach! tree
                               file
                               #:on-torn
                               (lambda (message)
                                 (append-messages! session
                                                   (list (format #f "bookmarks: ~a"
                                                                 message)))))))
    tree))

;; One prompt row per entry of ENTRIES -- `(path . node)' pairs from the tree --
;; whose action is RECEIVE called with the node's path and the node.
;;
;; The id is the entry's position and not its path, so two entries can never share
;; one: a bookmarks file a browser wrote may hold two folders of a name, and a
;; prompt refuses a snapshot whose rows collide.  The title is the name a person
;; recognises, the detail is the folder it sits in -- the prompt's filter searches
;; both -- and the preview is where the row would take them.
(define (bookmark-rows entries receive)
  (map (lambda (entry index)
         (let* ((path (car entry))
                (node (cdr entry))
                (folder? (bookmark-folder? node)))
           (make-prompt-row
            #:id (format #f "bookmark-~a" index)
            #:title (if folder?
                      (string-append (bookmark-folder-name node) "/")
                      (bookmark-link-name node))
            #:detail (bookmark-path-label (if folder?
                                            path
                                            (bookmark-path-parent path)))
            #:annotation (if folder?
                           "folder"
                           (marginalia-domain (bookmark-link-url node)))
            #:preview (if folder? (bookmark-path-label path) (bookmark-link-url node))
            #:attributes (list (cons 'kind (if folder? "folder" "link")))
            #:action (lambda (row) (bookmark-action (lambda () (receive path node)))))))
       entries
       (iota (length entries))))

;; The rows `bookmark-jump' shows and `bookmark-jump' alone: the links, opened as
;; an ordinary navigation.
(define (bookmark-choice-rows session)
  (bookmark-rows (bookmark-tree-links (session-bookmark-tree session))
                 (lambda (path link)
                   (open-url session (bookmark-link-url link)))))

;; Every folder and link, in file order, for the three commands that edit one.
(define (bookmark-node-rows tree receive)
  (bookmark-rows (bookmark-tree-nodes tree) receive))

;; Run THUNK for an input prompt's Return.  An input prompt's action runs on the
;; event loop's own path, where the catches are the loop's `ipc-error' and its outer
;; `catch #t', which closes the connection and re-raises: a refusal raised inside an
;; action would end the run rather than report a mistyped folder name.  So the
;; sentence is left in the echo area and the prompt closes; the text a person typed
;; is one question away from being typed again, which is cheaper than a browser.
(define (bookmark-in-prompt session thunk)
  (catch 'command-error
         (lambda () (bookmark-action thunk))
         (lambda (key procedure message arguments data)
           (bookmark-say! session (apply format #f message arguments))
           #f)))

;; Run THUNK with the tree's and the file's own refusals -- `bookmark-error' --
;; turned into the command layer's `command-error'.
;;
;; A row's action is run by `prompt-run!' inside `session-submit-prompt!', which
;; catches `command-error' and reports it with the prompt still open; a
;; `bookmark-error' would pass that catcher and reach the event loop, where nothing
;; catches it.  One key for the whole path is what makes a mistyped destination a
;; sentence instead of a dead core.
(define (bookmark-action thunk)
  (catch 'bookmark-error
         thunk
         (lambda (key procedure message arguments data)
           (apply refuse-command procedure message arguments))))

(define* (session-add-bookmark! session url #:key (title #f))
  "Add URL to SESSION's bookmark tree and return SESSION.

The link goes into the root of the tree, named TITLE -- or URL when there is no
title -- because a bookmark that named itself nothing would be a row of blank
space.  A link whose address the root already holds replaces that link where it
stands, so bookmarking a page twice does not make two rows that jump to the same
place.  The tree's file, when it has one, is written at once; a session whose tree
is still in memory writes nothing, which is what a test's session does."
  (unless (and (string? url) (> (string-length url) 0))
    (refuse-session 'session-add-bookmark!
                    "a bookmark's URL is a non-empty string, not ~s" url))
  (unless (or (not title) (string? title))
    (refuse-session 'session-add-bookmark!
                    "a bookmark's title is a string or #f, not ~s" title))
  (bookmark-tree-add! (session-bookmark-tree session)
                      '()
                      (make-bookmark-link url #:name (or title url)))
  session)

(define (session-bookmarks session)
  "Return the bookmark tree @var{session} owns.

The tree is the session's own value: `session-bookmarks' is how a mode, a test or
another command reads it, and the bookmark commands are how it is changed.  It
replaced the `(url . title)' pairs M2-03 kept here, because M4-05 makes the tree
the one place bookmarks live (the trees, rules 1 and 3): a list beside a tree
would be a second source of truth for the same rows."
  (%session-bookmarks session))

;; The four M2-03 commands.  Each opens the session's one prompt and each row's
;; action is an ordinary command implementation; `session-submit-prompt!' is what
;; runs the selected action when the host forwards Return.
;; The search endpoint the `search-engine` row names (M3-04's row; the browser's
;; own).  One table: the row's choices are the keys, so a settings file cannot
;; name an engine the command has no prefix for, and a test can read the same
;; mapping the command uses.
(define %search-prefixes
  '((duckduckgo . "https://duckduckgo.com/?q=")
    (startpage . "https://www.startpage.com/sp/search?query=")
    (wikipedia . "https://en.wikipedia.org/w/index.php?search=")
    (google . "https://www.google.com/search?q=")))

(define (search-prefix session)
  "Return the search endpoint @var{session}'s `search-engine` row names.

The row is a closed set, so its value is always a key of `%search-prefixes'; a
session with no configuration answers DuckDuckGo's, which is the row's own
default.  The table is the one place a prefix lives, so a choice added to the
config table is added here beside it."
  (let* ((config (%session-config session))
         (engine (or (and config (config-value config 'search-engine)) 'duckduckgo))
         (row (assq engine %search-prefixes)))
    (if row (cdr row) (cdr (assq 'duckduckgo %search-prefixes)))))

(define (search-template session)
  "Return the custom search URL template @var{session}'s configuration names, or #f.

The `search-engine-url` row is a string template with %s where the encoded query
goes; an empty string means the row is silent and `search-prefix' chooses one of
the four presets instead."
  (let* ((config (%session-config session))
         (url (and config (config-value config 'search-engine-url))))
    (and (string? url) (not (string-null? url)) url)))

(define (session-url-or-search session value)
  "Return the URL to open for @var{value} in @var{session}: the URL itself or a search.

The same classification `url-or-search' makes -- a known scheme or a host-shaped
token is a URL, anything else is a search -- with a search sent to the custom
`search-engine-url' template when the configuration sets one, and otherwise to
the preset `search-prefix' names."
  (let ((template (search-template session)))
    (if (and template (string? value) (not (string-null? (string-trim-both value))))
      (let ((trimmed (string-trim-both value)))
        (if (absolute-url? trimmed)
          trimmed
          (search-url-template template trimmed)))
      (url-or-search-with (search-prefix session) value))))

(define (open-location session)
  "Open URL or search text in the focused window.

This is the @code{open} command.  It opens a one-row prompt; typing a URL or a
search filters that row, and choosing it opens @code{http}, @code{mailto},
@code{magnet} and the other schemes in `url-schemes' as URLs while plain text
becomes a search on the engine the @code{search-engine} setting names
(DuckDuckGo by default).  The scheme list, not a per-command branch, decides:
`codeberg.org/x' is host-shaped, and `mailto:someone@example.org' and
`magnet:?xt=...' name schemes this browser already knows."
  (show-command-prompt!
   session "Open URL or search" 'location
   (lambda (query)
     ;; Classify and preview the same text the action will open: the row's
     ;; detail must not say "Search" for a URL the action would open as a URL.
     (let ((text (string-trim-both query)))
       (if (string-null? text)
         '()
         (list
          (make-prompt-row
           #:id "location"
           #:title text
           #:detail (if (absolute-url? text) "URL" "Search")
           #:preview (session-url-or-search session text)
           #:action (lambda (row)
                      (open-url session (session-url-or-search session text))))))))))

(define (switch-buffer session)
  "Switch the focused window to a buffer the session already has.

This is the @code{switch-buffer} command.  Its prompt lists every buffer any tab
shows; choosing one activates that buffer's tab when needed and focuses the pane
that already shows it, without navigating or reloading the page."
  (show-command-prompt!
   session "Switch buffer" 'buffer
   (lambda (query) (buffer-choice-rows session))))

(define (switch-buffer-here session)
  "Point the focused window at a buffer the session already has.

This is the @code{switch-buffer-here} command.  Its prompt lists every buffer any
tab shows, and choosing one points the *focused* window at it: the buffer is
shown here, without activating the tab or moving focus to another pane that
already shows it.  It is how a split's panes are combined with any buffer the
session holds; `switch-buffer' instead goes to the pane that already shows one.
A buffer on another engine gets a view of its own for this pane, and the pane is
navigated to the page the buffer is on."
  (require-send session 'command-error 'switch-buffer-here %view-show)
  (let ((window (session-window session)))
    (show-command-prompt!
     session "Switch buffer here" 'buffer
     (lambda (query) (buffer-here-choice-rows session window)))))

(define (history-search session)
  "Choose a visit from the session's history and open it again.

This is the @code{history-search} command.  Its rows are every visit in the one
session tree, depth first and oldest first, labelled with the title the engine
reported and detailed with the URL.  Choosing a row runs @code{open-url}, so the
jump is an ordinary navigation and becomes a new child of the current visit."
  (show-command-prompt!
   session "History" 'visit
   (lambda (query) (history-choice-rows session))))

(define (bookmark-jump session)
  "Choose a bookmark and open it.

This is the @code{bookmark-jump} command.  Its rows are every link in the session's
bookmark tree, depth first, labelled with the name the link was given and detailed
with the folder it sits in, so two bookmarks of the same page in two folders are
two rows a person can tell apart.  Choosing a row runs @code{open-url}, so the jump
is an ordinary navigation and becomes a new child of the current visit.  A tree
with no link opens a prompt with nothing in it rather than refusing: M-x reaches
this command whether or not anything has been bookmarked yet, and an empty list of
bookmarks is not an error in the command somebody just typed."
  (show-command-prompt!
   session "Bookmark" 'bookmark
   (lambda (query) (bookmark-choice-rows session))))

;; The prompt that lists every folder and link, for the commands that change one.
;; A tree with nothing in it refuses by name: an empty prompt would be a question
;; with no answers.
(define (bookmark-choose-node session title procedure receive)
  (let ((tree (bookmark-tree-for-writing session)))
    (unless (pair? (bookmark-tree-nodes tree))
      (refuse-command procedure "the bookmark tree is empty"))
    (show-command-prompt! session title 'bookmark
                          (lambda (query) (bookmark-node-rows tree receive)))))

(define (bookmark-add session)
  "Add the focused buffer's page to the root of the bookmark tree.

This is the @code{bookmark-add} command.  The page's address is bookmarked under
the title the engine reported, and the tree's file is written at once, because the
file is the truth (the trees, rule 3).  A page this browser composes itself --
@code{anansi:start}, @code{anansi:jobs}, @code{anansi:bookmarks} -- is refused: a
bookmark is a place to go back to, and a page the browser makes is not one."
  (bookmark-action
   (lambda ()
     (let* ((buffer (session-buffer session))
            (url (and buffer (buffer-url buffer))))
       (unless (and (string? url) (not (string-null? url)))
         (refuse-command 'bookmark-add "there is no page in this window to bookmark"))
       (when (string-prefix? "anansi:" url)
         (refuse-command 'bookmark-add
                         "~a is a page this browser composes, not a page it can bookmark"
                         url))
       (session-add-bookmark! session url #:title (buffer-title buffer))
       (bookmark-say! session (format #f "bookmarked ~a" url))))))

;; The action `bookmark-add-folder' runs on Return: create the folder at the root
;; and say so.  A blank or duplicate name is a refusal, and `bookmark-in-prompt'
;; leaves it in the echo area with the text still in the prompt.
(define (bookmark-create-folder! session text)
  (let ((name (string-trim-both text)))
    (when (string-null? name)
      (refuse-command 'bookmark-add-folder "a new folder needs a name"))
    (bookmark-tree-add! (bookmark-tree-for-writing session)
                        '()
                        (make-bookmark-folder name))
    (bookmark-say! session (format #f "created the folder /~a" name))))

(define (bookmark-add-folder session)
  "Add an empty folder to the root of the bookmark tree.

This is the @code{bookmark-add-folder} command: the name is typed into a one-line
prompt (M3-07), the folder is created at the root and the tree's file is written at
once.  The folder is a place in the tree, and `bookmark-move' is what puts a
bookmark or another folder inside it -- which is also how a tree deeper than one
folder is made."
  (show-input-prompt! session
                      "New folder name"
                      (lambda (session text)
                        (bookmark-in-prompt
                         session
                         (lambda () (bookmark-create-folder! session text))))))

(define (bookmark-delete session)
  "Delete a bookmark, or a folder and everything it holds.

This is the @code{bookmark-delete} command.  Its rows are every folder and link in
the tree, with each one's folder path beside it; deleting a folder deletes its whole
subtree, which is what the file's own nesting means.  The tree's file is written at
once."
  (bookmark-choose-node
   session
   "Delete bookmark"
   'bookmark-delete
   (lambda (path node)
     (bookmark-tree-delete! (bookmark-tree-for-writing session) path)
     (bookmark-say! session (format #f "deleted ~a" (bookmark-path-label path))))))

(define (bookmark-rename session)
  "Rename a folder or a link, choosing it in a prompt and typing the new name.

This is the @code{bookmark-rename} command.  Renaming a folder renames the path of
everything it holds, because a path is the names that lead to it; renaming a link
changes what its rows say and leaves its address, date and tags alone.  The new
name is typed into a one-line prompt, and a refusal leaves it there to be
corrected."
  (bookmark-choose-node
   session
   "Rename bookmark"
   'bookmark-rename
   (lambda (path node)
     (let ((tree (bookmark-tree-for-writing session)))
       (show-input-prompt!
        session
        (format #f "New name for ~a" (bookmark-path-label path))
        (lambda (session text)
          (bookmark-in-prompt
           session
           (lambda ()
             (let ((name (string-trim-both text)))
               (bookmark-tree-rename! tree path name)
               (bookmark-say!
                session
                (format #f "renamed ~a to ~a"
                        (bookmark-path-label path)
                        (bookmark-path-label
                         (append (bookmark-path-parent path) (list name))))))))))))))

(define (bookmark-move session)
  "Move a bookmark into another folder of the tree, typing the destination.

This is the @code{bookmark-move} command.  The node is chosen from a prompt and
the destination is typed into a one-line prompt: @code{\"\"} or @code{\"/\"} is the
root, and @code{\"Work/lisp\"} is the folder @code{lisp} inside @code{Work}.  A
folder the tree does not hold is refused by name with the text still there, a
folder moves with everything it holds, and moving a folder into itself is refused
because the tree would stop being a tree.  The tree's file is written at once."
  (bookmark-choose-node
   session
   "Move bookmark"
   'bookmark-move
   (lambda (path node)
     (let ((tree (bookmark-tree-for-writing session)))
       (show-input-prompt!
        session
        (format #f "Move ~a to: a folder path, or empty for the root"
                (bookmark-path-label path))
        (lambda (session text)
          (bookmark-in-prompt
           session
           (lambda ()
             (bookmark-tree-move! tree path (string-trim-both text))
             (bookmark-say! session
                            (format #f "moved ~a to ~a"
                                    (bookmark-path-label path)
                                    (bookmark-path-label
                                     (string-trim-both text))))))))))))

;; The lines the *Bookmarks* page holds, one per folder and link, indented by the
;; folder depth.  A link's line is its address and then its name, with its tags
;; after them, and a link whose name is its address says it once.
(define (bookmark-list-rows tree)
  (map (lambda (entry)
         (let* ((path (car entry))
                (node (cdr entry))
                (indent (make-string (* 2 (length (bookmark-path-parent path)))
                                     #\space)))
           (if (bookmark-folder? node)
             (string-append indent (bookmark-folder-name node) "/")
             (let ((url (bookmark-link-url node))
                   (name (bookmark-link-name node))
                   (tags (bookmark-link-tags node)))
               (string-append indent
                              url
                              (if (equal? name url) "" (string-append " -- " name))
                              (if (pair? tags)
                                (string-append "  ["
                                               (string-join (map symbol->string tags)
                                                            " ")
                                               "]")
                                ""))))))
       (bookmark-tree-nodes tree)))

(define (bookmark-list session)
  "Show the *Bookmarks* buffer: the whole tree, a line per folder and link.

This is the @code{bookmark-list} command.  The page is built from the tree the way
the *Jobs* buffer is built from its registry, and it is a buffer of its own, so the
page a person is reading stays a tab switch away instead of being replaced."
  (let* ((rows (bookmark-list-rows (session-bookmark-tree session)))
         (url (rows-page-url %bookmarks-buffer-name rows)))
    (show-internal-page session %bookmarks-address %bookmarks-buffer-name url)))

(define (bookmark-save session)
  "Write the bookmark tree to its file.

This is the @code{bookmark-save} command.  Every change writes the file already
(the trees, rule 3: the file is the truth), so this command is for a person who
wants to know where it is and that it happened: it writes the file, answers its
path and reports how many links are in it."
  (bookmark-action
   (lambda ()
     (let* ((tree (bookmark-tree-for-writing session))
            (file (save-bookmarks tree))
            (links (length (bookmark-tree-links tree))))
       (bookmark-say! session
                      (format #f "saved ~a bookmark~a to ~a"
                              links
                              (if (= links 1) "" "s")
                              file))))))

(define (bookmark-import session)
  "Import another browser's bookmarks file into the tree, typing its path in a prompt.

This is the @code{bookmark-import} command.  The file is read by lenkesamler's own
importer (M4-06), which chooses its reader by the file's content, so a Firefox HTML
export and this project's JSON both arrive with their folders, dates and tags; the
result is merged into the tree -- a folder of a name the tree already holds is
filled, a link it already holds is replaced -- and written to the file at once.  A
path that names no file is refused by name and the prompt keeps what was typed."
  (show-input-prompt!
   session
   "Import bookmarks from: a file path"
   (lambda (session text)
     (bookmark-in-prompt
      session
      (lambda ()
        (let ((path (string-trim-both text)))
          (when (string-null? path)
            (refuse-command 'bookmark-import "an import needs a file name"))
          (let ((links (bookmark-import-file! (bookmark-tree-for-writing session)
                                              path)))
            (bookmark-say! session
                           (format #f "imported ~a bookmark~a from ~a"
                                   links
                                   (if (= links 1) "" "s")
                                   path)))))))))

(define (bookmark-export session)
  "Write the bookmark tree to a file in one of the export modes.

This is the @code{bookmark-export} command.  It asks for the mode first -- scheme,
html, xbel, org, markdown, csv or json -- and then for the destination path, so a
mode the exporter does not have is refused before a path is typed.  The document is
lenkesamler's renderer (M4-06), written atomically, and the path is reported."
  (show-input-prompt!
   session
   (format #f "Export as one of: ~a"
           (string-join (map symbol->string (bookmark-export-modes)) ", "))
   (lambda (session text)
     (bookmark-in-prompt
      session
      (lambda ()
        (let ((name (string-downcase (string-trim-both text))))
          (unless (bookmark-export-mode? (string->symbol name))
            (refuse-command 'bookmark-export
                            "~a is not an export mode; the modes are ~a"
                            text
                            (string-join (map symbol->string
                                              (bookmark-export-modes))
                                         ", ")))
          (let ((mode (string->symbol name)))
            (show-input-prompt!
             session
             (format #f "Write the ~a export to: a file path" mode)
             (lambda (session text)
               (bookmark-in-prompt
                session
                (lambda ()
                  (let ((path (string-trim-both text)))
                    (when (string-null? path)
                      (refuse-command 'bookmark-export
                                      "an export needs a file name"))
                    (bookmark-export-file (session-bookmark-tree session)
                                          path
                                          mode)
                    (bookmark-say! session
                                   (format #f "exported the bookmarks as ~a to ~a"
                                           mode
                                           path))))))))))))))

;; Every command M-x can reach, as prompt rows.  A command whose interactive spec
;; asks for arguments is listed too, because hiding it would make M-x disagree with
;; the registry and the manual; what a person types after its name is its arguments,
;; so `M-x tab-new example.org' is one line and one row (see
;; `command-arguments-from-text').
;;
;; How well a command's NAME matches what a person typed into M-x, as a small number:
;; 0 for the name itself, 1 for a name that starts with the query, and 2 for one that
;; merely contains it.  It is what makes `M-x open RET` run `open` instead of the
;; alphabetically earlier `download-open`: typing a whole command name is a statement
;; about which command is meant, and a substring match somewhere in the middle is not a
;; claim on it.  Within one rank the names stay alphabetical, so the order is stable.
(define (command-match-rank query name)
  (let* ((query (string-downcase query))
         (name (string-downcase name)))
    (cond
      [(string=? query name) 0]
      [(string-prefix? query name) 1]
      [else 2])))

(define (command-choice-less? query left right)
  (let ((left-rank (command-match-rank query (prompt-row-title left)))
        (right-rank (command-match-rank query (prompt-row-title right))))
    (cond
      [(< left-rank right-rank) #t]
      [(> left-rank right-rank) #f]
      [else (string<? (prompt-row-title left) (prompt-row-title right))])))

;; The two halves of what a person typed into M-x: the command's name and the text
;; after it.  `tab-new example.org' is the command `tab-new' and the argument text
;; `example.org'; a line with no space is all name and no argument text.  Splitting
;; here rather than in the filter is what lets a name be matched exactly while its
;; arguments stay free text -- a URL is not something a name match should cut up.
(define (command-query-parts query)
  (let* ((trimmed (string-trim-both query))
         (space (string-index trimmed #\space)))
    (if space
      (cons (substring trimmed 0 space)
            (string-trim-both (substring trimmed (+ space 1) (string-length trimmed))))
      (cons trimmed ""))))

;; The words that name what a command asks for, in the order it asks them: "URL" for
;; one question and "Number and Engine" for two.  A row and a refusal both read it, so
;; a person is told what to type next rather than which symbol is wrong.
(define (command-argument-words command)
  (string-join (map argument-kind-prompt (command-interactive-spec command)) " and "))

;; An answer to a question of KIND that would be accepted, for the sentence that says
;; where an argument goes.  A person typing an argument for the first time is shown one
;; that works instead of a placeholder whose shape they have to guess.
(define (argument-kind-example kind)
  (case kind
    [(url) "https://example.org/"]
    [(number) "1.0"]
    [(engine) "chromium"]
    [(id) "1"]
    [else (refuse-command 'execute-extended-command
                          "~s is not an argument kind; the kinds are ~s"
                          kind
                          (argument-kinds))]))

;; The example answers TEXT would hold for COMMAND, one per argument it asks for.
(define (command-argument-examples command)
  (string-join (map argument-kind-example (command-interactive-spec command)) " "))

;; The arguments TEXT spells for COMMAND, one per argument its interactive spec asks
;; for and each checked against its kind.
;;
;; The answers are the words of TEXT, one per question, in the order the questions are
;; asked, so a line with a word too many or too few is refused by name instead of one
;; answer being quietly dropped or two being run together -- an address with a space in
;; it is a malformed address, not a second question's answer.  A number arrives as text
;; and is handed over as a number, because `tab-move 2' and `zoom 1.5' take a count and
;; a factor, not a string.  Empty text is the refusal a person meets when they choose an
;; argument-taking command by name alone: it names the arguments and shows a line that
;; would work, which is the whole of what this core can say about a prompt it cannot
;; open.
(define (command-arguments-from-text command text)
  (let* ((name (command-name command))
         (kinds (command-interactive-spec command))
         (words (string-tokenize (or text ""))))
    (when (null? words)
      (refuse-command
       'execute-extended-command
       (string-append "the command ~s asks for its " (command-argument-words command)
                      " after its name, as in \"~s ~a\"")
       name
       name
       (command-argument-examples command)))
    (unless (= (length words) (length kinds))
      (refuse-command
       'execute-extended-command
       (string-append "the command ~s asks for its " (command-argument-words command)
                      " after its name, as in \"~s ~a\", and ~a were typed")
       name
       name
       (command-argument-examples command)
       (length words)))
    (map (lambda (kind word)
           (unless (argument-value-valid? kind word)
             (refuse-command
              'execute-extended-command
              "the ~a read for the command ~a is not one: ~a"
              (argument-kind-prompt kind)
              name
              word))
           (if (eq? kind 'number) (string->number word) word))
         kinds
         words)))

;; Every key the session's current keymap binds to COMMAND, as canonical
;; sequences.  A command can have more than one (reload is `g' and `F5'), and an
;; empty list is a command the current scheme leaves to M-x.
(define (command-key-map session)
  "Return a hash of command name to the keys that run it, in key order.

The map is built from one composed keymap, not one per command: composing is the
expensive half of the palette's annotation, and a palette that asked for the
keymap once per row spent a second and a half on an M-x that should open now.
Only commands with a binding have an entry, and the keys keep the order
`keymap-bindings' sorts them in.

@example
(hash-ref (command-key-map session) 'reload)
@result{} (\"F5\" \"g\")
@end example"
  (let ((map (make-hash-table)))
    (for-each (lambda (binding)
                (let ((command (cdr binding)))
                  (hash-set! map command
                             (append (or (hash-ref map command) '())
                                     (list (car binding))))))
              (keymap-bindings (session-keymap session)))
    map))

;; The annotation a command's row carries: the keys it runs on when the current
;; scheme binds it, or what it asks for when it is reachable only by name.  This
;; is the fact Marginalia is for -- a person sees that the row they are about to
;; choose also answers to a key they already know.  KEYS is the command's entry in
;; `command-key-map', so the annotation does not compose a keymap of its own.
(define (command-annotation keys command)
  (let ((kinds (command-interactive-spec command)))
    (cond
      [(pair? keys) (marginalia-keys keys)]
      [(pair? kinds) (string-append "type " (command-argument-words command))]
      [else ""])))

;; One prompt row for COMMAND in the palette's list, with no arguments typed: the
;; name, and the first line of its docstring beside it.  A command that asks for
;; arguments says what to type after its name here, because choosing the row by name
;; alone cannot run it.
(define (command-choice-row session keys command)
  (let* ((name (command-name command))
         (kinds (command-interactive-spec command))
         (summary (command-documentation-summary (command-documentation command))))
    (make-prompt-row
     #:id (string-append "command-" (symbol->string name))
     #:title (symbol->string name)
     #:detail (if (pair? kinds)
                (string-append summary
                               " (type its "
                               (command-argument-words command)
                               " after the name)")
                summary)
     #:annotation (command-annotation keys command)
     #:preview (command-documentation command)
     #:action (if (pair? kinds)
                (lambda (row)
                  (call-interactively session name
                                      #:arguments
                                      (command-arguments-from-text command #f)))
                (lambda (row) (call-interactively session name))))))

;; The one row for a line that names a command and then spells its arguments:
;; `tab-new example.org'.  The row's title is the line itself, for two reasons that
;; are one: the prompt keeps only the rows whose title or detail holds what was
;; typed, so a row titled `tab-new' would not survive the query `tab-new
;; example.org'; and the line is what will run, so showing it is closer to the
;; truth than showing a name alone.  The argument text is checked in the action,
;; as it is for every row, so a wrong count or a wrong kind is a refusal in the
;; echo area with the palette still open.
(define (command-line-row session keys command query text)
  (let ((name (command-name command)))
    (make-prompt-row
     #:id (string-append "command-line-" (symbol->string name))
     #:title query
     #:detail (command-documentation-summary (command-documentation command))
     #:annotation (command-annotation keys command)
     #:preview (command-documentation command)
     #:action (lambda (row)
                (call-interactively session name
                                    #:arguments
                                    (command-arguments-from-text command text))))))

(define* (command-choice-rows session query #:optional keys)
  (let* ((registry (session-registry session))
         (parts (command-query-parts query))
         (typed-name (car parts))
         (argument-text (cdr parts))
         (named (and (> (string-length typed-name) 0)
                  (command-registry-ref registry (string->symbol typed-name))))
         ;; One composed keymap answers the annotations of every row (the
         ;; palette's latency): composing it inside the row builder made M-x wait
         ;; a second and a half for seventy-seven compositions of the same map.
         ;; `M-x' passes the map it built when the prompt opened, so typing costs
         ;; rows and ranking and no composition at all.
         (keys (or keys (command-key-map session))))
    ;; `M-x tab-new example.org' is one row: the name is a command that asks for
    ;; arguments, so the rest of the line spells its answers.  Everything else is
    ;; every interactive command, ranked by the typed name and then filtered by
    ;; the prompt's orderless matcher.  The prompt is the only matcher on purpose:
    ;; a command's key and site live in its annotation, so a name prefilter here
    ;; would keep `M-x' from finding the command it names.
    (if (and named
          (pair? (command-interactive-spec named))
          (not (string-null? argument-text)))
      (list (command-line-row session (hash-ref keys (command-name named))
                              named query argument-text))
      (sort (map (lambda (command)
                   (command-choice-row session (hash-ref keys (command-name command))
                                       command))
                 (filter (lambda (command)
                           (command-interactive-spec command))
                         (command-registry-completions registry "")))
            (lambda (left right) (command-choice-less? typed-name left right))))))

(define (execute-extended-command session)
  "Read a command name and its arguments, and run the command the registry holds.

This is the @code{M-x} command.  It opens a prompt listing every command with an
interactive spec, in alphabetical order and with the first line of each docstring
beside its name.  It shows ten matches at a time; the list scrolls as the
selection moves, so every command is reachable with the arrow keys.  Typing
filters by command name, so an exact name sorts ahead of its longer prefixes.  A
command that takes arguments is given
them on the same line -- @code{tab-new example.org}, @code{switch-engine webkit}
-- one word per argument after the name, and choosing the row runs it with them.
Choosing an argument-taking command by name alone refuses by name and says what
to type, which is as far as this core can go without an argument prompt.  Choose
a row and it runs the same @code{call-interactively} a key or @code{M-x} runs."
  (let ((keys (command-key-map session)))
    (show-command-prompt!
     session "Execute command" 'command
     (lambda (query) (command-choice-rows session query keys))
     #:limit 10)))

;; One source's rows, made unique and labelled for a prompt that combines
;; several.  The label prefixes each id, because two sources may name their rows
;; from the same numbering, and it leads the annotation, because a mixed list
;; must say where a row came from.
(define (consult-source-rows label rows)
  (map (lambda (row)
         (prompt-row-with-annotation
          (prompt-row-with-id row
                              (format #f "~a-~a" label (prompt-row-id row)))
          (marginalia-join (list label (prompt-row-annotation row)))))
       rows))

;; One prompt over SOURCES, each a `(label . rows-procedure)' pair.  The rows of
;; a source are labelled with its name so a mixed list says where a row came
;; from, and the prompt is the session's one open prompt, refreshed before it is
;; published.  Every consult command builds its prompt here, so the titles, the
;; source labels and the row labelling cannot drift between them.
(define* (consult-prompt session title sources #:key (limit 20))
  (let ((prompt (make-prompt #:title title #:limit limit)))
    (for-each
     (lambda (source)
       (prompt-add-source!
        prompt (car source)
        (lambda (query deliver)
          (consult-source-rows (car source) ((cdr source) query)))))
     sources)
    (prompt-refresh! prompt)
    (session-show-prompt! session prompt)
    prompt))

;; The five sources `consult' composes, in the order a person reads them: where
;; the browser is, where it can go, where it has been, what it can do and what
;; it wrote.
(define (consult-sources session)
  (list (cons 'buffer
              (lambda (query) (buffer-choice-rows session)))
        (cons 'bookmark
              (lambda (query) (bookmark-choice-rows session)))
        (cons 'history
              (lambda (query) (history-choice-rows session)))
        (cons 'command
              (lambda (query) (command-choice-rows session query)))
        (cons 'download
              (lambda (query)
                (download-choice-rows session 'completed download-open-one)))))

;; The four sources that are places to open: everything `consult' offers except
;; the commands, which are run rather than opened.
(define (consult-open-sources session)
  (list (cons 'buffer
              (lambda (query) (buffer-choice-rows session)))
        (cons 'bookmark
              (lambda (query) (bookmark-choice-rows session)))
        (cons 'history
              (lambda (query) (history-choice-rows session)))
        (cons 'download
              (lambda (query)
                (download-choice-rows session 'completed download-open-one)))))

;; The one row `consult-search' adds for a non-empty query: the text searched
;; the way `open' would search it, so `M-s r' can turn a query into a web search
;; without leaving the prompt.  An empty query adds no row: there is nothing to
;; search for yet.
(define (consult-web-search-rows session query)
  (let ((text (string-trim-both query)))
    (if (string-null? text)
      '()
      (let ((url (session-url-or-search session text)))
        (list (make-prompt-row
               #:id "search-web"
               #:title (format #f "Search for ~a" text)
               #:detail url
               #:annotation "web"
               #:preview url
               #:action (lambda (row) (open-url session url))))))))

(define (consult session)
  "Search every place a person goes, and every command, in one prompt.

This is the @code{consult} command: one vertical list whose sources are the
session's buffers, bookmarks, history, commands and finished downloads.  It is
the multi-source half of the completion stack; each row keeps the preview and
action its own command gives it, its id is prefixed with its source so marks and
refreshes cannot confuse two rows, and its annotation says the source and the
fact that command knows (a buffer's engine, a visit's site, a command's key).
Typing is orderless -- words match in any order -- and the title's match outranks
a detail's, so a buffer named after what was typed comes before a visit whose
detail merely mentions it.  Choosing a row runs the same action the dedicated
command would: `switch-buffer' for a buffer, `open-url' for a visit or bookmark,
`call-interactively' for a command, and `download-open' for a file."
  (consult-prompt session "Consult" (consult-sources session)))

(define (consult-open session)
  "Open a place in the focused window, chosen from buffers, bookmarks, history and downloads.

This is the @code{consult-open} command, bound to @code{M-s l} in the emacs
scheme.  It is the open half of @code{consult}: one prompt over the session's
buffers, bookmarks, history and finished downloads, each row's annotation naming
its source, and choosing a row runs the same action the dedicated command would
-- a buffer activates its tab, a visit or bookmark opens its URL through
`open-url', and a finished download asks the host to open the file.  Commands are
not offered here; `M-x' and `consult-search' list them."
  (consult-prompt session "Consult open" (consult-open-sources session)))

(define (consult-search session)
  "Search places, commands and the web in one prompt that updates as you type.

This is the @code{consult-search} command, bound to @code{M-s r} in the emacs
scheme.  It is the interactive half of the completion stack: every character you
type narrows buffers, bookmarks, history, commands and finished downloads, and a
non-empty query adds one row that searches the web for it on the engine the
@code{search-engine} setting names, the same classification `open' makes.
Choosing a place opens it, choosing a command runs it, and choosing the search
row opens the search in the focused window."
  (consult-prompt
   session "Consult search"
   (append (consult-sources session)
           (list (cons 'search
                       (lambda (query) (consult-web-search-rows session query)))))))

;; ====== Character and emoji pickers (C-x 8) ======

;; One prompt row for a character or emoji ENTRY.  The glyph leads the title and
;; the name follows it, the detail names the group and alias words, the
;; annotation is the code-point label, and the preview repeats all of it on one
;; line.  The action inserts the glyph at the page's caret through one
;; `evaluate' script and leaves a sentence in the echo area; a page with no
;; focused editable element refuses by name and the prompt stays open for
;; another try.
(define* (picker-row session procedure entry #:key (detail #f))
  (make-prompt-row
   #:id (format #f "picker-~a" (character-entry-id entry))
   #:title (character-entry-title entry)
   #:detail (or detail (character-entry-detail entry))
   #:annotation (character-entry-annotation entry)
   #:preview (character-entry-preview entry)
   #:action (lambda (row)
              (session-insert-character! session procedure entry))))

;; Insert ENTRY's glyph at the caret of SESSION's focused page and say so.
(define (session-insert-character! session procedure entry)
  (let* ((view (session-page-view session procedure))
         (glyph (character-entry-glyph entry))
         (outcome (session-evaluate! session procedure view
                                     (insert-text-script glyph)
                                     #:purpose "insert")))
    (cond
      [(equal? outcome "inserted")
       (session-say! session
                     (format #f "inserted ~a ~a (~a)"
                             glyph
                             (character-entry-name entry)
                             (character-entry-label entry)))
       entry]
      [(equal? outcome "no-editable")
       (refuse-command
        procedure
        "the page has no focused text field to insert ~a into"
        glyph)]
      [else
        (refuse-command procedure
                        "the page answered the insert script with ~s"
                        outcome)])))

;; The character picker's rows for QUERY: the curated matches plus, when the
;; query parses as a code point, that character at the front.  The code-point
;; row's detail carries the query as it was typed, so a spelling such as
;; `#x2014' survives the prompt's own orderless filter as well as the source's.
(define (character-picker-rows session query)
  (let* ((text (string-trim-both (or query "")))
         (code-point (parse-code-point text))
         (exact (and code-point (character-entry-for-code-point code-point)))
         (exact-id (and exact (character-entry-id exact))))
    (map (lambda (entry)
           (picker-row session
                       'insert-char
                       entry
                       #:detail (if (and exact-id
                                      (string=? exact-id
                                                (character-entry-id entry)))
                                  (format #f "~a (~a)"
                                          (character-entry-detail entry)
                                          text)
                                  #f)))
         (character-entries-for-query query))))

;; The emoji picker's rows for QUERY: the curated emoji whose name, group,
;; alias words or code points match, in table order.
(define (emoji-picker-rows session query)
  (map (lambda (entry) (picker-row session 'insert-emoji entry))
       (emoji-entries-for-query query)))

(define (insert-char session)
  "Insert a Unicode character in the focused page's editable field.

This is the @code{insert-char} command, bound to @code{C-x 8 RET} in the emacs
scheme as Emacs binds it.  It opens one prompt over a curated table of common
characters -- accents, dashes, quotations, spaces, currency, mathematics,
arrows, Greek, fractions, box drawing and symbols -- searchable by name, alias
or code point.  A code point typed as hex (@code{2014}, @code{#x2014},
@code{U+2014}) or decimal (@code{#d8212}) adds that character at the top even
when no table holds it.  The
preview shows the glyph, name, code points and aliases; choosing a row inserts
the character at the caret of the page's focused editable field and says so in
the echo area.  A page with no focused editable field refuses by name."
  (show-command-prompt!
   session "Insert character" 'character
   (lambda (query) (character-picker-rows session query))
   #:limit 12))

(define (insert-emoji session)
  "Insert an emoji in the focused page's editable field.

This is the @code{insert-emoji} command, bound to @code{C-x 8 e} in the emacs
scheme.  It opens one prompt over a curated table of emoji grouped as smileys,
gestures and people, animals and nature, food and drink, travel and places,
activities, objects, symbols and flags.  A query matches a row's name, group,
alias words or code points, so @code{grin}, @code{heart love} and
@code{U+1F600} each find the rows a person means.  Choosing a row inserts the
emoji at the caret of the page's focused editable field and says so in the echo
area; a page with no focused editable field refuses by name."
  (show-command-prompt!
   session "Insert emoji" 'emoji
   (lambda (query) (emoji-picker-rows session query))
   #:limit 15))

;; The commands the core ships.  Each one is an ordinary command: a name, an
;; argument spec, a docstring, an interactive spec and an implementation, and
;; each is registered through the same
;; `define-command' a mode will use, so neither the docs rule nor the
;; interactive rule has an exception for the core's own commands.
;;
;; `open-url' asks for a URL, `zoom' asks for a factor, and `reload', `stop',
;; `restart' and the three layout commands ask for nothing, which is exactly what
;; their interactive specs say; they still carry `#:interactive '()` and not the
;; default, because the difference is whether `M-x' can offer them at all
;; (the hackability contract, item 4).  Commands whose specs take arguments are offered too,
;; and their arguments are the words typed after their name: `M-x open-url
;; example.org' is one line, one row and one command.
(define (register-built-in-commands! session)
  (let ((registry (session-registry session)))
    (define-command registry 'open-url '(url)
                    "Open URL in the focused window, creating its buffer and view."
                    open-url
                    #:interactive '(url))
    (define-command registry 'open '()
                    "Open a URL or search text, choosing from a prompt."
                    open-location
                    #:interactive '())
    (define-command registry 'switch-buffer '()
                    "Switch the focused window to another buffer."
                    switch-buffer
                    #:interactive '())
    (define-command registry 'buffer-activate '(id)
                    "Make the buffer ID the focused buffer, activating its tab."
                    buffer-activate
                    #:interactive '(id))
    (define-command registry 'history-search '()
                    "Choose a visit from the session's history and open it."
                    history-search
                    #:interactive '())
    (define-command registry 'history-list '()
                    "Show the *History* buffer: every visit, newest first."
                    history-list
                    #:interactive '())
    (define-command registry 'bookmark-jump '()
                    "Choose a bookmark and open it."
                    bookmark-jump
                    #:interactive '())
    (define-command registry 'execute-extended-command '()
                    "Read a command name and run it from the registry."
                    execute-extended-command
                    #:interactive '())
    (define-command registry 'consult '()
                    "Search buffers, bookmarks, history and commands in one prompt."
                    consult
                    #:interactive '())
    (define-command registry 'consult-open '()
                    "Open a place, choosing from buffers, bookmarks, history and downloads."
                    consult-open
                    #:interactive '())
    (define-command registry 'consult-search '()
                    "Search places, commands and the web in one prompt as you type."
                    consult-search
                    #:interactive '())
    (define-command registry 'insert-char '()
                    "Insert a Unicode character in the focused page's editable field."
                    insert-char
                    #:interactive '())
    (define-command registry 'insert-emoji '()
                    "Insert an emoji in the focused page's editable field."
                    insert-emoji
                    #:interactive '())
    (define-command registry 'context-menu '()
                    "Open the context menu for the focused page."
                    context-menu
                    #:interactive '())
    ;; Element hints and the page's outline (ADR-094).  Each takes no argument:
    ;; the page supplies the rows, so `M-x' reaches every one of them.
    (define-command registry 'hint '()
                    "Label the page's links, buttons and fields and follow the one you pick."
                    hint
                    #:interactive '())
    (define-command registry 'hint-new-tab '()
                    "Label the focused page's links and open the one you pick in a new tab."
                    hint-new-tab
                    #:interactive '())
    (define-command registry 'jump-heading '()
                    "List the focused page's headings and scroll to the one you pick."
                    jump-heading
                    #:interactive '())
    ;; The cheat sheet: every binding the focused buffer's grammar has.
    (define-command registry 'describe-bindings '()
                    "List every key binding of the focused buffer's grammar in the echo area."
                    describe-bindings
                    #:interactive '())
    (define-command registry 'reload '()
                    "Load the focused window's URL again, replacing the page it shows."
                    reload
                    #:interactive '())
    ;; M3-05: the configuration is read again on demand, and its log is
    ;; readable.  Both take no argument, so `M-x' can reach every one of them.
    (define-command registry 'reload-config '()
                    "Read the configuration file again and apply the settings it names."
                    reload-config
                    #:interactive '())
    (define-command registry 'messages '()
                    "Show the *Messages* log in the echo area."
                    messages
                    #:interactive '())
    (define-command registry 'stop '()
                    "Stop the load in the focused window, if it is loading."
                    stop
                    #:interactive '())
    (define-command registry 'restart '()
                    "Restart the focused page after its renderer crashed."
                    restart
                    #:interactive '())
    (define-command registry 'back '()
                    "Go back to the visit before the focused buffer's page."
                    back
                    #:interactive '())
    (define-command registry 'forward '()
                    "Go forward to the newest visit from the focused buffer's page."
                    forward
                    #:interactive '())
    (define-command registry 'visit-tree '()
                    "Render the focused buffer's visit tree as chrome rows."
                    visit-tree
                    #:interactive '())
    (define-command registry 'describe-mode '()
                    "Describe the modes enabled in the focused buffer."
                    describe-mode
                    #:interactive '())
    ;; ADR-109: the modes a site turns on.  Each takes no argument -- its prompt
    ;; supplies the row -- so `M-x' reaches every one of them.
    (define-command registry 'auto-rule-add '()
                    "Add a rule that enables modes on a host or URL prefix."
                    auto-rule-add
                    #:interactive '())
    (define-command registry 'auto-rule-delete '()
                    "Remove a rule this session added, choosing from the rules in force."
                    auto-rule-delete
                    #:interactive '())
    (define-command registry 'list-auto-rules '()
                    "List the auto-rules in force and what each matches."
                    list-auto-rules
                    #:interactive '())
    (define-command registry 'describe-key '()
                    "Describe what a key sequence does, reading the sequence in a prompt."
                    describe-key-command
                    #:interactive '())
    ;; The faces (M3-06): what the chrome's text looks like, and what a person
    ;; can read about it.  Both take no argument, so `M-x' can reach them.
    (define-command registry 'describe-face '()
                    "Describe a face: its documentation and both themes' attributes."
                    describe-face
                    #:interactive '())
    (define-command registry 'list-faces '()
                    "Show every face and its documentation in the echo area."
                    list-faces
                    #:interactive '())
    (define-command registry 'ui-preset '()
                    "Change the browser's interface, keys and look to a named preset."
                    ui-preset
                    #:interactive '())
    ;; The appearance commands: the frosted glass switch and the rows that shape
    ;; it, each reachable from M-x without editing a file.  The two numeric rows
    ;; ask for a whole number after the command's name, as `zoom' asks for its
    ;; factor; the accent colour reads a line in the prompt.
    (define-command registry 'enable-frosted-glass '()
                    "Turn the chrome's frosted glass on and republish the faces."
                    enable-frosted-glass
                    #:interactive '())
    (define-command registry 'disable-frosted-glass '()
                    "Turn the chrome's frosted glass off and republish the faces."
                    disable-frosted-glass
                    #:interactive '())
    (define-command registry 'toggle-frosted-glass '()
                    "Turn the chrome's frosted glass on or off, whichever it is not."
                    toggle-frosted-glass
                    #:interactive '())
    (define-command registry 'set-blur '(blur)
                    "Set the frosted glass blur radius in pixels, from 0 through 64."
                    set-blur
                    #:interactive '(number))
    (define-command registry 'set-chrome-opacity '(opacity)
                    "Set the chrome's translucency as a percentage, from 20 through 100."
                    set-chrome-opacity
                    #:interactive '(number))
    (define-command registry 'set-ui-scale '(scale)
                    "Set the chrome's UI scale as a percentage, from 50 through 300."
                    set-ui-scale
                    #:interactive '(number))
    (define-command registry 'set-accent-color '()
                    "Read a CSS colour in a prompt and use it as the chrome's accent."
                    set-accent-color
                    #:interactive '())
    (define-command registry 'toggle-which-key '()
                    "Show the which-key panel, or hide it if it is showing."
                    toggle-which-key
                    #:interactive '())
    (define-command registry 'set-theme '()
                    "Choose the chrome's theme from light, dark and system."
                    set-theme
                    #:interactive '())
    (define-command registry 'describe-policy '()
                    "Describe the policy bundle: keys, events, prompt, chrome and the rest."
                    describe-policy
                    #:interactive '())
    ;; The jobs (M3-09): what the browser is running in the background, and how to
    ;; stop one.  Both take no argument, so `M-x' reaches every one of them.
    (define-command registry 'jobs '()
                    "Show the *Jobs* buffer: every job watched and how it ended."
                    jobs
                    #:interactive '())
    (define-command registry 'check-bookmarks '()
                    "Check every bookmark's link as a job, and report where each leads."
                    check-bookmarks
                    #:interactive '())
    ;; The sitemap reading (M6-07): the focused site's sitemap as a job, and the
    ;; pages the outline it writes offers as one prompt.  It takes no argument,
    ;; like the other job commands, so `M-x' reaches it.
    (define-command registry 'sitemap '()
                    "Read the focused site's sitemap as a job and offer its pages."
                    sitemap
                    #:interactive '())
    (define-command registry 'checks '()
                    "Show the *Checks* buffer: what the last link check found."
                    checks
                    #:interactive '())
    (define-command registry 'job-cancel '()
                    "Choose a running job and cancel it."
                    job-cancel
                    #:interactive '())
    ;; The downloads (M4-09): the files this session wrote, and the three things a person
    ;; does with one.  All four take no argument, so `M-x' reaches every one of them.
    (define-command registry 'downloads '()
                    "Show the *Downloads* buffer: every file downloaded, and how it ended."
                    downloads
                    #:interactive '())
    (define-command registry 'download-cancel '()
                    "Choose a running download and cancel it."
                    download-cancel
                    #:interactive '())
    (define-command registry 'download-open '()
                    "Choose a finished download and open it."
                    download-open
                    #:interactive '())
    (define-command registry 'download-reveal '()
                    "Choose a finished download and show it in the file manager."
                    download-reveal
                    #:interactive '())
    ;; The privacy surface (M5): decisions and certificate exceptions.  All six
    ;; take no argument, so `M-x' reaches every one of them.
    (define-command registry 'permission-decision '()
                    "Ask for a permission on the focused page and remember the answer."
                    permission-decision
                    #:interactive '())
    (define-command registry 'permissions '()
                    "Show every permission this session remembers."
                    permissions
                    #:interactive '())
    (define-command registry 'permission-revoke '()
                    "Choose a remembered permission and revoke it."
                    permission-revoke
                    #:interactive '())
    (define-command registry 'certificate-exceptions '()
                    "Show every certificate exception this session remembers."
                    certificate-exceptions
                    #:interactive '())
    (define-command registry 'certificate-exception-add '()
                    "Accept the focused https page's certificate for a chosen time."
                    certificate-exception-add
                    #:interactive '())
    (define-command registry 'certificate-exception-remove '()
                    "Choose a certificate exception and remove it."
                    certificate-exception-remove
                    #:interactive '())
    ;; The password manager (M5-03): one command to fill a saved login, one to
    ;; save the page's form, and one to list what the backend has.  All three
    ;; take no argument, so `M-x' reaches them.
    (define-command registry 'password-fill '()
                    "Fill a saved login for the focused page."
                    password-fill
                    #:interactive '())
    (define-command registry 'password-save '()
                    "Save the focused page's username and password through the backend."
                    password-save
                    #:interactive '())
    (define-command registry 'password-list '()
                    "Show the saved logins for the focused page."
                    password-list
                    #:interactive '())
    (define-command registry 'tab-new '(url)
                    "Open URL in a new tab, as a child of the active tab by policy."
                    tab-new
                    #:interactive '(url))
    (define-command registry 'new-tab '()
                    "Open a new tab showing the start page."
                    new-tab
                    #:interactive '())
    (define-command registry 'tab-close '()
                    "Close the active tab's branch, keeping a tab to show."
                    tab-close
                    #:interactive '())
    (define-command registry 'tab-next '()
                    "Make the next visible tab in strip order active."
                    tab-next
                    #:interactive '())
    (define-command registry 'tab-previous '()
                    "Make the previous visible tab in strip order active."
                    tab-previous
                    #:interactive '())
    (define-command registry 'tab-move '(offset)
                    "Move the active tab a whole number of places among its siblings."
                    tab-move
                    #:interactive '(number))
    (define-command registry 'tab-reparent '()
                    "Choose a new parent for the active tab in the tree."
                    tab-reparent
                    #:interactive '())
    (define-command registry 'tab-switch '()
                    "Choose a tab from the whole tree and make it active."
                    tab-switch
                    #:interactive '())
    (define-command registry 'tab-activate '(id)
                    "Make the tab ID active, revealing it in the strip."
                    tab-activate
                    #:interactive '(id))
    (define-command registry 'tab-group '()
                    "Put the active tab in a new named group."
                    tab-group
                    #:interactive '())
    (define-command registry 'tab-group-rename '()
                    "Rename the group around the active tab."
                    tab-group-rename
                    #:interactive '())
    (define-command registry 'tab-rename '()
                    "Give the active tab a custom name."
                    tab-rename
                    #:interactive '())
    (define-command registry 'tab-toggle-collapse '()
                    "Collapse or expand the active tab's branch or group."
                    tab-toggle-collapse
                    #:interactive '())
    (define-command registry 'tab-pin '()
                    "Pin or unpin the active tab."
                    tab-pin
                    #:interactive '())
    (define-command registry 'tab-unload '()
                    "Release the active tab's views, keeping its page and layout."
                    tab-unload
                    #:interactive '())
    (define-command registry 'tab-reopen '()
                    "Reopen the branch closed most recently and make its tab active."
                    tab-reopen
                    #:interactive '())
    (define-command registry 'zoom '(factor)
                    "Zoom the focused page, where 1.0 is the page's own size."
                    zoom
                    #:interactive '(number))
    ;; Paging the focused view.  Both take no argument: the step is most of the
    ;; pane's own height, which the core reads from its frame layout.
    (define-command registry 'scroll-page-down '()
                    "Scroll the focused page down by most of one pane."
                    scroll-page-down
                    #:interactive '())
    (define-command registry 'scroll-page-up '()
                    "Scroll the focused page up by most of one pane."
                    scroll-page-up
                    #:interactive '())
    ;; Jumping to the ends of the page.  The page script scrolls the document's
    ;; own scrolling element; these take no argument and are bound in every
    ;; scheme, so M-x, HOME/END, M-< / M->, C-HOME / C-END and gg / G reach them.
    (define-command registry 'scroll-to-top '()
                    "Scroll the focused page to its top."
                    scroll-to-top
                    #:interactive '())
    (define-command registry 'scroll-to-end '()
                    "Scroll the focused page to its end."
                    scroll-to-end
                    #:interactive '())
    ;; The page search (M2-04).  None of the six asks for an argument: the query
    ;; is typed into the prompt `find-in-page' opens, and the options are toggles,
    ;; so `#:interactive '()` is the spec that says M-x can reach every one.
    (define-command registry 'find-in-page '()
                    "Search the focused page for text, reading the query in a prompt."
                    find-in-page
                    #:interactive '())
    (define-command registry 'find-in-page-backward '()
                    "Search the focused page backward, reading the query in a prompt."
                    find-in-page-backward
                    #:interactive '())
    (define-command registry 'find-next '()
                    "Move to the next match of the focused buffer's last search."
                    find-next
                    #:interactive '())
    (define-command registry 'find-previous '()
                    "Move to the previous match of the focused buffer's last search."
                    find-previous
                    #:interactive '())
    (define-command registry 'find-toggle-case '()
                    "Make the page search distinguish upper and lower case, or fold case again."
                    find-toggle-case
                    #:interactive '())
    (define-command registry 'find-toggle-regex '()
                    "Read the page search as a regular expression, or as literal text."
                    find-toggle-regex
                    #:interactive '())
    (define-command registry 'switch-engine '(engine)
                    "Recreate the focused buffer's views on another rendering engine."
                    switch-engine
                    #:interactive '(engine))
    ;; The proxy contexts (M5-04).  The commands take no argument because the
    ;; endpoint is the model's default; a caller that needs another one builds a
    ;; context with `proxy-tor-context' and applies it from Scheme.
    (define-command registry 'proxy-tor '()
                    "Route the focused page through Tor at 127.0.0.1:9050."
                    proxy-tor
                    #:interactive '())
    (define-command registry 'proxy-direct '()
                    "Return the focused page to the engine's direct connection."
                    proxy-direct
                    #:interactive '())
    (define-command registry 'proxy-state '()
                    "Say which network route the focused page uses."
                    proxy-state
                    #:interactive '())
    ;; Clearing site data (M5-05).  It acts on the focused origin and reports the counts
    ;; the engine removed; an engine without the capability refuses by name.
    (define-command registry 'clear-storage '()
                    "Clear cookies, local storage, cache and service workers for this page."
                    clear-storage
                    #:interactive '())
    ;; Saving the page (M6-01).  One command asks for one path; its suffix chooses
    ;; the PDF or BMP writer, so a person does not choose a format twice.
    (define-command registry 'save-page '()
                    "Save the focused page as a PDF or a BMP screenshot."
                    save-page
                    #:interactive '())
    ;; The engine capability matrix's named refusals (M6-01): an engine operation this build has
    ;; no adapter for is a command that refuses with the engine's sentence, not
    ;; a key that does nothing.
    (define-command registry 'devtools '()
                    "Open the focused page's inspector, or say why this engine has none."
                    devtools
                    #:interactive '())
    (define-command registry 'accessibility-tree '()
                    "Show the focused page's accessibility tree, or why this engine has none."
                    accessibility-tree
                    #:interactive '())
    ;; M7-03's page tree export: the browser's own pages as a versioned file a
    ;; screen reader or a test can walk, beside the engine's content tree.
    (define-command registry 'page-tree '()
                    "Write the browser's page tree to its file and say where it went."
                    page-tree
                    #:interactive '())
    ;; The bookmarks (M4-05, M4-06).  Every one takes no argument and asks what it
    ;; needs in a prompt instead: a name, a folder or a path is chosen from a list
    ;; the prompt can rank, which is a better question than a line of text, and a
    ;; bookmark command nobody can reach is a bookmark nobody can edit.
    (define-command registry 'bookmark-add '()
                    "Add the focused buffer's page to the bookmark tree."
                    bookmark-add
                    #:interactive '())
    (define-command registry 'bookmark-add-folder '()
                    "Add an empty folder to the root of the bookmark tree."
                    bookmark-add-folder
                    #:interactive '())
    (define-command registry 'bookmark-delete '()
                    "Delete a bookmark, or a folder and everything it holds."
                    bookmark-delete
                    #:interactive '())
    (define-command registry 'bookmark-rename '()
                    "Rename a folder or a link in the bookmark tree."
                    bookmark-rename
                    #:interactive '())
    (define-command registry 'bookmark-move '()
                    "Move a bookmark into another folder of the tree."
                    bookmark-move
                    #:interactive '())
    (define-command registry 'bookmark-list '()
                    "Show the *Bookmarks* buffer: the whole tree on one page."
                    bookmark-list
                    #:interactive '())
    (define-command registry 'bookmark-save '()
                    "Write the bookmark tree to its file."
                    bookmark-save
                    #:interactive '())
    (define-command registry 'bookmark-import '()
                    "Import another browser's bookmarks file into the tree."
                    bookmark-import
                    #:interactive '())
    (define-command registry 'bookmark-export '()
                    "Export the bookmark tree to a file in one of seven modes."
                    bookmark-export
                    #:interactive '())
    (define-command registry 'quit '()
                    "Ask the host to shut down and close the connection."
                    quit-session
                    #:interactive '())
    (define-command registry 'split-window-below '()
                    "Split the focused pane, showing its buffer below it."
                    split-window-below
                    #:interactive '())
    (define-command registry 'split-window-right '()
                    "Split the focused pane, showing its buffer to its right."
                    split-window-right
                    #:interactive '())
    (define-command registry 'other-window '()
                    "Move focus to the next pane of this frame, wrapping."
                    other-window
                    #:interactive '())
    (define-command registry 'windmove-left '()
                    "Move focus to the nearest pane to the left."
                    windmove-left
                    #:interactive '())
    (define-command registry 'windmove-right '()
                    "Move focus to the nearest pane to the right."
                    windmove-right
                    #:interactive '())
    (define-command registry 'windmove-up '()
                    "Move focus to the nearest pane above."
                    windmove-up
                    #:interactive '())
    (define-command registry 'windmove-down '()
                    "Move focus to the nearest pane below."
                    windmove-down
                    #:interactive '())
    (define-command registry 'new-buffer '()
                    "Show a fresh buffer in the focused window, leaving other panes alone."
                    new-buffer
                    #:interactive '())
    (define-command registry 'open-url-new-buffer '(url)
                    "Open URL in a new independent buffer in the focused window."
                    open-url-new-buffer
                    #:interactive '(url))
    (define-command registry 'switch-buffer-here '()
                    "Point the focused window at a buffer the session already has."
                    switch-buffer-here
                    #:interactive '())
    ;; Engine modes (M3-03).  `insert-mode' lets the page type, `passthrough-mode'
    ;; hands it every key but the leader, and `escape' is what the leader runs.
    (define-command registry 'insert-mode '()
                    "Let the focused page take the keyboard; ESC returns to normal mode."
                    insert-mode
                    #:interactive '())
    (define-command registry 'normal-mode '()
                    "Return the keyboard to the browser's normal grammar."
                    normal-mode
                    #:interactive '())
    (define-command registry 'passthrough-mode '()
                    "Hand the keyboard to the focused page except for the leader, ESC."
                    passthrough-mode
                    #:interactive '())
    (define-command registry 'escape '()
                    "Return to normal mode from insert or passthrough."
                    escape
                    #:interactive '())
    session))

(define (session? value)
  "Return @code{#t} when @var{value} is a session.

A session is what @code{make-session} returns and what every procedure in this
module takes; nothing else in the core is one."
  (%session? value))

(define (session-frame session)
  "Return the frame of @var{session}'s active tab.

The session owns a tab forest (M1-09); the frame is the active tab's layout, and
`session-frame' is how a caller reads it.  The frame is where the layout
(`frame-layout'), the windows in reading order (`frame-windows') and one pane's
mode line (`frame-mode-line') are read; switching tabs replaces which frame is
active and nothing else, so a hidden tab keeps its split tree and its panes."
  (tab-frame (workspace-active-tab (%session-workspace session))))

(define (session-window session)
  "Return the focused window of @var{session}'s active tab.

A session always has a window: it starts with one frame holding one window showing
the start buffer, and a split adds panes to that frame rather than replacing it.
So the answer is never @code{#f} for a session `make-session' built, and this is
the pane `open-url' points at and the pane a command applies to, because it is the
focused one.

@example
(window-buffer (session-window session))
@result{} #<buffer b1>
@end example"
  (frame-focus (session-frame session)))

(define (session-buffer session)
  "Return the buffer @var{session} is currently showing, or @code{#f}.

A fresh session answers its start buffer, not @code{#f}: M1-04 gives the browser
something to show before the first URL.  The buffer is the focused window's of
the active tab, read through the layout rather than kept in a second slot: with
tabs, the buffer a command applies to is whichever one the active tab is
showing, and a copy could disagree with it the moment the user switched."
  (let ((window (session-window session)))
    (and window (window-buffer window))))

(define (session-workspace session)
  "Return the tab forest @var{session} owns, a workspace value.

A workspace holds the tabs in strip order, the active tab, the next id and the
strip's revision; `session-frame' is its active tab's frame.  A mode reads the
forest with `workspace-tabs', `workspace-strip' and the tab accessors rather than
reaching into this module's state, which is why the workspace itself is the value
that leaves through here."
  (%session-workspace session))

(define (session-open-new-tab-policy session)
  "Return where @var{session} puts a page that asks for a new tab.

The value is `child' (the tab that asked is the parent, the default), `sibling'
(the new tab joins the asking tab's siblings) or `window' (which v0 refuses: the
session has one window, and opening a second is not a tab).  It applies to a
`view.new-tab-request' from the engine and to the `tab-new' command; a settings
file sets it at M3-04."
  (%session-open-new-tab-policy session))

(define (session-split-buffer session)
  "Return what a split gives the new pane in @var{session}: `same' or `independent'.

@code{same} is Emacs's @code{C-x 2}: both panes show the focused pane's buffer.
@code{independent} gives the new pane a fresh clone of that buffer, so the two
panes navigate on their own.  It is the config row of the same name, and a
reload writes it."
  (%session-split-buffer session))

(define (session-idle-seconds session)
  "Return how long a hidden live tab may go unused before it is unloaded.

The answer is a whole number of seconds, or @code{#f} when the automatic policy is
off.  It is the interval `session-idle-tick!' measures against; the tick itself is
the event loop's, because the core has no timer of its own outside the loop that
waits on the host."
  (%session-idle-seconds session))

(define (session-history session)
  "Return the visit tree @var{session} records its navigations in.

The tree is the browser's history: each node is one navigation, its parent is the
page it was opened from, and a buffer's cursor (@code{buffer-visit-cursor}) names
the node that buffer is on.  One tree is shared by every buffer of the session, so
a branch is the browser-wide record of where the user went, and opening a page
appends a child of the buffer's cursor rather than replacing anything.

The tree is in memory only until M4-02 writes its canonical s-expression and
M4-03 indexes it; `history->sexp' is already the shape those tasks read."
  (%session-history session))

(define (session-echo session)
  "Return the chrome echo rows @var{session} has to show, oldest first.

The echo area is chrome state the core owns: a command with something to show
writes rows here, and whoever draws the chrome takes them and clears them.  The
empty list is the normal state -- nothing has been said -- and `visit-tree' is the
first command that writes it (M1-08); the prompt, modes and faces join it in
M2/M3.  A window draws these rows from `chrome.rows' (M3-06); a windowless session
prints them."
  (%session-echo session))

(define (clear-session-echo! session)
  "Clear @var{session}'s chrome echo rows and return the session.

A renderer calls this once it has drawn them, so a message is shown once instead
of on every repaint: the echo area holds a message, not a log."
  (%set-session-echo! session '())
  session)

;; The event a window's echo area is drawn from (M3-06).  It carries the rows a
;; command or an event left, and it is not sent when the echo is empty: the window
;; keeps the last message until the next one, exactly as a terminal echo line does.
(define %chrome-rows
  "chrome.rows")

;; The event a window's mode line is drawn from (ADR-051).  It carries the row as
;; spans, because which facts a mode line says and in which order is the core's
;; decision and styling them is the window's.
(define %chrome-mode-line
  "chrome.mode-line")

;; The longest row the schema accepts.  A row that would break a peer's line is
;; shortened here, where the row is still text a person can read, and not by the
;; transport, which would have to drop the whole message.
(define %echo-row-length 4000)

;; ROW, shortened to the schema's row bound with an ellipsis when it was longer.
(define (echo-row-shortened row)
  (if (> (string-length row) %echo-row-length)
    (string-append (substring row 0 (- %echo-row-length 3)) "...")
    row))

(define (session-echo-rows session)
  "Return the rows @var{session}'s echo area sends, in wire order.

The rows are the first `%echo-messages' the session holds, not the newest: a
report such as `list-faces' is read from its beginning, and cutting the beginning
would hide the face a person looked for.  Rows past the bound are not sent, and
the last row says how many, so a window never shows a long report as if it were
complete.  Empty rows are dropped -- a blank line in a docstring is layout in a
buffer, not a row a window can draw -- and a row over the schema's bound is
shortened rather than refused, because one long URL must not close a window."
  (let* ((written (filter (lambda (row) (not (string=? row "")))
                          (%session-echo session)))
         (total (length written))
         (kept (if (> total %echo-messages)
                 (take written (1- %echo-messages))
                 written))
         (hidden (- total (length kept))))
    (append
     (map echo-row-shortened kept)
     (if (> hidden 0)
       (list (format #f
                     "~a more rows not shown; a windowless session prints all of them"
                     hidden))
       '()))))

(define (session-mode-line session)
  "Return @var{session}'s mode line, as a row of @code{(role . text)} pairs.

The row is the focused buffer's, from `frame-mode-line-spans' -- its name, the
modes enabled on it, its load state, its title and its address -- with the key
mode in front when it is not @code{normal}: that one span is the session's and not
the buffer's, because the engine mode belongs to the keyboard a session has, and
in the vi scheme it is how a person sees that @code{i} put them in insert mode.
A session whose frame has no buffer answers the empty row, which is a window with
nothing to describe."
  (let* ((window (session-window session))
         (frame (session-frame session))
         ;; A window the frame does not draw has no row to describe: a session
         ;; between two layouts can name one, and publishing the mode line must
         ;; never be the thing that refuses -- it runs after every event.
         (spans (if (and window (memq window (frame-windows frame)))
                  (frame-mode-line-spans frame window)
                  '()))
         (key-mode (%session-key-mode session)))
    (if (or (null? spans) (eq? key-mode 'normal))
      spans
      (cons (cons 'mode (symbol->string key-mode)) spans))))

;; The window's title for @var{session}, as the core names it (ADR-095).
;;
;; The title is the browser's own name with the focused page's title in front of
;; it, the way every browser names its window, so the window says what it is
;; showing instead of only what program it is.  A buffer with no title yet -- a
;; page still loading, the start page, a session with no window -- names the
;; browser alone, and an empty or blank title is the same as none: a window called
;; " — anansi" would be a title that says nothing twice.
(define %window-title-name
  "anansi")

(define (session-window-title session)
  "Return the window's title @var{session} states: the focused page and the browser.

The string is the core's: the focused buffer's title and the browser's own name,
separated by an em dash when the page has a title and the name alone when it does
not (ADR-095).  The window applies it and decides neither part, so a mode that
wants to name the window has one place to do it."
  (let ((window (session-window session)))
    (let ((title (and window
                   (let ((buffer (window-buffer window)))
                     (and buffer (buffer-title buffer))))))
      (if (and (string? title) (not (string-null? (string-trim-both title))))
        (format #f "~a — ~a" (string-trim-both title) %window-title-name)
        %window-title-name))))

(define (session-mode-line-message session)
  "Return @var{session}'s mode line as the `chrome.mode-line' message.

The spans travel as objects of a role and a text, because that is what the schema
declares and what the window's chrome state is: a role is the drawing vocabulary,
so the window styles a span without deciding what the span means (ADR-051).  The
message carries the window's title beside the spans, because the two change at
the same moments -- a title, an address, a load, a focus, a tab switch -- and the
core is what names both (ADR-095)."
  (list (cons "event" %chrome-mode-line)
        (cons "title" (session-window-title session))
        (cons "spans"
              (list->vector
               (map (lambda (span)
                      (list (cons "role" (symbol->string (car span)))
                            (cons "text" (cdr span))))
                    (session-mode-line session))))))

(define (session-publish-mode-line! session)
  "Publish @var{session}'s mode line when it differs from the last one sent.

This is how the window learns what its mode line says, and it is the same rule as
the echo area's and the strip's: the row is a value, so it is compared and sent
only when a rendered span changed, and a session with no @code{#:send} keeps the
value and sends nothing.  The caller is the core's event loop, which publishes
after every event -- a title, an address, a load state, a focus change, a tab
switch or a mode enabled or disabled is always the effect of an event or a
command -- so no writer has to remember to publish, and an event that changed
nothing costs one comparison."
  (let ((message (session-mode-line-message session))
        (sent (%session-mode-line-sent session)))
    (unless (equal? message sent)
      (when (%session-send session)
        (send-event! session 'command-error 'session-publish-mode-line!
                     %chrome-mode-line
                     message))
      (%set-session-mode-line-sent! session message)))
  session)

(define (session-echo-message session)
  "Return @var{session}'s echo area as the `chrome.rows' message.

The rows are the ones `session-echo-rows' answers, and a vector because
`(anansi ipc)' writes a vector as a JSON array.  The schema says a row is a
non-empty string of at most 4000 characters; `session-echo-rows' is where both
rules are met, so the message is always one a host can accept."
  (list (cons "event" %chrome-rows)
        (cons "rows" (list->vector (session-echo-rows session)))))

(define (session-publish-echo! session)
  "Publish @var{session}'s echo rows when they differ from the last ones sent.

This is how `list-faces', `describe-face' and every other writer of the echo area
reach the window: the rows are a value, so they are compared and sent only when
they changed, and a session with no `#:send' keeps the value and sends nothing,
exactly as the faces and the keymap do.  An empty echo area is not a message: the
window keeps the last one until a newer one arrives.  The comparison is over the
rows that are sent, not over the raw echo, so a blank line or a shortening does
not redraw a window with the same visible text.  The caller clears the rows once
they are drawn, which is what makes the echo a message and not a log."
  (let ((rows (session-echo-rows session)))
    (when (and (pair? rows) (not (equal? rows (%session-echo-sent session))))
      (when (%session-send session)
        (send-event! session 'command-error 'session-publish-echo!
                     %chrome-rows
                     (session-echo-message session)))
      (%set-session-echo-sent! session rows)))
  session)

;; ====== The configuration, its reload and its log (M3-05) ======

;; How many rows the *Messages* log keeps.  A reload writes one row per finding
;; and one for the file it read, so a couple of hundred rows is many sessions of
;; configuration edits; a cap on the newest keeps a browser that runs for days
;; from growing a log nobody asked to be unbounded.
(define %maximum-messages 200)

;; How many rows the `messages' command shows.  The echo area is a message and not
;; a scrollback, so the newest rows are what it can honestly show.
(define %echo-messages 20)

(define (session-config session)
  "Return the configuration @var{session} is running, or @code{#f}.

It is the value `load-config-file' answered for the file the session started with
(M3-05).  A successful `reload-config' replaces it; a failed one leaves it
alone, which is what makes a mistaken edit a report rather than a session that
stopped working.  A session a caller built without a configuration answers
@code{#f}: it runs on the key table's defaults, and that is a different fact
from a configuration whose values happen to be the defaults."
  (%session-config session))

(define (session-config-file session)
  "Return the path of the file @var{session}'s configuration came from, or @code{#f}.

The path is a value its caller gave (`main' reads it from the launcher's
environment): the session does not resolve a platform directory or guess one.  It
is what `reload-config' reads and what the file monitor watches."
  (%session-config-file session))

(define (append-messages! session rows)
  "Append ROWS to @var{session}'s *Messages* log, keeping the newest ones."
  (when (pair? rows)
    (let ((all (append (%session-messages session) rows)))
      (%set-session-messages!
       session
       (if (> (length all) %maximum-messages)
         (list-tail all (- (length all) %maximum-messages))
         all))))
  session)

(define (session-messages session)
  "Return the rows of @var{session}'s *Messages* log, oldest first.

The log is what a reload said: the file it read, and every finding that file or an
earlier failed one produced.  It is the value the `messages' command shows and the
one a window draws from `chrome.rows' (M3-06); the echo area itself holds only the
newest of it, because an echo area is a message and not a log."
  (%session-messages session))

(define (session-reload-config! session)
  "Read @var{session}'s configuration file again and apply what it says.

This is the `reload-config' command (M3-05), and it is the whole of a reload: the
same reader a start-up load uses -- a fresh module per file, the two configuration
forms, no browser bindings -- reads the file again, and a file whose forms all
read and evaluate replaces its settings in one step.  Everything else the session
has stays: its buffers, its tabs, its visit tree, its scroll positions and the
prompt that is open.  A file that cannot be read whole, or a form that raises,
changes nothing at all -- the settings in force stay, because a half-applied file
is one the user cannot predict from the text they saved -- and the finding names
the line and the form that failed.

A successful reload also scans the session's mode directory for new user mode
files (ADR-106) and applies the `modes' row to every open buffer.  Modes the row
added are enabled with their capabilities granted; modes the row dropped that it
had managed are disabled; modes the user turned on by hand stay on.  A mode name
the registry lacks or a mode callback that fails is a row in *Messages* and does
not stop the reload.

Every attempt leaves what it said in the *Messages* log and in the echo area, and
the host is sent a new compiled keymap only when the scheme really changed: the
publication compares snapshots.  Answers @code{#t} when the file was applied.

A session that started without a file has no settings to reload and says so
rather than guessing a path: no file is a session on the table's defaults, and
re-reading nothing would be a report about nothing.  It still scans the mode
directory for new user mode files, so adding a file under `modes/` and running
`M-x reload-config` works without a `config.scm`."
  (let ((file (%session-config-file session)))
    (cond
      [(not (string? file))
       (let* ((mode-findings (session-load-mode-directory! session))
              (rows (append
                     (list "there is no configuration file to reload")
                     mode-findings)))
         (append-messages! session rows)
         (%set-session-echo! session (append (%session-echo session) rows))
         #f)]
      [else
        (let* ((config (load-config-file file))
               (diagnostics (text->rows (config-diagnostics-text config))))
          (cond
            [(config-fatal? config)
             (let ((rows (append
                          (list (format #f "reload failed, so the configuration stays: ~a"
                                        file))
                          diagnostics)))
               (append-messages! session rows)
               (%set-session-echo! session (append (%session-echo session) rows))
               #f)]
            [else
              ;; The report names the bundle sections this reload changes.  The
              ;; rows that reach the bundle are the key scheme, the two which-key
              ;; rows and the theme, so the answer is the rows that differ, read
              ;; before they are overwritten.  Diffing two compiled bundles would
              ;; say the same and cost two compiles inside the reload's 100 ms
              ;; budget.
              (%set-session-config-file! session file)
              ;; The file's `ui-preset' row is part of what the file says, so a
              ;; reload applies it as a base layer under the file's own rows
              ;; exactly as start-up does: a reload of an unchanged file is then
              ;; the same shape and reports nothing.
              ;; New user mode files load before the config rows apply, so a
              ;; file can define a mode or preset the reloaded file names.
              (let* ((mode-findings (session-load-mode-directory! session))
                     (applied (apply-ui-preset-underlay session config))
                     (changed (session-install-config! session applied))
                     (mode-rows (apply-configured-modes! session applied))
                     ;; ADR-109: the rules follow on the same reload, and every
                     ;; open buffer is re-armed, so a rule the file added or
                     ;; dropped acts on the pages already showing.
                     (rule-rows (apply-configured-auto-rules! session applied))
                     (report (if (null? changed)
                               '()
                               (list
                                (format #f "policy changed: ~a"
                                        (string-join
                                         (map symbol->string changed)
                                         ", ")))))
                     (rows (append (list (format #f "reloaded ~a" file))
                                   report
                                   diagnostics
                                   mode-findings
                                   mode-rows
                                   rule-rows)))
                (append-messages! session rows)
                (%set-session-echo! session
                                    (append (%session-echo session) rows))
                #t)]))])))

(define (session-config-tick! session stamp)
  "Reload @var{session}'s configuration when its file changed and settled.

@var{stamp} is what the caller read from the file -- the pair its modification
time and size make, or @code{#f} when there is no file.  The session knows no
clock and does not read the file: the caller watches and the session decides,
exactly as `session-idle-tick!' is handed a moment and decides the idle policy.

The first tick is a baseline, so starting a session does not reload the file it
just read.  A change is applied only when a second tick sees the same stamp: a
file being written by an editor is read once, when the writer has finished, which
is the debounce a monitor has to have.  A stamp that goes back to the one in force
is a save that was undone, and nothing is sent for it.  Answers @code{#t} when it
reloaded."
  (let ((seen (%session-config-seen session)))
    (cond
      [(eq? seen 'unseen)
       (%set-session-config-seen! session stamp)
       #f]
      [(equal? stamp seen)
       (%set-session-config-pending! session #f)
       #f]
      [(equal? stamp (%session-config-pending session))
       (%set-session-config-seen! session stamp)
       (%set-session-config-pending! session #f)
       (session-reload-config! session)]
      [else
        (%set-session-config-pending! session stamp)
        #f])))

(define (reload-config session)
  "Read the configuration file again and apply the settings it now names.

This is the `reload-config' command, so a person can reach it from `M-x' without
waiting for the monitor: a file saved while the browser runs is picked up within
the monitor's interval, and this command is how the same reload is asked for by
hand.  A failed reload keeps the configuration in force and names the form; the
answer is whether the file was applied."
  (session-reload-config! session))

(define (messages session)
  "Show the *Messages* log in the echo area, newest last.

This is the `messages' command.  The log holds what a reload said -- the file it
read, the findings a file produced, and the refusal of a session that has no file
-- and the echo area shows the newest of it, which a windowless session prints and
a window draws from `chrome.rows' (M3-06)."
  (let ((rows (session-messages session)))
    (%set-session-echo! session (append (%session-echo session) (take-newest rows)))
    rows))

;; The newest ROWS the echo can show, in the order it reads them.
(define (take-newest rows)
  (let ((count (length rows)))
    (if (> count %echo-messages)
      (list-tail rows (- count %echo-messages))
      rows)))

;; ====== Faces and the theme (M3-06's first half) ======

;; The event the core sends when the chrome's stylesheet changes: after the
;; handshake, and again after a reload that changed the theme.  It carries both
;; themes' stylesheets because `system' is the window's question to answer, not
;; the core's (see `(anansi face)').
(define %faces-changed
  "faces.changed")

(define (session-faces session)
  "Return @var{session}'s face registry.

The registry starts with the chrome's default faces (`define-default-faces!'),
and a mode redefines one with `defface' when it wants another colour.  It is the
session's for the reason the mode and hook registries are: a value a test builds,
and no global list outlives the session that owns it."
  (%session-faces session))

(define (session-theme session)
  "Return the theme @var{session}'s chrome draws with: `light', `dark' or `system'.

It is the config row's value.  `system' is published as itself rather than
resolved here: the core has no display, and the window is what knows which theme
the system prefers."
  (%session-theme session))

(define (session-faces-message session)
  "Return the `faces.changed' message @var{session}'s chrome is drawn from.

One message carries the theme and both stylesheets, so a window that follows the
system can pick the dark one without asking the core again, and a reload that
changes only the theme is one message and not two."
  (list (cons "event" %faces-changed)
        (cons "theme" (symbol->string (%session-theme session)))
        (cons "light" (faces-css (%session-faces session) 'light))
        (cons "dark" (faces-css (%session-faces session) 'dark))))

(define %chrome-layout
  "chrome.layout")

(define (session-layout-message session)
  "Return the `chrome.layout' message @var{session}'s window is drawn from.

The message carries the interface the config row chose (`browser' or `emacs')
and where the tab strip goes (`horizontal', `left', `right' or `off') with its
width in columns.  The core owns the arrangement; the window draws it and
decides none of it."
  (%session-layout session))

(define (session-publish-layout! session)
  "Publish @var{session}'s layout when it differs from the last one sent.

A reload that changes the interface or a strip row reaches the window through
this message, and a reload that changed nothing sends nothing because the message
is a value and is compared before it is sent."
  (let ((message (session-layout-message session)))
    (unless (equal? message (%session-layout-sent session))
      (when (%session-send session)
        (send-event! session 'command-error 'session-publish-layout!
                     %chrome-layout message))
      (%set-session-layout-sent! session message)))
  session)

(define (session-publish-faces! session)
  "Publish @var{session}'s stylesheet when it differs from the last one sent.

This is how a face a mode redefined, or a theme the config row changed, reaches
the window: the message is a value, so it is compared and sent only when it
changed.  A session with no `#:send' keeps the value and sends nothing, exactly
as the keymap and the strip do."
  (let ((message (session-faces-message session)))
    (unless (equal? message (%session-faces-sent session))
      (when (%session-send session)
        (send-event! session 'command-error 'session-publish-faces!
                     %faces-changed message))
      (%set-session-faces-sent! session message)))
  session)

;; The prompt rows `describe-face' offers: one per face whose name contains the
;; query, with the face's documentation as the detail and its whole description
;; as the preview.  The action opens the description in the *Face* buffer, where
;; a person can read it whole and keep it beside the page they came from.
(define (face-choice-rows session query)
  (filter-map
   (lambda (face)
     (let ((name (symbol->string (face-name face))))
       (and (string-contains name query)
         (make-prompt-row
          #:id (string-append "face-" name)
          #:title name
          #:detail (face-documentation face)
          #:annotation "face"
          #:preview (describe-face-text face)
          #:action (lambda (row)
                     (show-report-page session
                                       %face-address
                                       %face-buffer-name
                                       (text->rows (describe-face-text face)))
                     #t)))))
   (face-registry-faces (%session-faces session))))

(define (describe-face session)
  "Read a face name and describe it in the *Face* buffer.

This is the `describe-face' command, and it is the Emacs habit the faces are
for: a person who wonders what `mode-line-url' is types its name, sees the
documentation and both themes' attributes, and can then change it in a mode file
without guessing.  The name is typed in the core's prompt buffer, the preview
follows the selection as it narrows, and Return opens the report in a buffer of
its own (`anansi:face') rather than in the echo area."
  (show-command-prompt! session
                        "Describe face: type a name, then Return"
                        'face
                        (lambda (query) (face-choice-rows session query))))

(define (list-faces session)
  "Show every face and its documentation in the *Faces* buffer.

This is the `list-faces' command: one row per face, in the order the registry
holds them, so a person can see the vocabulary the chrome draws with before
redefining one.  The report opens in a buffer of its own (`anansi:faces'), so it
is scrollable and stays beside the page it was asked over; the rows are returned."
  (let ((rows (text->rows (list-faces-text (%session-faces session)))))
    (show-report-page session %faces-address %faces-buffer-name rows)
    rows))

;; ====== Changing the appearance from a command ======
;;
;; The appearance rows are ordinary settings, and a command that changes one is
;; the same instruction as a reload with a different config file: overlay the row
;; on the settings in force and let `session-install-config!' do the rest.  The
;; faces, the layout, the keymap and the policy are republished through the same
;; comparisons, so a command that changed nothing the window draws sends nothing,
;; and a command that changed the glass sends one stylesheet and no second
;; message.  The change lasts until the next reload or UI preset, exactly as a
;; preset chosen with `M-x ui-preset' does.

;; The settings in force with one row set to VALUE.  A row the inventory refuses
;; -- an out-of-range blur, a colour that is not text -- is converted from the
;; config layer's `config-error' into this layer's `command-error' so a prompt
;; and `M-x' report it the way they report any other refused command.
(define (session-set-config-row! session name value)
  "Set row @var{name} of @var{session}'s settings to @var{value} and apply it."
  (catch 'config-error
         (lambda ()
           (let ((config (config-overlay (session-preset-base session)
                                         (list (cons name value)))))
             (session-install-config! session config)
             config))
         (lambda (key procedure message arguments data)
           (apply refuse-command 'session-set-config-row! message arguments))))

;; The value SESSION has for row NAME now.
(define (session-row-value session name)
  (config-value (session-preset-base session) name))

;; One whole number from a command's argument: a number as the palette hands it
;; over, or the text a prompt answers.  A factor or a radius is not a real number
;; for these rows, so a value that is not whole is refused here before the row's
;; own bounds are asked.
(define (session-whole-number procedure value)
  (let ((number (cond
                  [(number? value) value]
                  [(string? value) (string->number (string-trim-both value))]
                  [else #f])))
    (unless (and number (integer? number))
      (refuse-command procedure "~s is not a whole number" value))
    number))

;; The one line the frosted glass commands leave in the echo area and *Messages*:
;; what the glass is now, with the two rows that shape it.
(define (session-frosted-glass-sentence session)
  (format #f "frosted glass: ~a (~apx blur, ~a% opacity)"
          (if (session-row-value session 'frosted-glass) "on" "off")
          (session-row-value session 'blur)
          (session-row-value session 'chrome-opacity)))

(define (enable-frosted-glass session)
  "Turn the chrome's frosted glass on and republish the faces.

This is the @code{enable-frosted-glass} command.  It sets the
@code{frosted-glass} row to @code{#t} with the blur and opacity in force and
applies the new stylesheet at once, so the chrome's surfaces turn translucent
without editing a file or restarting.  The change lasts until the next reload or
UI preset, which is what makes it reversible."
  (session-set-config-row! session 'frosted-glass #t)
  (session-say! session (session-frosted-glass-sentence session))
  session)

(define (disable-frosted-glass session)
  "Turn the chrome's frosted glass off and republish the faces.

This is the @code{disable-frosted-glass} command.  It sets the
@code{frosted-glass} row to @code{#f} and republishes the default sheet's
colours at once, so the surfaces are opaque again without a reload."
  (session-set-config-row! session 'frosted-glass #f)
  (session-say! session (session-frosted-glass-sentence session))
  session)

(define (toggle-frosted-glass session)
  "Turn the chrome's frosted glass on or off, whichever it is not.

This is the @code{toggle-frosted-glass} command: one command for the switch, so
a person does not have to remember whether the glass is on to put it the other
way.  It runs the enable or the disable command for the value in force, so the
sentence in the echo area says which shape the command just chose."
  (if (session-row-value session 'frosted-glass)
    (disable-frosted-glass session)
    (enable-frosted-glass session)))

(define (set-blur session value)
  "Set the frosted glass blur radius in pixels, from 0 through 64.

This is the @code{set-blur} command.  It takes a whole number in the range the
@code{blur} row accepts and refuses anything else by name with the row's bounds.
The blur is applied at once and shows on the chrome's surfaces while frosted
glass is on."
  (let ((blur (session-whole-number 'set-blur value)))
    (session-set-config-row! session 'blur blur)
    (session-say! session (format #f "blur: ~apx" blur))
    session))

(define (set-chrome-opacity session value)
  "Set the chrome's translucency as a percentage, from 20 through 100.

This is the @code{set-chrome-opacity} command.  It takes a whole number in the
range the @code{chrome-opacity} row accepts and refuses anything else by name
with the row's bounds.  The alpha is applied at once and shows on the chrome's
surfaces while frosted glass is on."
  (let ((opacity (session-whole-number 'set-chrome-opacity value)))
    (session-set-config-row! session 'chrome-opacity opacity)
    (session-say! session (format #f "chrome opacity: ~a%" opacity))
    session))

(define (set-ui-scale session value)
  "Set the chrome's UI scale as a percentage, from 50 through 300.

This is the @code{set-ui-scale} command.  It takes a whole number in the range
the @code{ui-scale} row accepts and refuses anything else by name with the row's
bounds.  The faces are republished at once, so the tab strip, the mode line, the
prompt and every chrome face grow or shrink without a reload; the page's own
size is the separate @code{zoom} command."
  (let ((scale (session-whole-number 'set-ui-scale value)))
    (session-set-config-row! session 'ui-scale scale)
    (session-say! session (format #f "ui scale: ~a%" scale))
    session))

(define (set-accent-color session)
  "Read a CSS colour in a prompt and use it as the chrome's accent.

This is the @code{set-accent-color} command.  The text typed in the prompt is the
CSS colour the @code{accent-color} row sets; an empty line restores the built-in
accent.  The accent reaches the faces at once, so the URL and the other accent
faces change without a reload."
  (show-input-prompt!
   session
   "Accent colour (CSS; empty for the built-in one)"
   (lambda (session text)
     (let ((accent (string-trim-both text)))
       (session-set-config-row! session 'accent-color accent)
       (session-say! session
                     (if (string-null? accent)
                       "accent colour: the built-in accent"
                       (format #f "accent colour: ~a" accent)))))))

(define (toggle-which-key session)
  "Show the which-key panel, or hide it if it is showing.

This is the @code{toggle-which-key} command: it flips the @code{which-key} row
and republishes the compiled keymap, which is where the setting travels to the
host.  The row is the toggle the configuration names, so the choice lasts until
the next reload or UI preset."
  (let ((next (not (session-row-value session 'which-key))))
    (session-set-config-row! session 'which-key next)
    (session-say! session (format #f "which-key: ~a" (if next "on" "off")))
    session))

;; One prompt row per theme choice: the name a person types, what it means, and
;; the one in force marked `current'.
(define (theme-choice-rows session)
  (let ((current (session-row-value session 'theme)))
    (map (lambda (name description)
           (make-prompt-row
            #:id (string-append "theme-" (symbol->string name))
            #:title (symbol->string name)
            #:detail description
            #:annotation (if (eq? current name) "current" "")
            #:preview description
            #:action (lambda (row)
                       (session-set-config-row! session 'theme name)
                       (session-say! session (format #f "theme: ~a" name)))))
         '(light dark system)
         '("The light chrome stylesheet."
           "The dark chrome stylesheet."
           "Follow the desktop's light or dark preference."))))

(define (set-theme session)
  "Choose the chrome's theme from light, dark and system.

This is the @code{set-theme} command.  It opens a prompt listing the three theme
rows with the one in force marked @code{current}; choosing one applies its
stylesheet at once, and @code{system} leaves the choice to the window."
  (show-command-prompt! session "Theme" 'theme
                        (lambda (query) (theme-choice-rows session))
                        #:limit 3))

;; ====== The policy bundle (M3-06) ======

;; The modes enabled on the focused buffer, in enable order.  The bundle's
;; events and capabilities sections compile from them: the keyboard's modes are
;; what the next key and the focused page may ask for, and the keymap snapshot
;; already answers for the same buffer.
(define (session-enabled-modes session)
  (filter-map (lambda (name)
                (mode-registry-ref (%session-modes session) name))
              (buffer-modes (session-buffer session))))

;; The open prompt as the policy bundle spells it: the question, the typed input
;; and the selected row's index.  Rows are not in the bundle because they are the
;; prompt event's work, not the host's routing contract.
(define (session-prompt-descriptor prompt)
  (list (cons "title" (prompt-title prompt))
        (cons "input" (prompt-input prompt))
        (cons "selected" (prompt-selected-index prompt))))

;; One rule's text, for an order that does not depend on how a mode happened to
;; be written: `action=block pattern=ads.example.com mode=blocklist'.  Two rules
;; that sort the same are the same rule, which is what makes the bundle's
;; sections comparable byte for byte.
(define (rule-text rule)
  (string-join
   (map (lambda (entry)
          (let ((value (cdr entry)))
            (string-append (car entry) "="
                           (if (string? value)
                             value
                             (format #f "~s" value)))))
        rule)
   " "))

;; The rules one SLOT of the focused buffer's enabled modes compiles, as a
;; sorted, duplicate-free list of alists with string keys (M3-08).
;;
;; Each rule carries the name of the mode that produced it under `mode', so
;; `--dump-policy' answers "who asked for this request to be blocked?" without a
;; second lookup, and a duplicate rule -- two modes blocking one host -- reaches
;; the host once.  A rule's own keys are validated by `(anansi mode)' where the
;; mode is defined, so what arrives here is already the shape the host decodes.
(define (session-mode-rules session slot)
  (let* ((buffer (session-buffer session))
         (modes (session-enabled-modes session))
         (rules
          (append-map
           (lambda (mode)
             (let ((rules (if (eq? slot 'intercept)
                            (mode-intercept-rules mode session buffer)
                            (mode-content-rules mode session buffer))))
               (map (lambda (rule)
                      (cons (cons "mode" (symbol->string (mode-name mode))) rule))
                    rules)))
           modes)))
    (sort (delete-duplicates rules)
          (lambda (left right) (string<? (rule-text left) (rule-text right))))))

(define (session-publish-policy! session)
  "Send @var{session}'s compiled policy bundle to the host (M6-01).

This is the core's hand-off of the modes' rules: `intercept' is what the focused
buffer's enabled modes compile for requests, `content' is what they compile for
pages, and the host installs both.  It is a request, so a host that cannot
execute the bundle answers with a sentence and nothing is half-applied.  `main'
sends it after the handshake; a successful `reload-config', a mode enable or
disable, and a focus move send it again when the rules differ, because each can
change them."
  ;; A session with no host (a test, or a core built without a connection) keeps
  ;; the bundle as a value and sends nothing.
  (let ((rules (list (session-mode-rules session 'intercept)
                     (session-mode-rules session 'content))))
    (when (%session-request session)
      (ask session %policy-set (policy->alist (session-policy session)))
      (%set-session-policy-sent! session rules))))

;; Send the policy only when the rules the host holds are stale.
;;
;; A focus move between two buffers that compile the same rules -- the common
;; case, and every buffer with no blocklist or content mode -- must not send the
;; whole bundle again; the host's copy is unchanged (M6-01, M6-05).
(define (session-publish-policy-if-changed! session)
  (unless (equal? (list (session-mode-rules session 'intercept)
                        (session-mode-rules session 'content))
                  (%session-policy-sent session))
    (session-publish-policy! session)))

(define (session-policy session)
  "Return @var{session}'s policy bundle: the data the host could execute.

It is compiled policy's seven sections, compiled from the session the spec names:
keys are the same snapshot `keymap.changed' carries, events are the protocol's
host-to-core set plus the focused buffer's mode declarations, the prompt is the
open prompt's descriptor (or @code{#f}), intercept and content are the rules the
focused buffer's enabled modes compile (M3-08), chrome is the theme and both
stylesheets, and capabilities are the focused buffer's mode declarations.

The bundle is a value, so a reader pays one compile and no state changes; a
reload names the sections its config rows changed without compiling it again.
`--dump-policy' prints it, `scripts/policy-bundle.scm' prints it from a checkout
with no session, and `describe-policy' shows its counts in the echo area."
  (let ((modes (session-enabled-modes session))
        (prompt (session-prompt-buffer session)))
    (make-policy
     #:keys (session-compiled-keymap session)
     #:events (policy-forwarded-events modes)
     #:prompt (and prompt (session-prompt-descriptor prompt))
     #:intercept (list->vector (session-mode-rules session 'intercept))
     #:chrome (list (cons "theme" (symbol->string (session-theme session)))
                    (cons "light" (faces-css (%session-faces session) 'light))
                    (cons "dark" (faces-css (%session-faces session) 'dark)))
     #:content (list->vector (session-mode-rules session 'content))
     #:capabilities (policy-declared-capabilities modes)
     ;; The extension list `(anansi download)' refuses to open travels to the
     ;; host, so the host applies the core's rule and keeps no copy of its own
     ;; (ADR-095).
     #:downloads (list (cons "unsafe-extensions"
                             (list->vector (download-unsafe-extensions)))))))

;; ====== Jobs (M3-09) ======

;; The protocol's job methods and events, spelled once each: a typo in a method name
;; is answered with `unknown-method` by a correct host, which is a slow way to find
;; out that a string was misspelled.
(define %job-start
  "job.start")

(define %job-cancel
  "job.cancel")

;; A job's default budget when a caller names none: half an hour and a thousand
;; addresses.  They are the crawl defaults the manual documents, and they are here
;; rather than in `(anansi job)' because the budget is a request's field and this
;; module is what composes one.
(define %job-default-seconds
  1800)

(define %job-default-urls
  1000)

(define (session-jobs session)
  "Return @var{session}'s job registry: what the host reported, newest first.

It is the value `(anansi job)' describes and the *Jobs* buffer draws.  The registry
holds a job until it is ended, and the ended ones stay: a person who looks after a
crawl is gone wants to see how it ended."
  (%session-jobs session))

(define* (session-start-job! session kind #:key (arguments '())
                             (seconds %job-default-seconds)
                             (urls %job-default-urls))
  "Ask the host to start a job of @var{kind}, and return the job it minted.

@var{arguments} is an alist of string names to string values, which the host's kind
table decides about: `crawl` takes a URL, `import-history` a file, and a kind with
no argument is given none.  @var{seconds} and @var{urls} are the budget the host
enforces; a job that passed either is stopped by the host and reported as `budget`.

The request answers the job's id, which is put in the registry before this returns,
so the `job.progress` that may arrive immediately afterwards finds a job to describe.
A host that refuses the request is reported as its own failure and no job is
recorded: an id nobody minted would be a row nothing could ever end."
  (require-send session 'command-error 'session-start-job! %job-start)
  (unless (and (string? kind) (not (string-null? kind)))
    (refuse-command 'session-start-job!
                    "a job's kind is a non-empty string, not ~s"
                    kind))
  (let* ((value (ask session
                     %job-start
                     (list (cons "kind" kind)
                           (cons "arguments" (arguments-object arguments))
                           (cons "budget"
                                 (list (cons "seconds" seconds)
                                       (cons "urls" urls))))))
         (id (and (list? value) (assoc-ref value "job"))))
    (unless (and (string? id) (not (string-null? id)))
      (refuse-command 'session-start-job!
                      "the host answered ~s, and a job's id is a string"
                      value))
    (let ((job (make-job #:id id #:kind kind)))
      (job-registry-record! (%session-jobs session) job)
      (note-job-messages! session)
      job)))

;; An alist of Scheme values as the JSON object the request carries: keys and values
;; as strings, because the protocol's `arguments` is a map of strings.  A number is
;; written out rather than refused -- a depth of 3 is an argument a person means --
;; and anything else is the caller's mistake.
(define (arguments-object arguments)
  (map (lambda (entry)
         (unless (and (pair? entry) (string? (car entry)))
           (refuse-command 'session-start-job!
                           "a job's arguments are an alist of string names, not ~s"
                           entry))
         (cons (car entry)
               (let ((value (cdr entry)))
                 (cond
                   [(string? value) value]
                   [(number? value) (number->string value)]
                   [else
                     (refuse-command
                      'session-start-job!
                      "a job's argument ~a is a string or a number, not ~s"
                      (car entry)
                      value)]))))
       arguments))

;; Apply one `job.progress` to the registry, and answer the job it moved (or #f for
;; one this session never started).  A late report for a job that ended is dropped
;; by `(anansi job)', so a finished job never looks alive again.
(define (note-job-progress! session event)
  "Record a supervised job's progress from a @code{job.progress} event and return it."
  (let* ((id (assoc-ref event "job"))
         (job (and (string? id) (job-registry-ref (%session-jobs session) id))))
    (when job
      (job-note job
                #:fraction (assoc-ref event "fraction")
                #:urls (assoc-ref event "urls")
                #:message (assoc-ref event "message")))
    job))

;; Apply one `job.finished` to the registry, and leave the sentence in *Messages*:
;; a job's end is something a person may not be looking at the *Jobs* buffer for.
(define (note-job-finished! session event)
  "Record a supervised job's end from a @code{job.finished} event and return it."
  (let* ((id (assoc-ref event "job"))
         (job (and (string? id) (job-registry-ref (%session-jobs session) id))))
    (when job
      (job-finish job
                  #:status (status-from-name (assoc-ref event "status"))
                  #:reason (assoc-ref event "reason")
                  #:code (assoc-ref event "code"))
      (note-job-messages! session)
      ;; A link check's reading is a file the child wrote; the core reads it now
      ;; and sends it to the index as bookmark rows (M4-07).  Every other job's
      ;; end is its rows and nothing else.
      (when (equal? (job-kind job) "check-bookmarks")
        (note-check-finished! session job))
      ;; A sitemap reading's outline is a file the child wrote, and the id that
      ;; named it is forgotten here, whether the job ended well or not: a job is
      ;; reported once, and a second finished event for it is not a second
      ;; reading (M6-07).
      (let ((outline (hash-ref (%session-sitemap-jobs session) id)))
        (when outline
          (hash-remove! (%session-sitemap-jobs session) id)
          (note-sitemap-finished! session job event outline))))
    job))

;; The status a wire name means.  A name the protocol does not have becomes `failed`
;; with the name in the reason, because a job the core cannot describe is over and
;; pretending it is still running would leave it on screen forever.
(define (status-from-name name)
  (let ((status (and (string? name) (string->symbol name))))
    (if (memq status (delete 'running (job-statuses)))
      status
      'failed)))

;; Leave the jobs' state in the echo area and in *Messages*: the newest report as a
;; row, so a windowless run prints it and a window draws it below the page.
(define (note-job-messages! session)
  (let ((rows (job-registry-report (%session-jobs session))))
    (append-messages! session rows)
    (%set-session-echo! session (append (%session-echo session) rows))
    rows))

;; The address of the *Jobs* buffer.  It is the same shape as the REPL's: a named
;; internal page a person asks for by name.
(define %jobs-address
  "anansi:jobs")

(define %jobs-buffer-name
  "*Jobs*")

(define (jobs session)
  "Show the *Jobs* buffer: every job this session has watched, and how it ended.

This is the `jobs` command.  The page is built from the registry with the same rows
the echo area gets, so the buffer and the message cannot disagree, and it is a buffer
of its own so a person can keep it beside the page they are reading."
  (let* ((rows (job-registry-rows (%session-jobs session)))
         (url (rows-page-url %jobs-buffer-name rows)))
    (show-internal-page session %jobs-address %jobs-buffer-name url)))

;; ====== Downloads (M4-09) ======

;; The protocol's download methods, spelled once each: a typo in a method name is
;; answered with `unknown-method` by a correct host, which is a slow way to find out
;; that a string was misspelled.
(define %download-cancel
  "download.cancel")

(define %download-open
  "download.open")

(define %download-reveal
  "download.reveal")

(define (session-downloads session)
  "Return @var{session}'s download registry: what the host reported, newest first.

It is the value `(anansi download)' describes and the *Downloads* buffer draws.  An
ended download stays in the registry: a person who looks after a file that failed wants
to see why, and an ended row is what `download-open` and `download-reveal` choose from."
  (%session-downloads session))

;; Write the registry to the session's downloads file, when it has one.  A
;; failure is one sentence in *Messages*: a download that finished did what the
;; person asked, and a disk that could not record it is not a reason to end the
;; session.
(define (session-save-downloads! session)
  (let ((file (%session-download-file session)))
    (when file
      (catch #t
        (lambda () (write-downloads-file! file (%session-downloads session)))
        (lambda (key . arguments)
          (append-messages!
           session
           (list (format #f "the downloads file ~a could not be written" file)))
          #f)))))

;; A download's first report arrives as a `download.progress`: the host sends one when it
;; chooses the file's name and path, and a coalesced start is still a progress report
;; because only its byte count would have changed.  So a row this session has not seen is
;; made from the event's own fields, and a report with nothing to name the file is
;; dropped rather than turned into a row nothing could open.
(define (download-from-progress event)
  (let ((id (assoc-ref event "download"))
        (name (assoc-ref event "name"))
        (path (assoc-ref event "path"))
        (url (assoc-ref event "url")))
    (and (string? id)
      (not (string-null? id))
      (string? name)
      (not (string-null? name))
      (string? path)
      (not (string-null? path))
      (make-download #:id id #:name name #:path path
                     #:url (and (string? url) url)
                     #:started (current-time)))))

;; The status a wire name means.  A name the protocol does not have becomes `failed`,
;; because a download the core cannot describe is over and pretending it is still
;; running would leave it on screen forever; it is the same rule a job's status has.
(define (download-status-from-name name)
  (let ((status (and (string? name) (string->symbol name))))
    (if (memq status (delete 'running (download-statuses)))
      status
      'failed)))

;; Apply one `download.progress` to the registry, and answer the download it moved (or
;; #f for a report with no file to name).  A late report for a download that ended is
;; dropped by `(anansi download)', so a finished download never looks alive again.
(define (note-download-progress! session event)
  "Record a download's progress from a @code{download.progress} event, starting a row when new."
  (let* ((id (assoc-ref event "download"))
         (known (and (string? id)
                  (download-registry-ref (%session-downloads session) id)))
         (download (or known (download-from-progress event))))
    (when download
      (unless known
        (download-registry-record! (%session-downloads session) download))
      (download-note download
                     #:received (assoc-ref event "received")
                     #:total (assoc-ref event "total")
                     #:name (assoc-ref event "name")
                     #:path (assoc-ref event "path")
                     #:url (assoc-ref event "url")
                     #:started (current-time))
      (unless known
        (session-save-downloads! session)))
    download))

;; Apply one `download.finished` to the registry, and leave the sentence in *Messages*:
;; a download's end is something a person may not be looking at the *Downloads* buffer
;; for.  A finished report carries the path and not the name, so a download this session
;; first hears about at its end is named from the file's last component.
(define (note-download-finished! session event)
  "Record a download's end from a @code{download.finished} event and return it."
  (let* ((id (assoc-ref event "download"))
         (path (assoc-ref event "path"))
         (known (and (string? id)
                  (download-registry-ref (%session-downloads session) id)))
         (download
          (or known
            (and (string? id)
              (not (string-null? id))
              (string? path)
              (not (string-null? path))
              (make-download #:id id
                             #:name (download-name-from-path path)
                             #:path path
                             #:started (current-time))))))
    (when download
      (unless known
        (download-registry-record! (%session-downloads session) download))
      (download-finish download
                       #:status (download-status-from-name (assoc-ref event "status"))
                       #:reason (assoc-ref event "reason")
                       #:finished (current-time))
      (session-save-downloads! session)
      (note-download-messages! session))
    download))

;; Leave the downloads' state in the echo area and in *Messages*: the newest report as
;; a row, so a windowless run prints it and a window draws it below the page.
(define (note-download-messages! session)
  (let ((rows (download-registry-report (%session-downloads session))))
    (append-messages! session rows)
    (%set-session-echo! session (append (%session-echo session) rows))
    rows))

;; One sentence a download command says about what it just did, in both places a person
;; reads: *Messages* keeps it, and the echo area shows it once.
(define (note-download-said! session line)
  (append-messages! session (list line))
  (%set-session-echo! session (append (%session-echo session) (list line))))

;; The address and name of the *Downloads* buffer: a named internal page, the same
;; shape as *Jobs*, *Checks* and *REPL*.
(define %downloads-address
  "anansi:downloads")

(define %downloads-buffer-name
  "*Downloads*")

(define (downloads session)
  "Show the *Downloads* buffer: every file this session downloaded, and how it ended.

This is the `downloads` command.  The page is built from the registry with the same rows
the echo area gets, so the buffer and the message cannot disagree, and it is a buffer of
its own so a person can keep it beside the page they are reading.  A session that has
downloaded nothing gets one sentence rather than an empty page.

@example
(downloads session)
@end example"
  (let* ((rows (download-registry-rows (%session-downloads session)))
         (url (rows-page-url %downloads-buffer-name rows)))
    (show-internal-page session %downloads-address %downloads-buffer-name url)))

;; The prompt rows for every download in STATUS, each one running ACTION on the row's
;; download.  The status is the command's policy: cancelling is for the running ones,
;; and opening or showing is for the completed ones.  ELIGIBLE is the command's second
;; rule, which opening uses to leave an executable file out of the prompt.
(define* (download-choice-rows session status action #:key (eligible (lambda (download) #t)))
  (map (lambda (download)
         (make-prompt-row
          #:id (download-id download)
          #:title (download-summary download)
          #:detail (format #f "~a" (download-status download))
          #:annotation (marginalia-domain (or (download-url download) ""))
          #:action (lambda (row) (action session (download-id download)))))
       (filter (lambda (download)
                 (and (eq? (download-status download) status)
                   (eligible download)))
               (download-registry-downloads (%session-downloads session)))))

;; Ask the host to do METHOD to download ID, and leave the command's own sentence in
;; the echo area.  The end of a cancellation is the host's event, not this answer.
(define (download-ask session procedure method id)
  (require-send session 'command-error procedure method)
  (let* ((download (download-registry-ref (%session-downloads session) id))
         (with-path? (or (equal? method %download-open)
                       (equal? method %download-reveal)))
         (params (append (list (cons "download" id))
                         (if (and with-path? download)
                           (list (cons "path" (download-path download)))
                           '()))))
    (ask session method params)))

(define (download-cancel-one session id)
  (download-ask session 'download-cancel %download-cancel id)
  (note-download-said! session (format #f "cancelled ~a" id)))

(define (download-open-one session id)
  (download-ask session 'download-open %download-open id)
  (note-download-said! session (format #f "opened ~a" id)))

(define (download-reveal-one session id)
  (download-ask session 'download-reveal %download-reveal id)
  (note-download-said! session (format #f "showing ~a" id)))

(define (download-cancel session)
  "Choose a running download and cancel it.

This is the `download-cancel` command: it opens a prompt over the downloads still
running, and the chosen row asks the host to stop the file's write.  A session with no
running download says so by name instead of opening an empty prompt, and the end arrives
as a `download.finished` event and is left in *Messages*.

@example
(download-cancel session)
@end example"
  (require-send session 'command-error 'download-cancel %download-cancel)
  (let ((running (filter download-running?
                         (download-registry-downloads (%session-downloads session)))))
    (unless (pair? running)
      (refuse-command 'download-cancel "there is no download to cancel"))
    (let ((prompt (make-prompt #:title "Cancel which download?" #:limit 10)))
      (prompt-add-source! prompt 'downloads
                          (lambda (query deliver)
                            (download-choice-rows session 'running download-cancel-one)))
      (prompt-refresh! prompt)
      (session-show-prompt! session prompt)
      prompt)))

;; The completed downloads, which are the only ones with a whole file: a running one is
;; half written, and a cancelled or failed one is a partial file whose name promises more
;; than it holds.  The host refuses those by name too, so the core and the host agree on
;; what the two commands can act on.
(define (completed-downloads session)
  (filter (lambda (download) (eq? (download-status download) 'completed))
          (download-registry-downloads (%session-downloads session))))

(define (download-open session)
  "Choose a finished download and open it with the desktop's own program.

This is the `download-open` command: it opens a prompt over the downloads that completed
*and* are not executable or installer files, and the chosen row asks the host to open the
file.  An executable file is never offered, because opening one would run a program the
page chose; `download-reveal` still shows it in the file manager, where the person
decides.  A session with nothing openable says so by name -- naming the executable
downloads when that is what it has -- and the core never names a program or a path
itself: opening is the host's (invariant 12).

@example
(download-open session)
@end example"
  (require-send session 'command-error 'download-open %download-open)
  (let* ((finished (completed-downloads session))
         (openable (filter download-safe-to-open? finished)))
    (unless (pair? openable)
      (refuse-command 'download-open
                      (if (pair? finished)
                        (if (= 1 (length finished))
                          (format #f
                                  (string-append
                                   "the finished download ~a is an executable file, "
                                   "and anansi does not open one; use download-reveal "
                                   "to show it in the file manager")
                                  (download-name (car finished)))
                          (format #f
                                  (string-append
                                   "the finished downloads ~a are executable files, "
                                   "and anansi does not open one; use download-reveal "
                                   "to show them in the file manager")
                                  (string-join (map download-name finished) ", ")))
                        "there is no finished download to open")))
    (let ((prompt (make-prompt #:title "Open which download?" #:limit 10)))
      (prompt-add-source! prompt 'downloads
                          (lambda (query deliver)
                            (download-choice-rows session 'completed download-open-one
                                                  #:eligible download-safe-to-open?)))
      (prompt-refresh! prompt)
      (session-show-prompt! session prompt)
      prompt)))

(define (download-reveal session)
  "Choose a finished download and show it in the desktop's file manager.

This is the `download-reveal` command: it is `download-open`'s sibling, with the same
prompt and the same refusal for a session that has downloaded nothing whole, and the
chosen row asks the host to show the file's directory.  What revealing means on this
machine is the host's answer, not the core's.

@example
(download-reveal session)
@end example"
  (require-send session 'command-error 'download-reveal %download-reveal)
  (unless (pair? (completed-downloads session))
    (refuse-command 'download-reveal "there is no finished download to show"))
  (let ((prompt (make-prompt #:title "Show which download?" #:limit 10)))
    (prompt-add-source! prompt 'downloads
                        (lambda (query deliver)
                          (download-choice-rows session 'completed download-reveal-one)))
    (prompt-refresh! prompt)
    (session-show-prompt! session prompt)
    prompt))

;; ====== A session as a datum (M4-08) ======
;;
;; A restart has to put back what a person arranged: the tabs and their order,
;; which tab was shown, each tab's splits and which pane has the keyboard, the
;; page each pane shows and where its cursor stands in the visit tree, the pins,
;; and whether a tab was live or unloaded.  The datum is the whole of it; the
;; *file* around it -- a version and a digest -- is `(anansi session-file)'s, the
;; same envelope the history tree uses.
;;
;; A restored page is *not loaded*.  Only the active tab gets a view and a
;; navigation; every other tab comes back `unloaded` with its page, layout and
;; cursor, which is what makes a twenty-tab session cost one page on the wire
;; and is the point of remembering tabs at all.

;; A buffer as the session writes it.  The id is the buffer's identity in the
;; file and in the strip; the load state is written as the symbol the buffer
;; already uses (`unloaded` for a tab nobody is looking at), so a restore does
;; not have to invent one.
(define (buffer->session-datum buffer)
  (list (list 'id (buffer-id buffer))
        (list 'url (buffer-url buffer))
        (list 'title (buffer-title buffer))
        (list 'engine (buffer-engine buffer))
        (list 'cursor (buffer-visit-cursor buffer))
        (list 'load (buffer-load-state buffer))))

;; A window as the session writes it: its scroll, whether it has the keyboard,
;; and the buffer it shows.  A pane with no buffer is written as one -- the
;; datum for "not decided yet" -- because a restored pane with a page that was
;; never chosen should stay that way.
(define (window->session-datum window)
  (list (list 'scroll (window-scroll window))
        (list 'focus (window-focus? window))
        (list 'buffer (and (window-buffer window)
                        (buffer->session-datum (window-buffer window))))))

(define (session->sexp session)
  "Return @var{session}'s tabs, groups and layouts as a datum a session file can write.

The shape is one @code{anansi-session} with version 2, the active tab's id and
one entry per tab and group in tree pre-order.  A group entry carries its id,
parent, name, colour and collapse flag; a tab entry carries its id, parent,
pin, lifecycle, custom name, collapse flag and its frame (the split tree with
each pane's scroll, focus and buffer).  The order is the tree's, so a restore
draws the same forest and groups; the ids are the ones buffers' visit cursors
and views were written under.

@example
(car (session->sexp session))
@result{} anansi-session
@end example"
  (let ((workspace (%session-workspace session)))
    (cons 'anansi-session
          (cons (list 'version 2)
                (cons (list 'active-tab (tab-id (workspace-active-tab workspace)))
                      (map (lambda (node)
                             (if (tab? node)
                               (list 'tab
                                     (list 'id (tab-id node))
                                     (list 'parent (tab-parent node))
                                     (list 'pinned (and (tab-pinned? node) #t))
                                     (list 'lifecycle (tab-lifecycle node))
                                     (list 'name (tab-name node))
                                     (list 'collapsed
                                           (and (tab-collapsed? node) #t))
                                     (list 'frame
                                           (frame->sexp
                                            (tab-frame node)
                                            #:window->datum window->session-datum)))
                               (list 'group
                                     (list 'id (tab-group-id node))
                                     (list 'parent (tab-group-parent node))
                                     (list 'name (tab-group-name node))
                                     (list 'color (tab-group-color node))
                                     (list 'collapsed
                                           (and (tab-group-collapsed? node) #t)))))
                           (workspace-nodes workspace)))))))

;; One `(name VALUE)' clause of the session datum.
(define (session-clause procedure clause)
  (unless (and (pair? clause)
            (symbol? (car clause))
            (pair? (cdr clause))
            (null? (cddr clause)))
    (refuse-session procedure "a session clause is a name and one value, not ~s"
                    clause))
  clause)

;; The value of the clause named NAME in CLAUSES, or #f.  `parent' is the one
;; whose value may be #f, and the tab builder asks by presence rather than by
;; value so a root is not confused with a missing clause.
(define (clause-value clauses name)
  (let ((found (assq name clauses)))
    (and found (cadr found))))

;; The clauses of a `(name VALUE)' entry, each checked once.
(define (entry-clauses procedure entry)
  (map (lambda (clause) (session-clause procedure clause)) entry))

;; A buffer from its datum, made once per id: one page shown in two windows is
;; one buffer, and two would be two cursors into one visit.
(define (buffer-from-session-datum procedure datum buffers)
  (let* ((fields (entry-clauses procedure datum))
         (id (cadr (or (assq 'id fields)
                     (refuse-session procedure "a buffer datum names no id: ~s" datum))))
         (known (hash-ref buffers id #f)))
    (or known
      (let ((made (make-buffer
                   #:id id
                   #:url (clause-value fields 'url)
                   #:title (clause-value fields 'title)
                   #:engine (or (clause-value fields 'engine) %engine)
                   #:load-state (or (clause-value fields 'load) 'unloaded))))
        ;; The visit cursor is the page's place in the history the run loaded
        ;; before this file; a buffer that came back without it would open at the
        ;; top of a tree the person had walked.
        (let ((cursor (clause-value fields 'cursor)))
          (when cursor
            (set-buffer-visit-cursor! made cursor)))
        (hash-set! buffers id made)
        made))))

;; A window from its datum: scroll, focus and the buffer it shows.
(define (window-from-session-datum procedure datum buffers)
  (let* ((parts (entry-clauses procedure datum))
         (buffer-datum (clause-value parts 'buffer))
         (focus (clause-value parts 'focus))
         (scroll (clause-value parts 'scroll)))
    (make-window #:buffer (and buffer-datum
                            (buffer-from-session-datum procedure buffer-datum buffers))
                 #:focus (if (eq? focus #f) #f #t)
                 #:scroll (or scroll 0))))

;; One tab's spec: its id, parent, pin, lifecycle and the frame its entry holds.
(define (restored-tab procedure entry buffers)
  (unless (and (pair? entry) (eq? (car entry) 'tab))
    (refuse-session procedure "a tab entry starts with tab, not ~s" entry))
  (let* ((clauses (entry-clauses procedure (cdr entry)))
         (id (cadr (or (assq 'id clauses)
                     (refuse-session procedure "a tab entry names no id: ~s" entry))))
         (frame-datum (cadr (or (assq 'frame clauses)
                              (refuse-session procedure
                                              "the tab ~s names no frame" id))))
         (frame (sexp->frame
                 frame-datum
                 #:datum->window
                 (lambda (datum)
                   (window-from-session-datum procedure datum buffers)))))
    (list id
          (clause-value clauses 'parent)
          frame
          (and (clause-value clauses 'pinned) #t)
          (or (clause-value clauses 'lifecycle) 'live))))

;; One group's spec from a version 2 session datum: its id, parent, name,
;; colour and collapse flag.
(define (restored-group procedure entry)
  (unless (and (pair? entry) (eq? (car entry) 'group))
    (refuse-session procedure "a group entry starts with group, not ~s" entry))
  (let* ((clauses (entry-clauses procedure (cdr entry)))
         (id (cadr (or (assq 'id clauses)
                     (refuse-session procedure "a group entry names no id: ~s"
                                     entry))))
         (name (or (clause-value clauses 'name)
                   (refuse-session procedure "the group ~s names no name" id)))
         (color (or (clause-value clauses 'color) "blue")))
    (list 'group id
          (clause-value clauses 'parent)
          name
          color
          (and (clause-value clauses 'collapsed) #t))))

;; One tab's version 2 spec: the version 1 clauses plus its custom name and
;; collapse flag.
(define (restored-tab-v2 procedure entry buffers)
  (let* ((base (restored-tab procedure entry buffers))
         (clauses (entry-clauses procedure (cdr entry))))
    (append (list 'tab)
            base
            (list (clause-value clauses 'name)
                  (and (clause-value clauses 'collapsed) #t)))))

(define (session-restore! session datum)
  "Apply the saved @var{datum} to @var{session} and return it.

The tabs and groups, their tree shape, names, colours, collapse flags, frames
and panes, the buffers each shows, their visit cursors, the active tab and the
pins come back exactly as the datum states.  Version 2 datums carry groups and
collapse state; version 1 datums from older sessions are still read, as tabs
only.  Every buffer id is shared across tabs, so one page shown twice is one
buffer; every tab's lifecycle is the saved one, so a tab written `unloaded`
comes back without a view.  A malformed datum is refused by name and the session
is left as it was: a session restored half way is a forest nobody arranged.

Calling this on a session that was never saved -- the first run -- is a no-op
the core does not make: it reads the file and calls this only when there is one.

@example
(session-restore! session (session->sexp saved))
@result{} the session, with the saved tabs and groups
@end example"
  (unless (and (pair? datum) (eq? (car datum) 'anansi-session))
    (refuse-session 'session-restore!
                    "a session datum starts with anansi-session, not ~s" datum))
  (let* ((version-clause (and (pair? (cdr datum)) (assq 'version (cdr datum))))
         (version (and version-clause (cadr version-clause))))
    (unless (memv version '(1 2))
      (refuse-session 'session-restore!
                      "this build reads session version 1 or 2, and the datum says ~s"
                      version))
    (let* ((clauses (cddr datum))
           (active (or (let ((entry (assq 'active-tab clauses)))
                         (and entry (pair? (cdr entry)) (cadr entry)))
                       (refuse-session 'session-restore!
                                       "the session datum names no active tab")))
           (entries (filter (lambda (clause)
                              (and (pair? clause)
                                   (if (= version 1)
                                     (eq? (car clause) 'tab)
                                     (memq (car clause) '(tab group)))))
                            clauses))
           (buffers (make-hash-table))
           (specs
            (if (= version 1)
              (map (lambda (entry)
                     (append (list 'tab)
                             (restored-tab 'session-restore! entry buffers)
                             (list #f #f)))
                   entries)
              (map (lambda (entry)
                     (if (eq? (car entry) 'group)
                       (restored-group 'session-restore! entry)
                       (restored-tab-v2 'session-restore! entry buffers)))
                   entries)))
           (workspace (workspace-rebuild-nodes specs active))
           (largest (apply max
                           (cons 0
                                 (map (lambda (id)
                                        (or (and (string? id)
                                              (string-prefix? "b" id)
                                              (string->number
                                               (substring id 1 (string-length id))))
                                            0))
                                      (hash-map->list (lambda (key value) key)
                                                      buffers))))))
      (%set-session-workspace! session workspace)
      (%set-session-next-id! session (+ largest 1))
      session)))

;; The first page a restored session loads, and the only one: the active tab's
;; focused pane.  A navigation is sent without recording a visit -- the visit the
;; page already has is the one the cursor points at, and a restore is not a
;; navigation a person made -- and no other tab gets a view.
(define (session-resume! session)
  "Load the active tab of a restored @var{session}, and nothing else.

The focused pane asks the host for its view and its page; every other tab stays
`unloaded` with its layout and cursor, so a restart with twenty tabs puts one
page on the wire.  A buffer with no URL, or with an internal page's address, is
not asked for: there is nothing for the engine to load.

@example
(session-resume! session)
@result{} the session, with one page loading
@end example"
  ;; A tab that was live when the session was written has no view in this
  ;; process yet; until it is activated it is unloaded, and the strip must say so
  ;; -- a row that claims a live engine surface nobody has is a lie a person
  ;; reads.  A crashed tab keeps its crash page and is not touched.
  (let* ((workspace (%session-workspace session))
         (active-id (tab-id (workspace-active-tab workspace))))
    (for-each
     (lambda (tab)
       (when (and (not (eqv? (tab-id tab) active-id))
               (eq? (tab-lifecycle tab) 'live))
         (workspace-set-lifecycle! workspace (tab-id tab) 'unloaded)))
     (workspace-tabs workspace)))
  (let* ((window (session-window session))
         (buffer (and window (window-buffer window))))
    (when (and window buffer (buffer-url buffer)
            (not (equal? (buffer-url buffer) (start-page-address)))
            (not (eq? (buffer-page buffer) 'start)))
      (ensure-window-view! session 'session-resume! window buffer)
      (show-window! session 'session-error 'session-resume! window)
      (focus-window! session 'session-error 'session-resume!
                     window (window-focus? window))
      (navigate-buffer! session buffer (buffer-url buffer)))
    session))

;; ====== Link checks (M4-07) ======

;; The file a check writes its reading to is the bookmarks file's neighbour: the
;; job child and the core compute the same path, so no temporary file and no
;; protocol field decide where the reading lives.
(define (session-checks-file session)
  (checks-file (bookmark-tree-file (session-bookmarks session))))

;; The address and name of the *Checks* buffer: a named internal page, the same
;; shape as *Jobs* and *Bookmarks*.
(define %checks-address
  "anansi:checks")
(define %checks-buffer-name
  "*Checks*")

(define (checks session)
  "Show the *Checks* buffer: what the last link check found, one row per address.

This is the `checks` command.  The page is read from the file the check job
wrote, so a run that ended before this session started still shows its reading,
and the rows are the checker's own sentences.  A check that has not run is one
row saying so, not an empty buffer.

@example
(checks session)
@end example"
  (let* ((path (session-checks-file session))
         (rows (checks-rows (if path (load-checks path) '())))
         (url (rows-page-url %checks-buffer-name rows)))
    (show-internal-page session %checks-address %checks-buffer-name url)))

;; The status one address got, or #f when the reading did not name it.
(define (check-for checks url)
  (find (lambda (check) (equal? (assoc-ref check 'url) url)) checks))

;; The `#:added' value of a link's datum, or the empty string: the index's
;; bookmark row always has a string there, and a link the file gave no date is
;; checked as one with no date rather than refused.
(define (link-added link)
  (let ((entry (memq #:added (cddr link))))
    (and entry (cadr entry))))

;; The index row for one checked link: the bookmark tuple with the check's three
;; columns filled in.  A link the reading did not mention is not written at all --
;; a check stopped by its budget is a partial reading, and a partial reading must
;; not erase a complete one.  A link that did not move writes the symbol `null' and
;; not `#f', because the wire's null is that symbol and `#f' would be `false'.
(define (bookmark-check-row path link url check moment)
  (and check
    (vector (bookmark-path-label path)
            (bookmark-link-name link)
            url
            (or (link-added link) "")
            (list->vector
             (map (lambda (tag)
                    (if (symbol? tag) (symbol->string tag) tag))
                  (or (bookmark-link-tags link) '())))
            moment
            (symbol->string (assoc-ref check 'status))
            (or (assoc-ref check 'moved-to) 'null))))

(define (publish-bookmark-checks! session checks)
  (when (%session-send session)
    (let* ((tree (session-bookmarks session))
           (entries (bookmark-tree-links tree))
           (moment (current-time))
           (rows (filter-map
                  (lambda (entry)
                    (let ((path (car entry))
                          (link (cdr entry)))
                      (bookmark-check-row path link
                                          (bookmark-link-url link)
                                          (check-for checks (bookmark-link-url link))
                                          moment)))
                  entries)))
      (when (pair? rows)
        (send-event! session 'command-error 'publish-bookmark-checks "tree.append"
                     (list (cons "event" "tree.append")
                           (cons "tree" "bookmark")
                           (cons "nodes" (list->vector rows))))))))

;; What a finished check leaves: the reading in the index, the summary in the
;; echo area and *Messages*, and the *Checks* buffer a command away.
(define (note-check-finished! session job)
  (let* ((path (session-checks-file session))
         (checks (if path (load-checks path) '())))
    (publish-bookmark-checks! session checks)
    (let ((summary (checks-summary checks)))
      (append-messages! session (list summary))
      (%set-session-echo! session (append (%session-echo session) (list summary))))
    checks))

(define %check-seconds
  600)

(define %check-urls
  1000)

(define (check-bookmarks session)
  "Check every link the bookmark tree holds, as a job, and report where they lead.

This is the `check-bookmarks` command.  It starts the `check-bookmarks` job with
the tree's file and the reading's path, and the host runs the launcher's child.
The child asks each address through the pinned `lenkesamler` checker and writes
the reading beside the bookmarks file; when the job ends the core sends the
reading to the index as bookmark rows and leaves the summary in the echo area.
`M-x checks` shows every row.

A session with no bookmarks file has nothing to check and refuses by name: a job
about a file that does not exist would fail with a sentence about a path instead
of about the command.

@example
(check-bookmarks session)
@end example"
  (let* ((file (bookmark-tree-file (session-bookmarks session)))
         (results (checks-file file)))
    (unless (and file (string? file) (not (string-null? file)))
      (refuse-command 'check-bookmarks
                      "the bookmark tree has no file, so there are no links to check"))
    (session-start-job! session "check-bookmarks"
                        #:arguments (list (cons "file" file)
                                          (cons "results" results))
                        #:seconds %check-seconds
                        #:urls %check-urls)
    ;; The job's rows are in the echo area already; the sentence that names what
    ;; is being checked is the command's own.
    (let ((line (format #f "checking the links in ~a" file)))
      (append-messages! session (list line))
      (%set-session-echo! session (append (%session-echo session) (list line))))
    session))

(define (job-choice-rows session)
  (map (lambda (job)
         (make-prompt-row
          #:id (job-id job)
          #:title (job-summary job)
          #:detail (format #f "~a" (job-status job))
          #:action (lambda (row) (job-cancel-one session (job-id job)))))
       (filter job-running? (job-registry-jobs (%session-jobs session)))))

(define (job-cancel-one session id)
  (require-send session 'command-error 'job-cancel %job-cancel)
  (let ((answer (ask session %job-cancel (list (cons "job" id)))))
    (append-messages! session (list (format #f "cancelled ~a" id)))
    answer))

(define (job-cancel session)
  "Choose a running job and cancel it.

This is the `job-cancel` command: it opens a prompt over the running jobs, and the
chosen row asks the host to signal the job and wait for its child.  A session with no
running job says so by name instead of opening an empty prompt."
  (require-send session 'command-error 'job-cancel %job-cancel)
  (let ((running (filter job-running? (job-registry-jobs (%session-jobs session)))))
    (unless (pair? running)
      (refuse-command 'job-cancel "there is no job to cancel"))
    (let ((prompt (make-prompt #:title "Cancel which job?" #:limit 10)))
      (prompt-add-source! prompt 'jobs
                          (lambda (query deliver) (job-choice-rows session)))
      (prompt-refresh! prompt)
      (session-show-prompt! session prompt)
      prompt)))

;; ====== A site's sitemap (M6-07) ======
;;
;; Reading a site's sitemap is a job, like a crawl.  The child the host owns reads
;; robots.txt and the site's sitemaps -- fetching no page at all -- and writes one
;; outline file: the same `anansi-outline' tree a crawl writes, whose root's
;; `source' says which reading produced it.  The core's half is this: name the
;; file `(anansi outline-file)' derives for the site, start the job, and turn the
;; pages the outline lists into a prompt once the job has ended.  The prompt is a
;; command prompt like every other, so choosing a page is an ordinary
;; `open-url' and nothing here navigates a view itself.

;; The focused buffer's http(s) address, or `#f` when it has none.  A start page,
;; an internal page and a buffer with no URL have none, and a sitemap is something
;; a *site* publishes: there is no robots.txt for `anansi:jobs`.
(define (session-web-address session)
  (let* ((buffer (session-buffer session))
         (url (and buffer (buffer-url buffer))))
    (and (string? url)
      (or (string-prefix? "https://" url) (string-prefix? "http://" url))
      url)))

;; The outline file a sitemap reading of URL writes, or `#f` when the machine
;; names no data directory.  It is the one `(anansi outline-file)' derives -- one
;; file per site -- so a reading of the same site twice reads the same path, and
;; the child and the core cannot disagree about where the outline lives.
(define (sitemap-outline-file url)
  (default-outline-file url))

;; The root node of an outline, or `#f` for an outline no node was written into.
(define (outline-root outline)
  (let ((roots (tree-roots outline)))
    (and (pair? roots) (car roots))))

;; The pages an outline offers: its root's children, in the file's order.  The
;; root is the seed and not a page, so it is never one of the rows; a child
;; discovered from the root is what the site said it has.
(define (outline-pages outline)
  (let ((root (outline-root outline)))
    (if root (tree-children outline (tree-node-id root)) '())))

;; Which reading produced an outline: the root's `source' field as a symbol, and
;; `crawl` when the file does not say.  A file written before the field existed
;; came from a crawl, and a title that named a word the file spells differently
;; would be a title that guessed.
(define (outline-source outline)
  (let* ((root (outline-root outline))
         (source (and root (tree-node-field root 'source))))
    (cond
      [(symbol? source) source]
      [(and (string? source) (not (string-null? source))) (string->symbol source)]
      [else 'crawl])))

;; The rows one outline offers: one per page, in the file's order.  A sitemap names
;; addresses and not titles, so a page whose outline has no title is titled with
;; its URL -- a row with no title is a row a person cannot read.  Choosing a row
;; is `open-url`, the same navigation a history row is.
(define (outline-choice-rows session outline)
  (map (lambda (node)
         (let ((url (tree-node-field node 'url))
               (title (tree-node-field node 'title)))
           (make-prompt-row
            #:id (format #f "page-~a" (tree-node-id node))
            #:title (if (and (string? title) (not (string-null? title)))
                      title
                      (or url ""))
            #:detail (or url "")
            #:preview url
            #:action (lambda (row) (open-url session url)))))
       (outline-pages outline)))

;; Open the prompt an outline's pages are chosen from, or say why there is no
;; prompt to open.  The title names the reading -- `Pages (sitemap)` when the
;; child read the site's sitemap and `Pages (crawl)` when it had to walk the site
;; -- so a person can tell which reading they are looking at, and an outline with
;; no page says so instead of opening a prompt with nothing in it.
(define (show-sitemap-prompt! session outline)
  (let ((source (outline-source outline)))
    (if (null? (outline-pages outline))
      (session-say! session
                    (if (eq? source 'sitemap)
                      "the sitemap listed no pages"
                      "the crawl found none"))
      (show-command-prompt! session
                            (format #f "Pages (~a)" source)
                            source
                            (lambda (query) (outline-choice-rows session outline))))))

;; Whether a finished crawl job ended with an outline to read.  The protocol's
;; word for a clean end is `exited`; `failed`, `cancelled` and `budget` are the
;; other three and none of them wrote an outline the core should offer.  The
;; sitemap-first contract spells the clean end `done`, so both words count and
;; nothing else does -- a job that ended either way is a job whose file is read.
(define (job-wrote-outline? job event)
  (or (eq? (job-status job) 'exited)
    (equal? (assoc-ref event "status") "done")))

;; What a finished sitemap job leaves: the outline's pages as one prompt, or one
;; sentence saying why there is no prompt.  A job that ended badly is reported
;; with its own summary, because the host's sentence is the only one that says
;; what happened to the child; a file this build cannot read is reported with the
;; reader's sentence and never repaired; and a file that is not there at all is
;; said plainly rather than read as a site with no pages.
(define (note-sitemap-finished! session job event outline)
  (cond
    [(not (job-wrote-outline? job event))
     (session-say! session (job-summary job))]
    [(not (and (string? outline) (file-exists? outline)))
     (session-say! session
                   (format #f "the sitemap job wrote no outline at ~a" outline))]
    [else
      ;; `let*` and not `let`: the reader's `on-torn` is called while the tree is
      ;; being read, so the flag it writes has to be bound before the read starts.
      (let* ((torn #f)
             (tree (load-outline-file
                    outline
                    #:on-torn (lambda (message) (set! torn message)))))
        (if torn
          (session-say! session torn)
          (show-sitemap-prompt! session tree)))]))

(define (sitemap session)
  "Read the focused site's sitemap as a job and offer the pages it lists.

This is the `sitemap` command.  It starts the host's `crawl` job with the focused
buffer's address, the outline file `(anansi outline-file)` derives for that site,
and `sitemap-first`, so the child reads robots.txt and the site's sitemaps
without fetching a page and falls back to a bounded crawl when the site publishes
none.  The job's id and its outline path are recorded, and when the job ends the
pages the outline lists open as one prompt titled `Pages (sitemap)` or
`Pages (crawl)`; choosing a row is an ordinary `open-url`.

A page that is not on the web refuses by name before any job is started, because
a sitemap is a thing a *site* publishes, and an outline with no page says so
instead of opening an empty prompt.

@example
(sitemap session)
@end example"
  (let ((url (session-web-address session)))
    (unless url
      (refuse-command 'sitemap
                      "the focused page has no address to read a sitemap for"))
    (let ((outline (sitemap-outline-file url)))
      (unless (and (string? outline) (not (string-null? outline)))
        (refuse-command
         'sitemap
         (string-append "no outline file can be named for ~a: set XDG_DATA_HOME "
                        "or HOME")
         url))
      (let ((job (session-start-job! session "crawl"
                                     #:arguments (list (cons "url" url)
                                                       (cons "outline" outline)
                                                       (cons "sitemap-first" "1")))))
        ;; The path is recorded before the job can end, and by the id the host
        ;; minted: `note-job-finished!' is what reads it, and it may be called
        ;; the moment this returns.
        (hash-set! (%session-sitemap-jobs session) (job-id job) outline)
        (session-say! session
                      (format #f "reading the sitemap of ~a as a job ~a"
                              url (job-id job)))
        session))))

(define (describe-policy session)
  "Show @var{session}'s policy bundle as one row per section, in the *Policy* buffer.

This is the `describe-policy' command: the readable half of `--dump-policy',
with counts where a full section would be thousands of characters (the two
stylesheets).  The report opens in a buffer of its own (`anansi:policy'); the
rows are returned."
  (let ((rows (policy-report (session-policy session))))
    (show-report-page session %policy-address %policy-buffer-name rows)
    rows))

(define (session-registry session)
  "Return the command registry @var{session} dispatches against.

The registry is a value the session owns: `M-x' reads
`command-registry-commands' and `command-registry-completions' from it,
`describe-command' describes what it holds, and a mode will add to it with
`define-command'.  It holds the core's own commands -- @code{open-url},
@code{open}, @code{switch-buffer}, @code{history-search}, @code{bookmark-jump},
@code{execute-extended-command}, @code{reload}, @code{stop}, @code{restart},
@code{back}, @code{forward}, @code{visit-tree}, @code{zoom}, the five find
commands, @code{switch-engine}, @code{quit}, the tab commands,
@code{split-window-below}, @code{split-window-right} and @code{other-window} --
and nothing else."
  (%session-registry session))

;; ====== Dispatching by name ======

(define (session-command session name)
  "Return the command @var{session} knows as @var{name}, or @code{#f}.

The name is a symbol: @code{'open-url}, @code{'quit}.  A lookup that answers
@code{#f} is not an error -- completion asks about names all the time -- so the
refusal for an unknown name lives in `session-dispatch', which is the caller that
promised to run something."
  (command-registry-ref (session-registry session) name))

(define (session-dispatch session name arguments)
  "Run the command @var{session} knows as @var{name} with @var{arguments}.

@var{name} is a symbol and @var{arguments} is the list the command's argument
spec promises, so @code{(session-dispatch session 'open-url (list url))} is one
argument and @code{(session-dispatch session 'quit '())} is none.  The
implementation is applied to the session and then those arguments, and its value
is returned.

This is what a key binding calls, and the second half of what `M-x' does:
`call-interactively' decides *what* the arguments are by asking, and this decides
who runs.  An unknown name, or an argument count that is not the command's spec,
raises `command-error' with a sentence naming the command -- a command that
silently ignored its arguments would be a command whose test proves nothing.

@example
(session-dispatch session 'open-url (list \"https://example.org/\"))
@end example"
  (let ((command (session-command session name)))
    (unless command
      (refuse-command 'session-dispatch "there is no command named ~s" name))
    (let ((spec (command-arguments command)))
      (unless (= (length spec) (length arguments))
        (refuse-command 'session-dispatch
                        "the command ~s takes ~a argument~a and was given ~a"
                        name
                        (length spec)
                        (if (= 1 (length spec)) "" "s")
                        (length arguments))))
    (apply (command-implementation command) session arguments)))

;; ====== Dispatching the way M-x does ======

;; Ask the user one question, through the capability the session was given, and
;; check the answer against the kind of the question.  Two refusals, both by
;; name: a core without a prompt *capability* cannot ask (a test passes one;
;; M2-01's buffer is a value and M2-03 connects it here), and an answer that is
;; not of the kind the command asked for is refused here rather than one frame
;; deeper, where the sentence would be about a URL instead of about the question.
(define (ask-argument session command kind name)
  (let ((prompt (%session-prompt session)))
    (unless prompt
      (refuse-command
       'call-interactively
       (string-append "the command ~s asks for a ~a, and this core does not "
                      "provide an argument prompt yet: give it after the "
                      "command's name in M-x, or pass it as an argument")
       (command-name command)
       (argument-kind-prompt kind)))
    (let ((value (prompt name kind (argument-kind-prompt kind))))
      (unless (argument-value-valid? kind value)
        (refuse-command 'call-interactively
                        "the ~a read for the command ~s is not one: ~s"
                        (argument-kind-prompt kind)
                        (command-name command)
                        value))
      value)))

(define* (call-interactively session name #:key (arguments #f))
  "Run the command @var{session} knows as @var{name}, reading its arguments.

This is `M-x`: give it a name -- what completion answered, what a key binding
stores -- and it asks for whatever the command's interactive spec says it needs,
then dispatches with the answers.  @code{(call-interactively session 'open-url)}
asks one question through the session's @code{#:prompt} capability, checks that
the answer is a URL, and runs `open-url' with it, so the command that runs is the
one `session-dispatch' runs and the messages on the wire are the same ones.

@var{arguments} is the other way M-x reads them: a list the caller has already
read, which is what the palette passes when a person types the answers after the
command's name (@code{M-x tab-new example.org}).  The list is dispatched as it is
-- `session-dispatch' checks its length against the command's spec -- so there is
one place that runs a command whether its answers came from a prompt or from a
line.

Four refusals, each naming what M-x cannot do:

- an unknown name, which is completion's bug rather than the user's -- a name
  that never reached the registry cannot be described either;
- a command with no interactive spec (@code{#f}), which was defined for the REPL
  or for another command and is not reachable from `M-x' at all;
- arguments given to a command that asks none, or a count the command's spec does
  not promise, which `session-dispatch' refuses by name;
- a core with no prompt, for a command that has an argument to ask for and no
  arguments were given.

A command with an empty interactive spec -- @code{quit} -- asks nothing and runs
at once, which is why the empty spec and @code{#f} are different values and not
both \"no spec\".

@example
(call-interactively session 'open-url)
@result{} #<buffer b3>
(call-interactively session 'tab-new #:arguments (list \"https://example.org/\"))
@end example"
  (let ((command (session-command session name)))
    (unless command
      (refuse-command 'call-interactively "there is no command named ~s" name))
    (let ((interactive (command-interactive-spec command))
          (spec (command-arguments command)))
      (unless interactive
        (refuse-command
         'call-interactively
         (string-append "the command ~s is not interactive: it has no "
                        "interactive spec, so M-x cannot run it")
         name))
      (if arguments
        (session-dispatch session name arguments)
        (let loop ((kinds interactive) (names spec) (answers '()))
          (if (null? kinds)
            (session-dispatch session name (reverse answers))
            (loop (cdr kinds)
                  (cdr names)
                  (cons (ask-argument session command (car kinds) (car names))
                        answers))))))))

;; ====== Asking and telling ======

;; Ask the host one question and return its answer's value: a request, with a
;; reply the core must not lose.
(define (ask session method params)
  ((%session-request session) method params))

;; The session's way of telling the host something, or a refusal naming the
;; procedure that needed it and the event it could not send.
;;
;; A core built without `#:send` cannot show a layout or move focus, so it says
;; so by name -- the same shape as the no-prompt refusal of M1-02 -- instead of
;; laying out panes nobody will ever see.  The kind is the caller's: a command
;; refuses with `command-error' and a session procedure with `session-error'.
(define (require-send session kind procedure event)
  (or (%session-send session)
    (refuse kind procedure
            (string-append "~a has to tell the host to place, hide or release "
                           "views and send ~a, and this core has no way to send "
                           "events: pass #:send to make-session")
            procedure
            event)))

;; Send one core-to-host event, having first checked that this core has a way to.
(define (send-event! session kind procedure event message)
  ((require-send session kind procedure event) message))

;; Publish the session's open prompt, if it has one and the snapshot differs from
;; the last one sent.  The prompt model belongs to `(anansi prompt)'; this is
;; the one place a session turns it into the event the chrome reads, so opening,
;; ticking and closing cannot each invent their own wire shape.
(define (publish-prompt! session)
  (let ((buffer (%session-prompt-buffer session)))
    (when buffer
      (let ((message (prompt-event buffer)))
        (unless (equal? message (%session-prompt-sent session))
          (when (%session-send session)
            (send-event! session 'command-error 'publish-prompt "prompt" message))
          (%set-session-prompt-sent! session message)))))
  session)

;; ====== Modes and the composed keymap (M3-01) ======

;; The mode values enabled on BUFFER, in the buffer's enable order.  A name the
;; registry does not hold is dropped rather than invented: `define-mode' is the
;; only writer of modes, so a missing one is a bug, and composition must not turn
;; it into a guessed keymap.  A session with no buffer -- which cannot happen to a
;; running browser, but can to a test that built its own value -- composes none.
(define (buffer-mode-values session buffer)
  (and buffer
    (filter-map (lambda (name)
                  (mode-registry-ref (%session-modes session) name))
                (buffer-modes buffer))))

(define (session-modes session)
  "Return @var{session}'s mode registry.

The registry is where a mode file defines its mode and where `enable-mode' looks
one up (M3-01).  It is a value the session owns, like the command registry: a test
builds a session and defines the modes it needs, and a running browser holds the
modes its files defined.  A buffer records the names of the modes enabled on it
(`buffer-modes'); this is where those names are given a meaning."
  (%session-modes session))

(define (session-hooks session)
  "Return @var{session}'s hook registry.

The registry is where a mode file defines the hooks it needs and where an event's
name is looked up (M3-02).  It is a value the session owns, like the mode and
command registries: a test builds a session and defines the hooks it needs, and a
running browser holds the hooks its files defined."
  (%session-hooks session))

(define (session-dispatch-hooks! session event)
  "Run the hooks named by @var{event} and return their reports.

This is what the event loop calls after applying an event: the event's
@code{event} field names the hook (a string from the host or a symbol a Scheme
caller sends), and every handler of that hook runs in the order it was added.  A
handler is user code and cannot abort the operation: `dispatch-hook!' isolates
each one and answers the sentences to show, which are split into echo rows so a
multi-line report is still one row per line.  An event nobody hooked answers
@code{'()} and writes nothing, and so does an event whose hook was disabled by its
budget."
  (let* ((name (assoc-ref event "event"))
         (hook (cond
                 [(string? name) (string->symbol name)]
                 [(symbol? name) name]
                 [else #f]))
         (reports (if hook
                    (dispatch-hook! (%session-hooks session)
                                    hook
                                    session
                                    event)
                    '())))
    (when (pair? reports)
      (%set-session-echo! session
                          (append (%session-echo session)
                                  (append-map text->rows reports))))
    reports))

(define (session-keymap session)
  "Return the normal-mode keymap @var{session}'s focused buffer routes keys with.

It is the session's key scheme with the focused buffer's enabled modes composed
over it, in priority order (M3-01).  With no modes enabled it is the scheme's own
map, which is what a session starts with; with modes it is the map
`session-keymap-snapshot' sends in normal mode and `describe-key' can read.  Modes
are normal-mode grammar: an insert or passthrough page has no browser bindings."
  (composition-keymap
   (compose-modes (key-scheme (%session-key-scheme session))
                  (or (buffer-mode-values session (session-buffer session)) '()))))

(define (session-key-mode session)
  "Return @var{session}'s engine mode: @code{normal}, @code{insert} or @code{passthrough}.

It is the mode the host routes the engine's keys by (the key routing, M3-03).  A
session starts in @code{normal}; `insert-mode' and `passthrough-mode' change it,
and `escape' -- what the leader sends -- returns it to @code{normal}."
  (%session-key-mode session))

;; Switch the session's engine mode and publish the map the host routes with.
;; The publication compares snapshots, so a mode command that changes nothing
;; sends nothing; an editor that reaches the loop twice cannot duplicate a map.
(define (set-key-mode! session key-mode)
  (unless (eq? key-mode (%session-key-mode session))
    (%set-session-key-mode! session key-mode)
    (session-publish-keymap! session))
  session)

(define (insert-mode session)
  "Let the focused page take the keyboard; `escape' returns to normal mode."
  (set-key-mode! session 'insert))

(define (normal-mode session)
  "Return the keyboard to the browser's normal grammar."
  (set-key-mode! session 'normal))

(define (passthrough-mode session)
  "Hand the keyboard to the focused page except for the leader, `escape'."
  (set-key-mode! session 'passthrough))

(define (escape session)
  "Return to normal mode from insert or passthrough; already normal does nothing.

This is what the host sends when the leader is pressed in an engine mode
(the key routing, M3-03).  It is a command rather than a binding because the leader
must reach the core in every mode, including the modes whose maps have no
bindings at all."
  (set-key-mode! session 'normal))

;; The description of SEQUENCE in the session's normal-mode map, as C-h k prints
;; it, without leaving it in the echo.  It is parsed by the same grammar the host
;; and the keymaps use, and a typo is a named `command-error` rather than a
;; `key-error' escaping the loop.
(define (key-description session sequence)
  (catch 'key-error
         (lambda ()
           (describe-key (session-registry session)
                         (session-keymap session)
                         sequence))
         (lambda (key procedure message arguments data)
           (refuse-command 'describe-key
                           (apply format #f message arguments)))))

;; The same description, or the refusal's sentence, as a preview the prompt can
;; draw while the person is still typing.  A preview must never throw: the prompt
;; refreshes on every keystroke, and a partial chord is a normal state, not a
;; failed command.
(define (key-description-preview session sequence)
  (catch 'command-error
         (lambda () (key-description session sequence))
         (lambda (key procedure message arguments data)
           (apply format #f message arguments))))

;; One row for the sequence typed so far.  The row's preview is the answer, so a
;; person sees what the chord runs before pressing Return.  With no input the one
;; row is the instruction: a prompt with no row at all would swallow Return
;; without saying why.
(define (describe-key-choice-rows session query)
  (let ((text (string-trim-both query)))
    (if (string-null? text)
      (list
       (make-prompt-row
        #:id "key-sequence-empty"
        #:title "Type a key sequence"
        #:detail "For example C-x C-f, then press Return"
        #:preview "Type a key sequence such as C-x C-f, then press Return."
        #:action (lambda (row)
                   (refuse-command
                    'describe-key
                    "type a key sequence such as C-x C-f, then press Return"))))
      (list
       (make-prompt-row
        #:id "key-sequence"
        #:title text
        #:detail "Describe this key sequence"
        #:preview (key-description-preview session text)
        #:action (lambda (row)
                   (let ((description (key-description session text)))
                     (show-report-page session
                                       %key-address
                                       %key-buffer-name
                                       (text->rows description))
                     description)))))))

(define (describe-key-command session)
  "Read a key sequence and describe the command it runs in the *Key* buffer.

This is C-h k.  It uses the core's prompt buffer, not the synchronous M1-02
`#:prompt' capability, because the native core never supplies that capability and
a key-bound command that refused after the host had consumed its chord would be a
command nobody could run.  The sequence is typed in the notation the keymaps use
(`C-x C-f', not the chord itself), and the prompt says so; its row previews the
description while it is typed.  Return opens the description in a buffer of its
own (`anansi:key'), so it is still on screen after the input prompt closes.  A
sequence that is not in the key grammar refuses by name and leaves the prompt
open, so a typo is corrected rather than swallowed."
  (show-command-prompt! session
                        "Describe key: type a sequence such as C-x C-f, then Return"
                        'key
                        (lambda (query) (describe-key-choice-rows session query))))

;; The whole grammar of a session as the text `describe-bindings' shows in the
;; *Bindings* buffer: one line per binding, in key-sequence order, with the
;; command it runs.  A sequence and the command are the same pair the compiled
;; snapshot carries, so a report cannot name a binding the host would not route.
;; The first row says which scheme and which engine mode the grammar is, because
;; a browser has one grammar at a time and a list without its name is a puzzle.
(define (session-bindings-text session)
  (let* ((keymap (session-keymap session))
         (bindings (keymap-bindings keymap)))
    (string-append
     (format #f "the ~a grammar in ~a mode, ~a bindings~%~%"
             (keymap-name keymap)
             (%session-key-mode session)
             (length bindings))
     (string-join
      (map (lambda (entry)
             ;; The sequence is padded so the command names line up and a person
             ;; reads the list as a table, which is what a cheat sheet is.
             (format #f "  ~a  ~a"
                     (string-pad-right (car entry) 16)
                     (cdr entry)))
           bindings)
      "\n")
     "\n")))

(define (describe-bindings session)
  "List every binding of the focused buffer's grammar in the *Bindings* buffer.

This is the @code{describe-bindings} command: the cheat sheet for the grammar
that is actually in force -- the session's key scheme with the focused buffer's
enabled modes composed over it, in the engine mode the keyboard is in -- one line
per key sequence, in the keymap's own order, with the command each one runs.  The
first line names the scheme and the mode and counts the bindings.  It reads the
same composed keymap `C-h k' reads and the host routes with, so what it prints is
what a key does; @code{C-h k} answers for one sequence and this answers for all of
them.  The report opens in a buffer of its own (`anansi:bindings'); the rows are
returned."
  (let* ((text (session-bindings-text session))
         (rows (text->rows text)))
    (show-report-page session %bindings-address %bindings-buffer-name rows)
    rows))

(define (session-keymap-snapshot session)
  "Return the compiled snapshot of @var{session}'s active grammar.

It is the six-field value the key routing makes the host's routing contract, built
from the composed keymap of the focused buffer in normal mode, or the empty map of
an insert or passthrough page, with the session's engine mode in `mode'.  The
`which-key' object carries the config's presentation rows and drawing caps
(enabled, delay, max characters, max rows, max lines; ADR-098), so a reload
republishes the map when any of them changes.  `main' sends it once after the
handshake, and `session-publish-keymap!' sends it again when a mode, the engine
mode, the focus or the presentation changes it."
  (let ((config (%session-config session)))
    (keymap-snapshot (session-keymap session)
                     #:mode (%session-key-mode session)
                     #:which-key (config-value config 'which-key)
                     #:which-key-delay (config-value config 'which-key-delay)
                     #:which-key-max-chars (config-value config 'which-key-max-chars)
                     #:which-key-max-rows (config-value config 'which-key-max-rows)
                     #:which-key-max-lines (config-value config 'which-key-max-lines))))

;; The compiled snapshot the session last had, which is the one the host was
;; sent or would have been sent with no host.  `make-session' seeds the cache
;; from the first compile and every change publishes through it, so reading it is
;; the current map without composing a second time -- which is what keeps a
;; bundle read off the same snapshot the window routes with.
(define (session-compiled-keymap session)
  (or (%session-keymap-sent session) (session-keymap-snapshot session)))

(define (session-publish-keymap! session)
  "Publish @var{session}'s compiled keymap when it differs from the last one sent.

This is how a mode's keys reach the host without the host asking the core
anything: the snapshot is a value, so it is compared and sent only when the
compiled map changes.  A session with no `#:send' keeps the value and sends
nothing, exactly as the strip and the prompt do -- a caller with no host gets the
state and no traffic.  A focus change between two buffers with the same modes, or
enabling a mode that claims no keys, therefore sends nothing."
  (let ((snapshot (session-keymap-snapshot session)))
    (unless (equal? snapshot (%session-keymap-sent session))
      (when (%session-send session)
        (send-event! session 'command-error 'session-publish-keymap!
                     %keymap-changed
                     (cons (cons "event" %keymap-changed) snapshot)))
      (%set-session-keymap-sent! session snapshot)))
  session)

;; The mode named NAME, or a refusal that lists what the registry has.  A name
;; arrives as a symbol from Scheme and as a string from a prompt or a file, so both
;; are accepted by spelling; anything else is the caller's mistake and is refused
;; before a registry lookup can answer #f for the wrong reason.
(define (mode-named session procedure name)
  (let ((symbol (cond
                  [(symbol? name) name]
                  [(string? name) (string->symbol name)]
                  [else
                    (refuse-command
                     procedure
                     "~s is not a mode name: a mode is named by a symbol"
                     name)])))
    (or (mode-registry-ref (%session-modes session) symbol)
      (refuse-command
       procedure
       "there is no mode named ~s; this session has ~s"
       symbol
       (map mode-name (mode-registry-modes (%session-modes session)))))))

;; True when NAME's callback is already running for BUFFER.  A mode's name lands
;; on the buffer only after an enable (and leaves it only after a disable), so a
;; callback that reaches its own mode would pass the already/not-yet check again
;; and recurse; the markers this reads are pushed for the duration of a callback.
(define (mode-work-marked? session buffer name)
  (member (cons (buffer-id buffer) name) (%session-mode-work session)))

;; Run a mode's CALLBACK with its name marked as in progress for BUFFER, and
;; restore the marker list whatever the callback does: on failure the marker is
;; removed and the error re-raised, and a nested enable has already restored its
;; own.  The callback receives the mode itself, as the API documents.
(define (call-mode-callback session buffer mode callback)
  (let ((previous (%session-mode-work session)))
    (%set-session-mode-work! session
                             (cons (cons (buffer-id buffer) (mode-name mode))
                                   previous))
    (catch #t
           (lambda () (callback session buffer mode))
           (lambda (key . arguments)
             (%set-session-mode-work! session previous)
             (apply throw key arguments)))
    (%set-session-mode-work! session previous)))

;; ====== Capability grants (M7-06, R-3) ======

;; A mode declares the capabilities it may ask the platform for
;; (`mode-capabilities'); the grant is what a person allowed this session to let
;; it have.  The table lives in the session and nowhere else: a grant answers a
;; question asked in this session, and a reload of the configuration does not
;; inherit one.
;; A capability list a grant names: symbols, each in the vocabulary
;; (`mode-capability-vocabulary'), refused by name otherwise.
(define (check-mode-capabilities procedure capabilities)
  (unless (and (list? capabilities) (every symbol? capabilities))
    (refuse-command procedure "capabilities are a list of symbols, not ~s" capabilities))
  (for-each
   (lambda (capability)
     (unless (memq capability (mode-capability-vocabulary))
       (refuse-command procedure
                       "a capability is one of ~a, not ~s"
                       (string-join (map symbol->string (mode-capability-vocabulary)) ", ")
                       capability)))
   capabilities)
  (delete-duplicates capabilities))

(define (session-mode-grants session)
  "Return the capability grants @var{session} holds, as an alist of mode name to capabilities.

Each row is @code{(mode-name capability ...)} and only the grants a person gave
are in it."
  (%session-mode-grants session))

(define (session-mode-granted? session name capability)
  "Return @code{#t} when @var{session} has granted @var{capability} to the mode @var{name}."
  (let ((row (assq name (%session-mode-grants session))))
    (and row (memq capability (cdr row)) #t)))

(define* (grant-mode-capabilities! session name capabilities)
  "Grant @var{capabilities} to the mode @var{name} for @var{session} and return them.

This is the one writer of the grant table.  It is what the capability prompt's
Allow row calls and what a mode file can call for a capability it has already
asked for some other way; a capability outside `mode-capability-vocabulary' is
refused by name, because a grant nobody can ask about is not a grant."
  (let ((known (check-mode-capabilities 'grant-mode-capabilities! capabilities)))
    (let ((row (assq name (%session-mode-grants session))))
      (%set-session-mode-grants! session
                                 (if row
                                   (begin
                                     (set-cdr!
                                      row
                                      (append (cdr row)
                                              (remove (lambda (capability)
                                                        (memq capability (cdr row)))
                                                      known)))
                                     (%session-mode-grants session))
                                   (cons (cons name (delete-duplicates known))
                                         (%session-mode-grants session)))))
    known))

;; The capabilities of MODE that SESSION has no grant for, in declaration order.
(define (session-ungranted-capabilities session mode)
  "Return the capabilities @var{mode} declares that @var{session} has not been granted."
  (remove (lambda (capability)
            (session-mode-granted? session (mode-name mode) capability))
          (mode-capabilities mode)))

;; The names of a capability list, as a sentence a person reads: "network and clipboard".
(define (capability-names capabilities)
  (cond
    [(null? capabilities) "none"]
    [(null? (cdr capabilities)) (symbol->string (car capabilities))]
    [else
      (string-append
       (string-join (map symbol->string (drop-right capabilities 1)) ", ")
       " and "
       (symbol->string (car (last-pair capabilities))))]))

;; Ask the person to allow MODE's ungranted capabilities.
;;
;; Two rows and no third: Allow grants them for this session and enables the mode
;; on BUFFER now that nothing is ungranted; Deny leaves the mode off and says so.
;; The prompt is the only question a mode's capabilities ever cost a person, and
;; it is asked once per mode and capability: the grant is remembered, so enabling
;; the mode again -- a toggle, another buffer -- asks nothing.
(define (mode-capability-prompt session mode ungranted buffer)
  (let ((name (mode-name mode))
        (names (capability-names ungranted)))
    (show-command-prompt!
     session
     (format #f "The mode ~a asks for ~a" name names)
     'mode-capability
     (lambda (query)
       (list
        (make-prompt-row
         #:id "allow"
         #:title "Allow"
         #:detail (format #f "grant ~a to ~a for this session" names name)
         #:action (lambda (row)
                    (grant-mode-capabilities! session name ungranted)
                    (enable-mode session name #:buffer buffer)))
        (make-prompt-row
         #:id "deny"
         #:title "Deny"
         #:detail (format #f "do not enable ~a" name)
         #:action (lambda (row)
                    (session-say!
                     session
                     (format #f
                             "the mode ~a stays off: you did not grant it ~a"
                             name
                             names)))))))))

(define* (enable-mode session name #:key (buffer (session-buffer session)) (grant #f))
  "Enable the mode @var{name} on @var{buffer} and return the mode.

This is the procedure a mode file calls, and the only writer of a buffer's mode
list.  The mode is looked up in `session-modes'; a name the session does not have,
a buffer that is not one, and a mode already enabled are refused by name, because
silence would hide a typo in a file the user cannot debug.  The mode's enable
callback runs *before* the buffer records the mode, so a callback that fails
leaves this mode off the buffer -- though a companion the callback already
enabled stays enabled.  A callback is user code and may enable a companion mode
itself; the buffer's list is read again after it returns, so the companion stays
and this mode is appended once.  A callback that reaches this mode again is
refused by name rather than recursing.  When the buffer has the keyboard the
composed keymap is published in the same step, which is how a mode's keys reach
the host while the browser is running.

@var{buffer} defaults to the focused buffer; naming another buffer is what a mode
file uses to prepare a tab it is not showing.

A mode that declares capabilities (M7-06's R-3) is asked about first: the
capabilities the session has not been granted open a prompt -- Allow records the
grant for this session and enables the mode, Deny leaves the mode off and says so
-- and the call answers @code{#f} rather than a mode.  @var{grant} skips the
question for a caller that is the person's own instruction (the configuration's
@code{modes} row passes @code{#:grant #t}) and records the grant instead.

@example
(enable-mode session 'blocklist)
@end example"
  (let ((mode (mode-named session 'enable-mode name)))
    (unless (buffer? buffer)
      (refuse-command 'enable-mode "enable-mode needs a buffer, not ~s" buffer))
    (let ((enabled-name (mode-name mode)))
      ;; M7-06, R-3: a mode that declares capabilities the session has not been
      ;; granted is asked about instead of enabled.  The prompt's Allow row records
      ;; the grant and calls this procedure again; a mode with no capabilities, or
      ;; one already granted, goes straight to enabling.  `#:grant #t` is for a
      ;; caller that *is* the person's instruction -- the configuration's own mode
      ;; rows -- and it records the grant without asking.
      (let ((ungranted (session-ungranted-capabilities session mode)))
        (if (and (not (null? ungranted)) (not grant))
          (begin
            ;; The prompt is open; its Allow row enables the mode, and this call
            ;; answers that it asked rather than that it enabled.
            (mode-capability-prompt session mode ungranted buffer)
            #f)
          (begin
            (unless (null? ungranted)
              (grant-mode-capabilities! session enabled-name ungranted))
            (when (memq enabled-name (buffer-modes buffer))
              (refuse-command 'enable-mode
                              "the mode ~s is already enabled on ~s"
                              enabled-name
                              (buffer-id buffer)))
            (when (mode-work-marked? session buffer enabled-name)
              (refuse-command 'enable-mode
                              "the mode ~s is already being enabled on ~s"
                              enabled-name
                              (buffer-id buffer)))
            (let ((callback (mode-enable mode)))
              (when callback (call-mode-callback session buffer mode callback)))
            ;; The callback is user code and may have enabled a companion mode.
            ;; Read the list again instead of writing one captured before it ran,
            ;; and add this name only if the callback did not already do it.
            (let ((current (buffer-modes buffer)))
              (unless (memq enabled-name current)
                (set-buffer-modes! buffer (append current (list enabled-name)))))
            (session-publish-keymap! session)
            ;; A mode can compile request or content rules, so the host's copy is
            ;; stale until the bundle is sent again (M6-01, M6-05).  A hidden
            ;; buffer's modes are not in the focused bundle; the focus move
            ;; publishes when it is shown.  A session with no window has nobody to
            ;; tell.
            (when (and (%session-send session)
                    (eq? buffer (session-buffer session)))
              (session-publish-policy-if-changed! session))
            mode))))))

(define* (disable-mode session name #:key (buffer (session-buffer session)))
  "Disable the mode @var{name} on @var{buffer} and return the mode.

This is the other half of `enable-mode', and the same refusals apply: an unknown
name, a buffer that is not one and a mode that is not enabled are named instead of
ignored.  The disable callback runs while the buffer still records the mode, so a
callback that fails leaves the mode enabled rather than half removed; the buffer
stops claiming it only after the callback has returned.  A callback may disable a
companion mode, so the name is removed from the list the buffer has after the
callback, not from a copy taken before it.  A callback that reaches this mode
again is refused by name rather than recursing.  The composed keymap is published
when the buffer has the keyboard."
  (let ((mode (mode-named session 'disable-mode name)))
    (unless (buffer? buffer)
      (refuse-command 'disable-mode "disable-mode needs a buffer, not ~s" buffer))
    (let ((enabled-name (mode-name mode)))
      (unless (memq enabled-name (buffer-modes buffer))
        (refuse-command 'disable-mode
                        "the mode ~s is not enabled on ~s"
                        enabled-name
                        (buffer-id buffer)))
      (when (mode-work-marked? session buffer enabled-name)
        (refuse-command 'disable-mode
                        "the mode ~s is already being disabled on ~s"
                        enabled-name
                        (buffer-id buffer)))
      (let ((callback (mode-disable mode)))
        (when callback (call-mode-callback session buffer mode callback)))
      ;; As with enable, the callback may have changed other modes; remove this
      ;; name from the list the buffer has now, not from a stale copy.
      (let ((current (buffer-modes buffer)))
        (when (memq enabled-name current)
          (set-buffer-modes! buffer (delq enabled-name current))))
      (session-publish-keymap! session)
      (when (and (%session-send session)
              (eq? buffer (session-buffer session)))
        (session-publish-policy-if-changed! session))
      mode)))

;; Split TEXT into the rows the echo area holds: one per line, with the empty
;; trailing line a closing newline would make dropped.  The echo is a list of rows
;; and a description is one row per line, so the two shapes meet here once.
(define (text->rows text)
  (let loop ((start 0) (rows '()))
    (let ((end (string-index text #\newline start)))
      (cond
        [end (loop (+ end 1) (cons (substring text start end) rows))]
        [(< start (string-length text))
         (reverse (cons (substring text start (string-length text)) rows))]
        [else (reverse rows)]))))

(define (describe-mode session)
  "Describe the modes enabled in the focused buffer, in the *Mode* buffer.

This is the @code{describe-mode} command, and it is where a mode's documentation,
its declared events and capabilities, the keys it claims and the conflicts
composition resolved become something a person reads.  The report opens in a
buffer of its own (`anansi:mode'); the text is returned."
  (let* ((buffer (session-buffer session))
         (modes (or (buffer-mode-values session buffer) '()))
         ;; The session's grants travel with the description (M7-06, R-3), so a
         ;; mode that declares a capability prints what it was granted beside it.
         (text (describe-modes (key-scheme (%session-key-scheme session)) modes
                               #:grants (session-mode-grants session))))
    (show-report-page session %mode-address %mode-buffer-name (text->rows text))
    text))

;; ====== The auto-rule commands (ADR-109) ======

;; One rule as the words a row and a report use.  One wording for both, so the
;; mode names a prompt's detail prints and the ones *Auto-rules* lists cannot
;; disagree.
(define (auto-rule-detail rule)
  "Return the modes RULE enables, as the words a prompt row shows."
  (string-join (map symbol->string (auto-rule-modes rule)) " "))

;; What a rule's pattern covers, in the words a preview uses: a host covers its
;; subdomains, and a URL prefix covers everything under it.
(define (auto-rule-scope-text rule)
  "Return what RULE's pattern matches, as one phrase a preview can carry."
  (if (auto-rule-host-pattern? (auto-rule-pattern rule))
    (format #f "~a and its subdomains" (auto-rule-pattern rule))
    (format #f "every page whose address starts with ~a" (auto-rule-pattern rule))))

;; A rule as one line of the *Auto-rules* report: the pattern, the modes, where
;; the rule came from, and whether it matches the page in focus.
(define (auto-rule-report-line rule source url)
  (format #f "  ~a  ~a  ~a~a"
          (string-pad-right (auto-rule-pattern rule) 34)
          (string-pad-right (auto-rule-detail rule) 20)
          (string-pad-right source 8)
          (cond
            [(not url) "no page in focus"]
            [(auto-rule-matches? rule url) "matches this page"]
            [else "does not match this page"])))

;; Re-apply the session's auto-rules to every buffer it shows, answering the
;; rows a mode callback raised.  A rule is session-wide, so adding or removing
;; one re-arms every page at once rather than waiting for each to navigate.
(define (session-rearm-auto-rules! session)
  "Re-apply @var{session}'s auto-rules to every buffer and answer the rows."
  (let ((rows '()))
    (for-each (lambda (buffer)
                (set! rows (append rows (apply-auto-rules! session buffer))))
              (session-buffers session))
    rows))

;; Put RULE into this session's own rules and re-arm every buffer, or refuse by
;; name.  A rule whose pattern the configuration's row already uses is refused
;; rather than shadowed: the next reload would put the row's rule back, and two
;; rules for one pattern with different modes is a question nobody asked.  A
;; pattern this session already has a rule for replaces it, which is how a
;; person adds a mode to a site they already ruled.
(define (session-auto-rule-add! session rule)
  "Add @var{rule} to @var{session}'s own auto-rules and re-arm every buffer.

A rule the session's registry cannot honour is refused by name: an unknown mode,
a pattern the configuration's @code{auto-rules} row already rules.  The rule is
read by @code{(anansi auto-rule)} before it gets here, so what is left to check
is what only the session knows -- which modes it has and which rules it already
holds.  Answers the rule."
  (unless (auto-rule? rule)
    (refuse-command 'auto-rule-add "~s is not an auto-rule" rule))
  (let* ((pattern (auto-rule-pattern rule))
         (registry (%session-modes session))
         (configured (find (lambda (existing)
                             (string=? pattern (auto-rule-pattern existing)))
                           (%session-configured-auto-rules session)))
         (unknown (filter (lambda (name) (not (mode-registry-ref registry name)))
                          (auto-rule-modes rule)))
         (existing (find (lambda (existing)
                           (string=? pattern (auto-rule-pattern existing)))
                         (%session-auto-rules session))))
    (when configured
      (refuse-command
       'auto-rule-add
       "the configuration's auto-rules row already rules ~a: edit config.scm and reload"
       pattern))
    (unless (null? unknown)
      (refuse-command 'auto-rule-add
                      "there is no mode named ~a; this session has ~s"
                      (string-join (map symbol->string unknown) ", ")
                      (map mode-name (mode-registry-modes registry))))
    (%set-session-auto-rules!
     session
     (if existing
       (map (lambda (held) (if (eq? held existing) rule held))
            (%session-auto-rules session))
       (append (%session-auto-rules session) (list rule))))
    (for-each (lambda (row) (append-messages! session (list row)))
              (session-rearm-auto-rules! session))
    (session-say! session
                  (format #f "auto-rule ~a: ~a"
                          (if existing "updated" "added")
                          (auto-rule-row rule)))
    rule))

;; The removal of a rule this session holds: the configuration's rules are the
;; file's, so removing one is refused with the file named rather than pretended.
(define (session-auto-rule-remove! session rule)
  "Remove @var{rule} from @var{session}'s own auto-rules and re-arm every buffer.

A rule the configuration's @code{auto-rules} row gave is refused by name: the row
is the file's, and a reload would put the rule back.  Answers the rule."
  (unless (and (auto-rule? rule)
            (memq rule (%session-auto-rules session)))
    (refuse-command
     'auto-rule-delete
     "the auto-rule ~a is not one this session added; edit config.scm and reload"
     (if (auto-rule? rule) (auto-rule-row rule) rule)))
  (%set-session-auto-rules! session (delq rule (%session-auto-rules session)))
  (for-each (lambda (row) (append-messages! session (list row)))
            (session-rearm-auto-rules! session))
  (session-say! session (format #f "auto-rule removed: ~a" (auto-rule-row rule)))
  rule)

(define (auto-rule-add-rows session query)
  "Return the rows of the `auto-rule-add` prompt for @var{query}."
  (let ((text (string-trim-both query)))
    (if (string-null? text)
      (list
       (make-prompt-row
        #:id "auto-rule-empty"
        #:title "Type a rule such as example.com reader"
        #:detail "a host, or an absolute URL prefix, then the modes to enable"
        #:preview (string-append
                   "Type a host such as example.com -- which covers its "
                   "subdomains -- then the modes to enable there, such as "
                   "reader dark.")
        #:action (lambda (row)
                   (refuse-command
                    'auto-rule-add
                    "type a host or a URL prefix and the modes to enable there, such as example.com reader"))))
      (let ((rule (catch 'auto-rule-error
                        (lambda () (auto-rule-from-row text))
                        (lambda (key . arguments) (exception-sentence key arguments)))))
        (if (auto-rule? rule)
          (list
           (make-prompt-row
            #:id "auto-rule"
            #:title (auto-rule-row rule)
            #:detail (format #f "enable ~a" (auto-rule-detail rule))
            #:annotation (format #f "on ~a" (auto-rule-scope-text rule))
            #:preview (format #f "Enable ~a on ~a."
                              (auto-rule-detail rule)
                              (auto-rule-scope-text rule))
            #:action (lambda (row) (session-auto-rule-add! session rule))))
          (list
           (make-prompt-row
            #:id "auto-rule-invalid"
            #:title text
            #:detail "not a rule"
            #:preview rule
            #:action (lambda (row)
                       (refuse-command 'auto-rule-add "~a" rule)))))))))

(define (auto-rule-delete-row session rule source)
  "Return the `auto-rule-delete` prompt row for @var{rule} from @var{source}."
  (make-prompt-row
   #:id (format #f "auto-rule-~a-~a" source (auto-rule-row rule))
   #:title (auto-rule-pattern rule)
   #:detail (auto-rule-detail rule)
   ;; The annotation is text, not a symbol: a prompt row is what the window draws.
   #:annotation (symbol->string source)
   #:preview (format #f "Stop auto-enabling ~a on ~a."
                     (auto-rule-detail rule)
                     (auto-rule-scope-text rule))
   #:action
   (lambda (row)
     (if (eq? source 'session)
       (session-auto-rule-remove! session rule)
       (refuse-command
        'auto-rule-delete
        "the auto-rule ~a comes from the configuration's auto-rules row: remove it from config.scm and reload"
        (auto-rule-row rule))))))

(define (auto-rule-delete-rows session query)
  "Return the rows of the `auto-rule-delete` prompt: every rule in force."
  (append
   (map (lambda (rule) (auto-rule-delete-row session rule 'config))
        (%session-configured-auto-rules session))
   (map (lambda (rule) (auto-rule-delete-row session rule 'session))
        (%session-auto-rules session))))

(define (auto-rule-add session)
  "Add a rule that turns modes on for the sites the rule matches.

This is the @code{auto-rule-add} command.  Its prompt takes one line typed the
way a configuration row is written: a host such as @code{example.com}, which
covers that host and its subdomains, or an absolute URL prefix such as
@code{https://example.com/docs}, then the mode names to enable there, separated
by spaces.  The row previews what the rule would do while it is typed, and a row
that is not a rule says why.  Return adds the rule to this session and re-arms
every buffer at once, so the page in focus changes without a reload; a mode name
this session does not have, and a pattern the configuration's @code{auto-rules}
row already rules, are refused by name.  A rule added here lives until the
session ends: the configuration's row is what survives a restart.

@example
(auto-rule-add session)
@end example"
  (show-command-prompt!
   session "Add auto-rule: PATTERN MODE ..." 'auto-rule
   (lambda (query) (auto-rule-add-rows session query))))

(define (auto-rule-delete session)
  "Remove a rule this session added, choosing from the rules in force.

This is the @code{auto-rule-delete} command.  Its prompt lists every rule in
force -- the configuration's row first, then the rules commands added -- with the
modes each enables and where it came from.  Choosing one this session holds
removes it and re-arms every buffer, so a page whose modes the rule turned on
loses them at once; choosing one the configuration's @code{auto-rules} row gave
is refused by name, because the row is the file's and a reload would put the rule
back.  A session with no rules says so and opens no prompt.

@example
(auto-rule-delete session)
@end example"
  (if (null? (session-auto-rules session))
    (session-say! session
                  "no auto-rule is in force: add one with auto-rule-add, or the configuration's auto-rules row")
    (show-command-prompt!
     session "Delete auto-rule" 'auto-rule
     (lambda (query) (auto-rule-delete-rows session query)))))

(define (auto-rules-report session)
  "Return the text of the *Auto-rules* report: the rules in force, and what
each matches.

This is what the @code{list-auto-rules} command shows.  Every rule in force is
one line: its pattern, the modes it enables, whether it came from the
configuration's row or from this session, and whether it matches the page in
focus."
  (let* ((configured (%session-configured-auto-rules session))
         (own (%session-auto-rules session))
         (buffer (session-buffer session))
         (url (and buffer (buffer-url buffer))))
    (string-append
     (format #f "~a auto-rule~a in force: ~a from the configuration, ~a from this session~%~%"
             (+ (length configured) (length own))
             (if (= 1 (+ (length configured) (length own))) "" "s")
             (length configured)
             (length own))
     (if (and (null? configured) (null? own))
       (string-append
        "  no rule is in force: `auto-rule-add' adds one to this session, and the\n"
        "  configuration's `auto-rules' row adds the ones that outlive it\n")
       (string-append
        (string-join
         (append
          (map (lambda (rule) (auto-rule-report-line rule "config" url)) configured)
          (map (lambda (rule) (auto-rule-report-line rule "session" url)) own))
         "\n")
        "\n"))
     (if url
       (format #f "~%the page in focus is ~a\n" url)
       "\n"))))

(define (list-auto-rules session)
  "List the auto-rules in force and what each matches, in the *Auto-rules* buffer.

This is the @code{list-auto-rules} command: the answer to \"why is reader mode
on for this site?\".  It prints every rule in force -- the configuration's
@code{auto-rules} row first, then the rules commands added -- with the modes it
enables, where it came from and whether it matches the page in focus, in a
buffer of its own (`anansi:auto-rules').  The report's rows are returned.

@example
(list-auto-rules session)
@end example"
  (let* ((text (auto-rules-report session))
         (rows (text->rows text)))
    (show-report-page session %auto-rules-address %auto-rules-buffer-name rows)
    rows))

;; ====== A buffer of the core's own rows (M3-07, M3-09) ======

;; Show an internal page in the focused window, in a buffer of its own.
;;
;; The page is a data URL the core built from rows (M3-07's REPL transcript, M3-09's
;; job table), and the buffer is the one whose address is ADDRESS -- so asking for
;; the page twice shows the same buffer twice rather than growing a new one every
;; time a command runs.  It is the start, error and crash pages' shape with one
;; difference: those replace the page a buffer is already on, and this one is a
;; page a person asks for, so it gets its own buffer and the page they were reading
;; is still a tab switch away.
(define (show-internal-page session address title page-url)
  "Show the internal page @var{page-url} in a buffer addressed @var{address}.

@var{title} is the buffer's name, which the mode line and the strip show.  The
focused window is pointed at the buffer (created when the session has none with
that address) and navigated to the document.  Answers the buffer.

The page marker is @code{transcript}, the one marker both of the core's own row
pages share: `reload' on one of them asks the core for the rows again rather than
handing the engine the address @code{anansi:repl}, which is not a URL an engine can
resolve."
  (require-send session 'command-error 'show-internal-page %view-show)
  (let* ((existing (find (lambda (candidate)
                           (equal? (buffer-url candidate) address))
                         (session-buffers session)))
         (buffer (or existing (new-buffer! session)))
         (window (session-window session)))
    (set-window-buffer! window buffer)
    (ensure-window-view! session 'show-internal-page window buffer)
    (show-window! session 'command-error 'show-internal-page window)
    (focus-window! session
                   'command-error
                   'show-internal-page
                   window
                   (window-focus? window))
    (set-buffer-page! buffer 'transcript page-url)
    (set-buffer-url! buffer address)
    (set-buffer-title! buffer title)
    (navigate-buffer! session buffer page-url)
    (touch-buffer-tab! session buffer)
    (refresh-buffer-tab-lifecycle! session buffer)
    buffer))

;; ====== The core's reports, in buffers of their own ======
;;
;; `describe-face', `list-faces', `describe-bindings', `describe-key',
;; `describe-mode' and `describe-policy' used to leave their text in the echo
;; area: a report of ten to sixty rows that the window clips and the next command
;; replaces.  A report is buffer content -- a person reads it top to bottom,
;; scrolls it, selects from it and keeps it beside the page they came from -- so
;; each one is an internal rows page in a buffer of its own, the shape *Jobs*,
;; *Bookmarks* and *Checks* already have.  The echo area stays for the one line a
;; command wants to say.

(define %face-address "anansi:face")
(define %face-buffer-name "*Face*")
(define %faces-address "anansi:faces")
(define %faces-buffer-name "*Faces*")
(define %bindings-address "anansi:bindings")
(define %bindings-buffer-name "*Bindings*")
(define %key-address "anansi:key")
(define %key-buffer-name "*Key*")
(define %mode-address "anansi:mode")
(define %mode-buffer-name "*Mode*")
(define %policy-address "anansi:policy")
(define %policy-buffer-name "*Policy*")
(define %auto-rules-address "anansi:auto-rules")
(define %auto-rules-buffer-name "*Auto-rules*")

(define (show-report-page session address title rows)
  "Show ROWS as the internal report page at ADDRESS, in a buffer named TITLE.

The rows are the report's own text, one line each; the page is a data URL the
core builds from them (`rows-page-url'), so the engine renders it like any other
page, and the buffer keeps its readable address (`anansi:faces',
`anansi:bindings', ...) for the mode line and the visit tree.  Answers the
buffer."
  (show-internal-page session address title (rows-page-url title rows)))

(define (session-prompt-buffer session)
  "Return the prompt this session has open, or #f when none is."
  (%session-prompt-buffer session))

(define (session-input-prompt session)
  "Return the single-line input prompt @var{session} has open, or @code{#f}.

It is the prompt `show-input-prompt!' opened (M3-07): a question with one line of
text and no rows, whose Return runs the action the command registered.  Keeping it
apart from the find prompt is what lets `session-prompt-input!' send a keystroke to
the right reader -- a page search or a form the person is typing."
  (%session-input-prompt session))

(define (show-input-prompt! session title action)
  "Show a single-line prompt titled @var{title}, and run @var{action} on Return.

@var{action} is called as @code{(ACTION session text)} when the person presses
Return, with the prompt still open so a refusal can leave the text where it was.
The prompt has no rows and no source: what is typed is the line, not a filter, and
`session-prompt-input!' edits it through the same `prompt' event the host already
sends.  Answers the prompt it opened."
  (unless (procedure? action)
    (refuse-command 'show-input-prompt!
                    "an input prompt's action is a procedure, not ~s"
                    action))
  (let ((prompt (make-prompt #:title title #:limit 1)))
    (session-show-prompt! session prompt)
    (%set-session-input-prompt! session prompt)
    (%set-session-input-action! session action)
    prompt))

;; One edit to the input prompt: text appends, BS deletes, Return runs the action
;; and closes, ESC closes.  The arrows do nothing, because there is no list to move
;; in: a prompt with no rows that moved a selection would move nothing.
(define (input-prompt-input! session prompt kind value)
  (cond
    [(equal? kind "text")
     (prompt-set-input! prompt (string-append (prompt-input prompt) value))
     (publish-prompt! session)]
    [(equal? kind "key")
     (cond
       [(equal? value "RET")
        (let ((action (%session-input-action session))
              (text (prompt-input prompt)))
          ;; The action runs before the prompt closes, so a refusal can keep the
          ;; text: a person who mistyped a form does not retype it.
          (action session text)
          (when (eq? prompt (%session-prompt-buffer session))
            (session-close-prompt! session)))]
       [(member value '("ESC" "C-g")) (session-close-prompt! session)]
       [(equal? value "BS")
        (let ((input (prompt-input prompt)))
          (unless (string-null? input)
            (prompt-set-input! prompt
                               (substring input 0 (- (string-length input) 1)))
            (publish-prompt! session)))]
       [else #f])]
    [else #f]))

(define (session-find-prompt session)
  "Return the page search's prompt @var{session} has open, or @code{#f}.

It is the prompt `find-in-page' opened, kept apart from the session's general
prompt field so that `session-prompt-input!' can tell a search from a list of
rows: a find prompt has no rows, and a character typed into it is the query rather
than a filter.  The field is @code{#f} when no find is open, and it is cleared
whenever the prompt it names is closed -- accepted, cancelled, or replaced by
another prompt -- so it never names a prompt a keystroke may not edit."
  (%session-find-prompt session))

(define (session-show-prompt! session buffer)
  "Show BUFFER as the session's prompt and publish its snapshot.

BUFFER is an open prompt from `(anansi prompt)'; the session keeps at most
one, so showing another closes the one it replaces.  A closed prompt is refused
before the old one is touched.  A session with no `#:send' keeps the value and
sends nothing, which is what a headless test needs."
  (unless (prompt? buffer)
    (refuse-session 'session-show-prompt!
                    "a session's prompt is a prompt value, not ~s"
                    buffer))
  (unless (prompt-open? buffer)
    (refuse-session 'session-show-prompt!
                    "a session cannot show a closed prompt: ~s"
                    buffer))
  (let ((replaced (%session-prompt-buffer session)))
    (when (and replaced (not (eq? replaced buffer)))
      ;; A page's permission prompt is being replaced before the person chose a
      ;; row: the engine is holding the page's callback, so deny it now.
      (let ((pending (%session-pending-permission session)))
        (when (and pending (eq? (car pending) replaced))
          (session-cancel-pending-permission! session)))
      (prompt-close! replaced)
      ;; A replaced find prompt is no longer open, so the session must stop
      ;; calling it the find prompt: `session-prompt-input!' compares against this
      ;; field, and a stale value would send the next keystroke of the prompt that
      ;; replaced it to the page search.
      (when (eq? replaced (%session-find-prompt session))
        (%set-session-find-prompt! session #f)
        (%set-session-find-forward! session #t))
      (when (eq? replaced (%session-input-prompt session))
        (%set-session-input-prompt! session #f)
        (%set-session-input-action! session #f))
      (when (eq? replaced (%session-hint-prompt session))
        (session-hint-prompt-closed! session replaced))))
  (%set-session-prompt-buffer! session buffer)
  (%set-session-prompt-sent! session #f)
  (publish-prompt! session))

(define (session-prompt-tick! session)
  "Apply the prompt's asynchronous deliveries and publish any change.

It answers the session, so an event loop can call it once a frame or once a
tick; a session with no open prompt is a no-op."
  (let ((buffer (%session-prompt-buffer session)))
    (when (and buffer (prompt-tick! buffer))
      (publish-prompt! session)))
  session)

(define (session-close-prompt! session)
  "Close the session's prompt, publish `prompt.close', and answer the session.

Closing an already-closed session is a no-op.  The prompt value is closed before
the event is sent, so a source delivery that arrives afterwards cannot reopen
it."
  (let ((buffer (%session-prompt-buffer session)))
    (when buffer
      ;; Closing a page's permission prompt without choosing a row (ESC, a
      ;; command, any close) must answer the held callback with a denial.
      (let ((pending (%session-pending-permission session)))
        (when (and pending (eq? (car pending) buffer))
          (session-cancel-pending-permission! session)))
      (prompt-close! buffer)
      (when (%session-send session)
        (send-event! session 'command-error 'close-prompt "prompt.close"
                     (prompt-close-event)))
      (%set-session-prompt-buffer! session #f)
      (%set-session-prompt-sent! session #f)
      ;; The find prompt's own field points at a prompt that is now closed: a find
      ;; nobody is looking at must not keep a claim on the next keystroke.  The
      ;; same goes for the input prompt (M3-07) and the action its Return ran.
      (when (eq? buffer (%session-find-prompt session))
        (%set-session-find-prompt! session #f)
        (%set-session-find-forward! session #t))
      (when (eq? buffer (%session-input-prompt session))
        (%set-session-input-prompt! session #f)
        (%set-session-input-action! session #f))
      ;; A hint prompt that closes -- by ESC, by a command, or because another
      ;; prompt replaced it -- takes its labels out of the page with it.
      (when (eq? buffer (%session-hint-prompt session))
        (session-hint-prompt-closed! session buffer))))
  session)

;; The rectangle WINDOW occupies in the session's frame, as the list
;; `frame-layout' answered with, without the window in front of it.
;;
;; The frame answers where every pane goes and this is the lookup of one of those
;; answers: the session sends one `view.show' per window it is asked about, and
;; the frame is the only thing that knows the numbers.
(define (window-rect session window)
  (let ((entry (find (lambda (leaf) (eq? (car leaf) window))
                     (frame-layout (session-frame session)))))
    (unless entry
      (refuse-session 'window-rect
                      "~s is not a window of this session's frame"
                      window))
    (cdr entry)))

;; Tell the host where WINDOW's view sits, as the protocol's `view.show`: the
;; view handle and its rectangle as a JSON array of four whole pixels.  A second
;; one for the same view is a resize, which is exactly what it is after a split or
;; a `resize-frame!'.
(define (show-window! session kind procedure window)
  (let ((buffer (window-buffer window)))
    (send-event! session kind procedure %view-show
                 (append
                  (list (cons "event" %view-show)
                        (cons "view" (window-view window))
                        (cons "rect" (list->vector (window-rect session window))))
                  ;; Name the buffer this pane shows so the window can tell a split
                  ;; whose panes share one page from one whose panes show different
                  ;; ones.  A pane with no buffer has no id to send.
                  (if buffer
                    (list (cons "buffer" (buffer-id buffer)))
                    '())))))

;; Tell the host whether WINDOW's view has the keyboard.  A pane with no view has
;; nothing to focus: the host has never heard of it, and inventing a handle here
;; would be a message about a view nobody created.
(define (focus-window! session kind procedure window focused)
  (unless (window-view window)
    (refuse kind procedure
            "the window ~s has no view, so there is nothing to focus on the host"
            window))
  (send-event! session kind procedure %view-focus
               (list (cons "event" %view-focus)
                     (cons "view" (window-view window))
                     (cons "focused" focused)))
  ;; The focused buffer's modes decide which map the host routes with (M3-01),
  ;; so a pane that gains the keyboard is where the compiled map may change
  ;; without a mode changing.  The publication compares snapshots, so a focus
  ;; move between two buffers with the same modes sends nothing.  The same move
  ;; changes whose modes compile the request and content rules, so the policy follows.
  (when focused
    (session-publish-keymap! session)
    (when (%session-send session)
      (session-publish-policy-if-changed! session))))

;; ====== The buffer and its view ======

;; Mint the next buffer id and remember the buffer as the current one.
;;
;; The pane is already there -- the session starts with one -- so a new buffer no
;; longer brings a window with it: `open-url' points the focused pane at this
;; buffer, and a buffer nobody shows has no mode line and no view until that
;; happens.
(define (new-buffer! session)
  ;; A buffer starts on the engine the current buffer uses: the session's engine
  ;; is a policy the last switch set, not a constant, and a new page should not
  ;; silently send a person back to the default adapter.
  (let* ((current (session-buffer session))
         (engine (if current (buffer-engine current) %engine))
         (buffer (make-buffer #:id (mint-buffer-id (%session-next-id session))
                              #:engine engine)))
    (%set-session-next-id! session (+ 1 (%session-next-id session)))
    buffer))

;; The view handle of WINDOW, asking the host for one when it has none.
;;
;; The handle belongs to the pane and not to the buffer (M1-01): a second window
;; on the same buffer asks for a second view, because one view cannot be drawn in
;; two rectangles.  A window that already has a handle reuses it -- the same page
;; in the same pane keeps the view it was given -- and a view the host lost in an
;; engine crash is replaced when the window is told to forget it (the failure model).
;; Ask the host for one view of BUFFER on ENGINE, and return its handle.
;;
;; It does not put the handle in a window: `ensure-window-view!' owns the pane
;; and `switch-engine' has to create every pane's replacement *before* any of
;; them is shown, so that a host which refuses the engine leaves every pane on the
;; view it already had.  The answer is checked here because a handle that is not a
;; string is the host's mistake in the one place every caller would otherwise
;; repeat the check.
(define (create-view! session procedure buffer engine)
  (let* ((value (ask session
                     %view-create
                     (list (cons "buffer" (buffer-id buffer))
                           (cons "engine" engine))))
         (view (and (list? value) (assoc-ref value "view"))))
    (unless (and (string? view) (> (string-length view) 0))
      (refuse-session procedure
                      "view.create answered ~s, which is not a view handle"
                      value))
    view))

(define (create-view-with-proxy! session procedure buffer)
  ;; Create one view for BUFFER and give it the buffer's route before anyone can
  ;; navigate it.  A refusal destroys the view nobody saw and propagates, because
  ;; a view that went direct under a proxy buffer would hide the one failure this
  ;; feature must not hide.
  (let ((view (create-view! session procedure buffer (buffer-engine buffer))))
    (catch 'command-error
           (lambda ()
             (apply-buffer-proxy! session procedure buffer view)
             view)
           (lambda (key . arguments)
             (catch 'ipc-error
                    (lambda ()
                      (ask session %view-destroy (list (cons "view" view))))
                    (lambda ignored #f))
             (apply throw key arguments)))))

(define (ensure-window-view! session procedure window buffer)
  (or (window-view window)
    (let ((view (create-view-with-proxy! session procedure buffer)))
      (set-window-view! window view)
      view)))

;; ====== Independent buffers ======
;;
;; A frame's panes may show the same buffer -- Emacs's `C-x 2' clones the pane,
;; not the page -- or different ones.  `split-buffer' decides what a split does,
;; and a navigation away from a shared buffer forks the focused pane first: the
;; panes (and tabs) it leaves behind keep the page they were on.  These are the
;; values that machinery is built from, and `new-buffer', `open-url-new-buffer'
;; and `switch-buffer-here' are the explicit commands that reach it.

;; Mint a fresh buffer that begins as a copy of BUFFER: the same engine, page,
;; title, load state, variables, modes and visit cursor, under a new buffer id.
;; The copy shares nothing mutable with BUFFER, so navigating one never moves
;; the other.  It is a new buffer and not a new visit: it keeps BUFFER's visit
;; cursor, and its first navigation records its own child of that visit.
(define (clone-buffer! session buffer)
  (let ((clone (new-buffer! session)))
    (set-buffer-engine! clone (buffer-engine buffer))
    (set-buffer-url! clone (buffer-url buffer))
    (set-buffer-title! clone (buffer-title buffer))
    (set-buffer-load-state! clone (buffer-load-state buffer))
    (set-buffer-variables! clone (list-copy (buffer-variables buffer)))
    (set-buffer-modes! clone (buffer-modes buffer))
    (set-buffer-visit-cursor! clone (buffer-visit-cursor buffer))
    (set-buffer-page! clone (buffer-page buffer) (buffer-page-url buffer))
    (set-buffer-retired-page! clone (buffer-retired-page buffer))
    clone))

;; How many windows of the workspace show BUFFER: one means navigating it moves
;; only that pane, and more means it is shared by panes or tabs.
(define (buffer-window-count session buffer)
  (length (filter (lambda (window) (eq? (window-buffer window) buffer))
                  (workspace-windows session))))

(define (buffer-shared? session buffer)
  (> (buffer-window-count session buffer) 1))

;; Give WINDOW a private copy of the buffer it shows, so a navigation of WINDOW
;; no longer moves the panes it shared that buffer with.  The host is told where
;; the pane is again because `view.show' now names the clone, when this core has
;; a way to tell it.  Answers the clone.
(define (fork-buffer-for-window! session window)
  (let* ((buffer (window-buffer window))
         (clone (clone-buffer! session buffer)))
    (set-window-buffer! window clone)
    (when (and (window-view window) (%session-send session))
      (show-window! session 'command-error 'fork-buffer window))
    (refresh-buffer-tab-lifecycle! session clone)
    clone))

;; The buffer a navigation of WINDOW to ADDRESS should use.  When WINDOW's
;; buffer is shared with another window and ADDRESS is not the page it is already
;; on, the focused pane forks a clone first: navigating away from a shared buffer
;; leaves the other panes (and the tabs they sit in) on the page they had.
;; Otherwise the buffer is the one WINDOW already shows, or a fresh one when it
;; had none.
(define (navigation-buffer! session window address)
  (let ((buffer (window-buffer window)))
    (cond
      [(not buffer) (new-buffer! session)]
      [(and (buffer-shared? session buffer)
         (not (equal? (buffer-url buffer) address)))
       (fork-buffer-for-window! session window)]
      [else buffer])))

;; Point WINDOW at BUFFER, creating a view for it when the pane has none or when
;; the buffer speaks another engine, and navigate that view to the page BUFFER is
;; on.  Other panes are left alone even when they show the old buffer: this is
;; how a split's panes are combined with any buffer the session already has.
(define (show-buffer-in-window! session procedure window buffer)
  (let ((current (window-buffer window)))
    (unless (eq? current buffer)
      ;; A view was created for the engine of the buffer the pane showed; a
      ;; buffer on another engine needs a view of its own, so the old handle goes.
      (when (and (window-view window)
              current
              (not (equal? (buffer-engine current) (buffer-engine buffer))))
        (let ((old (window-view window)))
          (set-window-view! window #f)
          (catch 'ipc-error
                 (lambda () (ask session %view-destroy (list (cons "view" old))))
                 (lambda ignored #f))))
      (set-window-buffer! window buffer)
      (ensure-window-view! session procedure window buffer)
      (show-window! session 'command-error procedure window)
      (when (window-focus? window)
        (focus-window! session 'command-error procedure window #t))
      (let ((address (buffer-address buffer)))
        (when (and address (window-view window))
          (navigate-view! session buffer (window-view window) address)))
      (let ((tab (tab-for-window session window)))
        (when tab (refresh-tab-lifecycle! session tab)))
      (touch-buffer-tab! session buffer)))
  buffer)

;; ====== The start page, the error page and the crash page (M1-04, M1-07) ======

;; The address a view should be sent to show BUFFER: the data URL when the buffer
;; is on an internal page, and its ordinary URL otherwise.  A split or a second
;; pane needs this because it navigates a new view to what the buffer is showing,
;; and `anansi:start' is a name for people, not a document an engine can load.
(define (buffer-address buffer)
  (or (buffer-page-url buffer) (buffer-url buffer)))

;; The arguments of a navigate command.  The engine is given URL; when BUFFER is
;; on an internal page, the host is also given the readable address to put in
;; its chrome, so a person reads `anansi:start' or the URL that failed rather
;; than a percent-encoded document.  A normal navigation has one address and
;; needs no second field.
(define (navigate-arguments buffer url)
  (if (buffer-page buffer)
    (append (list (cons "url" url) (cons "display" (buffer-url buffer)))
            (if (memq (buffer-page buffer) '(error crash))
              (list (cons "displayState" "failed"))
              '()))
    (list (cons "url" url))))

;; The buffer a view is showing, or #f when the view is not in any window.
;;
;; The event loop uses this rather than the focused buffer: a title or load event
;; names a view, and with more than one pane the focused pane is not necessarily
;; the one the engine is reporting about.
(define (session-buffer-for-view session view)
  "Return the buffer the pane holding @var{view} shows, or @code{#f}.

A view handle belongs to a pane, and a pane belongs to a window, so this is the
walk from one to the other: an event that names a view names a page, and a
handler that wants to act on the page -- a mode's, not the core's -- asks here.
@code{#f} is a view this session does not show, which is what a report for a
destroyed pane looks like."
  (let ((window (window-for-view session view)))
    (and window (window-buffer window))))

(define (session-view-tab-unloaded? session view)
  "Answer whether VIEW belongs to a tab whose engine surfaces were released.

A suspended view cannot produce a fresh report: the host destroyed its engine, so
any event naming it was queued before the suspend.  The event loop asks this
before it writes a URL, title or load state, so a late report cannot silently
change the page a later resume would bring back."
  (let ((window (window-for-view session view)))
    (and window
      (let ((tab (tab-for-window session window)))
        (and tab (eq? (tab-lifecycle tab) 'unloaded))))))

;; Every view showing BUFFER, in frame order.  A page belongs to its buffer, so
;; an operation that changes the page -- zoom, showing an error page, retrying
;; one -- applies to all of them instead of only the pane that happened to have
;; the keyboard.
(define (views-showing session buffer)
  (filter-map window-view
              (filter (lambda (window)
                        (eq? (window-buffer window) buffer))
                      (workspace-windows session))))

;; Every window of every tab, in tab order and frame order.  An engine event can
;; name a view of a tab nobody is looking at -- a background tab loads too -- and
;; the core still has to find the pane and the buffer it belongs to.  A command
;; that acts on the active layout uses `frame-windows' of `session-frame' instead.
(define (workspace-windows session)
  (append-map (lambda (tab) (frame-windows (tab-frame tab)))
              (workspace-tabs (%session-workspace session))))

;; Navigate one VIEW of BUFFER to URL.  All three navigation sites -- an ordinary
;; open, the error page replacing a failed document, and a split telling its new
;; pane what it shows -- go through here, so the request's shape and the zoom
;; that follows it are the same in each.
;;
;; The buffer's zoom is sent after the navigate and again when the engine reports
;; the new document (the core's `view.url-changed' path).  An engine keeps zoom
;; per site, so a page on another host would otherwise open at 100% while the
;; buffer still records the person's factor; the report-time application is the
;; one that lands after the new site is current.
(define (navigate-view! session buffer view url)
  ;; A new navigation supersedes a stop: the mark belongs to the load it was
  ;; asked for, and a failure of this new document must not be swallowed.
  (clear-view-stopping! session view)
  (ask session
       %view-command
       (list (cons "view" view)
             (cons "command" "navigate")
             (cons "arguments" (navigate-arguments buffer url))))
  (apply-buffer-zoom! session buffer view))

;; Navigate every pane of BUFFER to URL and record that a load was asked for.
;; The URL belongs to the buffer, not to the pane that had focus, so a split must
;; not keep showing the old page while the mode line names the new one.  The
;; caller has already created or placed the view it is acting from.
(define (navigate-buffer! session buffer url)
  (for-each (lambda (pane-view)
              (navigate-view! session buffer pane-view url))
            (views-showing session buffer))
  ;; A new navigation supersedes the internal document a recovery left behind;
  ;; `recover-buffer!' records its retired page again after asking for this one.
  (set-buffer-retired-page! buffer #f)
  (set-buffer-load-state! buffer 'started))

;; ====== Recording a visit (M1-08) ======

;; Append a visit for BUFFER's navigation to URL to the session's tree, and point
;; the buffer's cursor at it.  The parent is the cursor the buffer had, which is
;; what makes A -> B -> back -> C leave B and C as siblings: the cursor was A
;; when C was opened.  It is called after the engine has been asked for the page,
;; so a navigation the host refused leaves no node behind; the title is the
;; buffer's at that point, which is `#f' for a page whose title has not arrived.
(define (note-title! session buffer title)
  "Record the @var{title} the engine reported for @var{buffer} and return it.

A page reports its title after the navigation that recorded the visit, and it is
the same visit, so this is what lets `C-x h' label a row with the name the person
saw instead of its address.  An internal page's title is the core's own
explanation -- page could not be loaded, renderer crashed -- and is not what the
visit is called; the visit keeps the title of the document the engine was asked
to load.  A buffer that has not navigated has no visit to rename, and one whose
page is internal keeps its title to itself.  Either way the tab showing the
buffer has a new row, so the strip's revision moves (M1-09)."
  (set-buffer-title! buffer title)
  (unless (buffer-page buffer)
    (let ((cursor (buffer-visit-cursor buffer)))
      (when cursor
        (history-retitle! (session-history session) cursor title))))
  (touch-buffer-tab! session buffer)
  buffer)

;; The visit as the index's own tuple: the trees' column order, with a title
;; that has not arrived written as the empty string (the schema's visitNode says a
;; title is a string) and a canonical URL the merge computed.
;;
;; An absent column is the symbol `null' and not `#f': the IPC encoder writes JSON
;; `null' for that symbol (the IPC), while `#f' is the JSON boolean `false', and
;; a root visit whose parent went out as `false' was a message the host refused --
;; which disconnected the core on the first navigation (M4-04).
(define (visit-message node)
  (vector (history-node-id node)
          (or (tree-node-parent node) 'null)
          (history-node-url node)
          (or (history-node-canonical node) 'null)
          (or (history-node-title node) "")
          (history-node-at node)
          (symbol->string (history-node-engine node))
          (history-node-visits node)))

;; M4-03: tell the host's derived index what the visit tree gained.  The core owns
;; the tree and the host owns the index (the trees, rule 3), so a navigation is a
;; delta and not a request: the host upserts the row by its id and answers nothing.
;; A session with no `#:send` -- a test's -- keeps the tree and sends nothing.
(define (publish-visit! session node)
  (when (%session-send session)
    (send-event! session 'command-error 'publish-visit "tree.append"
                 (list (cons "event" "tree.append")
                       (cons "tree" "visit")
                       (cons "nodes" (vector (visit-message node))))))
  node)

(define (note-visit! session buffer url)
  (let* ((parent (buffer-visit-cursor buffer))
         (node (history-visit! (session-history session)
                               parent
                               url
                               #:title (buffer-title buffer)
                               #:engine (buffer-engine buffer))))
    (set-buffer-visit-cursor! buffer (history-node-id node))
    (publish-visit! session node)
    node))

(define (reload-buffer! session buffer)
  "Ask every pane of @var{buffer} to reload the page it already shows."
  (for-each
   (lambda (pane-view)
     (ask session
          %view-command
          (list (cons "view" pane-view)
                (cons "command" "reload")
                (cons "arguments" '()))))
   (views-showing session buffer))
  (set-buffer-retired-page! buffer #f)
  (set-buffer-load-state! buffer 'started))

(define (window-for-view session view)
  "Return the window of @var{session} whose view is @var{view}, or @code{#f}.

An event names a view and the core has to find the pane that holds it before it
can change the buffer the pane shows.  The search covers every tab, not only the
active one: a background tab's engine loads and reports its title and URL, and a
view the core cannot find is a page nobody can finish opening.  A view that no
window holds is a view this session already forgot -- the host can report a load
that lost the race with a destroy -- and @code{#f} is the honest answer."
  (find (lambda (window) (equal? (window-view window) view))
        (workspace-windows session)))

;; Run a page's navigation, and if the host refuses it, publish the state that is
;; already written before re-raising.  A command may set the page marker and title
;; before it can navigate (the crash page must be marked even when the host refuses
;; the document), so the lifecycle and strip cannot wait for a navigation that
;; never happened.  On success the caller publishes once itself.
(define (navigate-page-views! session buffer thunk)
  (catch #t
         thunk
         (lambda (key . arguments)
           (refresh-buffer-tab-lifecycle! session buffer)
           (touch-buffer-tab! session buffer)
           (apply throw key arguments))))

;; A card on the start page names a webpage and nothing else: only http and
;; https addresses are rendered, so a bookmark or a visit with a javascript: or
;; data: address cannot become a link on the browser's own page.
(define (web-address? value)
  (and (string? value)
    (or (string-prefix? "http://" value)
      (string-prefix? "https://" value))))

;; The newest webpage visits as `(title . url)' cards, newest first and one per
;; URL.  The order is the visit time, the same order `history-list-rows' uses,
;; and the list is capped by the configured row.
(define (recent-visit-cards session limit)
  "Return up to LIMIT newest webpage visits as @code{(title . url)} cards."
  (if (<= limit 0)
    '()
    (let* ((nodes (history-nodes (session-history session)))
           (indexed (map (lambda (node index) (cons node index))
                         nodes (iota (length nodes))))
           (ordered
            (map car
                 (sort indexed
                       (lambda (left right)
                         (let ((left-at (or (history-node-at (car left)) 0))
                               (right-at (or (history-node-at (car right)) 0)))
                           (if (= left-at right-at)
                             (> (cdr left) (cdr right))
                             (> left-at right-at))))))))
      (let loop ((rest ordered) (seen '()) (kept '()) (remaining limit))
        (cond
          [(or (null? rest) (= remaining 0)) (reverse kept)]
          [else
            (let* ((node (car rest))
                   (url (history-node-url node))
                   (title (history-node-title node)))
              (if (and (web-address? url) (not (member url seen)))
                (loop (cdr rest)
                      (cons url seen)
                      (cons (cons (if (and (string? title)
                                        (not (string-null? title)))
                                    title
                                    url)
                                  url)
                            kept)
                      (- remaining 1))
                (loop (cdr rest) seen kept remaining)))])))))

;; The bookmarks as `(title . url)' cards in file order, one per URL and capped
;; by the configured row.
(define (bookmark-start-cards session limit)
  "Return up to LIMIT bookmark links as @code{(title . url)} cards."
  (if (<= limit 0)
    '()
    (let loop ((rest (bookmark-tree-links (session-bookmark-tree session)))
               (seen '()) (kept '()) (remaining limit))
      (cond
        [(or (null? rest) (= remaining 0)) (reverse kept)]
        [else
          (let* ((entry (car rest))
                 (link (cdr entry))
                 (url (bookmark-link-url link))
                 (title (bookmark-link-name link)))
            (if (and (web-address? url) (not (member url seen)))
              (loop (cdr rest)
                    (cons url seen)
                    (cons (cons (if (and (string? title)
                                      (not (string-null? title)))
                                  title
                                  url)
                                url)
                          kept)
                    (- remaining 1))
              (loop (cdr rest) seen kept remaining)))]))))

;; The start page as SESSION's current configuration renders it.  The rows are
;; read on every call so a reload, a preset or a new tab sees the page the
;; configuration describes now, and an unset session uses the key table's
;; defaults through `session-preset-base'.
(define (session-start-page-url session)
  (let* ((config (session-preset-base session))
         (show-recent? (config-value config 'start-page-show-recent))
         (recent-limit (config-value config 'start-page-recent-limit))
         (show-bookmarks? (config-value config 'start-page-show-bookmarks))
         (bookmark-limit (config-value config 'start-page-bookmark-limit)))
    (start-page-url #:heading (config-value config 'start-page-heading)
                    #:message (config-value config 'start-page-message)
                    #:links (config-value config 'start-page-links)
                    #:recent (if show-recent?
                              (recent-visit-cards session recent-limit)
                              '())
                    #:bookmarks (if show-bookmarks?
                                 (bookmark-start-cards session bookmark-limit)
                                 '())
                    #:show-keys? (config-value config 'start-page-show-keys))))

;; Show the start document in BUFFER, shown in WINDOW, and return the buffer.
;; The start page is what a fresh buffer begins on and what `show-start-page'
;; returns to, so both share this body: the document is encoded from the current
;; configuration, the pane's view is created or reused, and the navigation,
;; visit and strip follow.
(define (show-start-page-in! session procedure window buffer)
  (let ((page-url (session-start-page-url session)))
    (set-window-buffer! window buffer)
    (set-buffer-url! buffer (start-page-address))
    (set-buffer-title! buffer #f)
    (set-buffer-page! buffer 'start page-url)
    (ensure-window-view! session procedure window buffer)
    (show-window! session 'command-error procedure window)
    (focus-window! session
                   'command-error
                   procedure
                   window
                   (window-focus? window))
    (navigate-page-views!
     session buffer
     (lambda () (navigate-buffer! session buffer page-url)))
    (note-visit! session buffer (buffer-url buffer))
    (refresh-buffer-tab-lifecycle! session buffer)
    (touch-buffer-tab! session buffer)
    buffer))

(define (show-start-page session)
  "Show the start page in the focused window and return its buffer.

This is what a browser does before the first URL: the session already holds the
start buffer and its SXML document, and this procedure asks the host for the
pane's view, places and focuses it, and sends @code{view.command} @code{navigate}
with the data URL `start-page-url' built.  The buffer's readable URL stays
@code{anansi:start}, so the mode line and the visit tree name a place a
person recognises.

A core with no @code{#:send} refuses before it creates a view, the same way
`open-url' does: a view nobody can place is a request that bought nothing."
  (require-send session 'command-error 'show-start-page %view-show)
  (let* ((window (session-window session))
         (buffer (navigation-buffer! session window (start-page-address))))
    (show-start-page-in! session 'show-start-page window buffer)))

(define (new-buffer session)
  "Show a fresh buffer in the focused window, leaving the other panes alone.

This is the `new-buffer` command.  It mints a new buffer showing the start page
and points the focused window at it; any other pane or tab keeps the buffer it
was showing.  It is the explicit half of `split-buffer`'s `independent` split: a
pane gets a page of its own without navigating away from the one it had."
  (require-send session 'command-error 'new-buffer %view-show)
  (let* ((window (session-window session))
         (buffer (new-buffer! session)))
    (show-start-page-in! session 'new-buffer window buffer)))

(define (show-error-page session view url reason)
  "Show the error page for @var{url} in every pane showing @var{view}'s buffer.

The event loop calls this after a @code{view.load-changed} event says a load
failed.  The buffer keeps the URL that failed -- that is the place the user asked
for and the place `reload' retries -- while the engine is sent the SXML error
page's data URL, and the page marker records that this pane is showing an
internal page.  The buffer's title becomes the page's title at once, so the mode
line printed on the same event says what happened rather than the old page's
name, and every pane of that buffer is navigated so a split cannot keep showing
the page that failed.

@code{#f} is answered when there is no buffer for the view, when the tab has
been unloaded (its engine surfaces were deliberately released, so a late report
is about a document nobody can be showing), when the buffer is already showing
the error page, or when it is showing the crash page: a second failure page would
replace the first one's
reason with a failure to display it, and a late load failure after a crash is a
report about the dead document, not a new page.  A load event about the error
page itself must not start that loop."
  (let* ((window (window-for-view session view))
         (buffer (and window (window-buffer window)))
         (tab (and window (tab-for-window session window))))
    (and buffer tab
      (not (eq? (tab-lifecycle tab) 'unloaded))
      ;; A crash page is the explanation of a dead renderer and stays until
      ;; restart; a failed load after it is a report about that dead document,
      ;; not a new page.  An error page is equally sticky against a second one.
      (not (memq (buffer-page buffer) '(error crash)))
      (string? url)
      (> (string-length url) 0)
      (let ((page-url (error-page-url url reason)))
        (set-buffer-page! buffer 'error page-url)
        (set-buffer-title! buffer "Page could not be loaded")
        ;; The error document may be loading, but the thing the buffer stands for
        ;; is the address that failed.  A mode line that said `started' would
        ;; claim a retry nobody asked for, and the window would have no honest
        ;; state to show until the explanation itself finished.
        (set-buffer-load-state! buffer 'failed)
        (navigate-page-views!
         session buffer
         (lambda ()
           (for-each (lambda (pane-view)
                       (navigate-view! session buffer pane-view page-url))
                     (views-showing session buffer))))
        (refresh-buffer-tab-lifecycle! session buffer)
        (touch-buffer-tab! session buffer)
        buffer))))

;; Show the crash page in every pane of the buffer that VIEW belongs to.
;;
;; This is the answer to a @code{view.crashed} event: the renderer is gone, but
;; the buffer is not.  It keeps its address -- the place the person was reading --
;; and the crash page explains what happened and names @code{R}, which navigates
;; that same address again.  A second crash while the crash page is already up is
;; ignored, so a crash page whose own renderer dies cannot make the core navigate
;; to itself forever.
(define (show-crash-page session view reason)
  "Show the crash page for the buffer showing @var{view} after its renderer ended.

The event loop calls this after a @code{view.crashed} event.  The buffer keeps
the URL it was on, so @code{restart} can navigate back to it, and every pane
showing the buffer is sent the crash page's data URL: a split whose second view
is still alive must not keep showing a page the first one lost.  The page's title
becomes the buffer's at once, so the mode line says what happened rather than the
dead page's name, and the load state stays @code{failed} -- the page never
finished, and the explanation is not a new navigation.

@code{#f} is answered when there is no buffer for the view, when the tab has
been unloaded (a suspended view cannot report a renderer that no longer exists),
when the buffer has no address to name, or when it is already showing the crash
page."
  (let* ((window (window-for-view session view))
         (buffer (and window (window-buffer window)))
         (tab (and window (tab-for-window session window))))
    (and buffer tab
      (not (eq? (tab-lifecycle tab) 'unloaded))
      (not (eq? (buffer-page buffer) 'crash))
      (let ((url (buffer-url buffer)))
        (and (string? url)
          (> (string-length url) 0)
          (let ((page-url (crash-page-url url reason)))
            (set-buffer-page! buffer 'crash page-url)
            (set-buffer-title! buffer "Renderer crashed")
            (set-buffer-load-state! buffer 'failed)
            (navigate-page-views!
             session buffer
             (lambda ()
               (for-each (lambda (pane-view)
                           (navigate-view! session buffer pane-view page-url))
                         (views-showing session buffer))))
            (refresh-buffer-tab-lifecycle! session buffer)
            (touch-buffer-tab! session buffer)
            buffer))))))

;; ====== Opening a URL ======

;; Open URL in BUFFER, shown in WINDOW, and return the buffer.  This is the body
;; `open-url' and `open-url-new-buffer' share once each has chosen its buffer:
;; the pane's view is created or reused, placed, focused and navigated, and the
;; visit and the strip follow.  The caller has already checked its URL and its
;; send capability, and names PROCEDURE in a host refusal.
(define (open-url-in-window! session procedure window buffer url)
  (set-window-buffer! window buffer)
  (ensure-window-view! session procedure window buffer)
  (show-window! session 'command-error procedure window)
  (focus-window! session
                 'command-error
                 procedure
                 window
                 (window-focus? window))
  ;; The new address is committed only after the engine has accepted the
  ;; navigation.  A host that refuses it leaves the buffer on the page it was
  ;; on -- URL, page marker and visit cursor still agreeing -- instead of a
  ;; mode line naming a page the visit tree has never heard of.  The page
  ;; marker is cleared for the request, because a navigation away from an
  ;; internal page is an ordinary one.
  (let ((page (buffer-page buffer))
        (page-url (buffer-page-url buffer)))
    (set-buffer-page! buffer #f #f)
    (catch #t
           (lambda () (navigate-buffer! session buffer url))
           (lambda (key . arguments)
             (set-buffer-page! buffer page page-url)
             (apply throw key arguments))))
  (set-buffer-url! buffer url)
  (set-buffer-title! buffer #f)
  (note-visit! session buffer url)
  ;; A URL opened in the active tab may replace a crash page, so the tab's
  ;; lifecycle is derived from the pages its panes now show.
  (let ((tab (workspace-active-tab (%session-workspace session))))
    (refresh-tab-lifecycle! session tab))
  (touch-buffer-tab! session buffer)
  buffer)

(define (open-url session url)
  "Open URL in the focused window, creating its buffer and view.

This is the @code{open-url} command.  It takes one argument, the URL, and it is
what M0-07's exit criteria name: a Scheme command that opens a URL on a real
engine.  The URL is sent verbatim -- canonicalisation is araneola's job
(the trees), and a core that rewrote URLs would be an authority the engine
already is.

What it sends, in this order, is the message sequence the milestones ask for.
First @code{view.create}, with the buffer's id and the engine's name, once per
*window*: its answer is the view handle, which is stored in the pane before
anything else is said to that view.  Then @code{view.show}, with that handle and
the rectangle the pane occupies in the frame -- a view the host has created but
been told nothing about is a view nobody can see.  Then @code{view.focus}, so the
host knows this pane is the one the keyboard belongs to.  Then
@code{view.command} with the command @code{navigate} and the argument
@code{\"url\"} -- a command's own arguments travel under @code{arguments} so that
each one is validated against its own schema (the IPC).  A window that
already has a view reuses it: the same page in the same pane keeps the view it
was given.

The buffer is created if the session has none, and the focused window is pointed
at it: that is the one pane a command applies to, and a second window on the same
page is what a split is for.  The load state becomes @code{started}: the core has
asked for a load, and what the engine makes of it arrives as a
@code{view.load-changed} event that M0-08 applies.  Nothing is drawn here -- the
mode line is chrome, and `(anansi frame)' composes its text.

The buffer is returned.  A failure to talk to the host propagates as the
transport's `ipc-error', and the buffer keeps the URL, title, page and visit
cursor it had: a refused navigation is not a page the user reached, so the mode
line and the tree still agree.  A core with no
@code{#:send} refuses before it creates anything, because a view it cannot place
is a request that bought nothing."
  (unless (and (string? url) (> (string-length url) 0))
    (refuse-command 'open-url "open-url needs a URL to open, not ~s" url))
  (require-send session 'command-error 'open-url %view-show)
  (let* ((window (session-window session))
         (buffer (navigation-buffer! session window url)))
    (open-url-in-window! session 'open-url window buffer url)))

;; ====== Independent buffer commands ======

(define (open-url-new-buffer session url)
  "Open URL in a new independent buffer in the focused window.

This is `open-url-new-buffer`.  It is `open-url` with a new buffer: the focused
window is pointed at a fresh buffer (minted here) and navigated to URL, and both
the buffer the window was showing and any other pane or tab that showed it stay
exactly where they were.  A URL that is not a non-empty string is refused by
name, as `open-url` refuses it, and a core with no `#:send` refuses before it
mints anything."
  (unless (and (string? url) (> (string-length url) 0))
    (refuse-command 'open-url-new-buffer
                    "open-url-new-buffer needs a URL to open, not ~s" url))
  (require-send session 'command-error 'open-url-new-buffer %view-show)
  (let* ((window (session-window session))
         (buffer (new-buffer! session)))
    (open-url-in-window! session 'open-url-new-buffer window buffer url)))

;; ====== Reloading the page (M1-04) ======

(define (reload session)
  "Reload the page in the focused window, asking the engine for it again.

This is the @code{reload} command.  It sends @code{view.command} @code{reload}
for the focused window's view; the engine reloads the page it is already showing,
so the page keeps its history, form state and scroll position as the engine
defines them, and the core does not navigate to the URL it happens to hold.  The
buffer's URL is still checked because a window with no page has nothing to
reload, and the browser's history remains its visit tree (M1-08), not the
engine's back/forward list.

A buffer showing the error page is one exception: its engine view holds the
error document, so reloading it would show the same failure again.  The command
navigates to the URL that failed instead, which is what `g' after an error should
mean, and the visit tree keeps the visit the failure belongs to: a retry of the
place the user is standing is not a new place.  A crash page is the other: its
document is the core's explanation, and `g' recovers the page the buffer kept,
exactly as `R' does, rather than reloading the crash document.  A session whose
buffer has no URL says so by name instead of asking the engine to reload
@code{#f}, and a window whose view is gone
says so rather than creating one without placing it.  The buffer is returned, as
@code{open-url} returns it."
  (let* ((window (session-window session))
         (buffer (window-buffer window)))
    (unless buffer
      (refuse-command
       'reload
       (string-append "the command reload has nothing to reload: the focused "
                      "window is not showing a page")))
    (let ((url (buffer-url buffer)))
      (unless (and (string? url) (> (string-length url) 0))
        (refuse-command
         'reload
         "the command reload has nothing to reload: the buffer ~s has no URL"
         (buffer-id buffer)))
      (let ((view (window-view window)))
        (unless view
          (refuse-command
           'reload
           (string-append "the command reload has nothing to reload: the focused "
                          "window has no view")))
        ;; An error page is not the page the user asked for: reloading the data
        ;; URL would show the same failure again, so `g' retries the URL that
        ;; failed by navigating to it.  A crash page is the same kind of
        ;; internal document, and `restart' is the recovery `R' advertises, so
        ;; `g' takes the same path instead of reloading the crash document and
        ;; leaving a load the core deliberately ignores.  Every other page,
        ;; including the start page, is reloaded by the engine as it stands.
        (cond
          [(eq? (buffer-page buffer) 'crash) (recover-buffer! session buffer)]
          [(eq? (buffer-page buffer) 'error)
           (retry-internal-page! session buffer #f url)]
          [else (reload-buffer! session buffer)])
        buffer))))

;; ====== Restarting after a crash (M1-07) ======

(define (restart session)
  "Restart the page in the focused window after its renderer crashed.

This is the @code{R} command.  A crash leaves the buffer and its address in place
and shows the crash page, so restarting is a navigation back to the address the
buffer already holds -- not a new visit, and not the engine's own reload of a dead
renderer.  When that address is the start page's @code{anansi:start}, the
address is a name for people and not a document, so the command loads the start
document from `start-page-url' and records the buffer as being on the start page
again.  The page marker is otherwise cleared before the navigation, because the
document the view is about to load is the ordinary page again, and the load state
becomes @code{started} as it does for every navigation.

A buffer that is not showing the crash page refuses by name: `reload' is the
command for a page that is there, and a restart that silently reloaded a healthy
page would hide which report the user was answering.  A window whose view is
gone also refuses rather than minting a view the crash check did not test, and
the buffer is returned as @code{open-url} and @code{reload} return theirs."
  (let* ((window (session-window session))
         (buffer (window-buffer window)))
    (unless buffer
      (refuse-command
       'restart
       (string-append "the command restart has nothing to restart: the focused "
                      "window is not showing a page")))
    (unless (eq? (buffer-page buffer) 'crash)
      (refuse-command
       'restart
       (string-append "the command restart has nothing to restart: the buffer ~s "
                      "has not crashed; reload (g) is for a page that is there")
       (buffer-id buffer)))
    (let ((url (buffer-url buffer)))
      (unless (and (string? url) (> (string-length url) 0))
        (refuse-command
         'restart
         "the command restart has nothing to restart: the buffer ~s has no address"
         (buffer-id buffer)))
      (unless (window-view window)
        (refuse-command
         'restart
         (string-append "the command restart has nothing to restart: the focused "
                        "window has no view")))
      (recover-buffer! session buffer))))

;; Load the page BUFFER was on before an internal document -- the crash page or
;; the error page -- was put in front of it.  The readable address is still the
;; place the person asked for; the start page is the one whose address is not a
;; document an engine can load, and its document is built again instead.  The
;; buffer's id, variables and visit cursor are not touched, because recovery is
;; the same visit and not a new one.  The internal document's URL is kept as the
;; buffer's retired page: a load or URL report from it after this navigation
;; belongs to a document nobody is seeing, and must not undo the recovery.
;;
;; The page marker and title are part of the retry's transaction.  Clearing them
;; before a navigation the host then refuses would leave the buffer claiming an
;; ordinary page while the crash page is still on screen and `restart' refuses to
;; run; the snapshot is restored on refusal, and panes the failed loop already
;; reached are navigated back to the internal document, best effort.  A failure
;; after the navigation succeeds (publishing the strip, say) is not undone: the
;; page is committed and the caller sees the transport failure.
(define (retry-internal-page! session buffer page page-url)
  (let ((previous-page (buffer-page buffer))
        (previous-page-url (buffer-page-url buffer))
        (previous-title (buffer-title buffer))
        (previous-retired (buffer-retired-page buffer))
        (previous-load-state (buffer-load-state buffer))
        (retired (buffer-page-url buffer)))
    (catch #t
           (lambda ()
             (if page
               (set-buffer-page! buffer page page-url)
               (set-buffer-page! buffer #f #f))
             (set-buffer-title! buffer #f)
             (navigate-buffer! session buffer page-url)
             (set-buffer-retired-page! buffer retired))
           (lambda (key . arguments)
             (set-buffer-page! buffer previous-page previous-page-url)
             (set-buffer-title! buffer previous-title)
             (set-buffer-retired-page! buffer previous-retired)
             (set-buffer-load-state! buffer previous-load-state)
             (when previous-page-url
               (for-each
                (lambda (view)
                  (catch #t
                         (lambda ()
                           (navigate-view! session buffer view previous-page-url))
                         (lambda ignored #f)))
                (views-showing session buffer)))
             (apply throw key arguments)))
    ;; The retry leaves the internal page; the tab's lifecycle follows the pages
    ;; its panes show.  The row's title fell back to the address and the load
    ;; state moved too, so the strip must redraw even though the URL did not
    ;; change.
    (refresh-buffer-tab-lifecycle! session buffer)
    (touch-buffer-tab! session buffer)
    buffer))

;; Load the page the crash page was covering.
(define (recover-buffer! session buffer)
  (let* ((url (buffer-url buffer))
         (start? (equal? url (start-page-address)))
         (page-url (if start? (session-start-page-url session) url)))
    (retry-internal-page! session buffer (and start? 'start) page-url)))

;; ====== Walking the visit tree (M1-08) ======

;; Navigate every pane of BUFFER to the visit NODE and make it the buffer's
;; cursor.  A cursor move is not a navigation: no node is appended, because the
;; visit is already in the tree -- that is what makes back and forward free of
;; new history.  The node's title, when it has one, is the page's; otherwise the
;; engine reports the real one.
(define (navigate-to-visit! session buffer node command)
  (let* ((url (history-node-url node))
         (start? (equal? url (start-page-address)))
         (page-url (if start? (session-start-page-url session) url))
         (previous-url (buffer-url buffer))
         (previous-title (buffer-title buffer))
         (previous-page (buffer-page buffer))
         (previous-page-url (buffer-page-url buffer))
         (previous-cursor (buffer-visit-cursor buffer)))
    (unless (and (string? url) (> (string-length url) 0))
      (refuse-command command
                      "the visit ~s has no URL to navigate to"
                      (history-node-id node)))
    (set-buffer-url! buffer url)
    (set-buffer-title! buffer (history-node-title node))
    ;; @code{anansi:start} is a name, not a document: walking back to the
    ;; start page loads its document and keeps the marker, or the engine is
    ;; handed an address it cannot resolve and the page the person sees is not
    ;; the visit the cursor names.
    (if start?
      (set-buffer-page! buffer 'start page-url)
      (set-buffer-page! buffer #f #f))
    (catch #t
           (lambda () (navigate-buffer! session buffer page-url))
           (lambda (key . arguments)
             (set-buffer-url! buffer previous-url)
             (set-buffer-title! buffer previous-title)
             (set-buffer-page! buffer previous-page previous-page-url)
             (set-buffer-visit-cursor! buffer previous-cursor)
             (apply throw key arguments)))
    (set-buffer-visit-cursor! buffer (history-node-id node))
    ;; Walking to an ordinary visit leaves a crash page behind.  The page marker
    ;; is the source of truth for the lifecycle, not the tab's previous state.
    (refresh-buffer-tab-lifecycle! session buffer)
    (touch-buffer-tab! session buffer)))

(define (back session)
  "Go back to the visit before the focused buffer's page.

This is the @code{back} command.  The browser's history is the session's visit
tree and a buffer's place in it is a cursor, so going back is a move to the
parent visit -- not the engine's own back list, which belongs to the engine
(the trees).  Every pane showing the buffer is navigated to the parent's URL
and the buffer's cursor moves with it; no visit is recorded, because the page was
already visited.

A buffer that has not navigated yet, a cursor at the root of its branch, and a
focused window with no view each refuse by name: there is nothing for the command
to go back to, and a silent no-op would leave the user unsure whether the key
arrived.  The buffer is returned, as `open-url' and `reload' return theirs."
  (let* ((window (session-window session))
         (buffer (window-buffer window)))
    (unless buffer
      (refuse-command
       'back
       (string-append "the command back has nothing to go back to: the focused "
                      "window is not showing a page")))
    (let ((cursor (buffer-visit-cursor buffer)))
      (unless cursor
        (refuse-command
         'back
         (string-append "the command back has nothing to go back to: the buffer "
                        "~s has not visited anything")
         (buffer-id buffer)))
      (let ((parent (history-parent (session-history session) cursor)))
        (unless parent
          (refuse-command
           'back
           (string-append "the command back has nothing to go back to: the buffer "
                          "~s is at the start of its history")
           (buffer-id buffer)))
        (unless (window-view window)
          (refuse-command
           'back
           (string-append "the command back has nothing to navigate: the focused "
                          "window has no view")))
        ;; A pane sharing its buffer with another forks before the walk: the
        ;; page the other panes keep is the one this buffer is leaving.
        (when (and (buffer-shared? session buffer)
                (not (equal? (buffer-url buffer) (history-node-url parent))))
          (set! buffer (fork-buffer-for-window! session window)))
        (navigate-to-visit! session buffer parent 'back)
        buffer))))

(define (forward session)
  "Go forward to the newest visit from the focused buffer's page.

This is the @code{forward} command, and it is the other half of `back'.  The
cursor moves to the newest child of the visit the buffer is on -- the last
navigation taken from that page -- because the tree keeps branches, not a second
linear stack, and the newest branch is the one the user made most recently.  Every
pane showing the buffer is navigated and no visit is recorded, exactly as `back'
does.

A buffer that has not navigated, a visit with no children, and a focused window
with no view refuse by name.  The buffer is returned."
  (let* ((window (session-window session))
         (buffer (window-buffer window)))
    (unless buffer
      (refuse-command
       'forward
       (string-append "the command forward has nothing to go forward to: the "
                      "focused window is not showing a page")))
    (let ((cursor (buffer-visit-cursor buffer)))
      (unless cursor
        (refuse-command
         'forward
         (string-append "the command forward has nothing to go forward to: the "
                        "buffer ~s has not visited anything")
         (buffer-id buffer)))
      (let ((child (history-newest-child (session-history session) cursor)))
        (unless child
          (refuse-command
           'forward
           (string-append "the command forward has nothing to go forward to: the "
                          "buffer ~s has no newer visit")
           (buffer-id buffer)))
        (unless (window-view window)
          (refuse-command
           'forward
           (string-append "the command forward has nothing to navigate: the "
                          "focused window has no view")))
        ;; As `back' does: a pane sharing its buffer forks before walking, so the
        ;; panes it leaves behind stay on the page they were showing.
        (when (and (buffer-shared? session buffer)
                (not (equal? (buffer-url buffer) (history-node-url child))))
          (set! buffer (fork-buffer-for-window! session window)))
        (navigate-to-visit! session buffer child 'forward)
        buffer))))

(define (visit-tree session)
  "Render the focused buffer's visit tree as chrome rows.

This is the @code{C-x h} command.  The rows are `history-chrome''s: the path back
to the root, then the branch point's subtree with the buffer's visit marked, one
visit per row and a title or URL per visit.  They are left in the session's echo
area and returned, so a caller can read what it rendered; the program prints and
clears the echo after the command, and the host's chrome tree that draws arbitrary
rows is the policy bundle's (M3-06).

A buffer that has not navigated has no visit to draw and refuses by name."
  (let* ((window (session-window session))
         (buffer (window-buffer window)))
    (unless buffer
      (refuse-command
       'visit-tree
       (string-append "the command visit-tree has nothing to draw: the focused "
                      "window is not showing a page")))
    (let ((cursor (buffer-visit-cursor buffer)))
      (unless cursor
        (refuse-command
         'visit-tree
         (string-append "the command visit-tree has nothing to draw: the buffer "
                        "~s has not visited anything")
         (buffer-id buffer)))
      (let ((rows (history-chrome (session-history session) cursor)))
        (%set-session-echo! session rows)
        rows))))

;; ====== Stopping a load (M1-04) ======

;; Remember that VIEW's current load is being stopped, or forget that it was.
(define (mark-view-stopping! session view)
  (unless (member view (%session-stopping session))
    (%set-session-stopping! session (cons view (%session-stopping session)))))

(define (clear-view-stopping! session view)
  ;; `delete', not `delq': the view handle arrives as a fresh JSON string on
  ;; every event, and two equal strings are not necessarily the same object.
  (%set-session-stopping! session (delete view (%session-stopping session))))

(define (note-view-load! session view state)
  "Record @var{view}'s load event and say whether it is a stop's own end.

The engine ends a cancelled load with `failed', which is also the word for a
page that could not be loaded.  A failed load the user stopped is not a failure
to explain -- the page on screen is still the page they were reading -- so the
caller must not show the error page for it.  The answer is @code{#t} for exactly
that event: it consumes the mark the `stop' command left.  Every other event
clears the mark, because it is about a load the user did not stop, and a later
genuine failure must still be reported."
  (let ((marked? (and (member view (%session-stopping session)) #t)))
    (clear-view-stopping! session view)
    (and marked? (equal? state "failed"))))

(define (stop session)
  "Stop the load in the focused window, if one is running.

This is the @code{stop} command.  It sends @code{view.command} @code{stop} for
every pane showing the buffer; the engine cancels the load it is already running
and ends it with a terminal @code{failed}, which is its word for a load that did
not finish.  That failure is the end of a request the user made, not a page
error: the core keeps what the engine painted, records that the load ended, and
does not show the error page.  The command sends no URL and keeps the buffer's
URL and title, and the browser's history remains the visit tree (M1-08), not the
engine's own back/forward list.

Stopping a view that is not loading is not an error -- there is simply nothing to
cancel -- but a window with no buffer or no view says so by name, because there is
no engine view to address the command to.  The buffer is returned, as
@code{open-url} and @code{reload} return theirs."
  (let* ((window (session-window session))
         (buffer (window-buffer window)))
    (unless buffer
      (refuse-command
       'stop
       (string-append "the command stop has nothing to stop: the focused "
                      "window is not showing a page")))
    (let ((view (window-view window)))
      (unless view
        (refuse-command
         'stop
         (string-append "the command stop has nothing to stop: the focused "
                        "window has no view")))
      (let ((views (views-showing session buffer)))
        ;; Mark before asking: the engine's `failed' event is the answer to the
        ;; stop, and it must find the mark already there.  A request that fails
        ;; leaves no mark behind, so a later real failure is not swallowed.
        (for-each (lambda (pane-view) (mark-view-stopping! session pane-view)) views)
        (catch #t
               (lambda ()
                 (for-each
                  (lambda (pane-view)
                    (ask session
                         %view-command
                         (list (cons "view" pane-view)
                               (cons "command" "stop")
                               (cons "arguments" '()))))
                  views))
               (lambda (key . arguments)
                 (for-each (lambda (pane-view) (clear-view-stopping! session pane-view))
                           views)
                 (apply throw key arguments))))
      buffer)))

;; ====== Zooming the page (M1-04) ======

;; The range a zoom factor may take: a quarter size through five times.  The
;; bounds are the core's policy -- an engine could accept any positive double --
;; and they are named here so the refusal and the documentation cannot disagree.
(define %zoom-min
  0.25)

(define %zoom-max
  5.0)

(define %zoom-variable
  'zoom)

(define (buffer-zoom buffer)
  "Return @var{buffer}'s zoom factor, as a positive real number.

The factor lives in the buffer's variables under @code{zoom}, because zoom is a
property of the page rather than of the pane: two windows showing one buffer show
it at the same size, and opening another URL in the same buffer keeps the
person's choice.  A buffer that has never been zoomed answers @code{1.0}."
  (let ((entry (assq %zoom-variable (buffer-variables buffer))))
    (if entry (cdr entry) 1.0)))

(define (apply-buffer-zoom! session buffer view)
  "Tell @var{view} the zoom @var{buffer} records, when it is not the default.

A view that was just created or navigated starts at the engine's own 100%, so a
buffer whose zoom is 1.5 must say so again; at 1.0 there is nothing to send, and
the command is skipped to keep the normal path free of a request that changes
nothing."
  (let ((factor (buffer-zoom buffer)))
    (unless (= factor 1.0)
      (ask session
           %view-command
           (list (cons "view" view)
                 (cons "command" "zoom")
                 (cons "arguments" (list (cons "factor" factor))))))
    (values)))

(define (set-buffer-zoom! buffer factor)
  "Set @var{buffer}'s zoom factor to @var{factor} and return @var{buffer}.

The whole variable list is replaced, as `set-buffer-variables!' requires: one
writer per state, and nothing has to know whether the old list was shared."
  (set-buffer-variables!
   buffer
   (cons (cons %zoom-variable factor)
         (filter (lambda (entry) (not (eq? (car entry) %zoom-variable)))
                 (buffer-variables buffer))))
  buffer)

;; The factor a command was given, as a number the engine can take.  A prompt
;; returns a string; a caller from Scheme or a test may hand over a number.  The
;; range is checked here rather than in the engine, because 25%-500% is this
;; browser's policy and an engine that accepted 10000% would be obeying a
;; request nobody meant.
(define (check-zoom-factor value)
  (let ((number (cond
                  [(number? value) value]
                  [(string? value) (string->number value)]
                  [else #f])))
    (unless (and number (real? number) (finite? number))
      (refuse-command 'zoom
                      "the command zoom needs a number for its factor, not ~s"
                      value))
    (let ((factor (exact->inexact number)))
      (unless (and (>= factor %zoom-min) (<= factor %zoom-max))
        (refuse-command 'zoom
                        "the command zoom takes a factor from ~a to ~a, not ~a"
                        %zoom-min
                        %zoom-max
                        factor))
      factor)))

(define (zoom session factor)
  "Zoom the focused window's buffer to @var{factor}, and return its buffer.

This is the @code{zoom} command.  @var{factor} is a positive number -- @code{1.0}
is the page's own size, @code{1.5} is 150%, @code{0.5} is half -- and the core
accepts 0.25 through 5.0.  A prompt answers with a string, so a numeric string is
accepted too; the command checks the range and refuses a factor outside it by
name rather than clamping a request nobody made.

The command sends @code{view.command} @code{zoom} with the factor as its
@code{factor} argument to every pane showing the buffer, then records the factor
in the buffer's variables; a split made later applies it to the new pane too.  It
does not touch the load state or the URL: zoom is how the page is drawn, not what
the page is.  A window with no page says so before it sends anything, and a view
the host has not created says so too, because there is no engine view to zoom."
  (let* ((window (session-window session))
         (buffer (window-buffer window)))
    (unless buffer
      (refuse-command
       'zoom
       (string-append "the command zoom has nothing to zoom: the focused window "
                      "is not showing a page")))
    (let ((view (window-view window)))
      (unless view
        (refuse-command
         'zoom
         (string-append "the command zoom has nothing to zoom: the focused window "
                        "has no view")))
      (let ((checked (check-zoom-factor factor))
            (views (views-showing session buffer)))
        ;; A buffer can be shown in more than one pane after a split.  Zoom is the
        ;; page's scale, so every pane showing it is told; otherwise the same
        ;; buffer would have two sizes depending on which pane the key was pressed.
        (for-each (lambda (pane-view)
                    (ask session
                         %view-command
                         (list (cons "view" pane-view)
                               (cons "command" "zoom")
                               (cons "arguments" (list (cons "factor" checked))))))
                  views)
        (set-buffer-zoom! buffer checked)
        buffer))))

;; ====== Scrolling the page ======

;; The window and view a scroll command acts on, refusing by name when the
;; focused window has no page or no view.  Both the eased page steps and the
;; jumps to the top or the end ask the same question, so they refuse in the same
;; sentence.
(define (scroll-target session procedure)
  (let ((window (session-window session)))
    (unless (window-buffer window)
      (refuse-command
       procedure
       (string-append "the command ~a has nothing to scroll: the focused window "
                      "is not showing a page")
       procedure))
    (let ((view (window-view window)))
      (unless view
        (refuse-command
         procedure
         (string-append "the command ~a has nothing to scroll: the focused window "
                        "has no view")
         procedure))
      (cons window view))))

;; Move the focused window's page by a whole number of logical points: positive
;; is down, negative is up.  The step is 90% of the pane's height from the
;; core's own layout, rounded to the nearest pixel, so a page key overlaps a
;; little with the page just read instead of hiding a line.  The host eases the
;; request over frames (`view.command` `scroll`): the core sends the destination
;; of this one move and never receives wheel ticks.
(define (scroll-page session procedure direction)
  (let* ((target (scroll-target session procedure))
         (window (car target))
         (view (cdr target))
         (height (list-ref (window-rect session window) 3))
         (step (max 1 (quotient (+ (* height 9) 5) 10)))
         (delta (if (eq? direction 'down) step (- step))))
    (ask session
         %view-command
         (list (cons "view" view)
               (cons "command" "scroll")
               (cons "arguments" (list (cons "deltaX" 0)
                                       (cons "deltaY" delta)))))
    window))

;; The script that moves the focused page to one of its ends.  The document's
;; own scrolling element decides the height, whichever element the page gives
;; it to; the horizontal scroll position is kept, because these commands are
;; the vertical moves the page keys are.  The script answers the string
;; `scrolled', which is what `session-evaluate!' expects an evaluate to carry.
(define (page-scroll-edge-script edge)
  (unless (memq edge '(top end))
    (refuse 'page-scroll-edge-script "a page edge is top or end, not ~s" edge))
  (string-append
   "(function(){"
   "const root=document.scrollingElement||document.documentElement;"
   (if (eq? edge 'top)
     "window.scrollTo(window.scrollX||0,0);"
     (string-append
      "const bottom=Math.max("
      "root?root.scrollHeight:0,"
      "document.documentElement?document.documentElement.scrollHeight:0,"
      "document.body?document.body.scrollHeight:0);"
      "window.scrollTo(window.scrollX||0,bottom);"))
   "return 'scrolled';})()"))

;; Evaluate one scroll-to-an-edge script in the focused page, returning the
;; focused window.  A host that cannot evaluate a script, or a page that does
;; not answer the string the script returns, is a command refusal by name.
(define (scroll-to-edge session procedure edge)
  (let* ((target (scroll-target session procedure))
         (window (car target))
         (view (cdr target)))
    (session-evaluate! session procedure view
                       (page-scroll-edge-script edge)
                       #:purpose (symbol->string procedure))
    window))

(define (scroll-page-down session)
  "Scroll the focused page down by most of one pane, and return its window.

This is the @code{scroll-page-down} command, what @code{C-v} and @code{PGDN}
run in every scheme.  It asks the host's @code{view.command} @code{scroll} to
move @code{deltaY} down by 90% of the focused pane's height, rounded to a whole
pixel, and the host eases that movement over frames.  The buffer's URL and load
state are untouched: a scroll is a reading position, not a navigation.  A window
with no page or with no view refuses by name before anything is sent."
  (scroll-page session 'scroll-page-down 'down))

(define (scroll-page-up session)
  "Scroll the focused page up by most of one pane, and return its window.

This is the @code{scroll-page-up} command, what @code{M-v} and @code{PGUP}
run in every scheme.  It is @code{scroll-page-down} with the sign reversed: the
same 90% of the focused pane's height, eased upward by the host.  A window with
no page or with no view refuses by name before anything is sent."
  (scroll-page session 'scroll-page-up 'up))

(define (scroll-to-top session)
  "Scroll the focused page to its top, and return its window.

This is the @code{scroll-to-top} command.  It is bound to @code{HOME} in all
three schemes, to @code{M-<} in the emacs scheme, to @code{C-HOME} in the cua
scheme and to @code{gg} in vi.  It evaluates one page script that calls
@code{window.scrollTo} on the document's scrolling element, so the page jumps
to its top whatever the engine or the document's height.  A window with no page
or with no view refuses by name before any script is evaluated, and a host that
cannot evaluate a script refuses with the page script's own sentence."
  (scroll-to-edge session 'scroll-to-top 'top))

(define (scroll-to-end session)
  "Scroll the focused page to its end, and return its window.

This is the @code{scroll-to-end} command, the downward twin of
@code{scroll-to-top}.  It is bound to @code{END} in all three schemes, to
@code{M->} in the emacs scheme, to @code{C-END} in the cua scheme and to
@code{G} in vi.  The page script reads the scrolling element's full height and
scrolls to it, leaving the horizontal position alone; a window with no page or
no view refuses by name before any script is evaluated."
  (scroll-to-edge session 'scroll-to-end 'end))

;; ====== Searching the page (M2-04) ======

;; The buffer-variable a buffer's find lives under, beside `zoom'.  It is a
;; variable and not a slot on the buffer record because a search is a property of
;; the page and its value belongs to `(anansi find)': the buffer carries it, as
;; it carries its zoom factor, and the module above decides what it means.
(define %find-variable
  'find)

(define (buffer-find-state buffer)
  "Return @var{buffer}'s page search, as a `(anansi find)' state.

The search lives in the buffer's variables under @code{find}, because it is a
property of the page and not of the pane: two windows showing one buffer show the
same matches, and a person who narrows the search in one pane narrows it in both.
A buffer nobody has searched answers a fresh state -- an empty query, no options
and no count -- so a caller never has to test for @code{#f} before asking a
question about the search."
  (let ((entry (assq %find-variable (buffer-variables buffer))))
    (if entry (cdr entry) (make-find-state))))

(define (set-buffer-find-state! buffer state)
  "Set @var{buffer}'s page search to @var{state} and return @var{buffer}.

The whole variable list is replaced, as `set-buffer-zoom!' does: one writer per
state, and nothing has to know whether the old list was shared.  This is the only
writer of a buffer's search, which is why `find-apply-report' can promise to be the
one procedure that writes a match count -- it answers the state, and this stores
it."
  (unless (find-state? state)
    (refuse-session 'set-buffer-find-state!
                    "a buffer's find state is what make-find-state answers, not ~s"
                    state))
  (set-buffer-variables!
   buffer
   (cons (cons %find-variable state)
         (filter (lambda (entry) (not (eq? (car entry) %find-variable)))
                 (buffer-variables buffer))))
  buffer)

;; The arguments of one `find', as the protocol spells them: the query the person
;; typed, the orientation, and the two options.  One place builds them, so the
;; search a command sends, the one a keystroke sends and the stop a cancel sends
;; cannot disagree about a field's name.
(define (find-arguments state forward)
  (list (cons "query" (find-query state))
        (cons "forward" forward)
        (cons "matchCase" (find-match-case? state))
        (cons "regex" (find-regex? state))))

;; Send one find to VIEW, in the buffer's own terms.
;;
;; A host that refuses the search is the one failure a find can meet: no engine's
;; native find takes a regular expression, so a host without a content script
;; answers `capability-missing', and a page that forbids injection may answer
;; anything.  That refusal is raised as the command's own `command-error' naming
;; the host's sentence, so the caller that ran the command can report it and keep
;; serving.  A *closed* socket is not a refusal, it is the host going away: that
;; one is re-raised, because a core that carried on would be pretending a host was
;; there.
(define (find-send! session procedure view state forward)
  (catch 'ipc-error
         (lambda ()
           (ask session
                %view-command
                (list (cons "view" view)
                      (cons "command" "find")
                      (cons "arguments" (find-arguments state forward)))))
         (lambda (key error)
           (if (eq? (ipc-error-kind error) 'closed)
             (throw key error)
             (refuse-command procedure
                             "the command find could not search the page: ~a"
                             (ipc-error-message error))))))

(define (find-search! session buffer forward)
  "Search @var{buffer}'s page for the query it stores, forward or backward.

Every view showing the buffer is told, because a buffer can be in two panes and the
engine keeps one match state per view: a search in one pane and not the other would
leave a match highlighted in a window whose count disagrees.

A buffer with no open search refuses by name: a next or previous with nothing to
move to is not a command that could do what its name says.  A host that refuses the
request is re-raised as a `command-error' naming the host's sentence, so a
capability the host does not have is a reported refusal rather than a dead core; a
closed socket is re-raised unchanged, because that ends the session as it always
does."
  (let ((state (buffer-find-state buffer)))
    (unless (find-open? state)
      (refuse-command
       'find-search!
       (string-append "there is no page search to move to in the buffer ~s: "
                      "search for text first")
       (buffer-id buffer)))
    (for-each (lambda (view) (find-send! session 'find-search! view state forward))
              (views-showing session buffer))
    buffer))

(define (find-cancel! session buffer)
  "Stop @var{buffer}'s page search in every view showing it, and return the buffer.

The stop is the protocol's empty query: the engine clears whatever it had selected
and reports zero matches, which is how a cancelled search is told apart from one
that found nothing.  The stored state is the buffer's query replaced by the empty
one, with the counts cleared, so a next or previous after a cancel refuses by name
instead of searching for text nobody is looking at.  The options are kept, so
searching again after a cancel searches the way the person last set it."
  (let ((stopped (find-with-query (buffer-find-state buffer) "")))
    (for-each (lambda (view) (find-send! session 'find-cancel! view stopped #t))
              (views-showing session buffer))
    (set-buffer-find-state! buffer stopped)))

(define (note-find-report! session view query matches active final?)
  "Record one `view.find-changed' report for the buffer @var{view} shows.

This is the whole of what an event does to a search.  The report names a view, and
the buffer for it is what a search belongs to (`session-buffer-for-view'); a report
for a view no window shows is ignored, because there is no buffer whose count it
could be.

Three things are ignored rather than raised, because a report is an event and an
event that arrives late or malformed is not a bug a person can act on: a report
whose query, counts or active ordinal are not of their kinds (a peer's mistake,
and nothing here writes a transcript to argue with); a report for a query the
buffer is not searching (`find-apply-report' answers @code{#f}, which is what the
echoed query is for); and a report that names a buffer no window shows.

What is *not* ignored is the count: it is stored, and when @var{final?} is true the
`find-summary' sentence goes into the session's echo, so the person reads the
engine's answer once instead of once per partial count.  The answer is the buffer
the report was applied to, or @code{#f} when it was ignored."
  (let ((buffer (session-buffer-for-view session view)))
    (and buffer
      (let ((reported (and (string? query)
                        (integer? matches)
                        (>= matches 0)
                        (integer? active)
                        (>= active 0)
                        (find-apply-report (buffer-find-state buffer)
                                           query
                                           matches
                                           active))))
        (and reported
          (set-buffer-find-state! buffer reported)
          (when final?
            (%set-session-echo!
             session
             (append (%session-echo session) (list (find-summary reported)))))
          buffer)))))

;; The buffer the find commands act on: the focused window's.  A find is a page
;; operation, so it needs a page; the refusal has the shape `zoom' uses, because
;; the two commands fail for the same reason and a person who ran either should
;; read the same kind of sentence.
(define (find-buffer session procedure)
  ;; A tab that was live when the session was written has no view in this
  ;; process yet; until it is activated it is unloaded, and the strip must say so
  ;; -- a row that claims a live engine surface nobody has is a lie a person
  ;; reads.  A crashed tab keeps its crash page and is not touched.
  (let* ((workspace (%session-workspace session))
         (active-id (tab-id (workspace-active-tab workspace))))
    (for-each
     (lambda (tab)
       (when (and (not (eqv? (tab-id tab) active-id))
               (eq? (tab-lifecycle tab) 'live))
         (workspace-set-lifecycle! workspace (tab-id tab) 'unloaded)))
     (workspace-tabs workspace)))
  (let* ((window (session-window session))
         (buffer (and window (window-buffer window))))
    (unless buffer
      (refuse-command
       procedure
       (string-append "the command ~a has nothing to search: the focused window "
                      "is not showing a page")
       procedure))
    buffer))

;; Open the find prompt for the focused buffer in the FORWARD direction.  A
;; stored query is sent first, the way a repeated incremental search key moves to
;; its next match, and the prompt opens with that query in it so the person can
;; narrow or extend it rather than retype it.  The direction is recorded after
;; showing the prompt, because showing it may close a previous find prompt and
;; reset that state.
(define (open-find-prompt session procedure forward)
  (let* ((buffer (find-buffer session procedure))
         (window (session-window session)))
    (unless (and window (window-view window))
      (refuse-command
       procedure
       (string-append "the command ~a has nothing to search: the "
                      "focused window has no view")
       procedure))
    (let ((state (buffer-find-state buffer)))
      ;; A second run of the command is "next", the way a repeated isearch key is:
      ;; the same query again moves the engine's match state instead of restarting
      ;; it.
      (unless (string-null? (find-query state))
        (find-search! session buffer forward))
      (let ((prompt (make-prompt
                     #:title (if forward
                               "Find in page"
                               "Find in page (reverse)"))))
        (prompt-set-input! prompt (find-query state))
        (session-show-prompt! session prompt)
        (%set-session-find-prompt! session prompt)
        (%set-session-find-forward! session forward)
        prompt))))

(define (find-in-page session)
  "Search the focused page forward for text, reading the query in a prompt.

This is the @code{find-in-page} command, what @code{C-s} runs in the emacs
scheme.  Running it again continues the search a buffer already has instead of
starting from the text: the stored query is sent forward first, the way an
incremental search moves to its next match, and the prompt then opens with that
query in it so the person can narrow or extend it rather than retype it.

The prompt is titled @code{Find in page} and is kept as the session's find prompt,
which is what makes `session-prompt-input!' search as the person types.  Accepting
it with @code{RET} keeps the search; @code{ESC} or @code{C-g} stops it.  A window
with no page says so before it sends anything, and so does a window with no view:
a search is addressed to an engine view, and there is nothing to search without
one."
  (open-find-prompt session 'find-in-page #t))

(define (find-in-page-backward session)
  "Search the focused page backward for text, reading the query in a prompt.

This is the @code{find-in-page-backward} command, what @code{C-r} runs in the
emacs scheme.  It sends the buffer's stored query (when there is one) with
@code{forward} false before opening the prompt, and typing in the prompt keeps
searching backward.  Inside the prompt @code{C-s} turns the same search forward
again while the prompt stays open, and @code{C-r} turns it backward.  A window
with no page or no view refuses by name before anything is sent."
  (open-find-prompt session 'find-in-page-backward #f))

(define (find-next session)
  "Move to the next match of the focused buffer's last search.

This is the @code{find-next} command.  It re-sends the query the buffer stored --
forward, with the buffer's own match options -- so the engine moves the match state
it keeps for the page rather than starting a new search.  A buffer with no open
search refuses by name, because next-of-nothing is not something a command could
do."
  (find-search! session (find-buffer session 'find-next) #t))

(define (find-previous session)
  "Move to the previous match of the focused buffer's last search.

This is the @code{find-previous} command.  It is `find-next' with the orientation
the other way round: the same query, the same options, and the engine walking its
match state backwards.  A buffer with no open search refuses by name, for the same
reason `find-next' does."
  (find-search! session (find-buffer session 'find-previous) #f))

;; Flip one option of the focused buffer's search, re-send the query when there is
;; one -- the old count described the old search -- and say what changed.
;; Both toggle commands share this body so that the two options cannot drift about
;; what flipping one means.
;;
;; What a toggle says out loud depends on what it can be sure of.  With a query,
;; the search is re-sent and the engine's report is the next thing the person
;; reads: its sentence carries the count *and* the options that counted it, so a
;; summary printed here would be a number nobody has sent -- "no match" for a page
;; nobody has counted.  With no query there is no report coming and no count to
;; state, so the echo names the options instead, and the next search uses them.
(define (toggle-find-option session procedure flip)
  (let* ((buffer (find-buffer session procedure))
         (state (flip (buffer-find-state buffer))))
    (set-buffer-find-state! buffer state)
    (if (find-open? state)
      (find-search! session buffer #t)
      (note-find-options! session state))
    buffer))

;; The sentence a toggle leaves in the echo area when no search is running: the two
;; options, in their fixed order, so a person can read what the next search will do
;; without a count to go with it.
(define (note-find-options! session state)
  (%set-session-echo!
   session
   (append (%session-echo session)
           (list (format #f "find: ~a, ~a"
                         (if (find-match-case? state)
                           "case-sensitive"
                           "case-insensitive")
                         (if (find-regex? state)
                           "regular expressions"
                           "literal text"))))))

(define (find-toggle-case session)
  "Make the page search distinguish upper and lower case, or fold case again.

This is the @code{find-toggle-case} command.  The option is the buffer's, so it
outlives the prompt: a person who searched case-sensitively and then opens the find
prompt again finds the same choice waiting.  Flipping it resets the count and
re-sends the stored query -- the old number described the old search -- and leaves
`find-summary' in the echo area, so the new option and the new state of the search
are both said out loud."
  (toggle-find-option session
                      'find-toggle-case
                      (lambda (state)
                        (find-with-match-case state (not (find-match-case? state))))))

(define (find-toggle-regex session)
  "Read the page search as a regular expression, or as literal text.

This is the @code{find-toggle-regex} command.  The same text read as an expression
matches different things than it does as literal text, so the count is reset and
the stored query is sent again with the flag, and `find-summary' is left in the
echo area as `find-toggle-case' does.  The core does not interpret the expression:
it is the host that searches with a content script when the flag is true, and a
host without one refuses by name rather than matching nothing."
  (toggle-find-option session
                      'find-toggle-regex
                      (lambda (state)
                        (find-with-regex state (not (find-regex? state))))))

;; ====== The find prompt's keystrokes (M2-04) ======

;; The find prompt is the session's own prompt, and its edits are the search.  It
;; has no rows, so there is nothing to filter and nothing to submit: a character is
;; the query, `BS' is the query one character shorter, `RET' keeps the search and
;; `ESC' stops it.  `session-prompt-input!' routes here by identity -- the prompt
;; this session recorded as its find prompt -- so no title is compared and a mode
;; that opened a prompt called "Find in page" is still a prompt with rows.

;; Replace the find prompt's query with QUERY and search for it.
;;
;; The prompt is updated and published first, so what the person sees is what the
;; search is about; then the buffer's state is replaced (counts cleared, because a
;; new query has no count yet) and the search is sent.  A host that refuses the
;; search leaves the prompt open and puts the sentence in the echo area, the way a
;; refused row is reported: the person can keep typing, and the core keeps serving.
;; An empty QUERY is the protocol's stop rather than a search for nothing, so it
;; goes through `find-cancel!' -- which is also what makes a `BS' back to nothing
;; clear the engine's highlights.
(define (find-prompt-query! session prompt query)
  (prompt-set-input! prompt query)
  (publish-prompt! session)
  (let ((buffer (session-buffer session)))
    (when buffer
      (set-buffer-find-state! buffer
                              (find-with-query (buffer-find-state buffer) query))
      (catch 'command-error
             (lambda ()
               (if (string-null? query)
                 (find-cancel! session buffer)
                 (find-search! session buffer (%session-find-forward session))))
             (lambda (key procedure message arguments data)
               (%set-session-echo!
                session
                (append (%session-echo session)
                        (list (apply format #f message arguments))))
               #f))))
  session)

;; Move to the next or previous match while the find prompt stays open, and
;; remember FORWARD for the characters typed next.  The query is not rewritten,
;; so the engine's count and active match stay what the search reported.
(define (find-prompt-move! session prompt forward)
  (%set-session-find-forward! session forward)
  (let ((buffer (session-buffer session)))
    (when (and buffer (not (string-null? (prompt-input prompt))))
      (catch 'command-error
             (lambda () (find-search! session buffer forward))
             (lambda (key procedure message arguments data)
               (%set-session-echo!
                session
                (append (%session-echo session)
                        (list (apply format #f message arguments))))
               #f))))
  session)

;; One keystroke in the find prompt.  The buffer the prompt searched is the
;; session's focused buffer: `find-in-page' opens the prompt for the page the
;; person is looking at, and opening another prompt -- `switch-buffer', `M-x' --
;; closes this one, so a find prompt is only ever open on the buffer it was made
;; for.
(define (find-prompt-input! session prompt kind value)
  ;; KIND and VALUE are the protocol's prompt edit, already checked by the caller.
  (cond
    [(equal? kind "text")
     (find-prompt-query! session prompt (string-append (prompt-input prompt) value))]
    [(and (equal? kind "key") (equal? value "BS"))
     (let ((input (prompt-input prompt)))
       (if (string-null? input)
         session
         (find-prompt-query! session prompt
                             (substring input 0 (- (string-length input) 1)))))]
    [(and (equal? kind "key") (equal? value "RET"))
     ;; Accepting is keeping: the count is the engine's and there is no row to run,
     ;; so closing the prompt is the whole of what Return means here.
     (session-close-prompt! session)]
    [(and (equal? kind "key") (member value '("ESC" "C-g")))
     ;; Cancelling is a command, not a close: the engine has to be told to stop and
     ;; the buffer has to forget the query, or a later next would search for text
     ;; the person just dismissed.  A refused stop is reported in the echo area and
     ;; the prompt closes anyway, because the person asked for it to go.
     (let ((buffer (session-buffer session)))
       (when buffer
         (catch 'command-error
                (lambda () (find-cancel! session buffer))
                (lambda (key procedure message arguments data)
                  (%set-session-echo!
                   session
                   (append (%session-echo session)
                           (list (apply format #f message arguments))))
                  #f))))
     (session-close-prompt! session)]
    [(and (equal? kind "key")
       (member value '("C-s" "DOWN" "C-n" "TAB" "M-n" "PGDN" "C-v")))
     (find-prompt-move! session prompt #t)]
    [(and (equal? kind "key")
       (member value '("C-r" "UP" "C-p" "S-TAB" "M-p" "PGUP" "M-v")))
     (find-prompt-move! session prompt #f)]
    [else #f]))

;; ====== Switching engines (M1-05) ======

;; Every window showing BUFFER, in frame order.  A window is the pane: it holds
;; the old view (which may be `#f' in a session a test built) and receives the new
;; one in the same place, and the old view is destroyed only after the replacement
;; has been shown.
(define (panes-showing session buffer)
  (filter (lambda (window) (eq? (window-buffer window) buffer))
          (frame-windows (session-frame session))))

;; Destroy the views a failed switch created.  Some may have been shown while the
;; switch was being prepared; the caller has already restored the old views, and
;; destroying these is what removes the new ones.  Each destroy is best-effort
;; because the failure being handled may be the host having gone away, and the
;; original failure is the one the caller must see.
(define (destroy-views-quietly! session views)
  (for-each (lambda (view)
              (catch #t
                     (lambda ()
                       (ask session %view-destroy (list (cons "view" view))))
                     (lambda ignored #f)))
            views)
  (values))

(define (switch-engine session engine)
  "Recreate the focused buffer's views on @var{engine}, and return its buffer.

This is the @code{switch-engine} command (M1-05).  The buffer is the same buffer
-- same id, URL, title, load state, page and variables -- and only two things
change: its engine slot, and the view handle in every pane that shows it.  Modes
and history are the two other things the milestone asks to keep; they live in the
buffer's variables and in its cursor into the visit tree, so this command writes
neither.

A view belongs to a pane, so every pane showing the buffer gets a new view from
the new engine.  The whole switch is prepared before it is committed: every new
view is created, placed, focused and navigated to `buffer-address' (with the
buffer's zoom, through `navigate-view!') while the panes still hold their old
views and the buffer still names the old engine.  Only after all of that has
succeeded do the pane handles and the buffer's engine change; then the old views
are destroyed.  A host that refuses any part of the preparation -- a
\"capability-missing\" answer, or a malformed handle -- leaves every pane showing
exactly the view it had, and the buffer still naming the engine it was using;
the new views are destroyed and the refusal is raised as a `command-error'
carrying the host's sentence and reason, because it is a refusal of *this
command* and not a dead host.  A transport failure that is not a refusal rolls
the same state back and propagates as the transport's `ipc-error', because a
host that stopped answering ends the session.

Switching to the engine the buffer already uses is a no-op and sends nothing:
recreating identical views would flicker the page to say nothing changed.

A core with no @code{#:send} refuses before it creates a view, because it could
not place or focus the new ones.  A failure after the commit -- destroying an
old view, say -- is not undone: the switch has happened, so it propagates as
the transport failure it is and ends the session."
  (unless (argument-value-valid? 'engine engine)
    (refuse-command
     'switch-engine
     "the command switch-engine needs one of the protocol's engine names, not ~s"
     engine))
  (require-send session 'command-error 'switch-engine %view-show)
  (let* ((window (session-window session))
         (buffer (window-buffer window)))
    (unless buffer
      (refuse-command
       'switch-engine
       (string-append "the command switch-engine has nothing to switch: the "
                      "focused window is not showing a buffer")))
    (if (equal? engine (buffer-engine buffer))
      buffer
      (let ((created '())
            (swapped '())
            (switched? #f))
        (catch #t
               (lambda ()
                 ;; Prepare every replacement first.  Nothing observable by the
                 ;; user has changed yet: the panes still hold the old views and
                 ;; the buffer still names the old engine.
                 (for-each
                  (lambda (pane)
                    (let ((view (create-view! session 'switch-engine buffer engine)))
                      (set! created (cons (cons pane view) created))))
                  (panes-showing session buffer))
                 (set! swapped
                       (map (lambda (pair)
                              (list (car pair)
                                    (cdr pair)
                                    (window-view (car pair))))
                            (reverse created)))
                 ;; The new handles go into the panes only so the show and focus
                 ;; messages name them; the buffer's engine is still the old one,
                 ;; so a failure here can be undone completely.
                 (for-each (lambda (entry)
                             (set-window-view! (car entry) (cadr entry)))
                           swapped)
                 (for-each
                  (lambda (entry)
                    (let* ((pane (car entry))
                           (view (cadr entry)))
                      (show-window! session 'command-error 'switch-engine pane)
                      (focus-window! session
                                     'command-error
                                     'switch-engine
                                     pane
                                     (window-focus? pane))
                      ;; The new engine must take the buffer's route before the
                      ;; page is navigated, or the first load would go out on the
                      ;; route the person did not choose.  A refusal is part of the
                      ;; preparation and rolls the whole switch back.
                      (apply-buffer-proxy! session 'switch-engine buffer view)
                      (when (buffer-address buffer)
                        (navigate-view! session buffer view (buffer-address buffer)))))
                  swapped)
                 ;; Every new view is ready; now the switch is committed.
                 (set-buffer-engine! buffer engine)
                 (set! switched? #t)
                 ;; The old views go only after every replacement has been shown
                 ;; and navigated, so no pane ever has a moment with no page.
                 (for-each
                  (lambda (entry)
                    (let ((old (caddr entry)))
                      (when old
                        (ask session %view-destroy (list (cons "view" old))))))
                  swapped))
               (lambda (key . arguments)
                 (let ((failure (and (eq? key 'ipc-error) (car arguments))))
                   (unless switched?
                     ;; Put every pane and the host back on the old views, then
                     ;; destroy the new ones.  Each restore is best-effort so the
                     ;; original failure is the one the caller sees.
                     (for-each
                      (lambda (entry)
                        (let ((pane (car entry))
                              (old (caddr entry)))
                          (set-window-view! pane old)
                          (when old
                            (catch #t
                                   (lambda ()
                                     (show-window! session 'command-error 'switch-engine pane)
                                     (focus-window! session
                                                    'command-error
                                                    'switch-engine
                                                    pane
                                                    (window-focus? pane)))
                                   (lambda ignored #f)))))
                      swapped)
                     (destroy-views-quietly! session (map cdr created)))
                   (if (and (not switched?)
                         failure
                         (eq? (ipc-error-kind failure) 'capability-missing))
                     (let ((reason (ipc-error-reason failure)))
                       (refuse-command
                        'switch-engine
                        "the host refused the switch: ~a~a"
                        (ipc-error-message failure)
                        (if reason (format #f " (~a)" reason) "")))
                     (apply throw key arguments)))))
        ;; An internal page is not a load the user asked for again: the error
        ;; page stays failed and the start page stays settled.  An ordinary URL
        ;; is loading in the new engine, which is exactly what `open-url'
        ;; records.
        (when (and (buffer-address buffer) (not (buffer-page buffer)))
          (set-buffer-load-state! buffer 'started))
        buffer))))

;; ====== Tabs (M1-09) ======

;; One strip row as the host's event carries it: the same fields `strip-row' has,
;; with strings as keys, because the wire is JSON.
;;
;; A row outside a group has no group id, and that absence is the symbol `null'
;; and not `#f': the IPC encoder writes JSON `null' for that symbol (the IPC),
;; while `#f' is the JSON boolean `false', and the schema's `group-id' is an
;; integer or null.  A row whose `group-id' went out as `false' was a message the
;; host refused, and it disconnected the core on the first strip that carried a
;; tab outside a group.
(define (strip-row-message row)
  (list (cons "id" (strip-row-tab-id row))
        (cons "title" (strip-row-title row))
        (cons "active" (strip-row-active? row))
        (cons "pinned" (strip-row-pinned? row))
        (cons "depth" (strip-row-depth row))
        (cons "lifecycle" (symbol->string (strip-row-lifecycle row)))
        (cons "kind" (symbol->string (strip-row-kind row)))
        (cons "collapsed" (strip-row-collapsed? row))
        (cons "has-children" (strip-row-has-children? row))
        (cons "color" (strip-row-color row))
        (cons "group-id" (or (strip-row-group-id row) 'null))
        (cons "group-name" (strip-row-group-name row))
        (cons "group-color" (strip-row-group-color row))))

;; Send the strip when a row differs from the last snapshot sent, and answer the
;; session.  This is what makes "the strip redraws only on a state change" true
;; on the wire and not only in the workspace: a read of `workspace-strip' never
;; reaches the host, re-activating the active tab changes no revision, and a
;; title or URL report that leaves the rendered rows alone sends nothing.  A core
;; without `#:send` keeps the value for its own tests and sends nothing.
(define (publish-strip! session)
  (let* ((workspace (%session-workspace session))
         (revision (workspace-strip-revision workspace))
         ;; A vector is a JSON array to `(json)'; a list of alists would be
         ;; read as one object.
         (rows (list->vector
                (map strip-row-message (workspace-strip workspace)))))
    ;; The comparison is on what the strip draws, not on the revision alone.  A
    ;; page may report the title it already had, or a URL under a title that is
    ;; still the row's text, and those move the revision without changing a row.
    ;; Sending them would redraw the strip for a report nobody can see; the newer
    ;; revision travels with the next row that does change.
    (when (and (%session-send session)
            (not (equal? rows (%session-strip-sent session))))
      (send-event! session 'command-error 'publish-strip %tab-strip
                   (list (cons "event" %tab-strip)
                         (cons "revision" revision)
                         (cons "tabs" rows)))
      (%set-session-strip-sent! session rows)))
  session)

;; Record that BUFFER's tab row may look different: its title, its address or its
;; load state is what the strip draws, and those live on the buffer.  A buffer no
;; tab shows has no row to redraw and changes nothing.
(define (touch-buffer-tab! session buffer)
  (let ((tab (workspace-tab-of-buffer (%session-workspace session) buffer)))
    (when tab
      (workspace-touch! (%session-workspace session))
      (publish-strip! session))))

;; Record the URL the engine committed for BUFFER.  This is the same write the
;; core applied before tabs, plus the strip touch: a row's fallback title is the
;; address, so a URL change is a row change even before the title arrives.
(define (note-url! session buffer url)
  "Record the URL the engine committed for @var{buffer} and touch its tab row."
  (set-buffer-url! buffer url)
  (touch-buffer-tab! session buffer)
  buffer)

;; Run a tab mutation as a command.  The tab module refuses a close, a move or a
;; pin with `tab-error', because it has no opinion about who is asking; a command
;; reports the same sentence as `command-error', which is the key `M-x' and the
;; keymap know how to show.  The arguments are passed through untouched, so the
;; message still names the values the tab module refused.
(define (tab-command thunk)
  (catch 'tab-error
         thunk
         (lambda (key procedure message arguments data)
           (apply refuse-command procedure message arguments))))

;; The tab whose frame holds WINDOW, or #f when the window belongs to no tab.
(define (tab-for-window session window)
  (find (lambda (tab) (memq window (frame-windows (tab-frame tab))))
        (workspace-tabs (%session-workspace session))))

;; The tab that owns VIEW, found through the window the view is drawn in.  An
;; engine's new-tab request names a view, and the tab it came from is the parent
;; the `child' policy means.
(define (tab-for-view session view)
  (let ((window (window-for-view session view)))
    (and window (tab-for-window session window))))

;; Set TAB's lifecycle without publishing.  The caller either touches the buffer
;; row or publishes once after its own mutation, so a crash that also changes the
;; title sends one strip snapshot rather than two.
(define (set-tab-lifecycle! session tab lifecycle)
  (workspace-set-lifecycle! (%session-workspace session)
                            (tab-id tab)
                            lifecycle)
  tab)

;; The lifecycle a tab's pages imply, without considering unload: a tab with a
;; crash page in any pane is crashed, and every other tab with views is live.
;; Unloading is a separate transition because its views are gone on purpose and
;; no buffer page can say so.
(define (tab-page-lifecycle tab)
  (if (find (lambda (window)
              (let ((buffer (window-buffer window)))
                (and buffer (eq? (buffer-page buffer) 'crash))))
            (frame-windows (tab-frame tab)))
    'crashed
    'live))

;; Bring a tab's lifecycle back in line with the pages it shows.  Navigation can
;; leave a crash page (back, forward, an ordinary URL) or arrive at one, so the
;; state is derived after the navigation rather than assumed by each caller.
(define (refresh-tab-lifecycle! session tab)
  (set-tab-lifecycle! session tab (tab-page-lifecycle tab))
  tab)

;; The same refresh for the tab showing BUFFER, or #f when no tab shows it.
(define (refresh-buffer-tab-lifecycle! session buffer)
  (let ((tab (workspace-tab-of-buffer (%session-workspace session) buffer)))
    (when tab (refresh-tab-lifecycle! session tab))
    tab))

;; Every view of TAB, including panes that have not been given one yet (skipped).
(define (views-of-tab tab)
  (filter-map window-view (frame-windows (tab-frame tab))))

;; Remember that TAB was used.  The session deliberately reads no clock outside
;; the event loop, so this records the id and the next tick dates it: a tab
;; activated and left between two ticks is still stamped at the tick that sees it,
;; not at the stale clock the switch happened beside.  Before the first tick there
;; is no stamp; the first tick establishes the baseline for every tab, which is
;; what keeps a session from unloading every background tab at startup.
(define (note-tab-used! session tab)
  (let ((id (tab-id tab)))
    (%set-session-recent-uses!
     session
     (cons id (delv id (%session-recent-uses session)))))
  tab)

;; Drop a closed tab's idle stamp.  The workspace owns the tab forest and this
;; record owns the clock, so the close path is where the two meet: without this,
;; every tab ever closed would leave a pair that the idle tick keeps scanning.
(define (forget-tab-idle! session tab)
  (let ((id (tab-id tab)))
    (%set-session-idle-stamps!
     session
     (filter (lambda (stamp) (not (eqv? (car stamp) id)))
             (%session-idle-stamps session)))
    (%set-session-recent-uses! session (delv id (%session-recent-uses session))))
  tab)

;; Send EVENT for each VIEW, continuing after a refusal so one broken handle
;; cannot leave the rest of a split live.  The first failure is returned as a
;; `(key . arguments)' pair for the caller to re-raise once it has finished, which
;; is the same post-commit cleanup rule `release-views-after-commit!' follows.
(define (notify-views! session procedure event views)
  (let ((failure #f))
    (for-each
     (lambda (view)
       (catch #t
              (lambda ()
                (send-event! session 'command-error procedure event
                             (list (cons "event" event)
                                   (cons "view" view))))
              (lambda (key . arguments)
                (unless failure
                  (set! failure (cons key arguments))))))
     views)
    failure))

;; Release every VIEW's engine surface after an unload has committed, then
;; publish the strip.  The handles stay in the panes: the core's frame and buffers
;; still name them, and the host rebuilds them under the same ids on resume.  A
;; suspend refusal is not rolled back -- the unload already happened -- and the
;; remaining views are still released before the first failure is re-raised.
(define (suspend-views-after-commit! session views)
  (let ((failure (notify-views! session 'tab-unload %view-suspend views)))
    (catch #t
           (lambda () (publish-strip! session))
           (lambda (key . arguments)
             (unless failure
               (set! failure (cons key arguments)))))
    (when failure
      (apply throw (car failure) (cdr failure)))
    (values)))

;; Rebuild one suspended VIEW under the handle it already has.  A resume is an
;; event because it changes the host's surface and has no answer; the navigation
;; that puts the page back is the separate `view.command' the caller sends once
;; every pane is resumed.
(define (resume-view! session view)
  (send-event! session 'command-error 'tab-switch %view-resume
               (list (cons "event" %view-resume)
                     (cons "view" view))))

;; The automatic unload policy (M1-10).  NOW is milliseconds from a non-decreasing
;; clock; the caller supplies it, so the policy cannot read a clock of its own and
;; a test can decide every moment.  A non-decreasing clock is the contract, not a
;; promise about the operating system's wall clock, and the event loop is the one
;; place that asks the operating system.  The first tick
;; records NOW for every tab and unloads nothing.  Later ticks suspend the views of
;; every live, unpinned, non-active tab whose last use is at least IDLE-SECONDS
;; old.  A crashed tab is left alone: its crash page is a state the user can
;; recover from, and unloading it would trade that state for a bare strip row.
;;
;; All eligible tabs are unloaded in one tick and the strip is published once, so
;; the policy is one redraw no matter how many tabs crossed the threshold together.
;; A host refusal is reported after every tab was attempted and the strip was
;; published; the session's own state has already committed, as it has for a manual
;; unload.  The answer is the tabs this tick unloaded, in strip order.
(define (session-idle-tick! session now)
  "Apply @var{session}'s idle unload policy at @var{now} and return the unloaded tabs.

@var{now} is milliseconds from any non-decreasing origin.  The first tick is a
baseline and unloads nothing.  A tab is eligible when it is not active, not
pinned, live, still has views, and has not been used for
@code{(session-idle-seconds session)} seconds.  The active tab is stamped as used
on every tick, and a tab left since the previous tick is stamped then, so a page
read for an hour before a switch still gets a full interval after it.  A disabled
policy answers @code{'()} and reads nothing."
  (unless (and (integer? now) (>= now 0))
    (refuse-session 'session-idle-tick!
                    "the idle clock is a whole number of milliseconds, not ~s"
                    now))
  (let ((idle-seconds (%session-idle-seconds session)))
    (if idle-seconds
      (let ((previous (%session-clock session)))
        (%set-session-clock! session now)
        (if previous
          (let* ((workspace (%session-workspace session))
                 (active (workspace-active-tab workspace))
                 (stamps (%session-idle-stamps session))
                 (threshold (* 1000 idle-seconds))
                 ;; A tab with no stamp is one this session started tracking late;
                 ;; start its clock now rather than treating a missing stamp as
                 ;; infinite idleness.
                 (missing (filter (lambda (tab)
                                    (not (assoc-ref stamps (tab-id tab))))
                                  (workspace-tabs workspace))))
            (when (pair? missing)
              (set! stamps
                    (append (map (lambda (tab) (cons (tab-id tab) now)) missing)
                            stamps))
              (%set-session-idle-stamps! session stamps))
            ;; The active tab is in use for the whole interval it stays active,
            ;; and every tab a command touched since the previous tick was used
            ;; then.  Both are dated NOW here, the one place the clock is read.
            (let ((active-id (tab-id active)))
              (for-each
               (lambda (id)
                 (when (workspace-tab workspace id)
                   (set! stamps
                         (cons (cons id now)
                               (filter (lambda (stamp)
                                         (not (eqv? (car stamp) id)))
                                       stamps)))))
               (cons active-id (%session-recent-uses session)))
              (%set-session-recent-uses! session '())
              (%set-session-idle-stamps! session stamps))
            (let ((eligible
                   (filter
                    (lambda (tab)
                      (and (not (eqv? (tab-id tab) (tab-id active)))
                        (not (tab-pinned? tab))
                        (eq? (tab-lifecycle tab) 'live)
                        (pair? (views-of-tab tab))
                        (let ((stamp (assoc-ref stamps (tab-id tab))))
                          (and stamp (>= (- now stamp) threshold)))))
                    (workspace-tabs workspace))))
              (when (pair? eligible)
                (let ((views (append-map views-of-tab eligible)))
                  (for-each (lambda (tab)
                              (set-tab-lifecycle! session tab 'unloaded))
                            eligible)
                  (let ((failure (notify-views! session 'tab-unload
                                                %view-suspend views)))
                    (catch #t
                           (lambda () (publish-strip! session))
                           (lambda (key . arguments)
                             (unless failure
                               (set! failure (cons key arguments)))))
                    (when failure
                      (apply throw (car failure) (cdr failure))))))
              eligible))
          (begin
            (%set-session-idle-stamps!
             session
             (map (lambda (tab) (cons (tab-id tab) now))
                  (workspace-tabs (%session-workspace session))))
            (%set-session-recent-uses! session '())
            '())))
      '())))

;; Tell the host that every view of TAB is no longer in the window.  The views
;; and their engines stay alive; a later `view.show' brings them back.
(define (hide-tab! session tab)
  (for-each (lambda (view)
              (send-event! session 'command-error 'tab-switch %view-hide
                           (list (cons "event" %view-hide)
                                 (cons "view" view))))
            (views-of-tab tab)))

;; Tell the host where every pane of TAB sits and who has the keyboard in it.
;; The tab must be the active one by the time this runs: `window-rect' reads the
;; layout of `session-frame', which is the active tab's frame.
(define (show-tab! session tab)
  (let ((windows (frame-windows (tab-frame tab))))
    (for-each (lambda (window)
                (when (window-view window)
                  (show-window! session 'command-error 'tab-switch window)))
              windows)
    (for-each (lambda (window)
                (when (window-view window)
                  (focus-window! session
                                 'command-error
                                 'tab-switch
                                 window
                                 (window-focus? window))))
              windows))
  tab)

;; Rebuild every view of an unloaded TAB and put its page back in the host.
;;
;; The tab keeps its frame, split tree, windows, buffers, URLs, visits and
;; variables while it is unloaded; its view handles stay too, because `tab-unload`
;; suspends the surface rather than forgetting the id.  This is the other half:
;; `view.resume` for each pane, a show and a focus for each, and a navigation back
;; to the document the buffer was on -- the page's data URL for an internal page,
;; its readable URL otherwise.  The buffer's title is deliberately kept until the
;; engine reports one, because activation is the same visit and not a new one.
;;
;; A pane with no handle -- a session restored from an older shape, or one whose
;; failed resume left a pane empty -- mints a fresh view, and only those fresh
;; views are destroyed if the resume fails.  The handles already resumed are
;; suspended again in the failure handler: they are the tab's own handles, and a
;; later activation resumes them idempotently.  The buffer load and retired state are
;; saved once per buffer and restored on any failure before the lifecycle commits,
;; so a failed activation cannot leave a tab that is still unloaded claiming a load
;; it no longer runs.  The caller's rollback then puts the old tab back on screen.
(define (resume-tab! session tab)
  "Rebuild @var{tab}'s views, place them, navigate their buffers and set its state."
  (let ((created '())
        (saved-buffers '())
        (committed? #f))
    (catch #t
           (lambda ()
             ;; A split can show the same buffer twice, but its load and retired
             ;; page are one state; save it once before any pane navigates.
             (for-each
              (lambda (window)
                (let ((buffer (window-buffer window)))
                  (when (and buffer
                          (not (memq buffer (map car saved-buffers))))
                    (set! saved-buffers
                          (cons (list buffer
                                      (buffer-retired-page buffer)
                                      (buffer-load-state buffer))
                                saved-buffers)))))
              (frame-windows (tab-frame tab)))
             ;; Resume in frame order, so a transcript reads in pane order.  A
             ;; pane with a handle resumes it; a pane without one asks the host for
             ;; a new view, which is the only case a handle is minted.
             (for-each
              (lambda (window)
                (let ((buffer (window-buffer window)))
                  (when buffer
                    (if (window-view window)
                      (let ((view (window-view window)))
                        (resume-view! session view)
                        ;; The resume rebuilt the surface; the buffer's route is
                        ;; given again before the navigation below, so a Tor tab
                        ;; does not come back on the engine's direct route.
                        (apply-buffer-proxy! session 'tab-switch buffer view))
                      (let ((view (create-view-with-proxy! session 'tab-switch buffer)))
                        (set-window-view! window view)
                        (set! created (cons view created)))))))
              (frame-windows (tab-frame tab)))
             (for-each
              (lambda (window)
                (let* ((view (window-view window))
                       (buffer (window-buffer window))
                       (address (and buffer (buffer-address buffer))))
                  (when buffer
                    (show-window! session 'command-error 'tab-switch window)
                    (focus-window! session 'command-error 'tab-switch window
                                   (window-focus? window))
                    (when address
                      (set-buffer-retired-page! buffer #f)
                      (navigate-view! session buffer view address)
                      (if (memq (buffer-page buffer) '(error crash))
                        (set-buffer-load-state! buffer 'failed)
                        (set-buffer-load-state! buffer 'started))))))
              (frame-windows (tab-frame tab)))
             ;; The restored buffers may still be on a crash page; a resumed
             ;; unloaded tab is not live just because its views exist again.
             (refresh-tab-lifecycle! session tab)
             (set! committed? #t))
           (lambda (key . arguments)
             (unless committed?
               ;; Only the views this call minted are this call's to destroy.  The
               ;; tab's own handles were not replaced, and destroying them would
               ;; turn a failed resume into a lost tab.
               (destroy-views-quietly! session created)
               ;; The handles that were resumed before the refusal are still
               ;; suspended views' handles: release their surfaces again, or a
               ;; failed activation would leave an unloaded tab holding every
               ;; engine it had.  Suspending one that never got resumed is the
               ;; host's no-op, so the whole set is safe to name.
               (notify-views!
                session 'tab-switch %view-suspend
                (append-map
                 (lambda (window)
                   (let ((view (window-view window)))
                     (if (and view (not (memq view created)))
                       (list view)
                       '())))
                 (frame-windows (tab-frame tab))))
               ;; Navigation writes the buffer's load state and retired page as
               ;; it goes.  A failure on a later pane must not leave a tab that
               ;; is still unloaded claiming a load it no longer runs.
               (for-each (lambda (entry)
                           (set-buffer-retired-page! (car entry) (cadr entry))
                           (set-buffer-load-state! (car entry) (caddr entry)))
                         saved-buffers))
             (apply throw key arguments)))
    tab))

;; Make TAB the active tab and tell the host, or answer it unchanged when it is
;; already active.  A switch destroys nothing: the tab being left keeps its
;; frame, panes, views, buffers and scroll anchors, and the host is told to hide
;; its views and to show the new tab's.  The new tab's frame takes the size the
;; frame just left had, so a window resized while this tab was hidden does not
;; show stale rectangles.  An unloaded tab is resumed before it is shown: its
;; stored page comes back on new views, which is what makes `tab-unload' a memory
;; policy rather than a close.
(define* (activate-tab! session tab #:key (command 'tab-switch) (publish? #t)
                         (reveal? #t))
  (let* ((workspace (%session-workspace session))
         (old (workspace-active-tab workspace)))
    ;; Choosing the already-active tab is normally a no-op, but when it is hidden
    ;; under a collapsed group or parent a switch still reveals its ancestors.
    (when (and reveal? (eqv? (tab-id old) (tab-id tab)))
      (let ((before (workspace-strip-revision workspace)))
        (workspace-reveal! workspace (tab-id tab))
        (when (and publish? (> (workspace-strip-revision workspace) before))
          (publish-strip! session))))
    (unless (eqv? (tab-id old) (tab-id tab))
      (require-send session 'command-error command %view-hide)
      ;; Commit the state, then tell the host.  A host that refuses a show can be
      ;; rolled back to the tab that was active and visible; the other order --
      ;; hide the old tab, then commit -- would leave a refused switch with the
      ;; old tab still active but nothing painted, which is the one state worse
      ;; than a failed command.
      (let ((size (frame-size (tab-frame old))))
        (set-frame-size! (tab-frame tab) (car size) (cdr size)))
      ;; A tab hidden under a collapsed group or parent is revealed before it
      ;; becomes active, so every switch puts the chosen row back in the strip.
      (when reveal? (workspace-reveal! workspace (tab-id tab)))
      (workspace-activate! workspace (tab-id tab))
      ;; Leaving a tab is a use of it: otherwise a page read for an hour before
      ;; a switch would carry its last activation stamp and be evicted on the
      ;; first tick after the user looked away.
      (note-tab-used! session old)
      (note-tab-used! session tab)
      (catch #t
             (lambda ()
               (hide-tab! session old)
               (when (window-view (frame-focus (tab-frame old)))
                 (focus-window! session 'command-error command
                                (frame-focus (tab-frame old)) #f))
               (if (eq? (tab-lifecycle tab) 'unloaded)
                 (resume-tab! session tab)
                 (show-tab! session tab))
               ;; Publication belongs inside the rollback: a host that takes the
               ;; switch but refuses the strip must not leave the old page
               ;; hidden.  With `publish? #f` the caller publishes once its own
               ;; mutation is done (open-new-tab! and tab-close do).
               (when publish? (publish-strip! session)))
             (lambda (key . arguments)
               ;; Best effort: put the tab that was showing back on screen.  If
               ;; the host refuses this too it has stopped speaking, and the
               ;; original refusal is the one the caller has to see.
               (catch #t
                      (lambda ()
                        (hide-tab! session tab)
                        (workspace-activate! workspace (tab-id old))
                        (show-tab! session old))
                      (lambda (ignored . ignored-arguments) #f))
               (apply throw key arguments))))
    tab))

;; Where the policy puts a tab opened FROM.  `window' is a policy the docs
;; describe and v0 cannot honour -- the session has one window and a second one
;; is not a tab -- so it refuses by name instead of pretending a tab is a window.
(define (tab-parent-for-policy session from policy command)
  (let ((workspace (%session-workspace session)))
    (case policy
      [(child) from]
      [(sibling) (and from
                   (let ((parent-id (tab-parent from)))
                     (and parent-id (workspace-node workspace parent-id))))]
      [(window) (refuse-command
                 command
                 (string-append "open-new-tab-policy is window, and this core has "
                                "one window: a second window is not a tab"))]
      [else (refuse-command command
                            "~s is not a value of open-new-tab-policy"
                            policy)])))

;; Open URL in a new tab whose parent is chosen by the session's policy, and
;; return the tab.  FROM is the tab the request came from (the active tab for
;; the command, the tab owning the view for an engine request), or #f when there
;; is no parent.  FOREGROUND? decides whether the new tab becomes active; a
;; background tab still gets its view and its navigation, so it loads while the
;; person keeps reading.
;;
;; The view is created before the tab is added, and the tab is added before the
;; navigation is sent: a host that refuses `view.create` leaves the workspace
;; with no new tab, and a navigation that is refused removes the tab and destroys
;; its view rather than leaving an empty slot nobody asked for.
(define* (open-new-tab! session from url #:key (foreground? #t) (command 'tab-new)
                        (parent 'policy) (publish? #t))
  (unless (and (string? url) (> (string-length url) 0))
    (refuse-command command "~a needs a URL to open, not ~s" command url))
  ;; Resolve the policy before the capability and before minting anything: a
  ;; refused `window' (or an unknown policy) is the command's own rule and must
  ;; win over "this core cannot talk to the host", and it must not consume a
  ;; buffer id (or a frame).  A caller that names the parent itself -- the reopen
  ;; stack does, because a reopened tab hangs from the tab it hung from -- skips
  ;; the policy: the policy answers where a *new* tab goes, and this one already
  ;; has a place it came from.  `#f` is a parent nobody named: a root tab, which
  ;; is what a reopened root and a reopened orphan are.
  (let ((chosen (if (eq? parent 'policy)
                  (tab-parent-for-policy session from
                                         (%session-open-new-tab-policy session)
                                         command)
                  parent)))
    (require-send session 'command-error command %view-show)
    (let* ((workspace (%session-workspace session))
           (start? (equal? url (start-page-address)))
           (page-url (if start? (session-start-page-url session) url))
           (buffer (new-buffer! session))
           (frame (make-frame #:window (make-window #:buffer buffer)))
           (window (frame-focus frame))
           (size (frame-size (session-frame session)))
           (view (create-view! session command buffer (buffer-engine buffer))))
      (set-frame-size! frame (car size) (cdr size))
      (set-window-view! window view)
      (let ((tab (workspace-add! workspace
                                 (and chosen
                                      (if (tab? chosen)
                                        (tab-id chosen)
                                        (tab-group-id chosen)))
                                 frame)))
        (catch #t
               (lambda ()
                 ;; The host attaches a new view hidden (M1-09): a tab that is not
                 ;; active yet, or will stay in the background, must not paint over
                 ;; the page the person is reading.  The switch below is what shows
                 ;; it, and a background tab is shown only when it is activated.
                 (set-buffer-page! buffer (and start? 'start) (and start? page-url))
                 (set-buffer-url! buffer url)
                 (set-buffer-title! buffer #f)
                 (navigate-buffer! session buffer page-url)
                 (note-visit! session buffer url)
                 (workspace-touch! workspace)
                 ;; A background tab has not been activated, but it is new and
                 ;; the user asked for it; its idle clock starts now either way.
                 (note-tab-used! session tab)
                 (if foreground?
                   (activate-tab! session tab #:command command)
                   (when publish? (publish-strip! session)))
                 tab)
               (lambda (key . arguments)
                 ;; The tab is not on screen and has no page: activation rolled
                 ;; itself back (including a refused strip), so the old tab is
                 ;; visible again.  Take the new tab out, let the host forget its
                 ;; view, then re-raise so the caller can say what was refused.
                 (catch #t
                        (lambda ()
                          (ask session %view-destroy
                               (list (cons "view" view))))
                        (lambda (ignored . ignored-arguments) #f))
                 (workspace-close! workspace (tab-id tab))
                 (forget-tab-idle! session tab)
                 (catch #t
                        (lambda () (publish-strip! session))
                        (lambda (ignored . ignored-arguments) #f))
                 (apply throw key arguments)))))))

(define (tab-new session url)
  "Open URL in a new tab, as a child of the active tab by policy.

This is the @code{tab-new} command (the tabs).  The session's
@code{open-new-tab-policy} decides the parent: @code{child} (the default) makes
the new tab a child of the active one, @code{sibling} puts it beside it, and
@code{window} is refused because v0 has one window.  The new tab becomes active
and the tab it left keeps its split tree, its views and their scroll anchors,
which is what a tab switch must never destroy.  The tab is returned."
  (open-new-tab! session (workspace-active-tab (%session-workspace session)) url))

(define (new-tab session)
  "Open a new tab showing the start page, as a child of the active tab by policy.

This is the @code{new-tab} command behind the tab strip's + button and CUA's
@code{C-t}: the new tab is a fresh buffer on the configured start page, it
follows the same @code{open-new-tab-policy} parent rule as @code{tab-new}, and
it becomes the active tab.  The tab is returned."
  (open-new-tab! session (workspace-active-tab (%session-workspace session))
                 (start-page-address)
                 #:command 'new-tab))

;; Destroy the views of a tab whose close or unload has already committed, then
;; publish the strip.  Cleanup is not rolled back: every view is destroyed even
;; when one destroy is refused, and the strip is published after the host has been
;; told to forget them.  The first refusal is re-raised after the rest is done, so
;; a partial host failure is reported without leaving views open or the strip
;; stale.
(define (release-views-after-commit! session views)
  (let ((cleanup-failure #f))
    (for-each (lambda (view)
                (catch #t
                       (lambda ()
                         (ask session %view-destroy
                              (list (cons "view" view))))
                       (lambda (key . arguments)
                         (unless cleanup-failure
                           (set! cleanup-failure
                                 (cons key arguments))))))
              views)
    (catch #t
           (lambda () (publish-strip! session))
           (lambda (key . arguments)
             (unless cleanup-failure
               (set! cleanup-failure (cons key arguments)))))
    (when cleanup-failure
      (apply throw (car cleanup-failure) (cdr cleanup-failure)))
    (values)))

;; Add a tab for URL under PARENT without creating a view or navigating.  The
;; tab starts unloaded with its frame, buffer and address, and activation runs
;; `resume-tab!', which creates its views and loads its page.  This is the
;; session restore rule: a reopened branch of several tabs puts one page on the
;; wire, the active tab's, and the others load when they are first activated.
(define (open-lazy-tab! session url parent)
  (let* ((workspace (%session-workspace session))
         (start? (equal? url (start-page-address)))
         (page-url (if start? (session-start-page-url session) url))
         (buffer (new-buffer! session))
         (frame (make-frame #:window (make-window #:buffer buffer)))
         (size (frame-size (session-frame session)))
         (tab (workspace-add! workspace
                              (and parent
                                   (if (tab? parent)
                                     (tab-id parent)
                                     (tab-group-id parent)))
                              frame)))
    (set-frame-size! frame (car size) (cdr size))
    (set-buffer-page! buffer (and start? 'start) (and start? page-url))
    (set-buffer-url! buffer url)
    (set-buffer-title! buffer #f)
    (workspace-set-lifecycle! workspace (tab-id tab) 'unloaded)
    (note-tab-used! session tab)
    (workspace-touch! workspace)
    tab))

;; How many closed tabs the reopen stack remembers.  A depth rather than an
;; unbounded list because a browser is a long-lived process and a stack nobody can
;; reach the bottom of is a leak with a name; twenty is deeper than the "oops, I
;; closed the wrong tab" a person actually makes.
(define %reopen-stack-depth 20)

;; How many closed branches the reopen stack remembers.  A depth rather than an
;; unbounded list because a browser is a long-lived process and a stack nobody can
;; reach the bottom of is a leak with a name; twenty is deeper than the "oops, I
;; closed the wrong tab" a person actually makes.
(define %reopen-stack-depth 20)

;; The id of a tab or group node, whichever it is.  The tab module keeps one id
;; space for both; this local helper keeps the session code readable.
(define (tab-node-id node)
  (if (tab? node) (tab-id node) (tab-group-id node)))

(define (tab-node-parent node)
  (if (tab? node) (tab-parent node) (tab-group-parent node)))

;; The address a tab shows in its focused pane, or the start page when the pane
;; has no page.  Reopening loads this address anew; the title is not kept because
;; the engine reports the title of what it actually loads.
(define (tab-address tab)
  (let* ((window (frame-focus (tab-frame tab)))
         (buffer (and window (window-buffer window)))
         (url (and buffer (buffer-url buffer))))
    (or url (start-page-address))))

;; The branch that closes when ID does, including empty group ancestors that
;; the same close removes.  The answer is (root-id . nodes) in tree pre-order:
;; the outermost closing group first when an emptied group goes with the branch,
;; otherwise ID and its subtree.
(define (closing-branch workspace id)
  (let loop ((node (workspace-node workspace id))
             (nodes (workspace-subtree-nodes workspace id)))
    (let ((parent-id (tab-node-parent node)))
      (if (not parent-id)
        (cons (tab-node-id node) nodes)
        (let* ((parent (workspace-node workspace parent-id))
               (closing-ids (map tab-node-id nodes))
               (other-child (find (lambda (other)
                                    (and (eqv? (tab-node-parent other) parent-id)
                                         (not (memv (tab-node-id other)
                                                    closing-ids))))
                                  (workspace-nodes workspace))))
          (if (and (tab-group? parent) (not other-child))
            (loop parent (cons parent nodes))
            (cons (tab-node-id node) nodes)))))))

;; The snapshot of one branch for the reopen stack.  It holds every node of the
;; closing branch in pre-order: tabs keep their address, name, pin and collapse
;; flag, groups keep their name, colour and collapse flag, and every node names
;; its old parent so the internal shape comes back.  When the close also removes
;; empty group ancestors, those groups are part of the snapshot root.  The
;; root's external parent and the sibling that followed it are kept so a
;; reopened branch returns where it was.  The active tab, when it was inside the
;; branch, comes back active.
(define (subtree-snapshot session id)
  (let* ((workspace (%session-workspace session))
         (branch (closing-branch workspace id))
         (root-id (car branch))
         (root (workspace-node workspace root-id))
         (nodes (cdr branch))
         (tabs (filter tab? nodes))
         (active (workspace-active-tab workspace))
         (active-id (if (memv (tab-id active) (map tab-id tabs))
                      (tab-id active)
                      (and (pair? tabs) (tab-id (car tabs)))))
         (parent (tab-node-parent root))
         (siblings (filter (lambda (other)
                             (eqv? (tab-node-parent other) parent))
                           (workspace-nodes workspace)))
         (before (let loop ((rest siblings))
                   (cond
                     [(null? rest) #f]
                     [(eqv? (tab-node-id (car rest)) root-id)
                      (and (pair? (cdr rest)) (tab-node-id (cadr rest)))]
                     [else (loop (cdr rest))])))
         (specs (map (lambda (entry)
                       (if (tab? entry)
                         (list 'tab
                               (tab-id entry)
                               (tab-parent entry)
                               (tab-address entry)
                               (tab-name entry)
                               (and (tab-pinned? entry) #t)
                               (and (tab-collapsed? entry) #t))
                         (list 'group
                               (tab-group-id entry)
                               (tab-group-parent entry)
                               (tab-group-name entry)
                               (tab-group-color entry)
                               (and (tab-group-collapsed? entry) #t))))
                     nodes)))
    (list (cons 'nodes specs)
          (cons 'parent parent)
          (cons 'before before)
          (cons 'active active-id))))

;; Push a closed branch onto the reopen stack, newest first, keeping the stack
;; bounded at `%reopen-stack-depth'.  Returns the entry pushed.
(define (remember-closed-subtree! session entry)
  (let ((old (%session-closed-tabs session)))
    (%set-session-closed-tabs!
     session
     (cons entry (take old (min (length old) (1- %reopen-stack-depth)))))
    entry))

(define (tab-reopen session)
  "Reopen the branch `tab-close' closed most recently and make it active.

This is the @code{tab-reopen} command: closing is undoable because `tab-close'
pushes the closed branch -- every tab and group in it, with addresses, names,
colours, pins, collapse flags and internal parents -- onto the session's reopen
stack (twenty branches deep).  This command pops the newest branch and builds
it again with fresh buffers, groups and frames, loading only the branch's active
tab at once; the other tabs come back unloaded and load when they are first
activated, the same rule a session restore uses.  Groups come back with their
names, colours and collapse state; custom tab names, pins and collapse flags
come back too.  When a close also removed an emptied group around the closed
branch, that group is part of the reopened branch.  The branch returns under
the tab or group it hung from, or at the top level when that parent has since
closed; it returns before the sibling that followed it when that sibling is
still a child of the same parent, and otherwise at the end of the parent's
children.  The tab that was active in the branch becomes active again.  A
session whose reopen stack is empty -- nothing was closed, or every closed
branch was reopened -- refuses by name rather than opening the start page."
  (let ((stack (%session-closed-tabs session)))
    (if (null? stack)
      (refuse-command 'tab-reopen
                      "no tab has been closed: there is nothing to reopen")
      (let* ((entry (car stack))
             (workspace (%session-workspace session))
             (specs (cdr (assq 'nodes entry)))
             (outer-id (cdr (assq 'parent entry)))
             (outer (and outer-id (workspace-node workspace outer-id)))
             (outer-valid? (or (not outer-id) (and outer #t)))
             (outer-parent (and outer (tab-node-id outer)))
             (before-id (cdr (assq 'before entry)))
             (active-old (cdr (assq 'active entry)))
             (ids (make-hash-table))
             (created-tabs '())
             (created-root #f)
             (finished? #f))
        (catch #t
               (lambda ()
                 (for-each
                  (lambda (spec)
                    (let* ((old-id (cadr spec))
                           (old-parent (caddr spec))
                           (parent-id (and old-parent
                                           (or (hash-ref ids old-parent #f)
                                               (and outer-id
                                                    (eqv? old-parent outer-id)
                                                    outer
                                                    (tab-node-id outer)))))
                           (parent (and parent-id
                                        (workspace-node workspace parent-id))))
                      (if (eq? (car spec) 'group)
                        (let* ((group (tab-command
                                       (lambda ()
                                         (workspace-add-group!
                                          workspace
                                          (and parent (tab-node-id parent))
                                          (list-ref spec 3)
                                          #:color (list-ref spec 4)))))
                               (new-id (tab-group-id group)))
                          (hash-set! ids old-id new-id)
                          (unless created-root (set! created-root new-id))
                          (when (list-ref spec 5)
                            (tab-command
                             (lambda ()
                               (workspace-toggle-collapse! workspace new-id)))))
                        (let* ((url (list-ref spec 3))
                               (name (list-ref spec 4))
                               (pinned (list-ref spec 5))
                               (collapsed (list-ref spec 6))
                               (tab (open-lazy-tab! session url parent))
                               (new-id (tab-id tab)))
                          (hash-set! ids old-id new-id)
                          (unless created-root (set! created-root new-id))
                          (set! created-tabs (cons tab created-tabs))
                          (when (and (string? name) (> (string-length name) 0))
                            (tab-command
                             (lambda ()
                               (workspace-rename-tab! workspace new-id name))))
                          (when (and pinned (not parent))
                            (tab-command
                             (lambda () (workspace-pin! workspace new-id))))
                          (when collapsed
                            (tab-command
                             (lambda ()
                               (workspace-toggle-collapse! workspace new-id))))))))
                  specs)
                 ;; Put the reopened root where it was.  A remembered next
                 ;; sibling that is no longer a child of the restored parent is
                 ;; ignored and the root is appended instead, so a later move of
                 ;; that sibling cannot wedge the reopen stack forever.
                 (let* ((root-old (and (pair? specs) (cadr (car specs))))
                        (new-root (and root-old (hash-ref ids root-old #f)))
                        (parent (if outer-valid? outer-parent #f))
                        (before-node (and outer-valid?
                                          before-id
                                          (workspace-node workspace before-id)))
                        (before-valid? (and before-node
                                            (eqv? (tab-node-parent before-node)
                                                  parent))))
                   (when new-root
                     (tab-command
                      (lambda ()
                        (if before-valid?
                          (workspace-reparent! workspace new-root parent
                                               #:before before-id)
                          (workspace-reparent! workspace new-root parent))))))
                 (set! finished? #t)
                 (%set-session-closed-tabs! session (cdr stack))
                 (let* ((open-tabs
                         (filter-map (lambda (spec)
                                       (and (eq? (car spec) 'tab)
                                            (hash-ref ids (cadr spec) #f)))
                                     specs))
                        (chosen (or (and active-old (hash-ref ids active-old #f))
                                    (car open-tabs)))
                        (tab (and chosen (workspace-tab workspace chosen))))
                   (if tab
                     ;; Do not reveal ancestors: a collapsed group reopened with
                     ;; its active tab inside stays collapsed, as it was closed.
                     ;; Activation resumes this one tab, which creates its views
                     ;; and loads its page; the branch's other tabs stay lazy.
                     (activate-tab! session tab #:command 'tab-reopen
                                    #:reveal? #f)
                     (begin
                       (publish-strip! session)
                       (workspace-active-tab workspace)))))
               (lambda (key . arguments)
                 (unless finished?
                   (when created-root
                     (catch #t
                            (lambda ()
                              (workspace-remove-subtree! workspace created-root))
                            (lambda ignored #f)))
                   (for-each (lambda (tab) (forget-tab-idle! session tab))
                             created-tabs)
                   (catch #t
                          (lambda () (publish-strip! session))
                          (lambda ignored #f)))
                 (apply throw key arguments)))))))

;; Whether closing node ID needs the confirmation prompt: the config row
;; `tab-close-subtree-confirm' is on and the node has descendants (a group or a
;; parent tab), so the close would take more than the one row clicked.
(define (close-confirm-required? session id)
  (and (config-value (%session-config session) 'tab-close-subtree-confirm)
       (> (length (workspace-subtree-nodes (%session-workspace session) id))
          1)))

;; Close the node ID and its whole subtree, active or not, and return the tab
;; that becomes active.  The close check and survivor rule run before any host
;; event or capability, so a refused close leaves every view where it was.  When
;; the active tab is inside the closing subtree the survivor is shown before any
;; view is destroyed and the activation rolls itself back on refusal; a failure
;; after the switch but before the workspace mutation switches back.  The commit
;; pushes the branch's snapshot onto the reopen stack, forgets its idle stamps
;; and destroys every view in the subtree, then publishes the strip once.
(define (close-node-by-id! session id command)
  (let* ((workspace (%session-workspace session))
         (node (workspace-node workspace id)))
    (unless node
      (refuse-command command "the workspace holds no tab or group called ~s" id))
    (tab-command (lambda () (workspace-close-check! workspace id)))
    (let* ((subtree (workspace-subtree-tabs workspace id))
           (views (append-map views-of-tab subtree))
           (active (workspace-active-tab workspace))
           (active-in? (memv (tab-id active) (map tab-id subtree)))
           (survivor (if active-in?
                       (tab-command
                        (lambda ()
                          (workspace-close-survivor workspace id)))
                       active))
           (snapshot (subtree-snapshot session id))
           (switched? #f)
           (closed? #f))
      (require-send session 'command-error command %view-destroy)
      (catch #t
             (lambda ()
               (when (and active-in?
                          (not (eqv? (tab-id survivor) (tab-id active))))
                 (activate-tab! session survivor
                                #:command command #:publish? #f)
                 (set! switched? #t))
               (let ((result (tab-command
                              (lambda ()
                                (workspace-remove-subtree! workspace id)))))
                 (set! closed? #t)
                 (for-each (lambda (tab) (forget-tab-idle! session tab))
                           subtree)
                 (remember-closed-subtree! session snapshot)
                 (release-views-after-commit! session views)
                 result))
             (lambda (key . arguments)
               (when (and switched? (not closed?))
                 (catch #t
                        (lambda ()
                          (activate-tab! session active
                                         #:command command #:publish? #f)
                          (catch #t
                                 (lambda () (publish-strip! session))
                                 (lambda ignored #f)))
                        (lambda ignored #f)))
               (apply throw key arguments))))))

(define (tab-close session)
  "Close the active tab's branch and return the tab that becomes active.

This is the @code{tab-close} command.  Closing takes the active tab and every
descendant it has -- children and descendants inside groups -- and pushes the
whole branch onto the reopen stack, where @code{tab-reopen} brings it back.  A
branch holding every tab in the workspace is refused, because a workspace with
no layout has nowhere to put a page.  When the configuration row
@code{tab-close-subtree-confirm} is on and the branch has descendants, this
opens a small prompt first and closes only when the person chooses Close; a leaf
tab closes at once.  The survivor is shown before the closing views are
destroyed, so a host refusal leaves the branch active and intact; a failure
during cleanup is reported without undoing the committed close."
  (let* ((workspace (%session-workspace session))
         (tab (workspace-active-tab workspace))
         (id (tab-id tab)))
    (tab-command (lambda () (workspace-close-check! workspace id)))
    (request-close-node! session id 'tab-close)))

(define (tab-next session)
  "Make the next tab in strip order active and return it.

Strip order is `workspace-tabs': a root, its children, then the next root, with
a pinned root first.  The last tab wraps to the first.  A workspace with one tab
answers that tab and sends nothing; the switch itself keeps every hidden tab's
layout and view alive."
  (activate-tab! session (workspace-next (%session-workspace session))
                 #:command 'tab-next))

(define (tab-previous session)
  "Make the previous tab in strip order active and return it, wrapping."
  (activate-tab! session (workspace-previous (%session-workspace session))
                 #:command 'tab-previous))

;; The current nearest group around TAB, or #f when it is not inside one.
(define (tab-nearest-group workspace tab)
  (let loop ((parent-id (tab-parent tab)))
    (and parent-id
         (let ((node (workspace-node workspace parent-id)))
           (cond
             [(not node) #f]
             [(tab-group? node) node]
             [(tab? node) (loop (tab-parent node))]
             [else #f])))))

(define (tab-branch-detail workspace tab)
  "A short sentence naming where TAB sits in the tree, for `tab-switch' rows."
  (let loop ((parent-id (tab-parent tab)) (groups '()) (under #f))
    (if (not parent-id)
      (let ((group-text (and (pair? groups)
                             (string-append "in group "
                                            (string-join groups " / ")))))
        (cond
          [(and under group-text) (string-append "under " under ", " group-text)]
          [under (string-append "under " under)]
          [group-text group-text]
          [else "top level"]))
      (let ((node (workspace-node workspace parent-id)))
        (cond
          [(not node) "top level"]
          [(tab-group? node)
           (loop (tab-group-parent node)
                 (cons (tab-group-name node) groups)
                 under)]
          [else
           (loop (tab-parent node)
                 groups
                 (or under (tab-title node)))])))))

(define (tab-switch session)
  "Choose a tab from the whole tree and make it active.

This is the @code{tab-switch} command: it opens a prompt listing every tab in
tree order, including tabs hidden under a collapsed parent or group, with the
tab's title and where it sits in the tree.  Choosing a row is an ordinary tab
activation: a tab inside a collapsed branch reveals its ancestors so its row
appears in the strip, an unloaded tab resumes, and every other tab keeps its
frame, views and cursor.  Return the prompt it opened."
  (show-command-prompt!
   session "Switch to tab" 'tabs
   (lambda (query)
     (let ((workspace (%session-workspace session)))
       (map (lambda (tab)
              (make-prompt-row
               #:id (number->string (tab-id tab))
               #:title (tab-title tab)
               #:detail (tab-branch-detail workspace tab)
               #:action (lambda (row)
                          (let ((found (workspace-tab
                                        (%session-workspace session)
                                        (tab-id tab))))
                            (when found
                              (activate-tab! session found
                                             #:command 'tab-switch))))))
            (workspace-tabs workspace))))
   #:limit 20))

(define (tab-activate session id)
  "Make the tab ID active, revealing a hidden branch and resuming an unloaded tab.

This is the @code{tab-activate} command, the precise half of @code{tab-switch}:
a client or a mode that already knows which tab it wants names it by id instead
of choosing from a prompt.  ID is a tab's whole number or its decimal text, and
an id the workspace does not hold is refused by name."
  (let* ((wanted (cond
                   [(integer? id) id]
                   [(string? id) (string->number (string-trim-both id))]
                   [else #f]))
         (tab (and wanted (workspace-tab (%session-workspace session) wanted))))
    (unless tab
      (refuse-command 'tab-activate "there is no tab with id ~s" id))
    (activate-tab! session tab #:command 'tab-activate)))

(define (tab-group session)
  "Put the active tab in a new named group and return the group's prompt.

This is the @code{tab-group} command: it asks for a group name on a one-line
prompt, then wraps the active tab in a new group at the tab's place among its
siblings.  The group takes the next colour from the fixed palette (blue, green,
purple, orange, red, teal, yellow, pink) and owns no frame or view, so grouping
never reloads the page.  A pinned root tab stays outside groups and is refused
by name.  A blank name is refused and the prompt stays open for another try.
Return the prompt it opened."
  (let ((tab (workspace-active-tab (%session-workspace session))))
    (when (tab-pinned? tab)
      (refuse-command
       'tab-group
       (string-append "the tab ~s is pinned and stays outside groups; unpin it "
                      "before grouping")
       (tab-id tab)))
    (show-input-prompt!
     session "New group name:"
     (lambda (session text)
       (let ((clean (string-trim-both text)))
         (when (string-null? clean)
           (refuse-command 'tab-group
                           "a group needs a name: type one and press Return"))
         (let* ((workspace (%session-workspace session))
                (tab (workspace-active-tab workspace))
                (palette '("blue" "green" "purple" "orange"
                           "red" "teal" "yellow" "pink"))
                (color (list-ref palette
                                 (modulo (workspace-group-count workspace)
                                         (length palette))))
                (old-parent (tab-parent tab))
                (group
                 (tab-command
                  (lambda ()
                    (let* ((made (workspace-add-group! workspace old-parent
                                                       clean
                                                       #:color color))
                           (gid (tab-group-id made)))
                      (workspace-reparent! workspace gid old-parent
                                           #:before (tab-id tab))
                      (workspace-reparent! workspace (tab-id tab) gid)
                      made)))))
           (publish-strip! session)
           group))))))

(define (tab-group-rename session)
  "Rename the group around the active tab and return the prompt.

This is the @code{tab-group-rename} command: the target is the nearest group
that contains the active tab.  It asks for a new name on a one-line prompt and
keeps the group's colour, children and collapse state; a blank name is refused
and the prompt stays open.  A tab outside every group is refused by name.
Return the prompt it opened."
  (let* ((workspace (%session-workspace session))
         (tab (workspace-active-tab workspace))
         (group (tab-nearest-group workspace tab)))
    (unless group
      (refuse-command
       'tab-group-rename
       "the active tab ~s is not in a group to rename" (tab-id tab)))
    (let ((gid (tab-group-id group)))
      (show-input-prompt!
       session (format #f "Rename group ~a to:" (tab-group-name group))
       (lambda (session text)
         (let ((clean (string-trim-both text)))
           (when (string-null? clean)
             (refuse-command 'tab-group-rename
                             "a group needs a name: type one and press Return"))
           (let ((workspace (%session-workspace session)))
             (let ((renamed (tab-command
                             (lambda ()
                               (workspace-rename-group! workspace gid clean)))))
               (publish-strip! session)
               renamed))))))))

(define (tab-rename session)
  "Give the active tab a custom name and return the prompt.

This is the @code{tab-rename} command: it asks for a name on a one-line prompt
and sets it on the active tab's row instead of the page's own title.  The
buffer and its page title are not touched, and the tab's row falls back to the
page title when the name is cleared with an empty answer.  Return the prompt
it opened."
  (let* ((workspace (%session-workspace session))
         (tab (workspace-active-tab workspace))
         (tid (tab-id tab)))
    (show-input-prompt!
     session "Rename tab:"
     (lambda (session text)
       (let ((workspace (%session-workspace session)))
         (let ((renamed (tab-command
                         (lambda ()
                           (workspace-rename-tab! workspace tid text)))))
           (publish-strip! session)
           renamed))))))

(define (tab-toggle-collapse session)
  "Collapse or expand the active tab's branch (or its group) and return the node.

This is the @code{tab-toggle-collapse} command.  When the active tab has
descendants of its own, the command toggles that tab node: a collapsed tab hides
its descendants from the strip and from @code{tab-next}/@code{tab-previous}, and
expanding shows them again.  When the active tab is a leaf inside a group, it
toggles the nearest group instead, so a keyboard can fold a group without a
mouse click on the group's row.  The subtree itself is untouched and nothing is
reloaded."
  (let* ((workspace (%session-workspace session))
         (tab (workspace-active-tab workspace))
         (id (tab-id tab))
         (descendants? (> (length (workspace-subtree-nodes workspace id)) 1))
         (group (and (not descendants?) (tab-nearest-group workspace tab)))
         (target (if group (tab-group-id group) id)))
    (let ((node (tab-command
                 (lambda ()
                   (workspace-toggle-collapse! workspace target)))))
      (publish-strip! session)
      node)))

(define (tab-reparent session)
  "Choose a new parent for the active tab and return the prompt.

This is the @code{tab-reparent} command, the keyboard equal of dragging a tab
onto another tab or group.  It opens a prompt listing the top level and every
tab and group except the active tab's own branch; choosing a row moves the
active tab's whole branch under that node (or to the top level), with its frame,
views and children intact and nothing reloaded.  A pinned root cannot move under
a node and is refused by name; moving into its own descendant is not offered and
would be refused too.  Sibling reordering stays on @code{tab-move}."
  (let* ((workspace (%session-workspace session))
         (tab (workspace-active-tab workspace))
         (id (tab-id tab))
         (blocked (map tab-node-id (workspace-subtree-nodes workspace id)))
         (nodes (filter (lambda (node)
                          (not (memv (tab-node-id node) blocked)))
                        (workspace-nodes workspace))))
    (show-command-prompt!
     session "Move active tab under:" 'tab-parents
     (lambda (query)
       (append
        (list
         (make-prompt-row
          #:id "root"
          #:title "Top level"
          #:detail "make the active tab a root tab"
          #:action (lambda (row)
                     (let ((workspace (%session-workspace session)))
                       (tab-command
                        (lambda ()
                          (workspace-reparent! workspace id #f)))
                       (publish-strip! session)))))
        (map (lambda (node)
               (let ((target (tab-node-id node)))
                 (make-prompt-row
                  #:id (number->string target)
                  #:title (if (tab-group? node)
                            (string-append "Group: " (tab-group-name node))
                            (tab-title node))
                  #:detail (if (tab-group? node)
                             "move the branch into this group"
                             "make the branch a child of this tab")
                  #:action
                  (lambda (row)
                    (let ((workspace (%session-workspace session)))
                      (tab-command
                       (lambda ()
                         (workspace-reparent! workspace id target)))
                      (publish-strip! session))))))
             nodes)))
     #:limit 20)))

;; Ask before closing a branch when the configuration wants confirmation, or
;; close it at once.  This is shared by the command and the strip's close click.
(define (request-close-node! session id command)
  (if (close-confirm-required? session id)
    (let ((count (length (workspace-subtree-tabs
                          (%session-workspace session) id))))
      (show-command-prompt!
       session
       (format #f "Close ~a?" (if (= count 1)
                                "1 tab"
                                (format #f "~a tabs" count)))
       'close-subtree
       (lambda (query)
         (list
          (make-prompt-row
           #:id "close-subtree"
           #:title (if (= count 1)
                     "Close 1 tab"
                     (format #f "Close ~a tabs" count))
           #:detail "close this branch; tab-reopen brings it back"
           #:action (lambda (row)
                      (close-node-by-id! session id command)))
          (make-prompt-row
           #:id "cancel-subtree"
           #:title "Cancel"
           #:detail "keep the branch open"
           #:action (lambda (row) #f))))
       #:limit 2))
    (close-node-by-id! session id command)))

;; One move asked for by a drag in the strip.  PLACEMENT is "before", "after"
;; or "into"; TARGET is the node the drag landed on, or #f for the top-level end
;; of the root run.  "Before"/"after" keep the dragged node a sibling of TARGET;
;; "into" makes it a child of TARGET (a group, or a tab that becomes its parent).
(define (tab-sibling-after workspace node)
  "Return the id of the sibling after NODE under the same parent, or #f."
  (let* ((parent (tab-node-parent node))
         (siblings (filter (lambda (other)
                             (eqv? (tab-node-parent other) parent))
                           (workspace-nodes workspace))))
    (let loop ((rest siblings))
      (cond
        [(or (null? rest) (null? (cdr rest))) #f]
        [(eqv? (tab-node-id (car rest)) (tab-node-id node))
         (tab-node-id (cadr rest))]
        [else (loop (cdr rest))]))))

(define (tab-move-node! session id target placement command)
  (let ((workspace (%session-workspace session)))
    (tab-command
     (lambda ()
       (cond
         [(member placement '("before" "after"))
          (if (eqv? target #f)
            ;; Dropping on no row names the top-level end of the root run.
            (workspace-reparent! workspace id #f)
            (begin
              (unless (and (integer? target)
                           (workspace-node workspace target))
                (refuse-command command
                                "a move ~a needs a target row, not ~s"
                                placement target))
              (let* ((node (workspace-node workspace target))
                     (parent (tab-node-parent node))
                     (after (tab-sibling-after workspace node))
                     (before (if (string=? placement "before") target after)))
                ;; Dropping a row on itself, or after its immediate predecessor,
                ;; asks for the place it already has: a clean no-op, not a
                ;; refusal from the re-parent check.
                (unless (or (eqv? target id)
                            (and (string=? placement "after")
                                 (eqv? before id)))
                  (workspace-reparent! workspace id parent #:before before)))))]
         [(string=? placement "into")
          (if (eqv? target #f)
            (workspace-reparent! workspace id #f)
            (begin
              (unless (and (integer? target)
                           (workspace-node workspace target))
                (refuse-command command
                                "a move into needs a target row, not ~s"
                                target))
              (workspace-reparent! workspace id target)))]
         [else
          (refuse-command command
                          "tab.click move placement ~s is not before, after or into"
                          placement)])))
    (publish-strip! session)))

(define* (tab-click! session id action #:key (target #f) (placement #f))
  "Handle a click or drag on the tab strip for the node @var{id}.

This is the @code{tab.click} event's half: the window's tab and group rows
hit-test the pointer and the host names the core's node id and the action the
gesture asked for, so the mouse uses the same tree rules the keyboard commands
do.  An id the workspace no longer holds is ignored rather than refused,
because a click can race a strip that changed.

@var{action} is @code{\"activate\"}, @code{\"close\"}, @code{\"collapse\"} or
@code{\"move\"}.  Activating a tab is an ordinary tab switch; activating a
group row toggles its collapse.  Closing closes the node's whole subtree and
honours @code{tab-close-subtree-confirm}, like @code{tab-close}; closing an
inactive branch leaves the active tab where it is while the branch's views are
destroyed.  Collapsing toggles any tab or group node.  Moving takes
@var{placement} @code{\"before\"}, @code{\"after\"} or @code{\"into\"} and
@var{target}, the node id the drag landed on (or @code{#f} for the top-level
end of the root run); @code{\"into\"} makes the dragged branch a child of the
target, which is how a tab is dragged into a group.  Any other action or
placement is refused by name."
  (let* ((workspace (%session-workspace session))
         (node (and (integer? id) (workspace-node workspace id))))
    (cond
      [(not node) #f]
      [(string=? action "activate")
       (if (tab-group? node)
         (begin
           (tab-command
            (lambda () (workspace-toggle-collapse! workspace id)))
           (publish-strip! session)
           node)
         (activate-tab! session node #:command 'tab-click))]
      [(string=? action "close")
       (request-close-node! session id 'tab-click)]
      [(string=? action "collapse")
       (let ((toggled (tab-command
                       (lambda ()
                         (workspace-toggle-collapse! workspace id)))))
         (publish-strip! session)
         toggled)]
      [(string=? action "move")
       (tab-move-node! session id target placement 'tab-click)]
      [else
       (refuse-command
        'tab-click
        "tab.click action ~s is not activate, close, collapse or move"
        action)])))

(define (tab-move session offset)
  "Move the active tab OFFSET places among its siblings and return it.

This is @code{tab-move} (M1-09's v0 of it): the argument is a whole number,
negative for earlier and positive for later, and the move stops at either end.
A tab's children move with it, so a branch stays a branch; re-parenting and the
prompt-driven move are M2-08's.  Moving a pinned root does not unpin it."
  (unless (integer? offset)
    (refuse-command 'tab-move "tab-move needs a whole number of places, not ~s" offset))
  (let ((tab (tab-command
              (lambda ()
                (workspace-move! (%session-workspace session)
                                 (tab-id (workspace-active-tab
                                          (%session-workspace session)))
                                 offset)))))
    (publish-strip! session)
    tab))

(define (tab-pin session)
  "Pin or unpin the active tab and return it.

A pinned root stays at the front of the strip, outside groups (the tabs); its
frame, view and children do not move.  A child cannot be pinned in v0, because
being outside groups has no meaning until groups exist (M2-10) and reparenting it
would rewrite where the page came from."
  (let ((tab (tab-command
              (lambda ()
                (workspace-pin! (%session-workspace session)
                                (tab-id (workspace-active-tab
                                         (%session-workspace session))))))))
    (publish-strip! session)
    tab))

(define (tab-unload session)
  "Unload the active tab, releasing its engine views and returning the tab.

This is the @code{tab-unload} command (M1-10).  The tab is not closed: its frame,
split tree, windows, buffers, URLs, visit cursors and variables stay in the
workspace, and its views stay named by the panes.  What goes is each view's
engine surface: the core sends @code{view.suspend}, the host destroys the engine
browser and backend attachment but keeps the handle, and the tab is marked
@code{unloaded}.  The survivor rule is the close rule without close's parent
refusal: the tab before it in strip order becomes active, and the next tab takes
over when the unloaded tab was first.  Activation then sends @code{view.resume}
for each existing handle and navigates it to @code{buffer-address}, so an unloaded
ordinary page comes back at the same URL under the same view and an internal page
comes back as the same crash, error or start document.  Each window keeps its
scroll anchor in the core; the rebuilt engine starts at its default until the
protocol has a scroll command, and the kept anchor is what a later restore can
use.

A pinned tab is refused by name: the idle policy must never evict one, and a
manual command that did would make the pin a promise it cannot keep.  The last
tab is refused too, because there is no tab to switch to and a workspace with no
live layout has nowhere to put the window.  Unloading an already unloaded tab is
a no-op and sends nothing.

Once the switch commits, a suspend or publication refusal is reported but does
not undo the unload: the tab is already marked unloaded, and a later activation
resumes every handle idempotently.  The remaining views are still suspended even
when one refusal is reported, which is the same post-commit cleanup rule as
@code{tab-close}."
  (let* ((workspace (%session-workspace session))
         (tab (workspace-active-tab workspace))
         (count (workspace-tab-count workspace)))
    (when (= count 1)
      (refuse-command
       'tab-unload
       (string-append "the workspace has one tab, and there is no tab to "
                      "switch to while it is unloaded")))
    (when (tab-pinned? tab)
      (refuse-command
       'tab-unload
       (string-append "the active tab ~s is pinned; the unload policy never "
                      "evicts a pinned tab")
       (tab-id tab)))
    (if (eq? (tab-lifecycle tab) 'unloaded)
      tab
      (let ((survivor (workspace-unload-survivor workspace (tab-id tab)))
            (views (views-of-tab tab)))
        (require-send session 'command-error 'tab-unload %view-suspend)
        ;; Show the survivor while the old tab still has its surfaces.  A refused
        ;; switch rolls itself back and leaves the unload uncommitted.
        (activate-tab! session survivor
                       #:command 'tab-unload
                       #:publish? #f)
        ;; From here the unload is committed.  The handles stay where they are:
        ;; activation resumes them, and a host that refused one suspend can still
        ;; rebuild it when the tab comes back.
        (set-tab-lifecycle! session tab 'unloaded)
        (suspend-views-after-commit! session views)
        tab))))

(define (note-new-tab-request! session view url disposition)
  "Open a tab the engine asked for through VIEW, and return it or @code{#f}.

This is the `view.new-tab-request' event's half: the page in VIEW asked for a
tab (a `target=_blank` link, a popup or a script's `window.open`).  The tab that
owns the view is the parent under `child`; `sibling` joins that tab's siblings;
`window` is refused because v0 has one window.  @var{disposition} is the
protocol's `foreground` or `background`: only a foreground request becomes the
active tab.  An unknown view, an empty URL and an unknown disposition answer
@code{#f} rather than inventing a tab, and a policy refusal is raised for the
event loop to report."
  (let ((tab (tab-for-view session view)))
    (and tab
      (string? url)
      (> (string-length url) 0)
      (memq disposition '(foreground background))
      (open-new-tab! session tab url
                     #:foreground? (eq? disposition 'foreground)
                     #:command 'tab-new))))

;; ====== Splitting a frame (M1-01) ======

;; The two split commands differ in one word, so they share one body: check that
;; this core can say where views go, that the focused pane has something to show,
;; split it, give the new pane a view of the same buffer, and then tell the host
;; about *both* panes -- their new rectangles and who has the keyboard.
;;
;; The order is the point, and a test asserts it.  The capability is asked for
;; first, so a core that cannot show a split says that rather than talking about
;; buffers.  The `view.create' for the new pane comes before the frame is split,
;; so a host that refuses it leaves the frame exactly as it was; it also comes
;; before any rectangle, because a rectangle names a view.  Both `view.show'
;; events come before both
;; `view.focus' events, because the host places the panes it has and then decides
;; which one the keyboard is in.  A pane that shows a buffer *shows the page the
;; buffer is on*, so a new view of a buffer that already has a URL is navigated to
;; it: a view that was created and placed but never told the URL would be an empty
;; rectangle pretending to be a split.  And focus stays on the original pane:
;; `C-x 2' is "look at this page twice", not "move me to the new one".
(define (split-window! session command split!)
  (require-send session 'command-error command %view-show)
  (let* ((frame (session-frame session))
         (window (frame-focus frame))
         (buffer (window-buffer window)))
    (unless buffer
      (refuse-command
       command
       (string-append "the command ~s has nothing to split yet: the focused "
                      "window is not showing a buffer")
       command))
    ;; Create the view before the split: `split!' mutates the frame, and a host
    ;; refusal from `view.create' must not leave a second pane with no page in it.
    (let ((view (create-view-with-proxy! session command buffer)))
      (let ((new (split! frame)))
        ;; `split-buffer' decides what the new pane shows: the same buffer (the
        ;; default, Emacs's `C-x 2') or a fresh clone of it that navigates on its
        ;; own.  The clone is made after the split succeeds, so a refused view
        ;; leaves no buffer behind either.
        (when (eq? (%session-split-buffer session) 'independent)
          (let ((clone (clone-buffer! session buffer)))
            (set-window-buffer! new clone)
            (set! buffer clone)))
        (set-window-view! new view)
        (for-each (lambda (leaf) (show-window! session 'command-error command leaf))
                  (frame-windows frame))
        (when (buffer-address buffer)
          ;; `navigate-view!' also sends the buffer's zoom, so the new pane draws
          ;; the page at the size the other panes use.
          (navigate-view! session buffer (window-view new) (buffer-address buffer))
          ;; The error page is the buffer's whole state, and its document loading in
          ;; the new pane does not make the failed address a retry.  Every other page
          ;; is loading in the new view.
          (unless (eq? (buffer-page buffer) 'error)
            (set-buffer-load-state! buffer 'started)))
        (for-each (lambda (leaf)
                    (focus-window! session
                                   'command-error
                                   command
                                   leaf
                                   (eq? leaf window)))
                  (frame-windows frame))
        new))))

(define (split-window-below session)
  "Split the focused pane, showing its buffer below it.

This is `C-x 2' (the object model, M1-01).  The focused window keeps its place at the
top and stays focused; the new pane below it shows the same buffer, and the two
`view.show' events are what makes both engines resize.  The new window is
returned."
  (split-window! session 'split-window-below frame-split-below!))

(define (split-window-right session)
  "Split the focused pane, showing its buffer to its right.

This is `C-x 3`, the horizontal twin of `split-window-below': the focused window
keeps the left half and stays focused, and the new pane shows the same buffer
beside it.  The new window is returned."
  (split-window! session 'split-window-right frame-split-right!))

;; ====== Moving between the panes (M1-01) ======

(define (other-window session)
  "Move focus to the next pane of this frame, wrapping.

This is `C-x o' (the key routing, M1-01).  Focus is core state, so the core moves it
first and then tells the host twice: @code{view.focus} with @code{#f} for the
pane that lost the keyboard and @code{view.focus} with @code{#t} for the one that
gained it.  Both are told on purpose -- a host that hears only about the gaining
view would have to infer which one gave focus up (the IPC).

The order is `frame-windows' order -- the pane below, or to the right -- and the
last wraps to the first.  A frame with one pane has nowhere to move, so nothing is
sent and that window is returned."
  (require-send session 'command-error 'other-window %view-focus)
  (let* ((frame (session-frame session))
         (old (frame-focus frame))
         (new (frame-other-window! frame)))
    (unless (eq? old new)
      (focus-window! session 'command-error 'other-window old #f)
      (focus-window! session 'command-error 'other-window new #t))
    new))

;; Directional pane focus, shared by the four windmove commands.  The frame
;; picks the nearest pane and this tells the host the same two focus events
;; `other-window' sends; a move with no candidate sends nothing.
(define (windmove session command direction)
  (require-send session 'command-error command %view-focus)
  (let* ((frame (session-frame session))
         (old (frame-focus frame))
         (new (frame-windmove! frame direction)))
    (unless (eq? old new)
      (focus-window! session 'command-error command old #f)
      (focus-window! session 'command-error command new #t))
    new))

(define (windmove-left session)
  "Move focus to the nearest pane left of the focused pane and return it.

This is the @code{windmove-left} command, what Shift-Left runs in the emacs
scheme.  The move is directional and nearest by rectangle, and it does not wrap:
with no pane to the left, focus stays where it is and the focused pane is
returned."
  (windmove session 'windmove-left 'left))

(define (windmove-right session)
  "Move focus to the nearest pane right of the focused pane and return it.

This is the @code{windmove-right} command, what Shift-Right runs in the emacs
scheme.  The move is directional and does not wrap."
  (windmove session 'windmove-right 'right))

(define (windmove-up session)
  "Move focus to the nearest pane above the focused pane and return it.

This is the @code{windmove-up} command, what Shift-Up runs in the emacs scheme.
The move is directional and does not wrap."
  (windmove session 'windmove-up 'up))

(define (windmove-down session)
  "Move focus to the nearest pane below the focused pane and return it.

This is the @code{windmove-down} command, what Shift-Down runs in the emacs
scheme.  The move is directional and does not wrap."
  (windmove session 'windmove-down 'down))

;; ====== Resizing the frame (M1-01) ======

(define (resize-frame! session width height)
  "Make @var{session}'s frame @var{width} by @var{height} pixels and tell the host.

The size is core state -- the core laid the frame out, so the core is what knows
the new rectangles -- and every window that has a view is told with one
`view.show'.  That is the message that reaches both engines when the window the
user dragged belongs to two panes: a second `view.show' for a view *is* a resize
(the IPC), so there is nothing else to send.

This is a procedure and not a command: the size arrives from the host's window
manager, not from a keystroke, and the event loop that will carry it is M0-09's.
The frame is returned, so a caller can read the new layout at once."
  (require-send session 'session-error 'resize-frame! %view-show)
  (let ((frame (session-frame session)))
    (set-frame-size! frame width height)
    (for-each (lambda (window)
                (when (window-view window)
                  (show-window! session 'session-error 'resize-frame! window)))
              (frame-windows frame))
    frame))

(define (quit-session session)
  "Ask the host to shut down and close the connection.

This is the @code{quit} command, and the second half of M0-07's exit criteria: a
Scheme command that quits.  The order is the point.  The core *asks* first, with
the protocol's @code{quit} request, so the host tears down the window and the
engines it supervises in its own order and answers before it goes (the processes);
only then does the core close the socket.

The connection is closed even when the request fails, because a core that says
\"quit\" has nothing left to say on that socket, and the transport's close is
safe to call more than once.  The failure is then re-raised, so a quit nobody
heard is not reported as a clean exit.

Calling it a second time raises the transport's `closed': the session has one
connection and it has gone."
  (catch 'ipc-error
         (lambda () (ask session %quit '()))
         (lambda (key error)
           ((%session-close session))
           (throw key error)))
  ((%session-close session))
  (values))
