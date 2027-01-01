# ADR-113 — the history buttons are configurable and clickable

- Status: accepted
- Date: 2027-01-01
- Milestone: the chrome's pointer affordances (v1.1.44; after ADR-051, ADR-071
  and ADR-085)
- Related: ADR-051 (the mode line is the core's), ADR-071 (appearance and
  interface are Scheme values), ADR-085 (the context menu follows the pointer),
  ADR-098 (the host's tables move to the core)

## Context

Back and forward are visit-tree navigations owned by the core (`back` and
`forward`), reachable from the emacs, cua and vi key schemes and from the
mouse's extra buttons on a page.  The chrome has a tab strip with a clickable
`+` button and a close mark on every tab, but there is no visible history
button: a person who uses the pointer for navigation has to know the keyboard
chords, and a person who prefers the buttons at the left of a tab strip, the
right of the mode line or the echo area has no way to ask for them.

The chrome already has a declarative layout (`chrome.layout`), faces as CSS
classes, and a host that turns chrome gestures into core commands
(`tab.click`, the `+` button's `command` event).  Adding buttons should follow
those rules: the core names where they go, the window draws them, and a click
runs the core's own command so history stays the one owner.

## Options

1. **A fixed toolbar above the page with back and forward buttons.**

   Rejected: the chrome already has three configurable regions (the tab strip,
   the mode line and the echo area), and a fourth permanent row costs page
   area for a control that many people drive from the keyboard.  It also makes
   one placement the only placement.

2. **Buttons as emoji/text in the mode-line spans owned by the core.**

   Rejected: a mode-line span is drawn text, not a hit target, and making spans
   clickable would put gesture hit-testing in the core's projection.  The window
   owns drawing and hit-testing; the core owns the placement row.

3. **A new protocol event for history-button clicks.**

   Rejected: the host already sends the `command` event for a key or the `+`
   button; a click on `back` or `forward` is the same command, and a fifth event
   would duplicate the command path.

4. **Two placement rows, `back-button` and `forward-button`, each a closed set of
   chrome positions, with the window drawing a button at that place and routing
   its click as the `back`/`forward` command.**

   Chosen.

## Decision

**`back-button` and `forward-button` are closed-set configuration rows.**  Each
chooses one of `off`, `strip-start`, `strip-end`, `mode-line-start`,
`mode-line-end`, `echo-start` or `echo-end`; both default to `off`, so a session
that does not ask for them draws exactly what it did before.  The two rows are
independent: back can sit at the strip's start while forward sits at the mode
line's end, and a reload moves them at once.

**The placements travel on `chrome.layout`.**  The layout message gains the
optional fields `back-button` and `forward-button` (kebab-case, the same names
the configuration uses).  Absent fields mean `off`, and an off placement is
omitted when the state is serialized, so the window-state fixture and a core
before the rows remain one shape.

**The window draws a clickable `←`/`→` button at the named place.**  The buttons
wear the `anansi-nav-button` class (the `nav-button` face, with hover state),
have `Button` accessibility roles and `Back`/`Forward` names, and are reparented
between the tab strip, the mode line and the echo area according to the layout.
A placement in the echo area keeps the echo row visible while the button is
there; a strip placement is hidden when the strip's own `strip-position` is
`off`.  The strip's `+` button stays the last child when no history button is
placed at `strip-end`, and a history button placed there follows it.

**A click sends the core's own command.**  The window writes `back` or
`forward` on its output pipe; the host parses the line as `WindowInput::Back` /
`WindowInput::Forward` and sends the `command` event with the `back` or
`forward` command (`back-button`/`forward-button` as the sequence), the same
path a keyboard chord uses.  The engine sees no pointer event; the core's visit
tree moves the focused pane.

## Consequences

A person who wants visible history buttons writes two rows and gets them at any
end of the three chrome regions; a person who does not wants no pixels changed.
Clicks and keys reach the same core command, so there is no second history
implementation and no page event copy.  The buttons are chrome input like the
tab strip's `+` and close marks, and the protocol's closed event table does not
grow.

Adding another placement later is one enum variant in the core's key-spec
choices, one in the layout state, one match arm in the window's placement
function, and one sentence in the manual.
