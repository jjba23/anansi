# ADR-088 — the pinned CEF runtime is a package the installed tree finds without a cache

- Status: accepted
- Date: 2026-12-18
- Milestone: M8-06 (#43 — packaging the pinned CEF runtime)
- Related: ADR-041 (the CEF distribution is a pinned artefact), ADR-043 (the launcher and its siblings), ADR-064 (WebKitGTK is a system library), ADR-072 (the budgets the packaged paths keep)

## Context

ADR-041 settled *where* Chromium comes from: a checksum-pinned CEF distribution,
one archive, never a build-time download from an unpinned URL.  What it did not
settle is how the pinned runtime reaches the program a person installs.

Until v1.1.12 the only way to have one was `maak cef-fetch`, which fills a
developer cache at `~/.cache/anansi/cef`; `guix.scm` and `default.nix`
deliberately left the `cef-runtime` feature off and a checkout without the cache
built a browser with no Chromium at all.

That was honest for a source checkout (ADR-041's option 3) and wrong for the
package: README.md the engine portfolio says Chromium ships with us, and a
package that installs a browser which only answers WebKit has not shipped it.

Three facts about the runtime shape the packaging and were all measured, not
assumed:

- `cef-dll-sys` 158.0.0 does not simply read a directory.

  Its build script resolves `CEF_PATH` to `<root>/<cef-version>/cef_<os>_<arch>`
  — here `158.0.6/cef_linux_x86_64` — and refuses the tree unless that directory
  holds an `archive.json` whose `name` is not an older release than the
  bindings' pin.

  Its own downloader weaves that layout out of CEF's *source* archive:
  `Release/` and `Resources/` side by side, the headers and CMake project beside
  them, and the `archive.json` written last.
- On Linux the build script links the shared library and copies the files in
  that directory next to the executable that will run it; it does *not* build
  the C++ wrapper (ADR-041's second trap), so no CMake or Ninja is needed.

  The runtime's own files — the `.pak`s, `icudtl.dat`, `locales/`,
  `chrome-sandbox` — have to sit beside the binary, because the adapter leaves
  CEF's `resources_dir_path` empty and CEF resolves it from the executable's
  directory.
- `anansi-host` discovers the distribution from `ANANSI_CEF`, then `CEF_PATH`,
  then the standard cache, and reads the version from
  `<root>/…/include/cef_version.h` (M6-03).

  A store path that holds the layout above answers that discovery with no cache
  and no network.

  `rustc` puts the directory a build script names with
  `rustc-link-search=native` into the binary's RUNPATH, so the installed
  binaries find `libcef.so` where they were built against it — which is how the
  rest of the package's libraries are found in a store (measured on the 0.42.0
  package: every input's `lib` is in its RUNPATH).

The unsolved question was therefore not "does it work" but "what owns the 340 MB
runtime, and how does the installed program name it".

## Options

1. **Keep the cache and have `guix.scm` run `maak cef-fetch` in a phase.**

   Cheapest to write, and wrong twice: a package build may not reach the network
   outside a fixed-output derivation, and the result would be a store path whose
   contents no hash pins.
2. **A fixed-output package of the distribution, taken as an input by the anansi
   package.**

   The archive is one `origin`/`fetchurl` with a SHA-256, so the package manager
   fetches it once, content-addressed, and every later build and every installed
   program reads it from the store.

   The browser then needs no cache, no `maak cef-fetch`, and no network at run
   time.
3. **Vendor the unpacked distribution into the source tree.**  1.4 GB of
   `libcef.so` in Git; rejected for the reason ADR-041 already gave.
4. **Leave the package WebKit-only and document that Chromium needs
   `maak cef-fetch`.**  Honest, and it makes "Chromium ships with us" false of
   the artefact a user installs.

## Decision

**Option 2, as its own package, `anansi-cef`.**

`cef.scm` (Guix) and `cef.nix` (Nix) are the same recipe for two package
managers: one fixed-output source
(`cef_binary_158.0.6+g23f1736+chromium-158.0.8127.89_linux64_minimal.tar.bz2`,
339,902,305 bytes, SHA-256
`01yvcdlvpwsv08dy0yiyi05mlgy8qrl9grfm82cy85dwy0ncgfn0`), unpacked and arranged
into `158.0.6/cef_linux_x86_64/` with `Release/` and `Resources/` side by side,
the headers, `cmake/`, `libcef_dll/` and `CREDITS.html` beside them, and an
`archive.json` naming the archive and its SHA-1 — the layout `cef-dll-sys`
expects, produced without its downloader.

The distribution's `LICENSE.txt` (CEF is BSD-3-Clause) and `CREDITS.html` are
installed under `share/doc/anansi-cef`: the licence is not ours to summarise.
Nothing in the package disables CEF's sandbox; the sandbox stays at CEF's
default and the smoke test drives a real page with it on.

**The anansi package links the adapter and names the distribution.**  Both
recipes add `anansi-cef` as an input, add `anansi-host/cef-runtime` to the cargo
features they already pass for WebKit, and export `ANANSI_CEF` from the
launcher's wrapper, pointing at the CEF package's own store path.

At build time `CEF_PATH` is that path, so the bindings' build script finds the
prepared layout and compiles without touching the network; at run time the
wrapper's `ANANSI_CEF` is what `--engines` and `--doctor` read, so an installed
`anansi` answers chromium available from the store it was installed from.

The runtime's resource files are installed beside the three binaries (as links
to the CEF store path, so the 1.4 GB library is not copied a second time),
because CEF resolves its resources from the executable's directory.

**The vendor library names its own dependencies.**

`libcef.so` links the browser's own stack -- `readelf -d` names `libasound`,
`libatk-1.0`, `libatk-bridge-2.0`, `libatspi`, `libcairo`, `libcups`,
`libdbus-1`, `libexpat`, `libgbm`, `libglib`/`libgio`/`libgobject`, `libnspr4`,
`libnss3`/`libnssutil3`/`libsmime3`, `libpango`, `libudev`, `libX11`, `libxcb`,
`libXcomposite`, `libXdamage`, `libXext`, `libXfixes`, `libxkbcommon` and
`libXrandr` -- and it carries no RUNPATH of its own.

A package build sees only the libraries its inputs name, so those are
`anansi-cef`'s own inputs, propagated to the package that links it: the linker
resolves the symbols the vendor library names, and the package that installs the
browser does not ask for them through any `-sys` crate.

They are also what `patchelf` writes into `libcef.so`'s RUNPATH, with `$ORIGIN`
beside them for the `libvulkan.so.1` and `libvk_swiftshader.so` the distribution
ships next to it: DT_RUNPATH on the executable does not apply to the
dependencies of a library it loads, so a packaged browser that needs no
`LD_LIBRARY_PATH` needs the library to say where its own dependencies are.

`nss` keeps its libraries in `lib/nss`, one directory below everything else, and
is named explicitly for that reason; `libgcc_s` and the loader itself are in
`libcef.so`'s own NEEDED entries, so the GCC runtime's library output and glibc
are named too.

**The smoke test asks the installed program.**

`maak guix-package` and `maak nix-package` already ask an installed package
three questions (the launcher's version, the host's version, the doctor's
report); they gain a fourth: `anansi --engines` must answer that chromium is
available, from the installed tree, with no `~/.cache/anansi/cef` in the
picture.

The real-browser half is a task of its own, `maak packaged-conformance`, which
drives the Chromium conformance suite against the packaged distribution —
`ANANSI_CEF` and `CEF_PATH` are the store path the built launcher names — with
the sandbox on and the same named skip as every other engine task when the tool
is absent.

**What stays out.**  The archive is `linux64_minimal`: a macOS or Windows
distribution is a different archive with no machine in this tree to smoke it
(M10, M11), and no distribution-repository recipe is added by this record
(M8-07, #44).

`maak cef-fetch` stays for checkouts: a source tree that is not being packaged
still fetches the same pinned archive into `~/.cache/anansi/cef`, and `maak ci`
stays browserless because `cef-runtime` is still off by default in the
workspace.

## Alternatives

- **One package for the browser and the runtime (no `anansi-cef`).**

  Rejected because the runtime is what takes 340 MB of download and 1.5 GB of
  store for a digest, and a separate package is what lets a person (and
  `maak packaged-conformance`) name the distribution without building a browser.
- **`cef-dll-sys`'s own downloader inside the package build.**

  Rejected because a build phase that reaches the CDN is not reproducible by
  hash, which is what ADR-041 forbids; `NIX_CEF_BINARY`/`cef`'s
  `install_nix_cef` would additionally need `nix-build` inside a Guix build.
- **Install the runtime into `share/` and leave the binaries to find it.**  Rejected:
  CEF and its sandbox helper resolve paths from the executable's directory.

## Consequences

An installed `anansi` answers `--engines` with chromium available and runs a
real page with the sandbox on, out of the store, with no cache and no network:
the "Chromium ships with us" policy is true of the package and not only of a
developer's checkout.

Both recipes compile the adapter into the binaries, so the packaged launcher is
the same program the conformance suite drives.

The costs are named rather than paid silently: the package is Linux x86-64 only,
the store holds the 340 MB archive beside the 1.5 GB distribution, the vendor
library is patched once (its RUNPATH, no code) and the browser's own stack is
seventeen libraries the recipe names, and the package's build takes the time a
browser-sized input takes.

ADR-041 gains the packaged path in its update below; the release SBOM keeps
recording the pin, which is now the same SHA-256 the recipes name.
