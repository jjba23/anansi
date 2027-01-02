# ADR-114 — the filter-list refresh is a supervised job

- Status: accepted
- Date: 2027-01-02
- Milestone: issue #60, the adblock filter-list refresh
- Related: ADR-103 (adblocking is a filter list compiled by the core), ADR-061
  (the crawl owns its queue), ADR-095 (the host keeps no table of its own)

## Context

ADR-103 made ad blocking a mode over the pure `(anansi adblock)` compiler and
`adblock-lists` local files.  The compiler does no I/O, the mode's producers do
no network I/O, and the policy bundle is compiled from what the files hold.  A
real user, however, does not hand-maintain EasyList: filter lists change daily
and the URLs that publish them are the durable source.  A fetch therefore has
to exist, but it cannot live in the mode's compile path or in a hidden hook: the
browser's promise is that a request never runs Scheme and a policy compile never
touches the network.

## Options considered

- **Fetch inside the mode or the compile path.**  Rejected: it puts a network
  request on a policy compile and gives a mode a hidden fetch the user never
  asked for, against ADR-103 and invariant 12.
- **A daemon or an automatic schedule.**  Rejected for this slice: the browser
  has no scheduler consent model, and an unattended download is a network action
  a person should ask for.  The command is explicit today; a schedule can be one
  later job if a timer exists.
- **Overwrite the destination directly, or download to `/tmp` and copy.**
  Rejected: a killed or failed fetch would truncate the list a reader trusts,
  and a rename across directories is not atomic.  The destination's directory is
  where the temporary file must live.
- **Read a response without a cap.**  Rejected: a filter list is untrusted data
  and an unbounded body is a memory exhaustion path; araneola's bounded read
  already exists for the crawler.
- **Accept any URL scheme.**  Rejected: a filter list refresh is an HTTP or
  HTTPS GET, and a `file://`, `ftp://` or bare value is refused by name before a
  request instead of guessed at.
- **Persist the last refresh in a new state file.**  Rejected for this slice:
  the job record already knows how the run ended, and adding its two moments
  lets `adblock-prompt` show the last refresh time and result without a second
  file every session would have to agree about.

## Decision

**The filter-list refresh is an explicit supervised job: `adblock-update` asks
the host for the `fetch-list` kind, and the job child downloads the configured
HTTP(S) listings with a per-URL timeout and size cap, writing each destination
atomically only after the whole response arrived.**  Issue #60 implements the
first slice.

- **Configuration rows.**  `adblock-sources` is a string-list of `"URL = PATH"`
  entries (default `()`), `adblock-timeout` is the per-request seconds
  (integer 1-600, default `30`) and `adblock-max-bytes` is the response size cap
  (integer 1024-104857600, default `5242880`).  `--check-config` refuses a
  malformed row or a non-HTTP(S) URL by name through `(anansi list-source)`, the
  same parsing rule the child applies again.
- **The command and the kind.**  The adblock mode defines `adblock-update` on
  `C-c F`.  It reads the three rows, joins the source entries newline-separated
  into the `source` argument and passes `timeout` and `max-bytes`, asking the
  host for a `fetch-list` job; a session with no source row refuses by name.  The
  host's kind table (`KINDS`) learns `fetch-list`: `source` is a newline-separated
  list whose non-empty rows each become a repeated `--source` flag, and
  `timeout` and `max-bytes` are optional `--timeout` / `--max-bytes` values.  The
  launcher turns them into `ANANSI_FETCH_LIST_SOURCES`, `ANANSI_FETCH_LIST_TIMEOUT`
  and `ANANSI_FETCH_LIST_MAX_BYTES` and execs the core's `fetch-list` action.
- **The child's download.**  `(anansi list-refresh)` parses each row, refuses a
  non-HTTP(S) URL or malformed row by name, fetches through the araneola wrapper
  with `#:timeout` and araneola's limit one byte above `max-bytes` (so a body of
  exactly the cap is complete and a larger one is marked `truncated?`), and
  refuses a timeout, an HTTP error, an oversized response and a write failure
  with a sentence naming the URL and the reason.  A successful body goes through
  `write-atomic-file!`: temporary file in the destination's directory, mode 0600,
  rename over the destination.  A failed fetch, a refused URL, an oversized
  response and a failed write all leave the previous file untouched.
- **Progress, cancellation and exit.**  The child prints one JSON progress line
  per row (`fraction`, a message naming the destination and result) and a final
  summary line; a person's SIGINT or SIGTERM sets a flag polled before each row,
  so a cancelled job keeps the lists already written, and the supervisor's cancel
  path still ends it as `cancelled`.  Every row succeeding exits 0; any failure
  exits 1 and the final sentence names every failure.  The host's time budget is
  sixty seconds plus one timeout per source, and its URL budget is the row count.
- **No remote code.**  A downloaded list is data: it is written as bytes and read
  by the pure `adblock-compile` on the next policy compile.  The mode's stamp
  cache keys on each list file's modification time and size, so a replaced file
  recompiles on the next compile without any change to the compiler.
- **The last refresh in the prompt.**  A job record carries its start and finish
  moments in seconds since the epoch (`job-started`, `job-finished`), and
  `(anansi api)` exports those readers, `job-status`, `job-summary`,
  `job-message`, `job-reason` and `job-registry-latest` so the mode can read the
  newest `fetch-list` job without a private API (ADR-100).  `adblock-prompt` lists
  the configured source rows and a last-refresh row: "No filter-list refresh yet",
  a running job with its start moment, or the finished, failed, cancelled or
  budget status with its UTC finish moment and the host's sentence.  The row is
  derived from the session's job registry; no new state file exists.
- **A person's CLI.**  `anansi fetch-list --source "URL = PATH" [--source ...]
  [--timeout SECONDS] [--max-bytes BYTES]` is the same child by hand.  The
  subcommand requires at least one `--source` and leaves the optional bounds to
  the core's key-spec defaults when they are absent.

## Consequences

- A user configures `adblock-sources` once and refreshes daily lists with one
  command or `C-c F`; `adblock-lists` still names the files the mode compiles, so
  a list can be downloaded to the same path it is read from and a hand-managed
  list can live beside refreshed ones.
- Failure is safe by construction: the old list is the fallback on every refusal
  path, and a cancelled or killed job never publishes a half-written file.
- The limits are named and visible: a malformed row, a non-HTTP(S) URL, an
  oversized response, a timeout and an HTTP failure each produce their own
  sentence in the job's message and in the child's standard error; the child
  prints no list content and runs no script.
- The host's kind table grows by one row and one argument shape, and the core
  gains one action and one pure module; no engine adapter, protocol method or
  schema field changes.  The mode still declares only `network` and
  `filesystem`, and the fetch happens in the supervised child, not in the mode.
- Tests: `core/tests/veritas/unit/list-refresh.scm` proves row parsing, atomic
  replacement, the old file kept on failed, oversized and non-HTTP rows, progress,
  cancellation, the summary and a local HTTP server download; `modes.scm` proves
  `adblock-update`'s `job.start` arguments, the source and last-refresh prompt
  rows and the stamp-cache recompile; `config.scm` proves the three rows and
  their findings; `job.scm` and `api.scm` prove the job moments and readers.
  On the host side `anansi-host`'s `jobs`, `config_cli` and `launcher` tests prove
  the `fetch-list` kind table, argv shape, CLI parsing and child variables.
