# anansi — Vision and design: a Lisp machine for the web

*The vision and design of the anansi spec*

> This is part of the anansi spec, whose entry point is [the README](../README.md).  The
> documentation map in the README says which chapter holds what; when the source
> names a chapter's heading -- "the IPC", "the object model" -- it means that
> chapter, wherever it now lives.

# What we are building

anansi is a keyboard-driven browser for people who want to **operate** the web.
A real engine renders the page — Chromium through CEF, WebKit through WebKitGTK
6.0 — and every engine speaks one renderer contract.

A Guile 3 core owns browser policy: buffers, windows, frames, tabs, workspaces,
modes, commands, hooks, prompts, history, bookmarks, sessions, permissions, and
a live REPL.

A Rust host owns the platform: the window, the embedded engine views, input
routing, engine supervision, the derived SQLite index, and the IPC that keeps
the two worlds apart.

Nothing in the frame loop waits on Lisp, nothing in the browser parses HTML, and
nothing in policy branches on which engine is rendering the page.

The idea is a **Lisp machine for the world wide web**: the browser is a
malleable program, not a settings panel.  Every visible thing is a command
reachable by `M-x`, every command has a docstring and a test, and every mode is
a file a person can read, copy and rewrite while the browser runs.

The engine is a replaceable component behind a contract; the browser's behaviour
— its trees, its keys, its history, its data — belongs to the person using it.

## The engine portfolio (fixed at 1.0)

| Engine | Embedding | Status | Milestone |
| --- | --- | --- | --- |
| Chromium | CEF (WebView2 optional on Windows) | **required**: a tier is not finished until Chromium works on it | M0, Linux shipped |
| WebKit | WebKitGTK 6.0 on Linux; WKWebView on macOS | **supported** second engine; absent on Windows | M9 (Linux), M10 (macOS) |
| Servo | `libservo` | **experimental, opt-in**: 0.9 pinned, `servo-runtime` off by default, several capabilities named refusals, never a release gate | M12 (#21, first slice in `v1.1.8`) |
| mock | in-process scripted double | test double only | M0 |

Hard constraints:

- **Chromium ships with us.**  A pinned CEF distribution and its helper binaries
  are a release dependency; Chromium security updates are release work, not an
  afterthought.

  The CEF sandbox is never disabled.  (How the pinned runtime is packaged
  reproducibly is tracked in issue #43; a source checkout may still fetch it
  into a cache as ADR-041 describes.)
- **WebKit is a second engine, not a build requirement.**  WebKitGTK is a system
  library; the adapter compiles only with the `webkit-runtime` feature and a
  machine without its development files still builds the tree and runs the gate.

  Both adapter sandboxes — CEF's and WebKit's bubblewrap — stay on, and
  `WEBKIT_DISABLE_SANDBOX` is never set.  A distribution that cannot run the
  sandbox reports the engine unavailable rather than working around it.
- **One engine contract, no policy branch.**  The core sees an engine name and a
  capability table, never a toolkit.

  Changing a buffer's engine is a command that reloads the page in another
  engine and keeps buffers, modes, history and keys.

  An engine that cannot do a thing refuses with the capability's name and a
  sentence, and the UI degrades explicitly.
- **No nested Wayland compositor, ever.**  The display architecture is a single
  host window holding platform views (a native engine child view, or a texture
  the host composites).

  We do not run stock Chromium as a Wayland client, and we do not reimplement a
  compositor to place it.  The engine keeps its own internal compositing inside
  its own process.
- **Gecko is out of scope.**  It has no supported desktop embedding API and
  supporting it would force a second architecture.

  Servo occupies the experimental open-engine slot; Gecko is not a fallback and
  not a "later".
- **Ladybird** is a distant, unplanned possibility (an external window driven
  over WebDriver) and gates nothing.
- **Platform order**: Linux is the 1.0 tier (M0–M8), macOS 1.2 (M10), Windows
  1.3 (M11), BSD source-build only.  Core, commands, modes and config are
  identical on every tier.
- **Sibling Guile libraries are consumed, not copied.**  `lenkesamler` (MIT)
  supplies the bookmark tree, browser import/export and link checking;
  `araneola` (MIT) supplies URL canonicalisation, robots.txt, link extraction
  and the crawl.

  Both are pinned by tag, reached only through `anansi/internal/*` wrappers, and
  never re-exported by `anansi/api`.

## A session, concretely

- You start `anansi`.  The launcher starts the host and the core as siblings,
  and the window appears without waiting for a page.
- `C-x C-f` (or `o`, or a search string) opens a prompt at the bottom with
  fuzzy completion over history, bookmarks, buffers and engines; `RET` opens
  the selection.
- The page renders in the buffer's engine view.  Scrolling, typing into fields,
  video and canvas behave exactly as in that engine.

  The engine is Chromium through CEF on the Linux tier; WebKitGTK 6.0 is the
  supported second engine behind the same commands, capability table and
  conformance suite.

  Switching a buffer's engine is a command: it reloads the page elsewhere and
  keeps buffers, modes, history and keys.
- `f` labels every visible link and button; `C-s` opens find in the page
  (`M-n` and `C-r` walk the matches, `M-c` and `M-r` switch case and regular
  expressions); `M-x` lists every command with its docstring; `C-h k` says
  what a key runs.
- `C-x b` lists buffers, `C-x 2` splits, and each pane has its own engine view
  and mode line and can hold its own independent buffer (`C-x 4 n`, `C-x 4 f`,
  `C-x 4 b`, or a navigation away from a shared buffer, which forks).

  A mode is a file you can read: it attaches to a buffer, adds keys, hooks the
  events it declared, and can apply document-end or document-start content rules
  through the policy bundle (the host compiles document-start rules into preload
  scripts for engines that advertise the `preload` capability).
- `C-x t 2` opens a tab, `C-x t RET` switches through a prompt that shows the
  tab's place in the tree, and `C-x t v` moves the strip between the top, the
  left and the right.

  A split lives inside a tab, so switching tabs never throws a layout away; a
  link opened from a tab becomes its child, which is what the vertical (tree)
  strip draws.
- `C-x w` switches workspaces; each holds its own tab forest.  Groups are
  named, coloured and collapsible nodes of that same forest, so a group and a
  parent tab are navigated the same way.
- `C-x C-e` evaluates a form in the running core; the REPL is a socket away;
  config reloads without restarting the browser and without losing buffers,
  layout, prompt or scroll positions.
- `C-x h` shows the **visit tree**: what you did from this page, its siblings,
  and the path back to the root.  Going back and then somewhere else adds a
  branch instead of erasing one.
- Bookmarks are a tree of folders and links in one Scheme file that
  `lenkesamler` reads unchanged; importing a browser export and exporting
  HTML, XBEL, Org, Markdown, CSV or JSON are commands.
- `M-x check-bookmarks` and `M-x crawl-site` run as supervised background
  jobs: dead links get marked, a site's outline is collected, and neither
  touches the browser's pages or the frame loop.
- A page that asks for a permission gets the core's stored decision for that
  origin and kind; a page can be inspected when the engine has an inspector; a
  download is written by the host with a safe name and can be cancelled; a
  page's content can be saved as a screenshot or, where the engine has it, a
  PDF.

  Every one of those either works or answers with the missing capability's name
  and a sentence.
- Paging the focused page is `C-v` / `M-v` in emacs and `PGDN` / `PGUP` in every
  scheme; the core sends one `view.command` `scroll` for 90% of the pane's
  height, and the host eases wheel notches and that step over the frame clock
  while trackpad gestures and modified wheels keep the engine's own path
  (ADR-087).

**What runs today (v1.1.20).**  The whole pipeline runs with a scripted engine
and no browser (`maak demo`), with real Chromium through CEF (`maak cef`, and,
since M8-06 made the pinned distribution a package (ADR-088), from an installed
`anansi` with no cache at all, `maak window`, `maak browse`,
`maak conformance-chromium`), with real WebKitGTK 6.0 (`maak webkit`,
`maak webkit-probe`, `maak conformance-webkit`, `maak bench-webkit`,
`maak bench-webkit-native`, or `ANANSI_ENGINE=webkit` with `maak browse` /
`maak window`), and -- experimentally, never a release gate -- with Servo
(`maak servo`, `maak servo-probe`, `ANANSI_ENGINE=servo`, ADR-082).

An engine is also a build preset: `chromium`, `webkit`, `servo` or `all-engines`
on `anansi-host` (or `maak build-chromium` and its siblings), and the default
build carries none.

The WebKit adapter lives in `host/crates/engine-webkit` behind `webkit-runtime`,
is sandboxed, runs the same conformance suite the scripted double and Chromium
pass (with the named skips a real engine cannot fill), and its probe checks
load/type/scroll/find/zoom, frames and pixels, BMP screenshot, headless PDF,
downloads and cancellation, per-origin storage clearing, per-view proxy, a real
block filter, devtools, permissions and document-start preloads.

The core's mode line is drawn from the events the engine reported, whoever the
engine is.  Packaging installs the tree from Guix and Nix, and every release is
reproducible with an SBOM, notes and one version number checked in four places.

The Emacs client's first slice is in since `v1.1.9` (ADR-049, ADR-083): an
opt-in client endpoint the core serves on `client.sock` with its own protocol
version, and `editors/emacs/` reading the session state and running commands by
name, proved without a core by `maak emacs`.

The rest of this chapter is the target the milestones hold us to, not a claim
that every line of it exists yet.  What is missing is named in the section on
where anansi stands and in the issues, not left implicit.

## Non-goals

- Gecko support, and any design that would need it.
- A compositor (nested or otherwise), or stock-system-browser-as-primary.
  Chromium is embedded through CEF and WebKit through WebKitGTK 6.0; that is
  what makes it portable.
- Our own HTML parser, CSS engine, text layout engine or page renderer.
  Reader and small-web modes are content scripts plus engine rendering.
- "The same page in every engine."  We normalise browser behaviour, not page
  pixels.

  Each engine's rendering, codecs and compatibility are its own.
- Faking a capability to make two engines look alike.  A missing capability is
  a tested, named refusal with a sentence; a stub that pretends to render or
  intercept is worse than an honest gap.
- Pixel-identical chrome across platforms.  Same state, different renderers.
- A terminal renderer, WebExtension compatibility in v1, and any young engine
  as a release blocker.
- A browser inside Emacs, and page text rendered in an editor buffer.
  xwidgets are not a supported embedding and never will be: the Emacs client
  (M13, ADR-049) is a remote control that reads the browser's state and runs its
  commands, and the engine still renders in anansi's window.
- A second browser stack behind a capability table: a WebDriver-only adapter
  may be a fallback only if it speaks the same contract, capability audit and
  harness, and only if an ADR says it earns its keep (tracked in #40).
- Crawling the web, building a search index, or ranking pages.  A crawl is a
  user-requested walk of one site, for an outline and a sitemap.
- Scraping page content for display.  The engine renders; background jobs read
  only what they need (links, robots rules, canonical URLs).
- A home-grown bookmark or history file format when a sibling project already
  has one that round-trips.
- A tab-only UI.  The strip is one presentation of a model that also has
  buffers, splits and workspaces; no feature may exist **only** in the strip.
- Automatic tab grouping heuristics.  A mode may group; the browser does not
  rearrange a user's tabs by itself.

## What 1.0 had to show

The 1.x line starts at `v1.1.0` (no `v1.0.0` tag was cut), and M8's remaining
packaging landed in the 1.1.x tags: the pinned CEF runtime in `v1.1.13`, the
Debian and Void recipes, the Flatpak in `v1.1.38`.  The criteria below are the
ones each release is held to; what is not met yet is named in
[the roadmap](roadmap.md).

- Daily driving on Hacker News, GitHub, YouTube, Google Docs (view),
  Wikipedia, a bank and a webmail: video plays, forms submit, IME works,
  downloads work, a crashed tab recovers.
- URL to interactive page: the engine's own first paint plus < 150 ms of
  browser overhead.  Scrolling and video at the display refresh rate.
- Chrome input latency p95 < 16 ms; zero Lisp in the frame loop (tracing
  proves it).
- A new mode can be written, loaded and tested in under 30 minutes using only
  this README and the generated API docs.
- The core can be killed and restarted without losing buffers or windows; an
  engine can be killed and restarted without losing the browser.
- Every user-visible behaviour is a command reachable by `M-x`, documented by
  a docstring, and covered by a test at the right layer.
- Two real engines pass one contract: Chromium on Linux, and WebKitGTK 6.0 as
  the supported second engine, each answering the same conformance checks and
  probe for what it claims, with every remaining gap a named, tested refusal
  and every capability declared before it is asked for.
- Swapping a buffer's engine preserves buffers, modes, history and keys, and
  the core's policy code has no branch on the engine's name.
- Neither optional engine is a build requirement of the gate: `maak ci` is
  green on Linux with no browser installed, CEF-free and WebKit-free, and each
  real-engine job prints a named skip when its engine is absent rather than
  reporting a silent pass.
- Both engines' sandboxes stay on and neither is ever disabled to make a test
  pass.
- The visit tree answers "where did I go from here?" after a day of browsing,
  and exporting it and re-importing it yields the same tree.
- 50 tabs across two workspaces, half of them unloaded, survive a restart with
  their splits, groups, tree order and scroll positions intact.
- The bookmarks file is read and written by `lenkesamler` unchanged, and a
  Firefox/Chromium export imports with its folders and tags intact.
- The installed program answers `anansi --version`, `anansi-host --version`
  and `anansi --doctor` from a package (Guix, Nix and a distribution
  repository package), with one version number checked across the tree.

## Where anansi stands at v1.1.0

**The spine works.**

The launcher starts a Guile 3 core and a Rust host as siblings (ADR-043); the
core owns buffers, windows, frames, tabs, workspaces, modes, commands, hooks,
prompts, the visit tree, bookmarks, sessions, permissions and a live REPL; the
host owns the window process, the view backends, input routing, the compiled
keymap, the derived SQLite index, downloads, jobs, the engine supervision and
the IPC the two halves speak.

The protocol is schema-checked, fuzzed, bounded and versioned; the platform
trait covers Linux, macOS and Windows crates with the macOS one answering its
Library paths and POSIX capabilities (ADR-096) and the macOS framework services
and Windows stub still refusing by name; a port contract freezes the state line
and policy bundle; budgets gate the host seams; the release ritual produces
reproducible artifacts and an SBOM; and the tree installs from Guix and Nix.

**The engine story is real, and honest.**

Chromium through CEF is the required engine on Linux and answers the engine
capability matrix row by row with tests and evidence; its only remaining named
gap is document-start preloads, its devtools are `yes` since `v1.1.11` (CEF's
`ShowDevTools` window, ADR-086), its permission request path is `yes` since
`v1.1.7` (M6-01c, #30) and its page accessibility tree is `yes` since `v1.1.8`
(CEF's accessibility handler, ADR-081).

WebKitGTK 6.0 is the supported second engine on Linux: an in-process GTK 4 view
whose frames reach the window on the page surface (ADR-064) when there is no
window, and a `WebKitWebView` in the chrome window's own page area when there is
one (ADR-080); per-view sessions; and a capability- matrix audit of its own —
devtools, permissions, document-start preloads, print (BMP and headless PDF) and
the page's accessibility tree (read from the session's AT-SPI bus, ADR-067) are
`yes`; navigation and request rules are `negotiated`, the latter because
WebKit's content blocker applies block and allow rules with path, page-domain,
party and resource-type triggers, while upgrade, redirect, headers and rules
combining included and excluded page domains are refused by name (ADR-068,
ADR-103).

Both engines are driven by the same conformance suite and the same host and core
without a core branch.

The contract gained a `preload` capability and `Engine::set_preload_scripts` for
document-start content rules (ADR-065); Chromium still refuses a document-start
rule by name, the mock supports it for host tests, WebKit implements it with
`WebKitUserScript` at document start.

**What is still missing, named rather than implied.**
- **M9 (WebKit on Linux)** is closed: the headless PDF writer (#34) landed in
  v0.45.0, the page's accessibility tree (#35) in v0.46.0, request rules beyond
  block (#37) in v0.47.0 (ADR-068), the content-blocker store, ITP and the
  ephemeral-session checks (#39) in v0.48.0 (ADR-069), the WebKit budgets (#38)
  in v0.51.0 (ADR-072), video, IME, fractional scaling and memory (#41) and the
  `webkit-webdriver` decision (#40) in v0.53.0 (ADR-075, ADR-076, ADR-078), and
  the native widget in the chrome window (#36) in v1.1.0 (ADR-080), and #45 gives
  each pane wrapper a per-view accessible name so the native shape exports the
  page's tree too (off-screen the view's own window carries the name).
- **M6 (Chromium parity):** making the Chromium conformance suite a required CI
  gate (#2, blocked by the runner image #28); Chromium's own permission prompt
  and decision path (#30, M6-01c) settled in `v1.1.7`.  The headless
  `view-frame` real-page check (#4) closed in `v0.54.0`.
- **M7 (performance, accessibility, hardening):** the engine page accessibility
  export and a real screen-reader run (#10) settled in `v1.1.8` -- Chromium's
  tree comes from CEF's accessibility handler (ADR-081) and the chrome is read
  over the accessibility bus by the smoke test.

  M7-04 (#11) settles with ADR-084: the window consults the core's claims before
  its input method, WebKit draws the pre-edit and inserts the commit through a
  page-owned `WebKitInputMethodContext`, the display's scale and monitors travel
  from the window to the host so pages render at device pixels rather than
  resampled bitmaps, and `resources/fixtures/bidi.html` is the bidi fixture the
  probe lays out.

  The non-P0 security follow-ups (#42) closed in `v0.54.0` (ADR-079), with R-4's
  client-wire half in #22 (M13).
- **M8 (packaging and 1.0):** a reproducible package for the pinned CEF
  runtime (#43), a distribution-repository package (#44), and a CI runner
  image that carries the toolchain the gate names (#28).
- **Post-1.0:** macOS (#19) and Windows (#20) have not started; the Emacs Lisp
  client (#22, ADR-049) has its first slice since `v1.1.9` (the core's client
  wire and the Emacs client in `editors/emacs/`, ADR-083) with the rest of M13
  open; the experimental Servo adapter (#21, M12) has its first slice since
  `v1.1.8` -- an opt-in `libservo` 0.9 adapter on a software rendering surface,
  honest about every gap, never a release gate (ADR-082).

  The engine presets land beside it: `chromium`, `webkit`, `servo` and
  `all-engines` pick what a build carries, and the default carries none.

## The next slices, in order

The task list lives in GitHub issues, each with a scope and a "done when";
this is the order the tree expects them to be taken.  One task is one branch
and one pull request; a decision that changes an interface is an ADR first;
`maak ci` is green at every step, and each engine task also runs its
conformance suite.

1. **Close the loose ends the Linux line left in M6/M7/M8**, in parallel where
   they do not touch the same seam.

   M9 closed in `v1.1.0` (#36, the native widget, ADR-080; #45 closed its last
   named gap by labelling each pane wrapper so the native shape exports the
   page's tree).  The blockers left in this item:

   - #2 M6-02 and #28: provision the byggsteg runner image so the Gates job and
     the Chromium conformance job run the pinned distribution instead of
     skipping; a planted adapter regression then fails the job as #2 asks.
   - #30 M6-01c: settled in `v1.1.7` -- Chromium's permission request crosses to
     the core as `view.permission-request` and the core's
     `view.permission-decision` comes back through `apply_permission`.
   - #10 M7-03: settled in `v1.1.8` -- Chromium's page tree comes from CEF's
     windowless accessibility handler (ADR-081) and the chrome's screen-reader
     run walks the accessibility bus (a named skip in a session without one).
   - #11 M7-04: settled (ADR-084) -- the window's two-pass input method (the
     host's claim set first, then its GTK context, and the page owns the
     pre-edit drawing), the display's scale and monitor model, and the bidi
     fixture.
   - #43 M8-06 and #44 M8-07: package the pinned CEF runtime reproducibly and
     add at least one distribution-repository package that passes the same smoke
     questions.

   What remains outside CI is named in the matrix: a physical second monitor and
   a real ibus/fcitx service.
2. **Then the post-1.0 line**: M10 macOS (#19), M11 Windows (#20), the rest of
   M12 Servo (#21, experimental and never a gate -- its first slice is the
   opt-in adapter of `v1.1.8`, ADR-082), M13 the Emacs Lisp client (#22).

**What does not change while we do it:** the engine renders and the browser
never parses HTML; no Lisp on the frame or input path; one writer per state;
capabilities before assumptions, with a test and a sentence per gap; the
sandbox on for both real engines; the gate green with no browser installed;
and one public Scheme API generated from docstrings that are tested.
