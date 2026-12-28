# anansi

 *The infinitely extensible web browser 🌐 keyboard-driven, mouse-friendly, hackable*

<img src="resources/anansi-squircle.png" alt="anansi" width="512">

> anansi is the infinitely extensible web browser.
>
> *A browser you control, extend and operate, not one you only point at.*
>
> It puts a Lisp machine to the world wide web at your fingertips.

[![Rust edition 2024](resources/badges/rust-edition-2024.svg)](https://www.rust-lang.org/)
[![GTK 4](resources/badges/gtk4.svg)](https://docs.gtk.org/gtk4/)
[![Scheme, Guile](resources/badges/scheme-guile.svg)](https://www.gnu.org/software/guile/)
[![GNU Guix](resources/badges/gnu-guix.svg)](https://guix.gnu.org/)
[![Nix flake](resources/badges/nix-flake.svg)](https://nixos.org/)
[![maak](resources/badges/maak.svg)](https://github.com/jjba23/maak)
[![i18n, GNU gettext](resources/badges/i18n-gnu-gettext.svg)](https://www.gnu.org/software/gettext/)
[![license MIT](resources/badges/license-mit.svg)](LICENSE)
[![join the free world](resources/badges/jointhefreeworld-org.svg)](https://jointhefreeworld.org/)

[![anansi's window in motion: the short film](resources/anansi-demo.gif)](resources/anansi-demo.mp4)

*anansi's window in motion -- the short film (GIF, 36 s), on live sites: Hacker
News fetched over the network and glided down under the wheel, a right click on
a real page, a Wikipedia article searched, zoomed and set in reader mode, a
third site in a tab, the visit tree across all three, the tab strip walked page
by page, the which-key panel under a held `C-x`, the `M-x` palette and its
narrowing, `M-x ui-preset` applying `emacs-vertical` (tabs down the left, the
inverse mode line) and `chrome-glass` (browser chrome, frosted surfaces), the
frosted glass over a live page with the same pointer menu opaque beside it, a
split with guix.gnu.org in the second pane and the gold accent, `C-x 3` and the
windmove arrows walking three panes, the config reloaded -- light theme, glass
on, the Emacs+Vertico prompt -- and Chrome DevTools opened with `M-x devtools`.
Click it for the long film: all forty scenes, 77 s, H.264 at 1280x1080.*

[the long film (MP4, 77 s, 1280x1080)](resources/anansi-demo.mp4) ·
[the short film (GIF, 36 s)](resources/anansi-demo.gif) ·
[a clip per feature (GIF)](resources/docs/buffers.gif) ·
[the manual, with clips](docs/manual.md)

## Status

🧪 **Experimental.** anansi is already a browser to live in: two real engines
behind one contract, a Guile core that owns the browser state and reloads from
source while the window stays up, and a Rust host that owns the platform. The
last tag is `v1.1.26`; the [release notes](docs/release-notes.md) say what each
tag added and the [roadmap](docs/roadmap.md) says what is next. No tag promises
a stable API yet.

### What works today

- **Browse**: tabs (child tabs, pinning, idle unloading, and `tab-reopen` so a
  close is undoable), split panes, the visit tree, history, bookmarks in
  `lenkesamler`'s formats, sessions, and a page-tree export.
- **From the keyboard**: emacs-style keys by default, `M-x` with completion and
  prompt arguments, a which-key panel under a held prefix, nyxt-style element
  hints (`hint`, `hint-new-tab`) and the page's outline (`jump-heading`), `C-x 8`
  character and emoji pickers, and `describe-` commands -- `describe-bindings`
  among them -- that answer from the live browser.
- **Hack it live**: modes are Guile files -- reader, small-web, user-css,
  blocklist, dark, force-https, zoom -- the core reloads from source without the
  window disappearing, and `M-x reload-config` applies an edit to `config.scm` at
  once.
- **From Emacs**: an opt-in editor client endpoint on `client.sock` (mode 0600,
  token-checked, its own protocol version) projects the session and runs commands
  by name; `editors/emacs/` is the client -- a session buffer, `completing-read`
  over the live registry and `client.search`, URL opening, tab switching, an Org
  tab outline and Org links -- and `maak emacs` byte-compiles it and runs its ERT
  suite against a protocol double, with no core needed.
- **Compose and scale**: the window's input method is two-pass -- the core's
  compiled keymap is consulted first, then GTK's context -- and WebKit draws the
  pre-edit and inserts the commit through its own input method context; the
  window reports its display's scale and monitors so pages render at device
  pixels, and a bidi fixture is laid out by the probe (ADR-084).
- **Pages**: find in page with match counts, zoom, downloads, save as PDF or BMP,
  a configurable context menu (a pointer menu by default, or an Emacs + Vertico
  bottom prompt), reader mode, per-site permissions and certificate exceptions,
  KeePassXC-backed password fill, per-view proxy contexts (Tor), clearing one
  origin's data, request and content rules, and a site crawl into an outline and
  a sitemap.
- **Engines**: Chromium through CEF and WebKitGTK 6.0 as the supported two, plus
  the experimental Servo (`libservo` 0.9, opt-in and never a release gate), all
  behind one `Engine` contract; one feature picks a build (`chromium`, `webkit`,
  `servo` or `all-engines`) and `anansi --capabilities` prints every row of the
  engine capability matrix with the evidence behind it.
- **A real window**: GTK 4 chrome -- tab strip, mode line, echo area, prompt and
  which-key panel -- with `native`, `texture` and `frame` view backends and a
  headless frame backend for tests.  What the window shows is the core's: the
  stylesheet is its faces (hover states included), the mode line and the window's
  title come from the core, and no user-facing table is written in Rust
  (ADR-095).
- **Install and check**: Guix and Nix packages, and `maak install` from a
  checkout (no package manager, into `$HOME/.local` or `ANANSI_PREFIX`);
  `maak install-smoke` keeps the install layout in the gate; `maak` tasks for
  formatting, lint, docs, builds, tiers, budgets, a soak, conformance and the
  release ritual; a frozen port contract and a generated API reference.

### What is not here yet

- **1.0**: Linux is the tier-1 platform. macOS and Windows have a platform crate
  each and no port yet: since `v1.1.21` the macOS crate answers its Library
  directories and the POSIX capabilities and refuses its twelve framework
  services by name (ADR-096), while Windows is still a compile-checked stub; the
  Emacs Lisp client has its first slice since `v1.1.9`
  (ADR-049, ADR-083) and the rest of M13 (a non-Emacs client double, precise tab
  and buffer activation by id, argument collection) is open. Servo has an
  experimental, opt-in adapter since `v1.1.8` (ADR-082): several of its
  capabilities are named refusals, it builds only when the `servo-runtime`
  feature is on, and it is never a release gate.
- **Chromium**: no document-start preloads; DevTools opens CEF's own window since
  `v1.1.11`, and the page's accessibility tree comes from CEF's accessibility
  handler since `v1.1.8`.
- **WebKit**: request rules beyond `block` are refused by name, a pre-edit is not
  drawn in a page, video is a named skip on a WebKitGTK without GStreamer's good
  plugins, and the page's accessibility tree comes from the session's AT-SPI bus
  in both shapes -- in a windowed session each pane wrapper carries the view's
  accessible name, so a split exports each view's own page.
- **The gate**: the Chromium conformance run is not yet a required CI job.

## What is anansi?

Anansi is the West African trickster spider god, the master weaver of stories
and webs.

- a **Rust host** owns the platform: the window, the embedded engine, input
  routing, sandboxing, the derived SQLite index, and the socket between the two
  halves;
- a **Guile 3 core**, a separate process, owns browser **policy**: buffers,
  windows, frames, tabs, workspaces, modes, commands, hooks, prompts, history,
  bookmarks, sessions, and a live REPL;
- **real engines** render the web: Chromium through CEF on the Linux tier, and
  WebKitGTK 6.0 as the supported second engine behind the same renderer
  contract. There is no HTML parser, CSS engine, text layout or compositor of our
  own, and no browser policy branches on which engine is rendering the page.

The full vision, what runs today and the named gaps are in
[the design](docs/design.md) the vision and design; the release line and the ordered next
tasks are in [the roadmap](docs/roadmap.md).

The core reloads from source without the window disappearing. A mode is a file
you can read and rewrite while the browser runs.

It is for people who live in Emacs or another Lisp and want the web to obey them,
and for people who want to program their browser instead of configuring a
settings page.

## Requirements

| Requirement | Why | Notes |
| --- | --- | --- |
| Linux (tier 1) | the 1.0 platform | Wayland, or X11 with a performance caveat |
| Rust 1.92+, edition 2024 | the host, the adapter, the tests | `rustup` or the Guix manifest |
| Guile 3 with `guile-json` | the core | the gate picks an interpreter that can `(use-modules (json))` |
| GTK 4.18 or newer, with its development files | the browser window, and the `anansi-chrome` crate every workspace build compiles | `gtk4-devel` on Void and Fedora, `libgtk-4-dev` on Debian, `gtk4` on Arch; 4.16 is too old for `gtk4-rs`' `v4_18` feature. Build-time only, no display is needed to compile it |
| A CEF distribution | only for the real engine | the Guix and Nix packages carry it as `anansi-cef` (M8-06, ADR-088); `maak install` links a cached distribution; a checkout fetches and checksum-verifies the pinned one with `maak cef-fetch`; see below |
| WebKitGTK 6.0 development files (`webkitgtk-6.0.pc`), optional | only for the WebKit engine | `webkitgtk6.0-devel` on Void and Fedora, `libwebkitgtk-6.0-dev` on Debian, `webkitgtk-6.0` on Arch; `maak ci` and `maak build` never need it, and `maak conformance-webkit` prints a named skip when the file is absent. It is also what `ANANSI_ENGINE=webkit maak browse` and `ANANSI_ENGINE=webkit maak window` need |
| About 3.5 GB of disk | the pinned CEF runtime | not needed for `maak demo` or `maak ci` |
| libservo 0.9 (crates.io), optional | only for the experimental Servo engine (`--features servo`) | compiled from the pinned crates on first build; no display and no system library; `maak ci` never builds it (ADR-082) |

macOS and Windows are planned ports; the Emacs client is post-1.0. Servo has an
experimental, opt-in adapter since `v1.1.8` (ADR-082): `libservo` 0.9 on a
software rendering surface, with several capabilities named refusals and a CI
job that is never a gate.
WebKit has an adapter on Linux (M9, `v0.43.0`) and no adapter elsewhere yet, and
it is never a build requirement: no engine other than Chromium is required to
build. `v0.44.0` closed the first of that adapter's gaps -- devtools,
permissions, document-start preloads, download cancellation and a WebKitGTK
version report --; `v0.45.0` added a headless PDF writer, `v0.46.0` the page's
accessibility tree, read from the session's AT-SPI bus (ADR-067), `v0.47.0`
made the block rule match the host it names and refused the three actions
WebKitGTK cannot apply (ADR-068), and `v0.48.0` turned tracking prevention on for
every view's session, made the saved filter content-addressed and loaded before
it is compiled (ADR-069). Chromium's permission requests now cross to the core
as `view.permission-request` and come back as `view.permission-decision` since
`v1.1.7` (M6-01c, #30), with real-browser checks for deny/grant and a stored
decision; and since `v1.1.8` Chromium's page accessibility tree is CEF's own
windowless AX tree (ADR-081), and the chrome is read over the AT-SPI bus by a
screen-reader smoke test. The rest are named rather than implied.

## Install

anansi is packaged for Guix and for Nix (M8-01), and it is not in a
distribution's repositories yet: "install" means one of these three.

### As a Guix package

```shell
git clone https://github.com/jjba23/anansi
cd anansi
guix time-machine --channels=channels.scm -- install -f guix.scm
```

`guix.scm` installs the three binaries, the core and the configuration
vocabulary on Guile's site path, a desktop entry, and a wrapper for the launcher
that names the store's core, interpreter and -- since M8-06 (ADR-088) -- the
pinned CEF distribution its `anansi-cef` input built -- so `anansi` runs, and
reports Chromium, from anywhere with no cache and no network.
The `time-machine` is not decoration: the package needs Rust 1.92 or newer, and
the pin in `channels.scm` is the toolchain the gate itself runs in.
`maak guix-package` builds it and smokes the result: the installed launcher's
version, the host's version, the doctor report, and `anansi --engines` answering
Chromium available.

### As a Nix package

```shell
nix build github:jjba23/anansi     # or, in a checkout: nix build .#anansi
./result/bin/anansi
nix flake check                    # the smoke check of the installed launcher
```

`default.nix` installs the same tree as the Guix package, and the flake exposes
it as `packages.<system>.anansi` and `apps`.`anansi`, with the pinned CEF
runtime as `packages.<system>.anansi-cef` (`cef.nix`). `maak nix-package` builds
it and runs the same four smoke questions.

### With Guix, as the environment the gate itself uses

```shell
git clone https://github.com/jjba23/anansi
cd anansi
guix time-machine --channels=channels.scm -- shell -m manifest.scm
```

You are now in a shell where `cargo`, `guile`, `maak`, `sift` and `veritas` are
the exact versions the project tests against.

### With your own toolchain

Any shell with Rust 1.92+, Guile 3 plus `guile-json`, and the three tools above
works. The gate asks the interpreter whether it can load `(json)` rather than
assuming the first `guile` on `PATH` is the right one.

### Choosing engines for a build

Every engine is a feature of `anansi-host`, off by default: `cef-runtime` for
Chromium, `webkit-runtime` for WebKit and `servo-runtime` for the experimental
Servo. The host names one preset per engine and one for all three, so a build is
one word:

| Want | Cargo | `maak` |
| --- | --- | --- |
| no engine (the gate, a distribution package) | `cargo build -p anansi-host` | `maak build` |
| only Chromium (CEF) | `cargo build -p anansi-host --features chromium` | `maak build-chromium` |
| only WebKit | `cargo build -p anansi-host --features webkit` | `maak build-webkit` |
| only the experimental Servo | `cargo build -p anansi-host --features servo` | `maak build-servo` |
| all three | `cargo build -p anansi-host --features all-engines` | `maak build-all-engines` |

`chromium`, `webkit` and `servo` are aliases of `cef-runtime`, `webkit-runtime`
and `servo-runtime`. `maak build-chromium` needs the pinned CEF distribution
(below), `maak build-webkit` needs `webkitgtk-6.0.pc` on pkg-config's path,
`maak build-servo` compiles `libservo` 0.9 from the pinned crates, and each task
names its missing prerequisite before cargo starts. `maak servo` and
`maak servo-probe` drive the experimental engine through the whole pipeline and
its own probe; `maak ci` builds none of them.

### Getting a CEF distribution (real Chromium only)

A package installs it as `anansi-cef` (`cef.scm`, `cef.nix`) and names it, so
this section is about a *checkout*.

```shell
maak cef-fetch
```

It fills the standard cache, `~/.cache/anansi/cef`, verifies the pinned
archive, and copies the runtime beside the binaries. A second run over a
complete cache downloads nothing. The CEF tasks look in `ANANSI_CEF`, then
`CEF_PATH`, then that cache. See [ADR-041](docs/adr/041-cef-distribution.md) for
why the distribution is pinned and fetched rather than vendored, and
[ADR-088](docs/adr/088-the-pinned-cef-runtime-is-a-package-the-installed-tree-finds.md)
for the packaged path.

## Quick start

```shell
maak install               # build a release with the engines here and install it
maak demo                  # the whole pipeline, no browser, no display
maak window                # the real browser window and real Chromium
ANANSI_ENGINE=webkit maak window  # the same window and page surface, on WebKitGTK
maak cef                   # the adapter's own probe against real Chromium
maak webkit-probe          # the WebKit adapter's own probe against real WebKitGTK
maak webkit                # the WebKit pipeline: launcher, host and core
maak conformance           # the engine contract, with the scripted double
maak conformance-chromium  # the same contract, with real Chromium
maak conformance-webkit    # the same contract, with real WebKitGTK 6.0
maak bench-webkit          # the WebKit budgets: measured, then gated (M9-09)
maak bench-webkit-native   # the windowed WebKit session's latency, gated (#48)
```

`ANANSI_ENGINE` chooses the engine `maak browse` and `maak window` drive: it
defaults to `chromium`, `ANANSI_ENGINE=webkit` puts WebKitGTK 6.0 behind the
same window and page surface, and a name that is neither `chromium` nor `webkit`
is refused by name. `maak webkit` drives the same launcher, host and core as
`maak browse`, with `ANANSI_ENGINE=webkit`; set `ANANSI_ENGINE=webkit` yourself
to run any other task against WebKit.

Every command that builds the tree, `maak demo` and `maak ci` included, needs
GTK 4.18's development files; `maak window` also needs a fetched CEF
distribution, and `maak webkit`, `maak webkit-probe`, `maak conformance-webkit`,
`maak bench-webkit` and `maak bench-webkit-native` need WebKitGTK 6.0's
development files, as does `ANANSI_ENGINE=webkit` on `maak browse` or
`maak window`. A display is not needed to build.
`maak conformance-chromium` prints a named skip when the machine has no
distribution, `maak conformance-webkit`, `maak bench-webkit` and
`maak bench-webkit-native` print one when `webkitgtk-6.0.pc` is absent, and
`maak tor-exit` prints one when no Tor daemon
listens at `127.0.0.1:9050`. None of those skips is silent, and none is a pass.

The full command list, the key schemes and the modes are in the
[manual](docs/manual.md).

## Documentation

| Document | Answers |
| --- | --- |
| [the manual](docs/manual.md) | install, run, configure, keys, modes, troubleshoot |
| [the design](docs/design.md) | what we are building, for whom, non-goals and success criteria |
| [the architecture](docs/architecture.md) | invariants, planes, processes, display, chrome, tiers, capabilities |
| [the core](docs/core.md) | the Guile core: object model, event loop, config, trees, tabs, REPL |
| [the host](docs/host.md) | the Rust host, IPC, key routing and the engine layer |
| [the port contract](docs/port-contract.md) | the window state line, the page surface and the policy bundle, for ports |
| [the API reference](docs/api.md) | the public Scheme surface and its docstrings, generated (M8-04) |
| [the migration notes](docs/migration.md) | what a v0.4 (navigisto) config, script or habit has to change |
| [quality](docs/quality.md) | budgets, security and privacy, testing and CI |
| [the repository layout](docs/repository.md) | repository layout and the task runner |
| [the roadmap](docs/roadmap.md) | the release line and links to the GitHub milestones |
| [the hacking guide](docs/hacking.md) | the gate, the conventions, your first patch |
| [the glossary](docs/glossary.md) | the words this project uses in a fixed sense |
| [the ADR records](docs/adr) | the decision records, one file each |
| [the release notes](docs/release-notes.md) | what the current release added and what it still lacks |

The chapters are cited by name rather than by number: a comment that says
"the IPC" means the IPC chapter, wherever it now lives.

## Repository layout (abridged)

```text
README.md             this entry point
docs/                 the design chapters, the manual, the hacking guide, ADRs
core/                 Guile 3 core: anansi/ (modules) and tests/ (veritas)
editors/emacs/        the Emacs Lisp client and its ERT suite (M13, ADR-049)
host/crates/          the Rust workspace: one crate per seam
protocol/             schema.json plus the fixture corpus it is tested with
scripts/              portability lint, docs gate, policy snapshot
maak.scm              the one task file: fmt, lint, docs, build, unit, cef, webkit, browse
manifest.scm          the Guix environment those tasks run in
channels.scm          the channel pin that makes the gate reproducible
guix.scm default.nix  the package for Guix and for Nix (the flake exposes it)
cef.scm cef.nix       the pinned CEF runtime as a package of its own (M8-06, ADR-088)
```

The full tree, and what each directory is allowed to know, is in
[the repository layout](docs/repository.md).

## Contributing

You are welcome here. Small questions, half-formed ideas and "this confused me"
reports are all useful: open an issue, or send a patch.

Before your first patch:

1. Read the [invariants](docs/architecture.md). They are the design's spine, and
   a patch that violates one is a design conversation.
2. Get the gate green on a clean checkout:

    ```
    guix time-machine --channels=channels.scm -- shell -m manifest.scm
    maak ci
    ```

3. Read [the hacking guide](docs/hacking.md): how a task is taken, how a command
   is added, and what the gate refuses.

The work queue is the
[GitHub milestones and issues](https://github.com/jjba23/anansi/milestones),
not a file in this tree. A task is one pull request named after its id
(`m6-01-...`). If a task is blocked, ambiguous or bigger than a week, write the
question down in an issue or an ADR rather than guessing.

`maak ci` runs formatting, linting, the docs gate, the build and both test
suites. `maak conformance-chromium` and `maak conformance-webkit` drive the real
engines and name their skip when the pinned distribution or `webkitgtk-6.0.pc` is
absent. A change a viewer would see -- a command, a key, a face, an engine
behaviour -- also re-records the film above: `maak reshot` writes the long video,
the short GIF and the manual's per-feature clips, and
[the hacking guide](docs/hacking.md) has the checklist a release follows.

## License

MIT, © 2026 Josep Bigorra. The full text is in [LICENSE](LICENSE).

anansi stands on two sibling Guile projects and says so loudly:
[`lenkesamler`](https://github.com/jjba23/lenkesamler) (bookmarks: one file,
many formats, dead-link checking) and
[`araneola`](https://github.com/jjba23/araneola) (crawl, robots.txt, URL
canonicalisation, sitemap). Both are MIT, both are consumed as pinned libraries
through `anansi/internal/*` wrappers, and neither is copied into this tree.
