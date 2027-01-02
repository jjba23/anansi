;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The stable surface of the core.
;;
;; A user program -- a mode, a command, a key binding, a settings file -- imports
;; `(anansi api)' and nothing else.  Every other module under `anansi' is
;; internal: it may be renamed, split or dropped between two minor versions, and
;; a mode that reached into one would break on a checkout whose suite passed.
;; That promise is invariant 10 ("One public API") and item 6 of the hackability
;; contract ("No private APIs"), and this module is what makes it testable: the
;; spec asserts that the export list is exactly the list below, so an accidental
;; addition fails the gate instead of widening the surface quietly.
;;
;; The surface grows one task at a time, and each growth is named here:
;;
;;   M0-01  the version of the checkout, as a procedure;
;;   M0-07  the buffer and window records (constructors and accessors), the
;;          command registry (`define-command', the lookup by name and the
;;          enumeration `M-x' will read), and the session with its two commands,
;;          `open-url' and `quit-session'.  This is what a user needs to open a
;;          URL from Scheme and to quit: buffers and windows describe what is
;;          being shown, commands are how everything user-visible is reached
;;          (the hackability contract), and the session is the state those commands act on;
;;   M1-02  the interactive spec and the `M-x' path: `command-interactive-spec'
;;          (what a command asks a user for), `argument-kinds',
;;          `argument-kind-prompt' and `argument-value-valid?' (the vocabulary a
;;          mode author writes a spec in), `command-registry-completions' (prefix
;;          completion over command names), `describe-command' (what `C-h f'
;;          shows),
;;          `command-documentation-findings' (the docs gate, so a mode author can
;;          run over their own registry what `maak docs' runs over the core's),
;;          and `call-interactively' (the `M-x' verb itself: a name in,
;;          arguments asked for, the command run);
;;   M1-03  the keyboard: the chord grammar (`parse-key-sequence',
;;          `key-sequence->string'), keymaps and the two schemes
;;          (`make-keymap', `keymap?', `keymap-name', `define-key',
;;          `define-passthrough', `key-scheme', `key-schemes'), the read side a
;;          report needs (`keymap-ref', `keymap-bindings', `keymap-prefixes',
;;          `keymap-passthrough') and `describe-key', which is `C-h k'.
;;          `keymap-snapshot' is deliberately *not* here: it is the value the host
;;          executes (compiled policy), not something user code has a use for, and a
;;          user who could push one could route a key past the core's own
;;          discipline;
;;   M1-01  the layout: the frame record and the procedures around it
;;          (`make-frame', `frame-record?', `frame-size', `frame-windows', `frame-focus',
;;          `frame-focus-window!', `frame-other-window!', `frame-split-below!',
;;          `frame-split-right!', `set-frame-size!', `frame-layout',
;;          `frame-mode-line-spans', `frame-mode-line'), the pane's own view handle
;;          (`window-view',
;;          `set-window-view!'), the session's frame (`session-frame'), the three
;;          layout commands (`split-window-below', `split-window-right',
;;          `other-window') and `resize-frame!', which is what the host's window
;;          manager will become.  A mode that reads or arranges a layout needs all
;;          of it: `C-x 2' is a decision about whose pane goes where, and a browser
;;          whose layout could not be described from Scheme would be one a mode
;;          could not change;
;;   M1-04  the first navigation commands: `reload', which asks the engine to
;;          load the focused view's page again, `stop', which cancels the load in
;;          progress, and `zoom', which sets the focused page's zoom factor.  The
;;          start buffer and the error page are values the core builds from SXML,
;;          and `show-start-page' is what a browser calls before the first URL.
;;   M1-05  `switch-engine', which recreates every pane's view on another engine
;;          and keeps the buffer -- its URL, title, load state, page and
;;          variables -- exactly where it was.  It is a command like the rest:
;;          `M-x' lists it, its one argument is an engine kind, and its docstring
;;          says what a refusal leaves alone.  The buffer's engine slot itself
;;          stays unexported: commands change state, and a setter in the public
;;          surface would be a second way to change it that no command wrote.
;;          The visit-tree commands (back and forward) are M1-08's, because the
;;          browser's history is a tree and not an engine list.
;;   M1-07  the crash page and `restart': a buffer whose renderer ended keeps its
;;          address and shows an SXML page that says so, and `restart' navigates
;;          that address again when the user presses `R'.  The crash event is the
;;          engine's report (`view.crashed'); the view handle is the pane's and
;;          survives a renderer, so recovery is a navigation and not a new view;
;;   M1-08  the visit tree, and the three commands that walk it: `back' moves the
;;          buffer's cursor to the visit before this page, `forward' to the newest
;;          visit from it, and `visit-tree' (which is `C-x h') renders the
;;          branch as chrome rows.  `session-history' is the tree itself -- the
;;          session's one tree, which every buffer holds a cursor into -- and
;;          `history-node', `history-node-id', `history-node-url' and
;;          `history-node-title' are how a mode reads a visit.  The canonical
;;          s-expression (`history->sexp') stays internal until M4-02 writes it
;;          to a file, so this task promises the shape a mode can read and not a
;;          file format M4 has not settled.
;;   M1-09  the tab forest: the `tab' and `workspace' records as read-only values,
;;          the strip rows (`workspace-strip' and `strip-row-*') a mode draws,
;;          the session's workspace and its `open-new-tab-policy', and the six tab
;;          commands (`tab-new', `tab-close', `tab-next', `tab-previous',
;;          `tab-move', `tab-pin').  The workspace's mutators stay internal: a
;;          tab is created, closed, moved and pinned by a command, so a mode has
;;          no second way to change the tree that no command wrote.
;;   M1-10  the tab lifecycle a mode reads (`tab-lifecycle' and
;;          `strip-row-lifecycle') and `tab-unload', which releases a tab's views
;;          without closing it.  The lifecycle writer stays internal for the same
;;          reason the other workspace mutators do: a crash, an unload and a
;;          resume are events the session records, not settings a mode changes.
;;   M2-08  the tab tree a mode reads and runs: group and custom-name readers
;;          (`tab-name', `tab-collapsed?', `tab-group?' and the group's id, parent,
;;          name, colour and collapse), the tree views (`workspace-group-count',
;;          `workspace-groups', `workspace-visible-tabs', `workspace-node-depth')
;;          and the tree fields of a strip row (`strip-row-kind',
;;          `strip-row-collapsed?', `strip-row-has-children?', `strip-row-color',
;;          `strip-row-group-id', `strip-row-group-name', `strip-row-group-color').
;;          The commands are `tab-switch', `tab-group', `tab-group-rename',
;;          `tab-rename', `tab-toggle-collapse' and `tab-reparent'; the mutators
;;          stay internal as before.
;;   M2-01  the prompt buffer: the prompt and its rows (`make-prompt',
;;          `make-prompt-row' and their readers), the input and selection a mode
;;          or key command edits (`prompt-set-input!', `prompt-select!',
;;          `prompt-next!', `prompt-previous!'), the named sources and their
;;          refresh (`prompt-add-source!', `prompt-refresh!', `prompt-tick!'),
;;          marks and the action runner (`prompt-toggle-mark!', `prompt-marks',
;;          `prompt-marked?', `prompt-run!'), and `prompt-close!'.  A source may
;;          answer now or from another thread; the prompt never waits for the
;;          slow one.  M2-03's commands open a prompt from the registry and the
;;          host routes its keys; `call-interactively' reads arguments either
;;          through the session's prompt *capability*, which the native core does
;;          not supply, or from the answers `M-x' reads after a command's name,
;;          which is how an argument command is reached in the window.
;;   M2-04  the page search as a value a mode reads: `make-find-state' and its
;;          readers (`find-state?', `find-query', `find-match-case?',
;;          `find-regex?', `find-matches', `find-active', `find-open?'), and
;;          `find-summary', the one sentence the echo area shows.  The commands
;;          that run a search (`find-in-page', `find-in-page-backward',
;;          `find-next', `find-previous', `find-toggle-case', `find-toggle-regex')
;;          are reached through the
;;          registry like every other command, and the buffer's writer
;;          (`set-buffer-find-state!') stays internal for the reason no buffer
;;          setter is here: a mode reads a search and changes it by running the
;;          command that owns it.
;;   M3-01  modes: the mode value a file defines (`make-mode', `define-mode' and
;;          their readers), the registry a session holds (`make-mode-registry',
;;          `mode-registry?', `mode-registry-ref', `mode-registry-modes'), the
;;          composition a buffer's keys come from (`compose-modes',
;;          `composition?', `composition-keymap', `composition-conflicts',
;;          `describe-modes'), the buffer slot that records what is enabled
;;          (`buffer-modes'), and the session's half (`session-modes',
;;          `session-keymap', `enable-mode', `disable-mode' and the
;;          `describe-mode' command).  A mode is a value and a name is what a
;;          buffer records, so the two writers -- `enable-mode' and
;;          `disable-mode' -- are procedures a mode file calls, not setters; the
;;          buffer's own list writer stays internal for the same reason every
;;          buffer setter does.
;;   M3-02  hooks: the hook value a mode defines (`define-hook' and its readers),
;;          the registry a session holds (`session-hooks'), the lookup two modes
;;          share an event's hook with (`hook-registry-ref'), and the two writers
;;          (`add-hook-handler!', `remove-hook-handler!').  A handler is a
;;          procedure called `(session event)', ordered by addition,
;;          error-isolated, and measured against a per-second budget that strict
;;          mode turns into a disable.  `dispatch-hook!' itself stays internal:
;;          events run hooks, and a user who could dispatch one could run another
;;          mode's handlers behind its back.
;;   M3-03  engine modes and describing a key: the session's active mode
;;          (`session-key-mode') and the three switches a scheme or a mode binds
;;          (`insert-mode', `normal-mode', `passthrough-mode'), the `escape'
;;          command the host sends when the leader arrives, and the `describe-key'
;;          command behind `C-h k', which reads the sequence in the prompt buffer
;;          M2-01 gave the session.  An insert or passthrough snapshot carries no
;;          browser grammar, because
;;          The key routing gives those modes every key but the leader to the page.
;;
;;   M3-08  the face and policy vocabularies reach the documented surface
;;          (ADR-100): every export of `(anansi face)' and `(anansi policy)' is
;;          re-exported here, so a mode restyles the chrome and reads or checks a
;;          compiled policy bundle through `(anansi api)' and imports no internal
;;          module (hackability contract, item 6).  The re-exports are the
;;          modules' own procedures, not wrappers: a docstring has one home and
;;          cannot drift from the definition it describes.
;;
;; M0-07 stopped at the registry on purpose and M1-02 stops at invocation on
;; purpose.  Faces arrived with M3-06 and the policy bundle with the rest of it;
;; their vocabularies join this surface as of v1.1.23 (ADR-100).  Modes arrived
;; with M3-01, hooks with M3-02; the visit tree is here
;; as of M1-08, the tab forest as of M1-09, and the prompt buffer as of M2-01, as
;; values a mode may read and the commands it may run.
;; `call-interactively' on a fresh session still refuses by name instead of
;; pretending a question was asked, because connecting the prompt buffer to
;; interactive invocation is M2-03's, not this module's; what the window does
;; instead is read a command's answers from the `M-x' line that named it.
;;
;; One deliberate omission, and one deliberate exception.  There are no *buffer*
;; setters in the surface: the core owns browser state and writes it (invariant 4,
;; "one writer per state"), so a user reads a buffer through these accessors and
;; changes what the browser does by running a command -- or by defining one, which
;; `define-command' is for.  The exception is `set-window-view!', which M1-01
;; publishes because the view handle is the one piece of pane state that is the
;; renderer's: a crash recovery (M1-07) hands a window a new handle without
;; pretending it is a new window, and a window handle that could only be written
;; inside the core could not be replaced by the command that owns the crash.
;;
;; And the quit command's procedure is called
;; `quit-session' rather than `quit', because `(guile)' already binds `quit`: a
;; module exporting a binding of that name makes every importer shadow the
;; interpreter's own exit path, and a browser's public API must not break the
;; Scheme that loads it.  The *command* is still named `quit` -- that is what
;; `M-x' lists, and that is the name to dispatch on.
;;
;; Nothing in this module may ever be called from the frame or input path.
;; Drawing a frame, routing a keystroke and scrolling belong to the host and the
;; engine (invariant 2, "No Lisp in the frame loop"), and the portability rule
;; follows from the same discipline: the file names no OS, no absolute path and
;; no environment variable, so the same source runs on every tier.

(define-module (anansi api)
  #:declarative? #t
  #:use-module (anansi buffer)
  #:use-module (anansi window)
  #:use-module (anansi frame)
  #:use-module (anansi command)
  #:use-module (anansi history)
  #:use-module (anansi tab)
  #:use-module (anansi prompt)
  #:use-module (anansi orderless)
  #:use-module (anansi marginalia)
  #:use-module (anansi find)
  #:use-module (anansi mode)
  #:use-module (anansi preset)
  #:use-module (anansi hook)
  #:use-module (anansi job)
  #:use-module (anansi download)
  #:use-module (anansi privacy)
  #:use-module (anansi password)
  #:use-module (anansi proxy)
  #:use-module (anansi config)
  #:use-module (anansi face)
  #:use-module (anansi policy)
  #:use-module (anansi adblock)
  #:use-module (anansi session)
  #:use-module (anansi keys)
  #:export (anansi-version)
  ;; The records, in the order the module commentary names them: what is being
  ;; shown, how it is reached, and the state the reaching acts on.  A re-export
  ;; rather than a wrapper, so that a docstring has exactly one home and cannot
  ;; drift from the definition it describes.
  #:re-export (make-buffer
               buffer?
               buffer-id
               buffer-url
               buffer-title
               buffer-load-state
               buffer-engine
               buffer-variables
               buffer-variable
               set-buffer-variable!
               buffer-visit-cursor
               buffer-page
               buffer-page-url
               make-window
               window?
               window-buffer
               window-focus?
               window-scroll
               window-view
               set-window-view!
               make-frame
               frame-record?
               frame-size
               frame-windows
               frame-focus
               frame-focus-window!
               frame-other-window!
               frame-windmove!
               frame-split-below!
               frame-split-right!
               set-frame-size!
               frame-layout
               frame-mode-line-spans
               frame-mode-line
               define-command
               command?
               command-name
               command-arguments
               command-documentation
               command-interactive-spec
               command-registry?
               command-registry-ref
               command-registry-commands
               command-registry-completions
               command-documentation-findings
               describe-command
               argument-kinds
               argument-kind-prompt
               argument-value-valid?
               make-session
               session?
               session-buffer
               session-window
               session-frame
               session-workspace
               session-open-new-tab-policy
               session-split-buffer
               session-history
               session-buffers
               ;; M3-08: the settings a mode reads.  `session-config' is the
               ;; configuration the session runs and `config-value' resolves one
               ;; row; a mode that reads a row does not need the file or the
               ;; reader, and a row's default is still the table's.
               session-config
               config-value
               session-buffer-for-view
               ;; M3-09: the jobs a session watches.  `session-start-job!' is the
               ;; one writer -- it asks the host and records the id it answered --
               ;; and `jobs' and `job-cancel' are the commands that show and stop.
               ;; Issue #60 adds the read side a mode needs to report the last run
               ;; of a kind: the newest job of that kind and its status, sentence,
               ;; message, reason and start and finish moments.
               session-jobs
               session-start-job!
               jobs
               job-cancel
               job-registry-latest
               job-status
               job-summary
               job-message
               job-reason
               job-started
               job-finished
               ;; M6-07: a site's sitemap read as a job, and the pages the outline
               ;; it writes offers as one prompt.  The file itself is
               ;; `(anansi outline-file)'s and stays internal: what a user runs is
               ;; the command.
               sitemap
               ;; M4-09: the downloads a session watches.  `session-downloads' is the
               ;; registry the host's events fill, and `downloads', `download-cancel',
               ;; `download-open' and `download-reveal' are the commands that show and
               ;; act on a file the browser wrote.
               session-downloads
               downloads
               download-cancel
               download-open
               download-reveal
               ;; M5: the privacy store -- per-origin permission decisions and
               ;; expiring certificate exceptions -- and the six commands that
               ;; ask, list and revoke them.  The model is a value a mode can
               ;; read and test without a session; the session writers save it.
               permission-kinds
               permission-kind?
               permission-durations
               permission-duration?
               permission-verdicts
               permission-verdict?
               url-origin
               permission?
               permission-origin
               permission-kind
               permission-verdict
               permission-duration
               make-privacy-store
               privacy-store?
               permission-entry
               permission-answer!
               permission-entries
               certificate-exception?
               certificate-exception-origin
               certificate-exception-expiry
               certificate-exception-valid?
               certificate-exception-entries
               read-privacy-file
               load-privacy-file
               write-privacy-file!
               privacy-file-version
               default-privacy-file
               session-privacy
               session-privacy-path
               session-permission-grant!
               session-permission-deny!
               session-permission-revoke!
               permission-decision
               permissions
               permission-revoke
               session-certificate-exception-add!
               session-certificate-exception-remove!
               certificate-exceptions
               certificate-exception-add
               certificate-exception-remove
               ;; M5-03: the password manager's engine-neutral model -- a
               ;; credential, a backend, the `pass` adapter and the two page
               ;; scripts -- and the three session commands.  A mode gets the
               ;; model without a socket; the secret is deliberately an accessor
               ;; because the fill script is the one caller that needs it.
               credential?
               credential-origin
               credential-username
               credential-secret
               credential-name
               make-credential
               credential-default-name
               credential-same-origin?
               password-backend?
               password-backend-name
               password-backend-list
               password-backend-save
               make-password-backend
               make-pass-backend
               make-keepassxc-backend
               make-onepassword-backend
               pass-entry-path
               keepassxc-entry-path
               pass-list-output->names
               parse-pass-output
               credential-fill-script
               credential-extract-script
               parse-form-extraction
               session-password-backend
               session-password-fill!
               session-password-save!
               password-fill
               password-save
               password-list
               ;; M5-04: a proxy context as the core's value, and the three
               ;; commands that change or report the focused page's route.  Tor
               ;; is a kind of context, not a global switch: the model is what
               ;; a mode reads, and the commands are what a person runs.
               proxy-kinds
               proxy-context?
               proxy-context-kind
               proxy-context-host
               proxy-context-port
               proxy-context-direct?
               proxy-context-description
               make-proxy-context
               proxy-direct-context
               proxy-tor-context
               proxy-context-arguments
               session-proxy-context
               proxy-tor
               proxy-direct
               proxy-state
               ;; M5-05: clear one origin's cookies, local storage, cache and
               ;; service workers, and say what the engine removed.  An engine
               ;; that cannot clear refuses by name.
               clear-storage
               ;; M6-01: save the focused page as a PDF or a BMP screenshot.  The
               ;; path's suffix chooses the writer; the host writes the file.
               save-page
               ;; M6-01: the engine capability matrix's named refusals.  An engine this build
               ;; cannot drive answers capability-missing, and the sentence is
               ;; the command's refusal.
               devtools
               accessibility-tree
               ;; M7-03: the browser's own page tree -- every tab, its children and
               ;; each pane's buffer -- as a value and as a file a screen reader or a
               ;; test can walk.  The page's content tree is `accessibility-tree'.
               page-tree
               session-page-tree
               ;; M3-08: the command registry a mode file defines its commands
               ;; in.  A mode adds commands through `define-command', and this is
               ;; the registry the session dispatches against.
               session-registry
               session-add-bookmark!
               session-bookmarks
               session-prompt-buffer
               session-input-prompt
               show-input-prompt!
               session-show-prompt!
               session-submit-prompt!
               session-prompt-input!
               session-close-prompt!
               session-prompt-tick!
               history-node
               history-node-id
               history-node-url
               history-node-title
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
               ;; ADR-094: the page's own elements as rows -- element hints
               ;; (`hint', `hint-new-tab'), the page's outline (`jump-heading')
               ;; and the cheat sheet of the grammar in force
               ;; (`describe-bindings').  The scripts, labels and parsers behind
               ;; them stay `(anansi hint)'s and internal: what a user runs is
               ;; the command.
               hint
               hint-new-tab
               jump-heading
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
               tab-move
               tab-pin
               tab-unload
               tab-reopen
               tab-switch
               tab-activate
               tab-group
               tab-group-rename
               tab-rename
               tab-toggle-collapse
               tab-reparent
               tab?
               tab-id
               tab-parent
               tab-frame
               tab-buffer
               tab-title
               tab-load-state
               tab-pinned?
               tab-lifecycle
               tab-name
               tab-collapsed?
               tab-group?
               tab-group-id
               tab-group-parent
               tab-group-name
               tab-group-color
               tab-group-collapsed?
               workspace?
               workspace-tab
               workspace-tab-count
               workspace-group-count
               workspace-groups
               workspace-tabs
               workspace-visible-tabs
               workspace-active-tab
               workspace-tab-depth
               workspace-node-depth
               workspace-tab-of-buffer
               workspace-strip
               workspace-strip-revision
               strip-row?
               strip-row-tab-id
               strip-row-title
               strip-row-active?
               strip-row-pinned?
               strip-row-depth
               strip-row-lifecycle
               strip-row-kind
               strip-row-collapsed?
               strip-row-has-children?
               strip-row-color
               strip-row-group-id
               strip-row-group-name
               strip-row-group-color
               make-prompt
               prompt?
               prompt-title
               prompt-input
               prompt-set-input!
               prompt-limit
               prompt-total
               prompt-selected-index
               prompt-rows
               prompt-selected-row
               prompt-preview
               prompt-add-source!
               prompt-refresh!
               prompt-tick!
               prompt-next!
               prompt-previous!
               prompt-next-page!
               prompt-previous-page!
               prompt-first!
               prompt-last!
               prompt-select!
               prompt-toggle-mark!
               prompt-marks
               prompt-marked?
               prompt-run!
               prompt-close!
               prompt-open?
               make-prompt-row
               prompt-row?
               prompt-row-id
               prompt-row-title
               prompt-row-detail
               prompt-row-attributes
               prompt-row-annotation
               prompt-row-with-annotation
               prompt-row-with-id
               prompt-row-action
               prompt-row-preview
               ;; The completion style and the annotation vocabulary a mode can
               ;; use to build its own prompt rows, re-exported so a mode file
               ;; needs one module and not the two behind it.
               orderless-parse
               orderless-term?
               orderless-term-kind
               orderless-term-text
               orderless-term-negated?
               orderless-match?
               orderless-score
               marginalia-join
               marginalia-truncate
               marginalia-bytes
               marginalia-count
               marginalia-domain
               marginalia-keys
               zoom
               scroll-page-down
               scroll-page-up
               scroll-to-top
               scroll-to-end
               make-find-state
               find-state?
               find-query
               find-match-case?
               find-regex?
               find-matches
               find-active
               find-open?
               find-summary
               switch-engine
               show-start-page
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
               parse-key-sequence
               key-sequence->string
               make-keymap
               keymap?
               keymap-name
               define-key
               define-passthrough
               keymap-ref
               keymap-bindings
               keymap-prefixes
               keymap-passthrough
               key-schemes
               key-scheme
               describe-key
               ;; M3-01: a mode is a value with keys, declarations and two
               ;; callbacks; a registry is where a file defines it; composition
               ;; is how a buffer's keys are decided; and the session owns the
               ;; registry and the two writers that turn a name on and off.
               make-mode
               mode?
               mode-name
               mode-documentation
               mode-keymap
               mode-priority
               mode-events
               mode-capabilities
               ;; M3-08: what a mode compiles for the host.  `intercept' and
               ;; `content' are the rules themselves (or the producer that answers
               ;; them, which is how a mode reads its configuration); the two
               ;; `-rules' readers are what the bundle and a test call.  `hints'
               ;; is the element-hint policy `hint' compiles into its page script
               ;; (ADR-094's update), with its own `-rules' reader.
               mode-intercept
               mode-content
               mode-hints
               mode-intercept-rules
               mode-content-rules
               mode-hint-rules
               make-mode-registry
               mode-registry?
               define-mode
               mode-registry-ref
               mode-registry-modes
               compose-modes
               composition?
               composition-keymap
               composition-conflicts
               describe-modes
               buffer-modes
               session-modes
               session-hooks
               define-hook
               hook-registry-ref
               hook-record?
               hook-name
               hook-documentation
               hook-budget-ms
               hook-strict?
               hook-enabled?
               hook-handlers
               add-hook-handler!
               remove-hook-handler!
               session-keymap
               ;; M3-03: the engine mode a session routes with.  The three
               ;; switches are commands, not API: a scheme or a mode binds
               ;; `insert-mode', `normal-mode' or `passthrough-mode'.
               session-key-mode
               enable-mode
               disable-mode
               describe-mode
               ;; ADR-109: the modes a site turns on.  A rule is a host or a URL
               ;; prefix and the modes it enables there; the rules come from the
               ;; configuration's `auto-rules' row and from `auto-rule-add'.
               ;; `(anansi auto-rule)' owns what a rule is and which rules match
               ;; a page, and stays internal: what a user runs is the command.
               apply-auto-rules!
               apply-configured-auto-rules!
               session-auto-rules
               auto-rule-add
               auto-rule-delete
               list-auto-rules
               ;; The chrome's named shapes: the presets a session offers, the
               ;; switch that applies one now, and the way a mode defines one.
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
               make-ui-preset
               ui-preset?
               ui-preset-name
               ui-preset-documentation
               ui-preset-rows
               define-ui-preset
               ui-preset-ref
               ui-preset-list
               ui-preset-names
               ;; M3-08 (ADR-100): the face vocabulary a mode restyles the
               ;; chrome with -- the registry, the face record and its readers,
               ;; `defface', the appearance transformation and the stylesheet
               ;; renderer.  Re-exported from `(anansi face)' so a mode imports
               ;; one module and no internal one.
               make-face-registry
               face-registry?
               face-registry-faces
               face-registry-ref
               face-registry-add!
               face?
               face-name
               face-documentation
               face-class
               face-light
               face-dark
               face-attributes
               face-names
               face-themes
               face-attributes?
               defface
               define-default-faces!
               apply-appearance!
               faces-css
               face-css
               describe-face-text
               list-faces-text
               ;; M3-08 (ADR-100): the compiled policy bundle as the core's value
               ;; -- its sections, its wire shape, its diff and its report -- so a
               ;; mode or a test reads a bundle through the documented surface.
               policy-version policy-forwarded-events policy-declared-capabilities
               make-policy policy? policy-keys policy-events policy-prompt
               policy-intercept policy-chrome policy-content policy-capabilities
               policy-downloads policy-sections policy-section policy->alist
               policy-diff policy-changed? policy-report
               ;; ADR-103: the ad-block filter-list compiler's vocabulary.  A
               ;; mode compiles lists into intercept and content rules through
               ;; (anansi api), and its accessors report what was enforced and
               ;; what was skipped by name.
               adblock-compile adblock-compilation?
               adblock-block-hosts adblock-allow-hosts adblock-hide-selectors
               adblock-skipped adblock-intercept-rules adblock-content-rules))

;; The version of the checkout, written once for the core.
;;
;; The host reads its version from `Cargo.toml', in the `[workspace.package]'
;; table.  The number is not derived at run time -- the core is read from source
;; and must answer without a Rust toolchain nearby -- so it is stated here and a
;; test compares the two.  A bump that moves one copy and not the other fails
;; the suite instead of shipping two answers to "what am I?".

;;   M5-01 and M5-02  the engine-neutral privacy policy: the permission and
;;          certificate records, the origin canonicaliser, the store readers and
;;          writers, the digest-checked file, and the session's six commands.
;;          The engine adapter bridge is not part of this surface yet.
;;   M5-04   the proxy contexts: a value the core owns (direct, HTTP, HTTPS,
;;          SOCKS5 or Tor at a validated endpoint), the protocol spelling that
;;          resolves Tor to a SOCKS5 endpoint, and three commands.  The engine
;;          decides whether it can give a view its own request context; the
;;          Chromium adapter reports the gap honestly instead of pretending.
;;   M5-03   the password manager's engine-neutral half: the credential and
;;          backend records, the pass, KeePassXC and 1Password adapters, the
;;          fill and extraction scripts, and the session's three password
;;          commands.  The CEF page run is not part of this surface yet.
;;   M5-05   clearing one origin's site data: the command, the engine's four
;;          counts, and the sentence a person reads.  Download safety is a rule
;;          in `(anansi download)', not a new public name.
;;   M6-01   the first Chromium page slice, finished: a packaged find content
;;          script, a request context and proxy per view, request rules applied in
;;          the resource handler, a per-site clear with four counts, the decoded
;;          blocklist bundle on the wire, and a checked Tor exit (`maak tor-exit').
;;   M6-03   the engine's version, probed before its library is loaded: the host
;;          reports the pin, the floor and the discovered version in `--doctor'.
;;          The core itself reads no version; the report belongs to the host.
;;   M6-05   the content path and the two reading modes: the host applies the
;;          bundle's sheets and document-end scripts after a load and when a
;;          bundle changes, refusing document-start by name; reader and small-web
;;          are shipped modes with their own sheets and toggle keys.  The same
;;          slice adds `context-menu': a right click's event opens the command's
;;          prompt, `M-x context-menu' opens it from the keyboard, and the click
;;          point adds a link row and a selected-text row when the page has them.
;;   ad blocking (ADR-103)  the filter-list compiler's vocabulary: `adblock-compile'
;;          with its accessors and the two rule builders are re-exported here so
;;          the adblock mode, and any mode compiling a standard list, imports
;;          only `(anansi api)'.
;;   M6-07   a site's sitemap as one command.  `sitemap' names the outline file
;;          `(anansi outline-file)' derives for the focused page, starts the
;;          host's `crawl' job with `sitemap-first', and offers the pages the
;;          outline the child writes lists -- so a site whose sitemap is read
;;          costs the core one file and no fetched page.  The reading is the
;;          child's and the file is `(anansi outline-file)'s; the surface gains
;;          the command and nothing else.

(define %version
  "1.1.48")

(define (anansi-version)
  "Return the version of this checkout as a string.

The result is a semantic version, @code{\"MAJOR.MINOR.PATCH\"}, such as
@code{\"0.10.0\"}.  It names the tree the running core was read from and it is
the string the host reports, so a user filing a report and a developer reading
the checkout are talking about one thing.

@example
(anansi-version)
@result{} \"0.22.0\"
@end example"
  %version)
