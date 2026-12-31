# ADR-108 — the Flatpak is a manifest that builds the browser into the GNOME runtime

- Status: accepted
- Date: 2026-12-31
- Milestone: M8-08 (#44), the Flatpak distribution channel
- Related: ADR-102 (the distribution recipes are Debian and Void),
  ADR-097 (a checkout installs the recipes' layout without a package manager),
  ADR-088 (the pinned CEF runtime is a package), ADR-041 (the CEF distribution),
  ADR-026 (the release ritual)

## Context

ADR-102 gave the tree two distribution recipes — `packaging/debian/anansi` and
`packaging/void/anansi/template` — and named a Flatpak manifest among the
formats that did not exist.  Its Alternatives section turned one down *first*
for two reasons: a Flatpak needs a runtime and network to build, and it wraps
the program in a sandbox rather than installing the distribution layout into
`/usr`.

Both reasons are true and neither is a reason to have no Flatpak.  They are what
a Flatpak *is*: a hermetic-ish build against a runtime that carries the toolkit
and the engine, delivered as one sandboxed app that a person installs with one
command and runs from their desktop's launcher.  For a browser whose pitch is
"a real engine, and a Lisp machine you can edit", the sandbox is a feature: the
user's config directory is a directory they can edit, not a page they click.

What a Flatpak changes about the recipe is what has to be decided, and that is
this record: which runtime, which engine, what the sandbox grants, where the
version lives, how it is built and smoked on a machine that has no
`flatpak-builder`, and what is deliberately not done.

## Decision

**`packaging/flatpak/org.jointhefreeworld.anansi.yml` is the recipe, its app id
is `org.jointhefreeworld.anansi`, and `maak flatpak-package` builds, smokes and
bundles it.**

- **The runtime is the GNOME 51 Platform, and the engine is WebKitGTK 6.0.**
  `org.gnome.Platform//51` carries GTK 4.18+ and
  `libwebkitgtk-6.0.so.4`, so the Flatpak compiles
  `anansi-host/webkit-runtime` in and links the runtime's own engine rather than
  bundling one.  Chromium is not in the Flatpak: it needs the pinned CEF
  distribution (ADR-041, ADR-088), which is a package of its own and 3.5 GB, and
  a sandbox that carries a Chromium runtime inside another sandbox is a second
  browser stack no distribution recipe here builds.  `anansi --engines` inside
  the Flatpak therefore answers WebKitGTK available and names Chromium's reason,
  which is the same thing the Debian and Void packages answer.

- **The build is three modules before the workspace**, because the GNOME runtime
  carries none of them: `bdw-gc` 8.2.12 (Guile 3.0 does not bundle a collector
  and Void ships this same version), `guile` 3.0.11 and `guile-json` 4.8.0, each
  from its upstream tarball with the sha256 that tarball has.  The Rust toolchain
  is the `org.freedesktop.Sdk.Extension.rust-stable` SDK extension (1.100.1 on
  the freedesktop 26.08 base GNOME 51 is built on), which is what a GNOME +
  Rust manifest names in `sdk-extensions`.

- **The `anansi` module builds the checkout and installs it through
  `scripts/install.scm`**, exactly as Debian, Void, Guix, Nix and `maak install`
  do: `cargo build --release --locked --features anansi-host/webkit-runtime`,
  then `guile scripts/install.scm --prefix=/app --build-dir=target/release
  --guile=/app/bin/guile --guild=/app/bin/guild --no-cef`.  One layout, one
  install script, one compiled core cache — the Flatpak is one more caller of
  the script rather than one more copy of the layout.  Its source is a `dir`
  source over the checkout at `../..` (skipping `.git`, `target`, `reports` and
  `website/dist`), which is what makes the recipe build the commit the task is
  run on, tag or no tag.  The module asks for `--share=network` in its
  `build-args`, because a flatpak-builder build sandbox has no network and
  `cargo build` fetches the workspace's crates from crates.io: it is the one
  deliberate non-hermetic step in the recipe, and the reason the Flathub gap
  below is a gap rather than a formality.

- **The app id is `org.jointhefreeworld.anansi`** — the project's website's
  domain, which is what a Flatpak id has to be — and the desktop entry, the icon
  and the AppStream metadata are named after it, because Flatpak looks for all
  three by app id.  `resources/anansi.desktop` stays the single desktop entry:
  a small `anansi-appdata` module renames it and rewrites its `Icon=` key to the
  renamed icon.  `packaging/flatpak/org.jointhefreeworld.anansi.metainfo.xml` is
  the AppStream metadata under that id, the sibling of
  `resources/anansi.metainfo.xml` that the distribution packages install, with
  the `<releases>` entry AppStream validation asks for, the `<developer>` an
  AppStream 1.0 file carries, and the site's own screenshots.

- **The version lives in the Flatpak metadata's `<release version="...">`**, and
  `maak release-check` reads it beside Cargo.toml, the core, `guix.scm`,
  `default.nix`, the Debian changelog, the Void template and the release notes.
  It is a copy AppStream requires anyway — a catalogue shows the newest release
  the metadata lists — so a bump that forgets it is refused before a tag exists,
  for the reason the Debian changelog and the Void template are read.

- **The sandbox grants the network, a display socket, audio, the GPU and the
  download directory, and nothing else**: `--share=network`, `--share=ipc`,
  `--socket=wayland`, `--socket=fallback-x11`, `--socket=pulseaudio`,
  `--device=dri`, `--filesystem=xdg-download`.  No home directory, no host
  binaries, no session bus name.  The configuration, history, bookmarks and
  session live in the sandbox's own
  `~/.var/app/org.jointhefreeworld.anansi/config/anansi` and `.../data/anansi`,
  which the user can edit from outside — the core still reloads from source, and
  user modes still load from that directory's `modes/`.

- **`maak flatpak-package` builds it, smokes it and writes the bundle.**  The
  build runs `flatpak-builder --force-clean --default-branch=stable --repo=...
  --state-dir=...` with the log in `reports/packaging/flatpak/build.log`.  The
  branch is `stable`, the ref a Flatpak is installed under; the state directory,
  flatpak-builder's own cache, sits in `reports/packaging/flatpak-state` outside
  the directory each run wipes, so Guile is rebuilt when its tarball changes and
  restored in seconds when it has not.  The smoke is the four questions
  the other package tasks ask, put to the built app tree through
  `flatpak build --runtime` — the app at `/app`, the GNOME platform runtime the
  app declares, no network, no home directory and no display:
  `anansi --version` and `anansi-host --version` naming the tree's version,
  `anansi --doctor`, and `anansi --engines` reporting WebKitGTK available — plus
  one existence question per layout entry, under the app-id names, and one
  absence question: the distribution packages' `anansi.metainfo.xml` must not sit
  beside the app id's metadata, because one app tree describes one AppStream
  component.  Nothing is installed into the user's Flatpak installation to smoke
  it.  The task then writes
  `reports/packaging/flatpak/anansi-<version>.flatpak`, which any machine
  installs with `flatpak install --user`.

- **A machine with no `flatpak-builder` is not a machine that cannot build the
  Flatpak.**  The task uses `flatpak-builder` on PATH when it is there and
  Flathub's `org.flatpak.Builder` app (`flatpak run --filesystem=host
  org.flatpak.Builder --disable-rofiles-fuse`) when it is not — the flag is what
  a sandboxed builder needs, because it cannot mount the read-only FUSE view of
  `/app` it would otherwise build against.  A machine with neither builder and
  no `flatpak` gets a named skip, so the packaging CI job stays green where the
  tooling is absent, as it does for the Debian, Void, Guix and Nix tasks.  The
  CI packaging job runs `maak-flatpak-package` beside the other four.

**What is deliberately absent, named rather than implied.**

- **No Flathub submission, and no `generated-sources.json`.**  The `anansi`
  module fetches the crates from crates.io at build time, and its source is the
  checkout, so the manifest is a build-from-this-repository recipe and not the
  shape a Flathub build service accepts (that service has no network, and it
  builds published archives).  A Flathub submission would add a
  `generated-sources.json` for the workspace's 800-odd crates and swap the one
  `dir` source for the tagged release archive and its sha256; nothing else in
  the recipe changes, and the smoke task would stay the same.
- **No Chromium and no CEF** in the Flatpak, for the reason above.
- **The password backends that shell out to host CLI programs** (`keepassxc-cli`,
  `op`) do not find them inside the sandbox.  A user who wants them grants
  `--talk-name=org.freedesktop.Flatpak` (Flatseal does it) and names
  `flatpak-spawn --host` in the adapter's program; the manual says so.
- **The bundle is not attached to the GitHub release.**  `maak release-publish`
  pushes the tag and the notes, as it did before; the bundle is a product of
  `maak flatpak-package` and is not published anywhere by this tree.

## Alternatives

- **Bundle WebKitGTK or Chromium in the Flatpak.**  WebKitGTK is a
  multi-hour build of a browser engine and the GNOME runtime already ships it;
  Chromium through CEF is 3.5 GB of pinned distribution that ADR-088 packages
  for the store recipes.  Linking the runtime's engine is the whole reason to
  pick the GNOME runtime.
- **Build Guile from the host's package instead of from a tarball.**  A Flatpak
  may not read the host's `/usr`; the interpreter the core runs in has to be in
  `/app`.  Guile 3 is two tarballs and one dependency (bdw-gc) — cheap next to
  the alternative, which is no core at all.
- **Name the Flatpak `anansi`.**  Flatpak app ids are D-Bus names and need a
  dotted, controlled domain; `anansi.desktop` is the AppStream component id the
  distribution packages use, not a name a sandbox can carry.
- **Give the Flatpak the home directory so the config is the user's.**  That
  would put the whole home inside a browser's sandbox to save a `cp`.  The
  sandbox's `~/.var/app/...` directory is the config, the manual says where it
  is, and a user who wants their host config copies it in.
- **Add a second install path for the Flatpak.**  A small `install-flatpak.sh`
  or a second layout would drift from `scripts/install.scm` on the first change.
  The manifest calls the script the other four recipes call.

## Update (v1.1.39): the recipe needs no `maak`

`maak flatpak-package` was the only way this record described building the
Flatpak, and that made the tree's own task runner look like a prerequisite for
building the browser — it is not one.  The manifest's `anansi` module runs
`cargo build` and `guile scripts/install.scm`, and nothing else it names is
`maak`'s: `flatpak-builder --user --install --force-clean` builds and installs
the app from a clone, and Flathub's `org.flatpak.Builder` app does the same
where `flatpak-builder` is not installed (with `--disable-rofiles-fuse`, and
from the clone's directory, because a sandbox cannot see `/tmp`).  `maak
flatpak-package` stays what it was — the task that also smokes the app and
writes the bundle — and the README and the manual now lead with the two-command
route and name the task as the convenience.

The same correction applies to the local install: `cargo build --release
--locked --features anansi-host/webkit-runtime` followed by `guile
scripts/install.scm --prefix ... --build-dir target/release --guile ...` is the
whole of `maak install` — it is, word for word, what the manifest's `anansi`
module runs.  The Flatpak path was walked from a clean clone through
`org.flatpak.Builder` with no `maak` involved; the two local commands are the
ones every build of this release ran inside that module.  The manual's toolchain
section now also names the one build-time prerequisite that was implied rather
than stated: Guile 3's development files, because the host links `libguile`
through `pkg-config` (`host/crates/guile-safe`).
