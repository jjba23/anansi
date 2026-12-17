# ADR-087 — Smooth scrolling is eased in the host, and page keys send one scroll step

- Status: accepted
- Date: 2026-12-17
- Milestone: M4/M5 (page input and navigation)
- Related: ADR-045 (input to the engine on the frame clock), ADR-064 (the WebKit adapter), ADR-084 (the window consults the keymap before its input method)

## Context

Scrolling a page felt coarse: an unmodified wheel notch was forwarded to the
engine as one `WheelEvent`, the engine jumped by its own notch size, and the
Emacs page keys either did not exist or moved the page in one jump.  A
trackpad already sends fractional high-frequency `ScrollEvent`s through the
engine-control wire, so smoothing belongs before that point, not in the
engine.  The prompt also had no paging keys, so a long completion list could
only be walked one row at a time.

The core owns commands and keys; the host owns the frame clock and the engine.
Putting the easing in the core would send a core request per frame, against the
rule that scrolling never crosses into Lisp (ADR-045).  Putting it in each
engine adapter would repeat the same state machine three times and would leave
the scripted double and the conformance suite unable to see the contract.  A
CSS `scroll-behavior: smooth` would fight pages that set their own scroll
behaviour and could not be driven by the page's keyboard commands.

## Decision

**The host eases unmodified wheel notches and `view.command scroll`.**  Each
open view keeps a pending scroll distance in logical points.  An unmodified
`WheelEvent` adds eighty points per notch to it instead of calling the engine;
a `scroll` command validates `deltaX` and `deltaY` against the schema bound
(±100000 points) and adds them.  `Browser::tick`, on the same 16 ms clock that
already drains page input, sends at most one `ScrollEvent` per view: it moves
by 28% of what is left, capped at 72 points, rounded to whole points while more
than one point remains, and sends a sub-point remainder as itself.  Rounding
whole steps keeps CEF's integer `gesture_pixels` from losing a fraction every
frame, and the sum of the steps is exactly the pending distance.  A navigation,
reload, hide, suspend or resume clears the pending distance because it belonged
to the old page.

**Trackpad gestures and modified wheels stay direct.**  A fractional
`ScrollEvent` already arrives at frame rate and keeps its own points.  A wheel
with Ctrl, Shift or another modifier goes to `Engine::wheel` unchanged, so
Ctrl-wheel zoom, Shift-wheel horizontal scrolling and any other engine meaning
remain the engine's.  The `serve.rs` loop drains window input before
`browser.tick()`, so a notch that arrived between frames takes its first eased
step in that frame and never waits an extra tick.

**The core binds page keys and computes the step.**  `scroll-page-down` and
`scroll-page-up` are ordinary commands in the session.  They take no arguments:
the focused pane's height comes from `window-rect`, the step is 90% of it
rounded to a whole pixel and at least one, and the command sends
`view.command scroll` with `deltaX` 0 and `deltaY` ± the step, then returns the
focused window.  With no page or no view they refuse with a sentence naming
the command, as other page commands do.  Emacs binds `C-v` and `M-v` to them
as well as `PGDN` and `PGUP`; CUA and vi bind `PGDN` and `PGUP`, so page keys
work in every scheme.

**The prompt takes the completion-list keys.**  The host maps the window's
Emacs, CUA and vi spellings to canonical `prompt.input` key values: `RET`,
`ESC`, `BS`, `UP`, `DOWN`, `PGDN`, `PGUP`, `HOME`, `END`, `C-r` and `C-s`.
`C-g` is sent as `ESC` so it aborts a prompt, arrows and `C-p`/`C-n`, `TAB`/
`S-TAB` and `M-p`/`M-n` move by a row, `PGDN`/`C-v` and `PGUP`/`M-v` move by a
page, `HOME`/`M-<` and `END`/`M->` jump to the ends, and `C-r`/`C-s` walk the
matches while the find prompt is open.  In Emacs `C-r` opens find backward
(`find-in-page-backward`); CUA keeps `S-F3` for `find-previous`.  The prompt
schema's key enum lists the canonical values, so no peer can send a raw chord.

## Alternatives

- **Ease in the core:** rejected because a 60 Hz timer in Guile turns scrolling
  into core IPC and breaks the fast path of ADR-045.
- **Ease in each engine adapter:** rejected because the state machine and its
  constants would be duplicated across CEF, WebKitGTK and Servo and would be
  invisible to the scripted engine and host tests.
- **Use `window.scrollBy({behavior: 'smooth'})` in each page:** rejected
  because it would overwrite or depend on a page's own scroll-behavior, ignores
  the engine contract's scroll path, and cannot distinguish wheel modifiers.
- **Smooth trackpad deltas too:** rejected because they are already fractional
  and delivered per frame; queueing them would add latency and double-ease a
  gesture.
- **Compute the page step in the host:** rejected because pane geometry is the
  core's state and `window-rect` already answers it; the host only needs a
  signed distance.

## Consequences

Wheel notches and page keys glide instead of jumping, with one bounded engine
call per frame per view and no extra core traffic while scrolling.  The sums
are exact even on CEF's whole-pixel wheel path.  The protocol gains one command
(`scroll`, thirteen in total) with both axes bounded, the prompt key enum gains
six canonical values, and fixtures pin one valid scroll request and two
refusals.  A page that is scrolling while navigation starts drops the old
scroll rather than carrying it to the new document.  The host's tests pin the
eased sums, the 72-point cap, the malformed-argument reasons, the drop on
navigation and the direct path for a modified wheel; the core's tests pin the
bindings, the registry and the step sent for a pane's height.
