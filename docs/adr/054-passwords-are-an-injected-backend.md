# ADR-054 — Passwords are an origin-keyed model with an injected backend

- Status: accepted
- Date: 2026-12-12
- Milestone: M5-03 (the password manager), with M6-01's password fill
- Related: ADR-053, ADR-056

## Context

M5-03 asks for a password manager with an external backend (`pass` or KeePassXC)
and autofill through a content script.  Three things must not be true when it
lands.  The core must not resolve a password-store path or name an executable
outside one adapter.

A secret must not travel in an argument list, a message, a prompt row or a
release note.  And a page script must not submit a form or interpolate a user
name into code.

A password store is also something a person already has. `pass` is a tree of
files with an optional `PASSWORD_STORE_DIR`; KeePassXC is a database behind a
daemon. A core that understood either shape would be a core that cannot exist
without it, and the same core must run in a test with no store at all.

## Decision

**The model is a value keyed by canonical origin.**  `(anansi password)` defines
a `<credential>` as an origin, a user name, a secret and the backend's entry
name.  The origin is canonicalised by `(anansi privacy)`'s `url-origin`, so
`https://Example.COM/login?next=1` and `https://example.com/` are one login.

The user name and secret are one non-empty line each: `pass` stores the first
line as the password, so a newline would split one entry into two.

**The backend is injected.**  `make-password-backend` takes a name, a `list`
procedure and a `save` procedure.  `make-session` takes `#:password-backend`,
and `main` passes the shipped `make-pass-backend`.

A session made with no backend refuses the password commands by name; a test
hands over a closure.  A backend failure is a `password-error` with a sentence,
which the session turns into the command's own error.  The core therefore has no
password-store global and no compile-time dependency on `pass`.

**The `pass` adapter is a convention, not a parser of pass internals.**  An
entry is `web/SCHEME/HOST[:PORT]/USERNAME`: the scheme and a non-default port
are part of the origin, so an http login and an https login on one host do not
share an entry.

`pass ls web/SCHEME/HOST[:PORT]` supplies the names, `pass show` one entry, and
`pass insert -m -f PATH` saves it.  The secret goes to standard input; only the
entry path is an argument, so the secret is not visible in a process list.

The adapter never resolves `PASSWORD_STORE_DIR`: `pass` does, exactly as it does
outside anansi.  A missing executable is status 127 and a locked store is a
non-zero status; both become the same named refusal.

**Fill and save are page scripts through the existing command.**  The core does
not parse HTML.

`credential-fill-script` builds one JavaScript expression that finds the first
username/password pair using conservative selectors, sets the values through the
input prototype's native setter, and dispatches `input` and `change` so a
framework sees the change.

It returns `filled` or `no-login-form`; it never calls `form.submit`.
`credential-extract-script` returns `JSON.stringify({username, password})`; an
empty or missing field is refused before the backend is called.

Both scripts go through the host's existing `view.command evaluate`, so an
engine adapter that cannot evaluate says so instead of growing a second
protocol.  The two values are JSON string literals, so a quote in a user name
cannot end the literal.

**Three commands, no secret in the echo.**  `password-fill` fills one saved
login or prompts over several; `password-save` reads the form and saves it;
`password-list` shows the user name, origin and entry name.  None echoes the
secret.

All take no argument, so `M-x` reaches them.

## Alternatives considered

- **Put the password store behind a host RPC.**  The host would have to know the
  store and the metadata; the core would lose the model.

  The engine is already the only process that can read a page, and the core
  already owns policy (invariant 4).
- **Use a browser extension as the content script.**  That is a packaging and
  permission surface of its own, and it would not work for the mock engine or a
  headless test.

  An injected expression through `evaluate` is the smallest bridge, and M6-01
  can replace it if a real page needs a persistent script.
- **Let Chromium's password manager save and fill.** Then the store is the
  engine profile's, the command surface disappears, and the same rules cannot
  apply to another engine.
- **Parse `pass`'s free-text metadata fully.** A store has no schema to parse
  against; the reader keeps the first line and an optional `username:` line, and
  refuses what it cannot read by name.

## Consequences

A mode can build a credential, list a fake backend, and assert the exact script
without a socket, an engine or a password store.  A person can fill and save
through `pass` from `M-x`, and the entries remain readable with `pass show`.

The cost is a narrow selector: a page that names its fields in another way
answers `no-login-form` rather than guessing, and the CEF page run remains M6
work.  The KeePassXC adapter is ADR-056.

The secret is a string in the core's memory while a command runs; it is never
written to the privacy file, history, bookmarks, a message or a process
argument.

## References

- `core/anansi/password.scm`
- `core/anansi/session.scm`, "Passwords: fill and save (M5-03)"
- `core/tests/veritas/unit/password.scm`
- ADR-053: permissions and certificate exceptions are one core store keyed by
  canonical origin.

## Update (2026-12-30)

ADR-105 adds a 1Password CLI adapter behind the same injected backend and
canonical origin key.  It takes an optional vault, lists Login items by website
origin, edits the matching item or creates a new one, and keeps the password in
an item JSON template on standard input rather than in an argument list.
