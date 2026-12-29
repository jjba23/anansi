# ADR-102 — the distribution recipes are Debian and Void, built by named tasks

- Status: accepted
- Date: 2026-12-29
- Milestone: M8-07 (#44), distribution repository packages
- Related: ADR-026 (the release ritual), ADR-041 (the CEF distribution),
  ADR-088 (the pinned CEF runtime is a package), ADR-097 (a checkout installs
  the recipes' layout without a package manager)

## Context

`guix.scm` and `default.nix` are source recipes for two package managers, and
`maak install-smoke` keeps the layout they share honest on every gate run.
Issue #44 asks for distribution-repository packaging beyond those two.

The tree carries two distribution recipes since v1.1.27:

- `packaging/debian/anansi/debian/` is a debhelper 13 source package with
  `rules`, `changelog`, `copyright`, `watch`, `upstream/metadata` and an
  autopkgtest `smoke` test.
- `packaging/void/anansi/template` is an xbps-src template with
  `build_style=cargo` and a `do_install` calling `scripts/install.scm`.

Both build the WebKitGTK engine and stage the layout `scripts/install.scm`
writes (`--destdir`, and `--guild` on Debian where the compiler is
`guild-3.0`).  Neither compiles Chromium in: the pinned CEF runtime is a
package of its own (`cef.scm`/`cef.nix`, ADR-088), not something a
distribution package downloads at build time.

What remained from #44 was the proof: no task built either recipe or checked the
result, the CI packaging job ran only the Guix and Nix tasks, `maak
release-check` did not read either recipe's version, and the manual did not
name the supported packages or the formats that do not exist.

## Decision

**Each distribution recipe has a named `maak` task that builds it, checks the
package's version (for Debian also its layout and smoke questions), and prints
a named skip when its tool or checkout is absent.**

- **`maak debian-package`** needs `dpkg-buildpackage`, debhelper's `dh` and
  `dpkg-deb`.  It copies the working tree into
  `reports/packaging/debian/source` (without `.git`, `target`, `reports` or
  `website/dist`), places `packaging/debian/anansi/debian/` beside it as
  `debian/`, and runs `dpkg-buildpackage -us -uc -b` there, logging to
  `reports/packaging/debian/build.log`.

  The `.deb` is checked before it is trusted: `Package` is `anansi`, the
  upstream part of `Version` equals `[workspace.package]`'s version, and the
  tree extracted with `dpkg-deb -x` carries the shared layout -- the three
  binaries and their `.real` files, the core, the config vocabulary, the
  siblings record, the compiled core cache, the desktop entry, icon, AppStream
  metadata and the three document files.  The extracted `anansi.real` and
  `anansi-host.real` then answer `--version`, `--doctor` and `--engines`
  with WebKitGTK reported available, with the environment variables the
  package's wrapper would export.  The autopkgtest `smoke` script stays the
  recipe's check of a really installed package.
- **`maak void-package`** needs `xbps-src`.  The checkout is named by
  `ANANSI_XBPS_SRC`, else the directory of the `xbps-src` on PATH, else
  `/void-packages` or `~/void-packages`.  `ANANSI_XBPS_SRC` is used even when
  `xbps-src` is not on PATH, and a value that is not a checkout is refused
  naming it.  The task installs the tree's template at the checkout's
  `srcpkgs/anansi/template` (restoring any previous template afterwards), runs
  `xbps-src pkg anansi` with the log at `reports/packaging/void/build.log`, and
  requires a built `anansi-<version>_*.xbps` naming the declared version.  A
  machine with no checkout gets a named skip.  Unlike the Debian task, it does
  not unpack the `.xbps` or smoke its extracted tree; that remains a named gap
  for a runner that carries xbps-src and a built package.
- **The CI packaging job** runs `maak-debian-package` and `maak-void-package`
  beside `maak-guix-package` and `maak-nix-package`.  A runner with none of the
  four tools is green with one named skip per absent tool, never a silent pass.
- **`maak release-check`** reads two more version copies: the upstream version
  in the Debian changelog (before the `-revision`) and the `version=` line of
  the Void template.  A bump that forgets either is refused with the file and
  both values.
- **The supported distribution formats are Debian and Void.**  The manual's
  install section names both recipes and the two tasks; `docs/repository.md`
  lists `packaging/`.

**What is still absent, named rather than implied.**  There is no RPM spec,
Arch Linux `PKGBUILD` or Flatpak manifest in the tree, and this decision does
not claim them; the Void task also stops at the package's filename and version
rather than unpacking and smoking the `.xbps`.  A future recipe for one of those formats should install the
same layout through `scripts/install.scm` (or write the identical paths) and
answer the same four questions: `anansi --version`, `anansi-host --version`,
`anansi --doctor` and its compiled engine reported available by
`anansi --engines`, with the package version equal to the tree's declared
version.  `packaging/void/anansi/template` builds through the network because
its `distfiles` names the release archive; a local run without that tag fails
in the build log rather than pretending otherwise.

## Alternatives

- **Add a Flatpak manifest first.**  A Flatpak needs a runtime and network
  access to build, wraps the program in a sandbox rather than installing the
  distribution layout into `/usr`, and is not a repository package in the sense
  #44 names.  It is a separate distribution channel, not the cheapest first
  proof.
- **Write RPM and Arch recipes without their tools.**  An untested recipe is a
  file implying a package exists; the issue asks for a recipe that builds and
  passes its smoke where the tool is available.  Recording the absent formats
  is more honest than adding specs no machine here can check.
- **Fold the distribution builds into `maak install-smoke`.**  That task runs
  the same install script directly and must stay fast and toolchain-free on
  every `maak ci`; a distribution build needs debhelper or xbps-src, a release
  build and (for Void) network.  Separate tasks with named skips keep the gate
  cheap without hiding the packaging check from CI.
- **Do not check the recipe's version in `release-check`.**  Then the recipe
  and the binary could drift and only a machine with the distribution tool
  would notice.  Reading the changelog and template in `release-check` makes a
  forgotten bump fail on every release before a package is built.
