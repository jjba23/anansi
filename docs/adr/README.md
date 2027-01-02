# anansi — the decision records

*the index of docs/adr/, and what the numbers mean*

> Every decision that changed an interface, the renderer contract, the IPC schema, the
> public Scheme API, the packaged shape or a budget is one file here, with its
> context, its options, its decision and what it costs.  A comment or a document that
> cites `ADR-064` means the file whose name begins `064-`.

# The records

| ADR | Title | Status | Date | Milestone |
| --- | --- | --- | --- | --- |
| [ADR-034](034-view-backend-default.md) | two display backends, and the Linux default is `texture` | accepted | 2026-12-04 | M0-11 (backend bake-off), with M0-05's and M0-06's seams |
| [ADR-041](041-cef-distribution.md) | the CEF distribution is a pinned artefact, not a build-time download | accepted | 2026-12-04 | M0 (blocks M0-06 and M0-11) |
| [ADR-042](042-cef-thread-owns-the-main-loop.md) | the CEF thread is the host's main thread, and serve mode's runtime is not | accepted | 2026-12-04 | M0 (unblocks the second half of M0-06) |
| [ADR-043](043-window-is-a-process.md) | the window is a process of its own | accepted | 2026-12-04 | M1 (M1-01's frame, on screen, before the texture backend) |
| [ADR-044](044-page-pixels-in-the-window.md) | the page's pixels reach the window through a page surface | accepted | 2026-12-05 | M1 (M1-01's frame, with the page in it) |
| [ADR-045](045-page-input-crosses-the-window.md) | page input crosses the window as `input` lines | accepted | 2026-12-05 | M1 (M1-01's frame, with a page you can use) |
| [ADR-046](046-the-state-pipe-never-waits.md) | the state pipe never waits, and a page names its frame | accepted | 2026-12-05 | M1 (M1-01's window, hardened) |
| [ADR-047](047-the-window-keeps-one-pending-state.md) | the window keeps one pending state, and one ending | accepted | 2026-12-05 | M1 (M1-01's window, the other half of ADR-046) |
| [ADR-048](048-the-live-window-routes-the-compiled-keymap.md) | the live window routes the compiled keymap | accepted | 2026-12-06 | M1 (M1-03's compiled keymap reaches M1-04's reload) |
| [ADR-049](049-the-editor-client-is-a-remote-control.md) | an editor client is a remote control, not a second browser | accepted | 2026-12-07 | M13 (post-1.0; its first slice is v1.1.9's, and needs M8-03's frozen core contract and M4-03's index) |
| [ADR-050](050-the-window-is-resizable.md) | the window is resizable, and the frame is placed inside it | accepted | 2026-12-19 | M1 (the chrome window, after ADR-043 and ADR-044) |
| [ADR-051](051-the-mode-line-is-the-core-s.md) | the mode line is the core's | accepted | 2026-12-19 | M1 (the chrome window, after ADR-043 and ADR-048) and M3-01 (modes) |
| [ADR-052](052-the-completion-stack-is-the-core-s.md) | the completion stack is the core's | accepted | 2026-12-12 | M5 (before permissions, because every later prompt uses it) |
| [ADR-053](053-privacy-is-a-core-store.md) | permissions and certificate exceptions are a core store | accepted | 2026-12-12 | M5 (M5-01 and M5-02, the engine-neutral half) |
| [ADR-054](054-passwords-are-an-injected-backend.md) | Passwords are an origin-keyed model with an injected backend | accepted | 2026-12-12 | M5-03 (the password manager), with M6-01's password fill |
| [ADR-055](055-a-proxy-context-is-the-core-s.md) | A proxy context is the core's value and the engine's request context | accepted | 2026-12-12 | M5-04 (proxy contexts), with M6-01 |
| [ADR-056](056-keepassxc-is-a-cli-adapter.md) | KeePassXC is a CLI adapter with an injected unlock command | accepted | 2026-12-12 | M5-03 (the password adapter), with M6-01 |
| [ADR-057](057-clearing-site-data-reports-counts.md) | Clearing site data reports what it cleared, and downloads are never executable | accepted | 2026-12-12 | M5-05 (clearing site data and safe downloads) |
| [ADR-058](058-the-engine-version-is-probed-before-it-loads.md) | The engine's version is read before its library is loaded | accepted | 2026-12-13 | M6-03 (the engine version report) |
| [ADR-059](059-content-rules-are-applied-after-load.md) | Content rules are applied by the host after a load | accepted | 2026-12-13 | M6-05 (the content path and the reading modes) |
| [ADR-060](060-the-context-menu-is-a-core-prompt.md) | The context menu is a core prompt driven by a host event | accepted | 2026-12-13 | M6-05 (the context menu) |
| [ADR-061](061-the-crawl-owns-its-queue.md) | The crawl owns its queue | accepted | 2026-12-13 | M6-06 (the site crawl) |
| [ADR-062](062-which-key-is-drawn-by-the-host-from-the-compiled-prefix.md) | which-key is drawn by the host from the compiled prefix | accepted; amended after the v0.23.0 windowed review | 2026-12-13 | M6, after M6-06 |
| [ADR-063](063-a-sitemap-is-read-by-the-crawl-child.md) | A sitemap is read by the crawl child, and offered from the outline file | accepted | 2026-12-14 | M6-07 (the sitemap before a crawl) |
| [ADR-064](064-the-webkit-adapter-is-an-in-process-gtk-view.md) | the WebKit adapter is an in-process GTK view, off-screen in a minimized window | accepted | 2026-12-15 | M9 (M9-01's spike, and 0.43.0's first slice) |
| [ADR-065](065-the-engine-runs-document-start-preloads.md) | the engine runs document-start preloads | accepted | 2026-12-15 | M9 (continues the WebKit adapter's first gaps, 0.44.0) |
| [ADR-066](066-the-webkit-adapter-prints-to-pdf-without-a-dialog.md) | the WebKit adapter prints to PDF without a dialog | accepted | 2026-12-15 | M9 (#34, M9-05; finishes the WebKit adapter's print row) |
| [ADR-067](067-the-webkit-page-tree-is-read-from-the-at-spi-bus.md) | the WebKit page's accessibility tree is read from the AT-SPI bus | accepted | 2026-12-15 | M9 (#35, M9-06; settles the engine capability matrix's accessibility row for WebKit) |
| [ADR-068](068-webkit-request-rules-apply-block-only-and-match-the-host.md) | WebKit applies block rules, and only when the trigger names the host | accepted | 2026-12-15 | M9 (#37, M9-08; settles the engine capability matrix's request-rules row for WebKit) |
| [ADR-069](069-webkit-sessions-track-and-a-filter-is-compiled-once.md) | a filter is compiled once, and tracking is prevented by default | accepted | 2026-12-15 | M9 (#39, M9-03; finishes WebKit's content-blocker, session and |
| [ADR-070](070-the-demo-film-drives-either-engine.md) | the demo film drives either engine, and its steps are chords | accepted | 2026-12-15 | M9 (and the demo GIF `maak gif` films; no issue — the film is a tool, |
| [ADR-071](071-appearance-and-interface-are-scheme-values.md) | appearance and interface are Scheme values | accepted | 2026-12-16 | M3 (the face system's user-facing vocabulary; no issue — the |
| [ADR-072](072-the-webkit-budgets-are-measured-on-the-host-frame-clock.md) | the WebKit budgets are measured on the host frame clock | accepted | 2026-12-15 | M9 (#38, M9-09; settles the performance chapter's WebKit budgets row for Linux) |
| [ADR-075](075-webkit-video-ime-and-scale-are-probed.md) | WebKit's video, IME and fractional scale are probed, and their limits named | accepted | 2026-12-15 | M9 (#41, M9-10; the first half of the verification, parked with the |
| [ADR-076](076-webkit-webdriver-is-retired-for-the-real-adapter.md) | `webkit-webdriver` is retired: the real adapter and its named skip are the CI and headless path | accepted | 2026-12-15 | M9 (#40, M9-04's second half) |
| [ADR-078](078-webkit-churn-is-soaked-and-the-window-composes-nothing.md) | WebKit's attach/destroy churn is soaked, and the chrome window cannot own a composing input method | accepted | 2026-12-15 | M9 (#41, M9-10's remaining half; M7-04's window half stays open) |
| [ADR-079](079-the-socket-names-its-peer-a-capability-is-granted-and-the-config-is-bounded.md) | The socket names its peer, a mode's capability is granted, and the config language is an allow-list with a clock | accepted | 2026-12-16 | M7 (#42, M7-06's in-tree findings: R-1, R-2, R-3) |
| [ADR-080](080-the-window-hosts-the-webkit-widget.md) | the window hosts the WebKit widget, and the host drives it over an engine-control wire | accepted | 2026-12-16 | M9 (M9-07, issue #36 — the last task of the WebKit milestone, 1.1.0) |
| [ADR-081](081-the-chromium-page-tree-is-cefs-accessibility-handler.md) | Chromium's page tree is CEF's windowless accessibility tree | accepted | 2026-12-17 | M7 (#10, M7-03 — settles the engine capability matrix's accessibility row for Chromium and adds the screen-reader run) |
| [ADR-082](082-the-experimental-servo-adapter-is-opt-in-and-never-a-gate.md) | the experimental Servo adapter is opt-in and never a release gate | accepted | 2026-12-17 | M12 (#21, pulled forward as an opt-in experiment) and M7 (the engine feature presets) |
| [ADR-083](083-the-editor-client-wire-projects-the-session.md) | the editor client wire projects the session, and the Emacs client is its first caller | accepted | 2026-12-17 | M13 (#22, the first slice in v1.1.9; builds on ADR-049) |
| [ADR-084](084-the-window-consults-the-keymap-before-its-input-method.md) | the window consults the core's claims before its input method, and pages render at the display's scale | accepted | 2026-12-17 | M7 (#11, M7-04 — settles the last open task in M7) |
| [ADR-085](085-the-context-menu-is-configurable-and-follows-the-pointer-by-default.md) | the context menu is a pointer menu by default, or the Emacs + Vertico prompt | accepted | 2026-12-17 | M6-05 (the context menu; follows ADR-060) |
| [ADR-086](086-chromiums-devtools-are-cefs-native-showdevtools-window.md) | Chromium's DevTools are CEF's native ShowDevTools window | accepted | 2026-12-17 | M6-01/the engine capability matrix (the devtools row for Chromium) |
| [ADR-087](087-smooth-scrolling-is-eased-in-the-host.md) | smooth scrolling is eased in the host, and page keys send one scroll step | accepted | 2026-12-17 | M4/M5 (page input and navigation) |
| [ADR-088](088-the-pinned-cef-runtime-is-a-package-the-installed-tree-finds.md) | the pinned CEF runtime is a package the installed tree finds without a cache | accepted | 2026-12-18 | M8-06 (#43 — packaging the pinned CEF runtime) |
| [ADR-089](089-the-film-is-a-short-gif-a-long-video-and-one-feature-at-a-time.md) | the demo film is a short GIF, a long video, and one feature at a time | accepted | 2026-12-18 | documentation (the demo film; follows ADR-070) |
| [ADR-090](090-the-film-visits-live-sites-moves-and-ships-a-clip-per-feature.md) | the film visits live sites, moves, and ships a clip per feature for the docs | accepted | 2026-12-18 | documentation (the demo film; amends ADR-089) |
| [ADR-091](091-the-documentation-is-markdown.md) | the documentation is Markdown, and a link says the document's title | accepted | 2026-12-18 | documentation (the docs tree; follows ADR-090) |
| [ADR-092](092-the-chapters-are-cited-by-name-not-by-number.md) | the chapters are cited by name, not by number | accepted | 2026-12-18 | documentation (the docs tree; follows ADR-091) |
| [ADR-093](093-the-pointer-and-cursor-follow-the-page.md) | the pointer lands on the pixel it points at, and pages show their cursor | accepted | 2026-12-18 | page input (input and cursor across the three adapters) |
| [ADR-094](094-element-hints-and-headings-are-read-from-the-page.md) | the page's elements come to the keyboard as prompt rows | accepted | 2026-12-27 | the chrome's interaction, and M2-08's first slice (the reopen stack) |
| [ADR-095](095-the-host-keeps-no-table-of-its-own.md) | the host keeps no table of its own | accepted | 2026-12-27 | the hackability contract, after ADR-051 and ADR-052 |
| [ADR-096](096-the-macos-platform-starts-with-the-library-layout-and-posix.md) | the macOS platform starts with the Library layout and the POSIX capabilities | accepted | 2026-12-28 | M10-01, the macOS platform services |
| [ADR-097](097-a-checkout-installs-the-recipes-layout-without-a-package-manager.md) | a checkout installs the recipes' layout without a package manager | accepted | 2026-12-28 | M8-01, the local install path |
| [ADR-098](098-the-hosts-remaining-tables-move-to-the-core.md) | the host's remaining tables move to the core, and prompt.rank is retired | accepted | 2026-12-28 | the host keeps no table of its own (#51, after ADR-095) |
| [ADR-099](099-a-downloads-name-and-directory-stay-the-hosts.md) | a download's name and directory stay the host's | accepted | 2026-12-28 | #51 and M4-09 (the download table) |
| [ADR-100](100-the-face-and-policy-vocabularies-join-the-public-surface.md) | the face and policy vocabularies join the public surface | accepted | 2026-12-28 | the hackability contract (item 6, no private APIs) |
| [ADR-101](101-the-website-is-a-render-of-the-documents-the-tree-carries.md) | the website is a render of the documents the tree already carries | accepted | 2026-12-29 | the website (`maak site`) |
| [ADR-102](102-the-distribution-recipes-are-debian-and-void.md) | the distribution recipes are Debian and Void, built by named tasks | accepted | 2026-12-29 | M8-07 (#44), distribution repository packages |
| [ADR-103](103-adblocking-is-a-filter-list-compiled-by-the-core.md) | ad blocking is a standard filter list compiled by the core into the existing policy bundle | accepted | 2026-12-30 | issue #54, ad blocking |
| [ADR-104](104-the-start-page-is-configurable-and-the-strip-carries-a-new-tab-button.md) | the start page is configurable and the strip carries a new-tab button | accepted | 2026-12-30 | usability follow-up (v1.1.35) |
| [ADR-105](105-onepassword-is-a-cli-adapter.md) | 1Password is a CLI adapter that keeps the secret on standard input | accepted | 2026-12-30 | M5-03 (the password adapter), with M6-01 |
| [ADR-106](106-user-modes-load-from-the-config-directory-and-reload-applies-the-row.md) | user modes load from the config directory, and reload applies the modes row | accepted | 2026-12-30 | the extension path (user mode loading; after ADR-103 and v1.1.35) |
| [ADR-107](107-the-tab-tree-groups-collapse-rename-and-drag-reparenting.md) | the tab tree: groups, collapse, rename, subtree close/reopen and drag re-parenting | accepted | 2026-12-30 | M2-08 (the tab tree; v1.1.36) |
| [ADR-108](108-the-flatpak-is-a-manifest-that-builds-into-the-gnome-runtime.md) | the Flatpak is a manifest that builds the browser into the GNOME runtime | accepted | 2026-12-31 | M8-08 (#44), the Flatpak distribution channel |
| [ADR-109](109-auto-rules-are-the-configurations-per-site-modes.md) | auto-rules are the configuration's per-site modes | accepted | 2026-12-31 | the extension path (Nyxt's per-site modes; after ADR-106 and v1.1.39) |
| [ADR-110](110-the-configuration-reads-as-clauses.md) | the configuration reads as clauses, and `anansi!` takes an alist | accepted | 2027-01-01 | the configuration language (v1.1.42; after ADR-079 and ADR-106) |
| [ADR-111](111-the-editor-client-reaches-tabs-and-buffers-by-id.md) | the editor client reaches tabs and buffers by id, and mirrors the mode line | accepted | 2027-01-01 | M13 (#22, the second Emacs-client slice; after ADR-049 and ADR-083) |
| [ADR-112](112-the-engine-pins-are-checked-and-upgraded-by-one-script.md) | the engine pins are checked and upgraded by one script | accepted | 2027-01-01 | the engine portfolio maintenance (after ADR-041, ADR-058, ADR-064 and ADR-082) |
| [ADR-113](113-the-history-buttons-are-configurable-and-clickable.md) | the history buttons are configurable and clickable | accepted | 2027-01-01 | the chrome's pointer affordances (v1.1.44; after ADR-051, ADR-071 and ADR-085) |
| [ADR-114](114-the-filter-list-refresh-is-a-supervised-job.md) | the filter-list refresh is a supervised job | accepted | 2027-01-02 | issue #60, the adblock filter-list refresh (after ADR-103) |

# The numbers that have no file

Numbering is stable: a record keeps its number for ever, and a number is never
reused.  The gaps in the sequence are recorded here so a reader who follows a
reference into an empty page knows what it meant:

- **`ADR-001`, `005`, `006`, `009`, `010`, `018`, `021`, `025`, `027`, `028`,
  `030`, `035` and `040`** are cited by the records and chapters that followed
  them, and were decided before this directory kept the log: `001` the non-goals
  (a browser, not a page renderer inside an editor), `005` the engine portfolio,
  `006` the core owns the trees, `009` the CEF process model, `010` chrome state
  is a diff, `018` the REPL socket, `021` the core is OS-neutral, `025` the core
  is replaceable behind the IPC, `027` Scheme compiles policy, `028` separate
  budgets no feature may cross, `030` Chromium is required and CEF is the
  portable embedding, `035` the tree and its index have one writer, `040` the
  chrome state's revision.

  What was decided is in the chapters that cite them (`docs/architecture.md` the
  invariants and the architecture, `docs/core.md` the core, `docs/host.md` the
  host, `docs/quality.md` the performance chapter); no file was ever written for
  them here.
- **`ADR-073`, `ADR-074` and `ADR-077`** were numbers skipped while M9's
  measurements were being recorded: the decisions they were reserved for were
  recorded under their neighbours (`ADR-072`, `ADR-075`, `ADR-076`, `ADR-078`) or,
  for the native widget the older records called `ADR-077`, turned into `ADR-080`.

# Adding a record

Take the next unused number, write `docs/adr/<number>-<slug>.md` with the
status, date, milestone and related records at the top, state the options that
were rejected and why, and add the row to the table above.

A record that amends an earlier one says so in its header and appends an update
to the earlier file rather than rewriting it: the log is a history, not a
snapshot.

A decision that has shipped is `accepted`; `proposed` is for one taken but not
built yet (no record in this tree is proposed today: ADR-049, the editor client,
was accepted when its first slice landed in `v1.1.9`, and ADR-083 records the
endpoint's shape).
