# anansi — Comparison: anansi, Nyxt 5 and other browsers

*anansi beside the browser it is closest to, and the rest of the field*

> This is part of the anansi spec, whose entry point is [the README](../README.md).  The
> documentation map in the README says which chapter holds what; when the source
> names a chapter's heading -- "the engine capability matrix", "element hints" --
> it means that chapter, wherever it now lives.

# The short version

| Browser | Renderer | Policy | Notes |
| --- | --- | --- | --- |
| **anansi** | Chromium through CEF required, WebKitGTK 6.0 supported, Servo experimental | Guile 3 Scheme in a core process of its own | the subject of this chapter |
| **Nyxt 5** | Chromium through CEF by default; WebKitGTK selectable | Common Lisp on SBCL, in the browser's own image | the browser anansi is closest to |
| **qutebrowser** | QtWebEngine (Chromium), QtWebKit optional | Python and Qt stylesheets | keyboard-driven, configuration as code |
| **Vimium, Vimium C, Tridactyl** | the host browser's | a JavaScript WebExtension | a keyboard layer, not a browser |
| **luakit, vimb, surf** | WebKitGTK | Lua, a config file, or `config.h` and a recompile | minimal browsers |
| **Emacs EWW** | shr, an HTML renderer in Emacs; no JavaScript | Emacs Lisp | a browser in an editor buffer |
| **Firefox, Chromium, Brave, LibreWolf** | Gecko, Blink | WebExtensions and a settings UI | where anansi's engine comes from |
| **Ladybird** | its own LibWeb | in development | a new engine, not a policy layer |

# anansi and Nyxt 5

Both browsers render with a real engine and keep their policy in a Lisp a person
edits while the browser runs.  Both reach every behaviour through a named command
with a docstring, label links for the keyboard, ship Emacs and vi key schemes, and
treat an extension as a file rather than a package from a store.

What Nyxt 5 is below is read from its release notes for 5.0.0 to 5.4.0 (November
and December 2026) and from the repository at 5.4.0.  What anansi is comes from
this tree.

## What they share

- **A command palette over everything.**  Nyxt's `execute-command` and anansi's
  `M-x` filter the live registry as you type and take arguments in further
  prompts.
- **Modes as values.**  A Nyxt mode attaches to a buffer, adds keys and hooks; an
  anansi mode is a value with a keymap, a priority, the events it wants, the
  capabilities it may ask for, and the rules it compiles for the host.
- **Element hints.**  Nyxt's `hint` labels the links and controls the page shows;
  anansi's `hint` does the same, painting the labels in the page so both engines
  draw them identically (ADR-094).
- **The page's outline.**  Nyxt's `jump-to-heading` and `jump-to-heading-buffers`,
  anansi's `jump-heading`.
- **Self-description from the running image.**  `describe-command`,
  `describe-key`, `describe-mode`, a list of every binding in force.
- **Emacs, vi and CUA key schemes**, with Emacs as the default in both.
- **Multiple marking.**  Rows in a prompt can be marked and the command runs on all
  of them (Nyxt's "multiple marking", anansi's `prompt-toggle-mark!`).
- **Bookmarks with tags, and import from another browser.**
- **Free software, packaged for Guix and Nix** in both cases.

## The difference that shapes the rest: one image against three processes

Nyxt is a single SBCL image.  Buffers, modes, prompts, history and the renderer's
own objects live in the same Lisp process, and since 5.0 the CEF message loop runs
on that process's main thread.  The renderer's window, browser and buffer classes
are installed into Nyxt's own class hierarchy, so a buffer is a Lisp object and a
page is a slot on it.

anansi splits the same work across processes on purpose
([the architecture](architecture.md)): a Rust host owns the platform (the window,
the engine, the frame clock, the input router, the compiled keymap, the derived
SQLite index), a Guile 3 core owns the policy (buffers, windows, frames, tabs,
modes, commands, hooks, prompts, the visit tree, bookmarks), and the window is a
third process while it is open, because GTK 4 and CEF's message pump both want the
main thread (ADR-043).

The split buys three things.  No Lisp runs in the frame loop or on the input path:
typing is routed in Rust against a keymap the core compiled.  The core can be
reloaded from source, or die and be restarted, without the window going away.  And
an engine is a crate and a capability table, not a class the rest of the browser
inherits from.

It costs two things.  A command that touches the page is a message to the host and
a script in the view, where Nyxt makes a function call.  And there is a protocol
between the halves that has to be versioned, schema-checked and fuzzed
([the port contract](port-contract.md)).

## Renderers

Nyxt 5 renders with Chromium.  The 5.0.0 release added a CEF renderer and made it
the default; the Electron renderer was removed, and WebKitGTK remains available by
setting `NYXT_RENDERER` to `gtk` at build time.  Nyxt 5 also loads unpacked
Chromium extensions (Manifest V2 and V3), which the CEF renderer brought with it.

anansi requires Chromium in the same way, and has since 1.0: a pinned CEF
distribution ships as a release dependency, and the sandbox is never disabled.
WebKitGTK 6.0 is a supported second engine rather than a build option -- the gate
builds without either engine, and `anansi --capabilities` prints the capability
matrix row by row with the evidence behind each answer.  Servo is an experimental,
opt-in adapter that is never a release gate (ADR-082).

The difference is in what happens when an engine cannot do something.  Nyxt 5's
5.0.0 notes remove `force-https-mode`, `proxy-mode`, `no-webgl-mode`,
`no-script-mode` and `certificate-exception-mode` along with the Electron
renderer.  anansi has those modes and a proxy context per view ([Tor](https://www.torproject.org/)
or direct), certificate exceptions, and per-site permissions; where WebKitGTK
cannot honour a rule -- `upgrade`, `redirect`, `headers`, rules that combine
included and excluded page domains -- anansi refuses it by name with the
capability's name and a sentence.

## The language and the configuration

Nyxt is Common Lisp.  Its configuration is Lisp in the config directory, its
classes are CLOS classes and its commands are CLOS generic functions.

anansi is Guile 3 Scheme, configured with `(anansi!)` forms that only name rows
from an inventory in `config/key-specs.scm` -- name, type, default, clamp,
documentation.  The docs-consistency gate fails when the manual's settings table
disagrees with that inventory, so a setting has one home.  `(anansi api)` is the
public surface: the docs gate refuses any exported procedure without a docstring,
and `docs/api.md` is generated from the live module.

Both reload: Nyxt by redefining in the running image, anansi by reloading the
core's modules from source and re-applying `config.scm` with `M-x reload-config`,
which keeps buffers, layout and scroll positions.

## Tabs, panels and history

anansi's tabs are a forest per workspace: a tab opened from another is its child,
groups are named, coloured and collapsible nodes of the same forest, closing is
undoable, and an unloaded tab keeps its modes and history and reloads when you
activate it.  A split lives inside a tab, so switching tabs never loses a layout.

Nyxt 5's model is buffers reached by name, with splits in a window and, since 5.1,
**panels**: a buffer list, a history list, a buffer's own history, bookmarks, a
minimap of the page, the page's outline, and an annotation list, all beside the
page and resizable.  anansi has none of those panels, and no equivalent of the
minimap or the annotation list.

anansi's history is a **visit tree**: going back and then somewhere else adds a
branch instead of truncating one, and a buffer's back and forward are a cursor
over a path in it.  Nyxt 5's buffer history lists the last hundred visits of a
buffer with a preview (5.4.0); its 5.0.0 notes say the README no longer advertises
history as a tree.

## What Nyxt 5 has and anansi does not

| Nyxt 5 | anansi |
| --- | --- |
| side panels: buffers, history, bookmarks, minimap, outline, annotations, hotkeys | no panels |
| a terminal: a shell on an in-process pseudoterminal, drawn with libghostty, with a copy mode | none |
| annotations on pages | none |
| nosave (private) buffers | none |
| an MCP server (5.3.0) | none |
| unpacked Chromium extensions, Manifest V2 and V3, with `install-web-extension` | no WebExtensions; a mode is a Scheme file |
| ten themes, and the Settings page that lists them | light, dark or system, over faces you rewrite |
| an authenticator (TOTP, 5.0.0) | passwords through pass, KeePassXC and 1Password |
| built on SBCL 2.6.10, with a debugger and an inspector in the browser's image | the core can be attached to from a REPL; the image is not the browser |
| AppImage, a signed macOS app bundle, Flatpak | Guix, Nix, Debian, Void, Flatpak, and `maak install` from a checkout |
| macOS, with a CUA scheme that binds Command | no port; the macOS crate answers its library paths and refuses its framework services (ADR-096) |
| Windows (announced as in development) | a compile-checked stub |
| a longer history and a much larger user base | released 1.x on Linux since `v1.1.0` |

## What anansi has and Nyxt 5 does not

- **Per-site modes from the configuration.**  `auto-rules` (ADR-109): a row of
  `"PATTERN mode ..."` lines, each a host (covering its subdomains) or a URL
  prefix, applied when a page commits and on a reload.  A mode a rule turned on is
  turned off again on a page that no longer matches; a mode you toggled by hand is
  never taken away.  Nyxt 3 had auto-rules; 4.0 and 5 dropped them, and the
  difference in anansi is that the rule is a configuration row rather than a
  Lisp predicate.
- **A proxy context per view**, and certificate exceptions, and `force-https`,
  `blocklist`, `no-image`, `no-script` and `no-webgl` modes -- the five Nyxt 5
  removed in 5.0.0, which anansi ships as files under `core/anansi/modes/`.
- **A second engine through one contract.**  Both engines pass the same
  conformance suite and probe; a buffer can be switched from WebKit to Chromium
  and keep its buffers, modes, history and keys, and no policy branches on the
  engine's name.
- **A history that branches.**  The visit tree is a tree in the data model, not a
  list with previews.
- **The gate.**  A frozen port contract, the conformance suite, budget ceilings, a
  protocol fuzz corpus, a soak, an SBOM and a byte-reproducible release run
  ([the quality chapter](quality.md)).
- **An editor client on a socket of its own.**  `client.sock` is a versioned,
  token-checked protocol with a projection of the session; `editors/emacs/` is the
  client, byte-compiled and tested against a protocol double with no core
  ([the manual](manual.md)).

# The rest of the field

## qutebrowser

The closest thing outside the Lisp world: a keyboard-driven browser with a command
line over everything, hints, tabs and a configuration that is code.  It is a
Python application over Qt and QtWebEngine, and its configuration is Python plus
Qt stylesheets, re-sourced when you ask.  anansi's disagreement is not about the
keys; it is that anansi's policy is a separate process that reloads from source,
its engines are behind a capability table rather than Python branches, and its
engine contract is something a conformance suite can fail.

## The keyboard layers: Vimium, Vimium C, Tridactyl

WebExtensions for Firefox and Chrome that add vi-like keys, element hints and a
command line.  They are what most people mean by a keyboard-driven browser.  What
they cannot be is the browser's policy: they see what a WebExtension API exposes,
and the engines, the request path, the profile, the proxy and the certificate
store stay the host browser's.  anansi's hints follow Nyxt's hints, Nyxt's follow
Vimium's, and Vimium's follow Emacs's `ace-link`.

## luakit, vimb, surf

Small WebKitGTK browsers whose configuration is a Lua file, a config file, or
`config.h` and a recompile.  They are the shortest proof that a browser's policy
can be a file, and anansi takes that part.  They have no policy process apart from
the display, no model of tabs richer than a list, and one renderer: when WebKit
cannot do something there is no capability to name.

## Emacs EWW

EWW renders HTML into an Emacs buffer through shr and has no JavaScript engine.
Reading documentation in it is pleasant and it cannot run the web anansi's engines
run.  Emacs ships a WebKit widget, and anansi lists a browser inside Emacs as a
non-goal ([the design](design.md)): the Emacs client in `editors/emacs/` reads the
session and runs commands by name, gets no pixels, reads no page text and writes no
tree, and the page stays in anansi's window.

## Firefox, Chromium, Brave, LibreWolf

anansi's Chromium comes from the same codebase, and these are the browsers most of
its users' tabs are in today.  They have WebExtensions, a settings UI, sync, DRM
and a security team; anansi has a live Lisp for policy and no settings page.  Gecko
is out of scope ([the design](design.md)): it has no supported desktop embedding
API, and supporting it would force a second architecture.

## Ladybird and Servo

Both write their own engine -- LibWeb and Servo -- and neither is a policy layer.
anansi treats a young engine as an adapter with a capability table: Servo is
opt-in, experimental and never a release gate (ADR-082), and Ladybird is an
unplanned possibility that gates nothing.

# What anansi does not claim

- **No macOS and no Windows.**  Linux is the tier-1 platform.  The macOS crate
  answers its library directories and its POSIX capabilities and refuses its
  framework services by name (ADR-096); Windows is a compile-checked stub.
- **The engines are not interchangeable in pixels.**  anansi normalises browser
  behaviour, not page pixels.  Chromium has no document-start preload; WebKitGTK
  refuses `upgrade`, `redirect`, `headers` and rules that combine included and
  excluded page domains, does not draw a pre-edit in a page, and skips video on a
  WebKitGTK without GStreamer's good plugins.
- **No WebExtensions**, in 1.x or planned for it.
- **No terminal, no panels, no minimap, no annotations, no MCP server.**  Nyxt 5
  has all five; anansi has the tab strip, the mode line, the echo area and prompts.
- **No browser inside Emacs**, and no HTML parser, CSS engine, text layout or
  compositor of its own.
- **Not as old as Nyxt.**  Nyxt 5 is the fifth major line of a browser that has
  been public since 2018, with a larger user base and more third-party modes.

# Where each of these is the better choice

- **Nyxt 5**, for panels, a terminal in the browser, annotations, private buffers,
  WebExtensions, or macOS today.
- **qutebrowser** or **Vimium C**, for a keyboard-driven browser without a Lisp
  toolchain, and on a platform anansi does not ship on.
- **luakit or surf**, for a browser whose whole source you can read in an afternoon
  with no Lisp process in the middle.
- **EWW**, for a text page inside Emacs.
- **anansi**, for Chromium and WebKitGTK behind one contract, tabs that are a tree,
  a Lisp that reloads while the window stays up, per-view proxy contexts, and a
  browser whose behaviour is a file you own.
