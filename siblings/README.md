# anansi — the pinned siblings

The two libraries anansi stands on, pinned rather than vendored (task M4-01).

| Sibling | Tag | What anansi consumes |
| --- | --- | --- |
| `lenkesamler` | `v0.2.7` | the bookmarks model (`prelude`), the Scheme renderer, both importers, the link checker |
| `araneola` | `v0.2.20` | `canonical-url`, the key a repeated navigation is merged by |

`pins.scm` is the truth: the tag and the full commit for each sibling, and the
modules the wrappers import.  `manifest.scm`, `guix.scm` and `flake.nix` repeat
the tag, and `maak siblings` fails when they disagree with `pins.scm`, when a
checkout is at another commit, or when a checkout sits on another tag.  The
check is a task because a rule nobody can run is a rule that holds until the
first hurried commit.

# Rules

1. **One wrapper per library.**  `anansi/internal/lenkesamler.scm` and
   `anansi/internal/araneola.scm` are the only modules that import them; the
   rest of the core talks in anansi's own records.  Replacing, forking or
   dropping a library is one file.
2. **Pinned, not vendored.**  Tags are pinned in `pins.scm`, `manifest.scm`,
   `guix.scm` and the flake, and `maak siblings` fails when they disagree.  We
   do not copy code.
3. **Their CLIs are not our UI.**  We call modules, never shell out to either
   library, except the crawl, which is its own process because a crawl is a
   batch loop by design (ADR-037).
4. **The bookmark file is theirs.**  We keep the `lenkesamler` shape
   byte-compatible: `(dir ...)` and `(url ...)` with `#:name`, `#:added` and
   `#:tags`, and no anansi-only keys.  Visit counts and check results are
   derived state in the index.  A test runs the real `lenkesamler` over our
   file.
5. **The crawl's output is ours.**  `araneola` writes a sitemap; anansi's outline
   tree is the richer form, and the sitemap is one export of it.
6. **No silent drift.**  A change we need goes upstream as a PR with a test; if it
   cannot land, the wrapper adapts and this file records why.
7. **Licences and credit.**  Both are MIT; `siblings/licenses/` carries their
   licence text, `--version` lists them, and the manual credits them.

What we do not take: their option parsing and CLI, their logging, their thread
usage, their assumption that a crawl runs to completion, or their single global
bookmarks file.  Ours is per profile and `--bookmarks` overrides it.

# Fetching

```shell
maak siblings-fetch
```

fills `siblings/checkouts/<name>` with a shallow clone at the pinned tag.  The
directory is ignored by git: a checkout is a pin, not a copy in this tree, and
nothing here is vendored.

# Checking

```shell
maak siblings          # the pins, the files that repeat them, the checkouts
maak siblings-test     # the upstream suites for the modules we consume
```

Without a checkout both tasks say which sibling is missing and still check the
pin files, so `maak ci` runs on a fresh machine with no network.  With a
checkout, the check compares `HEAD` and the tag, and `maak siblings-test` runs
`lenkesamler`'s Veritas suite and `araneola`'s own runner.  `maak ci` runs both
after the lint and before the build, so a pin that drifts is a red gate rather
than a surprise in a release.

# Wrappers

`core/anansi/internal/lenkesamler.scm` and `core/anansi/internal/araneola.scm`
are the only modules that import the siblings; the rest of the core talks in
anansi's own records and in the lenkesamler DSL.  Both wrappers keep a fallback
for the few questions the gate must answer without a checkout:

- the bookmarks writer, which is the documented lenkesamler format in code, and
  is compared byte for byte against the sibling in a test;
- `canonical-url`, which implements araneola's documented rule (fragment
  dropped, scheme and host lower-cased, default port gone, empty path `/`,
  empty query dropped), and is compared with the sibling over a URL corpus.

Everything else -- importers, the non-Scheme renderers, the checker -- is only
the sibling's, and says so by name when the pinned checkout is not on the load
path.

# Licences

Both siblings are MIT.  Their licence text is beside this file:
`siblings/licenses/lenkesamler-LICENSE` and
`siblings/licenses/araneola-LICENSE`.
