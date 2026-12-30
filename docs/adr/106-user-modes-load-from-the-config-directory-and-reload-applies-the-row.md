# ADR-106 — user modes load from the config directory, and reload applies the modes row

- Status: accepted
- Date: 2026-12-30
- Milestone: the extension path (user mode loading; after ADR-103 and v1.1.35)
- Related: ADR-079, ADR-103

## Context

ADR-103 and the extensions chapter make a mode the unit of extension: a file
that declares keys, commands, hooks and policy rules against `(anansi api)`.
Until now a mode could enter a session only through the program's
`#:install-modes` installer, so a person who wrote a mode had to edit the
checkout or build a custom launcher.  `docs/extensions.md` promised a drop-in
directory as the next step.

The configuration file already lives in a known directory, and the launcher
already resolves it: the platform configuration directory, a `--config FILE`
argument or `ANANSI_CONFIG`.  A user's modes belong beside that file, not in
the core's source tree.

Separately, `M-x reload-config` re-read the configuration and refreshed the
rows a mode reads, but the `modes` row acted only at start-up.  A mode turned on
or off by editing the row did not sweep across the buffers already open, and a
mode file added while the browser ran could not be loaded without a restart.

Mode files are Scheme in the core's process.  The configuration language's
allow-list sandbox (ADR-079) exists for a settings file that names values; a
mode defines procedures and uses the language, so the sandbox cannot apply to
it.  Installing a mode is a trust decision, like installing a package.

## Decision

**User mode files are a drop-in directory: `<config dir>/modes/*.scm`.**  The
configuration directory is the directory holding the configuration file a run
reads, or the platform configuration directory when the run has no file.  The
launcher resolves the directory once and passes it to the core as
`ANANSI_CONFIG_DIR`; the core uses the configuration file's own directory when
one is named, else `ANANSI_CONFIG_DIR`, and has no platform path of its own.
`make-session` takes `#:mode-directory` (a path or `#f`), so a custom launcher
or a test chooses the directory without the environment.

The loader in `(anansi mode-directory)` reads the `.scm` files in filename order
and skips hidden files and files that are not `.scm`.  Each file is a plain
Scheme script evaluated in a fresh module that has `(guile)` and `(anansi api)`
available and the session bound as `session`.  There is no `define-module` and
no exported installer: the file calls `define-mode`, `define-command` and
`define-key` directly, and defines its mode without enabling it.

**Each file loads once per session.**  The session keeps the canonical paths of
the files it loaded.  A missing directory is silent.  A file that cannot be
read or raises is one finding naming the file, the rest of the directory still
loads, and the failed file is not marked loaded, so a later reload tries it
again.  Evaluation is bracketed by a snapshot of the session's mode, command,
hook (with handler lists), preset and face registries; a file that raises restores
that snapshot, so definitions it made before the failure leave nothing behind
and a fixed file can define the same names on the next reload.  A file that
loaded is not evaluated again.

**Start-up order.**  The program installs its shipped modes first, then the
session loads the user mode directory, then applies the configuration's
`ui-preset` underlay and the `modes` row.  A user file can therefore define a
mode the row names or a preset the row names.

**Reload applies the `modes` row to every open buffer.**  A successful
`M-x reload-config` reads and applies the configuration as before, scans the
mode directory for new files, applies the `ui-preset` underlay, installs the
configuration, and applies the `modes` row to every buffer shown in any
window.  Modes the row added are enabled with their capabilities granted; modes
the row dropped that the row had managed are disabled; modes turned on by hand
and never named by the row stay on.  The session remembers the mode names the
row last managed, and a disable callback that fails keeps its name managed so a
later reload tries again.

A mode name the registry lacks is one finding, not one per buffer.  An
exception raised by an enable or disable callback is reported as a row in
`*Messages*` and the remaining modes and buffers still apply; an `ipc-error`
still propagates because the connection itself failed.  A core refusal or mode
refusal in a callback is rendered as the sentence it raised rather than raw
exception data, using the shared exception helper.  A failed configuration
reload changes nothing: it loads no new mode file and applies no mode row.

A session with no configuration file scans its mode directory on reload too and
reports that there is no file to apply, so adding a mode file under `modes/` and
running `M-x reload-config` works without a `config.scm`.

**User mode files are trusted Scheme.**  They run in the core's process and are
not subject to the configuration language's allow-list sandbox.  Capabilities
remain declarations and session grants: a manual `enable-mode` prompts for an
ungranted capability, while a mode enabled by the configuration's `modes` row
is the person's instruction and records the grant without asking.

## Alternatives considered

- **Load modes from Guile's module path or a site directory.**  That treats a
  mode as an installed module and needs a `define-module` and an exported
  installer in every file.  The configuration directory is already the place a
  person edits, and a plain script with `session` bound is the smaller contract
  for a file the core evaluates itself.
- **Evaluate user files in the configuration language's sandbox.**  A mode
  needs `lambda`, definitions and mutating its session's registries; the
  allow-list exists to keep a settings file from reaching the machine, not to
  run an extension.  The honest boundary is trusted code plus the capability
  record, not a second sandbox that cannot enforce the mode API.
- **Re-read every mode file on every reload.**  Re-evaluating a loaded file
  would refuse to define its modes again (a duplicate definition) and would
  reset module state a hook or command captured.  Loading new files once and
  requiring a restart to replace a loaded file is predictable.
- **Apply the `modes` row only to the focused buffer on reload.**  A mode is
  per buffer, so applying a configuration instruction to one pane would leave
  every other open page on the old set.  Sweeping all open buffers is what a
  reload of a browser-wide row means.
- **Disable every mode not in the row on reload.**  That would turn off modes
  the person enabled by hand with a toggle.  The session tracks only the names
  the row managed, so manual modes stay on.

## Consequences

A person can write a mode file under `~/.config/anansi/modes/`, name it in
`(anansi! 'modes '(calm-links))`, and start anansi; editing the row and running
`M-x reload-config` turns configured modes on or off across every open buffer
without a restart.  A new mode file appears on the next reload, and a broken
file is a named finding beside a working mode, not a failed start.

The core gains `(anansi mode-directory)` and three session fields: the mode
directory, the loaded canonical paths and the configured mode names last
managed.  `make-session`'s docstring and `config/key-specs.scm`'s `modes` row
describe the reload behavior; `core/tests/veritas/unit/modes.scm` and
`core/tests/veritas/unit/core.scm` cover the loader, the row, the fallback and
the reload, and the Rust launcher tests cover the `ANANSI_CONFIG_DIR` contract.

The limits are explicit: a changed loaded file is not re-read until restart,
there is no remote mode install and no sandbox for mode code, and a reload
still reports failures as rows rather than refusing the whole configuration.

## References

- `core/anansi/mode-directory.scm`, `core/anansi/session.scm`, `core/anansi/core.scm`
- `host/crates/anansi-host/src/config_cli.rs`, `host/crates/anansi-host/src/launcher.rs`
- `config/key-specs.scm`, `core/tests/veritas/unit/modes.scm`,
  `core/tests/veritas/unit/core.scm`
- `docs/extensions.md`, `docs/manual.md`, `docs/core.md`, `docs/security.md`
- ADR-079: the config language is an allow-list with a clock, and mode
  capabilities are declared and granted
- ADR-103: ad blocking is a standard filter list compiled by the core
