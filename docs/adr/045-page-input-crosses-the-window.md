# ADR-045 — page input crosses the window as `input` lines

- Status: accepted
- Date: 2026-12-05
- Milestone: M1 (M1-01's frame, with a page you can use)
- Related: ADR-034 (view backend default), ADR-043 (the window is a process),
  ADR-044 (the page's pixels reach the window)

## Context

ADR-044 put the page on screen: Chromium paints off-screen in the host, the host
writes each frame into a page surface, and the window composites it into the pane.
The page was still a picture. Nothing in the window forwarded a click, a wheel turn
or a key, so a person could look at a page and not use it.

The engine contract already had the vocabulary: `anansi_view::Engine` takes
`PointerEvent`, `WheelEvent`, `KeyEvent`, `text`, `ScrollEvent` and `ImeEvent`,
and the CEF adapter answers all of them (`maak cef`'s probe types into a real
field and reads it back).

What was missing was the path from the toolkit to the host: the window's GTK
controllers did not exist, and the host had no way to receive an event from the
window.

The window is another process (ADR-043), so this is a wire question.  Two rules
bound the answer.  First, typing must not cross into Lisp: README.md's invariant
3 and the "no Lisp in the fast path" promise mean a keystroke may not be a core
request, or typing would cost a process round trip per character.

Second, the window is already talking to the host: it writes `ready` and
`closed` on its stdout, and the host reads that pipe line by line.  The input
path may use that pipe, but it may not make the state line bidirectional or put
page events on the control plane.

## Options

1. **Send each event to the core as a request.**  The core owns input routing,
   so this looks natural, and it is what the architecture will do for the keys
   that reach the keymap.

   It fails the fast-path rule for every character typed and every wheel notch:
   a keyboard at ten keys a second would be ten IPC round trips a second, and
   the page's repaint would wait behind them.
2. **A socket between the window and the host.**  The window already knows the
   host (it is its parent), and a socket could carry input both ways.

   It is a second endpoint with its own handshake, token and failure modes,
   built beside a pipe that already works; the window's stdout is one-way only
   because nothing had needed the other direction yet.
3. **The engine's native view (ADR-034's `native` backend).**  With the engine
   owning its widget, input is the platform's and no wire exists.

   That is the future of the `native` backend, and it cannot be this window's:
   the window is a separate process precisely because GTK and CEF each need the
   process main thread (ADR-043).
4. **`input` lines on the window's existing stdout.**

   The window writes one JSON line per event, prefixed like no other line it
   writes; the host's reader, which already parses `ready` and `closed`, learns
   one more shape and forwards the event to the view's engine.

   No new endpoint, no new process, no core request.

## Decision

**Option 4.** The path, from the toolkit to the page:

- **The wire is one type with one prefix.**  `anansi_chrome::PageInput` is
  `{ view: ViewId, event: PageEvent }`, and `PageEvent` is `Pointer`, `Wheel`,
  `Key`, `Text` or `Scroll` -- the contract's events, not GTK's.

  It is written as one line of JSON after the word `input `, so `ready` and
  `closed` stay unambiguous words and the host's parser is a prefix test, not a
  guess.

  The JSON is written by hand through a private mirror type, so the wire's
  spelling is the protocol's and not a Rust field name by accident.  `PageInput`
  is `PartialEq` and not `Eq` because a scroll delta is an `f64`.
- **The window names the view, because only the window knows.**

  Pointer events go to the pane under the pointer, in frame coordinates, which
  are the page area's pixels at one-to-one today (ADR-034's per-view scale is
  not applied to input yet).

  A press remembers its view, and a release outside that pane is clamped into
  it: the page that got the press gets the release, because CEF's button state
  is per view.

  Keys go to the *focused* pane -- the one the core named with `view.focus` --
  and wheel and touchpad scrolling go to the pane under the pointer, falling
  back to the focused pane when the pointer has never entered one.

  Click-to-focus in the core is not built: a click focuses a field *inside*
  Chromium, while the pane that gets the keys is still the one the core chose.
- **The key grammar runs first, and only unbound keys reach the page.**

  *(Superseded for keys by ADR-048: the window's private recogniser was removed
  and the host routes the core's compiled keymap; the naming, repeat and release
  rules below still hold.)*

  The window's compiled recogniser sees `C-x C-c` (quit) and the prefixes before
  anything else; a forwarded key is one the recogniser did not claim.

  Named keys map to the contract's names (`Return`, `Tab`, `Backspace`,
  `Escape`, `Delete`, the arrows, `Home`, `End`, `PageUp`, `PageDown`, the
  modifiers, `F1` through `F24`); every other key is named by the character it
  types.

  Text is sent only for a non-control character with no control, alt or logo
  held, so `C-a` is a key and not the letter `a`.

  A key's repeats and its key-up stay with the pane its press went to, and a
  key-up is sent only for a key whose press the page saw: a key-up nobody sent
  is a modifier the page thinks is still held, and a key-up sent to the pane the
  core focused *since* would leave that pane's modifier stuck instead. gtk4-rs
  0.11 has no wrapper for `key-released`, so the signal is connected by name
  (GTK 4.18 emits it; the wrapper is a version behind).
- **A key event carries the physical key, not only its name.**

  GTK's hardware key code travels on the wire beside the key's name, because a
  page's `KeyboardEvent.code` asks a different question from the name: `Shift+2`
  types `"@"` and is still the `2` key.

  The adapter keeps CEF's two codes apart -- the virtual key in
  `windows_key_code`, the hardware code in `native_key_code` (an X11 key code on
  Linux) -- after the tree had sent the virtual key as both, which made a page
  see `code: "F6"` for `h` and `"KeyO"` for space.

  A caller with no hardware code (a composed character, a test) sends none,
  rather than a made-up one.

  The window also uses that code to identify a held key, because the name
  changes under it: `Shift+h` goes down as `H` and comes up as `h` once shift is
  released, and matching by name would lose the release of every shifted
  capital.
- **A wheel carries the modifiers that were held.**  `Ctrl`+wheel is a page's
  zoom and `Shift`+wheel its horizontal scroll; the window sends the modifier
  flags on the same event, and the engine maps them to CEF's bits.

  A scroll gesture carries its points and phase but no modifiers, which is the
  contract's shape, not an omission here.
- **The host forwards on the frame clock, without asking the core.**
  `Browser::input` finds the view and calls that view's engine.

  A view that is gone is silent: a click can be in flight when its pane closes,
  and that is a lost race, not an error a person should meet.

  `serve::run_windowed` drains the channel in the same 16 ms ticker that paints
  (ADR-044), so input costs at most a frame and never a request.

  The window writes through one `Outbox` (`host/crates/chrome/src/input.rs`,
  with the controllers that feed it), so no two controllers can interleave half
  a line.
- **The engine's events arrive on that clock too.**  A page changes its title
  while it is typed into, and the mode line is drawn from the host's view facts,
  so the ticker drains the engine's events as well as taking its frames.

  The serving loop sends them to the core on that same clock through a bounded
  outbox: oldest first, except that a newer title or URL for the same view
  replaces the older one and moves to the back, and every load transition keeps
  its order.

  The outbox holds at most 64 reports, the bounded channel beside the socket
  another 64, and at most one is being written, so a core that stops reading
  leaves a bounded handoff (plus the per-view pending lists) rather than a
  growing channel.

  The window reads the facts at once, the core learns a load it did not ask
  about yet, and a page that renames itself every frame cannot grow the host
  without limit.
- **The adapter maps the contract to CEF without inventing keystrokes.**
  `key()` sends `RAWKEYDOWN` or `KEYUP` and never `CHAR`; `text()` sends `CHAR`
  and never a raw key event.

  A shifted punctuation key is therefore one keydown (when the key has a code)
  and one character, not two of either.

  The pointer's position and held button are per view, so a wheel or a gesture
  turns the page under the pointer; a click is a move and then a click; a leave
  is CEF's `send_mouse_move_event(None, 1)`; a move carries the held button's
  flag, which is what makes a drag a drag.

  CEF's logo modifier is `1<<7` -- `1<<4` is the left button, and the adapter
  had it wrong.
- **Wheel and gesture deltas are converted, not passed through.**  The
  contract's wheel is in notches and positive is down; CEF's wheel takes pixels
  and its sign is the screen's.

  A notch is therefore minus one hundred pixels, and a gesture (already in
  logical points) changes only its sign.

  The tree learned this from an end-to-end run, not from a header: with the
  deltas passed through, a notch down arrived at the page as `deltaY: -1` and
  scrolled nothing at the top of a page.

## Consequences

- **Typing is usable in the window, and it stays on the fast path.**

  Clicking a link or a field, scrolling with a wheel or a trackpad, and typing
  into a field all work without a core request, and the mode line follows a
  title the page changes as it is typed into.

  A page sees the physical key in `KeyboardEvent.code` as well as the key in
  `KeyboardEvent.key`, which is what shortcuts, editors and games read.  The
  latency is the frame clock: at most one 16 ms tick per event.
- **The window's input is as trusted as its `ready`.**  The host reads the
  child's lines and forwards them; a window that lied could type into its own
  page.

  That is the same trust the pipe already carries -- the window is the process
  the host started, and it draws the page surfaces it is handed -- and it is not
  widened: the window still has no socket, no core connection and no token, and
  the page surfaces stay owner-only (ADR-044).
- **A keystroke is two lines.**  A printable key is a key event (when the key
  has a code) and a text event, because the contract separates the key from the
  character it committed.

  The adapter sends one CEF raw keydown and one CEF character, which is what
  Chromium emits for a real keystroke; composing them into one line would have
  been a second protocol.
- **Punctuation is text without a keydown.**

  The contract names a key by the character it types, and CEF has no virtual key
  code for `:` or `?`; the page receives the character and its `input` event,
  but not a `keydown` for those keys.  Letter and digit keys have codes and get
  both.

  A full keyboard-layout mapping is a later task, not a property of this wire.
- **There is no click count, no double click and no triple click.**

  CEF's click event takes a count and the window sends 1; selecting a word by
  double-clicking is not possible in the window until the window forwards the
  gesture's press count.
- **There is no IME yet from the window.** The engine has the IME methods and the
  probe uses them, but GTK's preedit and commit signals are not wired to them; CJK
  typing in the window is the gap the adapter's capability table already names.
- **Back and forward mouse buttons arrive as the left button.**  CEF's
  `MouseButtonType` has left, middle and right; the window forwards every
  button, and the two page buttons are mapped to left rather than dropped.

  A page can see the click but not which button it was.
- **The page area is one-to-one.**

  A frame coordinate is a page point today because the pane is drawn at the page
  surface's size; a scaled pane (a future DPI path) would have to divide by the
  scale in the window, and the one place to change is `pane_at`.
- **The paths are tested on a display, not only through their helpers.**
  `host/crates/chrome/tests/windowed.rs` starts a private Xvfb, opens the real
  window, and injects XTest motion, button and wheel events into it.

  It reads the resulting `input` lines through the host's callback: two panes
  show that entering the second pane leaves the first, a Ctrl+Shift press in the
  left pane is released after the pointer crosses into the right pane and still
  reaches the left view with its point clamped into that pane, a plain click
  lands in the right pane, and Ctrl+wheel over it arrives as one wheel notch
  with control held.

  The two rectangles then swap under the stationary pointer, with the keyboard
  staying on the view that moved away; the wheel-up must find the pane now under
  the pointer.

  A narrower pair then leaves the pointer in a gap, which a following state
  closes under it: the wheel must still use the remembered pointer place, not
  the focused pane.

  A wheel is notches and a trackpad is points, so the smooth branch is covered
  by `scroll_event`'s unit table: Xvfb has a wheel, not a trackpad, and no
  synthetic event can honestly claim to be one.

  A machine without Xvfb or ImageMagick skips the whole proof with a named
  reason; one without XTest still runs the resize proof and names the input half
  as skipped.

## What this does not decide

Click counts and double/triple click selection, IME and composition in the
window, clipboard and drag-and-drop, keyboard layouts beyond the typed
character, click-to-focus in the core (the clicked pane becoming the focused
one), the keys a page would want to own before the chrome's grammar, wheel and
touchpad phases (beyond the sign and the shape), the `native` backend's input
path, and a window that is not a child of the host.

Those are tasks and later decisions; this one makes the page usable without
moving a boundary.
