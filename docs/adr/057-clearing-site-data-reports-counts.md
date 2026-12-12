# 057 -- Clearing site data reports what it cleared, and downloads are never executable

## Status

Accepted.

## Context

M5-05 asks for storage clearing and download safety, and its done-when is two
facts: the blocklist's rules round-trip through the policy bundle, and clearing
reports what it cleared. Three things must not be true when it lands. A clear
must not touch a site the person did not choose. A clear must not answer
"done" without a count, because an empty store and a failed clear would then
read the same. And opening a downloaded file must not run a program a page
chose.

Site data is the engine's, not the core's: cookies, local storage, the HTTP
cache and service-worker registrations live in the engine's profile. The core
owns policy -- which origin to clear, and what to say about it -- and the engine
owns the store and the deletion. That is the same split as the proxy context
(M5-04), and this adapter matrix is not symmetric: the scripted double can
model a store, Chromium needs a storage protocol this adapter does not speak
yet, and an engine that cannot must say so by name.

Downloads are files on disk that the host chose the name and directory for. The
core reads the host's report, the host holds the opener, and a client can reach
the host's `download.open` without going through `M-x`.

## Decision

**`storage` is the engine capability, and a clear answers counts.**
`EngineCapability::Storage` gates
`Engine::clear_storage(view, origin) -> StorageReport`. The report has four
counts -- cookies, local-storage keys, cache entries and service-worker
registrations -- and zero is an answer. An engine that cannot clear returns
`EngineError::Unsupported` naming `storage`; it must not answer an empty report,
because that would tell a person their site data was cleared when the engine
cleared nothing by design. The trait's method takes the view because an engine
may scope the clear to the view's request context, even though a profile's
cookies are usually shared.

**The wire carries one canonical origin.** `view.command clear-storage` has one
argument, `origin`: http or https, a host and an optional port, with no path,
query, fragment or user name. The core sends the canonical origin its privacy
model already computes, and the host validates it again because a clear is
destructive and must hit exactly the site the person saw. The answer echoes the
origin and the four counts under `cookies`, `localStorage`, `cache` and
`serviceWorkers`.

**The core names one origin and leaves a sentence.** `M-x clear-storage` takes
no argument: it uses the focused page's origin, asks the focused window's view,
and writes "cleared 3 cookies, 1 local storage entry for https://example.org" to
the echo area and *Messages*. A page with no http or https origin refuses before
any request, and a window with no view has no engine to ask. The command is
explicit and does not open a confirmation prompt; its docstring says that it
signs the person out, and history, bookmarks and passwords are untouched.

**The mock proves the path; Chromium reports the gap.** The scripted double
seeds site data with `MockEngine::with_site_data`, empties it on a clear,
records the origin and answers the counts; a second clear answers zero. The
conformance suite checks that an engine claiming `storage` accepts a canonical
origin and that a refused engine names `storage`. The CEF adapter has no
Chromium storage protocol in this snapshot, so it declares `storage` as `No`
with a sentence and refuses `clear_storage` with the same sentence. M6-01 closes
that gap.

**An executable download is refused twice.** `(anansi download)` has a closed
list of executable and installer extensions and a `download-safe-to-open?`
predicate. `M-x download-open` offers only safe completed files and names the
executable ones when that is all it has; the *Downloads* row says why. The host
checks the same names in `Downloads::open_target`, so a client that calls
`download.open` directly cannot start one either. `download.reveal` still shows
the file's directory, where the person decides.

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
- Chromium refuses a clear by name until M6-01. This snapshot has no in-browser
  per-site clear there -- the address bar does not accept Chromium's internal
  settings scheme, and the profile is anansi's own -- so the only way to remove
  the data is to quit anansi and delete its whole Chromium profile, which clears
  every site. The manual says so.
- A download's extension is the safe name the host wrote, not the server's
  `Content-Type`. A file renamed after download is outside the rule, because
  the browser no longer controls it.
- The blocklist's rules reach the bundle and its prompt lists them. The CEF
  adapter now applies a rule in its resource request handler, and a real
  Chromium test proves that a blocked subresource never reaches its listener
  (M6-01). The host does not yet carry the decoded bundle from the mode to
  `Engine::set_intercept_rules`, so the configured blocklist still does not
  block in the running browser. That transport is the remaining M6-01 wire, and
  this note does not claim a blocklist that blocks.
