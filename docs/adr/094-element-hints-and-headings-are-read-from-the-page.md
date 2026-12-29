# ADR-094 — the page's elements come to the keyboard as prompt rows

- Status: accepted
- Date: 2026-12-27
- Milestone: the chrome's interaction (after ADR-052, ADR-060 and ADR-085; the
  reopen stack is the first slice of M2-08's)
- Related: ADR-052 (the completion stack is the core's), ADR-059 (content rules
  are applied after a load), ADR-060 (the context menu is a core prompt), ADR-085
  (the context menu is configurable), ADR-092 (chapters are cited by name)

## Context

A keyboard-driven browser can open a URL it was told and search the page it is
on, and it still cannot reach the link it is *looking at*.  Every command anansi
had took a name from the person; nothing read the page.

The two engines already have the bridge that makes reading possible --
`view.command` `evaluate` -- and two commands use it:
`password-fill`/`password-save` fill and read a login form (`(anansi password)`)
and `insert-char`/`insert-emoji` insert a glyph at the caret
(`(anansi characters)`).

Both are the same shape: the core builds a script, the engine runs it in the
page and answers a string, and the core parses that string with `(json)`.
Neither is a general answer to "what is on this page?".

Nyxt -- the browser this project is closest to in spirit -- answers it with
**element hints**: one key labels every link and control the page shows, typing
the label follows it.  It reads a long article the same way: the page's headings
as an outline a prompt can jump into (`jump-to-heading`).

A browser that can follow a link it cannot name, and jump to a section of a page
it did not search for, is one a keyboard user can actually live in.

Three smaller gaps sat beside it.  Closing a tab destroyed its page with no way
back, although the tabs chapter's rules already promised that closing is
undoable and named the command (`tab-reopen`, `C-x t u`) that would make it so.

And the only way to read the grammar in force was `C-h k`, one sequence at a
time; a person learning the keys had no cheat sheet.

## Decision

**One module owns the page scripts; the session owns the commands.**

- `(anansi hint)` is internal, like `(anansi password)`.

  It owns the label alphabet (`a` through `z`, then `aa` through `zz` -- 702
  labels, `hint-label`), two records (`<hint>`: label, kind, text, url;
  `<heading>`: level, text), the four scripts and the two parsers.

  It owns no prompt, no session and no policy, so a test reads its labels and
  parses its answers with no browser, display or JSON document.
- The collect script finds what the page is *showing* -- `a[href]`, `button`,
  `input`/`select`/`textarea` (not hidden), `summary`, `[role=link]` and
  `[role=button]` with a box and not hidden by `visibility` or `display` -- in
  document order, paints a label box at each element's corner, keeps the
  elements in `window.__anansiHints` under their labels and answers a JSON array
  of `label`, `kind`, `text` and `url`.

  The labels are painted **by the page**: a label has to sit on the element's
  rectangle, which is the engine's layout, and painting it in the document means
  all three engines show it the same way with no new engine capability.

  The boxes are marked with `data-anansi-hint`, are `pointer-events: none` (the
  page keeps its clicks) and are removed by the next collect, the follow and the
  clear script.
- The follow script looks the label up, removes the boxes and clicks the
  element; it answers `followed` or `stale`.

  A page that changed since the labels were painted is named stale rather than
  acted on: a label is a promise about the element it was drawn on.  The clear
  script removes the boxes and answers `cleared`.
- The heading script does for `h1`-`h6` and `[role=heading]` what the hint
  script does for links (`level` from the tag, or `aria-level` defaulting to 2),
  keeping the elements in `window.__anansiHeadings`; the scroll script scrolls
  the one an index names into view with `scrollIntoView`.

**Three commands read the page, one reports the grammar, one undoes a close.**

- `hint` evaluates the collect script, opens a prompt with one row per element
  and follows the chosen row.

  The row's **title is the label** the page drew, so typing the label narrows
  the prompt to that element and `RET` follows it; the detail is the words the
  element shows, the annotation names the kind and the site, and the preview is
  the address a link would open.

  The action evaluates the follow script **in the view the labels were painted
  in**, not in whatever has focus when `RET` arrives.
- `hint-new-tab` is the same prompt over the links alone -- only a link has an
  address to open in a tab -- and opens the chosen one through `tab-new`, so the
  new tab is a child of this one by `open-new-tab-policy`.
- `jump-heading` opens the page's outline: title is the heading's words, detail
  its level (`h2`), annotation as many `#` as its level, so a long page reads as
  its outline and choosing a row scrolls that heading to the top.
- `describe-bindings` (`C-h b`, beside `C-h k`) leaves one line per binding of
  the composed keymap -- the session's scheme with the focused buffer's modes
  composed over it, in the engine mode the keyboard is in -- in the echo area.

  It reads the same map the host routes with, so the cheat sheet is the grammar.
- `tab-reopen` (`C-x t u`) pops the session's reopen stack: `tab-close` (and a
  click on a tab's close mark) pushes the address the tab showed, the id of the
  tab it hung from and whether it was pinned, twenty entries deep.

  The reopened tab is a new tab, buffer and view under its old parent -- a root
  when it was one or its parent is gone -- pinned again when it was, and the
  page is loaded fresh, so what it shows is what the page is now.

  A subtree close is still refused, so the stack holds whole tabs only.

**The labels are the prompt's, and the prompt's close removes them.**  The
session keeps the hint prompt by identity (`%session-hint-prompt`), as it keeps
the find prompt, and `session-show-prompt!` and `session-close-prompt!` clear
the labels when that prompt is replaced or closed.

That is what makes `ESC` tidy: a prompt that closed without a chosen row still
takes its boxes out of the page.  The clear is best-effort -- the page may have
navigated, the view may be gone -- and it never fails a close.

**The keys.**  In `emacs`, `C-c` is Emacs's prefix for a user's commands and was
free, so the page-reading commands go there (`C-c h` `hint`, `C-c n`
`hint-new-tab`, `C-c j` `jump-heading`) and `C-h b` is Emacs's own
`describe-bindings` beside `C-h k`.

`cua` gets `M-l` for `hint` and `C-h b` under the `C-h` prefix it already had.
`vi` gets the letters a Vim-derived browser already teaches: `f` for `hint`, `F`
for `hint-new-tab`.

**The CI Servo job is opt-in, not `continue-on-error`.**  The workflow that
tried `continue-on-error: true` on a job that calls a reusable workflow was not
a valid workflow: GitHub answered `Unexpected value 'uses'` and failed every run
in zero seconds with no jobs at all, from `v1.1.8` until this release.

The job now runs only when the repository variable `ANANSI_SERVO_CI` is `on`,
which keeps Servo out of the release gate without an illegal key.

## Alternatives

- **Read the page through the accessibility export.**

  The tree `view.command accessibility-tree` answers has roles and names but no
  addresses, and reading it is a second round trip per element; the DOM has the
  `href` the command needs.

  The accessibility tree stays the screen reader's path.
- **Draw the labels in the chrome.**

  The chrome has no per-element geometry: the window draws a page's pixels and
  its own chrome, and telling it where a link is would be a new engine
  capability (and a new protocol event) for something the page can draw itself.

  It would also have to be redrawn on every scroll.
- **Follow a label by re-running the query and clicking the nth match.**

  The second query can answer differently (a page that changed, a scroll, a live
  list); keeping the elements by label in the page makes "the element this label
  was drawn on" the thing that is clicked, and makes a stale label a named
  answer instead of a click on a stranger.
- **One `hint` command with an argument for the target.**  `hint-new-tab` as a
  second command rather than a prefix argument keeps every command in `M-x`
  reachable with no argument, which is the rule the whole registry follows.
- **A reopen stack of subtrees now.**  Closing a parent is refused until a
  subtree close exists; a stack of whole tabs is what a close can push today and
  what `tab-reopen` can bring back honestly.

  The subtree half stays M2-08's.

## Update (2026-12-29): frames, themed labels, a mode's hint policy, and the gaps that stay refused

The follow-ups in #50 close three of the original gaps and name the rest as
refusals rather than leaving them vague.

- **Same-origin frames are read; cross-origin frames are named.**

  The hint prologue walks every visible `iframe`'s `contentDocument`
  recursively, so the page and its same-origin frames are one document list:
  labels are painted in the frame that owns the element, the store keeps the
  element across documents, and the clear prologue removes boxes and the
  injected sheet from every readable document.

  An `iframe` whose `contentDocument` cannot be read is collected by its `src`,
  its `name` or a numbered `frame N` fallback and returned in the answer's
  `frames` array.  `hint` and `hint-new-tab` name every skipped frame in the echo
  area (`hint skipped cross-origin frame: ...`), including when the readable
  documents hold nothing to hint; nothing is silently left out.
- **The labels wear a face, not a fixed chip.**

  `hint-label` is a default face with class `anansi-hint-label` and the compact
  `bold 12px/1.2 monospace` font (`:font`, a CSS `font` shorthand added to the
  face vocabulary); the collect script paints boxes with the face's class and
  no hard-coded colours.  `(anansi face)` now exports `face-css`, which returns
  one face's resting rule for a theme, and the session renders `hint-label` from
  its face registry (rule and class) into a style element marked
  `data-anansi-hint-style` in each document it reads (both rules with a
  `prefers-color-scheme` query when the theme is `system`).  A mode that
  redefines `hint-label` with `defface` restyles the next collection's labels.
  Every collection clears the previous boxes and sheet before painting, so
  repeated `hint` commands never stack labels; opening `hint` while its own
  prompt is open closes that prompt first, so the close does not erase the new
  labels.
- **A mode supplies include and exclude selectors.**

  `make-mode` and `define-mode` take `#:hints`: a list (or producer) of rules
  with an `action` of `include` or `exclude` and a non-empty CSS `selector`.
  An unknown action, an empty selector or a rule missing the selector is refused
  where the mode is defined.  `mode-hint-rules` resolves the slot like the
  intercept and content rule slots, and `hint`/`hint-new-tab` compile the
  focused buffer's enabled modes' selectors into the collect script; an
  `exclude` matches an element or any ancestor via `closest`.  `mode-hints` and
  `mode-hint-rules` join the public surface, and `describe-mode` prints the
  hint-rule count.
- **Following an element is still the page script's `click()`, and no engine
  element handle is promised.**

  The engine capability surface has no element-handle operation, and this
  update does not add one: a label names an element the page keeps in
  `window.__anansiHints`, and following it calls `click()`.  A page handler that
  cancels the event or intercepts a link is the page's answer (the command still
  reports `followed`); an element that was removed or replaced between the
  labels and the choice is refused by name as `stale` rather than clicking a
  stranger.  A pointer the engine owns is a renderer-interface change for a
  later decision, not a hidden promise here.
- **Subtree close and reopen stay M2-08's and are refused today.**

  `tab-reopen` restores whole tabs only; `tab-close` on a tab with children is
  refused by name, and closing the last tab is refused too.  The reopen stack
  and its twenty-entry bound are unchanged.
- **The film has no scene for these features yet.**

  `resources/` and `resources/docs/` are still v1.1.26's: `scripts/demo-gif.scm`
  has no scene for hints, the heading outline or `tab-reopen`, and `maak reshot`
  needs a private `Xvfb` and a real engine that the machine cutting this update
  did not have.  The clips are not re-recorded or embedded here; this is the
  remaining film gap in #50, named rather than claimed.

## Update (v1.1.32): the label font is the shorthand GTK parses

The default `hint-label` face's `:font` is `"bold 12px monospace"` rather than
`"bold 12px/1.2 monospace"`: GTK 4.22's CSS parser rejects the `size/line-height`
form of the `font` shorthand with `Expected a string` and drops the whole rule,
so the chrome's stylesheet carried the hint-label colours, padding, radius and
shadow in a rule no window drew (the golden test printed the parser error on
every window).  A page's own CSS still accepts the line-height form, so the
fallback chip `(anansi hint)` paints before a face arrives keeps it.
