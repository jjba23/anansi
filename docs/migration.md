# anansi — migrating from v0.4

*the breaking changes since the navigisto v0.4.0 tag*

> This is the migration note M8-04 asks for.  `v0.4.0` is the last tag under the
> project's old name, **navigisto**; every later snapshot is **anansi**.  Nothing here
> promises compatibility with a pre-1.0 snapshot: this is the list of what a v0.4
> configuration, script or habit has to change, and it is the whole list as the
> tree stands at `v0.32.0`.  (README.md says no tag promises a stable API before
> 1.0; the public Scheme surface has been additive since v0.4 except where this
> file says otherwise.)

# The rename: navigisto is anansi

| v0.4.0 (navigisto) | now (anansi) |
| --- | --- |
| project and repository `navigisto` | `anansi` |
| launcher binary `navigisto` | `anansi` |
| host binary `navigisto-host`, crate `navigisto-host` | `anansi-host` |
| window program `navigisto-window` | `anansi-window` |
| core modules `(navigisto ...)` | `(anansi ...)` |
| stable import `(navigisto api)` | `(anansi api)` |
| version procedure `navigisto-version` | `anansi-version` |
| config form `(navigisto! 'setting value)` | `(anansi! 'setting value)` |
| include form `(navigisto-include "file")` | `(anansi-include "file")` |
| start-page address `navigisto:start` | `anansi:start` |

## Environment variables

Every `NAVIGISTO_*` variable is now `ANANSI_*`, with the same meaning.  The ones
a configuration or a wrapper is likely to name:

| v0.4.0 | now |
| --- | --- |
| `NAVIGISTO_CEF` | `ANANSI_CEF` (and `CEF_PATH`, which the bindings read) |
| `NAVIGISTO_KEYS` | `ANANSI_KEYS` |
| `NAVIGISTO_CONFIG`, `NAVIGISTO_CONFIG_DIR` | `ANANSI_CONFIG`, `ANANSI_CONFIG_DIR` |
| `NAVIGISTO_CORE_DIR` | `ANANSI_CORE_DIR` |
| `NAVIGISTO_DATA_DIR` | `ANANSI_DATA_DIR` |
| `NAVIGISTO_CACHE_DIR` | `ANANSI_CACHE_DIR` |
| `NAVIGISTO_RUNTIME_DIR` | `ANANSI_RUNTIME_DIR` |
| `NAVIGISTO_ENGINE` | `ANANSI_ENGINE` |
| `NAVIGISTO_GUILE` | `ANANSI_GUILE` |
| `NAVIGISTO_HOST` | `ANANSI_HOST` |
| `NAVIGISTO_IPC_SOCKET`, `NAVIGISTO_IPC_TOKEN` | `ANANSI_IPC_SOCKET`, `ANANSI_IPC_TOKEN` (set by the launcher) |
| `NAVIGISTO_OPEN_URL`, `NAVIGISTO_URL` | `ANANSI_OPEN_URL`, `ANANSI_URL` |
| `NAVIGISTO_TAB_UNLOAD_IDLE` | `ANANSI_TAB_UNLOAD_IDLE` |
| `NAVIGISTO_SERVO`, `NAVIGISTO_WEBKIT` | `ANANSI_SERVO`, `ANANSI_WEBKIT` (engines not built yet) |
| `NAVIGISTO_WINDOW` | `ANANSI_WINDOW` |
| `NAVIGISTO_CLIENT_SOCKET` | gone: the client socket is M13 and does not exist yet |

## Files and directories

| v0.4.0 | now |
| --- | --- |
| `~/.config/navigisto/config.scm` | `$XDG_CONFIG_HOME/anansi/config.scm` (or `~/.config/anansi/config.scm`) |
| `~/.cache/navigisto/cef` | `~/.cache/anansi/cef` (or `ANANSI_CEF`/`CEF_PATH`) |
| `~/.local/share/navigisto/...` | `$XDG_DATA_HOME/anansi/...` (history, bookmarks, outlines) |
| `~/.local/state/navigisto/...` | `$XDG_STATE_HOME/anansi/...` (session, privacy, page tree) |
| the session socket | the runtime directory's `anansi.sock` (and `repl.sock`) |

Rename the directory and the files keep working: the formats are the same
s-expressions, and each is read with its own version number (see below).

# The configuration file

- The form is `anansi!`, not `navigisto!`; a file that still says `navigisto!` is
  refused by name (`Unbound variable: navigisto!`), which is the docs gate's own
  contract: an unknown name is a finding, never a silent default.
- **The file is now sandboxed.**  A v0.4 config could evaluate any Scheme.

  A config is configuration, not browser code: forms that would run a process
  (`system`, `open-pipe`), change a file (`delete-file`, `rename-file`), open a
  file other than an include, read from input ports, reach the module system
  (`eval`, `load`, `resolve-module`), use the network or the dynamic linker are
  refused with a sentence, and `--check-config` exits non-zero naming the form.

  Move such work out of the config (a mode or a script is the place for it).
- **Includes are confined.**

  `anansi-include` takes a path relative to the including file and inside the
  configuration root (the directory of the top level file you named); an
  absolute path, a `..` that leaves the root, and a symlink pointing outside are
  refused with both paths named.

  A v0.4 config that included an absolute path must be rewritten relative.
- Unknown settings were already reported rather than fatal and still are.

# The public Scheme surface

`(anansi api)` is the only stable import (invariant 10), as `(navigisto api)` was.
Since v0.4:

- **removed**: `navigisto-version` (renamed `anansi-version`).

  No other public name was removed: the export list is otherwise strictly
  additive (133 names added, covering the window, tab and visit-tree records,
  the prompt, the keymap, the modes and hooks, bookmarks, the crawl and the job
  registry, downloads, the privacy store, passwords and the proxy).
- **commands**: none were removed; 37 were added (tabs, find, modes, jobs,
  bookmarks, the crawl and the sitemap, downloads, the privacy and password
  commands, the proxy commands, save-page, and the engine capability matrix's named refusals).
- **modes**: the shipped modes are declared with `#:capabilities` now, and
  `describe-mode` prints what a mode declares.  A v0.4 mode that only declared
  commands, keys and hooks keeps loading.

# The contracts a script may see

| Contract | v0.4.0 | now |
| --- | --- | --- |
| host/core socket | protocol 1 | protocol 1 (additive: new methods and events) |
| policy bundle | version 1 | version 3, decoded strictly (unknown section ignored, unknown version refused by name; carries allow rules, request matchers and content site scopes) |
| window state line | (not versioned) | version 1: `{"version":1,"chrome":{...},"panes":[...]}` (docs/port-contract.md) |
| history/session/bookmark/outline files | their own s-expressions | the same, each with a version in its envelope |

# Checklist

1. `mv ~/.config/navigisto ~/.config/anansi` (and the cache, data and state
   directories the same way), or point `ANANSI_CONFIG`/`ANANSI_CEF` at the old
   ones.
2. In `config.scm`: `navigisto!` → `anansi!`, `navigisto-include` →
   `anansi-include`; make includes relative; move any process/file work out of
   the file.
3. In scripts and wrappers: `NAVIGISTO_*` → `ANANSI_*`; `navigisto` binaries →
   `anansi`, `anansi-host`, `anansi-window`.
4. In your own modes: import `(anansi api)` instead of `(navigisto api)` and use
   `anansi-version`.
5. Run `anansi --check-config` (it now refuses what the sandbox refuses) and
   `maak ci` if you keep a checkout: the docs gate and the version checks are the
   same ones the tree runs on itself.
