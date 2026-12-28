# ADR-042 — the CEF thread is the host's main thread, and serve mode's runtime is not

- Status: accepted
- Date: 2026-12-04
- Milestone: M0 (unblocks the second half of M0-06)
- Related: ADR-009 (CEF process model), ADR-041 (the CEF distribution)

## Context

`host/crates/engine-chromium-cef` now drives a real browser and passes
`maak cef`, but the host does not call it: `ANANSI_ENGINE=chromium` still
answers `capability-missing`. The blocker is not the adapter but the thread.

CEF must be initialised on, pumped on, and called from **one thread**: its
message loop is not thread-safe, and `browser_host_*` calls made from another
thread are undefined behaviour.

`anansi-host` is `#[tokio::main]` today, which builds a *multi-threaded*
runtime: a request handler may run on any worker thread, and with the
current-thread scheduler removed there is no thread the adapter can rely on.

README.md the concurrency says engine control runs on per-engine async tasks and
that "the view backend never awaits them" — that rule is about *not blocking the
frame path*, not about which OS thread the calls land on, but the two have to be
reconciled before the adapter can be wired.

Three shapes were considered.

## Options

1. **A dedicated CEF thread with a command channel.**  The main thread is the
   runtime; a spawned thread initialises CEF and owns every browser, and the
   host marshals each engine call through a channel with a oneshot reply.

   Correct, and it keeps the runtime as it is, but it buys nothing today: every
   call would pay a hop, and the CEF thread would still be a thread the host has
   to supervise, with its own shutdown ordering and its own failure mode.
2. **CEF's multi-threaded message loop** (`multi_threaded_message_loop=1`, the
   Windows-only mode where CEF owns its own UI thread). Not available on Linux, and
   the adapter needs the external pump to answer synchronously anyway.
3. **The main thread is CEF's thread, and serve mode runs a current-thread
   runtime on it.**

   The process calls `bootstrap()` first, then builds
   `tokio::runtime::Builder::new_current_thread()`, so every task — and
   therefore every engine call — runs on the thread CEF was initialised on.

   The adapter's existing rule holds: `drain_events` and `take_frame` turn the
   loop, so a host that polls is a host that keeps the browser alive.

## Decision

**Option 3.** The host's main thread initialises CEF when the environment asks
for Chromium, and serve mode runs a current-thread runtime on that same thread.

No engine call is ever made from a thread the adapter did not initialise on, and
the invariant is checkable: the adapter can assert the thread and refuse a call
made from anywhere else.

Consequences that are part of the decision, not accidents of it:

- **A blocking engine call blocks the loop**, so every engine call the host
  makes takes a deadline (invariant 5) and the adapter's waits are bounded by
  `DEADLINE`.

  This is the same bargain a GTK main loop makes, and it is why the frame path
  is not on it: the backend presents what `take_frame` returned and never calls
  into CEF itself.
- **`null` and `mock` are unaffected.** With `ANANSI_ENGINE=mock` or unset, the
  runtime stays multi-threaded, because the scripted double has no thread
  affinity and the existing tests rely on the scheduler they already use.
- **The frame path stays free of Scheme.** Nothing here lets a view backend reach
  the core; the pump is the engine's own loop, not a callback into Lisp
  (invariants 2 and 3).
- **A later native GTK loop integrates by pumping CEF from the same loop.**

  If M1/M8 put the GTK main loop on the main thread, that loop calls
  `cef::do_message_loop_work()` where it idles; the runtime then moves to a
  worker and engine calls marshal to the main thread — which is option 1,
  deferred until there is a toolkit that demands it.

## What this does not decide

Video under OSR (M0-06's remaining capability claim), the conformance suite's
`ChromiumDriver` (which cannot run inside libtest for the same thread reason and
will be a `harness = false` binary), and the bake-off's numbers (M0-11, ADR-034).
Those are tasks, not decisions.
