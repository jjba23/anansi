# anansi — Repository layout and tooling

*The repository layout of the anansi spec*

> This is part of the anansi spec, whose entry point is [the README](../README.md).  The
> documentation map in the README says which chapter holds what; when the source
> names a chapter's heading -- "the IPC", "the object model" -- it means that
> chapter, wherever it now lives.

# Repository layout

```
README.md                  this entry point
LICENSE                     MIT
Cargo.toml Cargo.lock       the Rust workspace manifest and lockfile
docs/
  adr/                      the decision records, one file each (docs/adr/README.md indexes them)
  design.md                what we are building, the engine portfolio, non-goals, success criteria
  comparison.md            anansi beside Nyxt and the other keyboard-driven browsers
  architecture.md          the invariants, the planes, the processes, display backends,
                            chrome, tiers, the engine capability matrix
  core.md                  the Guile core: object model, event loop, config, trees, tabs, REPL
  host.md                  the Rust host, the IPC, key routing and the engine layer
  manual.md                the user manual
  hacking.md               the contributor guide and the gate
  quality.md               budgets, security and privacy, testing and CI
  security.md              the threat model and M7-05's review of the protocol, the core, the engine and the files
  port-contract.md         the window state line, the page surface and the policy bundle
  api.md                   the public Scheme surface, generated from the live module
  migration.md             what a v0.4 (navigisto) config, script or habit has to change
  repository.md            this file: the layout and the task runner
  roadmap.md               the release line and links to the GitHub milestones
  glossary.md              the words this project uses in a fixed sense
  release-notes.md         what each tag added and what it still lacks
core/                       Guile 3 (anansi-core)
  anansi/
    api.scm                 the only stable import
    adblock.scm             the filter-list compiler: standard lists to
                            engine-neutral block, allow and CSS rules (ADR-103)
    buffer.scm window.scm frame.scm mode.scm modes.scm command.scm keys.scm
    mode-directory.scm      the user mode drop-in loader: scan `modes/`, fresh
                            module per file, findings (ADR-106)
    hook.scm prompt.scm session.scm session-file.scm download.scm
    download-file.scm      the persisted download rows: version, digest, cap and
                            running-row interruption
    ipc.scm config.scm repl.scm find.scm orderless.scm marginalia.scm
    tree.scm                the generic node tree: ids, parents, ordering,
                            s-expression I/O, atomic write
    history.scm history-file.scm   the visit tree, buffer cursors, back/forward
    bookmark.scm bookmark-io.scm   the bookmark tree in the lenkesamler shape
    outline-file.scm sitemap.scm   site outlines and sitemaps produced by a crawl
    page-tree.scm           the page's outline, read from the engine
    tab.scm                 tabs, tab groups, the tab forest, unload policy
    job.scm failures.scm    the job registry and the sentences a person reads
    list-source.scm         the `adblock-sources` row parser and its finding
    list-refresh.scm        the supervised filter-list download: atomic writes,
                            named refusals and the job's summary
    face.scm preset.scm policy.scm   faces and UI presets as values, and the
                            policy bundle the host executes
    engine*.scm engines.scm the engine vocabulary the core speaks
    password.scm proxy.scm  pass, KeePassXC and 1Password fill and proxy contexts
    preset.scm              UI presets: a name, a docstring and a checked alist of rows
    crawl.scm               the job-side crawl commands
    checks.scm              the checks the configuration and the tree answer
    file.scm sha256.scm     file helpers and content addressing
    core.scm                the program the launcher starts: connect, handshake,
                            and hand the loop to the modules above
    modes/                  the modes this tree ships, one file each: adblock,
                            blocklist, clean-urls, cookie-banner, dark,
                            force-https, grayscale, high-contrast, no-autoplay,
                            no-image, no-motion, no-script, no-webgl, reader,
                            small-web, user-css, zoom
    internal/
      lenkesamler.scm       one wrapper over the lenkesamler modules we consume
      araneola.scm          one wrapper over the araneola modules we consume
    pages.scm               SXML -> HTML for anansi's own pages
  tests/veritas/            the Veritas suite: unit specs, fixtures, the local fixture site
host/                       Rust workspace (anansi-host)
  crates/
    anansi-host/            binary, supervision, launcher integration, the CLI, the
                            browser, the jobs, the downloads, the soak
    chrome/                 the declarative chrome state with its native and headless
                            backends, the window process (anansi-window) and the
                            engine-control wire (ADR-080)
    view/                   the =ViewBackend= contract, geometry, capabilities, events,
                            a recording surface (the seam of the display backends)
    view-native/ view-texture/ view-frame/    the three display backends
    engine-mock/            the in-process scripted double (test only)
    engine-chromium-cef/    the Chromium adapter (the 1.0 engine), behind cef-runtime
    engine-webkit/          the WebKitGTK 6.0 adapter (M9, Linux), behind
                            webkit-runtime: off-screen in a minimized GTK window in
                            the host, or a widget in the chrome window's page area
                            (ADR-064, ADR-080), with its own probe binary and
                            conformance driver
    engine-servo/           the experimental Servo adapter (M12, ADR-082), behind
                            the off-by-default servo-runtime feature: libservo
                            0.9 on a software rendering surface, never a release
                            gate, with its own probe binary
    conformance/            the engine conformance suite, one contract for every engine
    ipc/                     the host/core socket: codec, transport, schema mirror
    input/                  the compiled keymap router and the chord snapshot
    store/                  the derived SQLite index
    jobs/                   spawn and supervise the crawl, link-check and
                            filter-list refresh children
    platform/               the =Platform= trait, the portable service inventory, the
                            =--doctor= report and the local transport vocabulary
    platform-linux/ platform-macos/ platform-windows/   one crate per tier
    guile-safe/             the audited libguile boundary
    prompt-rank/            the fuzzy scorer (hittir port), debounce, top-N
protocol/                   one schema (schema.json) and the fixture corpus it is tested with
siblings/                   the pinned =lenkesamler= and =araneola= tags: SHA pins, the
                            licences, and the record =manifest.scm=, =guix.scm= and the
                            flake use
config/                     the configuration vocabulary as data: budgets.scm (the
                            budget ceilings) and key-specs.scm (the key table)
scripts/                    the tree's own tooling, run by =maak=: portability-lint.scm,
                            docs-gate.scm, docs-consistency.scm, budget-gate.scm, release.scm,
                            siblings.scm, engine-pins.scm (the engine pins' checker and
                            upgrader; `maak engines-check` and `maak engines-update`, ADR-112),
                            policy-bundle.scm, policy-snapshot.scm, demo-gif.scm,
                            compile-core.sh (the core ahead of time, called by both recipes),
                            install.scm (the recipes' layout into any prefix, without a package
                            manager; `maak install` and `maak install-smoke`, ADR-097)
editors/                    the editor clients, one directory per editor (M13, ADR-049):
  emacs/                    the Emacs Lisp client: the wire and the projections
    anansi-client.el anansi.el   the transport/state helpers and the commands
    test/                   the ERT suite and its in-Emacs protocol double (maak emacs)
resources/                  the demo film -- the short GIF the README shows and the long
                            MP4 it links, each with its manifest and checksum (ADR-089) --
                            the images and badges the README shows,
                            anansi-squircle.png (the 1024x1024 rounded-corner logo),
                            anansi-squircle-small.png (its 256x256 copy, the one the
                            README shows),
                            anansi.png (the hicolor icon), anansi.desktop and
                            anansi.metainfo.xml (AppStream metadata, installed by both
                            recipes and scripts/install.scm)
  docs/                     one GIF per feature for the manual, with manifests and
                            checksums (maak doc-gifs, ADR-090)
packaging/                  the distribution packages: debian/anansi/debian/ (the
                            debhelper source, installed through scripts/install.scm
                            with --destdir) and void/anansi/template (the xbps-src
                            recipe); both build the WebKitGTK engine and stage
                            the same layout the store recipes install, and
                            `maak debian-package`/`maak void-package` build and
                            check them where their tools are available (ADR-102).
                            flatpak/ is the Flatpak (ADR-108):
                            flatpak/org.jointhefreeworld.anansi.yml is the
                            manifest that builds bdw-gc, Guile 3 and guile-json
                            into the GNOME runtime and then this checkout through
                            scripts/install.scm, and
                            flatpak/org.jointhefreeworld.anansi.metainfo.xml is
                            the AppStream metadata under the app id, whose
                            newest release is one of the release's version
                            copies.  No RPM spec or Arch PKGBUILD exists
guix.scm default.nix        the package, one recipe for each of the two package
                            managers (M8-01): the same tree under $out, the
                            launcher wrapped, a smoke test each
cef.scm cef.nix             the pinned CEF runtime as a package of its own
                            (M8-06, ADR-088): the archive by hash, unpacked into
                            the layout the bindings read
flake.nix flake.lock        the Nix dev shell and packages.anansi, the smoke check, and the
                            locked flake inputs
maak.scm                    one task file for the whole gate
manifest.scm channels.scm   the Guix environment the tasks run in, and the channel pin
website/                    the project's website (maak site, ADR-101): the same
                            Markdown the tree is documented in, rendered to
                            website/dist/ -- which is git-ignored, like the reports directory
  site.scm                  the render: every page into website/dist/
  prune.scm                 writes dist/olive.min.css, pruned to the classes the pages use
  site/
    landing.scm             the front page, written in hygguile components
    page.scm                the shell every page wears: head, bar, sidebar, footer
    docs.scm                the corpus: README.md, the chapters, the ADR records
    markdown.scm            Markdown to SXML, written against this tree's corpus
reports/                    git-ignored artifacts the tasks write (bench, soak, release,
                            conformance, the demo film)
```

Tooling: `maak.scm` is the only task file.  Every task runs from the tree's own
shell, `guix time-machine --channels=channels.scm -- shell -m manifest.scm`, or
any shell with the same tools.  The tasks, one line each:

- `maak ci` formats, lints, builds and tests.
- `maak conformance` runs the engine conformance suite against the scripted
  double, `maak conformance-chromium` against real Chromium, and
  `maak conformance-webkit` against real WebKitGTK 6.0.  Both real-engine tasks
  print a named skip when their engine is absent.  `maak packaged-conformance`
  runs the Chromium suite against the CEF distribution the packaging recipes
  build (M8-06, ADR-088).
- `maak cef-fetch` fetches the pinned CEF distribution into the cache root,
  `maak cef` runs the real Chromium adapter when one is there, and `maak browse`
  visits a page in it (`ANANSI_URL`, default Hacker News).  The engine is
  `ANANSI_ENGINE`, default `chromium`; `ANANSI_ENGINE=webkit` runs
  `maak browse` or `maak window` on WebKitGTK 6.0, and a name that is neither is
  refused by name.
- `maak webkit-probe` runs the WebKit adapter's own probe and `maak webkit` the
  whole pipeline with WebKitGTK 6.0 (`ANANSI_ENGINE=webkit`).  Neither is a
  requirement of the gate.
- `maak bench` writes artifacts.
- `maak gif`, `maak video` and `maak film` film the window, the live sites and
  the config (ADR-089, ADR-090): one session assembled as the short GIF a README
  embeds and the long H.264 video it plays, with `--feature` or `--scenes` (or
  `ANANSI_FILM_FEATURE=`) filming one feature alone.
- `maak doc-gifs` writes one clip per feature into `resources/docs/`, and
  `maak reshot` re-records everything the tree publishes.
- `maak emacs` byte-compiles the Elisp client in a temporary directory
  (warnings are errors) and runs its ERT suite against an in-Emacs protocol
  double, so the client needs no core.
- `maak release` runs the ritual (M8-05): `release-check` compares the version
  copies (Cargo.toml, the core, guix.scm, default.nix, the Debian changelog,
  the Void template, the Flatpak metadata, the Emacs client, the notes, the
  tag), `release-dry-run` writes the tarball,
  the CycloneDX SBOM, the notes and their manifest twice and requires identical
  bytes, `release` creates the tag and the notes, and `release-publish` pushes
  and creates the GitHub release.
- `maak install` builds a release with the engines this machine can build and
  installs the recipes' layout into a prefix (`ANANSI_PREFIX`, default
  `$HOME/.local`) through `scripts/install.scm`.  `maak install-smoke` installs
  `target/debug` into `reports/packaging/install-smoke` and asks the installed
  launcher its version, host version and `--doctor` on every `maak ci`
  (ADR-097).
- `maak debian-package` builds `packaging/debian/anansi/debian` with
  `dpkg-buildpackage` and smokes the tree extracted from the `.deb` (version,
  layout, `--version`, `--doctor`, `--engines` with WebKitGTK); `maak
  void-package` builds `packaging/void/anansi/template` through the xbps-src
  checkout `ANANSI_XBPS_SRC` names (or the `xbps-src` on PATH, else the
  default checkout) and checks the package's version.  Each prints a named skip
  when its tool or checkout is absent; the Debian and Void recipes are the
  supported distribution formats (M8-07, ADR-102).
- `maak flatpak-package` builds `packaging/flatpak/org.jointhefreeworld.anansi.yml`
  with `flatpak-builder` (or Flathub's `org.flatpak.Builder` app when the
  program is absent), checks the app tree under the app id, asks the built `anansi`
  its version, the host's version, `--doctor` and `--engines` inside the build
  sandbox, and writes
  `reports/packaging/flatpak/anansi-<version>.flatpak` (M8-08, ADR-108).  It
  prints a named skip when `flatpak` or a builder is absent.  The manifest is a
  `flatpak-builder` recipe on its own, and `scripts/install.scm` runs without
  `maak` too: a clone, `flatpak-builder --user --install --force-clean` — or
  `cargo build` and the script — build the browser with no task runner
  (ADR-108's update).
- `maak api-docs` regenerates `docs/api.md` from the live module.
- `maak site` renders the website into `website/dist/`: the front page,
  README.md, every chapter under `docs/` and every ADR record, with
  `dist/olive.min.css` pruned to the classes those pages use.  `maak site-serve`
  serves it on `localhost:8099`.  `maak site-deploy` renders it with the same
  task and copies `website/dist` into `/srv/http/jointhefreeworld.org/anansi`,
  which nginx serves at <https://jointhefreeworld.org/anansi/>; it runs where
  that directory is (the server or the Byggsteg job on it) and removes the
  local build after the copy.  `maak site` finds the sister checkouts beside
  this tree (`../hygguile`, `../olive-css`, or `ANANSI_HYGGUILE` /
  `ANANSI_OLIVE_CSS`) and in Byggsteg's clone layout on the server (each
  sister project's `trunk` checkout beside the job's clone).  None of this is
  a step of the gate, and none is needed to build or run the browser (ADR-101).
- `.github/workflows/site.yml` has no build commands of its own: it runs
  `maak-site` through Byggsteg on every push to `trunk`, every pull request
  from this repository and `workflow_dispatch`, then `maak-site-deploy` on
  `trunk` after the build passes.  Local and CI therefore run the same
  `maak site` entrypoint and cannot drift; the published site is
  <https://jointhefreeworld.org/anansi/> (ADR-101's second amendment).
- `maak engines-check` refuses an engine pin that disagrees between its copies
  (CEF's recipes, adapter constants and crates; Servo's pin and `SERVO_VERSION`;
  `webkit6`/`gtk4` and the lock), and `maak engines-update` moves all of them to
  the latest releases and runs `cargo update` (ADR-112).
- `maak docs-consistency` reads the documents against the tree they describe
  (links and images, ADR numbers, paths, tasks, variables, CLI flags, lost
  layout entries, the manual's tables, the engine capability matrix and the ADR
  headers) and refuses a record the tree no longer supports.

`maak siblings` prints the pinned `lenkesamler` and `araneola` tags and fails
when `manifest.scm`, `guix.scm`, `flake.nix` and `siblings/` disagree).  Tests:
`veritas` for Scheme, `cargo test` for Rust, Guile config tests in a
single-threaded harness, the upstream sibling tests where we depend on a module.

Docs: `docs/design.md` for design, `docs/manual.md` for users, `docs/api.md`
generated from the live `(anansi api)`, `docs/port-contract.md` for the values a
port speaks, `docs/migration.md` for a v0.4 migration, ADRs for decisions, and
the GitHub issues for the plan.

Versioning: browser and public Scheme API are semver from 1.0; internal modules,
the IPC protocol, the window state line, the policy bundle and the
engine-control wire have their own versions (docs/port-contract.md).
