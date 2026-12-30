# ADR-104 — the start page is configurable and the strip carries a new-tab button

- Status: accepted
- Date: 2026-12-30
- Milestone: usability follow-up (v1.1.35)
- Related: ADR-043 (the window is a process of its own), ADR-051 (the mode line
  is the core's), ADR-098 (the host's remaining tables move to the core), ADR-100
  (the face and policy vocabularies join the public surface)

## Context

Anansi is keyboard-first, but a browser is also used with a mouse and a fresh
tab should feel like a place of one's own.  Two gaps stood out in `v1.1.34`:

- the tab strip let a pointer switch and close tabs, but there was no visible
  button to open one, and the CUA scheme had no new-tab chord;
- the start page was fixed SXML with anansi's own heading, message and key
  list, with no way to put a person's links or words on it.

The start page is also the first thing a new tab shows.  Hard-coding its text
in `core/anansi/pages.scm` made the friendliest surface in the browser the
least hackable one.

## Options considered

- **A GTK-only new-tab button that sends a key chord or synthesizes input.**
  Rejected: it would bypass the core's command path, act on whatever the page
  or key scheme does with that chord, and hide a core action in the window.
- **A separate new-tab page file with its own template language.**  Rejected:
  the start page is already SXML rendered by the core; adding a second template
  or a file watcher would be a new mechanism beside config rows and `reload-config`.
- **Config rows and one core command.**  Chosen: the existing `config/key-specs.scm`
  inventory and `reload-config` path carry the four page rows, and one
  zero-argument command `new-tab` gives the button, CUA and `M-x` the same path.
- **Free-form HTML from the configuration.**  Rejected: the config sandbox is
  data, not page markup, and injecting raw HTML into the privileged start page
  would widen the surface for little gain.  Links are a list of `Label = URL`
  entries kept only for `http` and `https`.

## Decision

**The start page is rendered from four configuration rows, and the strip's `+`
button sends `new-tab` through the host's command event.**

- **Config rows.**  `start-page-heading` (string, default `"anansi"`; empty
  falls back to `anansi`), `start-page-message` (string, default the one-line
  description; empty hides the lede), `start-page-links` (string-list of
  `"Label = URL"` entries, default `'()`; an entry without `=` or with a scheme
  other than `http`/`https` is skipped), and `start-page-show-keys` (boolean,
  default `#t`).  They are ordinary key-specs, so `--check-config`,
  `--print-config`, `--dump-default-config` and `M-x reload-config` cover them.
- **The page reads them when it is built.**  `(anansi pages)`'s `start-page` and
  `start-page-url` take keyword arguments `#:heading`, `#:message`, `#:links`
  and `#:show-keys?`.  The session reads the current configuration each time it
  renders or addresses the start page, so a reload reaches the next new tab and
  a history or recovery return to `anansi:start` without restarting.
- **The page is friendlier and still mouse-friendly.**  Quick links render as
  clickable cards, the message states the mouse and keyboard paths, and the key
  table names `M-x new-tab` and the tab close key.  It does not list `C-x t 2`:
  `tab-new` takes a URL argument and cannot run from a key alone.  A new face
  `tab-new` (`anansi-tab-new`) styles the strip's `+` button.
- **One `new-tab` command.**  `new-tab` is a zero-argument core command that
  opens a fresh tab on the configured start page through `open-new-tab!`, whose
  start-page special case keeps the buffer page `'start`, the start data URL
  and the display address `anansi:start`.  CUA binds `C-t` to it; Emacs keeps
  `C-x t 2` (`tab-new`, which still asks for a URL) and Vi is unchanged.
- **The button is chrome the core draws; the host routes the click.**  The GTK strip
  ends with a `gtk::Label` `+` styled `anansi-tab-new`, role `Button`, named
  `New tab` for accessibility, with a tooltip and a primary-click gesture.  It
  emits `TabChoice::New`; the window writes the `new-tab` line to the host, the
  host parses it as `WindowInput::NewTab` and sends the existing core command
  event `{"command":"new-tab","sequence":"new-tab-button"}`.  No protocol schema
  change is needed because the command event already carries any command name.
- **Extensions documentation.**  `docs/extensions.md` tells the extension story
  the modes already implement: modes are the extension unit, the shipped modes
  table, adblock as a worked example, a complete example mode, how to load one
  today, and the honest limits (no drop-in directory or remote install yet).

## Consequences

- A person can shape the first thing a new tab shows with four rows they can
  preview with `--print-config` and apply with `M-x reload-config`.
- The new-tab path is one command whether it starts at the `+` button, CUA's
  `C-t` or `M-x new-tab`; the start page stays the core's own buffer, so history
  and recovery behave the same as before.
- The chrome gains one more accessible control and one more face; the CSS
  fixture `protocol/fixtures/policy.json` is regenerated for the new class.
- The start page remains a built-in page with its fixed stylesheet; shipping a
  whole custom HTML page is still out of scope.  Loading a brand-new mode file
  at runtime also still needs the program to install it at start-up; the
  extensions chapter states this rather than promising a hot-load path that
  does not exist.
