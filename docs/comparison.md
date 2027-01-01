# anansi — Comparison: anansi, Nyxt and other browsers

*Where anansi sits beside the browsers it borrows from*

> This is part of the anansi spec, whose entry point is [the README](../README.md).  The
> documentation map in the README says which chapter holds what; when the source
> names a chapter's heading -- "the engine capability matrix", "element hints" --
> it means that chapter, wherever it now lives.

# What this chapter is, and how to read it

Anansi is not the first keyboard-driven browser, and it is not the first browser
written in a Lisp.  Nyxt came first to both, and the browsers that came before
Nyxt -- Conkeror, uzbl, vimperator, Emacs's own EWW -- are the reason a keyboard
user has habits at all.  This chapter says where anansi stands beside them, at
length for Nyxt because that is the browser anansi is closest to, and in one
paragraph each for the rest.

Two rules hold the chapter honest.

**What anansi does is quoted from this tree.**  The claims about anansi are the
ones [the design](design.md), [the architecture](architecture.md) and
[the manual](manual.md) make; where a fact has an answer a reader can check
without trusting prose, it names the answer -- `anansi --engines`,
`anansi --capabilities`, `anansi --doctor`, or a task in
[the repository layout](repository.md).

**What another browser does is quoted from its own documentation**, as this
project's author read it.  Browsers move: a claim about Nyxt or qutebrowser can
go stale without anything in this tree changing, and where the two disagree the
other project's manual is right.

A comparison is not a scoreboard.  Every browser here answers a question well,
and the questions differ.  Anansi answers "what if the browser were a program I
can rewrite while it runs, with a real engine underneath?" -- and this chapter
says what that answer costs as well as what it buys.

# The short version

| Browser | Engine(s) | What its policy is | Where it differs from anansi |
| --- | --- | --- | --- |
| **anansi** | Chromium through CEF, WebKitGTK 6.0, experimental Servo, a mock double | Guile 3 Scheme in a core process of its own | it is the subject of this chapter |
| **Nyxt** | WebKitGTK, behind a renderer abstraction since Nyxt 3 | Common Lisp on SBCL, in the browser's own image | one Lisp image instead of three processes; one supported renderer instead of a required engine |
| **qutebrowser** | QtWebEngine (Chromium), optionally QtWebKit | Python and Qt stylesheets, re-sourced from the browser | a program configured in Python rather than a browser that reloads its own behaviour from source |
| **Vimium, Vimium C, Tridactyl** | the host browser's, through WebExtensions | a JavaScript extension, and for Tridactyl a native messenger | they add a keyboard layer to a browser that keeps its own policy |
| **luakit, vimb, surf** | WebKitGTK | Lua, or a config file, or `config.h` and a recompile | minimal browsers whose policy is the program |
| **Emacs EWW** | shr: HTML rendered into an Emacs buffer, no JavaScript engine | Emacs Lisp | EWW renders an editor buffer; anansi renders a page in a real engine and talks to Emacs as a client |
| **Firefox, Chromium, Brave, LibreWolf** | Gecko, Blink | WebExtensions and a settings UI | they are the browsers anansi takes its engine from, and its keys from Emacs |
| **Ladybird** | its own LibWeb | in development | a new engine, not a new policy layer |

# anansi and Nyxt

Nyxt is the browser anansi is closest to in spirit (ADR-094 says so where it
borrows Nyxt's element hints).  Both are free software browsers whose behaviour
is a Lisp program a person edits: both put a command palette over every
operation, both label the page's links for the keyboard, both ship modes as
values you attach to a buffer, and both refuse to hide policy in a settings
dialog.  A reader who knows Nyxt will read anansi's Scheme quickly; a reader who
knows anansi will find Nyxt's manual organised the way they expect.

The differences are not in what you can ask the browser to do.  They are in what
the browser *is* when it does it.

## What the two share

- **The browser is a program, not a panel.**  Nyxt's commands, modes, hooks and
  prompts are Common Lisp; anansi's are Scheme in
  [the extensions chapter](extensions.md)'s sense: `define-command`,
  `define-mode`, `define-key`, hooks and a prompt stack.
- **A command palette over everything.**  Nyxt's command prompt and anansi's
  `M-x` both list the live registry with docstrings, filter as you type and
  take arguments through further prompts.
- **Element hints.**  Nyxt's `hint` labels the page's links and controls for one
  keystroke; so does anansi's `hint`, with the labels painted by the page itself
  so every engine draws them the same way (ADR-094).
- **The page's outline for the keyboard.**  Nyxt's `jump-to-heading` is
  anansi's `jump-heading`: the headings of the page as rows a prompt offers.
- **Modes as values.**  A Nyxt mode attaches to a buffer, adds keys and hooks;
  an anansi mode is a value with a keymap, a priority, the events it wants, the
  capabilities it may ask for and the rules it compiles for the host.
- **Per-site modes.**  Nyxt's auto-rules turn modes on for the URLs they match;
  so does anansi's `auto-rules` row (`"example.com reader"`), read at start-up and
  on a reload and applied whenever a page commits, with `auto-rule-add`,
  `auto-rule-delete` and `list-auto-rules` beside it (ADR-109).  The one
  difference in the model is what a page that stops matching does: anansi turns
  off the modes a *rule* enabled and leaves a mode you toggled by hand alone.
- **Emacs first, vi available.**  Both default to Emacs keys and offer a vi
  scheme; both are for people who already live in an editor.
- **Free software, packaged for Guix and Nix.**  Both are in Guix, both have a
  Nix flake, both install from a distribution package or a Flatpak.
- **Bookmarks and history as data you own.**  Both keep them on disk in a format
  the project documents, and both let you export and import.

## Where they part: one image, or three processes

Nyxt is a Lisp image that is the browser.  Its Common Lisp runtime on SBCL holds
the buffers, the modes, the history and the policy, and it drives the GTK and
WebKitGTK library in the same process: the Lisp object and the page are in one
address space.

Anansi splits the same responsibilities across processes on purpose
([the architecture](architecture.md)).  A Rust **host** owns the platform: the
window, the embedded engine, the frame clock, the input router, the compiled key
map, the derived SQLite index and the socket to the other half.  A Guile 3
**core** owns the policy: buffers, windows, frames, tabs, workspaces, modes,
commands, hooks, prompts, the visit tree, bookmarks and the REPL.  And the
window is a third process while it is open, because GTK 4 and CEF's message pump
both need the main thread (ADR-043).

What the split buys:

- **Nothing in the frame loop waits on Lisp.**  Typing never crosses into
  Scheme: the host routes keys against a key map the core compiled and the input
  path is Rust.  No Guile garbage collection can pause a page.
- **The core can die or reload without the window going away.**  Reloading a
  mode is a reload of the core's modules from source, not a patch to a live
  image; the window, the engine and the pages stay up.
- **An engine is not a branch.**  Adding one adds a crate and a capability table
  (see the next section), not a condition in `buffer-load`.

What the split costs, and what Nyxt therefore does better:

- **Immediacy.** In Nyxt the command you type, the function you redefine and the
  object you inspect are in one image: a SLY session can be attached to the
  running browser over Nyxt's SLYNK server, and the browser is the debugger.  In
  anansi the REPL is a socket to a different process than the engine, and
  patching one function inside the running core is a `M-x` away but not the
  same thing as evaluating a `defun` in the browser's own image.
- **Fewer moving parts.** One image, one socket, one supervisor is less code
  than a launcher, a host, a window and a core with a versioned protocol between
  them.  Anansi pays for that protocol with a schema, fixtures, a fuzz corpus
  and a port contract ([the port contract](port-contract.md)).
- **Round trips.** A command that reads the page is a message to the host and a
  script in the view; in an image that holds the view, it is a function call.

Both designs are deliberate, and neither is a superset: this is the decision
that most separates the two browsers.

## Where they part: the engine

Nyxt renders with WebKitGTK through GTK.  Nyxt 3 introduced a renderer
abstraction so the rendering half is not hard-wired, and that work is where
Nyxt's own roadmap continues; the renderer you get is WebKitGTK.

Anansi has a **required** engine and a **portfolio**:

- **Chromium through CEF** is the engine a tier is not finished without: a
  pinned CEF distribution and its helper binaries ship as a release dependency,
  and the sandbox is never disabled.
- **WebKitGTK 6.0** is the supported second engine on Linux, as an
  in-process view whose native widget sits in the chrome window's page area
  (ADR-080), with a capability audit of its own.
- **Servo** is an experimental, opt-in adapter (`libservo` 0.9, the
  `servo-runtime` feature off by default), never a release gate, honest about
  every gap it has (ADR-082).
- **A mock** is the scripted double the gate runs the engine contract against.

One `Engine` contract hides the difference, and no policy in the core branches
on the engine's name.  A capability an engine lacks is a named, tested refusal
with a sentence, not a stub that pretends; `anansi --capabilities` prints the
whole matrix with the evidence behind each row, and `anansi --engines` says what
this build carries.

The trade is plain.  Anansi gets Chromium's compatibility (video, video
conferencing, complex web apps), a second engine that proves the contract is a
contract, and a capability table a user can read before they are surprised.  It
also carries a browser's worth of third-party code as a release dependency and
inherits Chromium's security cadence as release work.  Nyxt carries WebKitGTK
as a system library and installs smaller.

## Where they part: the language

Nyxt is Common Lisp and anansi is Guile 3 Scheme.  Both are Lisps a person can
extend in, and the two differ exactly where a browser's extension language is
interesting.

- **The dialect and the module system.**  Nyxt is one image's package and class
  system: `defmethod`, CLOS classes, special variables.  Anansi is Guile's
  module system with a checked public surface: `(anansi api)` is the only stable
  import, records carry their own predicates and accessors, and the docs gate
  refuses an exported procedure without a docstring.
- **Configuration is declared, not just evaluated.**  Anansi's settings are an
  inventory of rows -- name, type, default, clamp, documentation -- in
  `config/key-specs.scm`, and the docs-consistency gate fails when the manual's
  settings table disagrees with the inventory.  A Nyxt setting is a slot with an
  initform, which is more flexible and has no second copy to drift, because it
  has no generated table to drift from.
- **Reloading.**  Anansi's core reloads its modules from source while the window
  stays up, and `M-x reload-config` applies an edited `config.scm` at once.  In
  Nyxt a redefinition lands in the running image, which is the stronger version
  of the same idea.
- **The client.**  Anansi's Emacs support is an opt-in client endpoint on
  `client.sock` (ADR-049, ADR-083): Emacs reads a projection of the session and
  runs commands by name, and renders nothing.  Nyxt's Emacs story is the other
  way round -- Emacs is the editor that attaches to Nyxt, not a client the
  browser knows about.

## Where they part: the state a browser owns

- **Tabs are a tree.**  Anansi's tabs are a forest per workspace: a tab opened
  from another is its child, groups are named, coloured and collapsible interior
  nodes of the same forest, and the strip is one of four presentations of that
  model (horizontal, vertical left, vertical right, off).  Closing pushes onto a
  twenty-deep reopen stack, and an unloaded tab keeps its buffer, cursor, modes
  and history and reloads on activation.

  Nyxt's model is buffers in a window's pane tree, with the prompt as the index:
  you reach a buffer by naming it, not by finding it in a strip.
- **The visit tree.**  Anansi's history is a tree of visits, not a list: going
  back and then somewhere else adds a branch, a buffer's back and forward are a
  cursor over a path in it, and exporting and re-importing yields the same tree.
- **Splits inside tabs.**  A split lives in a tab's frame, so switching tabs
  never throws a layout away, and each pane can hold its own independent buffer.
- **Modes that state rules instead of running code.**  An anansi mode does not
  sit on the request or content path.  It states rules -- block, allow, upgrade
  or set headers on a request; a stylesheet or a script for content; selectors
  to include or exclude from hinting -- and the host applies them.  A rule the
  host cannot apply is refused where the mode is defined, because a policy that
  silently does nothing is worse than a missing feature.
- **Adblocking from standard lists.**  The `adblock` mode compiles Adblock
  Plus/EasyList sheets, hosts files and bare hostnames in the core into
  engine-neutral block, allow and element-hiding rules (ADR-103), and its report
  names the rule classes the engine contract cannot apply yet.

## Where they part: the data formats

Anansi writes its own data as Scheme and reads other people's:

- **Bookmarks** are one `lenkesamler` file, read and written unchanged by that
  sibling project, and importing a browser export and exporting HTML, XBEL, Org,
  Markdown, CSV or JSON are commands.
- **A crawl** of one site becomes an outline and a sitemap through `araneola`,
  as a supervised job that never touches the frame loop.
- **Passwords** come from an injected backend: `pass`, KeePassXC's CLI and
  1Password's, each an adapter behind one interface (ADR-054, ADR-105),
  matched on the canonical website origin.
- **A proxy context** is a core value a view is turned with -- Tor or direct --
  rather than a global switch (ADR-055).
- **The index** is SQLite, and it is derived: rebuildable, never the truth,
  never queried with SQL from Scheme.

## Where they part: the platform, the licence, the packaging

| | anansi | Nyxt |
| --- | --- | --- |
| Licence | MIT | GPL-3.0 |
| Implemented in | Rust host, Guile 3 core | Common Lisp on SBCL, with GTK and WebKitGTK through FFI |
| Tier-1 platform | Linux | Linux (and the BSDs) |
| Other platforms | macOS and Windows crates exist and refuse their services by name (ADR-096); no port yet | macOS support has come and gone across major versions |
| Packaging | Guix, Nix, Debian, Void, Flatpak, and `maak install` from a checkout | Guix, Nix, Flatpak and distribution packages |
| WebExtensions | not in v1, and a named non-goal | no |
| Maturity | pre-1.0, experimental, two engines behind one contract | a longer history, a released 3.x line and a wider user base |

## What Nyxt has that anansi does not

- **An image you can debug.**  A live CLOS image with the inspector, the
  debugger and the condition system behind it is a different kind of hackable
  than a module that reloads from source.
- **One renderer, delivered.**  Nyxt ships one engine and makes it work: no
  capability matrix, no per-engine refusals, no "which engine did I build".
- **Years of users.**  A larger mode collection written by other people, a
  longer issue history and more of the failures a browser only learns from a
  crowd.
- **Batteries a first-time user notices.**  Nyxt's own manuals, its status and
  message buffers and its prompt ergonomics have had more hands on them.

## What anansi has that Nyxt does not

- **Chromium as a first-class engine.**  Sites that only work in Blink work here,
  and a second engine behind the same contract is the price of admission for the
  first one.
- **Policy in a process that can crash.**  The core restarts without losing the
  window, and no Lisp runs on the frame or input path (a design invariant, and
  the budget bench gates the input latency).
- **Tabs as a tree, and workspaces.**  Parent tabs, named collapsible groups,
  drag or keyboard re-parenting, pinning, idle unloading, subtree close, an
  undoable close and a visit tree that branches.
- **The gate.**  A frozen port contract, an engine conformance suite that runs
  against the mock, Chromium and WebKitGTK, budget ceilings, a fuzz corpus for
  the protocol, a soak, an SBOM and a reproducibility check in the release
  ritual ([the quality chapter](quality.md)).
- **An Emacs client as a first-class endpoint.**  `client.sock` is a protocol
  with a version, a token and a documented projection, with an Emacs Lisp client
  and an ERT suite that needs no core.
- **Modes that state rules the host applies**, with the refusal at definition
  time rather than at run time.

# anansi and the other browsers

The rest of the field is easier to place, and none of it is a rival: each
browser below solved a part of the problem anansi also solves, in a way anansi
chose partly to copy and partly to refuse.

## The keyboard layers: Vimium, Vimium C and Tridactyl

These are extensions, not browsers.  Vimium and Vimium C add vi-like keys,
element hints and a command line to Chrome or Firefox through WebExtensions;
Tridactyl does the same for Firefox with a configuration language of its own
and a native messenger for the things an extension cannot reach.

They are what most people mean by "keyboard-driven browser" today, and they are
genuinely good at it.  What they cannot be is a browser whose policy is its
own: an extension sees the tabs, the bookmarks and the page the browser's
extension API exposes, and everything below that -- the engine, the network
stack, the profile, the proxy, the certificate exceptions -- stays the host
browser's.  Anansi is a browser, so a mode can state a request rule that the
host applies before the engine sees the request at all.

ADR-094's own note is that anansi's hints come after Nyxt's, and Nyxt's after
Vimium's, and Vimium's after Emacs's `ace-link`.

## The minimal WebKitGTK browsers: luakit, vimb and surf

A short line of programs -- luakit in Lua, vimb in C with a config file, surf
from suckless with `config.h` and a recompile -- make the same bet: a browser is
a widget, a key map and a config file.

They are small, fast and legible, and anansi borrows their lesson that a
browser's policy can be a file.  What they do not have is a policy process
separate from the display, a model of tabs and splits richer than a list, or a
second engine: WebKitGTK is the program.  When WebKit cannot do a thing, the
browser cannot do it either, and there is no capability to name.

## qutebrowser

qutebrowser is the closest thing in the wider world to anansi's ergonomics: a
keyboard-driven browser with a command line over everything, hints, tabs, a
prompt for every argument, and a config that is code.

The difference is the shape of the code.  qutebrowser is a Python application
over Qt and QtWebEngine (Chromium, behind Qt's layer), and its config is Python
plus Qt stylesheets, re-sourced from the browser when you ask it to be.  Anansi
puts its policy in a Guile core that reloads from source while the window stays
up, keeps the Rust host below it free of policy, states engine differences as a
capability table rather than a set of Python branches, and treats the engine
contract as a thing a conformance suite can fail.

Both projects gate themselves; qutebrowser's tests and anansi's `maak ci` are
each serious.  The bet each makes about where behaviour should live is what
differs.

## Emacs EWW

EWW -- the Emacs web wowser -- is a browser written in Emacs Lisp that renders
HTML into an Emacs buffer through shr.  It is the purest form of "the browser is
my editor", and for reading documentation it is excellent.

It has no JavaScript engine of its own, so it cannot run the web anansi's
engines run.  Emacs does ship a widget that embeds WebKit, and anansi lists a
browser inside Emacs -- and page text rendered in an editor buffer -- among its
non-goals: the Emacs client in `editors/emacs/` is a remote control that reads
the browser's session and runs commands by name, gets no pixels, reads no page
text and writes no tree (ADR-049).  The engine still renders in anansi's window.

EWW and `ace-link` and `which-key` are, of course, where anansi's keys come
from.

## The mainstream engines: Firefox, Chromium, Brave, LibreWolf

Anansi's Chromium is CEF's Chromium, and the mainstream browsers are where most
of its users' tabs live today.  They are not the alternative to anansi; they are
the engine underneath it, and the setting anansi deliberately refuses to
reimplement.

What they have that anansi does not: WebExtensions, a settings UI, sync, DRM,
a decade of compatibility work and a security team.  What anansi has that they
do not: a live Lisp for browser policy, no settings page to click through, and
the ability to write the behaviour down in a file that reloads while the window
stays up.

Gecko is out of scope by design ([the design](design.md)): it has no supported
desktop embedding API, and supporting it would force a second architecture.

## The new engines: Ladybird and Servo

Ladybird writes its own engine, LibWeb, in the open; Servo writes one in Rust.
Neither is a policy layer: a new engine is a new renderer, and a browser that
uses it still decides how tabs, keys and history work.

Anansi's answer is the capability matrix.  Servo is an opt-in experimental
adapter behind `servo-runtime`, never a release gate, with its gaps named
(ADR-082); Ladybird is a distant, unplanned possibility that gates nothing.  A
young engine is not a thing to promise a user and then quietly fail to render
their bank in.

# What anansi does not claim

- **It is not 1.0.**  Linux is the tier-1 platform; macOS answers its library
  directories and its POSIX capabilities and refuses its framework services by
  name (ADR-096), and Windows is a compile-checked stub.
- **Its engines are not interchangeable in pixels.**  Anansi normalises browser
  behaviour, not page pixels: each engine's rendering, codecs and compatibility
  are its own, and a capability one engine lacks is refused with a sentence.
- **Chromium still refuses a document-start rule** and has no document-start
  preload; WebKit refuses `upgrade`, `redirect`, `headers` and rules combining
  included and excluded page domains; a WebKit pre-edit is not drawn in a page.
- **No WebExtensions**, in v1 or planned for it.  A mode is a Scheme file, not a
  packaged extension.
- **No browser inside Emacs.**  The Emacs client is a remote control.
- **No terminal renderer**, and no HTML parser, CSS engine, text layout or
  compositor of its own.
- **Not as mature as Nyxt.**  Anansi is the younger project by years, with fewer
  users, fewer third-party modes and fewer years of a crowd finding its bugs.

# Where each of these is a better choice

- **Nyxt**, if you want one image you can debug, a single renderer that ships,
  or a project with a longer history.
- **qutebrowser** for now, or **Vimium C** today, if you want a keyboard-driven
  browser without building from a Lisp toolchain -- and on Windows or macOS,
  where anansi has no port yet.
- **luakit or surf**, if you want a browser whose entire source you can read in
  an afternoon, with no Lisp process in the middle.
- **EWW**, if the page you want is text and the editor you are in is Emacs.
- **anansi**, if you want a real engine, tabs that are a tree, a Lisp that
  reloads while the window stays up, and a browser whose behaviour is a file you
  own.
