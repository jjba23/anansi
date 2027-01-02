# anansi

> The infinitely extensible web browser 🌐 keyboard-driven, mouse-friendly, hackable

[![Rust edition 2024](resources/badges/rust-edition-2024.svg)](https://www.rust-lang.org/)
[![GTK 4](resources/badges/gtk4.svg)](https://docs.gtk.org/gtk4/)
[![Scheme, Guile](resources/badges/scheme-guile.svg)](https://www.gnu.org/software/guile/)
[![GNU Guix](resources/badges/gnu-guix.svg)](https://guix.gnu.org/)
[![Nix flake](resources/badges/nix-flake.svg)](https://nixos.org/)
[![maak](resources/badges/maak.svg)](https://github.com/jjba23/maak)
[![i18n, GNU gettext](resources/badges/i18n-gnu-gettext.svg)](https://www.gnu.org/software/gettext/)
[![license MIT](resources/badges/license-mit.svg)](LICENSE)
[![join the free world](resources/badges/jointhefreeworld-org.svg)](https://jointhefreeworld.org/)

> anansi is a web browser that is a live Lisp program with Guile Scheme dialect and Rust GTK core
>
> A real browser engine renders the page — Chromium through CEF, or WebKitGTK as the second engine, Servo coming soon too — and one contract hides the difference. Everything else is a Guile core in its own process: tabs, splits, keys, history, bookmarks, passwords, proxy contexts, modes.
>
> The core reloads from source while the window stays up, so you change how the browser behaves by editing a file, not by clicking through a settings page.

**Website:** [jointhefreeworld.org/anansi](https://jointhefreeworld.org/anansi/)


<img src="resources/anansi-squircle-small.png" alt="anansi" width="128">
<span></span>

[![anansi's window in motion: the short film](resources/anansi-demo.gif)](resources/anansi-demo.mp4)

[the long film (MP4, 81 s, 1280x1080)](resources/anansi-demo.mp4) ·
[the short film (GIF, 39 s)](resources/anansi-demo.gif) ·
[a clip per feature (GIF)](resources/docs/buffers.gif) ·
[the manual, with clips](docs/manual.md) ·
[the website](https://jointhefreeworld.org/anansi/)

> Every command is reachable from `M-x`, every command has a docstring, and a maskable key map with a which-key panel sits under it all.


## Status

**1.x on Linux.** anansi is past 1.0: the browser and the public Scheme API are
semver from 1.0, the last tag is `v1.1.46`, and Linux is the tier that ships.

The version does not promise that nothing changes.  macOS and Windows have no
port yet, Servo is an experiment, and the Emacs Lisp client is a remote control
whose second slice reaches tabs and buffers by id; the
[release notes](docs/release-notes.md) say what each tag added and the
[roadmap](docs/roadmap.md) says what is next.

anansi runs: two real engines behind one contract, a Guile
core that owns the browser state and reloads from source while the window stays
up, and a Rust host that owns the platform.

### What works today

- **Browse**: tabs as a tree (child tabs, named coloured groups, collapse,
  `tab-switch`, drag or keyboard re-parenting, pinning, idle unloading, subtree
  close and `tab-reopen` so a close is undoable, and a clickable + button in
  the strip), split panes, the
  visit tree, history, bookmarks in
  [`lenkesamler`](https://github.com/jjba23/lenkesamler)'s formats, sessions,
  and a page-tree export.  The new-tab page is yours to shape: heading, message,
  clickable quick links and the keyboard list are config rows.
- **From the keyboard**: emacs-style keys by default, `M-x` with completion and
  prompt arguments, a which-key panel under a held prefix,
  [nyxt](https://nyxt-browser.com/)-style element hints (`hint`, `hint-new-tab`),
  the page's outline (`jump-heading`), `C-x 8` character and emoji pickers, and
  `describe-` commands, `describe-bindings` among them, that answer from the
  live browser.
- **Hack it live**: modes are Guile files and seventeen ship -- adblock, reader,
  small-web, user-css, no-image, no-script, no-webgl, clean-urls, cookie-banner,
  dark, force-HTTPS, grayscale, high-contrast, no-autoplay, no-motion, blocklist
  and zoom -- and [the extensions chapter](docs/extensions.md) tells the whole
  story.  The core
  reloads from source without the window disappearing, and `M-x reload-config`
  applies an edit to `config.scm` at once.
- **Block ads**: the `adblock` mode compiles standard filter lists (Adblock
  Plus/EasyList, hosts files, bare hostnames) in the core into block and allow
  rules with path, page-domain, party and resource-type matchers, plus generic
  and site-scoped element-hiding sheets; its report names the rule classes the
  engine-neutral contract cannot apply yet (ADR-103).
- **From Emacs**: an opt-in editor client endpoint on `client.sock` (mode 0600,
  token-checked, its own protocol version) projects the session and runs
  commands by name.

  [`editors/emacs/`](editors/emacs) is the client: a session buffer whose header
  line mirrors the browser's mode line and echo and whose tab and buffer rows
  activate on `RET` or click, `completing-read` over the live registry and
  `client.search`, switching tabs and buffers by id, a command describer, a
  `browse-url` backend, an [Org](https://orgmode.org/) tab outline and Org links.

  `maak emacs` byte-compiles it with warnings as errors and runs its ERT suite
  against a protocol double, with no core needed.
- **Compose and scale**: the window's input method is two-pass (the core's
  compiled keymap first, then GTK's context), and WebKit draws the pre-edit and
  inserts the commit through its own input method context.

  The window reports its display's scale and monitors so pages render at device
  pixels, and the probe lays out a bidi fixture (ADR-084).
- **Pages**: find in page with match counts, zoom, downloads, save as PDF or BMP,
  a configurable context menu (a pointer menu by default, or an Emacs +
  [Vertico](https://github.com/minad/vertico) bottom prompt), reader mode,
  per-site permissions and certificate exceptions,
  [KeePassXC](https://keepassxc.org/)- and [1Password](https://1password.com/)-backed
  password fill, per-view proxy
  contexts ([Tor](https://www.torproject.org/)), clearing one origin's data,
  request and content rules, and a site crawl into an outline and a sitemap.
- **Engines**: [Chromium](https://bitbucket.org/chromiumembedded/cef) through
  CEF and [WebKitGTK 6.0](https://webkitgtk.org/) as the supported two, plus the
  experimental [Servo](https://servo.org/) (`libservo` 0.9, opt-in and never a
  release gate), all behind one `Engine` contract.

  One feature picks a build (`chromium`, `webkit`, `servo` or `all-engines`) and
  `anansi --capabilities` prints every row of the engine capability matrix with
  the evidence behind it.
- **A real window**: [GTK 4](https://docs.gtk.org/gtk4/) chrome (tab strip, mode
  line, echo area, prompt, which-key panel, and configurable clickable back and
  forward buttons at the strip, mode line or echo area's ends) with `native`,
  `texture` and `frame` view backends and a headless frame backend for tests.

  What the window shows is the core's: the stylesheet is its faces (hover states
  included), and the mode line and the window's title come from the core.  No
  user-facing table is written in Rust (ADR-095).
- **Install and check**: Guix and Nix packages, and `maak install` from a
  checkout (no package manager, into `$HOME/.local` or `ANANSI_PREFIX`);
  `maak install-smoke` keeps the install layout in the gate; `maak` tasks for
  formatting, lint, docs, builds, tiers, budgets, a soak, conformance and the
  release ritual; a frozen port contract and a generated API reference.

### What is not here yet

- **macOS, Windows and the rest of the client**: Linux is the tier-1 platform.
  macOS and Windows have a platform crate each and no port yet: since `v1.1.21`
  the macOS crate answers its Library directories and the POSIX capabilities and
  refuses its twelve framework services by name (ADR-096), while Windows is still
  a compile-checked stub.

  The Emacs Lisp client has its first slice since `v1.1.9` (ADR-049, ADR-083)
  and precise tab and buffer activation by id since `v1.1.42` (ADR-111); the
  rest of M13 (a non-Emacs client double, core-side argument collection and a
  client-wire fuzz corpus) is open.
- **Chromium**: no document-start preloads; DevTools opens CEF's own window since
  `v1.1.11`, and the page's accessibility tree comes from CEF's accessibility
  handler since `v1.1.8`.
- **WebKit**: `upgrade`, `redirect`, `headers` and rules combining included and
  excluded page domains are refused by name, a pre-edit is not drawn in a page,
  video is a named skip on a WebKitGTK without
  [GStreamer](https://gstreamer.freedesktop.org/)'s good plugins, and the page's
  accessibility tree comes from the session's AT-SPI bus in both shapes: in a
  windowed session each pane wrapper carries the view's accessible name, so a
  split exports each view's own page.
- **The gate**: the Chromium conformance run is not yet a required CI job.

## What is anansi?

Anansi is the [West African trickster spider god](https://en.wikipedia.org/wiki/Anansi),
the weaver of stories; the browser is named for him.  It has three parts:

- a **Rust host** owns the platform: the window, the embedded engine, input
  routing, sandboxing, the derived [SQLite](https://sqlite.org/) index, and the
  socket between the two halves;
- a **[Guile 3](https://www.gnu.org/software/guile/) core**, a separate process,
  owns browser **policy**: buffers, windows, frames, tabs, workspaces, modes,
  commands, hooks, prompts, history, bookmarks, sessions, and a live REPL;
- **real engines** render the web: Chromium through CEF on the Linux tier, and
  WebKitGTK 6.0 as the supported second engine behind the same renderer
  contract.

  There is no HTML parser, CSS engine, text layout or compositor of our own, and
  no browser policy branches on which engine is rendering the page.

The full vision is in [the design](docs/design.md); the release line and the
ordered next tasks are in [the roadmap](docs/roadmap.md).

The core reloads from source without the window disappearing.  A mode is a file
you can read and rewrite while the browser runs.

It is for people who live in [Emacs](https://www.gnu.org/software/emacs/) or
another Lisp and want the web to obey them, and for people who would rather
program their browser than fill in a settings page.

## Requirements

| Requirement | Why | Notes |
| --- | --- | --- |
| Linux (tier 1) | the platform anansi ships on | [Wayland](https://wayland.freedesktop.org/), or [X11](https://www.x.org/) with a performance caveat |
| Rust 1.92+, edition 2024 | the host, the adapter, the tests | `rustup` or the Guix manifest |
| Guile 3 with [`guile-json`](https://github.com/aconchillo/guile-json), and its development files | the core, and the host's `libguile` boundary | the gate picks an interpreter that can `(use-modules (json))`; `host/crates/guile-safe` links `libguile` through `pkg-config`, so a build needs `pkg-config --modversion guile-3.0` to answer |
| GTK 4.18 or newer, with its development files | the browser window, and the `anansi-chrome` crate every workspace build compiles | `gtk4-devel` on Void and Fedora, `libgtk-4-dev` on Debian, `gtk4` on Arch; 4.16 is too old for `gtk4-rs`' `v4_18` feature. Build-time only, no display is needed to compile it |
| A CEF distribution | only for the real engine | the Guix and Nix packages carry it as `anansi-cef` (M8-06, ADR-088); `maak install` links a cached distribution; a checkout fetches and checksum-verifies the pinned one with `maak cef-fetch`; see below |
| [WebKitGTK 6.0](https://webkitgtk.org/) development files ([pkg-config](https://pkg-config.freedesktop.org/) file `webkitgtk-6.0.pc`), optional | only for the WebKit engine | `webkitgtk6.0-devel` on Void and Fedora, `libwebkitgtk-6.0-dev` on Debian, `webkitgtk-6.0` on Arch; `maak ci` and `maak build` never need it, and `maak conformance-webkit` prints a named skip when the file is absent. It is also what `ANANSI_ENGINE=webkit maak browse` and `ANANSI_ENGINE=webkit maak window` need |
| About 3.5 GB of disk | the pinned CEF runtime | not needed for `maak demo` or `maak ci` |
| [`libservo`](https://docs.rs/servo/latest/servo/) 0.9, optional | only for the experimental Servo engine (`--features servo`) | compiled from the pinned crates on first build; no display and no system library; `maak ci` never builds it (ADR-082) |

No engine other than Chromium is required to build.

WebKitGTK 6.0 has an adapter on Linux (M9, `v0.43.0`) and none elsewhere yet:
`v0.44.0` closed devtools, permissions, document-start preloads and download
cancellation, `v0.45.0` added a headless PDF writer, `v0.46.0` the page's
accessibility tree read from the session's
[AT-SPI](https://docs.gtk.org/atspi2/) bus (ADR-067), `v0.47.0` the block rule
that matches the host it names (ADR-068), and `v0.48.0` tracking prevention for
every view's session (ADR-069).

Chromium's permission requests cross to the core as `view.permission-request`
and come back as `view.permission-decision` since `v1.1.7` (M6-01c, #30), with
real-browser checks for deny, grant and a stored decision; its page
accessibility tree is CEF's own windowless AX tree since `v1.1.8` (ADR-081),
read over the AT-SPI bus by a screen-reader smoke test.

macOS and Windows are planned ports (ADR-096), the Emacs client has its second slice, and Servo stays experimental for now.

## Documentation

|Document                                   |Answers                                                                 |
|-------------------------------------------|------------------------------------------------------------------------|
|[the manual](docs/manual.md)               |install, run, configure, keys, modes, troubleshoot                      |
|[extensions](docs/extensions.md)           |why modes are the extension system, adblock, writing and loading one    |
|[the design](docs/design.md)               |what we are building, for whom, non-goals and success criteria          |
|[the comparison](docs/comparison.md)       |anansi beside Nyxt and the other keyboard-driven browsers               |
|[the architecture](docs/architecture.md)   |invariants, planes, processes, display, chrome, tiers, capabilities     |
|[the core](docs/core.md)                   |the Guile core: object model, event loop, config, trees, tabs, REPL     |
|[the host](docs/host.md)                   |the Rust host, IPC, key routing and the engine layer                    |
|[the port contract](docs/port-contract.md) |the window state line, the page surface and the policy bundle, for ports|
|[the API reference](docs/api.md)           |the public Scheme surface and its docstrings, generated (M8-04)         |
|[the migration notes](docs/migration.md)   |what a v0.4 (navigisto) config, script or habit has to change           |
|[quality](docs/quality.md)                 |budgets, security and privacy, testing and CI                           |
|[the repository layout](docs/repository.md)|repository layout and the task runner                                   |
|[the roadmap](docs/roadmap.md)             |the release line and links to the GitHub milestones                     |
|[the hacking guide](docs/hacking.md)       |the gate, the conventions, your first patch                             |
|[the glossary](docs/glossary.md)           |the words this project uses in a fixed sense                            |
|[the ADR records](docs/adr/README.md)      |the decision records, one file each, and their index                    |
|[the release notes](docs/release-notes.md) |what the current release added and what it still lacks                  |

The chapters are cited by name rather than by number: a comment that says
"the IPC" means the IPC chapter, wherever it now lives.

## Install

anansi is packaged for Guix and for Nix (M8-01), as a Flatpak app, and for
Debian and Void (M8-07): "install" means one of these, or one of the two ways to
install a checkout below.

### As a Guix package

```shell
git clone https://github.com/jjba23/anansi
cd anansi
guix time-machine --channels=channels.scm -- install -f guix.scm
```

`guix.scm` installs the three binaries, the core and the configuration
vocabulary on Guile's site path, a desktop entry, and a wrapper for the
launcher.

The wrapper names the store's core, interpreter, and (since M8-06, ADR-088) the
pinned CEF distribution its `anansi-cef` input built, so `anansi` runs and
reports Chromium from anywhere with no cache and no network.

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

### As a Flatpak

The Flatpak is one sandboxed app, id `org.jointhefreeworld.anansi`, built
against the GNOME 51 runtime with the WebKitGTK 6.0 engine compiled in
([ADR-108](docs/adr/108-the-flatpak-is-a-manifest-that-builds-into-the-gnome-runtime.md)).
It needs no `maak`: the manifest is the recipe, and `flatpak-builder` builds and
installs it from a clone — the first command once per machine:

```shell
flatpak install --user flathub org.gnome.Sdk//51 \
  org.freedesktop.Sdk.Extension.rust-stable//26.08   # the SDK the build uses
flatpak-builder --user --install --force-clean --default-branch=stable \
  reports/flatpak-build packaging/flatpak/org.jointhefreeworld.anansi.yml
flatpak run org.jointhefreeworld.anansi
```

`flatpak-builder` is a package of its own on most distributions.  Flathub's
`org.flatpak.Builder` app is the same program in a sandbox, and builds it where
the program is not installed — run it from the clone's directory, since a
sandbox cannot see `/tmp`:

```shell
flatpak install --user flathub org.flatpak.Builder
flatpak run --filesystem=host org.flatpak.Builder --user --install --force-clean \
  --default-branch=stable --disable-rofiles-fuse reports/flatpak-build \
  packaging/flatpak/org.jointhefreeworld.anansi.yml
```

With `maak` (this tree's task runner, which nothing above needs), one command
does the same build, asks the built app its version, the host's version,
`--doctor` and `--engines` in a sandbox with the runtime it declares, and writes
a single-file bundle you can copy to another machine:

```shell
maak flatpak-package    # → reports/packaging/flatpak/anansi-1.1.46.flatpak
flatpak install --user reports/packaging/flatpak/anansi-1.1.46.flatpak
```

Inside the sandbox your configuration is
`~/.var/app/org.jointhefreeworld.anansi/config/anansi` — a file you edit, with
the core reloading from source while the window stays up.  The sandbox grants
the network, Wayland or X11, audio, the GPU and `~/Downloads`, and nothing else.
[the manual](docs/manual.md) says what the Flatpak carries and what it does not
(no Chromium; a host CLI password backend needs `flatpak-spawn --host`).

### With Guix, as the environment the gate itself uses

```shell
git clone https://github.com/jjba23/anansi
cd anansi
guix time-machine --channels=channels.scm -- shell -m manifest.scm
```

You are now in a shell where `cargo`, `guile`, `maak`, `sift` and
[`veritas`](https://github.com/jjba23/veritas) are the exact versions the project
tests against.

### With your own toolchain

Any shell with Rust 1.92+, Guile 3 plus `guile-json`, and the tools above works.
The gate asks the interpreter whether it can load `(json)` rather than assuming
the first `guile` on `PATH` is the right one.

Nothing in the build needs `maak` — it is this tree's task runner, not a
prerequisite, and a checkout builds and installs with `cargo` and the installer
the recipes share:

```shell
cargo build --release --locked --features anansi-host/webkit-runtime
guile scripts/install.scm --prefix "$HOME/.local" --build-dir target/release \
  --guile "$(command -v guile)"
"$HOME/.local/bin/anansi" --version
```

`--features anansi-host/webkit-runtime` is the WebKitGTK engine; leave the
feature out for a build with no engine, or use `cef-runtime` with a CEF
distribution (below).  `scripts/install.scm` is the script the Guix, Nix,
Debian, Void and Flatpak recipes call: it writes the launcher and its wrapper,
the core and its compiled cache, the configuration vocabulary, the desktop
entry, icon and AppStream metadata, and the documents under the prefix.  The
host links `libguile`, so a build of your own needs Guile 3's development files
on `pkg-config`'s path (`pkg-config --modversion guile-3.0`).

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
and `servo-runtime`.

`maak build-chromium` needs the pinned CEF distribution (below) and the runtime
libraries `libcef.so` links -- NSS, NSPR, CUPS, udev, ATK, AT-SPI, D-Bus and
ALSA -- visible to `pkg-config`.  The pinned Guix manifest and the Nix
development shell carry them; after pulling a changed `manifest.scm`, enter
the Guix shell again so the new packages are on `pkg-config`'s path.  The task
asks `pkg-config` for each library directory, passes one `-Wl,-rpath-link`
argument through `RUSTFLAGS` so GNU ld resolves `libcef.so`'s own
dependencies, and adds the directories to `LIBRARY_PATH` and
`LD_LIBRARY_PATH`.  `maak build-webkit` needs `webkitgtk-6.0.pc` on
pkg-config's path,
`maak build-servo` compiles `libservo` 0.9 from the pinned crates, and each task
names its missing prerequisite before cargo starts.

`maak servo` and `maak servo-probe` drive the experimental engine through the
whole pipeline and its own probe; `maak ci` builds none of them.

### Getting a CEF distribution (real Chromium only)

A package installs it as `anansi-cef` (`cef.scm`, `cef.nix`) and names it, so
this section is about a *checkout*.

```shell
maak cef-fetch
```

It fills the standard cache, `~/.cache/anansi/cef`, verifies the pinned archive,
and copies the runtime beside the binaries.  A second run over a complete cache
downloads nothing.  The CEF tasks look in `ANANSI_CEF`, then `CEF_PATH`, then
that cache.

See [ADR-041](docs/adr/041-cef-distribution.md) for why the distribution is
pinned and fetched rather than vendored, and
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
is refused by name.

`maak webkit` drives the same launcher, host and core as `maak browse`, with
`ANANSI_ENGINE=webkit`; set `ANANSI_ENGINE=webkit` yourself to run any other
task against WebKit.

Every command that builds the tree, `maak demo` and `maak ci` included, needs
GTK 4.18's development files; `maak window` also needs a fetched CEF
distribution, and `maak webkit`, `maak webkit-probe`, `maak conformance-webkit`,
`maak bench-webkit` and `maak bench-webkit-native` need WebKitGTK 6.0's
development files, as does `ANANSI_ENGINE=webkit` on `maak browse` or
`maak window`.

A display is not needed to build.  A task that cannot run prints the reason and
exits successfully, and a skip is never silent: a machine with no CEF
distribution, no `webkitgtk-6.0.pc` or no Tor daemon on `127.0.0.1:9050` skips
by name rather than passing.

The full command list, the key schemes and the modes are in the
[manual](docs/manual.md).

## Repository layout (abridged)

```text
README.md             this entry point
docs/                 the design chapters, the manual, the hacking guide, ADRs
core/                 Guile 3 core: anansi/ (modules) and tests/ (veritas)
editors/emacs/        the Emacs Lisp client and its ERT suite (M13, ADR-049)
host/crates/          the Rust workspace: one crate per seam
protocol/             schema.json plus the fixture corpus it is tested with
resources/            the demo film, the images and the badges this file shows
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

Questions, half-formed ideas and "this confused me" reports are all useful: open
an issue, or send a patch.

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

The work queue is the [GitHub milestones and
issues](https://github.com/jjba23/anansi/milestones), not a file in this tree.

A task is one pull request named after its id (`m6-01-...`). If a task is
blocked, ambiguous or bigger than a week, write the question down in an issue or
an ADR rather than guessing.

`maak ci` runs formatting, linting, the docs gate, the build and both test
suites.  `maak conformance-chromium` and `maak conformance-webkit` drive the
real engines and name their skip when the pinned distribution or
`webkitgtk-6.0.pc` is absent.

A change a viewer would see (a command, a key, a face, an engine behaviour) also
re-records the film above: `maak reshot` writes the long video, the short GIF
and the manual's per-feature clips, and [the hacking guide](docs/hacking.md) has
the checklist a release follows.

## License

MIT, © 2026 Josep Bigorra. The full text is in [LICENSE](LICENSE).

anansi stands on two sibling Guile projects:
[`lenkesamler`](https://github.com/jjba23/lenkesamler) (bookmarks: one file,
many formats, dead-link checking) and
[`araneola`](https://github.com/jjba23/araneola) (crawl, robots.txt, URL
canonicalisation, sitemap).

Both are MIT, both are consumed as pinned libraries through `anansi/internal/*`
wrappers, and neither is copied into this tree.
