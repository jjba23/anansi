# ADR-062 — which-key is drawn by the host from the compiled prefix

- Status: accepted; amended after the v0.23.0 windowed review
- Date: 2026-12-13
- Milestone: M6, after M6-06

## Context

Emacs which-key shows the keys that can follow a prefix after a pause.  Anansi
already has the two halves this needs: the core compiles a keymap, and the host
holds the half-typed prefix between two keystrokes.  The setting also has a home:
the configuration file, whose rows the core owns.

The question is where the hint is made.  A core prompt would take the keyboard
and would put Scheme on the path between two keys.  A host-only environment
variable would be a second configuration system.

A copy of the bindings in the host would drift from the compiled map.

## Decision

The compiled keymap snapshot gains a sixth field, `which-key`, an optional
object with `enabled` and `delay-ms`.

Its values come from the config rows `which-key` (default `#t`) and
`which-key-delay` (default 600 milliseconds, bounded 0 through 5000).  The
populated snapshot is sent as `keymap.changed` when the session starts and again
when a mode, focus, key scheme or either row changes it.

The host keeps the prefix state it already keeps.  When a chord enters a prefix,
the host starts the compiled pause.  When the pause ends, the host selects every
binding under the prefix from the snapshot it already has and sends the window a
`WhichKey` value in the chrome state.

One row is the next chord and the command it runs; a next chord that opens
another prefix is one group row.  Completing or abandoning the prefix, replacing
the keymap, clicking the page, moving focus, or opening a prompt removes the
value.  The window draws it above the mode line and nothing else.

## Alternatives

- **A core prompt.**  It would take the keyboard, need a row model and a close
  path, and would ask the core after a prefix.

  That is the per-key call invariant 2 forbids, and it would hide the page while
  a person is still typing a key sequence.
- **A host environment variable.**  It would work, but the project's settings
  are Scheme rows with one inventory and one diagnostics path.

  A second place to set the feature would be a second default to keep in step.
- **A second binding table compiled for which-key.**  The host already receives
  every binding.

  A second table would be a copy that a mode's key could miss.

## Consequences

The snapshot is six fields, and the host accepts a snapshot without `which-key`
as enabled after 600 milliseconds.  A delay above the core's bound is refused by
the host as a disagreement, not silently clamped in the data; the displayed
duration is capped at five seconds.

Rows show command names, not docstrings: the snapshot already carries the names,
and a description belongs to `C-h k`.  The original decision made the panel a
label in the bottom bar, not an overlay, so it could not cover the page and
needed no new window geometry.

The amendment below replaces that shape; the rest of this section still holds.
The prefix state, the pause and the candidate selection are tested without a
display; the GTK drawing is compiled and covered by the gate.

## Amendment: the panel is an overlay

The v0.23.0 windowed review found two things a headless check could not see.  A
bar row made the window taller while a prefix waited, and the window stayed
taller after the hint hid, leaving a blank strip below the page.

GTK also sent a pointer motion when the row changed the window's allocation; the
host ended a prefix on any pointer event, so that motion hid the panel before
the next chord could continue it.

The panel is now a bounded `GtkOverlay` at the focused pane's bottom-left
corner.  It accepts no pointer events, so a click on it is a click on the page,
and it neither resizes the window nor moves the page.

The window places it with the same `Placement` that centres the core's frame, so
a window larger than the frame keeps the panel on the pane and not in the empty
room around it.  The host ends a prefix on a pointer button, wheel or scroll,
not on a bare motion.

The rest of this record is unchanged except the paragraph above that describes
the bottom bar.
