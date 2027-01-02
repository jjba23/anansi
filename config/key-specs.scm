;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The configuration inventory: one row per setting (README.md, the configuration;
;; task M3-04).
;;
;; A key-spec is the *single* place a setting's name, type, default, choices,
;; bounds and documentation live.  The core's config module validates a user's
;; file against these rows, `--dump-default-config' writes its starter file from
;; them, and `--print-config' resolves through them.  Adding a setting edits this
;; file and the prose that documents it; there is no second default to update.
;;
;; The records are deliberately plain data: a name, one of four types, a default
;; and the documentation.  The config module owns the semantics of each type, so
;; a row cannot invent a validation rule the rest of the tree does not know.

(define-module (config key-specs)
  #:declarative? #t
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-9)
  #:export (make-key-spec
            key-spec?
            key-spec-name
            key-spec-type
            key-spec-default
            key-spec-choices
            key-spec-minimum
            key-spec-maximum
            key-spec-documentation
            key-specs
            key-spec-ref))

(define-record-type <key-spec>
  (%make-key-spec name type default choices minimum maximum documentation)
  key-spec?
  (name key-spec-name)
  (type key-spec-type)
  (default key-spec-default)
  (choices key-spec-choices)
  (minimum key-spec-minimum)
  (maximum key-spec-maximum)
  (documentation key-spec-documentation))

(define* (make-key-spec #:key name type default (choices '()) (minimum #f)
                        (maximum #f) (documentation ""))
  "Return one configuration row: NAME, TYPE, DEFAULT and DOCUMENTATION.

TYPE is @code{closed-set} (CHOICES are its symbols), @code{integer} (with
optional MINIMUM and MAXIMUM), @code{duration} (whole seconds or @code{off}),
@code{boolean}, @code{string} (any text, including the empty one) or
@code{string-list} (a list of names, strings or symbols, kept as strings).  The
config module is what interprets these values; a row only states them."
  (unless (symbol? name)
    (error "a key-spec's name is a symbol, not ~s" name))
  (unless (memq type '(closed-set integer duration boolean string string-list))
    (error
     (string-append
      "a key-spec's type is closed-set, integer, duration, boolean, string or "
      "string-list, not ~s")
     type))
  (when (eq? type 'closed-set)
    (unless (and (list? choices) (pair? choices) (every symbol? choices))
      (error "a closed-set key-spec needs a non-empty list of symbols, not ~s"
             choices)))
  (when (eq? type 'closed-set)
    (unless (memq default choices)
      (error "a closed-set key-spec's default is one of its choices, not ~s"
             default)))
  (when (eq? type 'integer)
    (unless (integer? default)
      (error "an integer key-spec's default is an integer, not ~s" default))
    (when (and minimum (not (integer? minimum)))
      (error "a key-spec's minimum is an integer or #f, not ~s" minimum))
    (when (and maximum (not (integer? maximum)))
      (error "a key-spec's maximum is an integer or #f, not ~s" maximum))
    (when (and minimum (> minimum default))
      (error "an integer key-spec's default is at least its minimum, not ~s"
             default))
    (when (and maximum (< maximum default))
      (error "an integer key-spec's default is at most its maximum, not ~s"
             default))
    (when (and minimum maximum (> minimum maximum))
      (error "a key-spec's minimum is at most its maximum, not ~s..~s"
             minimum maximum)))
  (when (eq? type 'duration)
    (unless (or (eq? default 'off)
              (and (integer? default) (>= default 0)))
      (error "a duration key-spec's default is whole seconds or off, not ~s"
             default)))
  (when (eq? type 'boolean)
    (unless (boolean? default)
      (error "a boolean key-spec's default is #t or #f, not ~s" default)))
  (when (eq? type 'string)
    (unless (string? default)
      (error "a string key-spec's default is a string, not ~s" default)))
  (when (eq? type 'string-list)
    (unless (and (list? default) (every string? default))
      (error "a string-list key-spec's default is a list of strings, not ~s"
             default)))
  (%make-key-spec name type default choices minimum maximum documentation))

;; The inventory.  The tab rows are here before the vertical strip is drawn
;; (M2-09): a setting in the table is what the config file can already carry,
;; and the layout that reads it arrives with its own task.
(define key-specs
  (list
   (make-key-spec
    #:name 'key-scheme
    #:type 'closed-set
    #:default 'emacs
    #:choices '(emacs cua vi)
    #:documentation
    "The key scheme the core compiles: emacs, cua or vi.")
   (make-key-spec
    #:name 'which-key
    #:type 'boolean
    #:default #t
    #:documentation
    "Show the keys under a half-typed prefix after a pause: #t or #f.")
   (make-key-spec
    #:name 'which-key-delay
    #:type 'integer
    #:default 600
    #:minimum 0
    #:maximum 5000
    #:documentation
    "Milliseconds a prefix waits before which-key shows its keys, from 0 through 5000.")
   ;; The which-key panel's three drawing caps (ADR-098).  They are the core's
   ;; presentation of the grammar: `keymap-snapshot' carries them to the host
   ;; and the window draws within them, so a mode or a theme can widen the
   ;; panel without a rebuild.
   (make-key-spec
    #:name 'which-key-max-chars
    #:type 'integer
    #:default 72
    #:minimum 8
    #:maximum 200
    #:documentation
    "The most characters a which-key row may ask for before it wraps, from 8 through 200.")
   (make-key-spec
    #:name 'which-key-max-rows
    #:type 'integer
    #:default 12
    #:minimum 1
    #:maximum 64
    #:documentation
    "The most choices the which-key panel draws before it counts the rest, from 1 through 64.")
   (make-key-spec
    #:name 'which-key-max-lines
    #:type 'integer
    #:default 14
    #:minimum 1
    #:maximum 64
    #:documentation
    "The most lines the which-key panel may draw, wrapped rows included, from 1 through 64.")
   (make-key-spec
    #:name 'tab-unload-idle
    #:type 'duration
    #:default 1800
    #:documentation
    "Seconds a hidden tab stays live before the idle policy unloads it; off keeps every tab.")
   (make-key-spec
    #:name 'tab-close-subtree-confirm
    #:type 'boolean
    #:default #f
    #:documentation
    "Ask before closing a branch with descendants: tab-close and strip close prompt.")
   (make-key-spec
    #:name 'open-new-tab-policy
    #:type 'closed-set
    #:default 'child
    #:choices '(child sibling window)
    #:documentation
    "Where a page's new-tab request puts the tab: child, sibling or window.")
   ;; What a split gives the new pane.  `same` is Emacs's `C-x 2`: both panes
   ;; show the focused pane's buffer.  `independent` gives the new pane its own
   ;; buffer -- the same page cloned into a fresh buffer id -- so navigating one
   ;; pane never moves the other.
   (make-key-spec
    #:name 'split-buffer
    #:type 'closed-set
    #:default 'same
    #:choices '(same independent)
    #:documentation
    "What a split gives its new pane: the same buffer or an independent copy.")
   ;; M6-01's neighbour: which search engine `open' sends plain text to.  The
   ;; command classifies text the same way whatever this row says -- a URL is
   ;; opened, a sentence is searched -- and the row only chooses the endpoint the
   ;; search goes to, so a person who prefers another engine is not a person who
   ;; pastes URLs by hand.
   (make-key-spec
    #:name 'search-engine
    #:type 'closed-set
    #:default 'duckduckgo
    #:choices '(duckduckgo startpage wikipedia google)
    #:documentation
    "The search engine `open' sends plain text to: duckduckgo, startpage, wikipedia or google.")
   (make-key-spec
    #:name 'search-engine-url
    #:type 'string
    #:default ""
    #:documentation
    (string-append
     "A custom search URL template with %s where the encoded query goes; empty "
     "uses the search-engine preset."))
   (make-key-spec
    #:name 'strip-position
    #:type 'closed-set
    #:default 'horizontal
    #:choices '(horizontal left right off)
    #:documentation
    "Where the tab strip is drawn: horizontal, left, right or off.")
   (make-key-spec
    #:name 'strip-width
    #:type 'integer
    #:default 20
    #:minimum 10
    #:maximum 60
    #:documentation
    "The vertical strip's width in columns, from 10 through 60.")
   ;; The tab strip's drawing constants (ADR-098): the title's truncation
   ;; width and the close mark's glyph.  The core compiles both into
   ;; `chrome.layout' so a mode or a theme names them rather than a Rust
   ;; constant in the window.
   (make-key-spec
    #:name 'strip-title-max-chars
    #:type 'integer
    #:default 32
    #:minimum 8
    #:maximum 200
    #:documentation
    "The most characters a tab title asks for before it is ellipsized, from 8 through 200.")
   (make-key-spec
    #:name 'strip-close-glyph
    #:type 'string
    #:default "×"
    #:documentation
    "The glyph the tab close mark draws; the empty string draws no mark.")
   ;; The pointer's history buttons (ADR-113): each one can be placed
   ;; independently at either end of the tab strip, the mode line or the echo
   ;; area, or left off.  The host draws the button and the click reaches the
   ;; core as the same `back` or `forward` command the keyboard runs.
   (make-key-spec
    #:name 'back-button
    #:type 'closed-set
    #:default 'off
    #:choices '(off strip-start strip-end mode-line-start mode-line-end
                    echo-start echo-end)
    #:documentation
    "Where the clickable back button is drawn: off, strip-start, strip-end, mode-line-start, mode-line-end, echo-start or echo-end.")
   (make-key-spec
    #:name 'forward-button
    #:type 'closed-set
    #:default 'off
    #:choices '(off strip-start strip-end mode-line-start mode-line-end
                    echo-start echo-end)
    #:documentation
    "Where the clickable forward button is drawn: off, strip-start, strip-end, mode-line-start, mode-line-end, echo-start or echo-end.")
   ;; The new-tab page's content (ADR-104): the heading and message a person reads,
   ;; the quick links (each written "Label = URL" and kept only for an http or https
   ;; address), and whether the keyboard cheat sheet is shown.  The core renders
   ;; these into the SXML start page; an empty message hides the lede.
   (make-key-spec
    #:name 'start-page-heading
    #:type 'string
    #:default "anansi"
    #:documentation
    "The heading and title of the start page; empty falls back to anansi.")
   (make-key-spec
    #:name 'start-page-message
    #:type 'string
    #:default "A keyboard-driven browser whose policy is Guile Scheme."
    #:documentation
    "The sentence under the start page's heading; empty hides it.")
   (make-key-spec
    #:name 'start-page-links
    #:type 'string-list
    #:default '()
    #:documentation
    (string-append
     "Quick links on the start page, each \"Label = URL\" with an http or https "
     "address, such as (\"Manual = https://example.org/\")."))
   (make-key-spec
    #:name 'start-page-show-keys
    #:type 'boolean
    #:default #t
    #:documentation
    "Show the keyboard shortcut list on the start page: #t or #f.")
   (make-key-spec
    #:name 'start-page-show-recent
    #:type 'boolean
    #:default #f
    #:documentation
    "Show a Recent visits card on the start page, from local history: #t or #f.")
   (make-key-spec
    #:name 'start-page-recent-limit
    #:type 'integer
    #:default 5
    #:minimum 0
    #:maximum 20
    #:documentation
    "How many recent visits the start page card shows, from 0 through 20.")
   (make-key-spec
    #:name 'start-page-show-bookmarks
    #:type 'boolean
    #:default #f
    #:documentation
    "Show a Bookmarks card on the start page, from the bookmark tree: #t or #f.")
   (make-key-spec
    #:name 'start-page-bookmark-limit
    #:type 'integer
    #:default 5
    #:minimum 0
    #:maximum 20
    #:documentation
    "How many bookmarks the start page card shows, from 0 through 20.")
   (make-key-spec
    #:name 'theme
    #:type 'closed-set
    #:default 'system
    #:choices '(light dark system)
    #:documentation
    "The chrome theme: light, dark or system.")
   ;; The interface and appearance rows.  `interface` picks the chrome's shape
   ;; (browser tabs above the page, or an Emacs-like minibuffer and inverse mode
   ;; line), and the appearance rows rewrite the faces' stylesheet: the frosted
   ;; glass switch, its blur radius, the translucent surfaces' opacity, the
   ;; accent colour and the UI scale.  Nothing here is a second palette:
   ;; `(anansi face)' owns the faces and `apply-appearance!' is the one
   ;; transformation the core applies to the registry before publishing it.
   (make-key-spec
    #:name 'interface
    #:type 'closed-set
    #:default 'browser
    #:choices '(browser emacs)
    #:documentation
    "The chrome's arrangement: browser or emacs.")
   ;; A right click opens the context menu either as a traditional menu at
   ;; the pointer, whose highlight follows the mouse, or as the Vertico-style
   ;; prompt the menu has always been.  The Emacs interface keeps its prompt;
   ;; this row is the independent choice for the pointer's menu.
   (make-key-spec
    #:name 'context-menu
    #:type 'closed-set
    #:default 'traditional
    #:choices '(traditional emacs)
    #:documentation
    (string-append
     "How a right click opens the context menu: traditional (a menu at the "
     "pointer that follows the mouse) or emacs (a Vertico-style prompt)."))
   ;; The preset row: a named bundle of the rows above and below it (the chrome's
   ;; UI work).  `custom' -- the default -- keeps the rows exactly as the file
   ;; writes them; a preset named here is a base layer under them, so a row the
   ;; file names still wins.  The ten names are the ones the core ships; a preset
   ;; a mode defines is chosen with `M-x ui-preset'.
   (make-key-spec
    #:name 'ui-preset
    #:type 'closed-set
    #:default 'custom
    #:choices '(custom emacs emacs-glass emacs-vertical
                       chrome chrome-glass chrome-vertical
                       vi vi-glass vi-vertical minimal)
    #:documentation
    "A chrome-row bundle to start from: custom, or one of the shipped presets.")
   (make-key-spec
    #:name 'frosted-glass
    #:type 'boolean
    #:default #f
    #:documentation
    "Draw the chrome's surfaces translucent with a blur behind them: #t or #f.")
   (make-key-spec
    #:name 'blur
    #:type 'integer
    #:default 12
    #:minimum 0
    #:maximum 64
    #:documentation
    "The backdrop blur radius in pixels when frosted-glass is on, from 0 through 64.")
   (make-key-spec
    #:name 'chrome-opacity
    #:type 'integer
    #:default 85
    #:minimum 20
    #:maximum 100
    #:documentation
    "The chrome's translucent surfaces' opacity as a percentage, from 20 through 100.")
   (make-key-spec
    #:name 'accent-color
    #:type 'string
    #:default ""
    #:documentation
    "The accent colour the faces use as CSS text; empty keeps the built-in accent.")
   ;; The chrome's UI scale.  Every length in the default faces -- font sizes,
   ;; padding, borders, radii and shadows -- is multiplied by this percentage, so
   ;; the tab strip, the mode line, the prompt and the which-key panel grow or
   ;; shrink together.  The page keeps its own `zoom' command; the blur stays the
   ;; `blur' row's.
   (make-key-spec
    #:name 'ui-scale
    #:type 'integer
    #:default 100
    #:minimum 50
    #:maximum 300
    #:documentation
    (string-append
     "The chrome's UI scale as a percentage, from 50 through 300, scaling text, "
     "spacing, borders, radii and shadows."))
   ;; M3-08's rows.  They are settings a mode reads, not settings the core acts on
   ;; by itself: the blocklist mode compiles `blocklist' into the policy bundle's
   ;; intercept rules, the adblock mode compiles the files in `adblock-lists'
   ;; with `adblock-allow' exempt, the user CSS mode compiles `user-css' into its
   ;; content rules, and `modes' is what a session enables at start-up and applies
   ;; to every open buffer on a reload (ADR-106).  A mode that is not enabled has
   ;; no effect, so an unset row costs nothing.
   (make-key-spec
    #:name 'modes
    #:type 'string-list
    #:default '()
    #:documentation
    (string-append
     "Modes to enable and keep enabled, by name, such as (\"blocklist\" \"zoom\"). "
     "At start-up they are enabled on the start buffer; `reload-config' applies "
     "the row to every open buffer and disables configured modes the row dropped."))
   ;; ADR-109: the modes a site turns on.  Each row is a pattern and the modes to
   ;; enable there, written "PATTERN mode ...": a host (which covers its
   ;; subdomains) or an absolute URL prefix.  The core reads the row at start-up
   ;; and on a reload, and applies it again when a page commits.
   (make-key-spec
    #:name 'auto-rules
    #:type 'string-list
    #:default '()
    #:documentation
    (string-append
     "Modes to enable on the sites a row matches, each \"PATTERN mode ...\" with a "
     "host such as example.com (covering its subdomains) or an absolute URL prefix "
     "such as https://example.com/docs, such as (\"example.com reader\")."))
   (make-key-spec
    #:name 'blocklist
    #:type 'string-list
    #:default '()
    #:documentation
    "Host patterns the blocklist mode refuses to fetch, such as (\"ads.example.com\").")
   (make-key-spec
    #:name 'adblock-lists
    #:type 'string-list
    #:default '()
    #:documentation
    (string-append
     "Filter-list files the adblock mode reads and compiles, such as "
     "(\"/home/me/easylist.txt\")."))
   (make-key-spec
    #:name 'adblock-allow
    #:type 'string-list
    #:default '()
    #:documentation
    "Host patterns the adblock mode always allows, with their subdomains.")
   ;; M3-08's refresh rows: the adblock mode's `adblock-update' command starts a
   ;; supervised `fetch-list' job from "URL = PATH" rows, and each URL is bounded
   ;; by the two limits below.  The mode never fetches by itself and the compile
   ;; path never opens a network: the child downloads, writes atomically and the
   ;; pure compiler reads the resulting file on the next policy compile.
   (make-key-spec
    #:name 'adblock-sources
    #:type 'string-list
    #:default '()
    #:documentation
    (string-append
     "Filter-list URLs to download and the file each is written to, each "
     "\"URL = PATH\" with an HTTP or HTTPS URL, such as "
     "(\"https://easylist.to/easylist/easylist.txt = /home/me/easylist.txt\")."))
   (make-key-spec
    #:name 'adblock-timeout
    #:type 'integer
    #:default 30
    #:minimum 1
    #:maximum 600
    #:documentation
    "The seconds one filter-list download may take before it is refused.")
   (make-key-spec
    #:name 'adblock-max-bytes
    #:type 'integer
    #:default 5242880
    #:minimum 1024
    #:maximum 104857600
    #:documentation
    "The largest filter-list download, in bytes, that the refresh job writes.")
   (make-key-spec
    #:name 'user-css
    #:type 'string
    #:default ""
    #:documentation
    "The stylesheet the user CSS mode injects; empty injects nothing.")
   ;; M3-07's row.  `on` opens a Scheme listener on `repl.sock` in the runtime
   ;; directory, mode 0600; `off` -- the default -- opens nothing.  It is a
   ;; closed set and not a path because where the socket lives is the launcher's
   ;; answer, not the file's.
   (make-key-spec
    #:name 'repl
    #:type 'closed-set
    #:default 'off
    #:choices '(off on)
    #:documentation
    "Whether the core listens for `anansi repl` on its own socket: on or off.")
   ;; M13-01's row.  `on` opens the editor client endpoint on `client.sock` in the
   ;; runtime directory, mode 0600; `off` -- the default -- opens nothing.  It is a
   ;; closed set and not a path because where the socket lives is the launcher's
   ;; answer, not the file's.
   (make-key-spec
    #:name 'client
    #:type 'closed-set
    #:default 'off
    #:choices '(off on)
    #:documentation
    "Whether the core listens for an editor client on its own socket: on or off.")
   ;; M5-03's KeePassXC adapter.  An empty database keeps the shipped `pass`
   ;; backend; a path selects KeePassXC.  The password command is an executable
   ;; that prints the database password on its first stdout line, run with no
   ;; shell and no arguments; empty means the database has no password (or only
   ;; a key file).
   (make-key-spec
    #:name 'keepassxc-database
    #:type 'string
    #:default ""
    #:documentation
    "The KeePassXC .kdbx database to use; empty keeps the pass backend.")
   (make-key-spec
    #:name 'keepassxc-key-file
    #:type 'string
    #:default ""
    #:documentation
    "The optional KeePassXC key file; empty means no key file.")
   (make-key-spec
    #:name 'keepassxc-password-command
    #:type 'string
    #:default ""
    #:documentation
    "An executable that prints the database password on its first line; empty means none.")
   ;; The 1Password adapter.  A non-empty vault name or ID selects 1Password when
   ;; no KeePassXC database is set; `op' handles sign-in itself.
   (make-key-spec
    #:name 'onepassword-vault
    #:type 'string
    #:default ""
    #:documentation
    "The 1Password vault to use; empty leaves the password backend unset.")))

(define (key-spec-ref name)
  "Return the key-spec named NAME, or @code{#f} when the inventory has none."
  (find (lambda (spec) (eq? (key-spec-name spec) name)) key-specs))
