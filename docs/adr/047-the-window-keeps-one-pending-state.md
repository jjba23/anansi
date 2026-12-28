# ADR-047 — the window keeps one pending state, and one ending

- Status: accepted
- Date: 2026-12-05
- Milestone: M1 (M1-01's window, the other half of ADR-046)
- Related: ADR-043 (the window is a process), ADR-044 (page pixels in the window),
  ADR-046 (the state pipe never waits)

## Context

ADR-046 made the **host's** side of the window's state pipe one slot and a
writer thread: a window that stops reading cannot freeze the session, and the
host keeps only the newest state.  The **window's** side was still an unbounded
`mpsc` channel.

The reader thread takes a line per state and sends it into the channel; the GTK
loop drains the channel on a sixteen-millisecond timeout.  A loop that wedges —
a slow frame, a breakpoint, a modal that never returns — stops draining, and the
reader keeps taking lines.

The channel then grows with the frame rate, so the host stays healthy and
bounded while the window's memory does not.

The state is last-one-wins for the same reason on both sides: a person can only see the
newest picture, so an older state nobody has taken is one that never needed to exist.

## Options

1. **A bounded `sync_channel(1)` with `try_send`.**

   When the slot is full the *newest* state is the one dropped, which is exactly
   the one the window should draw when it resumes; a blocking `send` instead
   stalls the reader behind a state nobody is taking.
2. **A second coalescing thread.** The reader still queues into the coalescer, and the
   window gains a thread to move messages from one queue to another.
3. **One mutex slot the reader replaces (chosen).** The reader never waits, and the GTK
   loop takes the newest state on its next poll, which it already performs.

## Decision

- **`Inbox` holds at most one state and at most one ending.**  The module is
  `host/crates/chrome/src/inbox.rs`, private to the crate.

  `Pending` is a `Mutex` over `Option<WindowState>` and `Option<Message>`, where
  the second can only be `HostGone` or `Invalid`.
- **A state replaces a state nobody took.** `offer(State)` overwrites the pending state;
  once an ending has been offered, later states are dropped, because the reader has
  already stopped at the line that ended the input.
- **The first ending wins.** The reader stops on a line it cannot parse and reaches the
  end of the input once, so there is normally one ending; keeping the first means a later
  write cannot turn a parse failure into a quiet host-gone.
- **`take` answers the state before the ending.**  The reader saw the state
  first, so the window still draws the last picture it was sent before it quits;
  the ending follows on the next poll.

  This is the old channel's order with the queue collapsed to its end.
- **No wake channel.** The GTK loop already polls every `POLL` (sixteen milliseconds);
  a condition variable or a wake pipe would add latency machinery for a delay nobody can
  see.
- **The reader is generic over `BufRead`.** `read_states` takes its lines from anything
  buffered, so the reader's newest-state-and-ending order is tested with a cursor, not a
  process; the binary passes its locked stdin.
- **A reader that dies without an ending ends the window.**

  The reader thread holds a guard that offers `HostGone` when it drops, so a
  panic or a teardown before either normal ending does not leave the window
  drawing a stale picture forever; the channel's disconnection arm had that job
  before.

  The first ending wins, so the two normal paths are unchanged.
- **Nothing else changes.** The wire, the page surface, the input path, the host's
  `StatePipe` and the window's exit paths are unchanged.

## Consequences

- **A wedged GTK loop leaves one state and one ending.**

  However many lines the reader takes, the inbox holds one state plus one ending
  -- the same latest-wins shape as ADR-046 on the host side -- so the window's
  memory does not grow with the number of states the host sends.

  The host's pipe stays clear because the reader still drains it.
- **The newest state is the one drawn.** A state in the middle is not lost in a way
  anybody could see: it was replaced by a newer picture before the window looked.
- **The last state before the end is still delivered.**

  A host that closes its pipe after a state, or a line the parser refuses, is
  processed after that state; the window draws it, then quits on the next poll
  with the parser's reason when there is one.
- **One lock per poll.**  The reader holds the lock only while replacing an
  `Option`; the loop holds it only while taking one.

  Neither side waits on the display, the network or the other side.
- **Tests.**

  The inbox has tests for a newer state replacing an untaken one, a consumer
  that takes nothing after a thousand offers, a producer thread that finishes
  with no consumer, the ending following the last state, a state after an ending
  being dropped, and the first ending being the one kept.

  The reader has tests with a cursor for the newest state then `HostGone`, for
  stopping at an invalid line before the valid line that follows it, and for a
  reader guard dropped with a state pending: the state is drawn and then the
  window ends.

## What this does not decide

The host's state pipe (ADR-046), the page surface (ADR-044) and the page input path
(ADR-045) are unchanged. If a future window needs to acknowledge states for flow control,
that is a different wire and a different decision. The GPU import and damage rectangles
(ADR-034) are still open.
