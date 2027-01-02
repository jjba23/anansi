# anansi — The core (Guile 3)

*The core of the anansi spec*

> This is part of the anansi spec, whose entry point is [the README](../README.md).  The
> documentation map in the README says which chapter holds what; when the source
> names a chapter's heading -- "the IPC", "the object model" -- it means that
> chapter, wherever it now lives.

# The core (Guile 3)

## Why Guile, and what would change the decision

- Guile 3 has a JIT, cheap FFI, a real module system, good Unicode, and a
  Guix packaging story (the primary target).
- The core is a separate process, so the runtime is reversible.  A
  conformance suite (commands, modes, prompt, hooks, IPC) must pass on any
  candidate; SBCL is benchmarked against the same suite in the M0 spike
  (ADR-003).
- The public API is Scheme and does not change if the runtime does.  On
  Windows, Guile (MSYS2/MinGW) or an alternate Scheme core sits behind the
  same IPC (ADR-025).

## Object model

- `buffer`: id, URL, title, load state, engine, modes, keymaps, a cursor into
  the visit tree, session data, buffer-local variables.

  Content, not a pane: a buffer may be shown in more than one window and lives
  until its last window closes (M1-01).
- `window`: a pane showing one buffer, plus focus, scroll anchor and the handle
  of the engine view that pane owns.

  The view belongs to the pane, not the buffer, because the same buffer can be
  shown twice and each pane needs its own engine surface (M1-01).
- `frame`: the split tree (leaf/split) that one tab shows, one focused window,
  its size and the rectangles its panes occupy; the host renders it (M1-01).
- `tab`: a layout slot holding one frame, with a parent tab or group, a
  lifecycle state, pinning and muting (the tabs).
- `tab-group`: a named, coloured, collapsible interior node of the tab tree.
- `workspace`: one tab forest plus its own strip layout.
- `mode`: a value with a name, a documentation paragraph, an optional keymap of
  the same `define-key` grammar the schemes use, a whole-number priority, the
  events it declares and the capabilities it may ask for, and optional
  `enable`/`disable` callbacks called with `(session buffer mode)`.

  The session owns the registry; a buffer records the names enabled on it.

  Enabling composes the scheme with the modes -- higher priority wins, a later
  enable wins a tie -- and `describe-modes` reports every shadowed binding,
  prefix and browser/page disagreement instead of dropping it (M3-01).
- `command`: name, argument spec, docstring, interactive spec,
  implementation.  One registry powers `M-x`, completion, `describe-*` and
  generated docs.
- `hook`: a name that is an event, a documentation paragraph, handlers in the
  order they were added, a per-second budget and a strict flag.

  The registry is the session's; an event's handlers run after the core applies
  it, a raising handler is reported instead of aborting the event, and an
  over-budget hook is reported and, in strict mode, disabled (M3-02).
- `prompt`: synchronous or asynchronous sources, an orderless query whose words
  match in any order, a ranked title/detail/annotation field order, a total
  count before the limit, actions, attributes, multi-selection, preview.

  `consult` is the one command that composes every source; `marginalia` is the
  annotation vocabulary a row carries (ADR-052).
- `find`: one buffer's page search -- the query, the match-case and
  regular-expression options, and the engine's answer (its match count and the
  ordinal of the match it is on).

  It lives in the buffer's variables beside `zoom`, because it is a property of
  the page and not of the pane, and the count is the engine's (M2-04).
- `visit`: one navigation node (id, parent, URL, canonical URL, title, time,
  engine, visit count).  A buffer's back/forward is a cursor over a path in
  the visit tree (the trees).
- `bookmark`: a folder or a link node in the `lenkesamler` shape; the
  bookmarks are one tree, stored as one Scheme file.
- `outline`: the tree one site's crawl produces, offered to prompts and
  exportable as a sitemap.
- `job`: a supervised background child (crawl, link check, history import,
  filter-list refresh) with a budget, progress events and a cancellation path.

The command and mode forms are current; the rest of the object model is still
sketch:

```scheme
(define-command (session-registry session) 'open-url '(url)
  "Open URL in the current buffer."
  open-url)

(define-mode (session-modes session) 'blocklist
  "Block network requests matching RULES."
  #:keymap (make-keymap 'blocklist)
  #:priority 20
  #:capabilities '(network))
```

## Event loop

- One event loop over the host socket, the REPL socket and timers.
- The core never blocks on an engine: each request returns an id and a
  promise; replies and engine events arrive as messages.
- Hooks are dispatched after the core applies an event, one event at a time, so
  a slow hook cannot reorder engine events.  A hook that exceeds its per-second
  budget is reported and, in strict mode, disabled.
- Long operations (history import, session restore, a crawl) are chunked,
  cancellable, and run as a job when they would otherwise block the loop.

## Configuration

- **One key table is the inventory.**  A key-spec (Scheme name, type, default,
  clamp, documentation) is the single source of defaults, validation names, the
  starter config, completion choices and the manual.

  Adding a key edits one place.  `config/key-specs.scm` is that table;
  `core/anansi/config.scm` validates a file against it and
  `--dump-default-config` renders the starter file from the same rows.

  The environment variables that preceded the file (`ANANSI_KEYS`,
  `ANANSI_TAB_UNLOAD_IDLE`) remain the fallback for a run with no file, not a
  second inventory: an explicit row wins over them, and a bad value is refused
  with one sentence naming the variable.
- **Scheme validates; the table owns defaults.**  The config module accepts the
  keys it knows, keeps unknown keys as diagnostics rather than errors,
  normalises `'dark` and `"dark"`, and returns what the file **said**.

  The default is the row's `default` field, so each default has exactly one
  home; the Rust decoder in `host/crates/anansi-host/src/config_cli.rs` decodes
  the launcher's flags and resolves the platform path, then starts the core --
  it does not restate a setting or a default.
- **`anansi-config` and `anansi!` compose.**  `anansi-config` groups clauses
  `(name value)` in one form, `anansi!` sets pairs or a single alist, and both
  overlay in order, last write wins (ADR-110).

  `(anansi-include "fragment.scm")` resolves relative to the including file and
  refuses cycles; `#:allow-other-keys` keeps a newer file loadable.

  The file is evaluated in a fresh module with those three forms and ordinary
  Scheme, but no browser or session bindings, so a configuration mistake cannot
  run browser code.

  An unknown key or a bad value is a finding that leaves the default in place,
  which is what lets `--check-config` report a newer file without preventing an
  older browser from starting.
- **Reload is source evaluation, not `load`.**  Guile's `load` caches compiled
  copies by a one-second timestamp.

  The core reads the file, resets the config module, sets the config path for
  includes, evaluates the source, and swaps settings only on success.  A failed
  reload keeps the old configuration and names the form that raised.
- **Reload preserves the session.**  Buffers, windows, scroll positions, the
  open prompt and history stay; only policy changes.

  A file monitor on the file (not its directory) triggers a debounced reload:
  the core stamps the file's modification time and size on a half-second tick,
  and the session reloads when a second tick sees the same stamp, so a file
  still being written is read once.

  `M-x reload-config` asks for the same reload by hand.  A successful reload
  also scans the session's mode directory for new user mode files and applies
  the `modes` row to every open buffer: modes added are enabled, configured
  modes dropped from the row are disabled, manually enabled modes stay on, and
  an unknown mode name or failing mode callback is reported without stopping
  the reload (ADR-106).
- **User modes are trusted files beside the configuration.**  The session's
  mode directory is `<config dir>/modes`: the directory of the configuration
  file the run reads, or the platform configuration directory passed as
  `ANANSI_CONFIG_DIR` when no file is named (ADR-106).

  `(anansi mode-directory)` reads the `.scm` files in filename order, skips
  hidden and non-`.scm` files, and evaluates each new file once in a fresh
  module with `(guile)`, `(anansi api)` and `session` bound.  A missing
  directory is silent; a file that raises is a finding and the rest still load;
  its mode, command, hook, preset and face registries are rolled back to their
  state before the file, and the failed file is retried on the next reload.  A
  session with no configuration file still scans the mode directory on a reload
  and reports that there is no file to apply.

  Mode files are Scheme in the core's process, not configuration, so the config
  language's allow-list sandbox does not apply to them.
- **Diagnostics are a feature.**  `--check-config` prints findings and exits
  non-zero; `--dump-default-config` writes a starter file from the key table;
  `--print-config` prints resolved values; `*Messages*` shows the same.

  The first three are M3-04 and connect no socket; the `*Messages*` half arrived
  with the reload in M3-05, as the session's capped log that `M-x messages`
  shows.
- **Paths are a capability.**  Config/data/cache/runtime dirs come from the
  platform crate's path rules (`anansi-platform`, `Paths`), which the launcher
  and the host resolve through the `Platform` trait.

  Each one has an environment override -- `ANANSI_CONFIG_DIR`,
  `ANANSI_DATA_DIR`, `ANANSI_CACHE_DIR`, `ANANSI_RUNTIME_DIR` -- then its XDG
  variable, then the home-relative default, and a process with no home is a
  named error rather than a directory under the current one.

  `--config <file>` names the configuration file itself.  No `/usr/share`
  literal and no home-directory guess anywhere in the core.
- **The running image is the documentation.**  `C-h f`, `C-h k`, `C-h m` and
  `describe-variable` read docstrings from the live module; `docs/api.md` is
  generated from the live module, never parsed from source text.

## Trees: visits, bookmarks, outlines

One model, three stored instances (plus a fourth, live one: the tab forest of
the tabs): a tree of nodes, each node carrying an id, a parent id (or
none), a payload and an ordering.  The tree is the truth; the SQLite database
is an index of it.

- **Visit tree (history).**  A node is one navigation: =(id parent url title at
  engine visits)= in v0, with the canonical URL added by M4-04.

  Navigating from a page makes the new node a child of the current node; going
  back and then elsewhere creates a sibling branch, so both remain.

  A buffer's back/forward is a cursor over a path in the tree; `C-x h` renders
  the subtree, and the prompt offers "subtree", "siblings", "path to root" and
  "visited from here".

  M1-08 built the in-memory tree with the v0 fields
  `(url title at engine visits)` -- the engine as a symbol -- the cursor on the
  buffer, `back`/`forward` walking it, and `C-x h` composing the path and branch
  rows.

  M4-04 added `canonical` and the sibling merge that raises `visits` without
  adding a node; M4-02 added the file with its digest, and M4-03 the index and
  the `tree.append` delta that feeds it.

  The prompt sources over the tree are still a later task's, and the index
  answers search today while the prompt reads the live tree.
- **Bookmark tree.**  A node is a folder or a link, exactly the `lenkesamler`
  model: =(dir "Name" (url "https://…" #:name "…" #:added "2026-02-11" #:tags
  '(lisp web)) …)=.

  The file is the truth, and it is a bookmarks file `lenkesamler` itself reads
  and writes.
- **Outline tree.**  A node is a page found by crawling one site:
  `(url title depth discovered-from)`.

  It is what a crawl produces, what a sitemap export writes, and what a prompt
  offers as "pages on this site".

Rules that apply to all three:

1. **The canonical form is an s-expression.**  A tree serialises as a versioned
   adjacency list: a `anansi-history` (or `anansi-outline`) form holding nodes
   with explicit ids and parents, written atomically (temporary file, then
   rename).

   Bookmarks are the one exception, and deliberately so: their canonical form is
   the `lenkesamler` bookmarks module itself, a `define-module` whose
   `lenkesamler-bookmarks` variable holds the `dir`/`url` tree.

   Both are diffable, hand-editable, and readable by another program.
2. **SQLite is a derived index.**

   The same nodes live in one table per tree
   (`visit(id, parent, url, canonical, title, visited_at, engine, visits)`,
   `bookmark(path, name, url, added, tags, checked_at, status, moved_to)`,
   `outline_node(store, node, parent, url, title, depth)`) plus an FTS5 table
   over titles and URLs.

   `anansi-host --rebuild-index` rebuilds it from the history s-expression;
   `anansi --export-history` writes that s-expression back out, and
   `bookmark-export` writes the bookmarks as the lenkesamler file.

   The visit index is fed as the person browses (`tree.append`); bookmark deltas
   are not sent yet.
3. **One writer per tree.**  The core owns the tree and writes the s-expression.

   The host owns the index and applies the node deltas it is sent over IPC.  A
   rebuild is the only path that writes the index from a file.
4. **The round trip is a test.**  tree -> s-expression -> SQLite -> s-expression
   must be identical for a fixture of 10k nodes with branches, duplicate URLs,
   quotes and non-ASCII titles.
5. **Sibling merge is keyed by the canonical URL.**

   `araneola`'s `canonical-url` gives the key used for merging (the same page
   reached by a redirect or a reordered query is one sibling whose visit count
   is incremented) and for index lookup.

   A merge never moves an existing branch, and the node still records the URL
   that was actually visited.
6. **Memory is bounded.**  The core holds the current session's trees in full
   and pages the long tail in from the index.

   Retention (age, depth, per-buffer cap) is a policy applied by a background
   job, never by the input path.

```scheme
;; The canonical serialisation: an adjacency list, not nested s-expressions,
;; so it reads, diffs and loads into SQLite without a special parser.
(anansi-history
 (version 1)
 (node (id 12) (parent #f) (url "https://example.org/") (title "Example")
       (at 1769260323) (engine chromium) (visits 1))
 (node (id 13) (parent 12) (url "https://example.org/a") (title "A")
       (at 1769260331) (engine chromium) (visits 3))
 (node (id 14) (parent 12) (url "https://example.org/b") (title "B")
       (at 1769260402) (engine chromium) (visits 1)))
```

## Tabs, groups, and the tab tree

Tabs are how many buffers stay alive at once without pretending a split is a
window manager.  They are not a separate mode of the browser: a tab is a slot
in the layout, and a frame is what a tab shows.

- **The hierarchy**: a workspace holds a tab forest; a tab holds one frame; a
  frame holds windows; a window shows a buffer.  Splitting happens **inside** a
  tab, so switching tabs never destroys a layout.
- **A tab** has: id, title, favicon, load state, its frame, a parent tab or
  group, a group, pinned and muted flags, and a lifecycle state: `live` (an
  engine view is attached), `unloaded` (buffer, cursor, modes and view handles
  kept, engine surface suspended, reloaded on activation) or `crashed` (crash
  page; `R` reloads).

  Unloading is the only real defence against memory, so it is a command, a
  policy (idle time, per-workspace cap) and a visible state in the strip.
- **A tab group** is a named, coloured, collapsible interior node that owns
  tabs.  It carries no engine state, so moving a tab into or out of a group
  never reloads a page.
- **The tab tree**: tabs form a forest per workspace.  A tab opened from a link,
  from `target`_blank=, or by a command is a **child** of the tab it came from.

  That single rule is what makes tree tabs useful: the tree is the record of
  where a page came from, and closing a parent can take its subtree with it.

  Groups and parent tabs are the same kind of node to the strip, the prompt and
  the keyboard, which is why "tab groups" and "tree tabs" are one feature here,
  not two.
- **Presentation** has four layouts: `horizontal` (top; tree flattened, groups
  drawn as coloured runs), `vertical-left` and `vertical-right` (the tree
  layout: indentation, collapse triangles, drag to re-parent, resizable width),
  and `off` (buffers and frames only).

  The strip is chrome state and is drawn from the same declarative diff as the
  mode line.
- **A buffer may be shown in more than one window**; it lives until its last
  view closes.  A tab's frame has one focused window, and that window's buffer
  is what the tab's title and the strip's selection show.
- **Tabs and buffers are independent.**

  A split's panes may show the same buffer (`split-buffer same`, the default) or
  independent buffers (=split-buffer independent=, or `new-buffer`,
  `open-url-new-buffer` and `switch-buffer-here`), and navigating away from a
  shared buffer forks a new buffer for the focused pane so the panes and tabs it
  was sharing keep their page.

  Each `view.show` names the pane's buffer id, and the window highlights a split
  whose panes show different buffers with the accent border.

Commands and keys (Emacs `tab-bar`, so muscle memory transfers):

| Key | Command | Notes |
| --- | --- | --- |
| `C-x t 2` | `tab-new` | open the prompt's URL in a new tab |
| `C-x t 0` | `tab-close` | close the active tab's whole branch |
| `C-x t o` / `C-x t O` | `tab-next` / `tab-previous` | tree order, skipping collapsed nodes |
| `C-x t RET` | `tab-switch` | prompt over the tab tree, showing the group path |
| `C-x t g` | `tab-group` | put the active tab in a new named group |
| `C-x t r` / `C-x t R` | `tab-rename` / `tab-group-rename` | names are data and survive session restore |
| `C-x t M` | `tab-reparent` | choose a new parent, the keyboard equal of dragging |
| `C-x t m` | `tab-move` | reorder among siblings |
| `C-x t u` | `tab-reopen` | the last closed branch and its subtree |
| `C-x t TAB` | `tab-toggle-collapse` | groups and parent tabs |
| `C-x t p` | `tab-pin` | pinned tabs stay at the front, outside groups |
| `C-x t U` | `tab-unload` | release the tab's views; activation reloads the page (M1-10) |

M1-09 delivered the v0 subset of this section: a workspace holding a forest of
tabs, each tab owning one frame; the parent/child relation built by `tab-new`,
by a page's `target`_blank=/popup request and by the `open-new-tab-policy`
setting; pinning of roots; a horizontal strip composed as rows with one
revision; and the six commands `tab-new`, `tab-close`, `tab-next`,
`tab-previous`, `tab-move` and `tab-pin` under `C-x t` in the emacs scheme.
The tree has since added `new-tab` (zero arguments, a fresh tab on the
configured start page, bound to CUA's `C-t` and sent by the strip's + button),
the eight `start-page-*` config rows that shape that page (heading, lede, quick
links, keyboard list and the local recent-visits and bookmarks cards), and
`tab-reopen`.

A switch hides the tab being left with `view.hide` and shows and focuses the new
tab's views, so a hidden tab keeps its layout, its views and their scroll.

The strip reaches the host as one `tab.strip` snapshot only when a rendered row
differs from the last snapshot, and a new tab's views are created hidden and
shown only by the switch that makes the tab current.

M1-10 adds `tab-unload` under `C-x t U` and a per-tab lifecycle: `live`,
`unloaded` or `crashed` travels in the strip row, `tab-unload` sends
`view.suspend` and keeps every view handle, activation sends `view.resume` for
those handles and reloads their stored pages, and navigation derives the state
from the page so leaving a crash page makes the tab live again.

The idle policy is core-owned: the event loop wakes every second and suspends
hidden, unpinned, live tabs past `ANANSI_TAB_UNLOAD_IDLE` seconds (1800 by
default, `off` disables), marking them unloaded in one strip snapshot.

The first tick only sets each tab's baseline, so a freshly started session
evicts nothing.  `v1.1.19` added the reopen stack's first slice (ADR-094).

The tab tree (ADR-107, v1.1.36) completes M2-08's core and strip gestures: tabs
and named, coloured groups share one id space and one tree; groups own no frame
or view, so grouping and re-parenting never reload.  A collapse flag on any tab
or group hides its descendants from `workspace-strip`, `workspace-visible-tabs`
and `tab-next`/`tab-previous`; `tab-switch` still lists every tab with its group
path and reveals collapsed ancestors on activation.  `tab-close` closes a node
and every descendant and pushes a snapshot (nodes, groups, names, colours,
pins, collapse state, active tab, outer parent and next sibling) onto a
twenty-deep reopen stack; `tab-reopen` rebuilds fresh views and loads lazily:
only the active tab creates views and navigates, and other tabs resume on
activation.  An empty group ancestor is pruned when its last child leaves; a
close that empties ancestor groups includes them in the snapshot so reopen
restores them, and a remembered next sibling is kept only when it is still a
child of the restored parent.  `tab-close-subtree-confirm` asks before a
branch close, `tab-group`/`tab-group-rename`/`tab-rename` edit the tree's names,
and `tab-reparent` is the keyboard equal of dragging a row.  The session datum
is version 2 (version 1 datums still restore); the wire's `tab.strip` rows carry
group and collapse facts and `tab.click` accepts `collapse` and `move` with a
target and placement.  Still not built: detach, the per-workspace cap, favicons
and the vertical strip layouts.

Rules:

1. **Tabs are core state.**  The host draws the strip and shows or hides views;
   it never decides which tab is current.
2. **A switch destroys nothing.**  A hidden live tab keeps its view, scroll and
   media state; an unloaded tab keeps buffer, cursor, modes, history and view
   handles, and resumes and reloads on activation.
3. **New-tab routing is policy**, `open-new-tab-policy`: `child` (default),
   `sibling` or `window`.  It applies to `target`_blank=, to popups and to
   commands, and it is reported by `describe-variable`.
4. **The tab forest is session state** (the persistence): it is serialised as an
   s-expression tree with its groups, collapse state, pinning and strip
   layout, and restored lazily: layout first, pages on activation.
5. **Closing is undoable.**  The closed subtree goes on the reopen stack, so
   `tab-reopen` restores the branch, not one tab.

   Closing a parent asks once (configurable) and never silently discards
   children.
6. **Keyboard first.**  Every strip operation has a command and a key; the strip
   is never the only way to reach a tab, and `tab-switch` shows the tree path
   so a collapsed node is still reachable by name.
7. **No auto-grouping.**  A mode may group by site (`tab-group-by-site`), but
   the browser never moves a user's tabs on its own.

## Persistence

| Data | Canonical form | Index | Why |
| --- | --- | --- | --- |
| visit tree (history) | s-expression, core | SQLite `visit` + FTS | branches are Lisp data; 1M-row search is SQL |
| bookmark tree | s-expression, the `lenkesamler` file | SQLite `bookmark` | the file outlives the browser; the index answers prompts |
| site outlines | s-expression, one file per site | SQLite `outline_node` | a crawl result is data, not a service |
| downloads | s-expression with a digest, mode 0600, core | - | rows survive a restart beside history and session; the host still writes the file and mints its id |
| permissions and certificate exceptions | s-expression with a digest, mode 0600, core | - | one answer per origin and kind, and an exception must expire; a mode can read the model without a session |
| sessions/workspaces (tab tree, groups, frames) | s-expression | - | layout, tabs and modes are Lisp data |
| config | s-expression | - | code, not data |
| cookies/storage | engine profile | - | never duplicated |

The host owns the schema and migrations of the **index**; the core owns the
**meaning** of a node behind a typed API.  No SQL leaks into Scheme, and
deleting the database loses no visit, bookmark or outline.

## REPL

- Guile's own `(system repl server)` on a Unix socket (named pipe or loopback
  on Windows) in the runtime directory, mode `0600`, peer-credential checked,
  opt-in via config.
- `anansi repl` connects; `C-x C-e` evaluates in the current buffer.
- The REPL never touches the UI thread: calls that would change browser or
  chrome state marshal to the main loop and return unspecified.  A REPL that
  can freeze the window is not a feature.
- Only `anansi/api` is stable; `anansi/internal/*` may change.

Delivered in M3-07 as `(anansi repl)`.  The socket is a Unix socket named
`repl.sock` beside the IPC socket, mode `0600`, opened only when the `repl` row
or `ANANSI_REPL` asks; a line of Scheme in, a line of JSON out.

Marshaling is structural rather than a call the evaluator makes: the socket's
thread only queues, and `repl-drain!` on the event loop evaluates every queued
form against the session, so **every** call is on the main loop and none can
race it.

Forms are evaluated in a per-session module holding `(anansi api)` and
`session`, which is what makes a definition outlive the form that made it.

`C-x C-e` is `eval-expression`, which reads the form in the session's
single-line input prompt and leaves it and its answer in the `*REPL*` buffer (an
internal row page at `anansi:repl`).

Two limits are known: the socket is bound at start-up, so a reload cannot move
it, and a form that never returns holds the loop.

## The editor client endpoint

The editor client wire (ADR-049, ADR-083) is a second opt-in socket the core
serves, built in M13's first slice: `(anansi client)` binds `client.sock` beside
the IPC socket, mode `0600`, when the `client` row or `ANANSI_CLIENT` asks, and
publishes the launcher-minted token mode `0600` as `client.token`.  It has its
own protocol version (1): a `client.hello` carrying the token and version is
answered by `hello-ack`, and a wrong token or version closes the connection.

The four methods are a projection of the chrome state (`client.state`), the live
command registry and keymap (`client.registry`), a search over the visit tree,
bookmarks and buffers (`client.search`) and a command run through the same
`call-interactively` a keypress reaches (`client.command`).  Two projections are
pushed back after a change, `client.state` and `client.registry`, each
coalescible: a client has one pending slot per projection and a newer snapshot
replaces an unwritten older one, so the loop never waits on a socket.

The socket's threads only read and write; the event loop owns the session and
answers every request, and its maintenance interval drops to one millisecond
while a client is attached.  The registry also carries `tab-activate` and
`buffer-activate`, the precise by-id halves of `tab-switch` and `switch-buffer`
that a client with a snapshot in hand can call (ADR-111).  The Emacs caller lives
in `editors/emacs/` and `maak emacs` proves the wire against an in-Emacs protocol
double.

## The hackability contract

Hackability is a promise with tests, not "the source is available".

1. **Configure**: every default is changeable from `config.scm`;
   `--check-config` and `--print-config` prove it.
2. **Extend**: a mode is a file with commands, keys, hooks, capabilities,
   docstrings and tests.
3. **Operate**: the REPL can inspect and change everything a command can.
4. **Discover**: every command is in `M-x`, every key in `C-h k`, every mode in
   `C-h m`.

   A command without a docstring fails the docs gate, and so does a docstring a
   user cannot read in one line: the gate applies Emacs's checkdoc rules to the
   **live** registry -- first line capitalised, one complete sentence, at most
   79 columns -- and to every export of `anansi/api`.
5. **Reload**: a save preserves buffers, windows, history, prompt and reading
   position, inside the 100 ms budget.
6. **No private APIs**: user code imports `anansi/api` only.
7. **No accidental slowness**: a mode declares the events it needs; the host
   forwards only those, and an over-budget hook is reported.
8. **Same everywhere**: the same config, commands and modes on every tier, with
   platform services as capabilities.
9. **Testable**: a mode loads in a headless core with a fake renderer, no
   engine and no display.
10. **Docs are the code**: docstrings generate the manual and the API
    reference; `dokgen check` fails on an undocumented export.
11. **Your data is a file**: the visit tree, the bookmark tree and a site
    outline are s-expressions you can read, edit and re-import.  SQLite is a
    cache you may delete.

Measured at M3 and M8: a new mode in 30 minutes, reload under 100 ms, REPL
round-trip under 5 ms, zero hot-path Scheme.
