# ADR-105 — 1Password is a CLI adapter that keeps the secret on standard input

- Status: accepted
- Date: 2026-12-30
- Milestone: M5-03 (the password adapter), with M6-01
- Related: ADR-054, ADR-056

## Context

ADR-054 defines an origin-keyed credential and an injected password backend,
with `pass` as the first adapter and ADR-056 as the KeePassXC adapter.  A person
who keeps logins in 1Password needs the same fill, save and list commands over
that vault.

The 1Password CLI, `op`, signs in through the desktop app, a service-account
token in the environment or an `op signin` session.  The core must not read or
store a 1Password account password, and it must not put an item's password in an
argument list where another process can see it.

`op item create` and `op item edit` accept an item JSON template on standard
input.  The official CLI documentation warns that assignment statements on the
command line expose sensitive values, and documents `op item create ... -` and
piped input to `op item edit` as the safe path for fields.

## Decision

**The backend is `make-onepassword-backend`.**  It takes a runner and an optional
`vault` keyword, and returns the same `password-backend` value the session
already consumes.  The backend's name is `onepassword`.

The runner is called as `(runner MODE ARGUMENTS STDIN)` and answers
`(STATUS . OUTPUT)`; it supplies the `op` executable.  Reads use mode `read`;
create and edit use `write-read`, because `op` reads the item JSON to end of
standard input and answers with JSON that carries the new item's ID.  The core's
`program-runner` opens separate input and output pipes for `write-read` and
closes standard input after writing, rather than inheriting or leaking the
command's output.  A test supplies a scripted runner, so no 1Password account or
`op` installation is needed to prove the adapter.  The core's `op-runner` is the
only place that names `op`.

**Listing is origin-keyed.**  `op item list --categories login --format json`
supplies the login item IDs and summary URLs in the selected vault (or the
account's default vault when no vault is named).  A summary whose URLs already
name another site is skipped before its fields are read; the rest are read with
`op item get ID --format json`.  A summary without URLs is read to check its
fields.  An item belongs to a credential only when one of its website URLs
canonicalises to the requested origin.  The built-in username and password fields supply the
credential, and the list is sorted by user name.  The item ID is the
credential's backend name.  A login item without a usable username and password
is not a credential.

**Saving edits the matching item or creates a new Login item.**  An existing
item for the same canonical origin and user name is updated with
`op item edit ID`; its full item JSON is updated on standard input, so fields
outside the login fields are preserved.  When no item matches, `op item create`
is called with `--url ORIGIN` and `-`; its item JSON template on standard input
sets the title to `ORIGIN (USERNAME)`, category `LOGIN`, website origin and the
username and password fields.  The server's returned item ID becomes the saved
credential's name.

**The secret never travels in an argument.**  Both create and edit put the item
JSON, including the password, on standard input.  Only the vault, origin, item
ID and the `op` subcommand are arguments.  `op` handles sign-in itself; anansi
never reads, stores or passes `OP_SERVICE_ACCOUNT_TOKEN` or a session token.

**The program selects it by configuration.**  A non-empty `onepassword-vault`
selects the adapter.  A KeePassXC database still wins when both rows are set;
with neither row set, `pass` remains the shipped default.

**Failures are named refusals.**  Status 127 is a missing `op` executable.  A
non-zero list, get, create or edit is a locked or signed-out CLI refusal with
the status.  Malformed JSON and a create response without an item ID are refused
without echoing output that might contain a secret.

## Alternatives considered

- **Use assignment statements on the command line.**  That is the shortest command,
  but 1Password's own documentation warns that arguments are visible to other
  processes on the machine.

  A secret belongs in the item JSON template on standard input.
- **Use `op read` with a secret reference.**  That reads one field, but it does
  not list login items for an origin and cannot save an edited or new item.
- **Use the 1Password browser extension or Connect API.**  That adds a second
  service, network credentials and an extension surface; the CLI is the same
  shape as the existing adapters and works with any sign-in `op` already uses.
- **Store the 1Password account password in a config row and call `op signin`.**
  The core has no secure prompt, and a password in config or an argument would
  be a second secret store.  `op` already has desktop-app integration, service
  accounts and sessions.

## Consequences

A person with `op` installed and signed in can set `(anansi! 'onepassword-vault
"Private")`, keep the same fill, save and list commands, and read the entries in
1Password itself.  The adapter needs no daemon and no network code in the core;
the tests prove the argv, the stdin, the JSON template and the refusals with a
fake `op` CLI.

The item JSON edit path has a documented limitation: 1Password CLI does not
support passkeys in JSON item templates, so updating an item that carries a
passkey can replace it.  The adapter edits only the matching username and
password fields on standard input, but it cannot bypass that CLI rule.

The secret is a string in the core's memory while a command runs and travels
through a pipe.  It is never written to a message, a privacy file, history, the
configuration or an argument list.  `op` remains responsible for its own
account authentication and its local cache.

## References

- `core/anansi/password.scm`, "The 1Password backend"
- `core/anansi/core.scm`, `op-runner` and `configured-password-backend`
- `config/key-specs.scm`, `onepassword-vault`
- `core/tests/veritas/unit/password.scm`
- `core/tests/veritas/unit/pass-runner.scm`
- ADR-054: passwords are an origin-keyed model with an injected backend
- ADR-056: KeePassXC is a CLI adapter with an injected unlock command
