# ADR-081 — Chromium's page tree is CEF's windowless accessibility tree

- Status: accepted
- Date: 2026-12-17
- Milestone: M7 (#10, M7-03; settles the engine capability matrix's accessibility row for Chromium and adds the screen-reader run)
- Related: ADR-041 (the pinned CEF distribution), ADR-064 (the WebKit adapter),
  ADR-067 (WebKit's page tree is read from the AT-SPI bus), ADR-080 (the window
  hosts the WebKit widget)

## Context

the engine capability matrix's `accessibility tree` row answered `no` for
Chromium: "this adapter does not export the page's accessibility tree yet".

The view contract, the host's `view.command accessibility-tree` and the core's
`M-x accessibility-tree` all existed; only the adapter's answer was missing
(#10, M7-03).  WebKit's answer, since ADR-067, is the page as WebKit publishes
it on the session's AT-SPI bus.

Chromium does not publish its page on that bus for a windowless view: CEF's
off-screen rendering has its own accessibility path, and the AT-SPI bridge is a
Chromium-UI feature that is not enabled for an OSR renderer.

Three routes were considered for Chromium:

1. **A CDP accessibility domain.**

   `--remote-debugging-port` plus `Accessibility.getFullAXTree` would reach the
   tree, but this tree has no DevTools endpoint (the engine capability matrix's
   devtools row is still a named refusal), and opening one on every view to read
   accessibility would hand every page a control channel, which is a security
   decision this task must not smuggle in.
2. **The session's AT-SPI bus.**

   Chromium's Linux ATK bridge can be forced on with
   `--force-renderer-accessibility`, but CEF's minimal distribution is a content
   embedder: whether the bridge exists and registers for an off-screen renderer
   is a property of the pinned binary, not of this tree's code, and the probe
   would have to rely on it for every export.

   WebKit can use AT-SPI because WebKitGTK publishes there by design.
3. **CEF's accessibility handler.**

   `cef_render_handler_t::get_accessibility_handler` returns a
   `cef_accessibility_handler_t` whose `on_accessibility_tree_change` receives
   Chromium's AX tree for the renderer, as `CefValue` dictionaries.

   It is the API CEF provides to a windowless embedder for exactly this, and the
   adapter already installs a render handler per view.

## Decision

**The Chromium adapter exports the tree CEF's accessibility handler hands it.**

- `NavigatorRender` (the view's `RenderHandler`) returns a
  `NavigatorAccessibility` from `accessibility_handler()`.

  `NavigatorApp` appends `--force-renderer-accessibility` to the command line in
  `on_before_command_line_processing`: with no screen reader present (a
  windowless view under a test or a headless session) the renderer would
  otherwise never build the tree and the handler would never be called.

  The switch is the only command-line change the adapter makes; the sandbox
  stays on (invariant 7).
- `on_accessibility_tree_change` converts the `CefValue` to JSON and applies it
  to the view's `Accessibility`.

  The value is CEF's serialisation of Chromium's `AXUpdatesAndEvents`:
  `ax_tree_id`, `updates` (each an `AXTreeUpdate` with `root_id`,
  `node_id_to_clear`, `tree_data` and `nodes`) and `events`.

  A node carries its `id`, `role`, `child_ids` and `attributes`, where `name`
  and `description` live.

  The adapter keeps the fields an export needs -- role, name, description, child
  ids -- per tree, applies `node_id_to_clear` by forgetting that subtree,
  applies `root_id` and inserts the nodes by id.
- A page can have several AX trees: the main frame's, and an iframe's whose
  `tree_data.parent_tree_id` names the tree it hangs off.

  The page's own tree is the latest tree whose `tree_data` names no parent (a
  navigation gives the new document a tree id of its own); before any tree data
  arrives, the tree with most nodes is the page's.

  The export walks from that tree's root.
- `Engine::accessibility_tree` pumps CEF's message loop a few turns so the
  updates CEF has queued are delivered, then exports the tree as JSON:
  `{"role", "name", "description"?, "children": [...], "source": "cef-ax", "engine": "chromium", "truncated"}`.

  The walk is capped at 1,200 nodes and depth 40 and says `"truncated": true`
  when it stops; a page that has published no tree yet is a refusal, never an
  empty export that looks like an empty page.
- WebKit's export stays the AT-SPI walk of ADR-067; the two exports share the
  node shape (`role`, `name`, `description`?, `children`) and each names its own
  `source` (`at-spi` or `cef-ax`), because `Engine::accessibility_tree`'s
  contract is "the engine's own JSON text" and the core reports its size without
  re-rendering it.
- The engine capability matrix's accessibility row and `EngineCapability::AccessibilityTree` are
  `yes` for Chromium with the real-browser check as evidence, and
  `anansi --capabilities` prints it.

**The chrome's screen-reader run reads the accessibility bus.**  The M7-03 smoke
test in `host/crates/chrome/tests/native.rs` already asserted the GTK accessible
tree in-process with GTK's test helpers; a screen reader does not use those, it
walks AT-SPI.

The test now also runs the walk an assistive technology makes: the session bus's
`org.a11y.Bus.GetAddress`, the accessibility bus, the registry's applications,
this process's own root, and the tab list (`Tabs`), its two tabs (`Selected` and
`Expanded` states included), the mode-line `status`, the echoed `alert` and the
`Prompt rows` list with its selected list item.

The walk runs on a thread of its own while the main thread pumps the GLib main
context, which is what serves this process's own accessible objects.

A session with no session bus, no accessibility bus service, or an advertised
address that cannot be reached prints a named skip and passes; the in-process
assertions still run.

## Alternatives rejected

- **A CDP endpoint for accessibility.**  It would open a control channel on every
  page whose security and lifecycle belong to a DevTools task and an ADR of its
  own; the CEF handler needs neither.
- **AT-SPI for Chromium as well as WebKit.**  It depends on Chromium's ATK
  bridge being built and enabled in the pinned minimal distribution, which is
  not a property this tree controls; CEF's handler is the embedder API.
- **Exporting the `AXTreeUpdate` stream verbatim.**  The updates are diffs, not
  a tree; a reader wants the tree as it stands.

  The adapter applies the diffs and exports a tree with the same node shape the
  WebKit export uses.
- **Synthesising a tree from the DOM.**  It would be a second renderer's opinion
  of what the page says (invariant 1): the engine's accessibility tree is the
  answer, and this exports the engine's.

## Consequences

- `M-x accessibility-tree` answers on both engines; the core, the host and the
  view contract are unchanged (the capability and the trait call already
  existed).
- `host/crates/engine-chromium-cef/tests/m7_03.rs` proves it against real
  Chromium: a page with a heading, a link and a button has each by role and
  name, the export names `cef-ax` and `chromium` and is not truncated, and a
  second navigation replaces the first page's tree.

  The `cef-probe` check requires the local page's heading by role and name, and
  `cef_capture.rs` now requires `view.command accessibility-tree` through the
  host to carry the page's heading (it used to assert the refusal).
- A page that never publishes an accessibility tree (a renderer that crashed, a
  view that has not loaded) gets a sentence from the adapter rather than an
  empty tree.
- The export is a snapshot taken when `accessibility_tree` is called; a screen
  reader reading the chrome's own tree is a separate path (GTK's AT-SPI bridge)
  and the two do not share state.

## Update notes

- the accessibility row for Chromium in the engine capability matrix of `docs/architecture.md` is `yes`;
  `capabilities.rs` carries the real-browser check as its evidence.

## Amendment: devtools is no longer a refusal (ADR-086)

When this ADR was written, the engine capability matrix's devtools row was still
a named refusal, so the CDP route above could not rely on a DevTools endpoint.
Since ADR-086, Chromium's devtools row is `yes`: `open_devtools` calls CEF's
`CefBrowserHost::ShowDevTools` and waits for the native DevTools window.

The accessibility decision stands: it reads CEF's accessibility handler, not a
CDP endpoint, and no remote debugging port is opened.
