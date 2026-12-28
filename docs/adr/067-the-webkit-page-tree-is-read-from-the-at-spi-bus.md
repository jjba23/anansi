# ADR-067 — the WebKit page's accessibility tree is read from the AT-SPI bus

- Status: accepted
- Date: 2026-12-15
- Milestone: M9 (#35, M9-06; settles the engine capability matrix's accessibility row for WebKit)
- Related: ADR-064 (the WebKit adapter is an in-process GTK view), ADR-065
  (document-start preloads), ADR-066 (the headless PDF writer), #10 (M7-03, the
  screen-reader run)

## Context

the engine capability matrix's `accessibility tree` row has answered `no` for
WebKit since v0.43.0, with one sentence: "this adapter does not export the
page's accessibility tree yet".

The host's command already existed and is engine-neutral — the core's
`accessibility-tree` sends `view.command accessibility-tree`, the host asks
`Engine::accessibility_tree`, and the trait's default refuses with
`EngineCapability::AccessibilityTree` named.

That answer was a statement about an API nobody had looked for.  Three routes
were examined, and the first two do not exist:

1. **A WebKit call.**  `webkitgtk-6.0`'s public headers contain no accessibility
   declaration at all — `grep -rli accessib` over `include/webkitgtk-6.0/` finds
   nothing — and `libwebkitgtk-6.0.so` exports no `accessib*` symbol.

   WebKit's page accessibility is internal (`WebCore::AccessibilityAtspi`).
2. **The inspector protocol or `WebKitWebDriver`.**

   WebKit's inspector protocol has no accessibility domain (no
   `getFullAXTree`-style member in the library), and W3C WebDriver, which
   `WebKitWebDriver` implements, has no accessibility endpoint.

   Neither is a supported API to read the page's tree from.
3. **The AT-SPI bus.**  WebKitGTK 6.0 publishes its accessible objects for
   assistive technology on the session's accessibility bus.

   Measured with a real page (`<h1>Hello heading</h1>`, `<a href=…>A link</a>`,
   `<button>Press me</button>`) in this adapter's own minimized, undecorated
   window (ADR-064): a client that walks from the registry reads

   ```
   document web 'a11y'
     heading 'Hello heading'
     section
       link 'A link'
       push button 'Press me'
   ```

   and three details of that bus are the design:

   - the page's objects are served by the **web content process's own bus name**
     (`org.webkit.app-…Sandboxed.WebProcess-…`) under
     `/org/a11y/webkit/accessible/…`, while the window's are served by this
     process's connection — so every `GetChildren` reference has to be followed
     with *its own* bus name and path, and a walk that assumes one connection
     fails with "Object does not exist";
   - `GetRoleName` is empty on most of WebKit's own objects and
     `GetLocalizedRoleName` answers instead, so both are asked;
   - the window's accessible objects are answered by this process's GLib main
     context, so a synchronous D-Bus call made *on* that thread waits for a reply
     only that thread could send.

     Measured: `Properties.Get(Name)` on our own application root times out at five
     seconds when the context is not pumped.

Route 1 and route 2 are absent; route 3 is what a screen reader already does,
and the minimized window does not hide the page from it.

Synthesising a tree from DOM queries through `evaluate` would be the host
answering a question about the page's accessibility (invariant 1: the engine
renders) and would be a second, different answer beside the one assistive
technology reads.

## Options

1. **Keep the refusal and write an ADR that WebKitGTK cannot export the tree.**
   It would be false: the tree is on the bus and a client reads it.
2. **Synthesise the tree from a DOM query.**  Invariant 1, and it would describe
   the DOM rather than what WebKit's accessibility implementation computed.
3. **Read the tree from the AT-SPI bus, the way an assistive technology does.**
4. **Bind `libatspi` or `atspi-rs`.**  A new C dependency (or the `zbus` stack)
   for four method names that `gio`'s GDBus — already linked with GTK — sends in
   a dozen lines of code.

## Decision

**Option 3, through `gio`'s GDBus.**

- **`anansi_engine_webkit::a11y`** is the reader, and it is the walk a screen
  reader makes: `org.a11y.Bus.GetAddress` on the session bus names the
  accessibility bus; its registry root (`org.a11y.atspi.Registry`,
  `/org/a11y/atspi/accessible/root`) lists the applications and
  `org.freedesktop.DBus.GetConnectionUnixProcessID` says which of them is this
  process; that application's children are its windows, and the view's window is
  the one carrying its title; the node WebKit publishes for the view is the
  first descendant in WebKit's own object namespace, and its subtree is the
  page.

  Nothing is queried through the page's DOM, and nothing is parsed from HTML.
- **`WebKitEngine::accessibility_tree` runs the walk on a thread of its own**
  and pumps the GLib main context until it answers.

  That is not decoration: the window's own accessible objects are served by the
  main context this call is made on, so calling `call_sync` from there times out
  (measured above).  It is the same shape as every other wait in this adapter.
- **Each view's window is titled `anansi webkit view <handle>`**, so a view is
  findable on the bus when the engine has several; a screen reader announces the
  title, which is what a window's name is for.
- **The export is JSON**, and the page's root is the export's root:
  `{"source": "at-spi", "engine": "webkit", "role", "role_id", "name", "children": [...], "truncated"}`,
  and every node is `{"role", "role_id", "name", "description"?, "children"}`,
  with `reason` in place of a role's name when a node did not answer it.

  `description` appears when the node has one.  The walk is capped at 1200 nodes
  and depth 40, and an export that hits a cap says `"truncated": true` rather
  than walking a large page for seconds.

  `role_id` is the number WebKit reported, exported beside the name because a
  role's name belongs to whichever version of the accessibility specification a
  client carries and the number is what the engine actually said.
- **A refusal is a sentence**: no session bus, no accessibility bus, no
  application for this process, no window with this view's title, or no node in
  WebKit's namespace — each names itself.  An empty export is never the answer.
- **The capability table is `yes`.**  `EngineCapability::AccessibilityTree` joins
  the supported set, and the engine capability matrix's `accessibility tree` row for WebKit is
  `yes` with the walk and the probe check as its evidence.
- **The probe is the proof.**

  `webkit-probe` adds "a page's accessibility tree carries the heading, the link
  and the button": it loads a real page, asks the engine for the tree, parses it
  as JSON and requires a `heading` named `Hello heading`, a `link` named
  `A link` and a `button` named `Press me` in it, with the export naming its
  source and not truncated.

  The probe is now 25 checks.
- **No new dependency stack.**  `gio`'s GDBus arrives with `gtk4`; the crate's
  only Cargo change is the workspace's own `serde_json`, which `Cargo.lock`
  already pins.

## Consequences

- **`M-x accessibility-tree` answers on WebKit** with the engine's own tree, and
  the core is unchanged: it already sent the command and reported the tree's
  size, which is why M9's "no core change" criterion still holds.

  The Chromium adapter's row stays `no` with its own evidence, and the host
  command stays engine-neutral for #10's screen-reader run.
- **The row depends on a session that has an accessibility bus.**  A desktop
  does; a bare container may not.

  The engine then refuses in words a person can act on rather than exporting
  nothing, and `maak ci` needs neither the bus nor WebKit.
- **WebKit must publish before the walk.**

  The page's objects appear a moment after a load finishes, so the probe asks
  until the tree has the page in it; the engine does not cache a tree between
  calls, because a stale tree is a wrong answer to "what is on the page now".
- **Cost is linear in nodes, as round trips.**  A node is a handful of D-Bus
  calls; the caps bound the worst case.

  A page with more than 1200 accessible nodes is exported as its first 1200 with
  `"truncated": true`.
- **What the export is not**: it is not an event stream, it carries no geometry,
  no states and no actions.

  A screen reader *acting* on the page — focusing a node, pressing it,
  announcing a change — is the accessibility technology's own channel to the
  bus, not this export's.

## What this does not decide

Chromium's accessibility row and CEF's runtime flag (#31, #10), acting on the
tree (focus, action, events), geometry and states in the export, and a native
WebKitGTK widget in the chrome window (#36) — which would publish the same tree
from a widget that is on screen rather than off it.

## Update 2026-12-16: the pane-hosted shape carries the view's name (#45, ADR-080)

ADR-080's windowed shape hosts each `WebKitWebView` in the chrome window instead
of a window of its own, so the walk now looks for the per-view name on the pane
wrapper: a `gtk::Fixed` with accessible role `Group` and label
`anansi webkit view <n>` around the view.

The name finds a window off-screen and the wrapper in the chrome window, and the
WebKit subtree beneath it is the view's page;
`host/crates/chrome/tests/native_engine.rs` loads two pages with different
headings in one window and requires each export to carry its own (skipping by
name when no accessibility bus is on the session; `dbus-run-session` is enough).
