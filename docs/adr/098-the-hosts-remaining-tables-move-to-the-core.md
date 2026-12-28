# ADR-098 — the host's remaining tables move to the core, and `prompt.rank` is retired

- Status: accepted
- Date: 2026-12-28
- Milestone: the host keeps no table of its own (#51, after ADR-095)
- Related: ADR-052 (the completion stack is the core's), ADR-071 (appearance and
  interface are Scheme values), ADR-095 (the host keeps no table of its own)

## Context

ADR-095 set the rule: the host renders, transports, probes and schedules, and a
user-facing table or rule is compiled by the core and carried to the host as
data.

Its first slice moved the interaction sheet into face `:hover` attributes, the
unsafe-extension list into the policy bundle's `downloads` section and the
window's title beside the mode line.  #51 listed what remained:

- the which-key panel's three drawing caps (`WHICH_KEY_MAX_CHARS`,
  `WHICH_KEY_MAX_ROWS`, `WHICH_KEY_MAX_LINES`);
- the tab strip's two drawing constants (`TAB_TITLE_MAX_CHARS` and the close
  mark's glyph);
- `prompt.rank`, a fuzzy scorer on the wire the core's prompt never called;
- the download's file name and directory (settled separately in ADR-099).

The caps and constants were drawing limits, but they were also what a person saw
when they paused after a prefix or looked at a tab, and a mode or a theme had no
way to change them without rebuilding the window.

## Decision

**The panel caps and the strip constants are config rows the core compiles, and
`prompt.rank` is retired by name.**

### The which-key caps

- `(config key-specs)` gains `which-key-max-chars` (8–200, default 72),
  `which-key-max-rows` (1–64, default 12) and `which-key-max-lines` (1–64,
  default 14).
- `keymap-snapshot` carries them in its `which-key` object as `max-chars`,
  `max-rows` and `max-lines`, validating the same bounds; `session-keymap-snapshot`
  reads them from the session's config, so a reload republishes the map when a
  cap changes.
- The host's `WhichKeySettings` decodes the three optional fields with the same
  defaults and refuses a value outside the core's bounds; the browser puts them
  on the `WhichKey` panel; the window's label sets its wrap width, row cap and
  line cap from the panel and draws no constant of its own.

### The tab strip's drawing constants

- `(config key-specs)` gains `strip-title-max-chars` (8–200, default 32) and
  `strip-close-glyph` (a string, default `×`; the empty string draws no mark).
- `chrome.layout` carries them as `strip-title-max-chars` and
  `strip-close-glyph`; `ChromeLayout` defaults them for a state from before the
  fields, and the native window sets the label's ellipsize width and the close
  label's text from the layout it was handed.

### `prompt.rank` is retired

The host's fuzzy scorer answered a method the core's prompt never called, and
the core's own prompt matcher is the orderless one (`(anansi orderless)`): a
second scorer that answers different match questions was a method that could
only drift from what `M-x` and `consult` do.

The method is removed from `protocol/schema.json`,
`anansi_ipc::Method`/`METHODS`, the host's dispatch and its tests and fixture
corpus, and the host's `rank` module is gone; the `anansi-prompt-rank` crate
remains as the host's internal, benchmarked scorer for a future index path, with
no wire method and no runtime caller.

A prompt ranks in Scheme over the rows its sources answer; a source larger than
one line belongs to the host index (`tree.search`) rather than to a wire scorer.

## Alternatives

- **Keeping the caps as Rust constants named in ADR-095.**  Honest, but it left
  a visible part of the chrome unchangeable from Scheme in a browser whose
  promise is that the chrome is a value.
- **Making the caps fields of the window state only.**

  The window would still have to default them and the core would not be their
  home; a config row is the one place a user's choice already lives, and
  `keymap.changed`/`chrome.layout` already carry the rest of the grammar and
  arrangement.
- **Having the core call `prompt.rank`.**  It would put a blocking host round
  trip on the prompt's input path, and the method returns only a top-N list of
  ids where the prompt needs its whole match list to scroll and count; its
  scoring is also not orderless.
- **Leaving `prompt.rank` in the schema unused.**  A wire method with no caller
  is still a promise; ADR-095's rule asks for each to be the core's or named with
  a reason, and an unused ranker has neither.

## Consequences

The window's remaining constants are the frame loop's own (the inset, the
mode-line cap) and the toolkit's; the which-key panel and the tab strip are
drawn entirely from core values.

`keymap.changed` and `chrome.layout` gain optional fields, so older peers keep
working with the documented defaults and the protocol version does not move.
The host no longer answers `prompt.rank`; a request for it is `unknown-method`.

What the host still keeps is recorded in ADR-095's update: the frame loop,
platform and engine facts, transport, and the download's name and directory
(ADR-099).
