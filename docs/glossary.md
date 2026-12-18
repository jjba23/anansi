# anansi — Glossary

*The words this project uses in a fixed sense*

- **buffer**: a page or browser-owned text; the unit a window shows.
- **view**: the engine-side object that owns a native view or texture for a
  buffer.
- **window** / **frame**: a pane, and the split tree that one tab shows.
- **tab**: a layout slot holding one frame, with a parent tab or group and a
  lifecycle state (`live`, `unloaded`, `crashed`).
- **tab group**: a named, coloured, collapsible interior node of the tab tree;
  it carries no engine state.
- **tab tree**: the forest of tabs and groups per workspace, where a tab opened
  from another is its child.  It is the model behind "tab groups", "vertical
  tabs" and "tree tabs": one feature, three presentations.
- **tab strip**: the chrome that renders the tab tree in one of four layouts
  (horizontal, vertical-left, vertical-right, off).
- **unloaded tab**: a tab whose view has been destroyed; its buffer, cursor,
  modes and history are kept and it reloads on activation.
- **mode**: a composable behaviour attached to a buffer, with keymap, hooks,
  declared events and capabilities.
- **command** / **hook** / **prompt**: a named documented operation; a named list of
  handlers; the incremental completion UI.
- **core**: the Guile process that owns browser policy.
- **host**: the Rust process that owns the window, view backends, engines,
  input, the derived index and IPC.
- **view backend**: `native`, `texture` or `frame` (the display backends).
- **engine**: Chromium through CEF, WebKit through WebKitGTK 6.0 (Linux, M9) and
  WKWebView (macOS, M10), Servo through `libservo`, or the mock test double.
- **renderer**: the engine-neutral interface; **adapter**: the crate that
  implements it for one engine (`engine-chromium-cef`, `engine-webkit`), behind
  the runtime feature that keeps it out of a build that has no engine
  (`cef-runtime`, `webkit-runtime`).
- **capability**: a renderer or platform feature that may not exist; the UI
  negotiates it and tests assert its absence.
- **preload** (document-start preload): a script the engine runs in every document
  of a view before the page's own scripts start.  It is one engine capability
  (`EngineCapability::Preload`, report name `preload`, ADR-065) and one trait
  call (`set_preload_scripts`); WebKit runs it as a `WebKitUserScript` at `Start`,
  Chromium answers the capability `no` and refuses a `document-start` content
  rule by name.
- **pane host**: an engine told to put each view's widget in the chrome window's
  page area instead of a window of its own (`WebKitEngine::host_in_panes`,
  ADR-080).  Off-screen, every view has a window; in a pane host the widget is
  the pane.
- **engine-control wire**: the lines a window that hosts an engine and the host
  exchange on the window's own pipe -- `engine` requests and answers by id,
  `engine-event` and `engine-download` lines pushed back (ADR-080,
  docs/port-contract.md).
- **client wire**: the opt-in socket the core serves for an editor client
  (ADR-049, ADR-083): `client.hello` with a launcher-minted token, the
  `client.state`, `client.registry`, `client.command` and `client.search`
  methods, and the two coalescible snapshot events (`client.state` and
  `client.registry`).
- **protocol double**: a program that speaks the client wire without a core; the
  Emacs ERT suite runs against an in-Emacs one, so the client needs no core.
- **policy bundle**: the versioned data compiled from Scheme commands, modes
  and hooks for the host to execute per event.
- **key-spec**: one row of the configuration inventory (name, type, default,
  clamp, docs).
- **SchemeValue**: the owned Rust enum a Scheme value becomes at the boundary.
- **tier**: a support level with its own engines, budgets and CI.
- **platform crate**: one tier's implementation of the `Platform` trait
  (`platform-linux`, `platform-macos`, `platform-windows`); the host names it
  where it names its dependencies, never in a conditional.
- **local transport**: the socket two anansi processes speak the protocol over.
  The platform crate binds and connects it; `anansi-ipc` holds the portable
  `LocalStream` and the framing.
- **visit**: one navigation; a node in the visit tree with a parent, a URL, a
  canonical URL, a time and a visit count.
- **visit tree**: the tree of visits (browsing history).  A buffer's back and
  forward are a cursor over a path in it; a new navigation from an older node
  adds a branch instead of truncating one.
- **bookmark tree**: the folder-and-link tree stored as one `lenkesamler`
  bookmarks file.
- **outline**: the tree a crawl of one site produces, exportable as a sitemap.
- **index**: the SQLite database derived from a tree (or from downloads).  It
  is rebuildable, never the truth, and never queried with SQL from Scheme.
- **job**: a supervised background child (crawl, link check, import) with its
  own HTTP client, budget, progress events and cancellation.
- **sibling library**: `lenkesamler` or `araneola`, consumed through a wrapper
  in `anansi/internal/*` and pinned by tag.
