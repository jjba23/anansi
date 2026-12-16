# ADR-056 — KeePassXC is a CLI adapter with an injected unlock command

- Status: accepted
- Date: 2026-12-12
- Milestone: M5-03 (the password adapter), with M6-01
- Related: ADR-054

## Context

ADR-054 left a KeePassXC adapter open and described KeePassXC as "a database
behind a daemon".  There are two ways to reach it.  The browser-integration
protocol talks to a running KeePassXC over a local socket and encrypts every
message with a key agreed during an association dialog; it needs a daemon, a
socket, an association UI and a NaCl implementation in the core.  The
`keepassxc-cli` program is stateless: every command opens the database, reads
its password, does one thing and exits.  It needs no daemon and no new crypto,
and it fits the backend protocol ADR-054 already defines.

The cost of the CLI is the database password.  `keepassxc-cli` has no
`--pw-stdin` option; it reads the password from the terminal or from a pipe.
The core has no secure prompt, and a master password in an argument list would
be visible in a process list.  The adapter therefore takes an unlock thunk from
its caller and writes the answer to standard input.  The program supplies that
thunk from a configured command, so the person can wrap `secret-tool`, `gpg`,
`pass` or any other unlock tool in a script.

## Decision

**The backend is `make-keepassxc-backend`.**  It takes a runner, the database
path, an optional password thunk and an optional key-file path, and returns the
same `password-backend` value the session already consumes.  The runner is
called as `(runner MODE ARGUMENTS STDIN)` and answers `(STATUS . OUTPUT)`; a
test supplies a scripted runner, so no daemon, database or `keepassxc-cli`
installation is needed to prove the adapter.

**The layout is the one `pass` uses.**  Entries live under the group
`web/SCHEME/HOST[:PORT]`, and the entry title is the user name with a slash, a
backslash and a control character replaced by `-`.  The `UserName` attribute
keeps the exact login, so cleaning the title never changes what is filled.  The
scheme and a non-default port stay in the group, so an http login and an https
login on one host cannot overwrite each other.

**The commands are the CLI's own.**  `ls -R -f -q DATABASE GROUP` lists the
entry paths; a line ending in `/` is a group.  `show -q -s -a UserName -a
Password DATABASE ENTRY` reads the two attributes, one per line in that order.
`show -q -a Title DATABASE ENTRY` is the existence test and does not put the
secret in the output.  A save uses `edit` when the entry exists and `add` when
it does not, with `-u USERNAME --url ORIGIN -p`.  `add` does not create groups,
so a new origin's `web`, `web/SCHEME` and `web/SCHEME/HOST[:PORT]` groups are
made in order with `mkdir -q`; an existing group answers status 1, which is not
an error.  A key file is `-k PATH`; a database with no password uses
`--no-password`.

**The master password is never an argument.**  For a read, standard input is
the database password and a newline.  For `add` or `edit`, it is the database
password, a newline, the entry secret and a newline; `-p` makes the CLI read the
second line as the new entry password.  A password with a newline is refused
before the process starts, because the CLI would read it as two answers.  A
missing `keepassxc-cli` is status 127 and becomes a named refusal, as does a
locked database or a missing entry.

**The program selects it by configuration.**  `keepassxc-database` is the
`.kdbx` path; an empty path keeps the shipped `pass` backend.  `keepassxc-key-file`
is the optional key file.  `keepassxc-password-command` is an executable that
prints the database password on its first stdout line; it is run with no shell
and no arguments, and an empty value means the database has no password.  A
command that fails or prints nothing is a refusal, not an empty password.

## Alternatives considered

- **Speak the browser-integration protocol.**  It avoids the master password
  because the daemon is already unlocked, but it needs a running daemon, an
  association dialog, a socket and a NaCl implementation.  That is a different
  project from one backend, and it cannot be tested without a daemon or a
  faithful fake of its crypto.
- **Parse the KDBX file in the core.**  The format is encrypted and versioned;
  a parser would be a second password manager, not an adapter.
- **Put the master password in an argument or an environment variable.**  An
  argument is visible in a process list; an environment variable is visible to
  the same user and is easy to leak into a child.  A pipe is the narrowest
  channel the CLI offers.
- **Use a key-file-only database.**  That works, and the adapter supports it,
  but it cannot be the only shape: most KeePassXC databases have a password.

## Consequences

A person with `keepassxc-cli` installed can point anansi at a database, keep the
same fill, save and list commands, and read the entries in KeePassXC itself.
The tests need no daemon and no database: a scripted runner proves the argv,
the stdin and the refusals.  The master password is a string in the core's
memory while a command runs and travels through a pipe; it is never written to
the privacy file, history, a message or an argument list.  The unlock command is
trusted configuration, and its output is the one secret the core reads from a
process.  TOTP, attachments and the browser-integration daemon are not part of
this adapter.  The CEF page run remains M6-01 work.

## References

- `core/anansi/password.scm`, "The KeePassXC backend"
- `core/anansi/core.scm`, `keepassxc-runner` and `configured-password-backend`
- `core/tests/veritas/unit/password.scm`
- `core/tests/veritas/unit/pass-runner.scm`
- ADR-054: passwords are an origin-keyed model with an injected backend
