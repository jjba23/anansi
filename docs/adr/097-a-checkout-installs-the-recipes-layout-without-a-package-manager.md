# ADR-097 — a checkout installs the recipes' layout without a package manager

- Status: accepted
- Date: 2026-12-28
- Milestone: M8-01 (packaging), the local install path
- Related: ADR-026 (the release ritual), ADR-041 (the CEF distribution),
  ADR-043 (the window is a process), ADR-088 (the pinned CEF runtime is a
  package)

## Context

`guix.scm` and `default.nix` install the same tree into a store, and
`maak guix-package` / `maak nix-package` smoke it.

A person with Rust, Guile and GTK 4.18 and neither package manager still had to
read those recipes and copy the layout by hand, and a change to the layout could
drift without any gate failing on a machine that has neither `guix` nor `nix`.

The layout is more than three files: the two binaries the launcher starts
(ADR-043), the Guile core and the configuration vocabulary on Guile's site path,
the pinned siblings record, the desktop entry, the icon, the AppStream metadata
and the documents.

A local install also has one thing a store install gets from its packager: a
wrapped launcher whose interpreter and load paths are right, and CEF's resources
beside the binaries without copying a gigabyte of them.

## Decision

**One install layout, written by `scripts/install.scm`, exposed as `maak
install`, and checked on every gate run by `maak install-smoke`.**

The script writes the same tree the recipes write:

```
bin/anansi                       the wrapped launcher (`anansi.real' beside it)
bin/anansi-host anansi-window    wrappers around the `.real' binaries
share/guile/site/3.0/anansi/     the core, as `(anansi ...)' modules
share/guile/site/3.0/config/     the configuration vocabulary
share/guile/site/3.0/siblings/   the pinned siblings record
lib/guile/3.0/site-ccache/       the core compiled ahead of time
share/applications/anansi.desktop
share/icons/hicolor/256x256/apps/anansi.png
share/metainfo/anansi.metainfo.xml
share/doc/anansi/README.md, LICENSE, manual.md
bin/<CEF resource names>         links into the CEF distribution, when found
```

- **The prefix** is absolute, `$ANANSI_PREFIX` or `--prefix`, defaulting to
  `$HOME/.local`; the wrapper names the prefix's core, the chosen Guile and the
  two load paths, and sets `ANANSI_CEF` and `LD_LIBRARY_PATH` when CEF resources
  were linked.
- **The interpreter** has to load `(json)`; the script asks that question once
  and refuses with a sentence naming the interpreter when it cannot.
- **The siblings are wrapped too.**

  The recipes' store builds patch a RUNPATH, so their `anansi-host` and
  `anansi-window` run directly; a local binary has no such RUNPATH, so the
  script installs `.real` binaries and two tiny wrappers that export the CEF
  directory on `LD_LIBRARY_PATH` and `exec` the real program.

  The `exec` keeps the process id the launcher supervises.
- **The core is compiled ahead of time** through `scripts/compile-core.sh` (the
  rule the recipes share) unless `--no-compile` is passed; the wrapper points
  `GUILE_LOAD_COMPILED_PATH` at the cache.
- **CEF is discovered, not required.**  `ANANSI_CEF`, then `CEF_PATH`, then
  `~/.cache/anansi/cef`; its resources are symlinked beside the binaries (as the
  recipes link into the store), never copied.

  `--no-cef` skips the discovery.
- **`maak install`** builds a release with `--locked` and the engines this
  machine can build -- `anansi-host/cef-runtime` when a CEF distribution is
  present, `anansi-host/webkit-runtime` when `pkg-config` finds
  `webkitgtk-6.0.pc`, neither otherwise (and logs which) -- then runs the script.
- **`maak install-smoke`** runs in `maak ci`: it installs `target/debug` into
  `reports/packaging/install-smoke` with `--no-cef --no-compile`, checks one
  path per layout entry, and asks the installed launcher the same version,
  host-version and `--doctor` questions the Guix and Nix smoke tasks ask.
- **The recipes got the same two polish items**: the hicolor icon is a PNG (an
  icon lookup expects png or svg, not `anansi.jpeg`) and `docs/manual.md` ships
  under `share/doc/anansi/`.

## Options rejected

- **A second shell installer.**  The tree's tooling is Scheme, and a shell copy
  of the wrapper's load-path arithmetic would be two rules to keep in step.
- **Installing to `/usr/local` by default.**  A default that needs root fails on
  the first run for most people; `$HOME/.local` is writable and already on most
  users' `PATH`.
- **Symlinking the core from the checkout.**  The installed launcher would break
  the day the checkout moves or is deleted, and `--version` would read a tree
  that is no longer the installed one.
- **Wrapping `anansi-host` and `anansi-window` in the store recipes too.**  The
  store builds already patch RUNPATH; a wrapper there would be a second process
  for no reason.

  The local wrapper is the one case without RUNPATH.
- **Copying CEF's resources.**  The runtime is over a gigabyte; the links are
  the same answer the recipes chose (ADR-088).
- **A distribution-repository package.**  Debian/RPM/Arch/Void/Flatpak remain
  #44; this is the source-checkout path, not a repository recipe.

## Consequences

`maak install` installs a runnable browser from any checkout with Rust, Guile
and GTK, with whichever engines the machine can build, and prints the prefix's
bin directory to add to `PATH`.

`maak ci` now proves the layout on a machine with neither package manager, so a
file the recipes install and the script forgets fails the gate at
`install-smoke` instead of being found by a user.

The two package recipes remain the source for store packages, and
`maak guix-package` / `maak nix-package` remain their smoke tests.
