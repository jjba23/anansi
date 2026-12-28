# ADR-044 — the page's pixels reach the window through a page surface

- Status: accepted
- Date: 2026-12-05
- Milestone: M1 (M1-01's frame, with the page in it)
- Related: ADR-034 (view backend default), ADR-041 (the CEF distribution),
  ADR-042 (the CEF thread owns the main loop), ADR-043 (the window is a process)

## Context

ADR-043 put the frame on screen: `maak window` opens a GTK 4 window in a process
of its own and draws the panes the core stated, the focused pane, and the chrome
bar under them.

The page area was empty, and honestly so — `anansi_view::Frame` is a size and a
serial and no pixels (README.md's invariant 1), because it is the display
contract every engine implements and the scripted double has no pixels to fill
it with.

The engine, though, has them.  Chromium runs windowless in the host (ADR-034,
ADR-042) and CEF's render handler receives a premultiplied BGRA buffer for every
frame it paints.  The window is the only place a person can see that buffer, and
the window is another process (ADR-043).

The question is how four megabytes a frame cross a process boundary without
breaking the rules the tree already lives by: the host crate may not use
`unsafe`, may not carry OS conditionals outside the platform crate, and may not
hand a file descriptor to a child.

`Frame` must not grow a pixels field either — every engine would have to answer
it, and one of them cannot.

## Options

1. **Pixels in `anansi_view::Frame`.**

   The obvious shape, and the wrong one: it makes every engine implementation
   carry a buffer it may not have, it puts a multi-megabyte copy in a value the
   core and the wire talk about, and it dissolves invariant 1 to make one
   adapter's output fit.

   The display contract would then be designed around CEF.
2. **Shared memory, or an imported dma-buf/file descriptor passed to the window
   process.**

   The right long-term transport for a texture backend, and the half of ADR-034
   this decision does not build: it needs `unsafe`, platform code (memfd,
   dma-buf, GBM) and a second wire for the handle, in a crate that is
   deliberately free of all three.

   It is also a GPU import, and the window draws with cairo today.
3. **A page surface: one file per view in a directory both processes know.**

   The host writes a header naming the frame and then its pixels into
   `v<id>.bgra`; the pane's state carries the serial and the size; the window
   reads a file that holds the frame it has not drawn yet and composites it into
   the pane.

   The directory is created by the host inside the session's runtime directory
   -- the one the launcher creates owner-only for the socket -- named for the
   host's process, and removed when the host drops it.
4. **Draw the page in the host.**  It would avoid the file, and it would undo
   ADR-043: the host cannot own a GTK window and CEF's main thread at once.

   Rejected for the same reasons ADR-043 rejected it.

## Decision

**Option 3.** The pipeline, from the paint to the pixel on screen:

- **The adapter owns the bitmap.**  `anansi-engine-chromium-cef::Bitmap` is a
  validated size and a byte vector in CEF's layout (premultiplied BGRA, four
  bytes per pixel, no padding).

  The render handler copies the view's paint and nothing else: CEF also paints
  popups, and a popup is a smaller surface that would shrink the page to a
  menu's rectangle.
- **A frame has a serial and a bitmap, and they are minted together.**
  `take_frame` takes the paint, advances the view's serial, stores the bitmap
  beside that serial and returns the pixel-free `Frame`.

  `ChromiumEngine::take_bitmap(view, serial)` answers only for the serial it was
  given, and a stale serial answers `None` rather than somebody else's picture.

  This is the adapter's own API and not the engine contract: the contract stays
  pixel-free, and the host is the one party that knows both sides.
- **The host is the bridge.**  `Browser::paint` writes the pixels into the
  `PageSurface` and only then puts `PageFrame { serial, size }` in the pane's
  `WindowState`.

  The write is published with a rename -- the bytes go to a staging file beside
  the page, which is renamed over it in one step -- so a reader sees the frame
  before or the frame after, never a prefix of one.

  The serial is named only after that rename, and that is the handshake: a
  window that reads the file after seeing the serial is never reading a
  half-written page.

  It can find a *newer* complete frame than the one its state named -- a resize
  between the two is the case -- and the header the file starts with names that
  frame's serial and size, so the reader skips it instead of drawing another
  picture's rows at the wrong width, and the pane keeps the surface it had until
  the next state (ADR-046).
- **The window imports and composites.**

  It imports the file into a cairo `ImageSurface` (`Format::ARgb32` is
  premultiplied BGRA on little-endian, so the bytes are the surface's bytes),
  draws it scaled into the pane with a clip, and draws the focus ring over it.

  A pane with no frame is the geometry it always was.
- **The wire stays small.**  Pixels never cross the state line: the line carries
  the serial and the size, and the file carries the picture.

  A window started without `--page` draws geometry only, which is what keeps
  `ANANSI_WINDOW=1 maak demo` honest — the scripted double has no pixels to
  show.

Two facts about CEF's windowless rendering are part of this decision because the
implementation is not possible without them, and both cost a debugging session to
find:

- **An off-screen browser is created hidden, and a hidden browser does not
  paint.**  `was_resized` and `invalidate` are requests a hidden view never
  answers.

  The adapter shows the browser with `was_hidden(false)` when it attaches the
  view.
- **A paint is timer work, so the message loop has to be pumped over wall-clock
  time.**

  A tight pump of `do_message_loop_work` turns with no time between them never
  produces a frame; CEF's compositor schedules the frame and delivers it later.

  The windowed loop therefore pumps the engine every `FRAME_INTERVAL` (16 ms,
  the window's own frame rate) whether or not the core asked for anything — a
  host that pumped only while answering a request would show the first page and
  then never another one.

## Consequences

- **A full frame is copied per paint, written, and read back.**

  Four megabytes at 1280×800, four traversals of the pixels (out of CEF's buffer
  into the bitmap, into the kernel by the write, out of the kernel by the read,
  into the window's surface), at up to the window's frame rate.

  It is the price of a portable transport with no `unsafe` and no platform code,
  and it is paid in the page cache, not on a network.
- **A page is as private as the socket.**  The surface lives in the session's
  runtime directory, which the launcher creates owner-only (mode 0700), so no
  other local user can read the user's screen while a session runs.

  The only endpoint whose path has no directory is the filesystem root, which is
  not a socket a session binds; if one ever arrived, the surface would fall back
  to the temporary directory, where the operating system's umask decides, and
  the docs say so rather than implying more.
- **The page surface is disposable.** A directory named for the host's process, removed
  when the host drops the surface; a killed host leaves a directory that nobody reads,
  and a new session never reuses it.
- **The window only redraws on a new serial.**

  The pane keeps the frame it was told about, so a state line that changes the
  mode line does not re-read the page; a page that holds a newer frame than the
  state named is skipped and the last imported surface is what the pane keeps
  drawing (ADR-046).
- **The mock engine's window shows geometry only.** `maak demo` is unchanged, and that
  is correct: the pixels are the real engine's output, and the fake has none.
- **ADR-043's empty page area is filled without revising ADR-043.** The same state
  line, the same pipe, one field more; the process split and its reasons stand.
- **The file is the page cache, not a protocol.**

  Nothing in the core or in the protocol knows the surface exists; if a GPU
  import replaces it (ADR-034's remaining half), the pane's serial is still the
  handshake, and only the host and the window change.

## Where the texture backend now lives, and where it does not

ADR-034 and README.md the display backends name `anansi-view-texture` as the
`texture` backend, and that crate is still a recording seam whose TODO says the
real body is unwritten.

This decision does not implement `TextureBackend`, and it does not make the
window use it: ADR-043 put the display in another process, and a `ViewBackend`
is an in-process seam.

What is real now is the *composite* -- the host takes the engine's frame, writes
it to a surface beside it, and the window draws that surface -- in two halves
that live where their processes live (`Browser::paint` in the host,
`chrome::textures`'s `Textures`/`draw_page` in the window).

`view-texture` remains the seam for an in-process compositor (M0-05's `native`
vs `texture` comparison), and its TODO now says so.  If a later task unifies the
two, it unifies them behind a decision, not by moving a file.

## What this does not decide

The GPU half of the texture backend (a dma-buf or shared texture imported into
the window, and the handle-passing that needs), popup and menu paints (M2's
prompt list), damage rectangles (a whole frame is written per paint today),
input routing into the page, a window manager's resize path, and how a packaged
build names the page surface.

Those are tasks and later decisions, not this one.
