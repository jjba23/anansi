# ADR-057 — Clearing site data reports what it cleared, and downloads are never executable

- Status: accepted
- Date: 2026-12-12
- Milestone: M5-05 (clearing site data and safe downloads)

## Context

M5-05 asks for storage clearing and download safety, and its done-when is two
facts: the blocklist's rules round-trip through the policy bundle, and clearing
reports what it cleared.  Three things must not be true when it lands.  A clear
must not touch a site the person did not choose.

A clear must not answer "done" without a count, because an empty store and a
failed clear would then read the same.  And opening a downloaded file must not
run a program a page chose.

Site data is the engine's, not the core's: cookies, local storage, the HTTP
cache and service-worker registrations live in the engine's profile.  The core
owns policy -- which origin to clear, and what to say about it -- and the engine
owns the store and the deletion.

That is the same split as the proxy context (M5-04), and this adapter matrix is
not symmetric: the scripted double can model a store, Chromium needed a storage
protocol this adapter did not speak at the time, and an engine that cannot must
say so by name.

Downloads are files on disk that the host chose the name and directory for. The
core reads the host's report, the host holds the opener, and a client can reach
the host's `download.open` without going through `M-x`.

## Decision

**`storage` is the engine capability, and a clear answers counts.**
`EngineCapability::Storage` gates
`Engine::clear_storage(view, origin) -> StorageReport`.

The report has four counts -- cookies, local-storage keys, cache entries and
service-worker registrations -- and zero is an answer.

An engine that cannot clear returns `EngineError::Unsupported` naming `storage`;
it must not answer an empty report, because that would tell a person their site
data was cleared when the engine cleared nothing by design.

The trait's method takes the view because an engine may scope the clear to the
view's request context, even though a profile's cookies are usually shared.

**The wire carries one canonical origin.**  `view.command clear-storage` has one
argument, `origin`: http or https, a host and an optional port, with no path,
query, fragment or user name.

The core sends the canonical origin its privacy model already computes, and the
host validates it again because a clear is destructive and must hit exactly the
site the person saw.  The answer echoes the origin and the four counts under
`cookies`, `localStorage`, `cache` and `serviceWorkers`.

**The core names one origin and leaves a sentence.**  `M-x clear-storage` takes
no argument: it uses the focused page's origin, asks the focused window's view,
and writes "cleared 3 cookies, 1 local storage entry for https://example.org" to
the echo area and *Messages*.

A page with no http or https origin refuses before any request, and a window
with no view has no engine to ask.  The command is explicit and does not open a
confirmation prompt; its docstring says that it signs the person out, and
history, bookmarks and passwords are untouched.

**The mock proves the contract; Chromium clears a real origin.**  The scripted
double seeds site data with `MockEngine::with_site_data`, empties it on a clear,
records the origin and answers the counts; a second clear answers zero.

The conformance suite checks that an engine claiming `storage` accepts a
canonical origin and that a refused engine names `storage`.

The CEF adapter clears the view's cookies through its request context and the
page's local storage, Cache Storage and service workers through a page script,
and answers the four counts (M6-01).  The `cache` count is Cache Storage, not
the profile's HTTP cache; the amendment at the end of this note records why.

**An executable download is refused twice.**  `(anansi download)` has a closed
list of executable and installer extensions and a `download-safe-to-open?`
predicate.  `M-x download-open` offers only safe completed files and names the
executable ones when that is all it has; the *Downloads* row says why.

The host checks the same names in `Downloads::open_target`, so a client that
calls `download.open` directly cannot start one either.  `download.reveal` still
shows the file's directory, where the person decides.

## Alternatives considered

- **Clear the site from a page script through `evaluate`.** It cannot remove
  HttpOnly cookies, the HTTP cache or every service worker, so it would clear
  some of the site and claim all of it.
- **Keep cookies in the core.** They are the engine's profile, and a second
  copy would leak, drift and fight the engine's own cookie policy.
- **Clear every origin at once.** It is not what "clear this site" means, and
  it would sign a person out of every site from one command.
- **Answer `Ok` with no counts.** A person would not be able to tell an empty
  store from a clear that failed, which is exactly the fact M5-05 asks for.
- **Ask for confirmation in a prompt.** The command is already explicit and has
  no argument; a prompt would add a second way to read the same sentence, and
  the counts are the confirmation the milestone asks for.
- **Refuse executables only in the core.** A client can call `download.open`
  without the core, so the rule must also live beside the opener.

## Consequences

- A clear is immediate and per origin. There is no "clear everything" command
  and no allow list for executable downloads.
- Chromium clears one origin in the browser: cookies through the request
  context's cookie manager, and local storage, Cache Storage and service workers
  through a page script.  Cache Storage is the `cache` row.

  The profile's HTTP cache has one instance for every site, so this clear leaves
  it alone; quitting anansi and deleting the whole Chromium profile remains the
  way to remove it, and that clears every site.  The manual says so.
- A download's extension is the safe name the host wrote, not the server's
  `Content-Type`. A file renamed after download is outside the rule, because
  the browser no longer controls it.
- The blocklist's rules reach the bundle and its prompt lists them.

  The core sends the decoded bundle to the host as `policy.set` after the
  handshake and after each config reload; the host applies it to open, new and
  resumed views before their first navigation.

  The CEF adapter applies a rule in its resource request handler, and real tests
  prove that a blocked subresource never reaches its listener and that the
  policy request arrives before the first view (M6-01).

## Amendment: M6-01 clears a real origin (2026-12-13)

This note originally said a Chromium clear was refused by name and that the
blocklist's bundle did not reach the engine.  M6-01 changed both.

The clear now runs in the browser: cookies are visited and deleted through the
view's request context, and the page clears its own local storage, Cache Storage
entries and service-worker registrations.  The four counts are the engine's
answers.

The `cache` row is **Cache Storage**, not the HTTP cache.  The note's
alternatives and the early wording named "the HTTP cache", but Chromium has no
per-origin API for its HTTP cache: one profile cache holds every site, and
clearing it would reach sites the person did not name.

The implementation therefore counts and deletes the per-origin store that a page
can enumerate, and the manual states that the profile HTTP cache is untouched.

The proof is a real Chromium test that serves a page on a local origin with two
cookies, two local-storage keys, one Cache Storage entry and one service worker;
it requires the clear to answer `2, 2, 1, 1`, the page to hold no local storage
or cookie afterwards, and a second clear to be empty.

The conformance check now loads that page's origin instead of asking a blank
view to clear `https://example.org`. The clear names each cookie as well as
passing the URL: CEF's URL-only delete removes host cookies but not domain
cookies, and both are the site's data.

The blocklist's decoded bundle now travels as the closed `policy.set` method
from the core to the host, after the handshake and again after `reload-config`.
A mode enable or disable, and a focus move, also send it when the intercept
rules change; a session with no intercept rules sends no extra policy traffic.

The host stores the rules and gives them to open, new and resumed views, and the
CEF adapter applies them in its resource handler.

The Tor exit was checked with a temporary Tor 0.4.8 daemon on
`127.0.0.1:9050`: `maak tor-exit` reached `check.torproject.org` through the
exit and required `"IsTor":true`. With no daemon the task still prints its named
skip and exits 0, so the check is not claimed when it did not run.
