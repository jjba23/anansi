# anansi — manual

*install it, run it, configure it, and read what it prints*

> This is the **user** manual.  The design and the plan live in
> [the README](../README.md) and the chapters beside this file; the
> contributor guide is [the hacking guide](hacking.md).  Where this manual and the
> code disagree, the manual is wrong — and that is a bug worth reporting.

# What you are running

anansi is a launcher, a Rust host, a Guile core, and -- when a window is open --
a small process for the window:

- `anansi` — the launcher.  It resolves directories, probes the engine, starts
  the two children, and stops them together;
- `anansi-host` — Rust: the engine views, input routing, the IPC server, the
  derived index, and the window's state;
- `anansi-core` — Guile 3: buffers, windows, modes, commands, hooks, prompt,
  history, bookmarks, sessions, and a REPL;
- `anansi-window` — GTK 4: the browser window, started by the host when
  `ANANSI_WINDOW=1`, fed one line of state at a time, and closed with the
  session (ADR-043).

Today the skeleton walks: a page really loads in Chromium, the core prints a
mode line built from what that page reported, and `maak window` puts the frame
and that mode line on screen.

Since `v0.43.0` a page also loads in WebKitGTK 6.0 on Linux
(`ANANSI_ENGINE=webkit`, `maak webkit`), behind a feature that is off by
default, and since `v0.44.0` `ANANSI_ENGINE` selects the engine `maak browse`
and =maak window= drive.

That release also gave the WebKit adapter devtools, permissions, document-start
preloads, download cancellation and a report of the WebKitGTK version the
machine holds.

Since `v1.1.0` a **windowed** WebKit session hosts the adapter in the window
itself (ADR-080): `ANANSI_ENGINE=webkit maak window` puts each page's own
`WebKitWebView` in its pane, so the page is drawn by the engine's widget at the
window's scale with no snapshot or page surface in between.

A session with no window -- `maak webkit`, the conformance suite, the probe and
the budget bench -- keeps the off-screen adapter.

Since `v1.1.8` a third engine is there as an opt-in experiment:
`anansi-engine-servo` drives `libservo` 0.9 on a software rendering surface
behind `servo-runtime` (ADR-082), and `ANANSI_ENGINE=servo` (or `maak servo`)
runs it through the pipeline.

Servo is experimental: `--engines` and `--doctor` mark it so, several
capabilities are named refusals, and it is never a release gate.

Each engine is also a build preset -- `chromium`, `webkit`, `servo` or
`all-engines`, or the matching =maak build-chromium=, `build-webkit`,
`build-servo` and `build-all-engines` tasks -- while the default build and the
gate carry no engine at all.

# Install

## With Guix (recommended: it is the gate's own environment)

```shell
git clone https://github.com/jjba23/anansi
cd anansi
guix time-machine --channels=channels.scm -- shell -m manifest.scm
```

That shell pins Guix, `maak`, `sift`, `veritas`, Rust (edition 2024, with
`cargo`, `rustfmt` and `clippy`), Guile 3 and `guile-json`.  Everything below runs
inside it.

Both package recipes (`guix.scm` and `default.nix`, M8-01) install the same tree:
the three binaries, the core and the configuration vocabulary on Guile's site
path with the core compiled ahead of time into `lib/guile/3.0/site-ccache`, the
pinned CEF runtime beside the binaries, the desktop entry, PNG icon and
AppStream metadata under `share/applications`, `share/icons/hicolor` and
`share/metainfo`, the README, LICENSE and manual under `share/doc/anansi`, and a
wrapped launcher.

## Distribution packages (Debian and Void)

The tree carries two distribution recipes beside Guix and Nix, both building
the WebKitGTK engine and staging the same layout `scripts/install.scm` writes
(ADR-102):

- `packaging/debian/anansi/debian/` is a debhelper 13 source package with
  `control`, `rules`, `changelog`, `copyright`, `watch`, `upstream/metadata`
  and an autopkgtest `smoke` test.  `maak debian-package` builds the `.deb` in a
  staging copy under `reports/packaging/debian`, checks its version against the
  tree and smokes the tree extracted from it; it prints a named skip when
  `dpkg-buildpackage`, debhelper's `dh` or `dpkg-deb` is missing.
- `packaging/void/anansi/template` is an xbps-src template with
  `build_style=cargo` and a `do_install` calling `scripts/install.scm`;
  `maak void-package` builds it through a void-packages checkout (named by
  `ANANSI_XBPS_SRC`, else the directory of `xbps-src` on PATH, else
  `/void-packages` or `~/void-packages`) and checks the package's version.  It
  refuses by name when `ANANSI_XBPS_SRC` is not a checkout, and prints a named
  skip when no checkout is found.

Neither distribution package compiles Chromium in: the pinned CEF runtime is
`cef.scm`/`cef.nix` (ADR-088), not something a distribution package downloads.
The CI packaging job runs both tasks with the Guix and Nix tasks; each is a
named skip when its tool is absent.  `maak release-check` reads the Debian
changelog's upstream version, the Void template's `version=` line and the Emacs
client's version beside the other version copies.

No RPM spec or Arch Linux `PKGBUILD` exists in the tree, and neither is
promised: Debian, Void and the Flatpak below are the supported distribution
formats.

## Flatpak (the sandboxed app)

`packaging/flatpak/org.jointhefreeworld.anansi.yml` builds anansi as a Flatpak
app — id `org.jointhefreeworld.anansi` — against the GNOME 51 runtime, with the
WebKitGTK 6.0 engine compiled in (ADR-108).  The manifest is the recipe and it
needs no `maak`: `flatpak-builder` and a clone are enough.  The SDK it builds
against is installed once:

```shell
flatpak install --user flathub org.gnome.Sdk//51 \
  org.freedesktop.Sdk.Extension.rust-stable//26.08     # once, for the build
flatpak-builder --user --install --force-clean --default-branch=stable \
  reports/flatpak-build packaging/flatpak/org.jointhefreeworld.anansi.yml
flatpak run org.jointhefreeworld.anansi
```

`flatpak-builder` is a separate package on most distributions.  Flathub's
`org.flatpak.Builder` app is the same program in a sandbox, and builds it where
the program is not installed; `--disable-rofiles-fuse` is what a sandboxed
builder needs (it cannot mount the read-only FUSE view of `/app`), and it must
be run from the clone's directory, because a sandbox cannot see `/tmp`:

```shell
flatpak install --user flathub org.flatpak.Builder
flatpak run --filesystem=host org.flatpak.Builder --user --install --force-clean \
  --default-branch=stable --disable-rofiles-fuse reports/flatpak-build \
  packaging/flatpak/org.jointhefreeworld.anansi.yml
```

`--default-branch=stable` is the ref the app is installed under — the same
branch `maak flatpak-package` exports and bundles.

With `maak` — this tree's task runner, which nothing above needs — one command
does that build, smokes the built app tree and writes a bundle you can copy to
another machine:

```shell
maak flatpak-package                                   # build, smoke, write the bundle
flatpak install --user reports/packaging/flatpak/anansi-1.1.48.flatpak
flatpak run org.jointhefreeworld.anansi
```

`maak flatpak-package` builds the manifest with `flatpak-builder` (or with
`org.flatpak.Builder`, as above), asks the built app its version, the host's
version, `--doctor` and `--engines` in a sandbox with the runtime it declares,
and writes `reports/packaging/flatpak/anansi-<version>.flatpak`.  It prints a
named skip when `flatpak` is missing, and when neither builder is installed.
The packaging CI job runs it beside the Guix, Nix, Debian and Void tasks.

What is inside is the layout every other recipe installs, under `/app`: the
browser (host and window), the Guile 3 core and its compiled cache,
`guile-json`, the configuration vocabulary, the siblings record, the desktop
entry, icon and AppStream metadata, and the documents.  The interpreter, the
collector and `guile-json` are built from their tarballs into the same `/app`,
because the GNOME runtime carries none of them.

What it renders with is the runtime's **WebKitGTK 6.0**: `anansi --engines`
inside the Flatpak answers WebKitGTK available, and Chromium is not compiled in
— the pinned CEF distribution is a package of its own (ADR-088), and the
Flatpak does not carry a second browser stack.

Your configuration is the sandbox's own directory, which you edit from your
shell while anansi runs — the core reloads from source as it always does:

```shell
~/.var/app/org.jointhefreeworld.anansi/config/anansi   # config.scm, modes/
~/.var/app/org.jointhefreeworld.anansi/data/anansi     # history, bookmarks, sessions, outlines
```

The sandbox grants the network, Wayland or X11, audio, the GPU and your
download directory (`~/Downloads`), and nothing else: no home directory, no
host programs, no session bus name.  A password backend that runs
`keepassxc-cli` or `op` therefore does not find them inside the sandbox; grant
it `--talk-name=org.freedesktop.Flatpak` (Flatseal does that in two clicks) and
name `flatpak-spawn --host` before the program.  The same four questions the
package smokes ask are answered inside the sandbox:

```shell
flatpak run org.jointhefreeworld.anansi --version
flatpak run org.jointhefreeworld.anansi --doctor
flatpak run org.jointhefreeworld.anansi --engines
```

## With your own toolchain

You need Rust 1.92 or newer, Guile 3 with `(json)` available, and — for the full
gate, not for building — `maak`, `sift` and `veritas`.  Check the interpreter
first, because the first `guile` on `PATH` is not always the one with
`guile-json`:

```shell
guile -c '(use-modules (json))' && echo "this guile is fine"
```

If it is not, name the one that is: `export ANANSI_GUILE`/path/to/guile=.

The host links `libguile`, so a build also needs Guile 3's development files on
`pkg-config`'s path — `pkg-config --modversion guile-3.0` answers, or
`host/crates/guile-safe`'s build script says so by name.  Nothing in a build
needs `maak`: it is this tree's task runner, not a prerequisite.

## Install from a checkout (no Guix or Nix)

### Without `maak`

A checkout builds and installs with `cargo` and the installer every recipe
shares — the same two steps `maak install` runs:

```shell
cargo build --release --locked --features anansi-host/webkit-runtime
guile scripts/install.scm --prefix "$HOME/.local" --build-dir target/release \
  --guile "$(command -v guile)"
"$HOME/.local/bin/anansi" --version
```

`--features anansi-host/webkit-runtime` compiles the WebKitGTK engine in (drop
it for a build with no engine, or use `cef-runtime` beside a CEF distribution,
below); `--prefix` is any absolute prefix, `/usr/local` included.  The Flatpak
is the same story with one manifest instead of two commands — see above.

### With `maak`

`maak install` builds a release with the engines this machine can build and
installs the same layout the package recipes write into `$HOME/.local`, or into
the absolute prefix `ANANSI_PREFIX` names (ADR-097):

```shell
maak install
ANANSI_PREFIX=/usr/local maak install
```

The engine features are chosen from what is on the machine:
`anansi-host/cef-runtime` when a CEF distribution is found (`ANANSI_CEF`,
`CEF_PATH` or `~/.cache/anansi/cef`, ADR-041), `anansi-host/webkit-runtime` when
`pkg-config` finds `webkitgtk-6.0.pc`, and neither otherwise -- the task logs
which it chose, and an installed launcher with no engine still answers why in
`anansi --engines`.

The script can also install a build that already exists:

```shell
guile scripts/install.scm --prefix /path/to/prefix --build-dir target/release \
  --guile /path/to/guile-with-json
```

It installs the launcher and sibling wrappers (naming `ANANSI_CORE_DIR`,
`ANANSI_GUILE`, the Guile load paths and, when CEF was found, `ANANSI_CEF` and
`LD_LIBRARY_PATH`), the core and its compiled cache, the configuration
vocabulary, the siblings record, the desktop entry, PNG icon, AppStream
metadata, and the README, LICENSE and manual under `share/doc/anansi`.

CEF's resources are links into the distribution, never copies.
`maak install-smoke` (part of `maak ci`) installs a debug build into
`reports/packaging/install-smoke` and asks the installed launcher its version,
host version and `--doctor`.

## Chromium (only if you want the real engine)

An **installed** anansi already has it.

Both package recipes -- `guix.scm` and `default.nix` (M8-01) -- take the pinned
distribution as the package `anansi-cef` (M8-06,
[ADR-088](adr/088-the-pinned-cef-runtime-is-a-package-the-installed-tree-finds.md)),
compile the Chromium adapter in, and name the distribution from the launcher's
wrapper, so `anansi --engines` answers chromium available out of the store it
came from, with no cache, no `maak cef-fetch` and no network:

```shell
guix time-machine --channels=channels.scm -- build -f guix.scm   # or: nix build .#anansi
guix time-machine --channels=channels.scm -- build -f cef.scm    # the runtime alone (or: nix build .#anansi-cef)
```

A **checkout** is the other case: it builds against the pinned distribution out of
a cache, and `maak cef-fetch` fills it.

```shell
maak cef-fetch
```

That fills the standard cache, `~/.cache/anansi/cef`, and starts no browser: the
`cef` crates' build script fetches the pinned distribution, verifies its digest,
unpacks it, and copies the runtime files beside the build's binaries.

The first fetch needs the network and a few minutes, and about 3.5 GB of disk;
every later build reads the cache and needs neither.  Every CEF task finds the
distribution in `ANANSI_CEF`, then `CEF_PATH`, then that standard cache, so the
variable is only needed to keep it elsewhere:

```shell
export ANANSI_CEF=$HOME/cef      # any directory you own
```

The policy behind this — checksum pins, no vendoring, no sandbox escape hatch — is
[ADR-041](adr/041-cef-distribution.md).

## WebKit (optional, and only for the second engine)

The WebKit adapter ([ADR-064](adr/064-the-webkit-adapter-is-an-in-process-gtk-view.md))
drives the WebKitGTK 6.0 the machine has; there is nothing to fetch and nothing
to pin.  What it needs is a **development** file, because the adapter links the
library:

```shell
pkg-config --modversion webkitgtk-6.0   # any version: WebKitGTK is not pinned here
```

Package names: `webkitgtk6.0-devel` on Void and Fedora, `libwebkitgtk-6.0-dev`
on Debian and Ubuntu, `webkitgtk-6.0` on Arch.  It is **optional**: `maak ci`
and `maak build` never need it, because the real adapter sits behind the
`webkit-runtime` feature and that feature is off by default.

Without it the tree still builds, WebKit is simply absent from `--engines` with
a sentence naming the feature.

WebKitGTK 6.0 is GTK 4, so the GTK 4.18 development files the window already
needs are the rest of the build-time requirement.

WebKitGTK's own sandbox (bubblewrap) stays on: `WEBKIT_DISABLE_SANDBOX` is never
set, and a machine where the sandbox cannot run gets WebKit reported unavailable
instead of a weakened browser.

Nothing is pinned: since `v0.44.0` `anansi --doctor` reports the version of the
WebKitGTK this build actually links.

## Checking the engine

`anansi --doctor` answers what this build pins and what the machine has, as
JSON.  The launcher forwards it to `anansi-host`, which is the process that
carries the adapters (the same report is there if you run the host directly):

```shell
anansi --doctor
anansi --engines
anansi --capabilities
```

`--capabilities` answers a different question from `--engines`: it prints the
rows of the engine capability matrix as this build answers them, with the
evidence behind every `yes` and a sentence behind every `no` or `negotiated`.

Chromium, WebKit and the experimental Servo each have an adapter here, so all
three have rows; `available` still says whether this binary can drive each one,
and the rows are what the adapter declares when it can.

Each adapter's rows are its own capability audit, compiled whether or not its
runtime feature (`cef-runtime`, `webkit-runtime`, `servo-runtime`) is on, so the
table prints from a build that links no engine at all and `available` is the
other question.

Servo's column is the experimental adapter's own audit (ADR-082): `--engines`
marks its entry `experimental`, its gaps are named in the rows, and it is never
a release gate; an engine with no adapter at all would be one sentence and no
rows, because a row for an engine this tree cannot drive would be a projection
and not a capability.

The JSON is stable enough for a script to read: `source`, `note`, and an
`engines` array whose entries hold `rows` of `capability`, `row`, `support`,
`reason` and `evidence`.

`--engines` marks the experimental Servo entry `experimental: true` and the
other engines have no such field; `--doctor` carries a `servo` object beside its
`webkit` and `cef` reports (adapter, `experimental`, the `libservo` pin it was
built against, and the reason when the adapter is not compiled in).

A session that first uses Servo prints one sentence saying it is experimental
and never a release gate.

A row can be `negotiated` for a reason that is the design: `back` and `forward`
are the session's visit tree (see [Navigation](#navigation)), and the core
navigates every pane to the visit's URL, so the engine has no back or forward
call and needs none -- an engine history beside the visit tree would be a second
writer of the same state.

A `no` that names a rule is a refusal you can read: on an engine whose `preload`
capability answers `no` -- Chromium, since `v0.44.0` -- a `document-start`
content rule fails with `capability-missing` and `content` as the reason, and an
intercept action outside `block`, `allow`, `upgrade`, `redirect` and `headers`
fails at `intercept[0].action`.

The `cef` object names `pinned` (the release the bindings were generated for),
`chromium` (the Chromium release inside it), `minimum` (the oldest release this
adapter loads), `named` (whether the environment named the root), and
`distribution`: the `root` that was probed, the `version` the distribution
states in its `include/cef_version.h`, whether it is `supported`, and the reason
when it is not.

The same version appears on the `chromium` row of `--engines`, and both reports
answer availability from the same probe.

The `webkit` object is the second engine's answer, and since `v0.44.0` it holds
`adapter` (whether this build carries the adapter), `version` (the WebKitGTK the
linked library reports, omitted when there is none) and `reason` (the sentence
why it is absent, omitted when the version is there).

The version is asked of the library itself -- `webkit_get_major_version` and its
two companions -- rather than read from a pin or from `webkitgtk-6.0.pc`, so it
is what the machine that renders the page holds; the WebKit entry of `--engines`
carries the same `version` when the library answers, and there is no floor to
refuse, because WebKitGTK is not pinned here.

A root can hold more than one unpacked release; the newest **supported** one is
the reported engine, so an old directory that a previous download left behind
does not turn a working engine absent.

WebKit's availability is two facts and no variable: this build's
`webkit-runtime` feature, plus the `webkitgtk-6.0` library the machine has.
`ANANSI_SERVO` is not an engine: that adapter is not in this tree, so its row
stays absent with that reason, whatever the variable names.

A distribution the environment names that is older than `minimum` is refused
**before** its library is loaded.  A session that would use it prints the
version it found, the floor and the pin in one sentence and exits non-zero;
`--doctor` reports `supported: false` with the same sentence.

A runtime installed without the C++ headers has no version to read; it is
loaded, and the report says the version is unknown instead of guessing one.

A stale standard cache does not trigger the refusal, because the loader does not
promise to use it; it is still shown in `--doctor` as a discovery, not as the
engine the loader opens.

A binary built with `cef-runtime` links `libcef.so`, and the loader resolves it
before `main` runs.  Put the distribution's directory on `LD_LIBRARY_PATH` (what
`maak cef` does) even for `--doctor`; without it the binary cannot start, which
is a packaging fact and not a report.

A **packaged** binary is the case where nothing has to be set: the link step
puts the distribution's directory in the binary's RUNPATH, the wrapper names the
same package as `ANANSI_CEF`, and the runtime's resources are installed beside
the binaries, so an installed `anansi` starts and reports Chromium with no
`LD_LIBRARY_PATH` and no cache (M8-06, ADR-088).

## Upgrading the engines

`maak engines-update` is the one command for an engine bump (ADR-112): it asks
crates.io for the latest `cef`, `servo` and `webkit6`, takes the CEF release
the newest `cef` crate pins from CEF's index, hashes the archive (or uses the
file `ANANSI_CEF_ARCHIVE` names), rewrites every copy (`cef.scm`, `cef.nix`, the
adapter constants, the crate requirements and `SERVO_VERSION`) and runs
`cargo update` for the rest of the Rust graph.  `maak engines-check` is the
offline check `maak ci` runs: it decodes CEF's Guix and Nix hashes and refuses
any copy that disagrees.  WebKitGTK itself is the distribution's library and is
upgraded with the system package; `anansi --doctor` names the version the
linked library reports.

# The tasks you will actually run

| Task | What it does | Needs an engine? | Needs a display? |
| --- | --- | --- | --- |
| `maak demo` | the whole pipeline with the scripted engine double | no | no |
| `maak cef-fetch` | fetches the pinned distribution into the cache root | no: it is how you get one | no |
| `maak cef` | the adapter's probe, then the pipeline with real Chromium | CEF | yes (or `xvfb-run`) |
| `maak webkit-probe` | the WebKit adapter's own probe against real WebKitGTK 6.0 | WebKitGTK (optional) | yes (or `xvfb-run`) |
| `maak webkit` | the whole pipeline with real WebKitGTK 6.0 (`ANANSI_ENGINE=webkit`) | WebKitGTK (optional) | yes (or `xvfb-run`) |
| `maak browse` | visits `ANANSI_URL` (default Hacker News) in the engine `ANANSI_ENGINE` names (default `chromium`) | CEF, WebKitGTK under `ANANSI_ENGINE=webkit`, or the experimental Servo under `ANANSI_ENGINE=servo` | yes (or `xvfb-run`); not for Servo |
| `maak window` | the same visit, with the browser window, until you close it; a WebKit session hosts the engine in the window (ADR-080) | the same engine choice | yes |
| `maak servo-probe` | the experimental Servo adapter's own probe against real libservo 0.9 | libservo (built from the pinned crates) | no |
| `maak servo` | the whole pipeline with the experimental Servo engine (`ANANSI_ENGINE=servo`) | libservo (built from the pinned crates) | no |
| `maak engines-check` | fail when an engine pin disagrees between its copies | no | no |
| `maak engines-update` | upgrade CEF, the WebKit bindings and Servo to the latest releases and run `cargo update` | no | no |
| `maak ci` | the gate: format, lint, docs, build, test | no | no |
| `maak conformance` | the engine conformance suite against the scripted double | no | no |
| `maak conformance-chromium` | the same suite against real Chromium | CEF (skips) | yes (or `xvfb-run`) |
| `maak packaged-conformance` | the same suite against the CEF distribution the packages build (#43) | CEF from `guix` or `nix` (skips) | yes (or `xvfb-run`) |
| `maak conformance-webkit` | the same suite against real WebKitGTK 6.0, the frame backend and the windowed native session | WebKitGTK (skips) | yes (or `xvfb-run`) |
| `maak fmt` | writes the formatting the gate checks for | no | no |
| `maak lint` | clippy, sift, and the portability lint | no | no |
| `maak docs` | the docs gate: every command, every public export | no | no |
| `maak build` | `cargo build --workspace --locked` | no | no |
| `maak build-chromium` | builds the workspace with only the Chromium (CEF) engine | CEF | no |
| `maak build-webkit` | builds the workspace with only the WebKit engine | WebKitGTK (optional) | no |
| `maak build-servo` | builds the workspace with only the experimental Servo engine | libservo (built) | no |
| `maak build-all-engines` | builds the workspace with all three engines | CEF, WebKitGTK, libservo | no |
| `maak install` | builds a release with the engines this machine can build and installs the recipes' layout into `ANANSI_PREFIX` (default `$HOME/.local`) | the engines this machine can build | no |
| `maak install-smoke` | installs `target/debug` into `reports/packaging/install-smoke` and asks the installed version, host version and `--doctor` (part of `maak ci`) | no | no |
| `maak debian-package` | builds `packaging/debian/anansi/debian` with debhelper and smokes the `.deb`'s extracted tree (M8-07) | no | no |
| `maak void-package` | builds `packaging/void/anansi/template` through xbps-src and checks its version (M8-07) | no | no |
| `maak flatpak-package` | builds `packaging/flatpak/org.jointhefreeworld.anansi.yml`, smokes the app tree and writes `anansi-<version>.flatpak` (M8-08) | no | no |
| `maak unit` | both test suites | no | no |
| `maak bench` | the walking-skeleton benchmark artifact | no | no |
| `maak bench-memory` | the real 20-tab memory artifact, with CEF | yes | no (offscreen) |
| `maak bench-webkit` | the WebKit budget artifact and its gate (M9-09) | WebKitGTK (skips) | yes (or `xvfb-run`) |
| `maak bench-webkit-native` | the windowed WebKit session's latency artifact and its gate (#48) | WebKitGTK (skips) | yes (or `xvfb-run`, plus `Xvfb` for the private display) |
| `maak bakeoff` | both display backends measured; writes ADR-034's artifact | no | no |
| `maak gif` | films the window, the live sites and the config as the short demo GIF (ADR-089, ADR-090); `ANANSI_FILM_FEATURE=` narrows it to one feature | the chosen engine (CEF by default) and the network for a web scene | yes (or `xvfb-run`) |
| `maak video` | the same session as the long, high-quality video (H.264, 30 fps, 1280 wide) | the chosen engine (CEF by default) and the network | yes (or `xvfb-run`) |
| `maak film` | both cuts from one session | the same | yes (or `xvfb-run`) |
| `maak doc-gifs` | one GIF per feature into `resources/docs/`, the clips this manual embeds | the same | yes (or `xvfb-run`) |
| `maak reshot` | re-records every published film: the README's video and GIF and the manual's clips | the same | yes (or `xvfb-run`) |

## `maak demo` — the pipeline, no browser

```shell
maak demo
```

What you should see, in order: the host listening on its socket, the core
connecting, the view being created, the URL being opened through the command
registry, the load events arriving, and the mode line.  It ends by quitting with
the same command `C-x C-c` will run.

## `maak cef-fetch` — the pinned distribution, without a browser

```shell
maak cef-fetch
ANANSI_CEF=$HOME/cef maak cef-fetch     # somewhere else
```

The fetch is the `cef` crates' own build script, and this task only names the
root and runs the smallest build that reaches it.  It works with no display, no
core and no browser; on a complete cache it downloads nothing and finishes in
seconds.

What it prints at the end is the root it used and the `export` line that names
it, so the next question — "where did my 3.5 GB go?" — is answered before it is
asked.  It fails, rather than reporting a cache it did not fill, when the build
comes back without a distribution.

`maak cef-stop` is the cheapest proof that what landed runs.

## `maak cef` — the real engine

```shell
maak cef
```

It runs two things.

First `cef-probe`, which checks the adapter against a real browser: the view
attaches, a `data:` URL loads, its title and URL arrive, a script is evaluated,
a frame of the view's size is painted, pointer/key/text/IME input reaches a
field (read back to prove it), a generated one-second video plays, and a page
held open by a local server is stopped and must report a terminal load event.

Then the whole pipeline runs with Chromium, and the core prints its mode line
from the events.

For the stop proof alone:

```shell
maak cef-stop
```

`maak cef-stop` is the skip-safe entry point: with no distribution to drive — no
named root and no standard cache — it prints the named skip and exits
successfully, before CEF's loader can fail.  `maak cef` itself also prints that
skip; `cef-stop` runs only the stop proof.

## `maak webkit-probe` and `maak webkit` — the second engine

```shell
maak webkit-probe
maak webkit
```

`maak webkit-probe` runs the WebKit adapter's own probe against the WebKitGTK
6.0 this machine has, built with `--features webkit-runtime`.

`maak webkit` builds the same way and then runs the whole pipeline — the
launcher, the host and the core with `ANANSI_ENGINE=webkit` — and prints the
mode line from what a real WebKit page reported, the way `maak browse` does for
Chromium.

Set `ANANSI_ENGINE=webkit` yourself to run any other part of the tree against
WebKit.

Both need the `webkitgtk-6.0` development files (see **WebKit** in the install
section above) and a display, or `xvfb-run`, because a WebKit view is a GTK widget
in a real window.  Neither is part of `maak ci`: WebKit is never a build
requirement.

What the adapter is, and what it is not: with no window in play --
`maak webkit`, `maak webkit-probe`, `maak conformance-webkit`,
`maak bench-webkit` -- each view is a `WebKitWebView` in a fixed-size,
undecorated, **minimized** GTK window, because a snapshot needs a mapped surface
and the surface must not be in your face (ADR-064); a frame comes from
`webkit_web_view_get_snapshot`, is resampled to the contract's size, and reaches
the browser window on the page surface Chromium's frames take.

`maak bench-webkit-native` (#48) is the measurement that does open the window
and host the view in its pane.

In a **windowed** session (`ANANSI_ENGINE=webkit maak window`) the window itself
hosts the adapter instead (ADR-080): the view's `WebKitWebView` is a child of
the page area at its pane's rectangle, so the page is drawn by the engine's own
widget at the window's scale, with no snapshot and no page surface in between;
the host drives it over the engine-control wire.

A windowed session's `M-x accessibility-tree` answers too: the pane's wrapper is
a labelled group carrying the view's `anansi webkit view <n>` accessible name,
so the AT-SPI walk finds each view's page even in a split (ADR-080).

The sandbox stays on — `WEBKIT_DISABLE_SANDBOX` is never set — and each view has
its own ephemeral session, so a per-view proxy and per-view cookies are the
engine's own.

Since `v0.44.0` the adapter also opens an inspector (developer extras are on,
and `M-x devtools` shows `WebKitWebInspector`), answers a page's permission
request (a queued `WebKitPermissionRequest` is resolved by `apply_permission`)
and runs document-start preloads (a `WebKitUserScript` at `Start` on the view's
`WebKitUserContentManager`; ADR-065).

Since `v0.45.0` it prints a page to PDF headlessly (`WebKitPrintOperation`
driven to GTK's "Print to File" backend; ADR-066).

The page's accessibility tree is exported from the session's AT-SPI bus, where
WebKit publishes it for assistive technology: the adapter walks it the way a
screen reader does, from the registry to this process's window and on to the
node the web content process serves, and the probe requires a heading, a link
and a button by role and name in a real page (ADR-067).

A block rule now blocks the host it names -- subresources included, which is
what a blocklist is mostly for -- and a rule whose action this engine cannot
apply is refused by name (ADR-068).

Each view's network session carries WebKit's Intelligent Tracking Prevention, on
by default, and a saved blocklist is stored by content so the same rules are
loaded rather than compiled (ADR-069).

`maak webkit-probe` passes 36 checks against real WebKitGTK 6.0, the newest
proving path, page-domain, party, resource-type and allow rules against a local
listener and a mixed included/excluded page-domain refusal.

What the adapter still does not do is refused by name rather than ignored: no
upgrade, redirect or header rewrite, and no rule mixing included and excluded
page domains; request rules are block and allow rules with the supported
matchers (see **Inspector and accessibility tree** and **Saving a page as a PDF
or a screenshot** below).

## `maak bench-webkit` — the WebKit budgets

```shell
maak bench-webkit
```

M9-09's gate: while `maak bench` measures the host seams with the scripted
double, `maak bench-webkit` builds
`host/crates/anansi-host/examples/webkit_bench.rs` in release with
`webkit-runtime` and measures the real WebKitGTK adapter at 1280×720 — a fresh
view's first frame (attach, navigate, load and the first resampled snapshot), a
dirty frame to its delivered snapshot, typed text and a click delivered on the
host's 16 ms frame clock to the next `take_frame`, one view's attach and
destroy, and a memory soak over two views (`ANANSI_SOAK_NAVIGATIONS`
navigations, 200 by default) judged by M7-02's 15% rule.

It writes `reports/bench/webkit.json` and then runs
`scripts/budget-gate.scm --webkit`, which compares every `webkit.<path>` row
against `config/budgets.scm`'s `webkit-scenarios` separately (10% tolerance, a
missing row fails as `UNMEASURED`, ADR-072).

A machine without `webkitgtk-6.0.pc` on pkg-config's path, or with no display
and no `xvfb-run`, gets a named skip and no artifact; a harness that prints
`skipped:` because GTK could not open its display writes no artifact and the
task compares no budget.  A skip is named, never a measured number.

The CI workflow runs the task as its own job.

## `maak bench-webkit-native` — the windowed WebKit session's latency

```shell
maak bench-webkit-native
```

Issue #48's follow-up to M9-09, and the windowed shape's side of ADR-080:
`maak bench-webkit` measures the off-screen adapter in the host's process, while
this task builds `host/crates/chrome/examples/webkit_native_bench.rs` and
`anansi-window` in release with `anansi-chrome/webkit-runtime` and opens the
real `anansi-window --engine webkit` over a private `Xvfb`.

It measures three rows at 1280×720 and scale 1.0 — a fresh view's first frame
(attach, navigate and the first painted pixel), typed text through the
engine-control wire to the page's repaint (input to paint), and one `evaluate`
call's round trip across the wire — writes `reports/bench/webkit-native.json`,
and runs =scripts/budget-gate.scm --webkit-native= against
`config/budgets.scm`'s `webkit-native-scenarios` (10% tolerance, a missing row
fails as `UNMEASURED`).

The harness reads pixels with Xlib's `XGetImage` loaded at run time from the
private display; no network is used.

The measured release run (2026-12-17, WebKitGTK 2.50.3) put p95 at 251.3 ms for
the first frame, 32.4 ms for input to paint and 6.4 ms for one call's round
trip; over seven release runs the first-frame p95 ranged 251–578 ms while input
to paint stayed 32.4–37.3 ms.

The input-to-paint sample starts at the wire's `text` call; the off-screen
`webkit.input-to-frame` row also includes the host's 16 ms frame clock, so the
like-for-like comparison is about 48 ms against 66.1 ms.  `docs/quality.md` the
gates have the full table and named gaps.

A machine without `webkitgtk-6.0.pc`, with no display and no `xvfb-run`, or
without `Xvfb` or Xlib gets a named skip and writes no artifact, and the task
compares no budget.  The CI WebKit budgets job runs it beside `maak bench-webkit`.

## `maak conformance` — the engine contract, with and without a browser

```shell
maak conformance
maak conformance-chromium
maak conformance-webkit
```

The suite is one list of checks with a driver per engine.  `maak conformance`
drives the scripted double, so it needs no browser, display or network, and it
is what `maak ci` runs.

`maak conformance-chromium` drives real Chromium through the adapter: the load's
URL, title and terminal state, a reload's own load, an evaluation and its
refusal, input reaching the page, a frame of the presented size, and the named
refusals for an unknown view and a missing capability.

It also runs the whole popup path as its own process tree: a page clicks a
`target`_blank= link, real CEF reports `on_before_popup`, and the host and core
turn it into an active child tab.

`maak conformance-webkit` is the same suite against real WebKitGTK 6.0 through
the WebKit adapter, and it prints a named skip when `webkitgtk-6.0.pc` is
absent, so a machine without the development files does not fail every push.

Without a pinned distribution the Chromium task prints a named skip and passes,
so a runner with no browser does not fail every push.  The skip names the
missing distribution, and a green run without it means the browser ran; =maak
conformance= is the half that needs none.

On a headless machine both real-engine tasks run under `xvfb-run` when that is
available, because CEF initialises an ozone platform and WebKitGTK wants a
mapped GTK surface even for an off-screen view.

## `maak browse` — a page of your choosing

```shell
maak browse
ANANSI_URL=https://en.wikipedia.org/wiki/Guile_(programming_language) maak browse
ANANSI_ENGINE=webkit maak browse
```

The engine is `ANANSI_ENGINE`, defaulting to `chromium`; `ANANSI_ENGINE=webkit`
drives WebKitGTK 6.0 through the WebKit adapter instead, and needs
`webkitgtk-6.0.pc` on pkg-config's path.  A name that is neither `chromium` nor
`webkit` is refused by name before anything starts.

The visit ends when the page settles: `maak browse` opens no window, and what
you watch is the engine, the IPC and the core doing their jobs.

## `maak window` — the browser window

```shell
maak window
ANANSI_URL=https://example.org maak window
ANANSI_ENGINE=webkit maak window
```

`ANANSI_ENGINE` chooses the engine here too: `ANANSI_ENGINE=webkit maak window`
puts WebKitGTK 6.0 behind the same window and page surface, so the frame the core
laid out, the chrome bar and the mode line are the same code with a different
engine underneath.  An unknown name is refused by name.

The same page, in a window: the frame the core laid out -- the pane it placed
and the focus it stated -- and the chrome bar under it, whose mode line is the
core's own row: the buffer's name, the modes enabled on it, the load state, the
title and the address, styled one span per role (ADR-051).

Two more spans are there only when they have something to say: `1.5x` when the
page is zoomed away from its own size (nothing at 100%) and `3/17` while a page
search is open, which is the match the engine is on over how many it found.

A mode-line value or a tab title longer than its room is cut with an ellipsis
(the mode line shows about 120 characters, a tab about 32) rather than sizing
the window to the text; the full text is still the accessible name a screen
reader reads, and the echo area wraps instead of widening.

With no URL to open, the window starts on the browser's own start page, which
the core renders from SXML into a data URL, so the first thing you see names the
keys rather than showing an empty pane.  The page is friendly to shape: the eight
`start-page-*` rows set its heading, lede, clickable quick links, keyboard list
and the Recent visits and Bookmarks cards built from the session's local
history and bookmark tree, and a reload picks them up for the next new tab.  The strip's + button and CUA's `C-t` also open a fresh tab on that page
(`new-tab`).

Close the window or type `C-x C-c` in it, and the session ends the way every
session ends: the host closes the socket, the core stops through its `closed`
path, and the launcher stops the other processes.

![The start page anansi builds from SXML: the keys, and nothing fetched.](../resources/docs/start.gif)

*The start page anansi builds from SXML: the keys, and nothing fetched.*

This is the one task whose **build** needs something the others do not: GTK 4.18
or newer, with its development files, because the window and the chrome crate
are `gtk4-rs` with the `v4_18` feature.  A runtime library is not enough —
`pkg-config` has to find `gtk4.pc`, and 4.16 is too old.

Nothing about that needs a display: the crate compiles off-screen, and a machine
can run `maak demo` for ever without it.

`maak ci` and `maak build` compile the whole workspace, so they need the headers
too; the message when they are missing, and the package names per distribution,
are in the troubleshooting section below.

The page area draws the page.

Chromium paints off-screen in the host, the host puts each frame in a page
surface -- one `v<id>.bgra` file per view, a header naming the frame followed by
its pixels, in the session's runtime directory -- and the window imports it and
composites it into the pane (ADR-034, ADR-044, ADR-046).

A windowed WebKit session is the exception since `v1.1.0`: the window hosts the
engine and its widget **is** the pane, so nothing is written to the surface
(ADR-080).

The file is what lets a page reach a window that is a process of its own: the
window cannot be in the host, because GTK 4 and CEF each need the process's main
thread and its GLib context, and one process cannot give both to both (ADR-043).

The host never waits for the window to read a state.  A window that stalls -- a
suspended process, a toolkit behind a debugger -- leaves one pending state and a
stale picture when it comes back, while the session keeps answering the core.

A resize that publishes a newer frame between the state and the read is a
skipped frame, not a torn one: the pane draws the last picture it had for a
tick, and then the frame the next state names (ADR-046).

The page in the window is a page you can use.  Clicking a link follows it,
clicking a field puts the page's own caret in it, the wheel or a trackpad
scrolls the pane under the pointer, and typing goes to the focused pane and to
the focused field (ADR-045).

A right click opens anansi's context menu instead of Chromium's: the host
consumes both halves of the click and the core opens a menu with the page's
actions.  By default the menu is traditional: it opens at the pointer and its
selection follows the mouse, and a click runs the row under the pointer.

With `(anansi! 'context-menu 'emacs)` the same right click opens the Emacs +
Vertico bottom prompt, where typing narrows the rows and the arrows choose.  The
same menu is `M-x context-menu`, an ordinary bottom prompt, so a keyboard user
can open it without a mouse.

The mouse's back and forward buttons walk the visit tree, the same commands `H`
and `L` run.

A click on a tab in the strip switches to that tab and a middle click closes it;
every tab also carries a close mark (`×`, a `Button` named for the tab it
closes) beside its title, and a `+` button at the end of the strip (a `Button`
named `New tab`) opens a fresh tab on the start page, so opening and closing a
tab are one click a person can see -- the tab strip is a mouse target as well
as `C-x t`.

The keyboard is the core's too: the window sends every key to the host, and the
host routes it through the compiled keymap the core pushed, so `g` and `F5` run
`reload` in the focused pane, `C-g` runs `stop`, `H` and `L` walk the visit
tree, `C-x h` shows it, `C-x 2` splits and `C-x C-c` quits.

A key the map does not bind goes on to the page with its text and release.  Each
event is one `input` line from the window to the host, and the host hands a page
key to that pane's engine on its frame clock, so typing is never a core request.
A title the page changes while you type shows up in the mode line at once.

# Navigation

| Key (emacs) | Key (cua) | Command | What it does |
| --- | --- | --- | --- |
| `M-x` | `M-x` | `execute-extended-command` | choose a command by name, giving its arguments on the same line |
| `C-x C-f` | `C-o` | `open` | ask for a URL or search and open it in the focused pane |
| `M-s l` | `—` | `consult-open` | open a place chosen from buffers, bookmarks, history and downloads |
| `M-s r` | `—` | `consult-search` | search places, commands and the web as you type |
| `C-x b` | `—` | `switch-buffer` | switch the focused window to another buffer |
| `C-x 4 b` | `—` | `switch-buffer-here` | point the focused pane at an existing buffer, leaving other panes alone |
| `C-x 4 f` | `—` | `open-url-new-buffer` | open a URL in a new independent buffer in the focused pane |
| `C-x 4 n` | `—` | `new-buffer` | give the focused pane a fresh buffer on the start page |
| `—` | `C-t` | `new-tab` | open a fresh tab on the configured start page |
| `C-x C-s` | `—` | `save-page` | save the focused page as a PDF or a BMP screenshot |
| `C-x 8 RET` | `—` | `insert-char` | insert a Unicode character by name or code point into the focused field |
| `C-x 8 e` | `—` | `insert-emoji` | insert an emoji into the focused field |
| `C-c h` | `M-l` | `hint` | label the page's links, buttons and fields and follow the one you pick |
| `C-c n` | `—` | `hint-new-tab` | label the page's links and open the one you pick in a new tab |
| `C-c j` | `—` | `jump-heading` | list the page's headings and scroll to the one you pick |
| `C-h b` | `C-h b` | `describe-bindings` | list every key binding of the grammar in force |
| `g` | `F5` | `reload` | reload the page the focused pane is showing |
| `R` | `R` | `restart` | restart the focused page after its renderer crashed |
| `C-g` | `C-g` | `stop` | stop the load in the focused pane |
| `H` | `M-LEFT` | `back` | go to the visit before this page |
| `L` | `M-RIGHT` | `forward` | go to the newest visit from this page |
| `C-x h` | `—` | `visit-tree` | show this page's branch of the visit tree |
| `C-x C-+` | `C-+` | `zoom` | set the page's zoom factor (type the factor after the name in `M-x`) |
| `C-v` | `PGDN` | `scroll-page-down` | scroll the focused page down by 90% of the pane |
| `M-v` | `PGUP` | `scroll-page-up` | scroll the focused page up by 90% of the pane |
| `HOME` | `HOME` | `scroll-to-top` | scroll the focused page to its top |
| `M-<` | `C-HOME` | `scroll-to-top` | the Emacs and CUA page-top chords |
| `END` | `END` | `scroll-to-end` | scroll the focused page to its end |
| `M->` | `C-END` | `scroll-to-end` | the Emacs and CUA page-end chords |

`M-x` opens the command palette over every command with an interactive spec.  It
shows ten matches, filters by command name as you type, and runs the chosen row
through the same `call-interactively` a key uses.

A command that needs an argument is given it on the same line:
`M-x tab-new example.org` is one row, and Return runs `tab-new` with that
address.

The answers are the words after the name, one per argument the command asks for,
and each is checked against the kind of question -- a `zoom` factor must be a
number, an engine must be one of the schema's names.

Choosing an argument-taking command by name alone refuses and says what to type,
because this core opens no argument prompt of its own.

The tab commands live under `C-x t` in the emacs scheme; the table and what each
one does are in [Tabs](#tabs).

`reload` asks the engine to reload the page the focused pane is showing.  The
engine keeps the page's own history, form state and scroll position as it
defines them; the core does not re-navigate to the URL it happens to hold, and
the browser's history is the visit tree, not the engine's back/forward list.

The engine reports the URL, title and load state it always does.

`stop` cancels the load the engine is already running and leaves the page's URL,
title and painted pixels alone.

The engine ends a cancelled load with its `failed` state; that is the end of a
request you made, not a page error, so the core does not replace the page with
the error page and the mode line says the load failed rather than pretending it
finished.

Stopping a pane that is not loading is not an error; a pane with no view says so
by name.  `C-g` is the Emacs `keyboard-quit` reflex, and it is not the leader
(`ESC`), so an insert mode still uses `ESC` to leave the page.

`zoom` asks for a factor, where `1.0` is the page's own size, `1.5` is 150% and
`0.5` is half, and accepts 0.25 through 5.0.  The factor is kept in the buffer's
variables, so every pane showing that buffer shows it at the same size, and it
is applied again to each document the buffer loads, so a navigation does not
reset the page to 100%.  The core refuses a factor outside the range rather than
clamping a request nobody made.

A page that is not at its own size says so in the mode line (`1.5x`, or `2x` for
a whole factor); a page at 100% has no zoom span at all.  Zoom is how the page
is drawn, not what the page is: it changes no URL and no load state.

![zoom, 160%: the same article drawn larger, with the factor on the mode line.](../resources/docs/zoom.gif)

*zoom, 160%: the same article drawn larger, with the factor on the mode line.*

`scroll-page-down` (`C-v` or `PGDN`) and `scroll-page-up` (`M-v` or `PGUP`) move
the focused page by 90% of the focused pane's height, rounded to a whole pixel;
`PGDN` and `PGUP` are bound in all three schemes, and `C-v` and `M-v` are the
Emacs chords.

The command sends one `view.command` `scroll` with `deltaX` 0 and the step as
`deltaY`.  The host eases that distance over its 16 ms frame clock, and an
unmodified wheel notch takes the same eased path at 80 logical points per notch,
so a wheel or a page key glides instead of jumping.

A held Ctrl or Shift keeps the engine's own wheel path (Ctrl-wheel zoom and
Shift-wheel horizontal scrolling), and a trackpad's fractional points go
straight to the engine.

`scroll-to-top` and `scroll-to-end` jump the focused page to the top and the
end.  `HOME` and `END` run them in all three schemes; the Emacs scheme spells
them `M-<` and `M->`, the CUA scheme adds `C-HOME` and `C-END`, and vi adds `gg`
and `G`.

Each command evaluates one page script that calls `window.scrollTo` on the
document's scrolling element (reading its full `scrollHeight` for the end), so
it reaches the end whatever the document's height and leaves the horizontal
position alone.

The page's URL, load state and the buffer's variables are untouched: a jump is a
reading position, not a navigation.  A window with no page or no view refuses by
name before any script is evaluated.

`switch-engine` takes an engine name and recreates every pane showing the
focused buffer on that engine.

The name is one of `chromium`, `webkit`, `servo` and `mock`, the schema's engine
vocabulary; any other name is refused before a request is written, because a
`view.create` naming it would not be a valid message.

`M-x switch-engine webkit` gives it that name, and the row's documentation is
the same text `C-h k` shows.

The buffer is the same buffer -- same id, URL, title, load state, page and
variables (where zoom and, later, modes live), and the same visit cursor -- and
only its engine and its panes' view handles change; every new view is created
before any old one is destroyed, then placed, focused, navigated to the page the
buffer is on and given the buffer's zoom.

The running host drives one adapter (the one it named in its handshake), so
asking it for another is a `capability-missing` refusal whose reason names the
engine: the browser keeps the buffer and its views exactly as they were and
reports the refusal, rather than pretending the switch happened.

There is no key bound to it yet.

A load that fails does not leave the pane blank.

The core navigates that view to an error page rendered from SXML, which names
the address, repeats the engine's reason when there is one, and tells you to
press `g` to try again; the buffer keeps the failed URL, so `g` retries that URL
instead of reloading the explanation.

Opening another address is still `C-x C-f`, which opens the `open` prompt: type
a URL or a sentence, the one row follows the input, and `RET` opens it.

The start page and the error page are documents in `(anansi pages)`, encoded as
data URLs before they reach the engine, so neither needs a file, a local server
or a private scheme.

A renderer that ends abnormally is a crash, not a failed load.  The host reports
`view.crashed` with the engine's own reason; the core keeps the buffer's address
and shows a crash page rendered from SXML that names the address, repeats the
reason and says that `R` restarts the page.

`R` is `restart`: it navigates every view showing the buffer back to the address
it already holds, so a split keeps both panes on the page and the restart is the
same visit rather than a new one; the buffer's id, variables and visit cursor
are untouched.

When the buffer was on the start page, whose `anansi:start` is a name and not a
document, `R` loads the start document again.  Every pane showing the buffer
gets the crash page, because the page belongs to the buffer and not to the pane
that happened to die.

A late title, URL or load report from the dead document cannot replace the page;
only a new navigation does.  On a page that has not crashed, `R` refuses by name
and points at `g` (reload), because silently reloading a healthy page would hide
which report the user was answering.

`g` on the crash page recovers it the same way `R` does, rather than reloading
the crash document.

The live window routes these bindings through the compiled keymap (ADR-048), so
`g` and `F5` reload the focused pane, `R` restarts it after a crash, and `C-g`
stops a load.

`C-x C-f` and `C-x C-+` are compiled too: `open` runs as it does from `M-x` and
opens the prompt, and the host routes typing and the prompt's editing, movement
and paging keys (`RET`, `ESC`, `C-g`, `BS`, the arrows, `TAB`, `S-TAB`, `C-n`,
`C-p`, `PGDN`, `PGUP`, `HOME` and `END`) into it, so the prompt is usable from
the native window.

`zoom` is compiled too, and its factor is read from the `M-x` line that names it
(`M-x zoom 1.5`) rather than from a prompt the native core does not supply; a
key binding alone still refuses by name, because a key carries no answer.

The no-argument bindings -- the splits, `other-window`, `stop`, `restart`,
`back`, `forward`, `visit-tree` and `quit` -- run as they do from the core.

# Key schemes

The browser has one grammar at a time, and it is a **value**: a keymap the core
compiles into one snapshot and hands to the host, which routes every key against
it without asking the core anything (invariant 2).  Three schemes ship:

| Scheme | What it is | Selected with |
| --- | --- | --- |
| `emacs` | the default: `C-x` prefixes, `M-x`, `C-s` for the page search | `(anansi! 'key-scheme 'emacs)`, `ANANSI_KEYS=emacs` or unset |
| `cua` | the chords a common-user-access application already taught | `(anansi! 'key-scheme 'cua)` or `ANANSI_KEYS=cua` |
| `vi` | a modal grammar: single letters, `i` for insert, `:` for commands | `(anansi! 'key-scheme 'vi)` or `ANANSI_KEYS=vi` |

```scheme
;; ~/.config/anansi/config.scm
(anansi! 'key-scheme 'cua)
```

`emacs` is the default because the tables in this manual are written in it, and
because a scheme is a promise: a person who never sets anything should get the
keys the documentation describes.  An explicit row in `config.scm` chooses the
scheme; `ANANSI_KEYS` is the fallback for a run with no file.

A name this build does not have is reported by `--check-config` (or stops the
core at start-up when it came from the environment), with one sentence that
lists the three.

The three bind the commands the core actually has, and nothing else.

The emacs scheme is in the [Navigation](#navigation) and
[find](#finding-text-in-a-page) tables above, and it also spells two habits the
Emacs muscle memory already knows: `C-x b` switches buffer, `C-x C-s` saves the
page, `C-x 8` is the character prefix (`C-x 8 RET` `insert-char`, `C-x 8 e`
`insert-emoji`), and `M-s` is the search prefix with `M-s l` on `consult-open`
and `M-s r` on `consult-search`; `cua` puts `C-o` on open, `F5` on reload, `C-f`
/ `F3` / `S-F3` on the find bar, `M-LEFT` and `M-RIGHT` on the visit tree,
`C-HOME` / `C-END` on the page's top and end and `C-q` on quit; `vi` gives `h`
and `l` to the visit tree, `j` and `k` to the tab strip, `r` to reload, `R` to
restart, `/` / `n` / `N` to the page search, `gg` and `G` to the page's top and
end, `:` and `M-x` to the command palette, `C-w s` / `C-w v` / `C-w o` to the
panes and `Z Z` to quit.

`vi`'s letters are the point and also its cost: `h`, `j`, `k`, `l`, `n`, `N`,
`r`, `R` and `:` belong to the browser in that scheme, so a page receives them
only while the session is in insert or passthrough mode.

The engine mode is session-wide, not per scheme: `normal` composes the scheme
with the enabled modes, while `insert` and `passthrough` publish a snapshot with
no browser bindings at all, so every key but the leader reaches the page.

`ESC` is the leader in every mode and returns to normal; `vi` binds `i` to
`insert-mode`, and `M-x insert-mode`, `M-x normal-mode` and
`M-x passthrough-mode` are the same switch in every scheme.

A mode's keys apply only in normal mode, and `C-h k` reads the session's keymap,
so it answers the same way in all three.  `vi` is not the default: `emacs` is
what the tables above describe, and the modal grammar is a choice.

`C-h k` answers for whichever scheme a session compiled, because it reads the
same keymap: type the sequence in the notation the tables use (for example
`C-x C-f`) and the prompt previews whether it is a command, a prefix, a
passthrough or unbound.

Return opens the description in the `*Key*` buffer (`anansi:key`), command and
documentation together, so it stays on screen without a second prompt to dismiss.
It reads the sequence as text rather than capturing the next key event.  The
command is `M-x describe-key`, so the same question can be asked by name.

The passthrough chord (`C-z` in the emacs and cua schemes) is the one chord a
page keeps whatever the grammar says.

# Which-key

A prefix is a key that waits for another key.  If you pause after one, anansi
shows the keys that can follow, with the command each one runs.  This is the
same idea as Emacs which-key, and it is on by default.

```
C-x
  C-f  open
  C-c  quit
  t  + more
```

A row that says `+ more` is another prefix: press that key and the next panel
shows its choices.  The panel floats over the page's bottom-left corner, so it
neither resizes the window nor moves the page.

Completing the sequence, pressing a key the prefix does not know, clicking the
page, moving focus, or opening a prompt hides the panel.

![which-key: pause after C-x and the panel shows what can follow, floating over the page.](../resources/docs/which-key.gif)

*which-key: pause after `C-x` and the panel shows what can follow, floating over the page.*

The pause is 600 milliseconds by default.  These rows change it:

```scheme
;; On by default; #f turns the panel off.
(anansi! 'which-key #f)

;; Milliseconds from 0 through 5000.  0 shows the panel with the prefix key.
(anansi! 'which-key-delay 250)

;; The panel's three drawing caps: characters per row, rows, lines.
(anansi! 'which-key-max-chars 80 'which-key-max-rows 20 'which-key-max-lines 24)
```

The three `which-key-max-*` rows are the panel's drawing caps (ADR-098): they
ride on the compiled keymap snapshot's `which-key` object and reach the window
as data, so a mode or a theme can widen the panel without a rebuild.

The rows are read at start-up and by `M-x reload-config`, which applies them at
once because they travel in the compiled keymap snapshot the host already routes
with.  `M-x toggle-which-key` flips the row in a running session and republishes
the snapshot, the same instruction as a reload with that row changed.

The core owns the setting; the host owns the prefix state and the pause, so a
half-typed key never asks the core anything (ADR-062).

# Element hints and headings

A keyboard user should not have to guess where a link is.  `hint` (`C-c h`,
`M-l` in the cua scheme, `f` in vi) asks the focused page for what it is
showing, draws a short label over each thing a pointer could click, and opens a
prompt with one row per label.

Read the label off the page, type it, press Return:

```
C-c h
  a    GNU Guile        link · gnu.org
  b    Search           field
  c    Install          link · guix.gnu.org
```

The label is the row's title, so typing it narrows the prompt to that one row;
the detail is the words the element shows, the annotation says what kind of
element it is and which site a link goes to, and the preview is the address a
link would open.

Choosing a row clicks the element: a link follows, a button presses, a field
takes the caret.  The command is the keyboard's answer to the question the
pointer answers by being pointed, and it is nyxt's element hints (ADR-094).

The labels are the 26 letters and then the 676 pairs -- `a` through `z`, `aa`
through `zz` -- so a page with two hundred links still gets a label short enough
to type.

They are drawn by the page itself, in boxes the page keeps out of the way
(`pointer-events: none`, so a click on a label is a click on the page), and a
page may show more elements than the alphabet can name: the first 702 are
hinted.

The labels wear the `hint-label` face (`anansi-hint-label` class), so the theme
picks their colours and a mode's `defface` restyles them.  The session renders
the face's resting rule and class for the current theme into the page
(`face-css` is the public reader) and re-renders them on the next collection
after a mode changes the face.  The default face keeps the compact
`bold 12px monospace` font the labels always had.  Each collection removes
the previous labels and sheet before painting, so a second `hint` cannot stack
labels.

A link or control inside a same-origin `iframe` is labelled with the rest of the
page, and the labels are cleared from every readable frame when the prompt
closes.  A cross-origin frame cannot be read, so it is named in the echo area
(`hint skipped cross-origin frame: ...`), including when the page has nothing
else to hint.

`hint-new-tab` (`C-c n`, `F` in vi) is the same gesture over the page's links
alone, and the chosen one opens in a new tab through `tab-new`, so the new tab
is a child of this one by `open-new-tab-policy`.

A button or a field has no address to open in a tab, which is why the two
commands exist rather than one with a flag.

`jump-heading` (`C-c j`) offers the page's outline instead: every `h1` through
`h6` and ARIA heading that is showing, in document order, with its words as the
title, its level in the detail (`h3`) and one `#` per level in the annotation.

The prompt is orderless like every other one, so two words of a section's title
find it in any order, and choosing a row scrolls that heading to the top of the
page.  `ESC` leaves the page's scroll where it was.

The labels live and die with the prompt: `Return` follows the chosen label and
takes the boxes away, and `ESC`, another key that closes the prompt, or another
prompt replacing it takes them away too.

A page that changed under the labels -- a live list re-rendered, a navigation in
another pane -- answers `stale` when the chosen label is no longer there, and
the echo area says so instead of clicking whatever now sits in that place.

Following a label is the page script's `click()`: the core keeps no engine
element handle, so a page that cancels the event or intercepts the navigation is
making its own answer, and the command reports `followed`.  An element removed
or replaced under a label is refused as `stale` instead of clicking a stranger.

A page with nothing to hint, or no heading to jump to, says so and opens no
prompt; a host that cannot evaluate a script refuses by name.

A mode can widen or narrow what `hint` and `hint-new-tab` consider hintable with
`#:hints` include and exclude selectors (see Modes).

There is no film clip for this chapter yet: the demo film has no scene for
hints, the heading outline or `tab-reopen`, and `maak reshot` needs a private
`Xvfb` and a real engine.  That remaining film gap is named in ADR-094's update
rather than implied.

Both commands read the page the way the password commands read a login form: one
script the core builds, one `view.command` `evaluate`, and a JSON answer the core
parses.  Nothing about it is engine-specific -- the three adapters run the same
script and answer the same JSON -- and the core still has no HTML parser.

`describe-bindings` (`C-h b`, Emacs's own chord beside `C-h k`) is the cheat
sheet for the grammar that is in force: the session's key scheme with the
focused buffer's enabled modes composed over it, in the engine mode the keyboard
is in, one line per key sequence and the command it runs.

The first line names the scheme and the mode and counts the bindings.  `C-h k`
answers for one sequence and `describe-bindings` answers for all of them; both
read the keymap the host routes with, so neither can promise a key that does
nothing.  The cheat sheet opens in the `*Bindings*` buffer (`anansi:bindings`),
not in the echo area, so the whole grammar is there to scroll and keep.

# UI presets

A UI preset is a named shape for the browser: a docstring and a short list of
the chrome's ordinary settings.  A mode gives a buffer behaviour; a preset gives
the window a shape, and you can switch between shapes without a restart and
without editing the configuration.

Ten ship -- the three schemes, their glass and vertical variants, and a minimal
shape:

| Preset | Shape | Rows it sets |
| --- | --- | --- |
| `emacs` | Emacs keys, the Emacs interface, no tab strip | `key-scheme emacs`, `interface emacs`, `strip-position off`, `which-key #t`, `which-key-delay 600`, `frosted-glass #f` |
| `emacs-glass` | Emacs-shaped with frosted surfaces | `key-scheme emacs`, `interface emacs`, `strip-position off`, `which-key #t`, `which-key-delay 600`, `frosted-glass #t`, `blur 12`, `chrome-opacity 85` |
| `emacs-vertical` | Emacs-shaped with tabs down the left | `key-scheme emacs`, `interface emacs`, `strip-position left`, `strip-width 20`, `which-key #t`, `which-key-delay 600`, `frosted-glass #f` |
| `chrome` | CUA keys, tabs across the top, no key hints | `key-scheme cua`, `interface browser`, `strip-position horizontal`, `which-key #f`, `frosted-glass #f` |
| `chrome-glass` | Browser-shaped with frosted surfaces | `key-scheme cua`, `interface browser`, `strip-position horizontal`, `which-key #f`, `frosted-glass #t`, `blur 12`, `chrome-opacity 85` |
| `chrome-vertical` | Browser-shaped with tabs down the left | `key-scheme cua`, `interface browser`, `strip-position left`, `strip-width 20`, `which-key #f`, `frosted-glass #f` |
| `vi` | modal editing with the mode word on the mode line | `key-scheme vi`, `interface emacs`, `strip-position off`, `which-key #t`, `frosted-glass #f` |
| `vi-glass` | Modal with frosted surfaces | `key-scheme vi`, `interface emacs`, `strip-position off`, `which-key #t`, `which-key-delay 600`, `frosted-glass #t`, `blur 12`, `chrome-opacity 85` |
| `vi-vertical` | Modal with tabs down the left | `key-scheme vi`, `interface emacs`, `strip-position left`, `strip-width 20`, `which-key #t`, `which-key-delay 600`, `frosted-glass #f` |
| `minimal` | CUA keys, browser interface, no strip, hints or glass | `key-scheme cua`, `interface browser`, `strip-position off`, `which-key #f`, `frosted-glass #f` |

`M-x ui-preset` opens one prompt listing every preset the session has.

Each row shows the settings the preset would set, its documentation as the
preview, and the preset already in force is marked `current` and offered
**last**: press Return on an empty query and the browser flips to another shape;
call it again and it flips back.

Choosing a preset applies its settings at once -- the keys, the interface, the
tab strip, which-key and the glass -- while your buffers, tabs, visit tree and
an open prompt stay where they were.

The preset's rows win over the settings in force until the next reload or
preset, so switching back is one more `M-x ui-preset`.

![The preset prompt: every shape with the rows it sets and its documentation as the preview; applying emacs-vertical moves the strip down the left and draws the inverse mode line, chrome-glass returns to the browser chrome with CUA keys and frosted surfaces.](../resources/docs/preset.gif)

*The preset prompt: every shape with the rows it sets and its documentation as the preview; applying `emacs-vertical` moves the strip down the left and draws the inverse mode line, `chrome-glass` returns to the browser chrome with CUA keys and frosted surfaces.*

To start a session in a preset, name it in `config.scm`:

```scheme
;; ~/.config/anansi/config.scm
(anansi! 'ui-preset 'chrome)
```

The row is a base layer under the rest of the file: a row the file names itself
wins, and the preset fills in the rest, so =(anansi!  'ui-preset 'chrome
'strip-width 33)= is Chrome with a wider strip.  The default, `custom`, keeps
the rows exactly as the file writes them.

A preset the session does not have is a row in `*Messages*` and the session
starts on the table's own shape.  =M-x reload-config= reads the row again with
the rest of the file, so a preset chosen by `M-x ui-preset` lasts until the next
reload, which puts the file's shape back.

A preset is a value, as a mode and a face are: a name, a docstring and a list of
the inventory's rows, each checked where it is written -- a setting the table has
not got, or a value its row would refuse, is refused by name.  A mode file adds a
preset of its own while the session starts:

```scheme
(define-ui-preset (session-ui-presets session) 'zen
                  "No strip, no key hints, just the page."
                  '((strip-position . off) (which-key . #f)))
```

The mode's preset joins `M-x ui-preset` after the shipped presets and applies like
them; the registry is the session's, so a mode adds one and a test builds a
session holding exactly what it defined.

# Modes

A mode is a file that gives a buffer behaviour and keys without touching the
core.

It is a value, not a service: a name, a docstring, an optional keymap built with
the same `define-key` a user uses, a whole-number priority, the events it wants
delivered, the capabilities it may ask for, the rules it compiles for the host,
and optional `enable` and `disable` procedures.

Seventeen modes ship -- adblock, blocklist, clean-urls, cookie-banner, dark,
force-HTTPS, grayscale, high-contrast, no-autoplay, no-image, no-motion,
no-script, no-webgl, reader, small web, user CSS and zoom -- and each is a file
under `core/anansi/modes/`.  This section is what a mode file uses and what
`M-x describe-mode` shows; for the whole extensions story, from adblock to
writing and loading your own mode, read [the extensions chapter](extensions.md).

```scheme
(define keys (make-keymap 'blocklist))
(define-key keys "C-c B" 'blocklist-toggle)

(define-mode (session-modes session) 'blocklist
             "Block network requests matching RULES."
             #:keymap keys
             #:priority 20
             #:events '(view.load-changed)
             #:capabilities '(network)
             #:enable (lambda (session buffer mode) ...)
             #:disable (lambda (session buffer mode) ...))
```

**Rules a mode compiles for the host.**  A mode does not run on the request or
the content path; it **states rules** and the host applies them.

`#:intercept` takes request rules -- `("action" . "block")` with a
`("pattern" . "ads.example.com")` to refuse a request, `("action" . "allow")`
with a pattern to carve a hole in a matching block regardless of order,
`("action" . "upgrade")` with a pattern to send it as HTTPS, or
`("action" . "headers")` with a pattern and a
`("headers" . (("X-Content-Type-Options" . "nosniff")))` alist to set (and
replace) request headers.  A request rule also accepts optional matchers that
must all match: `("path" . "/ads")` for a literal path and query prefix,
`("domains" . #("example.com"))` or
`("exclude-domains" . #("example.com"))` for page hosts and their subdomains,
`("party" . "first-party")` or `("party" . "third-party")`, and
`("types" . #("image" "script"))` over `script`, `image`, `stylesheet`, `font`,
`media`, `subdocument`, `xmlhttprequest` and `ping`.  `#:content` takes sheets
and scripts: `("kind" . "css")` with either `("text" . "…")` or
`("url" . "/home/me/style.css")`, plus optional
`("sites" . #("example.com"))` or
`("exclude-sites" . #("example.com"))` page hosts; an exclusion wins over an
inclusion and neither applies to every page.
An action or a kind the host does not implement is refused where the mode is
defined, because a rule the engine would ignore is a policy that silently does
nothing.

Either slot may also be a **producer**, a procedure called with
`(session buffer mode)` when the policy bundle is compiled -- that is how the
blocklist reads its `blocklist` row and the user CSS mode its `user-css` file --
and it must be pure: it is read when a bundle is compiled, never per keystroke.

The host applies the content rules after a document has finished.  A `css` rule
becomes a constructable stylesheet in `document.adoptedStyleSheets`, and a
`script` rule is evaluated in the page as a function body, so its statements are
valid.

An adopted sheet is used instead of a `style` element because a strict
`style-src` policy blocks the element and would silently disable every mode; the
sheet survives that policy.  A `url` rule's file is read when the rule is
applied, so an edited sheet takes effect on the next page.

A new bundle removes the sheets the old one installed before it applies the new
ones, which is what makes a mode toggle act on an open page.  A script's own
effects are not undone: disabling a mode removes its sheet, not the DOM a script
changed.

A rule whose `when` is `document-start` is the exception, and since `v0.44.0` it
has a path of its own (ADR-065): an engine that answers
`EngineCapability::Preload` -- WebKit does, through a `WebKitUserScript` at
`Start`, and the scripted double does -- gets the rule compiled into a **preload
script**, its file read when the policy is set, installed on every open view, on
a new view and on a resumed one, and cleared by sending an empty list when the
bundle drops the rule.

Chromium answers that capability `no` (it cannot inject before the document
starts), so there a `document-start` rule is still refused by name with
`capability-missing` and `content` as the reason when the bundle arrives, and
the page is left as it was rather than half-styled.

A file that cannot be read is reported and skipped; one bad rule does not blank
the page.

**Hint selectors.**  `#:hints` is the mode's element-hint policy (ADR-094): a
list of rules (or a producer procedure, like the other rule slots) with an
`action` of `include` or `exclude` and a non-empty CSS `selector`.  The
focused buffer's enabled modes add their selectors to the collect script `hint`
and `hint-new-tab` evaluate: an `include` selector joins the hintable set and an
`exclude` selector skips matching elements and anything inside them (`closest`).
An unknown action or an empty selector is refused where the mode is defined.

```scheme
(define-mode (session-modes session) 'annotator
             "Hint data-hint elements and never hint login fields."
             #:hints '((("action" . "include") ("selector" . "[data-hint]"))
                       (("action" . "exclude") ("selector" . ".login input"))))
```

`M-x describe-mode` prints the mode's hint-rule count beside its other rule
slots, and `mode-hints`/`mode-hint-rules` read the slot back.

```scheme
(define (blocklist-rules session buffer mode)
  (map (lambda (pattern)
         (list (cons "action" "block") (cons "pattern" pattern)))
       (config-value (session-config session) 'blocklist)))

(define-mode (session-modes session) 'blocklist
             "Refuse network requests whose host matches the blocklist row."
             #:keymap keys
             #:priority 20
             #:capabilities '(network)
             #:intercept blocklist-rules)
```

`define-mode` files the mode in the session's registry under its name;
`enable-mode` turns it on for the focused buffer and `disable-mode` turns it off.

**Capabilities and the grant.**  A mode's `#:capabilities` is a declaration from
the closed list of five -- `network`, `filesystem`, `clipboard`, `page-write`
and `process` -- and `make-mode` refuses a word outside it, naming the five,
because a capability nobody can grant would be one that is never asked about.

Enabling a mode that declares a capability the session has not been granted
opens a prompt: `Allow` records the grant for this session and turns the mode
on, `Deny` leaves the mode off and says so in the echo area, and `enable-mode`
answers `#f` rather than the mode while the question is open.

A grant is remembered per mode and capability, so a toggle or a second buffer
asks nothing; a session with no grant asks again.  The configuration's own
`modes` row is the person's instruction and records the grant without asking.

`M-x describe-mode` prints what a mode declares and, once something is granted,
what it was granted; the grant lives in the session's memory and not on disk, so
a later run asks again.

A mode is Scheme in the core's own process, so this is a record of consent and
not an OS sandbox: the core cannot take back what the language gives a mode.
The buffer remembers the names enabled on it (`buffer-modes`), so a tab switch
keeps each buffer's modes its own.

Enabling runs the mode's `enable` callback before the buffer records the name;
disabling runs `disable` while the buffer still claims it.  A callback that
fails leaves its own mode off the buffer (or on it, for disable), though a
companion mode it enabled or disabled first keeps that change.

A callback that reaches its own mode again -- enabling it from its enable
callback or disabling it from its disable callback, directly or through a cycle
-- is refused by name instead of recursing.

Both procedures refuse an unknown name with a sentence that lists the modes that
exist, and refuse one already on or one that is not on by name.

Keys compose: the session's scheme is the lowest layer, then the enabled modes
in priority order, higher over lower, and two of equal priority in the order
they were enabled, the later one winning.

The result is one ordinary keymap, compiled into the snapshot the host routes,
so a mode's key costs the host nothing to learn.

When two layers disagree -- one binding what another bound, a sequence standing
where another has a prefix, or a chord given to the page that another bound --
the higher layer wins and the disagreement becomes a conflict a report prints,
never a silent loss.

The host is sent a new `keymap.changed` snapshot when the composed map actually
differs, and nothing when it does not.

`M-x describe-mode` (or calling it from the REPL) lists the enabled modes with
their documentation, declared events and capabilities, the capabilities the
session has granted each one, the keys each claims and the conflicts composition
resolved; the report opens in the `*Mode*` buffer (`anansi:mode`).  **The modes
that ship.**

`adblock` reads the filter-list files named in `adblock-lists`, compiles them in
the core to engine-neutral rules, and adds every host pattern in
`adblock-allow` as an `allow` rule (ADR-103).  It reads Adblock Plus/EasyList
network rules (`||host^`, `@@...`, literal `||host/path` rules), hosts-file lines
and bare hostnames.  A block becomes a `block` intercept rule and an exception
becomes an `allow` intercept rule that wins over a matching block regardless of
order; a subdomain of a blocked parent still collapses into the parent.  The
compiler carries `$domain=` and negated `$domain=~` as page-domain includes or
excludes, `$third-party`/`$first-party` (also `$3p`, `$1p`, `~third-party`) and
the eight resource types `script`, `image`, `stylesheet`, `font`, `media`,
`subdocument`, `xmlhttprequest` and `ping`.  It reads generic `##selector` and
site-scoped `host##selector` element-hiding rules, with site exceptions `#@#` as
excluded site scopes, and compiles them to generic or host-guarded CSS content
rules.  It runs no scriptlet and no remote code.  `C-c A` runs `adblock-toggle`,
`C-c F` runs `adblock-update`, and `C-c L` runs `adblock-prompt`, which shows
the list files, the configured `adblock-sources` rows, the last refresh's time
and result, the compiled host, allow and selector counts, each rule class the
engine-neutral contract cannot apply (`option`, `path`, `pattern`,
`cosmetic-extended`, `scriptlet`, `invalid`) with its count, and any list file
that cannot be read.  `adblock-update` starts a supervised `fetch-list` job
(ADR-114): the child downloads each `"URL = PATH"` row over HTTP or HTTPS with
the configured timeout and size cap, writes the destination atomically only
when the whole response arrived, keeps the previous file on any failure and
names the URL and reason for a refusal.  The mode itself does no network I/O,
and lists stay data compiled by the pure `adblock-compile`; the prompt's last
refresh row is read from the session's job registry.  Options outside the
supported set, negated types and a rule mixing `$domain=` includes with an
exclude inside an include are counted under `option` (a disjoint exclude is
dropped); wildcard, regex and non-prefix paths under `pattern` or `path`;
site-only rules with an unsupported selector under `cosmetic-extended`.  The
compilation is cached per buffer by each file's modification time and size and
by `adblock-allow`, so an unchanged list costs only a stat on the next policy
compile, while a changed list, a changed row or `M-x reload-config` recompiles.
A file that cannot be read compiles to no rules and is named in the prompt.

`blocklist` compiles one `block` rule per pattern in the `blocklist` row (a list
of host patterns) and opens its own prompt with those patterns.  `dark` injects
a small `color-scheme` sheet so a page that ignores the platform's preference is
still dark.

`reader` (`C-c R`) injects a sheet and a script: the script looks for an
`article`, `main` or `role`"main"= element with at least 400 characters, marks
the root as `data-anansi-reader`"on"= or `"refused"`, and the sheet then gives
the article a quiet column.

It watches the body for later changes, so an article a single-page app renders
after the load is read too.  It does not replace the DOM, so disabling it
removes the sheet and restores the page; a page with no article keeps its design
and shows a small refusal instead of a blank page.

`small-web` (`C-c W`) injects one sheet: a 44rem measure, a serif, a quiet
background and no image wider than the column.

`grayscale` (`C-c G`, `grayscale-toggle`) applies a full grayscale filter to the
page root; `high-contrast` (`C-c C`, `high-contrast-toggle`) boosts contrast,
underlines links and draws a visible `:focus-visible` ring; and `no-motion`
(`C-c M`, `no-motion-toggle`) stops animations, transitions and smooth
scrolling.

`cookie-banner` (`C-c O`, `cookie-banner-toggle`) injects a sheet and a script:
the sheet hides the common consent containers and the script clicks a site's own
reject control when one is there, otherwise hides the banner and releases the
scroll lock a banner leaves on the page.  `no-autoplay` (`C-c T`,
`no-autoplay-toggle`) pauses video and audio, clears their `autoplay` attribute
and watches the body for media added later.

`force-HTTPS` compiles one `upgrade` rule for every request, and hooks
`view.url-changed` so a page that **landed** on `http://` anyway is navigated
once to its `https://` address; a per-buffer guard remembers the address it last
upgraded, so a site that redirects back cannot bounce the browser.

`clean-urls` (`C-c Q`, `clean-urls-toggle`) drops known tracking query
parameters from a page that landed with them and navigates once to the cleaned
address; `clean-url` is the pure procedure, and a per-buffer guard remembers the
address it last cleaned so a site that redirects back cannot bounce the browser.
The shared `view.url-changed` hook is looked up if already defined, so
`clean-urls` and `force-HTTPS` can be enabled together.

`no-image` (`C-c I`, `no-image-toggle`) compiles one `block` intercept rule over
the `image` resource type and a sheet that hides image elements and CSS
backgrounds.  `no-script` (`C-c S`, `no-script-toggle`) compiles one `block`
rule over `script`, so an external script is never fetched while a page's own
inline scripts still run.  `no-webgl` (`C-c V`, `no-webgl-toggle`) injects a
script that makes canvas and offscreen canvas refuse the three WebGL context
names.

`user-css` compiles the `user-css` row (a file path) as a sheet, and compiles
nothing when the row is empty.  `zoom` binds `C-c +`, `C-c -` and `C-c 0` to
three commands over the core's `zoom`, clamped to the core's own bounds.  Each
has a `C-c`-prefixed toggle, so nothing a page types is taken.

The program installs these with `(anansi modes)` in `core/anansi/modes.scm`; the
session starts with an empty registry, so a test's registry holds exactly what
the test put in it.

To add a mode of your own, put a `.scm` file in the `modes/` directory beside
the configuration file (`~/.config/anansi/modes/` for the default file; a run
with no file uses the platform configuration directory, or `ANANSI_CONFIG_DIR`
when set).  The file is a plain Scheme script, not a module: it is evaluated at
start-up in a fresh module with `(guile)`, `(anansi api)` and the session bound
as `session`, so it calls `define-mode`, `define-command` and `define-key`
directly and defines its mode without enabling it.  Files load in filename
order; hidden files and non-`.scm` files are skipped.  A missing `modes/`
directory is silent; a file that cannot be read or raises is a finding in
`*Messages*` and the rest still load.  A failed file's definitions are rolled
back, so fixing it and reloading can define the same names again.  Enable the
mode by name in the `modes` row or with its own toggle.

`M-x reload-config` loads new mode files from `modes/` and applies the `modes`
row to every open buffer: modes added to the row are enabled, configured modes
removed from the row are disabled, and modes enabled by hand stay on.  A loaded
mode file is not re-read on reload; restart to replace one.  A mode name the
registry lacks or a mode callback that fails becomes a row in `*Messages*` and
does not stop the reload.  Mode files are trusted Scheme in the core's process,
not configuration: the configuration language's sandbox does not apply to them.
A custom launcher can pass `make-session`'s `#:mode-directory` to choose the
directory, or `#f` for none.  `(veritas unit modes)` proves a user file and
the reload with tests.

`describe-mode` is the command; `enable-mode` and `disable-mode` are the API a
mode file uses.  Closing a tab does not run its buffers' `disable` callbacks
yet: the callback runs when a mode is turned off, and buffer teardown is still
to come.

## Auto-rules: the modes a site turns on

The `modes` row is the modes you want *everywhere*.  A mode whose answer is the
site -- reader on the articles of one publication, dark on the sites that never
shipped a theme, zoom on the one intranet with tiny fonts -- is a row of
`auto-rules` instead (ADR-109).

```scheme
(anansi! 'auto-rules '("example.com reader"
                       "https://example.com/docs dark zoom"
                       "news.example.org reader"))
```

**A rule is a pattern and the modes it enables.**  A pattern with no path is a
host, and it covers that host and every subdomain of it, so `example.com` is
`example.com` and `docs.example.com` with one row.  A pattern with a scheme is a
URL prefix and covers every page whose address starts with it.  A pattern that is
neither -- a path with no scheme, a word that is not a host -- is refused with a
sentence that says what a good row looks like, as is a row that names no mode.

**When a page commits, the rules act.**  The modes the matching rules name are
enabled on that page (a rule is your own instruction, so a mode's capabilities
are granted rather than asked about), and the modes a rule turned on for a page
you have left are turned off again.  A mode you turned on by hand stays on: only
the modes a rule enabled are ever taken away, so `C-c D` on one page is your
decision and not a rule's.

**The commands.**  All three are in `M-x` and none is bound to a key.

| Command | What it does |
| --- | --- |
| `auto-rule-add` | type one rule, `PATTERN mode ...`, in a prompt that previews it; Return adds it to this session and re-arms every buffer at once |
| `auto-rule-delete` | pick a rule in force to remove; a rule this session added goes, a rule the configuration row gave is refused with the file named |
| `list-auto-rules` | the `*Auto-rules*` report: every rule, its modes, where it came from, and whether it matches the page in focus |

`auto-rule-add` refuses a mode name this session does not have and a pattern the
configuration's `auto-rules` row already rules -- the row is the file's, so the
two say the same thing only when the file says it.  A rule a command adds lives
until the session ends; the `auto-rules` row is what survives a restart.  Adding
a rule for a pattern this session already holds replaces its modes, which is how
one more mode joins a site you already ruled.

`list-auto-rules` is the answer to "why is reader mode on here?": each line names
the pattern, the modes, whether the rule came from `config.scm` or from this
session, and whether it matches the page you are looking at.

A row that is not a rule, and a rule naming a mode the core does not have, are
rows in `*Messages*` at start-up and on `M-x reload-config`; neither stops the
other rows.  `M-x reload-config` applies the row to the pages already showing, as
it does for `modes`, so editing `config.scm` and reloading is the whole loop.

# Hooks

A hook is how a mode hears about an event without the core knowing the mode
exists.  It is a value too: a name that is the event (a symbol such as
`view.load-changed`), a docstring, handlers in the order they were added, a
per-second budget in milliseconds, and a strict flag.

The session owns the registry, like the command and mode registries; a mode
defines its hook and adds its handlers once, when its file loads, and removes
them when the file is unloaded (M3-05).  Enable and disable are per buffer and
never touch the session's hook registry.

A hook is session-wide: it hears every event, whichever buffer is focused, and
filtering by the event's view is M3-06's job.

```scheme
(define last-title #f)

(define (note-title session event)
  (set! last-title (assoc-ref event "title")))

(define-hook (session-hooks session) 'view.title-changed
  "Remember each title the engine reports."
  #:budget-ms 20)

(add-hook-handler! (session-hooks session) 'view.title-changed note-title)
(remove-hook-handler! (session-hooks session) 'view.title-changed note-title)
```

`define-hook` files the hook under its name; its defaults are a 50 ms budget and
non-strict mode.  `add-hook-handler!` and `remove-hook-handler!` are the
writers, and both refuse an unknown hook, a value that is not a procedure, a
handler already on the hook, or one that is not there.

Handlers run in the order they were added, and each is called as
`(handler session event)` with the event as the host sent it.

Two modes that want one event share its hook: the file that loads first defines
it, and the second looks it up with `hook-registry-ref` and adds its own handler
rather than defining the name again.

They share the hook's budget and strict flag too: one slow handler can spend the
budget for every mode on the hook, and a strict overrun disables it for all of
them.

Every event the core applies is dispatched after the core's own work, so the
buffer is already updated when a handler runs.  A handler that raises is
reported and the handlers after it still run: a hook cannot abort the operation
that produced the event.

A hook also has a budget in milliseconds per one-second window.  The first time
a window goes over, the overrun is reported; in strict mode the hook is disabled
at that point and the handlers that had not run yet are skipped.

A failure report names the hook and the handler's position (its 1-based place in
the order), so a shared hook says which handler broke.  The report a failure or
an overrun leaves is one row per line in the echo area, the same place a
command's message goes.

A disabled hook stays in the registry until a reload replaces it.  Until M3-05's
unload, removing a handler is the explicit `remove-hook-handler!` call; nothing
removes it automatically.

And because the hook is session-wide, a handler added at load keeps running even
when its mode is disabled on every buffer; per-buffer gating and mapping an
event's view to a buffer are M3-06's.

A mode's declared `#:events` is checked by the policy bundle (M3-06) against the
events the host forwards; a name outside that set is refused, not promised.

The declaration does not narrow what the host sends yet -- forwarding only what
somebody listens to is the bundle's remaining work -- and today a mode
subscribes by adding its handler.

# The demo film: `maak gif`, `maak video` and `maak reshot`

```shell
maak gif                                 # the short film, as a GIF
maak video                               # the long film, as a video
maak film                                # both cuts from one session
ANANSI_FILM_FEATURE=devtools maak gif    # one feature's scenes alone
maak doc-gifs                            # one GIF per feature into resources/docs
maak reshot                              # re-record everything the tree publishes
guile scripts/demo-gif.scm --list        # every scene, feature and cut
```

One scripted session, filmed once, in two cuts.  The **short cut** is what a
README embeds: twenty-one scenes, 960 pixels wide, 12 frames a second, a palette
built from the film's own colours.

The **long cut** is the whole session, forty-two scenes, each held a third of a
second longer, written as H.264 at the window's own width and 30 frames a second
([ADR-089](adr/089-the-film-is-a-short-gif-a-long-video-and-one-feature-at-a-time.md),
[ADR-090](adr/090-the-film-visits-live-sites-moves-and-ships-a-clip-per-feature.md)).
`--format both` writes both from the same captures; each output gets its own
manifest and SHA-256 beside it, naming the format, the cut, the scenes and holds
that played, the codec or palette parameters, the window rectangle, the engine,
the sites the film visited, the git commit and the tools that made it.

The film **visits real sites**: Hacker News, the Wikipedia article on GNU Guile,
`guix.gnu.org`, `srfi.schemers.org` and `example.org`, each scene waiting for
that page's own finished load, so a slow network slows the film down rather than
breaking it.

Because those scenes need the network, a run that keeps one probes the sites at
start-up and refuses by name when one does not answer; a run that keeps only
local scenes (`ANANSI_FILM_FEATURE=devtools maak gif`) needs no network at all.

It also shows the browser's own chrome, in the shapes a person chooses: the tab
strip walked page by page through M-x's `tab-new`, the strip's back button
clicked to return to the start page and the mode line's forward button clicked
to return to Hacker News, the which-key panel, the
palette and its narrowing, `M-x ui-preset` applying `emacs-vertical` (the strip
down the left, the inverse mode line) and `chrome-glass` (browser chrome,
frosted surfaces), the frosted glass at 50% over a live page with the same
pointer menu opaque beside it, splits in both directions, the windmove arrows
walking three panes, and the config reloaded under the running browser.

Three scenes are **motion**: a scroll through the front page, the tab strip
walked by its chord, and the focus ring carried across three panes by the
windmove arrows.

Each is recorded frame by frame at 30 a second while the action runs, so the
video shows the page gliding, the strip's active row moving and the ring
walking, and the GIF samples it.

![The web scenes on their own: a live front page gliding under the wheel, the strip's back button returning to the start page and the mode line's forward button returning to the page, a Wikipedia article in reader mode, a third site, and the visit tree across all three.](../resources/docs/web.gif)

*The web scenes on their own: a live front page gliding under the wheel, the strip's back button returning to the start page and the mode line's forward button returning to the page, a Wikipedia article in reader mode, a third site, and the visit tree across all three.*

Every scene has an id and belongs to one or more **features** — `which-key`,
`palette`, `buffers`, `tabs`, `vertical`, `preset`, `glass`, `context-menu`,
`config`, `zoom`, `history`, `find`, `web`, `devtools`, `start`.  =--scenes
ID,ID= and `--feature NAME` pick the scenes a run keeps; the session still plays
every step, because a scene's state is the one the scenes before it built, and
only the selected ones are captured.

A `maak` task takes no arguments of its own, so the same choices come from
`ANANSI_FILM_FEATURE`, `ANANSI_FILM_SCENES` and `ANANSI_FILM_FORMAT` —
`ANANSI_FILM_FEATURE=devtools maak gif` is a two-second GIF of the DevTools
scenes.

`--by-feature DIR` writes one GIF per feature from a single session, and that is
what the clips embedded in this manual are: `maak doc-gifs` writes them into
`resources/docs/` at 720 pixels wide.

The film types its way rather than assuming the keys landed: a prompt's last
published snapshot must show the rows the line names before Return is pressed,
and a line that arrived wrong -- a dropped space or a mangled hyphen from a burst
the display was busy on -- is typed again, up to three times, before the run
gives up by name.

The script needs `maak`, `cargo`, `ffmpeg` (with `x11grab`, the GIF filters and
`libx264`), `xdotool`, a Guile that can load `(json)`, the engine it films
(`ANANSI_ENGINE`, `chromium` by default) and — for the web scenes — the network.
A private `Xvfb` is preferred, and a machine without one is told so by name.

None of the film tasks is part of `maak ci`: a film needs a browser, a display
and a network, and the gate needs none of the three.

`maak reshot` is the task that re-records everything the tree publishes (the
README's long video and short GIF, then the manual's clips); `docs/hacking.md`
says when a change calls for it.

# Completion

Every prompt in anansi is one vertical list.  The core owns the rows, the
filter, the selection, the marks and the preview; the window draws the list it
is sent and never chooses a row.

The style is orderless, every row can carry a short annotation, and the question
shows the selected position over the total number of matches.

The prompt floats over the bottom of the page rather than taking a row in the
bar, so a palette or buffer list takes the room its rows need without resizing
the window or moving the panes behind it.

## Which command asks what

| Command | Its rows |
| --- | --- |
| `M-x` (`execute-extended-command`) | every command with an interactive spec, its docstring, its key in the annotation and its arguments after its name |
| `C-x C-f` (`open`) | the URL or search the line would open, and where it would go |
| `switch-buffer` | every buffer any tab shows, once each, with its engine and mode count |
| `switch-buffer-here` | the same buffers, but choosing one points the focused pane at it instead of moving to another pane |
| `history-search` | every visit in the visit tree, with its site and visit count |
| `history-list` | every visit in the visit tree, newest first, in the *History* buffer |
| `bookmark-jump` | every bookmark link, with the folder in the detail and the site in the annotation |
| `consult` | buffers, bookmarks, history, commands and finished downloads in one list, each row's annotation naming its source |
| `consult-open` (`M-s l`) | buffers, bookmarks, history and finished downloads -- the places a person opens |
| `consult-search` (`M-s r`) | every source `consult` reads, plus one row that searches the web for a non-empty query |
| `insert-char` (`C-x 8 RET`) | curated characters plus the character a typed code point names |
| `insert-emoji` (`C-x 8 e`) | curated emoji, searched by name, group, alias word or code point |
| `context-menu` | Open link in new tab and Search selected text when the click found them, then Back, Forward, Reload, Stop, Find in page, DevTools, Bookmark this page, Open address, Reader mode, Small web, Dark mode, Close tab and every command |
| `hint` | every visible link, button, form control, `summary` and ARIA link or button the page is showing, by its label: the label is the title, the element's words the detail, its kind and site the annotation and a link's address the preview |
| `hint-new-tab` | the same labels over the page's links alone, which are the elements that have an address to open in a tab |
| `jump-heading` | the page's `h1` through `h6` and ARIA headings that are showing, in document order, with the level in the detail and one `#` per level in the annotation |

![The M-x palette: every command, narrowed by typing, each row carrying its key and its docstring.](../resources/docs/palette.gif)

*The `M-x` palette: every command, narrowed by typing, each row carrying its key and its docstring.*

`context-menu` is a right click or `M-x context-menu`.

The `context-menu` setting chooses the right click's presentation: `traditional`
(the default) opens a menu at the pointer and selects the row under the mouse as
the pointer moves, while `emacs` opens the ordinary bottom prompt, where typing
narrows the rows and the arrows choose like Vertico.

`M-x context-menu` is always the ordinary bottom prompt.  The right click asks
the page what is under the point: if it is a link, the first row is
`Open link in new tab`; if the page has selected text, another early row is
`Search selected text`.

Those rows act on what you clicked, and the page-level rows follow.  `M-x`
context-menu= has no point, so it has no target rows.  A click on a row runs
that row; a click on the page, including its background, or on the chrome's
labels outside the rows closes the menu.

In the traditional menu the keyboard still works: the arrows choose, Return runs
the selected row and ESC closes the menu; a typing character or Backspace does
not narrow it, because the mouse owns its selection.

A row runs the command it names, which is the same command a key runs; a mode's
toggle is a row only when that mode is installed.  The last row opens `M-x`, so
the menu is a way into every command and not a fixed list.

Right-clicking the page no longer opens Chromium's own menu: the page's actions
are the core's, as its other policy is.  A click in one pane of a split focuses
that pane before the menu opens, so its rows act on the page that was clicked.

![A right click on a live page: the menu opens at the pointer, the row under the mouse is selected, and the link rows name the page's own target.](../resources/docs/context-menu.gif)

*A right click on a live page: the menu opens at the pointer, the row under the mouse is selected, and the link rows name the page's own target.*

`consult` is `M-x consult`.  `M-s l` is `consult-open`, the same prompt over the
four sources that are places to open -- buffers, bookmarks, history and finished
downloads -- with commands left out.

`M-s r` is `consult-search`, the interactive half: every character narrows all
five sources, and a non-empty query adds a row that searches the web for it on
the engine the `search-engine` setting names (or the `search-engine-url`
template, when it is non-empty).

Choosing a row runs the same action the dedicated command runs, so a buffer
activates its tab, a visit opens its URL, a command runs through
`call-interactively`, and a finished download asks the host to open the file.

The preview above the mode line follows the selected row: a URL for a place, the
docstring for a command, the path for a download.

## Orderless queries

The text after the question is split on spaces.  Every word must match the row,
and the words may match different fields in any order: `code browser` finds a
row titled "Browser Codeberg" as well as one titled "Codeberg Browser".

A row's title, detail and annotation are all searched, and a title match ranks
above a detail match, which ranks above an annotation match.

| Syntax | Example | What it asks for |
| --- | --- | --- |
| plain | `code` | a case-insensitive substring of any field |
| `^` | `^code` | a field that starts with the word |
| `$` | `berg$` | a field that ends with the word |
| `^...$` or `word` | `^codeberg$` | the whole field equals the word |
| `~` | `~cdbr` | the letters of `cdbr` appear in order (a loose abbreviation) |
| `'` | `'cb` | the initials of the field's words start with `cb` |
| `!` | `!forge` | the row must not match `forge` anywhere |
| `\` | `\!important` | the next character is literal, not syntax |

An empty line is not a filter: every row from every source is shown, in source
order.  A query that matches nothing leaves an open prompt with no rows and the
count `0`, not a closed prompt.

## Annotations and the count

The annotation is the margin fact beside a row.

`M-x` shows a command's key (`M-x` for the palette itself, `C-x C-f` for open,
`g` and `F5` for reload); a visit shows its site and how many times it was
visited; a bookmark shows its site; a buffer shows its engine and mode count; a
download shows its site; a face shows that it is a face.

A command with no key and no argument shows no annotation, and the margin stays
empty rather than repeating the detail.

The question line shows the count, `3/17`: the selected row's position in the
whole match list over the number of rows that matched.  The prompt draws a
window of them -- ten for `M-x`, twenty for `consult` -- and the window scrolls
when the selection moves past its edge, so the arrow keys reach every match.

The count says where the selected row is in the list, not only in the window.
Typing a query changes the count and the total.

While a prompt or menu is open, `UP` / `DOWN`, `C-p` / `C-n`, `TAB` / `S-TAB`
and `M-p` / `M-n` select the previous and next row; `PGDN` / `PGUP` and `C-v` /
`M-v` move a page; `HOME` and `END` (or `M-<` and `M->`) jump to the first and
last row; `BS` removes one character (the traditional pointer menu ignores
typing and `BS`); and `C-g` or `ESC` aborts the prompt without running a row.

## What the stack does not do

Matching runs in the core over the rows a source answers, with
`(anansi orderless)`.  A source too large to scan in Scheme belongs to the
host's derived index (`tree.search`, M4-03) rather than to a wire scorer:
`prompt.rank` was retired (ADR-098).

There is no regular-expression style in the prompt: `find-in-page` has one, and
a prompt is for finding a row, not for programming a parser.

The four names in this chapter -- orderless, marginalia, vertico, consult -- are
the Emacs packages the behaviour is the equivalent of; the implementation is the
core's own, in `core/anansi/orderless.scm`, `core/anansi/marginalia.scm`, the
prompt, and `consult` in the session (ADR-052).

# Characters and emoji

Emacs's `C-x 8` prefix is where a person types a character the keyboard has no
key for, and anansi keeps that prefix: `C-x 8 RET` is `insert-char` and =C-x 8
e= is `insert-emoji`.  Both open one prompt, and choosing a row inserts its
glyph at the caret of the focused page's editable field.

A page field is an `input` (text, search, url, tel, email or password) or a
`textarea` edited through `setRangeText`, or a `contenteditable` element edited
through the current Selection range; the script dispatches `input` (and, for a
field, =change) so the page's own framework sees the edit.

A page with no focused editable element refuses by name and leaves the prompt
open for another try.

`insert-char` searches a curated table by name, alias or code point: accents,
dashes, quotations, spaces, combining marks, currency, mathematics, arrows,
Greek letters, fractions, box drawing, shapes and symbols.

It also reads a code point typed by hand -- `2014`, `#x2014`, `0x2014`, `U+2014`
or `#d8212` -- and offers that character first even when no table holds it,
which is how any Unicode scalar value reaches the page.

A row shows the glyph and name, names its group and aliases in the detail,
prints the code points in the annotation and repeats all of it in the preview.

`insert-emoji` searches a curated emoji table grouped as smileys, gestures and
people, animals and nature, food and drink, travel and places, activities,
objects, symbols and flags.

A query matches a row's name, group, alias words or code points in any order, so
`grin`, `heart love` and `U+1F600` each find the rows a person means; each row
shows the emoji and name, its group and aliases, and its code points.

Both commands are in `M-x` as `insert-char` and `insert-emoji`, so a CUA or vi
user can reach the same pickers by name.

# Finding text in a page

| Key (emacs) | Key (cua) | Command | What it does |
| --- | --- | --- | --- |
| `C-s` | `C-f` | `find-in-page` | search the focused page, reading the query in a prompt |
| `C-r` | `—` | `find-in-page-backward` | open the find prompt searching backward |
| `M-n` | `F3` | `find-next` | move to the next match of the last search |
| `—` | `S-F3` | `find-previous` | move to the previous match of the last search |
| `M-c` | `M-c` | `find-toggle-case` | tell upper and lower case apart, or fold case again |
| `M-r` | `M-r` | `find-toggle-regex` | read the query as a regular expression, or as literal text |

![Find in page on a real article: the query, the engine's count, and the match the mode line names.](../resources/docs/find.gif)

*Find in page on a real article: the query, the engine's count, and the match the mode line names.*

`C-s` opens the `Find in page` prompt and `C-r` opens it searching backward, as
Emacs' forward and reverse isearch do.  What you type there **is** the search:
every character replaces the buffer's query and asks the page again, so the
count you read belongs to the text in the prompt and not to the text before it.

Inside the prompt `C-s` and `C-r` move forward and backward through the matches
while the prompt stays open, and `PGDN` / `PGUP` or `C-v` / `M-v` move a page of
results.

`RET` accepts -- the search stays, its matches stay highlighted -- and `ESC` or
`C-g` cancels it: the engine is told to stop, the highlights go, and the buffer
forgets the query, so a later `find-next` refuses instead of searching for text
you dismissed.

Running `find-in-page` again is a **next**, the way a repeated incremental
search key is: the buffer keeps its query, the prompt opens with that query in
it, and the page is asked for the same text again, which moves the engine's
match rather than restarting the search.

`M-n` does the same without the prompt, so you can walk forward with the prompt
closed; `M-x find-previous` walks back, and `CUA`'s `S-F3` does too.  `M-c` and
`M-r` change the two options; the option is the buffer's, so it outlives the
prompt and the next search uses it.

With a query the engine's next report says the count **and** the options that
counted it ("2 of 5 matches for \"nix\" (case-sensitive)"); with no query the
echo area says what the options now are.

The count is the engine's, never the browser's.  A page is a document the engine
laid out -- only it knows whether a match is in a hidden element or a shadow
root -- so the engine reports "3 of 17" and the core stores that answer beside
the URL and the zoom factor.

While the search is open the mode line carries it as its own `find` span
(`3/17`: the match the engine is on over how many it found), so the count is on
screen whether or not the echo area has moved on.

A scroll does not change it: the engine keeps its match state for the page, so
scrolling to read the match you are on leaves the number where it was.

The sentence is printed once the engine says the count is settled, which for
Chromium is after it has finished counting rather than on the first partial
number.

A regular expression is nobody's native find, so `M-r` switches that search to a
content script the host runs inside the page: it walks the page's text, counts
the matches and shows them through the browser's highlight API without changing
the document.

An engine that cannot search its page at all but can evaluate a script is
searched the same way; an engine that can do neither refuses by name and names
the capability it lacks, and the browser keeps the page and the previous count.

A find is refused by name, and the session keeps serving, when there is nothing
to search: a focused pane with no page, a pane with no engine view, a
`find-next` or `find-previous` with no query, and a host whose engine cannot
find.

A find is a property of the page a buffer is showing, so each buffer has its own
query and options, and each pane showing that buffer is told the same search.

The count is shown in the core's echo area, which a windowless session prints as
a `chrome` line and a window draws below the page from `chrome.rows` (M3-06),
as it draws the visit tree's rows.

# The visit tree

History is a tree, not a stack.  A node is one navigation; opening a page from
the page you are on makes the new visit its child, and going back before opening
another page makes that visit a sibling of the branch you left, so neither is
lost.

![The history buttons and the visit tree: the strip's back button returns to the start page, the mode line's forward button returns to the page, and the visit tree is drawn as echo rows below the page with every page the session visited, across three sites.](../resources/docs/history.gif)

*The history buttons and the visit tree: the strip's back button returns to the start page, the mode line's forward button returns to the page, and the visit tree is drawn as echo rows below the page with every page the session visited, across three sites.*

The whole session shares one tree, and each buffer holds a cursor: the id of the
visit it is on.  `back` moves the cursor to the parent and `forward` to the
newest child, navigating every pane showing that buffer and recording no new
visit -- the page was already visited.  The `back-button` and `forward-button`
configuration rows put clickable buttons for those two commands in the strip,
the mode line or the echo area; a click runs the same command the key binding
runs, and the clip above clicks both.

A buffer that has not navigated, a cursor at the start of its branch and a leaf
with no newer visit each refuse by name rather than doing nothing silently.

`C-x h` renders the branch: the first row is the path back to the root
(`path: a > b > c`), and the rows after it are the branch point's subtree, in
the order the visits happened, with the buffer's visit marked by `>` and each
visit labelled by its title or, before the title arrives, its URL.

A title the engine reports after the navigation is recorded on the same visit,
so a row that first showed an address gains the page's name when the page names
itself.

The core composes the rows and leaves them in its echo area; the windowless
program prints them as `chrome` lines, and a window draws them below the page
from `chrome.rows` (M3-06).

A visit records the URL verbatim (canonicalisation is araneola's), the title
when the buffer had one, the time the navigation was asked for, the engine as
the symbol a file writes, and a visit count that is 1 until M4-04 merges
repeated visits to one canonical URL.

The tree's canonical form is README the trees' versioned adjacency list, and it
round-trips through `tree->sexp` and `sexp->tree`; nothing writes it to a file
yet -- the history file is M4-02's, and until then the tree lives in memory for
the session.

# Windows and splits

A frame is the split tree a tab shows: each pane is a window showing a buffer,
one pane has the keyboard, and a buffer may be shown in more than one pane (each
pane has its own engine view).

Tabs and buffers are independent: a tab's panes may hold the same buffer or
different ones, and the same buffer can be pointed at by any pane of any tab, so
the panes of a split can be combined with any buffers the session holds.

![A split, an independent buffer, a live site in the bottom pane and the four C-x 4 commands that give a pane a buffer of its own.](../resources/docs/buffers.gif)

*A split, an independent buffer, a live site in the bottom pane and the four `C-x 4` commands that give a pane a buffer of its own.*

| Key | Command | What it does |
| --- | --- | --- |
| `C-x 2` | `split-window-below` | split the focused pane below |
| `C-x 3` | `split-window-right` | split the focused pane to the right |
| `C-x o` | `other-window` | move focus to the next pane, wrapping |
| `S-LEFT` | `windmove-left` | move focus to the pane to the left |
| `S-RIGHT` | `windmove-right` | move focus to the pane to the right |
| `S-UP` | `windmove-up` | move focus to the pane above |
| `S-DOWN` | `windmove-down` | move focus to the pane below |
| `C-x 4 n` | `new-buffer` | give the focused pane a fresh buffer on the start page |
| `C-x 4 f` | `open-url-new-buffer` | open a URL in a new independent buffer in the focused pane |
| `C-x 4 b` | `switch-buffer-here` | point the focused pane at a buffer the session already has |

What a split gives its new pane is the `split-buffer` setting.  Its default,
`same`, is Emacs's `C-x 2`: both panes show the focused pane's buffer, and the
two views draw the same page.

`independent` gives the new pane its own buffer -- a fresh clone of the focused
pane's buffer, same page and engine, under a new buffer id -- so the two panes
navigate on their own.  Set it with `(anansi! 'split-buffer 'independent)` and
reload.

Independence also happens as you navigate.

When a pane shares its buffer with another pane or tab and a navigation would
take it to a different page -- `open`, `M-x open-url`, `H` (back), `L` (forward)
or the start page -- the core forks a new buffer for the focused pane first: the
page that moves is the new buffer's, and the panes (and tabs) it was sharing the
old buffer with keep the page they were reading.

A navigation to the page the buffer is already on (a re-open or a retry) keeps
the shared buffer and moves every pane showing it, as reload does.

The explicit ways to reach an independent buffer without navigating are
`open-url-new-buffer`, which mints a new buffer and opens the URL in it, and
`new-buffer`, which gives the pane a fresh buffer showing the start page.

`switch-buffer-here` chooses among the buffers the session already holds and
points the focused pane at the chosen one without activating its tab or moving
focus to another pane; `switch-buffer` (`C-x b`) is the command that instead
goes to the pane which already shows a buffer.

A buffer that was only shown in the pane you navigate away from is simply no
longer listed: the session has no buffer registry, so a buffer lives in the
windows that show it.

The core owns the layout, so it decides the rectangles and tells the host with
`view.show`; focus is core state too, so moving it sends `view.focus` for both
the pane that lost the keyboard and the one that gained it.

Each `view.show` also names the buffer id the pane shows, so the window can tell
a split whose panes share one page from an independent one.  The host applies
each rectangle to the display backend and the engine, which is what makes a
split resize both views.

Every command is listed in `M-x` with its docstring; commands that need
arguments are marked until an argument prompt exists, and `C-x 2`, `C-x 3`,
`C-x o`, `C-x 4 n`, `C-x 4 f`, `C-x 4 b` and `g` are in the emacs key scheme.

The window draws those rectangles and the page inside each one: `maak window`
shows the split the core stated, with the focused pane marked, its mode line
following the focused view, and every pane showing its own view's page
(ADR-044).

A split whose panes show the same buffer is framed with the neutral focus ring;
a split whose panes name different buffers is highlighted with the warm accent
(gold, thicker on the focused pane), so an independent split is visible at a
glance.

A split is visible as geometry, as the pages in it, and as the accent that marks
its panes showing different pages.

# Tabs

A tab is a slot in the layout that owns a frame, so each tab has its own split
tree.  The workspace holds the tabs as a forest: a tab opened from another tab
is its child, and that parent link is the record of where a page came from.

Switching tabs destroys nothing -- the tab you leave keeps its panes, views,
pages and scroll positions, and the tab you enter puts its own back.

![Tabs as a forest: a child tab opened by name, and the strip redrawn as the config moves it.](../resources/docs/tabs.gif)

*Tabs as a forest: a child tab opened by name, and the strip redrawn as the config moves it.*

| Key | Command | What it does |
| --- | --- | --- |
| `C-x t 2` | `tab-new` | open a URL in a new tab |
| `—` | `new-tab` | open a fresh tab on the configured start page (CUA's `C-t`, or the strip's + button) |
| `C-x t 0` | `tab-close` | close the active tab |
| `C-x t o` | `tab-next` | make the next tab active, wrapping |
| `C-x t O` | `tab-previous` | make the previous tab active, wrapping |
| `C-x t RET` | `tab-switch` | choose a tab from a prompt that shows its group path |
| `C-x t g` | `tab-group` | put the active tab in a new named group |
| `C-x t r` | `tab-rename` | give the active tab a custom name |
| `C-x t R` | `tab-group-rename` | rename the group around the active tab |
| `C-x t M` | `tab-reparent` | choose a new parent for the active tab |
| `C-x t TAB` | `tab-toggle-collapse` | collapse or expand the active tab's branch or group |
| `C-x t m` | `tab-move` | move the active tab by an offset |
| `C-x t p` | `tab-pin` | pin or unpin the active tab |
| `C-x t U` | `tab-unload` | release the active tab's views, keeping its page |
| `C-x t u` | `tab-reopen` | reopen the closed branch (groups, names and collapse included) |

Every one of them appears in `M-x` with its docstring.  `new-tab`, `tab-close`,
`tab-next`, `tab-previous`, `tab-pin`, `tab-unload`, `tab-reopen`, `tab-switch`,
`tab-group`, `tab-group-rename`, `tab-rename`, `tab-toggle-collapse` and
`tab-reparent` take no argument and work from a key or `M-x`.  `tab-new` and
`tab-move` take an argument: give it on the `M-x` line (`M-x tab-new
example.org`, `M-x tab-move -1`), or pass the URL or offset directly from
Scheme.  A key binding alone supplies no argument, so `C-x t 2` and `C-x t m`
refuse by name; use `M-x` for those two.  A pinned root stays at the front of
the strip and cannot be grouped or moved under another node.

A group is a named, coloured interior node of the tab tree with no frame or view
of its own, so grouping, ungrouping and re-parenting never reload a page.  The
group header is a row of the strip with a collapse triangle; a collapsed group
or parent hides its descendants from the strip and from `tab-next` and
`tab-previous`, while `tab-switch` still lists every tab and reveals its
ancestors when chosen.  `tab-close` closes a node and its whole subtree: the
branch goes onto a twenty-deep reopen stack with its groups, names, colours,
pins, collapse state and active tab, and `tab-reopen` restores it lazily.  When
`tab-close-subtree-confirm` is `#t`, closing a branch with descendants asks for
confirmation first.

In the strip, a primary click activates a tab or toggles a group, a middle click
or the close mark closes the branch, a click on the collapse triangle toggles
collapse, and dragging a row before, after or into another row re-parents and
reorders the branch.  The host sends those gestures as `tab.click` actions
(`activate`, `close`, `collapse` or `move` with `target` and `placement`), so
the mouse uses the same core rules as the keyboard commands.

The strip's `+` button and CUA's `C-t` send `new-tab`, which opens a fresh tab
whose first buffer is the configured start page.

A page that asks for a tab (`target`_blank=, a popup) gets one according to
`open-new-tab-policy`: `child`, the default, makes the asking tab the parent;
`sibling` puts the new tab at the asking tab's level; and `window` is refused by
name, because v0 has one window and a second window is not a tab; the refusal is
reported in the core's transcript and the page that asked keeps running.

The setting is `(anansi! 'open-new-tab-policy 'child)`; `child` is the table's
default.

A tab in the strip is also a mouse target: a primary click switches to that tab
and a middle click closes it.

The window's tab labels hit-test the click and the host names the core's tab id
and the action, so the mouse takes the same switch and close paths the commands
do; closing a tab that is not active leaves the active tab where it is.

`tab-unload` is the other way to leave a tab: it releases every engine surface
the tab owns, but not the tab.  Its frame, split tree, buffers, URLs, visit
cursors, zoom, scroll anchors and view handles stay in the workspace, and the
tab before it becomes active (or the next tab when it was first).

The host destroys the backend attachment and drops the control handle, so
Chromium's browser and renderer can exit; the handle stays, and activating the
tab sends `view.resume` for it before navigating back to the page the buffer was
on.  An internal start, error or crash page comes back as the same document.

A pinned tab and the last tab are refused by name, because the idle policy must
never evict a pinned tab and a workspace with no live layout has nowhere to put
the window.  Unloading a tab that is already unloaded does nothing.

A failed resume destroys only the views it minted for panes that had no handle,
re-suspends the handles it had already resumed, and leaves the tab unloaded.

The same release happens without a command.

The core's event loop wakes once a second and unloads hidden, unpinned, live
tabs whose last use is older than `tab-unload-idle` seconds; the default is 1800
(half an hour), and `(anansi! 'tab-unload-idle 'off)` (or
`ANANSI_TAB_UNLOAD_IDLE=off`) keeps every tab live.

The first tick after the core starts only records each tab's baseline, so
starting the browser does not evict anything.  One tick that unloads several
tabs publishes one strip snapshot.

The strip is core state: `workspace-strip` composes a row per tab (id, title,
active, pinned, depth, lifecycle) and a revision that moves only when a row can
have changed -- a navigation, a page's title, a switch, a close, a move, a pin,
a crash or recovery, or an unload or resume.  Reading the strip redraws nothing.

The core publishes the whole strip as one `tab.strip` event only when a rendered
row differs from the last snapshot -- a report that repeats the same title, or a
URL hidden under a title, sends nothing even though the revision moved.

The host's chrome bar draws the rows in the order and with the activity, pin,
depth and lifecycle the core stated; an unloaded or crashed row also says so in
its text, so the state is visible without a stylesheet.  The host never decides
which tab is current.

An equal revision names the same strip, and a snapshot that goes backwards is
refused.

Closing is undoable.

`tab-close` (`C-x t 0`), the strip's close mark and a middle click close the
node and every descendant; the subtree goes onto the session's twenty-deep
reopen stack.  The snapshot holds every node and group with its parent, order,
name, colour, pin, collapse state, the active tab, and the parent and next
sibling outside the branch.  A subtree that holds every tab in the workspace is
refused by name, and closing an empty group directly is allowed.

Empty group ancestors are pruned when their last child leaves by close or
re-parenting; when a close empties an ancestor group, that group is part of the
snapshot and comes back on reopen.

`tab-reopen` (`C-x t u`) pops the newest entry and rebuilds fresh nodes, frames
and buffers under the remembered parent (a root when it had none, or when that
parent has been closed since), before the remembered next sibling when that
sibling is still a child of the parent, or at the end otherwise.  Only the
active tab creates views and loads its page; every other tab comes back
unloaded and resumes when first activated.  Pins, names, colours, collapse
state and groups are restored as they were.

A session whose stack is empty refuses by name rather than opening the start
page.

`tab-move` still reorders siblings by number; use `tab-reparent` (`C-x t M`) or
a drag to change a tab's parent.

# Configuration

Browser settings live in one Scheme file.  The launcher resolves the path and
the core reads it before it connects; a setting the file does not name keeps the
key table's default.

## The file

The default path is `$XDG_CONFIG_HOME/anansi/config.scm`, or
`$HOME/.config/anansi/config.scm` when `XDG_CONFIG_HOME` is unset.  Give
`--config FILE` (or set `ANANSI_CONFIG`) to read another file; set
`ANANSI_CONFIG_DIR` to move the directory the default lives in.

The configuration directory -- the directory holding the file this run reads,
or the platform configuration directory when no file is named -- is also where
user modes live, in a `modes/` drop-in directory.  `--config FILE` moves the
modes directory to the file's own directory; a run with no `config.scm` still
loads `<config dir>/modes/*.scm`, so user modes work without a configuration
file.

The file is plain Scheme: it gets `anansi-config`, `anansi!` and
`anansi-include` on top of the language, but no browser or session bindings, so
it is configuration, not browser code.

```scheme
(anansi-config
  (key-scheme 'cua)
  (tab-unload-idle 900)
  (open-new-tab-policy "sibling")   ; a string names the same choice
  (modes '(dark zoom)))

(anansi-include "local/keys.scm")   ; relative to this file
```

`anansi-config` takes one clause `(name value)` per setting and applies the
clauses in order, so the last write wins.  The older pair-at-a-time spelling
still works and may be mixed in: `(anansi! 'key-scheme 'cua)`; it also accepts a
single alist, where an entry may be `(name . value)` or a clause and a list row
may write its items directly:

```scheme
(anansi! '((key-scheme . cua)
           (tab-unload-idle . 900)
           (modes dark zoom)))
```

A name may also be a keyword (`#:key-scheme`) in `anansi!`.  Repeated forms
overlay, and the last write wins.

A closed-set value may be a symbol or a string, so `'dark` and `"dark"` name the
same choice.  `#:allow-other-keys` is accepted and ignored, and an unknown name
is reported rather than fatal: a file written for a newer anansi still starts an
older one.

An include resolves relative to the including file; a missing file and a cycle
are findings, and the rest of the including file still loads.

The file is configuration, not code that can reach the machine.

Since `v0.54.0` the configuration language is an **allow-list** (M7-06's R-1,
ADR-079): the core evaluates your file in a module that holds only the syntax
and the pure procedures a settings file needs -- `define`, `lambda`, `let`,
`cond`, `map`, `filter`, `append`, `assoc-ref`, `string-append`, `string-join`,
`format`, `number->string`, `min`, `max`, `getenv` and the rest of the list and
string libraries -- so a name outside that list is an unbound variable that
`--check-config` reports as a finding naming it.

The names a file still reaches for are refused by name with the sentence that
says why: a form that would run a process (`system`, `open-pipe`), change a file
(`delete-file`, `rename-file`), open a file other than an include, read from an
input port, reach the module system (`eval`, `load`, `resolve-module`), use the
network or the dynamic linker is a finding that `--check-config` prints and
exits non-zero on.

An include must be a relative path inside the directory of the top-level config
you named: an absolute path, a `..` that leaves the root, and a symlink pointing
outside it are refused with both paths named (a refused include is a finding;
the rest of the file still loads).

`getenv` stays, because reading a variable the environment already handed the
core changes nothing; `setenv` does not.

The evaluation is bounded in wall-clock time: a file that has not finished five
seconds after it started -- a loop, most likely -- is refused with a `timeout`
finding that is fatal like a refused form, so `--check-config` and a reload can
never hang on a config.  docs/security.md records what the sandbox still is not
(a language contract, not an OS sandbox).

## The settings

| Setting | Type | Default | Meaning |
| --- | --- | --- | --- |
| `key-scheme` | `emacs`, `cua`, `vi` | `emacs` | the grammar the core compiles |
| `which-key` | `#t` or `#f` | `#t` | show the keys under a half-typed prefix |
| `which-key-delay` | integer 0-5000 | `600` | milliseconds before which-key shows them |
| `which-key-max-chars` | integer 8-200 | `72` | the most characters a which-key row may ask for before it wraps |
| `which-key-max-rows` | integer 1-64 | `12` | the most choices the which-key panel draws before it says how many it left out |
| `which-key-max-lines` | integer 1-64 | `14` | the most lines the which-key panel may draw, wrapped rows included |
| `tab-unload-idle` | whole seconds or `off` | `1800` | idle time before a hidden tab is unloaded |
| `tab-close-subtree-confirm` | `#t` or `#f` | `#f` | ask before closing a branch with descendants |
| `open-new-tab-policy` | `child`, `sibling`, `window` | `child` | where a page's new-tab request puts the tab |
| `split-buffer` | `same`, `independent` | `same` | what a split gives its new pane: the same buffer or an independent copy |
| `search-engine` | `duckduckgo`, `startpage`, `wikipedia`, `google` | `duckduckgo` | the engine `open` sends plain text to |
| `search-engine-url` | a string (an HTTP or HTTPS URL template with `%s`) | `""` | a custom search URL template with `%s` where the encoded query goes; empty uses the `search-engine` preset |
| `strip-position` | `horizontal`, `left`, `right`, `off` | `horizontal` | where the tab strip is drawn |
| `strip-width` | integer 10-60 | `20` | the vertical strip's width |
| `strip-title-max-chars` | integer 8-200 | `32` | the most characters a tab title asks for before it is ellipsized |
| `strip-close-glyph` | a string | `×` | the glyph the tab close mark draws; empty draws no mark |
| `back-button` | `off`, `strip-start`, `strip-end`, `mode-line-start`, `mode-line-end`, `echo-start`, `echo-end` | `off` | where the clickable back history button is drawn |
| `forward-button` | `off`, `strip-start`, `strip-end`, `mode-line-start`, `mode-line-end`, `echo-start`, `echo-end` | `off` | where the clickable forward history button is drawn |
| `start-page-heading` | a string | `anansi` | the heading the start page shows; empty falls back to `anansi` |
| `start-page-message` | a string | `A keyboard-driven browser whose policy is Guile Scheme.` | the sentence under the start page heading; empty hides it |
| `start-page-links` | a list of `Label = URL` entries | `()` | clickable quick links on the start page; only http and https links are kept |
| `start-page-show-keys` | `#t` or `#f` | `#t` | whether the start page lists the keyboard shortcuts |
| `start-page-show-recent` | `#t` or `#f` | `#f` | whether the start page shows a Recent visits card from local history |
| `start-page-recent-limit` | integer 0-20 | `5` | the most recent visits the start page card shows |
| `start-page-show-bookmarks` | `#t` or `#f` | `#f` | whether the start page shows a Bookmarks card from the bookmark tree |
| `start-page-bookmark-limit` | integer 0-20 | `5` | the most bookmarks the start page card shows |
| `theme` | `light`, `dark`, `system` | `system` | the chrome theme |
| `interface` | `browser`, `emacs` | `browser` | the chrome's arrangement |
| `context-menu` | `traditional`, `emacs` | `traditional` | the right click menu: a pointer menu that follows the mouse, or the Emacs + Vertico bottom prompt |
| `ui-preset` | `custom`, `emacs`, `emacs-glass`, `emacs-vertical`, `chrome`, `chrome-glass`, `chrome-vertical`, `vi`, `vi-glass`, `vi-vertical`, `minimal` | `custom` | a bundle of chrome rows to start from; the file's own rows win |
| `frosted-glass` | `#t` or `#f` | `#f` | translucent surfaces with a backdrop blur |
| `blur` | integer 0-64 | `12` | the backdrop blur radius in pixels |
| `chrome-opacity` | integer 20-100 | `85` | the translucent surfaces' opacity percentage |
| `accent-color` | a CSS colour string | `""` | the accent colour; empty keeps the built-in accent |
| `ui-scale` | integer 50-300 | `100` | the chrome's UI scale as a percentage: text, spacing, borders, radii and shadows scale together |
| `modes` | a list of names | `()` | modes to enable at start-up; a reload applies the row to every open buffer |
| `auto-rules` | a list of `PATTERN mode ...` entries | `()` | modes to enable on the sites a rule matches: a host, or an absolute URL prefix |
| `blocklist` | a list of host patterns | `()` | what the blocklist mode refuses |
| `adblock-lists` | a list of file paths | `()` | the filter-list files the adblock mode reads and compiles |
| `adblock-allow` | a list of host patterns | `()` | hosts the adblock mode always allows as allow rules, with their subdomains |
| `adblock-sources` | a list of `URL = PATH` entries | `()` | filter-list URLs the refresh job downloads, each to the file after `=` |
| `adblock-timeout` | integer 1-600 | `30` | seconds one filter-list download may take before it is refused |
| `adblock-max-bytes` | integer 1024-104857600 | `5242880` | the largest filter-list download in bytes the refresh job writes |
| `user-css` | a string (a file path) | `""` | the sheet the user CSS mode injects |
| `repl` | `off`, `on` | `off` | whether the core listens for `anansi repl` |
| `client` | `off`, `on` | `off` | whether the core listens for an editor client on its own socket |
| `keepassxc-database` | a string (a file path) | `""` | the KeePassXC `.kdbx` the password adapter reads; empty keeps `pass` |
| `keepassxc-key-file` | a string (a file path) | `""` | the optional key file that unlocks the database |
| `keepassxc-password-command` | a string (a program and its arguments) | `""` | an executable whose first output line is the database's password |
| `onepassword-vault` | a string (a vault name or ID) | `""` | the 1Password vault the adapter uses; empty leaves the password backend unset |

A list is written either way: `(anansi! 'modes '("dark" zoom))` and
`(anansi! 'modes '(dark zoom))` name the same two modes, and a value in a list
that is neither a name nor a string is a finding.

The key scheme, the two which-key rows, idle policy, new-tab policy,
split-buffer policy and theme take effect now: a changed theme picks the
stylesheet the window installs (see **Faces and the theme** below), and a reload
republishes the keymap with the new which-key setting.

The blocklist, adblock and user CSS rows are read by the modes that own them
(see **Modes**), and `modes` is what a session enables before its first keymap;
a reload applies the row to every open buffer, including buffers opened since
start-up.  `repl` is read at
start-up only: the socket is bound once, and a reload cannot move it.

`adblock-sources` is the refresh job's input: each entry is one `"URL = PATH"`
line, with an HTTP or HTTPS URL and the file it writes, such as
`("https://easylist.to/easylist/easylist.txt = /home/you/.local/share/anansi/easylist.txt")`.
`adblock-timeout` is the seconds one request may take (1 through 600, default
30) and `adblock-max-bytes` is the largest response body written (1024 through
104857600 bytes, default 5242880).  `--check-config` refuses a malformed row or
a URL that is not HTTP or HTTPS by name, and the job child parses the rows again
before asking any server.

`auto-rules` is the per-site half of `modes`: each entry is one line `"PATTERN
mode ..."` -- a host such as `example.com`, which covers that host and its
subdomains, or an absolute URL prefix such as `https://example.com/docs` -- and
the modes that page turns on.  The rows are read at start-up and on a reload, and
applied again whenever a page commits, so a rule for `example.com` turns reader
mode on in every article on that host and turns it off again on a page that no
rule matches.  A mode you turned on by hand is never taken away; see
**Auto-rules: the modes a site turns on**.

`client` is the same: the editor client socket is bound at start-up only, and a
reload cannot move or open it.

`search-engine-url` is a custom template with `%s` where the percent-encoded
query goes, such as `https://kagi.com/search?q=%s`; a non-empty row replaces
the `search-engine` preset for `open` and the web row of `consult-search`.
`--check-config` refuses a template that is not an HTTP or HTTPS URL, has no
`%s`, or contains whitespace.

`strip-position` and `strip-width` are drawn by the window: a horizontal strip
sits above the page, a `left` or `right` strip is a vertical column beside it at
the configured width, and `off` hides it.

`strip-title-max-chars` is how long a tab title may ask to be before the label
ellipsizes, and `strip-close-glyph` is the character the close mark draws; both
ride on `chrome.layout` to the window (ADR-098), so a mode or a theme names
them.

`back-button` and `forward-button` put clickable history buttons in the chrome
(ADR-113).  Each is placed independently at `strip-start` or `strip-end` (the
tab strip's ends), `mode-line-start` or `mode-line-end` (the bottom bar), or
`echo-start` or `echo-end` (the echo area), and `off` (the default) draws none.
A click runs the same `back` or `forward` command the keyboard does, so the
visit tree stays the one owner of history; the buttons wear the `nav-button`
face and travel on `chrome.layout`:

```scheme
(anansi-config
  (back-button 'strip-start)
  (forward-button 'mode-line-end))
```

The eight `start-page-*` rows are read whenever the start page is built: at
start-up, for `new-tab` and `C-x 4 n`, and after `M-x reload-config`.  A link
entry is one string `"Label = URL"`; an entry without `=` or with a scheme
other than `http`/`https` is skipped, and `start-page-show-keys #f` hides the
keyboard table.  `start-page-show-recent` and `start-page-show-bookmarks` turn
on the local Recent visits and Bookmarks cards, capped by
`start-page-recent-limit` and `start-page-bookmark-limit` (0 through 20, default
5); only `http` and `https` addresses are rendered, titles and URLs are escaped,
a duplicate address appears once and an empty list draws no card.  The cards
read the session's own trees and make no remote request.

`interface` chooses the chrome's arrangement: `browser` keeps the tab strip
above the page, while `emacs` hides the strip unless the file names a
`strip-position` row itself and draws the mode line inverse like an Emacs status
bar.

`frosted-glass`, `blur`, `chrome-opacity` and `accent-color` rewrite the face
stylesheet through
`apply-appearance!', so the glass, transparency, blur and accent are all values the configuration names and `M-x
reload-config` applies without restarting. The `ui-preset` row names a bundle of
these rows to start from; see [UI presets](#ui-presets).

![The vertical strip: emacs-vertical moves the tabs down the left at twenty columns wide, with the strip's own rows and the page beside them.](../resources/docs/vertical.gif)

*The vertical strip: `emacs-vertical` moves the tabs down the left at twenty columns wide, with the strip's own rows and the page beside them.*

## Checking and printing

```shell
anansi --check-config              # findings; exit 1 when there are any
anansi --check-config mine.scm
anansi --print-config              # the effective values
anansi --dump-default-config       # a starter file, from the key table
```

None of the three connects a socket or opens a window.  A start-up finding is
printed to standard error and the session continues on the table's default for
that row; `--check-config` is how a script makes a finding fatal.

## Reloading the file

A running browser reads its file again when the file changes.  The core looks at
the file every half second, waits until a save has settled, and then applies it;
`M-x reload-config` asks for the same reload by hand.  A reload changes policy
and settings only: the key scheme, the idle policy, the new-tab policy and the
start-page rows among them.  A new or refreshed tab shows the updated start page.

Buffers, tabs, the visit tree, scroll positions and an open prompt stay exactly
as they were, so a key scheme can be tried without losing the page you were
reading.

A successful reload also scans the `modes/` directory for new user mode files
and applies the `modes` row to every open buffer.  Modes the row added are
enabled on every buffer, configured modes the row dropped are disabled, and
modes you turned on by hand stay on.  A new user mode file loads before the row
applies, so the same reload can define and enable it.  A loaded mode file is not
evaluated again; restart the browser to replace one.  A mode file that fails to
load, a mode name the core lacks, or a mode callback that fails is one row in
`*Messages*` and the reload continues; a failed configuration reload loads no
new mode file and changes no modes.

![The config file, the settings it resolves to in a child tab, and a reload that flips the theme, moves the strip and rebuilds the chrome.](../resources/docs/config.gif)

*The config file, the settings it resolves to in a child tab, and a reload that flips the theme, moves the strip and rebuilds the chrome.*

A file that cannot be read whole -- an unclosed form, or a form that raises --
changes nothing.  The configuration in force stays, and the report names the line
and the form that failed:

```
reload failed, so the configuration stays: /home/you/.config/anansi/config.scm
/home/you/.config/anansi/config.scm: line 4: (car 1): In procedure car: Wrong type (expecting pair): 1
```

A reload that succeeds says so, and a row the file no longer names goes back to
the table's default: while a file exists, the file is the whole truth about the
settings it can name.  Every reload leaves what it said in `*Messages*`, and
`M-x messages` shows the newest rows in the echo area.

A session started with no file has no settings to reload and says so, but
`M-x reload-config` still scans the `modes/` directory for new user mode files.

## Faces and the theme

The chrome is styled by **faces**, as Emacs styles its buffers.  A face has a
name, a documentation paragraph, a CSS class the window draws it with, and two
attribute lists: one for the light theme and one for the dark theme.  The core
owns the palette.

The window installs the stylesheet the faces render to, so two backends draw the
same colours instead of each deciding its own.

The default faces cover the window, the mode line's roles (the buffer and its
modes, the URL, the title, the load state, the zoom factor and the find count),
the echo area, the tab strip and its states, the tab's close mark, the prompt
panel (`prompt`, the solid surface behind the title, input, rows and preview),
the context menu, the prompt's annotation and the page's hint labels
(`hint-label`, class `anansi-hint-label`).  The hint labels are drawn by a page
script rather than the chrome, so they read the same face through `face-css`;
redefining `hint-label` restyles the next collection's labels.

Hovering a tab, its close mark or a prompt row is a `:hover` attribute of that
element's face, so the hover state is rendered as `.class:hover` right after the
face's own rule and the window keeps no interaction sheet of its own (ADR-095):
a mode that restyles a face restyles what it does under the pointer too.

Two commands describe them:

| Command | What it does |
| --- | --- |
| `M-x describe-face` | shows one face's documentation and both attribute lists in the `*Face*` buffer |
| `M-x list-faces` | shows every face, one per line, in the `*Faces*` buffer |

In a window, `describe-face`'s prompt preview shows the description as it is
typed, and Return opens it in the `*Face*` buffer (`anansi:face`) rather than the
echo area; `list-faces` opens the `*Faces*` buffer (`anansi:faces`).  The other
reports are buffers of their own too: `describe-bindings` opens `*Bindings*`
(`anansi:bindings`), `describe-key` `*Key*` (`anansi:key`), `describe-mode`
`*Mode*` (`anansi:mode`) and `describe-policy` `*Policy*` (`anansi:policy`), so
a report is scrollable, selectable and stays beside the page it was asked over.

The echo area still carries the one-line messages commands leave through
`chrome.rows` (M3-06): the window draws the first 20 rows of one, a longer one
ends with a sentence that says how many rows it did not send, and a windowless
run prints them all.

A mode can add a face of its own from its enable callback, which receives the
session.  It writes into the session's registry and publishes the new
stylesheet:

```scheme
(use-modules (anansi api))

(define (my-mode-enable session buffer mode)
  (defface (session-faces session) 'my-marked-link
    "A link the user marked, in a green that reads on both themes."
    #:class "my-marked-link"
    #:light '((:foreground . "darkgreen") (:underline . #t))
    #:dark '((:foreground . "palegreen") (:underline . #t)))
  (session-publish-faces! session))
```

The attribute names are `:foreground`, `:background`, `:weight`, `:slant`,
`:underline`, `:font`, `:padding`, `:box`, `:border-radius`, `:opacity`,
`:shadow`, `:backdrop-blur`, `:transition` and `:hover` -- the last whose value
is another attribute list in the same vocabulary, stating what the element does
while the pointer is over it.  `:font` is a CSS `font` shorthand, such as
`"bold 12px monospace"` on the default `hint-label` face; `:transition` is a
CSS `transition` shorthand and is what eases a hover, a selection or an active
tab between its states.

A colour is any CSS colour; `:weight` is `normal` or `bold`; `:slant` is
`normal` or `italic`; `:underline` is `#t` or `#f`; `:opacity` is a number from
0 through 1; `:backdrop-blur` is a CSS length such as `"12px"` or a number of
pixels, rendered as `backdrop-filter: blur(...) saturate(1.4)` so the frosted
glass keeps its colour instead of greying out; `:transition` is CSS text; the
other attributes take CSS text.

The class is the hook: a face whose class the window already draws restyles that
element, and a class it does not know yet is a value a mode's own stylesheet can
draw (M3-08's user CSS).

The default set also names `link`, `region`, `warning`, `success` and `shadow`
with no class: they are vocabulary a mode can draw, and the chrome itself is not
their consumer yet.

The `theme` row names `light`, `dark` or `system`, and `M-x reload-config`
applies a changed row.  The core sends both stylesheets in one message, so a
change of theme needs no new palette.  `system` leaves the choice to the window,
because only it can see the desktop's preference.

Until the window receives the sheets it draws exactly as it did before faces
existed, so a core that cannot publish them changes nothing.

Five more rows describe the appearance and are applied as one transformation of
this same registry (`apply-appearance!`): `frosted-glass` turns every surface
face's hex background into an `rgba(...)` colour with the alpha `chrome-opacity`
selects and adds the `backdrop-filter: blur(...) saturate(1.4)` that `blur` names;
`accent-color` replaces the accent faces' foreground; `interface` restyles the
mode line for the Emacs arrangement; and `ui-scale` multiplies every `px` length
the faces name -- fonts, padding, borders, radii and shadows -- so the chrome's
text and spacing scale together, while the blur stays `blur`'s and a transition's
timings stay times.  A page keeps its own size: `zoom` is the page's, `ui-scale`
is the chrome's.

A mode that redefines a face still wins, and a reload that changes the
appearance rebuilds the sheet from the default faces with the mode's own faces
copied over.

The same rows can be changed without editing a file or restarting the browser:

| Command | What it does |
| --- | --- |
| `M-x enable-frosted-glass` | turn the frosted glass on with the blur and opacity in force |
| `M-x disable-frosted-glass` | turn it off and republish the opaque sheet |
| `M-x toggle-frosted-glass` | flip the switch either way |
| `M-x set-blur` | set the blur radius in pixels (`M-x set-blur 20`) |
| `M-x set-chrome-opacity` | set the translucency percentage (`M-x set-chrome-opacity 70`) |
| `M-x set-ui-scale` | set the chrome's UI scale as a percentage (`M-x set-ui-scale 125`) |
| `M-x set-accent-color` | read a CSS colour in the prompt; an empty line restores the built-in accent |
| `M-x toggle-which-key` | show the which-key panel, or hide it if it is showing |
| `M-x set-theme` | choose `light`, `dark` or `system` from a prompt |

Each one is the same instruction as a reload with that row changed: the row is
overlaid on the settings in force and the faces, layout, keymap and policy are
republished through the same comparisons, so a command that changed nothing the
window draws sends nothing.

Like a preset chosen with `M-x ui-preset`, the change lasts until the next
reload or preset.

![The glass on and off: the same right click on a live page with set-chrome-opacity 50 and set-blur 24 (the page shows through the menu's surface) and with toggle-frosted-glass after it (opaque, the same rows).](../resources/docs/glass.gif)

*The glass on and off: the same right click on a live page with `set-chrome-opacity 50` and `set-blur 24` (the page shows through the menu's surface) and with `toggle-frosted-glass` after it (opaque, the same rows).*

## Accessibility

The native chrome is a GTK 4 widget tree, and GTK exposes it as an accessible
tree a screen reader can walk.  The chrome names what it draws (M7-03):

- the tab strip is a tab list named `Tabs`; each tab is a `Tab` named with its
  title and described with its facts (`active`, `pinned`, `unloaded`,
  `crashed`), reporting `Selected` for the active tab, `Expanded` for a tab with
  children in the strip, and its position in the strip; its `+` button is a
  `Button` named `New tab`;
- the mode line is a `Status` region named with its spans' text;
- the echo area is a `Status` region, or an `Alert` for an error;
- the prompt is a named group holding a list named `Prompt rows`; each row is a
  `ListItem` named with its title, described with its detail and annotation,
  reporting `Selected` for the row the prompt has selected and its position.

Switch tabs from the keyboard with `C-x t o` (`tab-next`) and `C-x t O`
(`tab-previous`), open one with `C-t` in CUA (`new-tab`), and collapse a tab
with `C-x t U` (`tab-unload`), which releases its engine surface and keeps its
row; `C-x t p` pins it.  The strip's tabs, close marks and `+` button are mouse
targets too, so no mouse is needed for any of them.

The **page's** own accessibility tree is the engine's, not the core's, and both
engines export it since `v1.1.8`: `M-x accessibility-tree` reports the engine's
own tree, as JSON whose nodes carry `role`, `name`, `description` and
`children`, and names its `source` and `engine`.

On WebKit the adapter exports it since `v0.46.0`, read from the session's
accessibility (AT-SPI) bus, where WebKit publishes the page for assistive
technology; it works in both shapes: off-screen a view's own window carries the
view's name, and in a windowed session the pane wrapper carries the same
per-view name so a split returns each view's own page (ADR-067, ADR-080).

On Chromium the adapter installs CEF's accessibility handler on each view's
render handler, with `--force-renderer-accessibility` so a windowless renderer
builds the tree without a screen reader, and applies Chromium's own AX tree
updates per view; the export's source is `cef-ax` (ADR-081).

Either export stops at 1,200 nodes and says `"truncated": true` when it did; a
page that has published no tree yet is a sentence saying so, never an empty
export that looks like an empty page.

The browser's **page tree** -- which pages exist, where they are and what they
show -- is the core's, and `M-x page-tree` writes it out: every tab in the strip
in order, its parent, title, pin and lifecycle, whether it is expanded, its
depth, and each pane's focus, scroll and buffer.

The file is `$XDG_STATE_HOME/anansi/page-tree.scm` (or
`$HOME/.local/state/anansi/page-tree.scm`), mode 0600, written atomically, with
a header, a version and a digest over the tree
(`(anansi page-tree-file (version 1) (digest "sha256:...") (tree ...))`). A
screen reader, a test or a person can walk it without a display; the echo area
says how many tabs were written and where.

The smoke test is `host/crates/chrome/tests/native.rs`: where a display exists
it renders a two-row tab strip, a mode line, an error echo and a two-row prompt
and asserts the accessible roles, states and properties with GTK's own test
helpers.

It then runs the walk a real screen reader makes over the accessibility bus --
the session bus's `org.a11y.Bus` address, the registry's applications, this
process's own root, the `tab list` named `Tabs` with its two `tab` nodes
(`Selected` and `Expanded` states included), the `status` mode line, the echoed
`alert` and the `Prompt rows` list with its selected list item -- on a thread of
its own while the main thread pumps the GLib main context.

With no display it re-runs itself once under `xvfb-run` (the tab strip check
does the same); a session with no session bus, no accessibility bus service or
an unreachable advertised address prints a named skip and passes, and when
neither a display nor `xvfb-run` is on the machine it prints the named skip
saying the accessible tree was not asserted.

The harness is a cargo test target, so it runs in `maak ci`.

## Input methods and scaling

The view contract carries a composition as three phases (pre-edit, commit,
cancel) and every display backend forwards all three to its engine; the window's
wire to the host has a `kind: "ime"` line for them and `display <json>` for the
display's scale and monitors.

Two facts make composition work in a page (ADR-084).

The window owns a `GtkIMContext` (`GtkIMMulticontext`) that it offers each key
to by hand inside the key controller, after consulting the chords the host says
the core's compiled keymap claims at the current prefix (`KeyClaims` in every
window state): a claimed key such as `g` or `C-x` cancels any composition and
reaches the core's router, while every other key is the method's to compose, and
GTK's ordinary commit of a key's own character is still a key press and its
text.

The engine side owns the drawing: WebKit gets a page-owned
`WebKitInputMethodContext` whose `get_preedit` returns the pre-edit WebKit draws
in the focused field and whose `committed` signal inserts the text; Chromium's
CEF adapter applies the composition through its own IME calls.

A click, wheel or prefix change cancels a pre-edit.

The window reports the display it is on: its surface's scale (fractional on a
Wayland output that asks for one) and every monitor's geometry, scale and
primary mark.

The host attaches, re-rects and presents pages at that scale, so a fractional or
HiDPI display renders the page at device pixels rather than stretching a logical
bitmap: off-screen WebKit is sized to the device rectangle and its page zoomed
by the scale, and a pane-hosted widget is scaled by GTK.

Input placement stays in logical points (ADR-045, ADR-050).  A monitor model
names the monitor a rectangle is mostly on and re-scales views when the window
moves to one with another scale; this machine has one monitor, so a hardware
dual-monitor run is a named skip.

A Wayland or X11 session with no input-method service still composes dead keys
through GTK's simple context; a real ibus or fcitx session drives the same
multicontext through its own module.  The M7-04 matrix in `docs/quality.md` the
gates name every row and what proves it.

## The policy bundle

The core compiles the policy the browser runs on into one value, the *policy
bundle*.

The sections are the ones the spec names: `keys`, the snapshot the host routes
with; `events`, the events the host forwards; `prompt`, the open prompt's
question and input; `intercept` and `content`, the rules the core compiles for
the engine; `chrome`, the theme and both sheets; `capabilities`, what the
enabled modes declared; and `downloads`, the extension list the host never opens
a finished download with (the core's `(anansi download)` rule, so the host keeps
no copy of its own; ADR-095).

A version number travels with the sections -- version 3 today -- so a core and a
host can name a disagreement.

`M-x describe-policy` shows the bundle as one line per section in the `*Policy*`
buffer (`anansi:policy`).  A reader who wants the whole bundle as JSON can print
it, compiled with a settings file when one is named:

```shell
guile scripts/policy-bundle.scm                 # the table's defaults
guile scripts/policy-bundle.scm ~/.config/anansi/config.scm
```

The focused buffer's modes are in the bundle as declared events and capabilities
-- an event the host does not forward is refused, not promised -- and the keys
section is the same snapshot the window already routes with, so the two cannot
disagree about what a key does.

Intercept rules and content scripts come from the enabled modes (M3-08): each
rule names the mode that compiled it, so `--dump-policy` answers "who wanted
this request blocked?", duplicates are compiled once, and a section with no
producer stays empty rather than promising what the host cannot execute.
`adblock` compiles standard filter lists into the same two rule kinds (ADR-103).

A reload names the bundle sections its rows changed in `*Messages*`, such as
`policy changed: keys`.  That is how the hot swap reports itself: the keymap
event already changed routing without a restart, and the report says what else
moved.

Only two config rows are in the bundle (the key scheme and the theme), so the
report is the rows that differ, read before they are overwritten.

The bundle is also printable without starting a browser:

```shell
anansi --dump-policy                     # the default session's bundle
anansi --dump-policy ~/.config/anansi/config.scm
```

The core compiles it and the **host** decodes it before a byte reaches standard
output -- a bundle the host cannot read is a bundle it could not execute, so the
flag refuses with the field and the sentence instead of printing something that
looks like an answer.

The decoder refuses a version it does not speak, a missing section, an intercept
action or content kind nobody implements, a redirect with no destination and a
content rule carrying both a text and a URL; it ignores a section it does not
know, so a newer core still loads.

`protocol/fixtures/policy.json` is the same bytes for the default session,
compared by the core's suite and decoded by the host's, which is what keeps the
two halves of the gate reading one file.

## Trees: history and bookmarks

Two of the browser's trees are files, and each file is the truth.

The visit tree is one versioned s-expression written atomically with mode `0600`
and a SHA-256 digest over its text; a file whose digest does not match is
refused by name, and a session that finds one at start ignores it rather than
loading a shorter history.

A run reads `$XDG_STATE_HOME/anansi/history.scm` (or
`$HOME/.local/state/anansi/history.scm`) when it exists, or the file
`ANANSI_HISTORY_FILE` names, and writes it back when the session ends.

```shell
anansi --export-history                    # the session's history, as its file
anansi --export-history /tmp/day.scm       # a named file
anansi --import-history /tmp/day.scm       # read it strictly, write the session's
```

Neither connects a socket.  An import is strict: a torn file, another version or
a malformed node is one sentence and a non-zero status, not an empty history.

The host keeps a derived SQLite index of the visit tree (SQLite's FTS5 over
titles and URLs) and is fed one `tree.append` delta per navigation.  Losing the
index loses nothing: rebuild it from the file.

```shell
anansi-host --rebuild-index ~/.local/state/anansi/history.scm
```

The bookmarks are the `lenkesamler` shape -- folders, links, tags and dates --
in `$XDG_DATA_HOME/anansi/bookmarks.scm` (or
`$HOME/.local/share/anansi/bookmarks.scm`, or the file `ANANSI_BOOKMARKS_FILE`
names).

The real `lenkesamler` reads it; a test runs it and compares the output byte for
byte.  The commands:

| Command | What it does |
| --- | --- |
| `bookmark-add` | bookmark the focused buffer's page |
| `bookmark-add-folder` | add a folder, prompting for its name |
| `bookmark-delete` | delete a link or a folder and its subtree, by prompt |
| `bookmark-rename` | rename a link or a folder, by prompt |
| `bookmark-move` | move a link or folder into another folder (empty for the root) |
| `bookmark-jump` | choose a bookmark and open it; the rows show the folder path |
| `bookmark-list` | open the `*Bookmarks*` page |
| `bookmark-save` | write the file now |
| `bookmark-import` | read a Firefox HTML or JSON export through the sibling importer |
| `bookmark-export` | write HTML, XBEL, Org, Markdown, CSV, JSON or the Scheme file |

Every mutation saves the file, because the file is the truth; a malformed file is
ignored with a sentence and is not overwritten until the next save.  Bookmarks
the import does not name are kept, and a link already present under the same
folder is merged rather than duplicated.

## Link checks

`M-x check-bookmarks` starts a supervised job that asks every address the
bookmarks file holds where it leads now.

The child is the launcher's `check-bookmarks` subcommand, and it uses the pinned
`lenkesamler` checker through the same HTTP client the process runs on, so a
response's content type is kept and a 200 that is not a document is reported as
`not a page` rather than as a page.

The reading is written beside the bookmarks file (`bookmarks.scm.checks.scm`),
mode `0600`, atomically.

```shell
anansi check-bookmarks                         # the default bookmarks file
anansi check-bookmarks --file mine.scm --results mine.checks.scm
```

The statuses are `ok`, `moved`, `gone`, `not a page` and `skipped`.  A
`mailto:` or `magnet:` address is skipped before any request: it was never a
page, so it is never a failure.  The command's exit status is the checker's --
non-zero when a link is gone or is not a page -- which is what a pipeline hears.

`M-x checks` shows the `*Checks*` buffer: a summary row and one row per address,
status first.  The same reading goes to the derived index as bookmark rows with
`checked_at`, `status` and `moved_to`, so a later search can ask for the dead
ones.

## Filter-list refresh

`M-x adblock-update` (or `C-c F` with the adblock mode's keymap) starts a
supervised `fetch-list` job that downloads every `"URL = PATH"` entry in
`adblock-sources` and replaces the destination atomically only after the whole
response arrived.  The same child runs by hand:

```shell
anansi fetch-list --source "https://easylist.to/easylist/easylist.txt = /tmp/easylist.txt"
anansi fetch-list --source "URL = PATH" --timeout 60 --max-bytes 10000000
```

`--source` is repeatable, and `--timeout` (default 30 seconds) and
`--max-bytes` (default 5242880) bound each request.  A timeout, an HTTP error,
an oversized response, a malformed row and a URL that is not HTTP or HTTPS are
refused by name; a failed fetch leaves the previous file untouched, and the
child exits non-zero when any row failed.  A cancellation stops between rows and
keeps the lists already written.  The child prints one JSON progress line per
row and a final summary, and `M-x adblock-prompt` shows the last refresh's UTC
time and result.  The downloaded file is plain data for the mode's pure compiler
and no remote code runs.

## Crawl: a site as an outline

`anansi crawl` walks one site and writes two files: an outline tree and a
sitemap.  It is the same work a `crawl` job runs, and the same program a person
runs by hand; a job never gets a shell command of its own.

```shell
anansi crawl https://example.org/
anansi crawl https://example.org/ --outline /tmp/example.scm --sitemap /tmp/example.xml
```

With no `--outline`, the outline is
`$XDG_DATA_HOME/anansi/outlines/<host>.scm` (or
`$HOME/.local/share/anansi/outlines/<host>.scm`); the host is folded to a file
name, so `example.org` is `example.org.scm`.  With no `--sitemap`, the sitemap
is the outline's stem with `.sitemap.xml`.  `--no-sitemap` writes only the
outline.

The walk is breadth-first and stays on the seed's site.  Before each page it
asks robots.txt and skips a disallowed path without a request; it waits the
larger of `--delay` and the host's `Crawl-delay`; and it follows a link only
when it is in scope and passes `--include` and `--exclude`.

A canonical URL is listed once, under the URL the page names, and a `noindex`
page is crawled for its links but not listed.  The outline keeps the URL the
server actually served, because that is the address a person saw.

| Flag | Meaning |
| --- | --- |
| `--outline FILE` | where the outline is written |
| `--sitemap FILE` | where the sitemap is written |
| `--no-sitemap` | write no sitemap |
| `--max-urls N` | the most pages to attempt (default 1000) |
| `--max-depth N` | how far links are followed; zero crawls only the seed |
| `--delay SECONDS` | the pause between requests |
| `--include PATTERN` | follow only URLs that match; repeatable |
| `--exclude PATTERN` | keep a URL and its subtree out; repeatable |
| `--subdomains` | follow links below the seed's host too |
| `--no-robots` | do not ask robots.txt (for a site you own) |
| `--sitemap-first` | read the site's sitemap and offer its pages without crawling |

`--sitemap-first` reads robots.txt for a `Sitemap:` line, fetches the sitemap
(or the parts a sitemap index names, one level) and writes the outline from the
URLs it lists.  No page is fetched: the outline's root says `source: sitemap`
and its children are the sitemap's pages.

A site with no sitemap, or a sitemap that cannot be read, falls back to the
bounded walk above, and the outline's root says `source: crawl` instead.  The
two commands therefore write the same file with the same digest; the field says
which of them found the pages.

`M-x sitemap` is the same work as a job, and it offers what the job wrote.

It starts a `crawl` job for the focused page's site with `--sitemap-first` and
the outline's default path; when the job ends cleanly the core reads that
outline and opens a prompt of its pages, titled `Pages (sitemap)` or
`Pages (crawl)` so the source is the first thing a person reads.

Choosing a row opens the URL as an ordinary navigation.  A job that fails says
why and opens no prompt; an outline with no pages says so instead of opening an
empty prompt.

`M-x crawl` does not exist on purpose: a crawl is a job or the CLI above, and
the prompt the command opens is the reading of the file the job wrote.

The outline is one versioned s-expression with a SHA-256 digest over its text,
written atomically and mode `0600`.  A file whose digest does not match is
refused by name; `--export-history` and the other tree readers use the same
rules.

The sitemap is one XML document and never a half-written one: a cancel closes
the finished prefix.

A crawl prints one JSON progress line per page on standard output, then one
final line naming the files.  Its summary and the two paths go to standard
error.  The exit status is zero when the walk finished, including a person's
cancel; a bad seed or a bad pattern is one sentence and a non-zero status.

A job cancels the child with a signal, and the child writes the pages it has.

## Sessions

A session is saved when the browser ends and read when it starts, from
`$XDG_STATE_HOME/anansi/session.scm` (or `ANANSI_SESSION_FILE`).  It holds the
tab forest in strip order, each tab's splits and focused pane, its pin and
lifecycle, and each page's URL, engine and visit cursor.

It is one versioned s-expression with a digest over its text, written atomically
and mode `0600`; a torn file is ignored rather than restored as a session with a
tab missing.

A restart puts the tabs and layouts back and loads **one** page: the active tab's.
Every other tab comes back unloaded with its page, layout and cursor, and is
resumed when it is first activated.  Groups, custom names and collapse state are
part of the session datum (version 2); version 1 files still restore with
defaults.

## The REPL

The core can listen for Scheme on its own socket, off by default:

```scheme
(anansi! 'repl 'on)      ; or ANANSI_REPL=on for a run with no file
```

It binds `repl.sock` beside the IPC socket in the runtime directory, mode `0600`,
and serves one line of Scheme in, one line of JSON out, until the client hangs up.
`anansi repl` is the client: standard input to the socket, the answer's value on
standard output, a refusal on standard error.

```shell
$ anansi repl
(+ 1 2)
3
(open-url session "https://example.org/")
#<<buffer> id: "b1" url: "https://example.org/" …>
```

Every form is **evaluated by the event loop**, not by the socket's thread: the
thread only reads and queues, and the loop evaluates on the session it owns, so
a form that changes a buffer, a tab or a frame cannot race the loop that writes
them.

A form is evaluated in a module holding `(anansi api)` and `session` -- and
whatever earlier forms defined -- so the REPL is a REPL and not an evaluator,
and two sessions never see each other's definitions.

`C-x C-e` is `eval-expression`: it opens a one-line prompt, evaluates the form
in the same module, and leaves both the form and its answer in the `*REPL*`
buffer, an internal page at `anansi:repl`.  `M-x repl` shows the buffer, which
works with the socket off.

The round trip is measured at p95 well under the 5 ms budget of the budgets of
the quality document, because the event loop's maintenance interval drops to one
millisecond while a REPL is open.

Two limits are known and not hidden: the socket is bound at start-up, so a reload
cannot move or close it, and a form that does not return holds the loop it runs on
-- which is the price of "the REPL never touches the UI thread" and the reason it
is opt-in.

## The editor client

The core can serve an editor client on a socket of its own, off by default:

```scheme
(anansi-config (client 'on))   ; or ANANSI_CLIENT=on for a run with no file
```

It binds `client.sock` beside the IPC socket in the runtime directory, mode
`0600`, and the launcher's token is published mode `0600` as `client.token`.
The client proves itself with a `client.hello` carrying that token and the
client protocol version (1, separate from the host/core socket's), and the core
answers `client.hello-ack`.  A wrong token or a wrong protocol version closes the
connection without an answer.

The protocol is a **projection** of what the chrome already renders, never an API
into the core (ADR-049, ADR-083):

- `client.state` answers the workspace and its tabs (with depth and lifecycle),
  the buffers, the focused frame's windows and rectangles, the mode line, the
  echo rows and the open prompt;
- `client.registry` answers every interactive command with its docstring, its
  argument names and interactive kinds, plus the current keymap's bindings and
  prefixes;
- `client.command` runs a command name through the same `call-interactively` a
  keypress reaches.

  A command that needs arguments is refused with kind `needs-arguments` unless
  the client passes them; an unknown name is `unknown-command`, a
  non-interactive command is `command-error`, and a method the core does not
  know is `unknown-method`.  Two commands exist for the client's precise
  switching: `tab-activate` takes a tab id and `buffer-activate` takes a buffer
  id, both reachable from `M-x` and over the wire (ADR-111);
- `client.search` ranks the visit tree, the bookmarks and the buffers with the
  prompt's orderless matcher and answers rows carrying their id, source, title,
  detail, annotation and URL.

Two projections are pushed back to a connected client after a change:
`client.state` and `client.registry`.  Each is **coalescible**: a client has one
pending slot per projection and a newer snapshot replaces an unwritten older
one, never queueing, so a client that stops reading loses intermediate states
and never delays the browser.

Answers to requests are reliable and are not coalesced.  The socket's threads
only read and write; every request is answered by the event loop that owns the
session.

### The Emacs client

The Emacs client lives in `editors/emacs/`: `anansi-client.el` is the transport
(discovery of the socket and token, the handshake, requests, the two projections
and the session state's text) and `anansi.el` adds the commands.  Add the
directory to `load-path` and require the package:

```elisp
(add-to-list 'load-path "/path/to/anansi/editors/emacs")
(require 'anansi)
(setq browse-url-browser-function #'anansi-browse-url)
```

`M-x anansi-session` connects if necessary, fetches `client.state`, and opens
`*anansi-session*`.  The session buffer mirrors the browser's mode line and echo
in its header line and lists the tabs, buffers and any open prompt; its rows are
propertized and actionable.  `RET` or a mouse click on a tab row runs
`tab-activate` with that tab's id, and on a buffer row runs `buffer-activate`.
The buffer's keys are:

- `n` / `p` run `anansi-next-tab` / `anansi-previous-tab`: switch to the next or
  previous tab.
- `t` runs `anansi-switch-tab`: complete over the tab tree and activate the
  chosen tab by id.
- `b` runs `anansi-switch-buffer`: complete over the session's buffers and focus
  the chosen one by id.
- `o` runs `anansi-open`: open a URL in the focused buffer.
- `m` runs `anansi-run-command`: complete over the live registry, annotated with
  keys and summaries, and prompt for its arguments.
- `d` runs `anansi-describe-command`: show one command's arguments, keys,
  docstring and interactive kinds in `*anansi-command*`.
- `s` runs `anansi-search`: search history, bookmarks and buffers through
  `client.search` and open the chosen row.
- `l` runs `anansi-insert-org-link`: insert an Org link to the focused page.
- `g` runs `anansi-session-refresh`: fetch the state again and redraw the
  buffer.
- `RET` runs `anansi-session-activate-at-point`: activate the tab or focus the
  buffer on this row.
- `q` runs `quit-window`: bury the session buffer.

`anansi-run-command` sends an argument of kind `number` as a JSON number, so
`tab-move` and `zoom` accept what the prompt read; a command that asks for an
`id` is given the id as text.  The client also has:

- `anansi-browse-url` (and `anansi-browse-url-new-window`), a `browse-url`
  backend that runs `open-url` or `tab-new` in the live session, so Emacs's own
  link and web-search commands can send URLs to anansi;
- `anansi-tabs-outline`, which writes the tab tree as an Org outline into
  `*anansi-tabs*`;
- `anansi-org-store-link`, registered with `org-store-link` so an Org capture
  can store the focused page's title and URL;
- `anansi-search-history` and `anansi-search-bookmarks`, which search one source;
- `anansi-disconnect` and `anansi-reconnect`, for the connection itself.

The transport treats JSON false as false (`:json-false` is non-nil in Elisp),
tracks each pending request by id so a hook that asks its own question while a
reply is being read cannot lose the outer answer, turns a missing socket, a
refused handshake or a wrong protocol into a sentence rather than a raw process
error, and reports a command refusal with the core's kind and sentence.
Interactive errors become a message; programmatic callers still get the named
condition.  Load the two files and use `M-x anansi-session`; `maak emacs`
byte-compiles them with warnings as errors and runs their ERT suite against an
in-Emacs protocol double, so it needs no core, browser or display.

Two non-goals, carried from ADR-049: the editor never renders the page (no
pixels, no page text and no second owner of the keyboard), and it reads the
core's files (bookmarks, history) only through `client.state` and
`client.search` -- the core stays the only writer.

## Jobs

Work that would block the loop -- a crawl, a link check, a history import -- is
a **supervised child process** the host owns.

The core asks with `job.start` (a kind, its arguments and a budget of seconds
and URLs), the host spawns the program its kind table names, and everything the
child says comes back coalesced as `job.progress` or once as `job.finished`.

The kind table is the whole answer to "what may a job be?" -- a request carries
a kind, never a command line -- and a kind this host does not have is refused by
name.

A job's end is one of four statuses: `exited` (clean), `failed` (a fault),
`cancelled` (somebody asked it to stop, and the reason names the signal) or
`budget` (its time or URL bound ran out, and the reason says which and how far
it got).

Only the last two need explaining, and they are separate because only `failed`
means something went wrong.

`M-x jobs` shows the `*Jobs*` buffer: every job this session watched, newest
first, with its kind, how far it got, and how it ended.  `M-x job-cancel` opens
a prompt over the running jobs and cancels the chosen one; the host signals the
child and waits for it to be gone before answering.

A form in the REPL starts one with
`(session-start-job! session "crawl" #:arguments '(("url" . "https://example.org/")))`.

## Downloads

A file a page offers is written by the engine, under a name and a directory the
**host** chooses.

The page proposes a name; the browser keeps its last component, rewrites the
characters a filesystem refuses, prefixes the Windows device names, strips
leading and trailing dots and spaces, and adds = (1)= rather than overwriting a
file it did not write.

The directory is `ANANSI_DOWNLOAD_DIR`, else `$XDG_DOWNLOAD_DIR`, else
`~/Downloads`, else a directory under the temporary directory.

Progress arrives coalesced as `download.progress` -- the bytes received, and the
total when the response gave a length -- and the end arrives once as
`download.finished`, with `completed`, `cancelled` or `failed` and the engine's
own sentence when there is one.

`M-x downloads` shows the `*Downloads*` buffer: every download the session
remembers, newest first, with its size, its path, and how it ended.

`M-x download-cancel` opens a prompt over the downloads still running and asks
the host to stop the chosen one; the end arrives as an event, so the prompt
closing is not the file stopping.

`M-x download-open` opens a prompt over the completed downloads and hands the
chosen file to the desktop's opener (`ANANSI_OPENER`, default `xdg-open`);
`M-x download-reveal` asks the opener for the file's directory instead.

A running, cancelled or failed download has no whole file, so the two commands
refuse it by name.

`download-open` also refuses an executable or installer file -- `exe`, `msi`,
`deb`, `rpm`, `appimage`, `dmg`, `pkg`, `sh`, `bat`, `cmd`, `ps1`, `jar`, `apk`,
`scr`, `com` and `vbs`, compared without case -- because opening one would run a
program the page chose.

The **Downloads** row says so, `download-reveal` still shows the file, and the
host enforces the same rule at the opener, so a client that skips the core
cannot start one either.

The rows are persisted in `$XDG_STATE_HOME/anansi/downloads.scm` (or
`$HOME/.local/state/anansi/downloads.scm`; `ANANSI_DOWNLOADS_FILE` names
another), newest first and capped at a hundred rows.  A completed, cancelled or
failed row is loaded at start, so `downloads`, `consult`, `download-open` and
`download-reveal` still see the files on disk after a restart.  A download that
was still running when the browser ended comes back failed with a sentence saying
it was interrupted, because no host is writing it; opening or revealing a
restored row sends the row's path beside its id, and a file that is gone is
refused by name.

One limit is known and not hidden: a Chromium cancellation is applied on the
engine's next download report -- the only object that can cancel a CEF download
is valid inside its callback, so a transfer that has stopped reporting takes its
cancel with its next report.

## Privacy: permissions and certificate exceptions

The core remembers two kinds of privacy decision for a person, both keyed by
origin: a permission answer (camera, microphone, geolocation, notifications,
clipboard read, fullscreen, pointer lock or downloads) and an expiring
certificate exception.

The origin is the canonical `scheme://host[:port]` of an http or https page, so
a path, query or fragment never makes a second decision.

`M-x permission-decision` asks for a kind on the focused page, then for allow or
deny with one of three durations: `once` (the next answer consumes it, and the
page asks again), `session` (until the core exits) or `always` (saved).

Only `always` decisions are written; a `once` or `session` answer is a fact
about the run.  `M-x permissions` lists what is remembered, sorted by origin and
kind, and `M-x permission-revoke` removes one answer.  Revoking is not denying:
the next request asks again.

`M-x certificate-exception-add` accepts the focused https page's certificate for
one day, seven days, thirty days or one year.  The exception is for that one
origin and expires; there is no wildcard and no global bypass.

An exception that has reached its expiry is over, and an expired entry is kept
so a list can say what expired.  `M-x certificate-exceptions` lists them and
`M-x certificate-exception-remove` removes one.  The add command refuses an http
page, and every permission command refuses a page with no http or https origin.

The file is `$XDG_STATE_HOME/anansi/privacy.scm`, else
`~/.local/state/anansi/privacy.scm`.  It is one s-expression with a version and
a SHA-256 digest of the privacy datum, written atomically with mode `0600`; a
hand edit or a torn file is refused by name, and a browser starts with an empty
store and one sentence in `*Messages*` rather than failing.

A session made with no file keeps its decisions in memory and touches no disk.

These commands are the engine-neutral policy, and the browser asks the core for
an answer when a page requests a permission.  The engine's permission handler
holds the page's callback and reports the request as `view.permission-request`
with the view, canonical origin and kind.

The core looks up that origin and kind in the privacy store; a remembered
`once`, `session` or `always` answer is sent back as `view.permission-decision`
and applied to the requesting view and origin without a prompt.

When nothing is remembered, the core opens a prompt naming the origin and kind,
with allow and deny rows for `once`, `session` and `always`.

Choosing a row stores the answer and sends the verdict to the page; closing or
replacing the prompt without choosing sends a denial so the page's waiting
callback is never left hanging.

A decision made with =M-x permission-decision= is likewise offered to the
focused view's engine after it is stored, so the record is never lost even when
no request is waiting.

Both real engines report page requests this way.

Chromium since `v1.1.7` (M6-01c) installs a CEF `PermissionHandler`: an ordinary
prompt or a media request holds CEF's callback, sends one
`view.permission-request` per kind (a combined camera/microphone prompt is
answered only when every kind has a verdict, and a deny wins), and applies the
core's `view.permission-decision` to the matching pending request.

Chromium's own content setting for the origin is reset before the next visit or
reload, so later visits consult the core's store instead of silently reusing the
browser profile's answer; the `m6_01` real-browser check denies and then grants
geolocation on the same origin, and the host's `cef_permission` check proves a
stored denial answers two visits without a prompt.

WebKit has had the same route since `v0.44.0`: a page's `permission-request`
queues a `WebKitPermissionRequest` and `apply_permission` resolves it —
including a decision stored before the request arrived — so =M-x
permission-decision= reaches a real WebKit page (the probe proves both answers
on two local origins: denying the microphone makes a `getUserMedia` page reject
with `NotAllowedError`, and allowing it lets the request past the permission
step, where it may then fail for missing hardware).

The record lives in the privacy file above, so a decision survives a restart and
is shared by every engine and view.

The blocklist mode's rules reach the policy bundle and its prompt lists the
configured patterns; the adblock mode's compiled block, allow and CSS rules reach
the same bundle, and its prompt lists the configured filter files and what they
compiled; the core sends that decoded bundle to the host after the handshake,
and again when a config reload, mode change or focus move changes the request
or content rules.

The host applies the request rules to open, new and resumed views before their
first navigation, and the content rules after a document finishes.  Storage
clearing and download safety are documented below, with the password backend and
the proxy contexts.

## Passwords: fill, save and list

A login belongs to the canonical origin of the page, the same `scheme://host`
key permissions use.  The shipped backend is `pass`, with one entry per login at
`web/SCHEME/HOST[:PORT]/USERNAME`.

Nothing in the core resolves the password-store directory: install `pass` and
configure it as you already do, and anansi reads and writes the same entries you
can read with `pass show web/SCHEME/HOST[:PORT]/USERNAME`.  A secret is written
to `pass insert` on standard input; only the entry path is an argument.

A KeePassXC database is the second backend.  Set
`(anansi! 'keepassxc-database "/home/you/passwords.kdbx")` to select it; an
empty path keeps `pass`.

The adapter uses `keepassxc-cli` and the same `web/SCHEME/HOST[:PORT]/USERNAME`
group, so a login saved in one backend has the same origin key in the other; a
new origin's group path is made with `keepassxc-cli mkdir` before the entry is
added.

The database password is the first line printed by the executable named in
`keepassxc-password-command`; the command runs with no shell and no arguments,
so wrap `secret-tool`, `gpg`, `pass` or another unlock tool in a script.

An optional key file is `keepassxc-key-file`; a database with no password and no
key file is opened with `--no-password`.  The database password and the entry
secret go to standard input, never to an argument list.

`keepassxc-cli` must be installed; a missing executable, a locked database and a
missing entry are named refusals.  The adapter does not use the KeePassXC
browser daemon, so KeePassXC does not need to be running; it also does not read
TOTP codes or attachments.

1Password is the third backend.  Set
`(anansi! 'onepassword-vault "Private")` to select it; a non-empty vault
selects the adapter, and a KeePassXC database set at the same time still wins.
An empty vault keeps the default backend.

The adapter uses the 1Password CLI, `op`, with the same canonical origin key: a
login is a Login item whose website URL matches the page's origin.  Listing
shows every user name saved for that origin; saving updates the item with the
same origin and user name, or creates a new one.  The item ID is the entry name
in the password prompt.

`op` handles sign-in itself -- the 1Password desktop app integration, a service
account token in the environment or an existing `op signin` session -- so
anansi does not read or store a 1Password account password.  The adapter lists
login items with `op item list`, reads each with `op item get`, creates a new
Login item when no item matches the origin and user name, and edits the
matching item otherwise.

The username and password travel in an item JSON template on standard input,
never in an argument list.  A new item's title is `ORIGIN (USERNAME)` and its
website is the canonical origin.  A save for the same origin and user name
updates that item and preserves its other fields.  Because the CLI's item JSON
template edit path does not support passkeys, editing an item that has a
passkey can replace it.

A missing `op` executable, a locked or signed-out CLI and malformed JSON are
named refusals; a login item without a usable password is skipped.

`M-x password-fill` fills the focused page.  With one saved login it fills it at
once; with several it opens a prompt over their user names.  `M-x password-save`
reads the user name and password from the page's form and saves them through the
backend.

`M-x password-list` lists the saved logins for the page: the user name, the
origin and the backend's entry name, never the secret.  A page with no username
and password pair is refused by name, and fill never submits the form -- you
decide when to sign in.

The model and the `pass` adapter are in the public API, so a mode can test a
backend without a page: a backend is a name, a list procedure and a save
procedure, and a session made with no backend refuses the commands by name.

A locked store, a missing `pass` executable and a malformed entry are refusals
with a sentence, not a crash.

Two limits are known.  The page scripts run through the host's `evaluate`
command, so an engine adapter without that command cannot fill or save.  CEF has
`evaluate`, and M6-01 proved a packaged content script by running the host's own
`find.js` in a real page, but a password fill in CEF has not been exercised.

And the selector is conservative -- the standard autocomplete tokens, an email
input and the common name or id hints -- so a page that names its fields in
another way answers `no-login-form` rather than filling a field that is not a
login.

## Proxy contexts: Tor and direct

A page can take a network route of its own.  `M-x proxy-tor` routes the focused
buffer through Tor at `127.0.0.1:9050`, where a Tor daemon listens by default;
`M-x proxy-direct` returns it to the engine's own connection; and =M-x
proxy-state= says which route is in force.

The context belongs to the buffer, so every pane showing it is told, and a new
view (a split, or a new engine after `M-x switch-engine`) receives the route
before its first navigation.  A refused context leaves the buffer on the route
it had: a page is never quietly loaded directly after you asked for Tor.

The model is in the public API.  A context is `direct`, `http`, `https`,
`socks5` or `tor`, with a bare host and a whole port; `proxy-tor-context` can
name another endpoint (a Tor Browser's `9150`, or a daemon on another machine)
without a second kind.

Tor is sent to the engine as a SOCKS5 endpoint: the engine does not need to know
why the proxy is there.

The engine decides whether it can give one view its own request context.  The
mock engine can, and the conformance suite checks both answers: an engine that
claims `proxy` accepts the context, and one that does not refuses with `proxy`
named.

The Chromium adapter gives each view its own request context and sets that
context's proxy preference, so `M-x proxy-tor` routes only the views that asked
for it.

A real Chromium test drives a view through a local SOCKS5 server and requires
the page to arrive from it; the adapter does not fall back to a direct route.

`maak tor-exit` loads `https://check.torproject.org/api/ip` through
`127.0.0.1:9050` and requires `"IsTor":true`.  It was checked against a
temporary Tor 0.4.8 daemon: the endpoint answered `"IsTor":true` through the
exit.

With nothing listening there the task prints a named skip and exits 0, so a
green line from a run without a daemon does not mean an exit was checked.  The
commands do not configure Tor, do not start it, and do not claim that DNS is
resolved remotely: run a daemon you trust and verify its exit yourself.

## Clearing a site's data

`M-x clear-storage` removes the focused page's cookies, local storage, Cache
Storage entries and service-worker registrations.  It names one origin -- the
canonical `scheme://host[:port]` of the page -- so a clear never reaches another
site, and it names each store it removed with its count.

An empty store is reported as "cleared nothing", not as a failure.  An internal
page has no origin, and a window with no view has no engine, so both refuse by
name.

The engine owns the data.  Chromium clears through the view's request context
and the page: the cookie manager for cookies, and a page script for local
storage, Cache Storage and service workers.  The `cache` count is Cache Storage,
the per-origin store a page can enumerate and delete.

Chromium has no per-origin HTTP cache: the profile has one HTTP cache for every
site, so clearing it would reach sites the command did not name, and this clear
leaves it alone.

A real Chromium test seeds two cookies, two local-storage keys, one Cache
Storage entry and one service worker, clears them and reads =2 cookies, 2
local-storage keys, 1 cache entries and 1 workers=; the page then has no local
storage and no cookie, and a second clear is empty.

Cookies are deleted by name as well as URL, because CEF's URL-only delete
removes host cookies but not domain cookies.  The mock engine can also clear a
view and answer the four counts.

To remove every site's HTTP cache as well, quit anansi and delete its whole
Chromium profile at `ANANSI_CACHE_DIR/chromium` (`/tmp/anansi-cef/chromium` by
default); that clears every site and signs you out everywhere.  The command does
not ask for confirmation: it is explicit, and it signs you out of the site.

History, bookmarks and saved passwords are not touched.

## Saving a page as a PDF or a screenshot

`M-x save-page` asks for one destination path and saves the focused page.  The
suffix chooses the writer: `.pdf` prints the page with the engine's PDF writer,
and `.bmp` saves the next painted frame as a 24-bit bitmap.

Any other suffix is refused before the engine is asked, because a file whose
name promises a format it does not hold is worse than no file.  The host writes
the file; the core never resolves the path or opens it.

Chromium performs both writes in a real page.  The PDF starts with `%PDF-`, and
the BMP has the view's size and more than one colour, so a blank frame is not
reported as a screenshot.  The scripted double has no page to save and refuses
by name.

A window with no page view refuses before it opens the path prompt.

On WebKit both writers work since `v0.45.0`: the BMP comes from the snapshot and
the PDF from `WebKitPrintOperation::print()` driven to GTK's "Print to File"
backend, with the settings naming the printer, the `pdf` format and a `file://`
output URI so no dialog opens (ADR-066).

The probe requires the printed file to begin with `%PDF-`, and
`print/PDF/screenshot` is `yes` in the engine capability matrix's WebKit column.

## Inspector and accessibility tree

`M-x devtools` asks the focused page's engine for an inspector, and
`M-x accessibility-tree` asks it for the page's accessibility tree (reported as
its size, because the tree is the page's and the core does not re-render it).

![M-x devtools: CEF's own DevTools window, opened for the focused page.](../resources/docs/devtools.gif)

*`M-x devtools`: CEF's own DevTools window, opened for the focused page.*

On WebKit the inspector works since `v0.44.0`: the adapter enables WebKit's
developer extras and `open_devtools` calls `WebKitWebInspector::show()`, which
needs WebKit to create an inspector view — the probe's check "the Web Inspector
opens and creates an inspector view" is the evidence behind the row's `yes`.

The page's accessibility tree works on WebKit since `v0.46.0`: WebKitGTK's
public API has no accessibility call, so the adapter reads the tree from the
session's AT-SPI bus, where WebKit publishes the page for screen readers;
off-screen it finds the view's window by name and in the windowed shape the
view's pane wrapper carries the same per-view name (ADR-067, ADR-080).

The probe's check "a page's accessibility tree carries the heading, the link and
the button" and the native session's two-pane check in
`host/crates/chrome/tests/native_engine.rs` are the evidence behind that row's
`yes`.

A session with no accessibility bus gets a sentence saying so rather than an
empty tree.

On Chromium the page's accessibility tree works since `v1.1.8`: the adapter
installs CEF's accessibility handler on each view's render handler and applies
Chromium's windowless AX tree updates to a per-view tree, with the export naming
`cef-ax` as its source (ADR-081).

The `m7_03` real-browser check loads a page with a heading, a link and a button
and requires each by role and name, the export not truncated, and a second
page's tree to replace the first's; the `cef_capture` host check requires
`view.command accessibility-tree` to carry the page's heading.

Chromium's devtools works since `v1.1.11`: `open_devtools` calls CEF's
`CefBrowserHost::ShowDevTools` for the view's browser and pumps CEF's external
message loop until `HasDevTools` reports the window, which is a native DevTools
window whose target is the page (ADR-086).

The probe requires the opened DevTools handle and `cef_capture` opens DevTools
through `view.command devtools` and requires the empty successful answer; the
engine capability matrix's devtools row is `yes` on both engines.

An engine that does not answer a capability gets `capability-missing` with the
capability's name as the reason in the echo area, never a silent no-op.  That
refusal is the documented behavior and not a missing command.

The engine capability matrix asks a row to be implemented or to fail with a
reason and a test, and both commands have one at the host and in the core's
suite.  A key that did nothing would leave a person unsure the key arrived.

When an adapter arrives the command keeps its name and starts answering with the
inspector or the tree — which is what happened to `M-x devtools` on WebKit in
`v0.44.0` and on Chromium in `v1.1.11`, and to `M-x accessibility-tree` on
Chromium in `v1.1.8`.

`M-x page-tree` is the other tree and it is the core's: it writes the browser's
own pages -- tabs, their children, each pane and its buffer -- to the page tree
file (see *Accessibility).  The engine's accessibility tree is the page's
content; the page tree is which pages are open.

## Environment variables

The launcher sets these for its children; you can override them from your shell.
An environment variable is a fallback for a run with no configuration file, so an
explicit row wins.

| Variable | Meaning | Default |
| --- | --- | --- |
| `ANANSI_CONFIG` | configuration file when `--config` is absent | the platform path above |
| `ANANSI_CONFIG_DIR` | configuration directory whose `modes/` child holds user mode files when no file names its own directory; moves the default configuration directory too | the file's directory, else the platform configuration directory |
| `ANANSI_ENGINE` | the engine the host drives: `chromium`, `webkit`, `servo` (experimental, ADR-082) or `mock`; also the engine `maak browse` and `maak window` run (an unknown name is refused by name) | `chromium` |
| `ANANSI_OPEN_URL` | the page the core opens once it is connected | unset: no page |
| `ANANSI_CEF` | cache root holding the pinned CEF distribution | unset: `~/.cache/anansi/cef`, else no Chromium |
| `ANANSI_CACHE_DIR` | where the browser profile and cache live (Chromium's profile, or WebKit's data directory when its per-view session is not ephemeral) | a temp directory |
| `ANANSI_GUILE` | interpreter that runs the core | `guile` |
| `ANANSI_CORE_DIR` | the core's load path | `core` |
| `ANANSI_HOST` | the host binary | the one beside the launcher |
| `ANANSI_RUNTIME_DIR` | directory for the socket, created 0700 | `$XDG_RUNTIME_DIR/anansi`, else a temp dir |
| `ANANSI_IPC_SOCKET`, `ANANSI_IPC_TOKEN` | the socket and the handshake token | set by the launcher |
| `ANANSI_URL` | the page `maak browse` or `maak window` visits | Hacker News |
| `ANANSI_WINDOW` | `1` opens the browser window; the session waits for it to close | unset: no window |
| `ANANSI_TAB_UNLOAD_IDLE` | seconds a hidden tab stays live before the idle policy unloads it; `off` disables | `1800` |
| `ANANSI_KEYS` | the key scheme when the file is silent | `emacs` |
| `ANANSI_REPL` | `on` opens the REPL socket, `off` does not | `off` |
| `ANANSI_CLIENT` | `on` opens the editor client socket, `off` does not | `off` |
| `ANANSI_CLIENT_SOCKET`, `ANANSI_CLIENT_TOKEN` | the client socket and the token its handshake compares | set by the launcher |
| `ANANSI_DOWNLOAD_DIR` | where a download is written | `$XDG_DOWNLOAD_DIR`, else `~/Downloads` |
| `ANANSI_DOWNLOADS_FILE` | the downloads file the core reads and writes | `$XDG_STATE_HOME/anansi/downloads.scm`, else `$HOME/.local/state/anansi/downloads.scm` |
| `ANANSI_FETCH_LIST_SOURCES`, `ANANSI_FETCH_LIST_TIMEOUT`, `ANANSI_FETCH_LIST_MAX_BYTES` | the newline-separated source rows and the two bounds a `fetch-list` job child reads | set by the launcher |
| `ANANSI_OPENER` | the program `download-open` and `download-reveal` run | `xdg-open` |

# What the messages mean

- `listening on …` — the host bound its socket.  It is mode 0600 in a directory
  the launcher created.
- `core connected (anansi-core …)` — the handshake succeeded: protocol version,
  peer name and version.  The handshake token itself is never printed.
- `engine chromium attached` — the host drives a real browser.  =engine webkit
  attached= means the WebKit adapter (WebKitGTK 6.0) is driving it.  =engine mock
  attached= means the scripted double, which renders nothing and reports
  everything.
- `no engine to attach: …` — the sentence says what is missing: the feature, the
  distribution, or the sandbox.
- `view.create v1 attached` — a view exists; `v1` is the handle the core uses.
- `view.load-changed` / `view.url-changed` / `view.title-changed` — what the engine
  reported, as the protocol carries it.
- `presented frame N of v1 at WIDTHxHEIGHT` — the display backend accepted a
  frame.
- `mode-line b1 [title] url state engine` — what the core makes of all of it.
- `the pinned distribution is in PATH` — `maak cef-fetch` left a CEF runtime
  there.  The line under it is the `export` that names it, so it can be copied
  into a shell instead of guessed at.

# Troubleshooting

## "The system library `gtk4` required by crate `gdk4-sys` was not found"

The window, and the `anansi-chrome` crate every workspace build compiles, are
GTK 4 through `gtk4-rs` with its `v4_18` feature.  That needs GTK 4.18 or newer
**and** its development files: `pkg-config` has to find `gtk4.pc`, and answer 4.18
or higher.

```shell
pkg-config --modversion gtk4      # 4.18 or newer, or the build cannot start
```

A GTK **runtime** library alone is not enough — `gtk4.pc` is what the build reads —
and 4.16 is too old whatever is installed beside it.  Package names: `gtk4-devel`
on Void and Fedora, `libgtk-4-dev` on Debian and Ubuntu, `gtk4` on Arch,
`gtk4.0-dev` on Alpine.

Nothing here needs a display: the crate compiles off-screen, and every CEF task
drives its browser windowless.

But almost every task builds it, because `maak demo` starts the window's binary
beside the host even when no window opens, and `maak build`, `maak ci`,
`maak browse` and `maak window` compile the whole workspace.

So on a machine without the headers the failure is not "the window does not
open", it is `maak demo` refusing at its first command — the check below is the
first thing to run on a fresh checkout.

The exceptions are the CEF ones: `maak cef`, `maak cef-stop` and
`maak conformance-chromium` build the host and the adapter, which are GTK-free, so
a machine can prove the engine while this is still missing.

## "no code for module (json)"

The `guile` on `PATH` is not the one with `guile-json`.  Use the Guix shell, or
`export ANANSI_GUILE`/usr/bin/guile= (or whichever interpreter answers
`guile -c '(use-modules (json))'`).

## "the Chromium adapter is not compiled into this build"

You are running a host built without `--features cef-runtime`.  The `maak` tasks
`cef` and `browse` build it for you; a plain `cargo build` does not, on purpose,
so that the gate never needs a browser.

## WebKit is absent from `--engines`, or the WebKit task refuses

Two different facts, and the report names which one.

If this binary was built without the `webkit-runtime` feature, WebKit is absent
with a sentence naming that feature: run `maak webkit`, `maak webkit-probe`,
`maak conformance-webkit`, `maak bench-webkit` or `maak bench-webkit-native`,
which build with it (a plain `cargo build` does not, on purpose, so that the
gate never needs WebKitGTK).

If the feature is on and the library could not be used, the sentence is the
library's own — check the development files:

```shell
pkg-config --modversion webkitgtk-6.0   # required to build the adapter
```

Package names are in **WebKit** in the install section above.  A machine whose
sandbox cannot run gets WebKit reported unavailable rather than a weakened
browser, because `WEBKIT_DISABLE_SANDBOX` is never set.

`anansi --doctor` has a `webkit` object that answers the same two facts --
`adapter`, and `version` or `reason` -- and the `version` it prints is the
WebKitGTK the linked library reports, not a pin.

## `ANANSI_ENGINE` names an engine the task does not know

`maak browse` and `maak window` take the engine from `ANANSI_ENGINE`, which
defaults to `chromium`; `webkit` is the other name they accept.  Any other name
is refused by name before anything starts.

`maak webkit` is unchanged and always drives WebKit (`ANANSI_ENGINE=webkit`),
the WebKit path needs `webkitgtk-6.0.pc` on pkg-config's path, and the Chromium
path still needs `ANANSI_CEF` or the standard cache.

## "no CEF distribution is named"

Nothing points at a distribution: `ANANSI_CEF` and `CEF_PATH` are unset and the
standard cache is not there.  Run `maak cef-fetch`, or set `ANANSI_CEF` to a
directory you own — the next `cef-runtime` build fetches into it, so the first
one needs the network.

A machine that fetched and then moved the directory gets this message until it
names the new one; `maak cef-fetch` says where it put things.

## The host dies with "Zygote could not fork"

The engine's child processes could not start.  Check `ANANSI_CACHE_DIR` points
at a real directory with space (a full `tmpfs` is enough to fail this way), and
that user namespaces are enabled — the sandbox is never disabled to work around
it.

On a machine where the sandbox cannot run, the adapter reports Chromium
unavailable rather than weakening it.

## "the sandbox is never disabled"

That is not an error message; it is a rule.  If a build or a run needs
`--no-sandbox` to start -- or `WEBKIT_DISABLE_SANDBOX` for the WebKit adapter -- it
is not going to start here, and `--doctor` will say so with a reason (M0-09).

## The demo says the old version, or a stale string appears anywhere

Guile keeps compiled `.go` files in `~/.cache/guile/ccache/` and does not track
dependencies between modules, so a module compiled before an edit can keep an
inlined copy of a constant from another module.  The symptom is a value the
source no longer contains (a version, a default).

Clear the checkout's cache entry:

```shell
rm -rf ~/.cache/guile/ccache/*/$(pwd)/core
```

The packaged browser ships compiled modules and runs with auto-compilation off
(the Scheme playbook of [the core](core.md)), so this only affects a checkout
read from source.

The client endpoint's handshake and its spec both resolve the version at run
time for this reason, so a bare version bump no longer trips on it; a stale
string anywhere else is still cleared by the command above.

## Everything else

Run `maak ci` first: it is the same gate the maintainers run, and its first
failing step names what is wrong.  If the gate is green and something still
confuses you, that is a documentation bug — please report it.
