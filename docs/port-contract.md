# anansi — the port contract

*the policy bundle and the chrome state, frozen for macOS and Windows*

> This is the document M8-03 asks for: the two values a port has to speak so it can
> be written without reading the core (README.md, the host; task M8-03).  It is
> the companion of `protocol/schema.json` (the host/core socket) and of the engine
> contract in the engine capability matrix of `docs/architecture.md`.

# What a port implements

A port is another platform's **window program**: the process the host starts beside
itself (ADR-043) to draw the chrome and take the page's input.  On Linux that is
`anansi-window` with GTK 4.  A macOS or Windows port is a program that does the
same three things, and none of them needs the core's Scheme:

1. reads one **window state line** per line on standard input
   ([the window state line](#the-window-state-line)) and draws it;
2. writes the window's own lines on standard output -- `ready`, `closed`, the
   page's input, the prompt clicks and the tab-strip clicks
   ([the window's own lines](#the-windows-own-lines));
3. reads the page's pixels from the page surface directory the host names with
   `--page <directory>` ([the page surface](#the-page-surface)).

A port **may** also host the engine itself: the host starts the window with
`--engine <name>` when the session's engine is one the window can host (Linux's
WebKitGTK adapter is, since `v1.1.0`, ADR-080) and then drives it over the
[engine-control wire](#the-engine-control-wire) on the same two pipes.

A port that hosts no engine is never sent one; a port that is given a name it
cannot host refuses the session on open with an `error` line, naming what it can
host.

The **engine** adapter is a separate contract (the engine capability matrix in `docs/architecture.md`
and the `anansi-view` crate); the **core** is not reimplemented by a port.

The policy bundle is the third value a port may read: the core compiles its
policy into it and the host executes it (README.md, compiled policy).

A port that draws the chrome only needs the window state line; a port that also
executes policy (for example one that hosts the keymap itself) reads [the policy
bundle](#the-policy-bundle).

# Versioning and compatibility

Four contracts have a version of their own and they move independently:

| Contract | Version today | Where the constant lives |
| --- | --- | --- |
| the policy bundle | 3 | `policy-version` in `(anansi policy)` and `POLICY_VERSION` in `anansi-host` |
| the window state line | 1 | `WINDOW_STATE_VERSION` in `anansi-chrome` |
| the engine-control wire | 2 | `ENGINE_WIRE_VERSION` in `anansi-chrome` |
| the host/core socket | 1 | `protocol/schema.json` and the handshake's `protocol` |

The rules are the same for each:

- **A version is refused by name when it is not spoken.**

  The host answers a bundle of another version with a `PolicyError` sentence
  naming both numbers (`the bundle is version 2, and this host speaks 3`); the
  window answers a state of another version with `error ...` naming both numbers
  and the session ends; the socket answers `unsupported-version`.

  A receiver never guesses at a shape it was not written for.
- **An unknown field is ignored.**  A newer peer may add a field within a
  version's shape and an older peer keeps working (the socket's envelope rule,
  the IPC, applied to the other two contracts).

  The state line's fixture test and the socket's corpus both prove this.
- **A missing required field is a malformed refusal naming the field.**  An
  optional field has a documented default and a peer that predates it is not
  refused for omitting it.
- **An enum value that is not in the vocabulary is refused by name**, never
  mapped to a neighbour: an unknown intercept action, content kind or moment, or
  an unknown chrome enum, is an error that says the value and the allowed set.
- **A version bump means a port must change.**

  Within a version, a change is additive: a new optional field or a new enum
  member of a **refused-when-unknown** vocabulary is a version bump, and this
  document moves with it.

# The window state line

The host writes one JSON object per line, UTF-8, newline-delimited, on the
window program's standard input.  The line is one value: the chrome the bar and
the page area draw, and the frame's panes.

It is a **declarative** state -- a backend draws it and decides none of it (the
same rule as `ChromeBackend` in `host/crates/chrome`).  The canonical example is
`protocol/fixtures/window-state.jsonl`, and a test pins that fixture byte for
byte to the writer's output.

```json
{"version":1,"chrome":{"mode_line":{"spans":[{"role":"load","text":"finished"},{"role":"title","text":"Example"},{"role":"url","text":"https://example.org/"}]},"echo":{"kind":"error","spans":[{"role":"echo","text":"the page failed to load"}]},"tabs":{"revision":0,"rows":[]},"prompt":null,"faces":{"theme":"system","light":"","dark":""},"layout":{"interface":"browser","strip-position":"horizontal","strip-width":20,"strip-title-max-chars":32,"strip-close-glyph":"×"},"which_key":null},"panes":[{"view":640,"x":0,"y":0,"width":640,"height":800,"focused":true,"buffer":"b1","frame":{"serial":9,"width":640,"height":800}},{"view":640,"x":640,"y":0,"width":640,"height":800,"focused":false,"buffer":"b2","frame":null}]}
```

## Top level

| Field | Type | Meaning |
| --- | --- | --- |
| `version` | number | the window state version; `1` today.  Required. |
| `chrome` | object | the chrome state ([the chrome state](#the-chrome-state)).  Required. |
| `panes` | array | the frame's panes in the host's view order ([the panes](#the-panes)).  Required; may be empty. |
| `claims` | object | optional, additive within version 1 (ADR-084): `{all, chords}`, the chords the core's compiled keymap claims at the current prefix state; absent claims nothing |

`claims` is the first pass of the window's two-pass input method.  `all` is true
when an open prompt owns the keyboard; `chords` is a sorted array of canonical
chord spellings (`g`, `C-x`, `C-c` while `C-x` is pending, `ESC`) that the host
derived from its router.

The window keeps only this set: a key whose chord is in it cancels any
composition and travels as a `key` input; every other key may be composed by the
window's input method.

## The chrome state

| Field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `mode_line` | object | `{"spans":[]}` | the bottom bar's row: `{spans: [{role, text}]}`, drawn left to right, one styled run per span |
| `echo` | object | `{"kind":"none","spans":[]}` | the echo area: `{kind, spans}` where `kind` is `none`, `message` or `error` ([Enumerations](#enumerations)) |
| `tabs` | object | `{"revision":0,"rows":[]}` | the tab strip: `{revision, rows: [TabRow]}` |
| `prompt` | object or `null` | `null` | the open prompt, or `null` |
| `faces` | object | `{"theme":"system","light":"","dark":""}` | the core's stylesheets and the theme that chose them |
| `layout` | object | `{"interface":"browser","strip-position":"horizontal","strip-width":20,"strip-title-max-chars":32,"strip-close-glyph":"×"}` | the chrome's arrangement: the interface, the tab strip's placement and its drawing constants, and the optional back/forward button placements (`back-button`, `forward-button`; absent means `off`) |
| `which_key` | object or `null` | `null` | the pending-prefix panel, or `null` |

A **span** is `{"role": <SpanRole>, "text": <string>}`.  The text is stored exactly
as the core gave it: a backend wraps, elides or quotes it once, where it draws --
and a long URL is the backend's to ellipsize, not the host's to shorten (the
window's minimum width must not follow a page's title or URL).

A **TabRow** is:

| Field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `id` | number | -- | the core's id for the tab (a positive whole number) |
| `title` | string | -- | the text the row shows (a fallback URL before a page names itself) |
| `active` | boolean | -- | the tab the core made current |
| `pinned` | boolean | -- | the core's pin |
| `depth` | number | -- | nesting under a parent; `0` for a root |
| `lifecycle` | TabLifecycle | `live` | `live`, `unloaded` or `crashed`; absent means `live` |

A **prompt** is:

| Field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `title` | string | -- | the question (already includes a position/total suffix when there is one) |
| `input` | string | -- | what the user has typed |
| `selected` | number | -- | the index of the selected row in `rows` |
| `offset` | number | `0` | the index of `rows[0]` in the whole match list |
| `rows` | array | `[]` | the rendered rows (the core's top-N) |
| `total` | number | `0` | how many rows matched before the core's limit; `0` is an older core that sent none |
| `preview` | string or `null` | `null` | the preview line for the selected row, when there is one |

A **PromptRow** is `{id, title, detail, annotation, marked, attributes}`: `id` and
`title` are strings (required); `detail` and `annotation` default to the empty
string, `marked` to `false`, and `attributes` to an object of string pairs.

A **which_key** panel is
`{prefix, rows: [{key, command, group}], max-chars, max-rows, max-lines}`: the
pending prefix (for example `C-x`), and for each next chord its `key`, the
`command` it runs (empty for a group), and whether it opens another prefix
(`group`).

The three drawing caps are additive within version 1 (ADR-098): absent means 72
characters per row, 12 rows and 14 lines; the core's `keymap.changed` carries
them, and a panel with no caps draws within the defaults.

`faces` is `{theme, light, dark}`: `theme` is `system`, `light` or `dark` and
the two sheets are CSS text the core rendered from its faces.  `theme: system`
means "follow the platform's preference"; a backend that has no preference uses
`light`.

`layout` is
`{interface, strip-position, strip-width, strip-title-max-chars, strip-close-glyph, back-button?, forward-button?}`:
`interface` is `browser` or `emacs`, `strip-position` is `horizontal`, `left`,
`right` or `off`, `strip-width` is the vertical strip's width in columns (10
through 60), `strip-title-max-chars` is the most characters a tab title asks for
before it is ellipsized (8 through 200; absent means 32), and
`strip-close-glyph` is the glyph the close mark draws (absent means `×`; both
carry the core's config, ADR-098).  `back-button` and `forward-button` are
optional placements (`off`, `strip-start`, `strip-end`, `mode-line-start`,
`mode-line-end`, `echo-start` or `echo-end`; absent means `off`) for the
clickable history buttons, which send the command event's `back` or `forward`
when clicked (ADR-113).

The window draws the arrangement the core states: a horizontal strip above the
page, a vertical one beside it, or none at all; the Emacs interface hides the
strip unless the core's layout names one, and the core's face stylesheet draws
its inverse mode line.

## The panes

Each pane is one engine view placed in the frame's logical points:

| Field | Type | Meaning |
| --- | --- | --- |
| `view` | number | the view's id; the page surface file for it is `v<id>.bgra` |
| `x`, `y` | number | the pane's origin in the frame's points |
| `width`, `height` | number | the pane's size in the frame's points |
| `focused` | boolean | whether the keyboard belongs to this pane |
| `buffer` | string or omitted | the id of the core buffer this pane shows; two panes with different ids are an independent split |
| `cursor` | string or omitted | the pointer shape the pane's page asked for, as a CSS/cursor-theme name (`pointer`, `text`, ...); omitted means the default arrow (ADR-093) |
| `frame` | object or `null` | `{serial, width, height}` when the engine has painted one, `null` before the first paint |

A pane's `frame` names a **frame serial** and its size in device pixels; it
never carries pixels.

A pane's `buffer` is the core's buffer id (the same id `view.create` carries,
updated by `view.show`); it is additive and optional within version 1, and a
window uses it to draw the accent that marks a split whose panes show different
pages.

## Enumerations

| Enum | Wire values |
| --- | --- |
| SpanRole | `mode`, `url`, `title`, `load`, `echo` |
| EchoKind | `none`, `message`, `error` |
| TabLifecycle | `live`, `unloaded`, `crashed` |
| Theme | `system`, `light`, `dark` |
| Interface | `browser`, `emacs` |
| StripPosition | `horizontal`, `left`, `right`, `off` |

# The window's own lines

The window program writes lines on standard output, in this order:

1. `ready` once it is on screen, or `error <sentence>` when it could not open.
   A host waits for the first line and ends the session on `error`.
2. `display <json>` the display the window is on, right after `ready` and again
   whenever it changes (ADR-084): ={"scale": <number>, "monitors":
   [{"connector", "model", "x", "y", "width", "height", "scale",
   "primary"}]}`.  =scale` is the scale of the window's surface (fractional on a
   Wayland output that asks for one); the host attaches, re-rects and presents
   every page at it.

   Each monitor's geometry is in logical points and `primary` marks the one
   containing the layout's origin.
3. `closed` when the user closed the window.
4. `input <json>` for one page input event ([Page input](#page-input)).
5. `prompt <json-string>` with a prompt row's id when a click chose a row, or
   `prompt outside` when it hit the chrome outside every row.
6. `tab <json>` with a clicked tab: `{"tab": <id>, "action": "activate"}` for a
   primary click or `{"tab": <id>, "action": "close"}` for a middle click,
   naming the core's tab id the `tab.strip` row carried.

   The core owns tab order and which tab is active, so the window reports the
   click and the host sends it to the core as a `tab.click` event; the core
   applies it through the same switch and close paths the keyboard commands use.
7. `size <json>` with the page area's logical size,
   `{"width": <points>, "height": <points>}`, whenever the allocation changes.

   The host sends it to the core as a `window.resized` event and the core
   resizes its frame with `resize-frame!`, answering with its views' new
   rectangles through `view.show`; a window whose page area grows therefore
   gives the panes the space instead of centring the old frame in empty room.

A line the host does not know is ignored, so a newer window may write more
without breaking an older host; an `input` line that is not valid JSON is a wire
error the host names (`Malformed`) rather than a silent drop.

## Page input

`PageInput` is one JSON object, `{"kind": <kind>, "view": <id>, ...}` with the
kind's fields beside it (the same vocabulary the engine takes, `anansi-view`):

| Kind | Fields |
| --- | --- |
| `pointer` | `action` (`entered`, `left`, `moved`, `pressed`, `released`), `x`, `y`, `button` optionally (`primary`, `secondary`, `middle`, `back`, `forward`), `click_count` optionally (omitted for 1, 2 or 3 for a double or triple click), and the four modifier flags |
| `wheel` | `dx`, `dy` (whole notches), modifier flags |
| `key` | `key` (the name, e.g. `C-x` is `key: "x"` with `control: true`), `state` (`pressed` or `released`), `repeat`, optional `native-code`, modifier flags |
| `text` | `text` (a committed string) |
| `ime` | `phase` (`preedit`, `commit` or `cancelled`), optional `text`, optional `cursor` (a character index into a pre-edit) |
| `scroll` | `phase` (`began`, `changed` or `ended`), `dx`, `dy` (fractional points) |

The modifier flags are `shift`, `control`, `alt`, `logo` on the event object for
`pointer`, `wheel` and `key`.

The window's input method is two-pass (ADR-084): a key whose chord the state's
`claims` holds reaches the host as `key` (with any cancelled pre-edit as an `ime`
`cancelled` line before it); an unclaimed key is offered to the input method,
whose pre-edit, commit and cancellation arrive as `ime` lines, and whose ordinary
commit of a key's own character is sent as the `key` and `text` it always was.

# The engine-control wire

Optional, and only for a window that was asked to host an engine with
`--engine <name>` (Linux's WebKitGTK widget in the pane, ADR-080).  It uses the
same two pipes as everything above, and every line carries a prefix so a state
and a call never share a line:

- `engine <json>`, host to window: one call with its id,
  `{"version":2,"id":<n>,"call":<verb>,...}`.  The verbs are the engine
  contract's calls (`attach`, `destroy`, `focus`, `set-view-rect`, `navigate`,
  `reload`, `stop`, `set-zoom`, `evaluate`, `evaluate-within`,
  `set-preload-scripts`, `find`, `set-intercept-rules`, `set-proxy`,
  `clear-storage`, `open-devtools`, `accessibility-tree`, `apply-permission`,
  `input`, `take-downloads`, `cancel-download`, `save-page`,
  `tracking-prevention`).
- `engine <json>`, window to host: the answer, by id,
  `{"id":<n>,"result":"ok","value":...}` or `{"id":<n>,"result":"err","error":...}`.
  An unanswered call ends at the host's deadline with a sentence.
- `engine-event <json>`, window to host: one view event the engine queued
  (`url-changed`, `title-changed`, `load-changed`, `crashed`, `find-changed`,
  `new-tab-request`), pushed rather than asked for.
- `engine-download <json>`, window to host: one download report, pushed the same
  way.
- `engine-cursor <json>`, window to host: `{"view": <id>, "cursor": "<name>"}`,
  the pointer shape a view's page asked for, pushed when it changes (ADR-093).

A line of another version is refused by name (the version is on every request);
a line the window cannot read is reported on stderr and gets no answer, so the
host's call ends at its deadline rather than silently missing.

# The page surface

The host starts the window program with `--page <directory>`.  The directory
holds one file per view, `v<id>.bgra`, rewritten atomically (a staging file
renamed over it) whenever the engine paints.  A file is:

- a 24-byte header: the four bytes `NGST`, one version byte (`1`), three zero
  bytes, the frame's serial as a little-endian `u64`, then its width and height
  as little-endian =u32=s; then
- the frame's pixels: premultiplied BGRA, four bytes per pixel, rows at
  `width * 4` bytes top to bottom.

A reader must check the header's serial and size against the pane's `frame` and
draw nothing when they disagree: the host may have painted a newer frame between
the state and the read (ADR-046), and the picture it had stays until the state
that names the newer one arrives.

# The policy bundle

The core prints it with `--dump-policy` and sends it as the `policy.set` method's
params; the host decodes it strictly with one decoder
(`host/crates/anansi-host/src/policy.rs`).  The bundle is the data, not a wrapper:
a JSON object with `version` and the eight sections in this order.

| Field | Type | Meaning |
| --- | --- | --- |
| `version` | number | `3` today.  Required. |
| `keys` | object | the compiled keymap: `{mode, bindings: {chord: command}, prefixes: [chord], passthrough: [chord], leader, which-key: {enabled, delay-ms}}` |
| `events` | array of strings | the host-to-core event names the core listens for, sorted |
| `prompt` | object or `false` | `false` (or `null`) when no prompt is open; otherwise `{title, input, selected}` |
| `intercept` | array | request rules: `{action, pattern, mode, path?, domains?, exclude-domains?, party?, types?, to?, headers?}` |
| `chrome` | object | `{theme, light, dark}`: the same value a `faces.changed` event carries |
| `content` | array | content rules: `{kind, mode, text?, url?, when?, sites?, exclude-sites?}` |
| `capabilities` | array of strings | the capability names the enabled modes declared, sorted |
| `downloads` | object | `{unsafe-extensions: [name]}`: the extensions the host never opens a download with, which is the core's `(anansi download)` rule (ADR-095).  A list that is empty or missing is refused by name.  The download's safe file name and directory are the host's (ADR-099) |

An **intercept** rule's `action` is one of:

- `block`: refuse the request;
- `allow`: let a request through that a `block` rule would otherwise match; an
  `allow` rule wins over every matching `block` rule regardless of order;
- `upgrade`: rewrite the scheme to `https`;
- `redirect`: send the request to `to` (required for this action, refused for the
  others);
- `headers`: set the pairs in `headers` (an object of name/value strings, at
  least one, and only for this action).

Every rule names the `pattern` it matches and the `mode` that asked.  A
`pattern` is a request host and matches that host and its subdomains.  An
intercept rule also takes optional matchers that all must match:

- `path`: a literal URL path and query prefix starting with `/`, compared
  against the request's path and query including that leading `/`;
- `domains` or `exclude-domains`: non-empty arrays of page hostnames; `domains`
  limits the rule to pages on one of those hosts or their subdomains, and
  `exclude-domains` exempts pages on one of those hosts or their subdomains;
- `party`: `first-party` (the request host and page host have the same site:
  their last two labels, or the host itself for `localhost` and IP addresses)
  or `third-party` (any other page);
- `types`: a non-empty array of `script`, `image`, `stylesheet`, `font`,
  `media`, `subdocument`, `xmlhttprequest` or `ping`.

A **content** rule's `kind` is `css` or `script`; it carries exactly one of `text`
(inline) and `url` (a file the host reads), and an optional `when` of
`document-start` or `document-end`.  It also takes optional `sites` or
`exclude-sites` arrays of page hostnames: `sites` limits the rule to pages on one
of those hosts or their subdomains, and `exclude-sites` removes those pages, with
an exclusion winning over an inclusion.  A content rule with neither applies to
every page.  The host checks the page's hostname before applying a scoped sheet,
script or document-start preload; a generic rule has no host check.

Unknown sections are ignored (a newer core may add one); a missing required
section or field is refused by name, and so is an unknown action, kind or moment.

# Proving a port

A port's own test suite can parse `protocol/fixtures/window-state.jsonl` and
`protocol/fixtures/policy.json`; the tree's tests do the same on its side:

- `host/crates/chrome/src/window.rs`: the state fixture is byte-for-byte what the
  writer makes; another version is refused by name; a missing version is refused;
  an unknown field is ignored;
- `host/crates/anansi-host/src/policy.rs`: the bundle fixture decodes, the
  version is the core's, an unknown version is refused by name;
- `host/crates/ipc/tests/fixtures.rs` and `fuzz.rs`: the socket's corpus and its
  deterministic mutation smoke.

# What this document does not decide

- **The chrome's look.**  Which CSS, font or widget a port uses is the port's;
  the state names roles and text, not pixels.
- **The window's shape.**  Resizing, placement and the window manager are the
  port's (ADR-050's rule is the Linux window's: draw the frame one point per
  point, centred or clipped, never rescaled).
- **The engine.**  The engine adapter contract is the engine capability matrix and the
  `anansi-view` crate's; a port that embeds a platform engine implements that
  trait and still speaks only the contracts above to the host.
- **The socket.**  `protocol/schema.json` is the host/core wire and keeps its own
  version; this document does not replace it.
