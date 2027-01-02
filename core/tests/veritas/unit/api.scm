;; anansi -- the core's public surface, spec for `(anansi api)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec of the one module user code is allowed to import.
;;
;; Four properties, of which the last two are gates.  The module publishes the
;; version as a procedure; the version has the shape of a release; the version
;; equals the one the workspace names in `Cargo.toml'; and the export list is
;; exactly the one the tasks promised, so an accidental addition to the public
;; surface fails here rather than shipping (README.md, invariant 10).
;;
;; M0-07 is the task that widened the surface to the buffer and window records,
;; the command registry, and the session with its two commands; M1-02 widened it
;; again, deliberately and by name, with the interactive spec, completion,
;; `describe-command', the docs gate's findings and `call-interactively'; M1-03
;; added the chord grammar, the keymaps, the two schemes and `describe-key'; M1-01
;; moved the engine view handle from the buffer to the window and added the frame,
;; its layout procedures and the three commands that split a pane and move focus;
;; M1-04 added the `reload' and `stop' navigation commands; M1-07 added the crash
;; page and `restart'; M1-08 added the visit tree and the three commands that walk
;; it -- `back', `forward' and `visit-tree' -- with the four visit readers a mode
;; may use; M1-09 added the tab forest, its strip rows and the six tab commands;
;; M2-01 added the prompt buffer, its rows, sources, selection and action runner;
;; M2-04 added the page search as a value a mode reads, with the sentence a
;; search amounts to.
;; The expected list below is therefore what those tasks promise and nothing more --
;; the four gates of M0-01 are unchanged, and the fourth one is what makes
;; "widen it on purpose" a rule instead of a hope.
;;
;; The expected version is never written in this file.  The drift gate reads
;; `Cargo.toml' -- the suite runs with the repository root as the working
;; directory -- and compares what the two say, so a version bump changes the
;; test by changing the tree.  When the file, the table or the key is missing,
;; the gate reports a failure with a sentence saying which of them is gone: a
;; drift test that cannot see what it compares against must not pass.

(define-module (veritas unit api)
  #:use-module (veritas veritas)
  #:use-module (anansi api)
  #:use-module (ice-9 regex)
  #:use-module (ice-9 rdelim)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:export (spec))

;; The file the host takes its version from, relative to the repository root.
(define %cargo-file
  "Cargo.toml")

;; A table header: `[name]'.  A `[[name]]' array of tables is not a table this
;; module reads, so the name is not allowed to contain a bracket.
(define %table-header-regexp
  (make-regexp "^\\[([^][]*)\\]"))

;; The key the workspace's own version is written as.
(define %version-line-regexp
  (make-regexp "^version[ \t]*=[ \t]*\"([^\"]*)\""))

;; The shape of a release: three numeric components, nothing else.  The version
;; is read as the workspace's, so a pre-release suffix would have to be added
;; here as well, deliberately.
(define %release-regexp
  (make-regexp "^[0-9]+\\.[0-9]+\\.[0-9]+$"))

;; The names in NAMES, sorted by the comparison the interface is sorted with.
;; Sorting is what lets a test compare an export list as a list: the order an
;; interface is walked in is not part of any contract, and a failure should name
;; the set, not the walk.
(define (sorted-list names)
  (sort (list-copy names)
        (lambda (left right)
          (string<? (symbol->string left)
                    (symbol->string right)))))

(define (sorted-names module)
  "Return every name the public interface of @var{module} exports, sorted.

Sorting is what lets a test compare the export list as a list: the order an
interface is walked in is not part of any contract, and a failure should name
the set, not the walk."
  (sorted-list (module-map (lambda (name variable)
                             name)
                           (module-public-interface module))))

;; What M0-07, M1-01, M1-02 and M1-03 say the surface is, grouped the way the
;; module's own commentary groups it.  The list is written in the order a reader
;; thinks about it and sorted before it is compared, because the comparison is
;; about the *set* of names and a test that also pinned the order would fail on a
;; reordering that promises nothing.
(define %expected-exports
  '(
    ;; M0-01: the version of the checkout.
    anansi-version
    ;; M0-07: what is being shown; M1-01 moved the engine view out of the buffer
    ;; and onto the window, because one buffer may be shown in several panes.
    make-buffer buffer? buffer-id buffer-url buffer-title buffer-load-state
    buffer-engine buffer-variables buffer-visit-cursor buffer-page buffer-page-url
    make-window window? window-buffer window-focus? window-scroll
    window-view set-window-view!
    ;; M1-01: the layout -- the frame, the windows it arranges, its focus, its
    ;; two splits, its rectangles and the mode line of one pane, as text and as
    ;; the row of spans a window draws (ADR-051).
    make-frame frame-record? frame-size frame-windows frame-focus frame-focus-window!
    frame-other-window! frame-windmove! frame-split-below! frame-split-right!
    set-frame-size!
    frame-layout frame-mode-line frame-mode-line-spans
    ;; M0-07: how a user-visible behaviour is named, described and reached.
    define-command command? command-name command-arguments command-documentation
    command-registry? command-registry-ref command-registry-commands
    ;; M1-02: what a command asks a user for, how M-x completes and describes it,
    ;; the docs gate's findings, and the kinds a question can be.
    command-interactive-spec command-registry-completions
    command-documentation-findings describe-command
    argument-kinds argument-kind-prompt argument-value-valid?
    ;; M0-07: the state those commands act on, and the two commands M0 has;
    ;; M1-02: the M-x verb that asks for their arguments first; M1-01: the frame
    ;; the session lays out, the three layout commands and the resize.
    make-session session? session-buffer session-window session-frame
    session-workspace session-open-new-tab-policy session-split-buffer
    session-command session-dispatch call-interactively open-url open-url-new-buffer
    open-location switch-buffer switch-buffer-here buffer-activate
    history-search history-list history-list-rows
    bookmark-jump execute-extended-command consult consult-open
    consult-search insert-char insert-emoji context-menu
    hint hint-new-tab jump-heading describe-bindings
    reload stop restart back
    forward visit-tree tab-new new-tab tab-close tab-next tab-previous tab-move tab-pin
    tab-unload tab-reopen tab-switch tab-activate tab-group tab-group-rename tab-rename
    tab-toggle-collapse tab-reparent
    zoom scroll-page-down scroll-page-up scroll-to-top scroll-to-end
    switch-engine
    quit-session show-start-page
    ;; M1-09: the tab forest as a mode reads it -- the tab, the workspace, the
    ;; strip rows and the seven commands above.  M1-10 adds the lifecycle a mode
    ;; reads; M2-08 adds the tree readers, the group fields of a strip row and the
    ;; six tree commands; the mutators stay internal, because a tab is changed by
    ;; a command.
    tab? tab-id tab-parent tab-frame tab-buffer tab-title tab-load-state tab-pinned?
    tab-lifecycle tab-name tab-collapsed? tab-group? tab-group-id tab-group-parent
    tab-group-name tab-group-color tab-group-collapsed?
    workspace? workspace-tab workspace-tab-count workspace-group-count workspace-groups
    workspace-tabs workspace-visible-tabs workspace-active-tab workspace-tab-depth
    workspace-node-depth workspace-tab-of-buffer workspace-strip
    workspace-strip-revision
    strip-row? strip-row-tab-id strip-row-title strip-row-active? strip-row-pinned?
    strip-row-depth strip-row-lifecycle strip-row-kind strip-row-collapsed?
    strip-row-has-children? strip-row-color strip-row-group-id strip-row-group-name
    strip-row-group-color
    ;; M2-01: the prompt buffer a mode fills and a command edits -- its rows,
    ;; input, selection, marks, previews, named sources and action runner.  A
    ;; session keeps at most one open and publishes it; opening one from a
    ;; command and connecting interactive invocation is M2-03.
    make-prompt prompt? prompt-title prompt-input prompt-set-input! prompt-limit
    prompt-total prompt-selected-index prompt-rows prompt-selected-row prompt-preview
    prompt-add-source! prompt-refresh! prompt-tick! prompt-next! prompt-previous!
    prompt-next-page! prompt-previous-page! prompt-first! prompt-last!
    prompt-select! prompt-toggle-mark! prompt-marks prompt-marked? prompt-run!
    prompt-close! prompt-open?
    make-prompt-row prompt-row? prompt-row-id prompt-row-title prompt-row-detail
    prompt-row-attributes prompt-row-annotation prompt-row-with-annotation
    prompt-row-with-id prompt-row-action prompt-row-preview
    ;; The completion stack a mode can build with: orderless matching and the
    ;; marginalia vocabulary.
    orderless-parse orderless-term? orderless-term-kind orderless-term-text
    orderless-term-negated? orderless-match? orderless-score
    marginalia-join marginalia-truncate marginalia-bytes marginalia-count
    marginalia-domain marginalia-keys
    ;; M1-08: the visit tree every buffer holds a cursor into, and the four
    ;; readers a mode may use.  The s-expression stays internal until M4-02
    ;; writes it to a file.
    session-history session-buffers session-add-bookmark! session-bookmarks
    session-prompt-buffer session-show-prompt! session-submit-prompt!
    ;; M3-07: a single-line prompt is the session's, and this is the command half
    ;; of `C-x C-e`: it shows the question and runs the action its Return carries.
    session-input-prompt show-input-prompt!
    session-prompt-input! session-close-prompt! session-prompt-tick!
    ;; M2-04: the page search as a value a mode reads -- what was searched for,
    ;; with which options, and what the engine counted -- and the one sentence the
    ;; echo area shows for it.  The five commands that run a search are reached
    ;; through the registry, and the buffer's writer stays internal.
    make-find-state find-state? find-query find-match-case? find-regex?
    find-matches find-active find-open? find-summary
    history-node history-node-id history-node-url history-node-title
    split-window-below split-window-right new-buffer other-window
    windmove-left windmove-right windmove-up windmove-down resize-frame!
    ;; M1-03: the keyboard -- the chord grammar, the keymaps, the two schemes,
    ;; the read side a report needs, and C-h k.
    parse-key-sequence key-sequence->string make-keymap keymap? keymap-name
    define-key define-passthrough keymap-ref keymap-bindings keymap-prefixes
    keymap-passthrough key-schemes key-scheme describe-key
    ;; M3-01: a mode is a value with keys, declarations and two callbacks; a
    ;; registry is where a file defines it; composition is how a buffer's keys
    ;; are decided; and the session owns the registry, the two writers that turn
    ;; a name on and off, and the command that describes what is on.
    make-mode mode? mode-name mode-documentation mode-keymap mode-priority
    mode-events mode-capabilities
    ;; M3-08: what a mode compiles for the host -- its intercept and content
    ;; rules, or the producers that answer them -- and the two readers that
    ;; resolve either.  With these a mode file is a file and nothing else: no
    ;; core change is needed to add a rule the host applies.
    mode-intercept mode-content mode-hints
    mode-intercept-rules mode-content-rules mode-hint-rules
    make-mode-registry mode-registry? define-mode mode-registry-ref
    mode-registry-modes
    compose-modes composition? composition-keymap composition-conflicts
    describe-modes
    buffer-modes session-modes session-keymap session-key-mode
    enable-mode disable-mode describe-mode
    ;; ADR-109: the modes a site turns on -- the rules in force, the procedure
    ;; that arms a buffer, and the three commands a person runs.
    session-auto-rules apply-auto-rules! apply-configured-auto-rules!
    auto-rule-add auto-rule-delete list-auto-rules
    ;; The chrome's named shapes: the session's preset registry, the `ui-preset'
    ;; command and the switch behind it, and the preset record a mode defines one
    ;; with.
    session-ui-presets ui-preset ui-preset-apply!
    enable-frosted-glass disable-frosted-glass toggle-frosted-glass
    set-blur set-chrome-opacity set-ui-scale set-accent-color toggle-which-key set-theme
    make-ui-preset ui-preset? ui-preset-name ui-preset-documentation ui-preset-rows
    define-ui-preset ui-preset-ref ui-preset-list ui-preset-names
    ;; M3-08: the buffer's one-variable writer and reader, where a mode keeps its
    ;; per-buffer state, and the session's configuration, which is what a mode
    ;; reads a row from.
    buffer-variable set-buffer-variable! session-config config-value
    session-buffer-for-view session-registry
    ;; M3-09: the jobs a session watches -- the writer that asks the host for one,
    ;; the registry it lands in, and the two commands that show and stop them.
    session-jobs session-start-job! jobs job-cancel
    job-registry-latest job-status job-summary job-message job-reason
    job-started job-finished
    ;; M6-07: the focused site's sitemap read as a job, and the pages the outline
    ;; it writes offers as one prompt.  The outline file itself stays internal.
    sitemap
    ;; M4-09: the downloads a session watches -- the registry the host's events
    ;; fill, and the four commands that show a file and act on one.
    session-downloads downloads download-cancel download-open download-reveal
    ;; M5: the privacy store and the six commands that ask, list and revoke a
    ;; decision or a certificate exception.  A mode gets the whole model: the
    ;; permission record, the certificate record and the file reader and writer.
    permission-kinds permission-kind? permission-durations permission-duration?
    permission-verdicts permission-verdict? url-origin permission?
    permission-origin permission-kind permission-verdict permission-duration
    make-privacy-store privacy-store? permission-entry permission-answer!
    permission-entries certificate-exception? certificate-exception-origin
    certificate-exception-expiry certificate-exception-valid?
    certificate-exception-entries read-privacy-file load-privacy-file
    write-privacy-file! privacy-file-version default-privacy-file
    session-privacy session-privacy-path session-permission-grant!
    session-permission-deny! session-permission-revoke!
    permission-decision permissions permission-revoke
    devtools accessibility-tree
    ;; M7-03: the browser's own page tree as a value and as a file, beside the
    ;; page's content tree the engine exports.
    page-tree session-page-tree
    session-certificate-exception-add! session-certificate-exception-remove!
    certificate-exceptions certificate-exception-add
    certificate-exception-remove
    ;; M5-03: the password manager's model and its three commands.  A mode gets
    ;; the credential record, the backend protocol, the pass, KeePassXC and
    ;; 1Password adapters, and the two page scripts, so autofill is not a private
    ;; session trick.
    credential? credential-origin credential-username credential-secret
    credential-name make-credential credential-default-name
    credential-same-origin? password-backend? password-backend-name
    password-backend-list password-backend-save make-password-backend
    make-pass-backend make-keepassxc-backend make-onepassword-backend
    pass-entry-path keepassxc-entry-path
    pass-list-output->names parse-pass-output
    credential-fill-script credential-extract-script parse-form-extraction
    session-password-backend session-password-fill! session-password-save!
    password-fill password-save password-list
    ;; M5-04: a proxy context as the core's value and the three commands that
    ;; change or report a page's network route.  Tor is a kind of context, not a
    ;; global switch; an engine that cannot give a view its own request context
    ;; refuses by name.
    proxy-kinds proxy-context? proxy-context-kind proxy-context-host
    proxy-context-port proxy-context-direct? proxy-context-description
    make-proxy-context proxy-direct-context proxy-tor-context
    proxy-context-arguments session-proxy-context
    proxy-tor proxy-direct proxy-state clear-storage save-page
    ;; M3-02: a hook is a value a mode defines -- ordered handlers, a per-second
    ;; budget and strict mode -- the session owns its registry, and the two
    ;; writers add and remove a handler.  Dispatching stays internal: events run
    ;; hooks, and a user who could dispatch one could run another mode's handlers.
    define-hook hook-registry-ref hook-record? hook-name hook-documentation
    hook-budget-ms hook-strict?
    hook-enabled? hook-handlers add-hook-handler! remove-hook-handler!
    session-hooks
    ;; M3-08 (ADR-100): the face and policy vocabularies, re-exported from
    ;; (anansi face) and (anansi policy) so a mode imports only (anansi api).
    make-face-registry face-registry? face-registry-faces face-registry-ref
    face-registry-add! face? face-name face-documentation face-class
    face-light face-dark face-attributes face-names face-themes
    face-attributes? defface define-default-faces! apply-appearance!
    faces-css face-css describe-face-text list-faces-text
    policy-version policy-forwarded-events policy-declared-capabilities
    make-policy policy? policy-keys policy-events policy-prompt
    policy-intercept policy-chrome policy-content policy-capabilities
    policy-downloads policy-sections policy-section policy->alist
    policy-diff policy-changed? policy-report
    ;; ADR-103: the ad-block filter-list compiler's vocabulary, re-exported from
    ;; (anansi adblock) so a mode compiles standard lists through (anansi api).
    adblock-compile adblock-compilation? adblock-block-hosts adblock-allow-hosts
    adblock-hide-selectors adblock-skipped adblock-intercept-rules
    adblock-content-rules))

(define (core-module)
  "Return the module @code{(anansi api)}, or @code{#f} when it does not load."
  (catch #t
         (lambda () (resolve-module '(anansi api)))
         (lambda (key . arguments) #f)))

(define (published-names)
  "Return the names @code{(anansi api)} exports, or @code{#f} when it does not load."
  (let ((module (core-module)))
    (and module
      (module-public-interface module)
      (sorted-names module))))

(define (published-version)
  "Return what @code{(anansi api)} publishes as @code{anansi-version}.

The binding is taken at run time instead of from this file's import.  The core
is a declarative module, so the compiler may inline the imported procedure and
its constant, and a cached compiled copy of this spec would then keep answering
with the version the tree had when it was compiled.  In a drift gate a stale
answer is a wrong answer, so the value is looked up afresh."
  (let* ((module (core-module))
         (names (and module (published-names))))
    (and names
      (memq 'anansi-version names)
      (module-ref module 'anansi-version))))

(define (reported-version)
  "Return the version the published procedure answers, or @code{#f} if it cannot."
  (let ((version (published-version)))
    (and (procedure? version)
      (version))))

(define (table-name line)
  "Return the name in @var{line} when it opens a table, or @code{#f}."
  (let ((match (regexp-exec %table-header-regexp line)))
    (and match (match:substring match 1))))

(define (version-key line)
  "Return the version in @var{line} when it is a @code{version} key, or @code{#f}."
  (let ((match (regexp-exec %version-line-regexp line)))
    (and match (match:substring match 1))))

(define (all-lines port)
  "Return every line @var{port} holds, in order."
  (let loop ((line (read-line port)) (lines '()))
    (if (eof-object? line)
      (reverse lines)
      (loop (read-line port) (cons line lines)))))

(define (after-table lines name)
  "Return @var{lines} from the header of table @var{name} on, or the empty list."
  (cond
    [(null? lines) '()]
    [(equal? name (table-name (car lines))) (cdr lines)]
    [else (after-table (cdr lines) name)]))

(define (until-table lines)
  "Return @var{lines} up to the next table header."
  (cond
    [(null? lines) '()]
    [(table-name (car lines)) '()]
    [else (cons (car lines) (until-table (cdr lines)))]))

(define (first-version-key lines)
  "Return the version in the first of @var{lines} that is a @code{version} key."
  (if (null? lines)
    #f
    (or (version-key (car lines))
      (first-version-key (cdr lines)))))

(define (workspace-version-in port)
  "Return the version key of the @code{[workspace.package]} table @var{port} reads.

The table is found by its header and left at the next one, so a version key in
any other table -- a dependency's pin, a crate's own -- is passed over."
  (first-version-key
   (until-table (after-table (all-lines port) "workspace.package"))))

(define (cargo-workspace-version)
  "Return the version named in the repository's @code{Cargo.toml}.

The version is the first @code{version = \"...\"} key inside the
@code{[workspace.package]} table.  @code{#f} means there is nothing to compare
the core against: the file is not there, it has no such table, or the table has
no such key."
  (and (file-exists? %cargo-file)
    (call-with-input-file %cargo-file workspace-version-in)))

;; The package's @code{(version "...")} in guix.scm.  The package is the only
;; sexp that names a version there, and `scripts/release.scm check' reads the
;; same form, so the gate and the release task cannot disagree about which copy
;; is the package's.
(define %guix-file
  "guix.scm")

(define %guix-version-regexp
  (make-regexp "\\(version \"([^\"]*)\"\\)"))

(define (guix-package-version)
  "Return the version @code{guix.scm}'s package names, or @code{#f}."
  (and (file-exists? %guix-file)
    (let* ((text (call-with-input-file %guix-file get-string-all))
           (match (regexp-exec %guix-version-regexp text)))
      (and match (match:substring match 1)))))

;; The package's @code{version = "..."} in default.nix.  `maak nix-package'
;; compares the built launcher's @code{--version} with it, and
;; `scripts/release.scm check' reads the same line, so a bump that forgot the
;; Nix copy is a red gate here before it is a release task refusal.
(define %nix-file
  "default.nix")

(define %nix-version-regexp
  (make-regexp "version[ \t]*=[ \t]*\"([^\"]*)\";"))

(define (nix-package-version)
  "Return the version @code{default.nix}'s package names, or @code{#f}."
  (and (file-exists? %nix-file)
    (let* ((text (call-with-input-file %nix-file get-string-all))
           (match (regexp-exec %nix-version-regexp text)))
      (and match (match:substring match 1)))))

(define api-suite
  (suite "the core's public surface"
    (test "the module publishes the version as a procedure"
      (let ((module (core-module))
            (names (published-names)))
        (assert-true (and module #t)
          #:name "(anansi api) resolves to a module")
        (assert-true (and names (memq 'anansi-version names) #t)
          #:name "anansi-version is exported")
        (assert-equal #:expect #t
          #:got (procedure? anansi-version)
          #:name "anansi-version is a procedure, not a string")))
    (test "the version has the shape of a release"
      (assert-matches #:pattern %release-regexp
        #:got (reported-version)
        #:name "the version is MAJOR.MINOR.PATCH, three numbers"))
    (test "the version is the one the workspace names"
      (let ((workspace-version (cargo-workspace-version)))
        (assert-true (and workspace-version #t)
          #:name
          "Cargo.toml names a version in [workspace.package]")
        (assert-equal #:expect workspace-version
          #:got (reported-version)
          #:name
          "the core reports what the workspace names")))
    (test "the version is the one the Guix package names"
      ;; `scripts/release.scm check' reads the same three copies; a bump that
      ;; forgot guix.scm is a red gate here before it is a release task refusal.
      (let ((workspace-version (cargo-workspace-version))
            (package-version (guix-package-version)))
        (assert-true (and package-version #t)
          #:name "guix.scm names a package version")
        (assert-equal #:expect workspace-version
          #:got package-version
          #:name "the Guix package names what the workspace names")))
    (test "the version is the one the Nix package names"
      ;; `scripts/release.scm check' reads this copy too: a bump that forgot
      ;; default.nix would be a Nix package that refuses its own launcher.
      (let ((workspace-version (cargo-workspace-version))
            (package-version (nix-package-version)))
        (assert-true (and package-version #t)
          #:name "default.nix names a package version")
        (assert-equal #:expect workspace-version
          #:got package-version
          #:name "the Nix package names what the workspace names")))
    (test "the module exports exactly what the tasks promise"
      (let ((names (published-names)))
        (assert-length #:expect (length %expected-exports)
          #:got names
          #:name "the module exports the number of names the milestones promise")
        (assert-equal #:expect (sorted-list %expected-exports)
          #:got names
          #:name "and they are exactly those names, with nothing added quietly")))))

(define (spec)
  (veritas-run api-suite))
