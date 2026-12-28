# ADR-095 — the host keeps no table of its own

- Status: accepted
- Date: 2026-12-27
- Milestone: the hackability contract (after ADR-051, ADR-052, ADR-086, ADR-094)
- Related: ADR-051 (the mode line is the core's), ADR-052 (the completion stack is
  the core's), ADR-059 (content rules are applied after a load), ADR-077 (the
  window state line is the port contract), ADR-094 (the page's elements come to
  the keyboard)

## Context

Anansi's promise is that the browser's behaviour is Scheme.

The chapters say it in a dozen places -- "the core owns the palette", "the mode
line is the core's", "the policy bundle is what the core compiles for the host
to execute" -- and the tree mostly keeps it: commands, modes, faces, prompts,
trees, the compiled keymap, the intercept and content rules, the download rule
and the start, error and crash pages are all Scheme, and the host executes what
they compile.

Every so often a piece of the same *kind of thing* was left in Rust anyway,
because it was small when it was written and nobody asked whose policy it was.
Two of them were visible at `v1.1.19`:

- **The interaction sheet.**

  The window appended three hard-coded CSS rules (`.anansi-tab:hover`,
  `.anansi-tab-close:hover`, `.anansi-prompt-row:hover`) to the stylesheet the
  core sent, on the reasoning that hover is not a colour any one face owns.

  The result was a stylesheet in two languages: a mode could restyle a tab's
  resting colour and not what it does under the pointer, and the core's faces
  were no longer the whole of the chrome's style.
- **The unsafe-extension list.**

  `(anansi download)` refuses to open a finished download whose extension is in
  a sixteen-name list, and `host/crates/anansi-host/src/downloads.rs` kept a
  second copy of the same sixteen names as a "defence beside the core's".

  The duplication was honest about preventing accidents, but it meant the rule
  had two homes and a change in one was a silent disagreement with the other.
- **The window's name.**

  The window called itself `anansi` and nothing else, so a person with six tabs
  open could not tell from the window title which page they were looking at,
  although the core already knew the title, the focus and the tab switch -- and
  already published a mode line at exactly those moments.

None of the three is policy the host *had* to own: none is per-frame work (the
key routing and the frame clock stay the host's, invariant 2), none is a platform
fact (invariant 12), and none is an engine's capability answer.

## Decision

**A user-facing table or rule is the core's, and it reaches the host as data.**

A Rust constant that remains is one of three things and says so at its
definition: a *build limit* (what the protocol or the toolkit cannot carry), a
*platform or engine fact* (probed, not chosen), or the *pre-bundle default* a
host uses before a core has spoken.

Anything else is a policy the host has no business holding.

This slice moves the three above:

- **The interaction rules are face attributes.**  `(anansi face)`'s attribute
  vocabulary gains `:hover`, whose value is another attribute alist in the same
  vocabulary (and never a hover of a hover).

  `faces-css` renders it as `.class:hover { ... }` immediately after the face's
  own rule, so one stylesheet carries the resting state and the hover state of
  the same element.

  The default `tab`, `prompt-row` and `tab-close` faces carry the three rules
  that used to be Rust, and `native.rs` keeps no interaction sheet.  A mode or a
  user restyling a face now restyles its hover with it.
- **The download rule travels in the policy bundle.**

  The bundle gains its eighth section, `downloads`, compiled from
  `(anansi download)`'s `download-unsafe-extensions` as
  `{"unsafe-extensions": [...]}`; the bundle's version moves from 1 to 2 because
  a core must now send the section and a host refuses a bundle without it.

  The host's `Downloads` table installs the list on `policy.set` and judges
  every `download.open` by it; `EXECUTABLE_EXTENSIONS` stays as the documented
  pre-bundle default.

  `(anansi download)`'s list is still not a configuration row: a browser whose
  safety rule a page (or a stale file) could empty would not have one, and a
  bundle with an empty list is refused by name.
- **The window's title is the core's text.**

  `chrome.mode-line` gains an optional `title`: the focused buffer's title and
  the browser's own name, joined by an em dash, or the browser's name alone when
  the page has none (`session-window-title`).

  It rides on that event because the two change at the same moments -- a title,
  an address, a load state, a focus, a tab switch -- and the core already
  publishes exactly then.

  The host carries the string to the window on `ChromeState` (`window_title`,
  omitted on the wire when absent, so a state from a peer before the field still
  parses and two states that name none still compare equal) and the window
  applies it with `set_title`.

  A message with no title leaves the window's own name: a host talking to an
  older core is not a window with no name.

**Where the line is.**  The host keeps:

- **what the frame loop cannot ask about**: the input router and the compiled
  keymap it routes against (invariant 2), the frame clock that eases a wheel
  notch, the page surface, the two-pass input method's claimed chords;
- **what is a platform or engine fact**: GTK, CEF, WebKit, libservo, the
  monitor and scale report, the platform's opener, the engine capability audits
  and the pinned CEF distribution;
- **what is transport**: the IPC codec, the coalescing rules the schema states,
  the window state line, the engine-control wire;
- **what is a build limit or a toolkit constant**: a schema's `maxItems`, the
  which-key label's character cap, the tab title's truncation width, the close
  mark's glyph, the `×` the strip draws with.

The remaining known gaps are named in #51: the which-key panel's caps, the tab
strip's drawing constants, the download's file name and directory (which would
need the host to ask the core as a download begins), and the prompt's ranking on
a source too large for Scheme (the `prompt.rank` method the core does not call).

## Update (v1.1.23): #51 settles the list

ADR-098 moves the which-key panel's caps (`which-key-max-chars`,
`which-key-max-rows`, `which-key-max-lines`) and the tab strip's drawing
constants (`strip-title-max-chars`, `strip-close-glyph`) into the core's config
rows and carries them on `keymap.changed` and `chrome.layout`; it also retires
`prompt.rank` from the wire, because the core's prompt ranks with orderless in
Scheme.

ADR-099 settles the download-naming question: the name and directory stay the
host's, because the engine's destination callback is synchronous and a core
round trip in front of a streaming file would block it; the user-facing table
(the unsafe-extension list) is already the core's in the bundle's `downloads`
section.

ADR-100 opens the face and policy vocabularies on `(anansi api)`.

So the host's list now reads: what the frame loop cannot ask about, what is a
platform or engine fact (including a download's safe name and directory,
ADR-099), what is transport, and what is a build limit or pre-bundle default (a
schema's `maxItems`, the mode-line's character cap, the which-key panel's inset,
the pre-bundle extension list).

The which-key panel's caps, the tab strip's truncation width and close glyph,
and `prompt.rank` are no longer on that list.

## Alternatives

- **A `chrome.interaction` section of the policy bundle.**

  It would have moved the three rules out of Rust without making them
  restyleable per element: a separate section is a second stylesheet to keep in
  step with the faces, which is the thing faces exist to prevent.

  As a face attribute the hover state is described where the element is.
- **Keep the host's extension list as a "defence in depth".**  It reads well and
  it means a change in Scheme that the host has not been told about silently
  keeps refusing the old names.

  The honest version of the defence is the decoder: a bundle with no list, or an
  empty one, is refused by name, and the host's compiled list is what it uses
  until a core speaks.
- **A `chrome.title` event of its own.**  The title changes at the same moments
  the mode line does; a second coalescible event would double the traffic on
  every navigation and add a second place the two could disagree.

  An optional field on the event is additive, so a core and a host from either
  side of this release still understand each other.
- **Let the window compose its own title from the strip's active row.**

  It has the row and could do it, and it would be the window deciding what a
  window is called -- the same mistake as a host composing a mode line
  (ADR-051), with the same cost: a mode could not change it.
