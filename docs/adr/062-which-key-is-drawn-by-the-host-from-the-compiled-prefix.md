# ADR-062: which-key is drawn by the host from the compiled prefix

Status: accepted
Date: 2026-12-13
Milestone: M6, after M6-06

## Context

Emacs which-key shows the keys that can follow a prefix after a pause.  Anansi
already has the two halves this needs: the core compiles a keymap, and the host
holds the half-typed prefix between two keystrokes.  The setting also has a home:
the configuration file, whose rows the core owns.

The question is where the hint is made.  A core prompt would take the keyboard
and would put Scheme on the path between two keys.  A host-only environment
variable would be a second configuration system.  A copy of the bindings in the
host would drift from the compiled map.

## Decision

The compiled keymap snapshot gains a sixth field, `which-key`, an optional
object with `enabled` and `delay-ms`.  Its values come from the config rows
`which-key` (default `#t`) and `which-key-delay` (default 600 milliseconds,
bounded 0 through 5000).  The populated snapshot is sent as `keymap.changed`
when the session starts and again when a mode, focus, key scheme or either row
changes it.

The host keeps the prefix state it already keeps.  When a chord enters a prefix,
the host starts the compiled pause.  When the pause ends, the host selects every
binding under the prefix from the snapshot it already has and sends the window a
`WhichKey` value in the chrome state.  One row is the next chord and the command
it runs; a next chord that opens another prefix is one group row.  Completing or
abandoning the prefix, replacing the keymap, clicking the page, moving focus, or
opening a prompt removes the value.  The window draws it above the mode line and
nothing else.

## Alternatives

- **A core prompt.**  It would take the keyboard, need a row model and a close
  path, and would ask the core after a prefix.  That is the per-key call
  invariant 2 forbids, and it would hide the page while a person is still
  typing a key sequence.
- **A host environment variable.**  It would work, but the project's settings
  are Scheme rows with one inventory and one diagnostics path.  A second place
  to set the feature would be a second default to keep in step.
- **A second binding table compiled for which-key.**  The host already receives
  every binding.  A second table would be a copy that a mode's key could miss.

## Consequences

The snapshot is six fields, and the host accepts a snapshot without `which-key`
as enabled after 600 milliseconds.  A delay above the core's bound is refused by
the host as a disagreement, not silently clamped in the data; the displayed
duration is capped at five seconds.  Rows show command names, not docstrings:
the snapshot already carries the names, and a description belongs to `C-h k`.
The panel is a label in the bottom bar, not an overlay, so it cannot cover the
page and needs no new window geometry.  The prefix state, the pause and the
candidate selection are tested without a display; the GTK drawing is compiled
and covered by the gate, but not viewed in this environment.
