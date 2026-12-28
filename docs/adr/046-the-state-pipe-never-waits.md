# ADR-046 — the state pipe never waits, and a page names its frame

- Status: accepted
- Date: 2026-12-05
- Milestone: M1 (M1-01's window, hardened)
- Related: ADR-043 (the window is a process), ADR-044 (page pixels in the window),
  ADR-045 (page input crosses the window)

## Context

Two assumptions in the window path were true of a well-behaved window and false of one
that stopped.

**A write to a pipe is a wait.**  ADR-043's whole interface is one `WindowState`
per line on the window program's stdin, and the host wrote each line with a
`writeln!` and a flush on the thread that also ticks the frame clock and answers
the core.  A kernel pipe holds a few tens of kilobytes.

A window that stops reading — a suspended process, one stuck behind a debugger,
a program whose reader thread is blocked before it takes a line — fills that
buffer, and the next `writeln!` blocks the host's only loop.

The core then waits out its request timeout and the session ends, for a state
whose whole value is that the *last* one is the one a person sees: there was
nothing worth waiting for.

**A frame's size is not its identity.**  ADR-044 publishes a page with a rename
and only then names the frame's serial in the state, which makes a reader see a
whole frame.  But the page file keeps one name per view, so a resize can publish
frame *n + 1* between the state that names *n* and the window's read of it.

The state carries a size, and the window read the file as if it were the size
asked for: a larger frame was truncated to the old length and **imported as
another picture's rows**, and a smaller one was refused as a broken page.

The ADR claimed the size would "turn that mismatch into a skipped or partial
draw"; the code did not, and the window's `Textures` then refused to draw the
old surface either (it filtered by serial), so the pane went garbled or blank
for a state.

## Options, the pipe

1. **Put the pipe in non-blocking mode.**

   `fcntl(O_NONBLOCK)` needs `libc`, `unsafe` and platform code in a crate that
   has none of the three (invariant 12), and a partial write would then need a
   line-level state machine — a half-written state is a worse failure than a
   skipped one.
2. **Make the pipe bigger.** It moves the cliff; a window that is gone for longer still
   reaches it.
3. **A writer thread with one pending state (chosen).**  Showing a state
   replaces a slot and wakes a thread; the thread does the write, the flush and
   any waiting for the window.

   The state is last-one-wins by construction, so a queue would only deliver
   pictures nobody could see.
4. **A thread per write.** The same off-thread write with a thread's cost per frame.

## Options, the frame

1. **Trust the size.** It cannot distinguish a newer frame from a broken one.
2. **One file per serial.** Race-free, but it makes every frame a file to collect: the
   window would have to delete what it imported, or the session would accumulate four
   megabytes per paint.
3. **A header in the file naming the frame (chosen).**  One file per view stays,
   the file says which frame and which size it holds, and a reader compares that
   with the state.

   A mismatch is a skip; there is nothing to collect and nothing to guess.
4. **Keep the file open across the rename.** An open descriptor is a snapshot, which
   solves the torn read but not the identity problem: the state can still name a frame
   older than the one the descriptor was opened on.

## Decision

**Option 3 for the pipe, option 3 for the frame.**

- **The state pipe is a slot and a writer thread.**  `StatePipe` holds one
  `Option<String>` behind a mutex and a one-slot wake channel.

  `show` replaces the pending line, wakes the writer with a `try_send` that
  never waits, and returns; the writer thread takes the line, writes it and
  flushes it.  The lock is held only long enough to replace a `String`.

  A stalled window leaves one line and one wake token, not a backlog, and the
  host's loop never enters a write.  A write that fails ends the writer: the
  window is gone, and the reader thread has already said `closed`.
- **The dedupe is against the last state given.**  `ChromeWindow::last` records
  what was offered, not what was written, because "written" is now another
  thread's fact.

  A state that was replaced in the slot was never drawn and is still deduped,
  which is correct: the newer state supersedes it either way.
- **A page file starts with a header that names its frame.**

  Twenty-four bytes: the magic `NGST`, a version byte (1), three reserved zero
  bytes, the frame's serial as a little-endian `u64`, and its width and height
  as little-endian `u32`s.  The pixels follow.

  `PageSurface::store` writes the header and the frame to the staging file and
  renames it, so the published file is one complete frame with its identity.
- **A read answers only the frame it was asked for.**

  `page::read` refuses a file whose header is not this format, compares the
  header's frame with the one the state named, and answers `None` when they
  differ: a newer frame is not an error and it is not drawn at the wrong size.

  It also refuses a file whose pixel count disagrees with its own header, which
  is a write that went wrong, not a newer frame.
- **The window skips a frame it was not promised and keeps what it had.**

  The import skips `None` without printing, and `Textures::get` no longer
  filters by serial, so the pane draws the last surface it imported, scaled into
  its rectangle, until the state that names the newer frame arrives within a
  frame interval.

  A genuine read failure is still the one sentence printed and the pane keeps
  its last picture.
- **Nothing else changes.** The state line is the same, the page file name is the same
  (`v<id>.bgra`), and no dependency, `unsafe` or platform code is added.

## Consequences

- **A window that stops reading cannot stop the session.**  The frame tick keeps
  running, the core's requests keep being answered, and the state that is
  waiting is the newest one.

  When the window resumes, it finishes the line in flight (at most one) and
  reads the newest state, which is what it draws.
- **The host's memory is bounded by one in-flight line and one pending line**
  however long the window is away, instead of a queue that grows with the frame
  rate.

  The writer may already have taken a line when the window stops: that line
  waits in the pipe, and the slot behind it holds the newest, which is the one
  written next.
- **The window's close path is still bounded.** `ChromeWindow::drop` kills the program
  and then joins the writer: a write blocked on a full pipe fails once the reader is
  gone, and a writer waiting for work ends when the wake channel closes.
- **A skipped frame costs a header read, not a frame read.**

  The window opens the page, reads the twenty-four bytes that name its frame,
  and only reads pixels when they are the ones its state promised; the resize
  race is settled before four megabytes move.

  The bytes a frame does cost are the same four traversals ADR-044 counted: the
  file is read into the pixels' own buffer, not copied again to strip a header.
- **A resize mid-read is a stale picture for up to one frame, not a torn one.**

  The pane may draw the previous frame in its new rectangle for one tick; the
  state for the newer frame follows, because every successful `store` is
  followed by a state that names it.
- **A page file is 24 bytes larger and self-describing.**  An old-format file
  from a different build is refused with a sentence that names the magic, not
  read as a very small frame.

  The host and the window are built and shipped together (`maak window` builds
  both binaries), so there is no compatibility format to keep.
- **The failure modes are tested at every level, including a window.**

  The pipe has a sink that stops on its first write (the offering thread
  finishes, the newest line is the one written); the page surface has the resize
  sequence (store frame 1, store frame 3, read frame 1 is `None`, read frame 3
  is its pixels), and the window has the same sequence through `Textures` (the
  old surface stays drawable, then the newer frame is imported).

  The end-to-end path has its own test, `host/crates/chrome/tests/windowed.rs`:
  it starts a private Xvfb, opens the real `anansi-window` through the host's
  `ChromeWindow`, paints frame 1 red at 200 by 100, publishes frame 2 and then
  frame 3 (400 by 50, the same byte count) over it, hands the window the state
  that names frame 2 while the page holds frame 3, and reads the display: the
  pane still draws frame 1's red in its new 400 by 50 rectangle, and turns frame
  3's green only when the state that names 3 arrives.

  A machine without `Xvfb` or ImageMagick skips it with a named reason.

## What this does not decide

The window process's own inbox was the other half: a toolkit loop that wedges
while its reader thread keeps taking lines could grow the window's memory,
though the host stayed healthy and bounded.

ADR-047 decides that half: the window keeps one pending state and one ending,
the same latest-wins shape on the other side of the pipe.  The GPU import and
damage rectangles (ADR-034), the window manager's resize path, IME and click
counts (ADR-045) are unchanged.
