# protocol fixtures

The conformance corpus of the anansi IPC contract.  Each file is UTF-8
newline-delimited JSON, one message per line, exactly as it would appear on the
wire (README.md, the IPC), and every line is validated against
`protocol/schema.json` by the tests in `host/crates/ipc/tests/`.  The M0 and M1
files are complete conversations from handshake to quit; `valid-m2.jsonl` holds
an ordinary prompt snapshot, four `prompt.input` edits (text, two keys -- `RET`
and `PGDN` -- and a clicked row), a `view.context-menu` event with a link and a
selection, a menu
prompt snapshot with its frame anchor and a `hover` input, a close, one
`prompt.rank` request and answer, and the find request and the `view.find-changed`
reports it
causes, because the prompt events need no request and the ranking needs no open
prompt.  `valid-m4.jsonl` is the derived index's traffic in one file: the
`tree.append` events the core sends, the three queries and the rebuild the host
answers, and the two refusals a store makes.  The same file ends with the
download table's traffic (M4-09): two `download.progress` reports, one
`download.finished` for a completed file, the `download.open` and
`download.reveal` requests and their answers, a second download's progress, a
`download.cancel`, and the cancelled end it causes.  `valid-m5.jsonl` is the two
commands M5 adds to a view: the proxy command's two shapes (a SOCKS5 endpoint for
one view and the direct route that clears it) and a site-data clear that answers
its four counts.  `invalid-m5.jsonl` is those commands refused three ways: a
proxy with no `kind`, a clear whose origin carries a path, and a clear with no
origin.  `valid-m6.jsonl` is the save-page command in both formats, the two
the engine capability matrix operations this build now answers (`devtools` and
`accessibility-tree`), a permission decision applied to one origin, and the two
permission events a page's request travels through: `view.permission-request`
from the host to the core and `view.permission-decision` back, in both verdicts;
the host writes the file, so save-page answers with the same empty object a stop
answers with.  `invalid-m6.jsonl` refuses a format outside the two, a save with
no path, a path that is empty, two commands whose arguments are not an object, a
permission request whose origin carries a path or whose kind is outside the
core's vocabulary, a decision whose verdict is neither allow nor deny, and a
decision with no view.

`valid-scroll.jsonl` is the paged scroll command and its empty answer:
`{"deltaX":0,"deltaY":720}` moves the view down 720 logical points, which the host
eases over the frame clock.  `invalid-scroll.jsonl` is that command refused two
ways: a scroll with no `deltaY`, and a `deltaY` past the ±100000-point bound.

Both kinds of file exist for one reason: a schema that only ever sees messages
it accepts proves nothing.  `valid-*` keeps a change from rejecting a message
that is still legitimate, `invalid-*` keeps a change from quietly widening what
the contract accepts.  Together they are the reason the schema is a gate and
not a comment, and they are also documentation a reader can copy: each valid
M0/M1 file is one short conversation from handshake to quit, and `valid-m2`
shows the standalone M2 messages.

# valid-m0.jsonl

One conversation of the M0 minimum, in order: the handshake (`hello` from the
core, `hello-ack` from the host), a `view.create` request and its answer, a
`view.command` `navigate` and its answer, the three events a load produces on the
host's frame clock, a `view.command` `evaluate` and its answer, a second navigation whose load fails
(the navigation is answered `ok` and the engine's reason arrives in the event's
optional `error`), a `view.destroy`, a `quit`, and their answers.

Two lines carry a field named `x-unknown-field` that the schema does not name.
They are not a mistake: they are the corpus's proof that an unknown **field** is
ignored, which is what keeps a newer peer loadable.  Do not remove them; the
unknown-field test fails without them.

The values are the ones README.md's own transcript uses -- view `v7`, buffer
`b7`, the `example.org` URLs -- so that the file and the IPC can be read
side by side.

# valid-m1.jsonl

The M1 conversation: the handshake (its `hello-ack` names the engine the host
drives, the field M1-05 added; `valid-m0.jsonl` keeps the older ack without it,
so the optional field is covered both ways), the `keymap.changed` and
`faces.changed` events the core pushes before its first request, a `chrome.rows`
event of the shape a command's answer leaves (the echo area a window draws; here
two rows, not a cleared area), a `view.create`, a `view.command` `navigate` with the
four events its load produces, a `command` event routing `g` to `reload`, a
`view.command` `reload` with an empty `arguments` object and the started and title
events its load reports on the host's frame clock, a `command` event routing `C-g`
to `stop` while that load is still in progress, a `view.command` `stop` with an
empty `arguments` object, the load-end event it causes, a `view.command` `zoom`
with `{"factor":1.5}`, a `view.destroy` and a `quit`.

The keymap names both `g` and `F5` for `reload`, `C-g` for `stop` and `C-x C-+`
for `zoom`, because the window has one live snapshot until a settings file selects
a scheme.  The
`command` event carries the sequence for a diagnostic and the command name the
core runs; it is reliable, so unlike the view reports it may not be coalesced.

The reload is the point of the command.  Its `arguments` is `{}` because the
engine reloads the page the view is already on: a URL here would be a second,
contradictory source of truth, and the load events carry the URL instead.  It
also has no `view.url-changed` event, because a reload of a page that does not
redirect is the same URL, not a new one.

`stop` takes `{}` for the same reason: it cancels the load the engine is already
running, and a URL or any other argument would be a second source of truth.  The
fixture ends the load with the engine reporting it as finished, which is the event a
real engine sends when its loader stops.

A `navigate` may also carry a `display` string beside its `url`.  The engine
still loads `url`; `display` is the readable address the host puts in its chrome
when the two differ, as they do for the start and error pages, whose `url` is a
percent-encoded `data:` document.  A navigation without `display` shows `url`,
which is what the fixture's ordinary `example.org` navigation does.  A display
may carry a `displayState` too, so an error page's chrome keeps saying `failed`
after the explanation document itself has finished; `valid-m1-internal-page.jsonl`
is the one-line corpus for both fields.

`zoom` takes `{"factor":1.5}`: page zoom is a new value for the engine, not a
navigation, so there is no URL and no load event.  The factor is a number rather
than a percentage string because the engine's zoom API takes a number and the
core's prompt is where text becomes one.

# valid-m2.jsonl

The M2 prompt corpus: an ordinary `prompt` snapshot with a title, input,
selected index, a total count, a marked row with an annotation and an attribute,
and a preview; three `prompt.input` edits carrying typed text, then `RET`, then
the id of the row a pointer clicked; a `view.context-menu` with the link and
selected text a right click found; a traditional menu prompt with `style` `menu`
and a frame `anchor`, then a `prompt.input` kind `hover` naming a row; and
`prompt.close`.  The snapshot is what the core's
`prompt-event' builds and the host's `prompt' handler reads, the inputs are the
host's edits and each is followed by a fresh snapshot in a real session, and the
close is how the area goes away.  An empty `rows` array is deliberately
different from a close: it is an open prompt with no match.  The schema also
admits an anchor only on a prompt with style `menu` (ADR-085); both a menu
prompt without an anchor and an ordinary prompt with one are rejected by the
invalid corpus, and the host's M2 tests cover the refusals and the hover
handling.  The last pair is
M2-02's `prompt.rank` request and its answer: the core sent two cursorily
matching rows (a word-start and a mid-word match), and the host answered the
best ids and the scores the ported scorer gives them without copying a row's
text back.  The scores are exact: a test pins the scorer's formula so a fixture
does not quietly become fiction.  The last three pairs are M2-04's find: a
`view.command` `find` for `anansi` and its empty answer (a find is accepted,
not awaited); the two `view.find-changed` reports the engine sends while and
after it counts; and a `find` whose `query` is empty with all three options
spelled out, which is how a cancelled search stops the engine's find.  The count
travels in the event because an engine counts a page it is still searching, so
the answer could only ever be the host's guess.

# valid-tabs.jsonl

The tab strip and its clicks: one `tab.strip` snapshot with two tabs (one active and
live, one nested and unloaded), then the two `tab.click` lines a mouse produces --
a primary click that activates the second tab, and a middle click that closes the
first.  The click carries the core's tab id and the action (`activate` or `close`),
which is what the host sends when the window hit-tests the strip's labels; the core
owns tab order and which tab is active, so the click is a request it applies through
the same switch and close paths `tab-next` and `tab-close` use.  Both events are
reliable, so unlike the view reports they may not be coalesced.

# invalid-m2.jsonl

Nine lines, each rejected for a different reason: a `prompt` with a negative
`selected` index (the host's prompt deserializer must not receive a selection no
row can satisfy); a `prompt.rank` with a zero `limit` (the method's range starts
at one); a `prompt.rank` whose row `title` is a number, not text (the scorer
must not be handed a row it cannot read); a `prompt.input` whose `kind` is
`key` but whose `value` `Backspace`, which is not one of the five canonical
key names the core handles; a `view.command` `find` with no `query`, because
the query is what the command is; a `view.find-changed` whose `matches` is
negative, because a count is not; a `view.find-changed` with no `final`
flag, because a reader could not tell a partial count from a settled one; a
menu prompt with no `anchor`, because it could not open at a point; and an
ordinary prompt that carries an `anchor`, because it opens at the bottom.

# valid-m4.jsonl

The derived index, core to host and back (M4-03).  Four `tree.append` events --
two visit batches, one bookmark, one outline -- then the three queries and the
rebuild, and finally the two refusals a person will actually meet: a question
about a tree this index does not answer, and a rebuild of a file the store
refused.

The appended nodes are tuples in their tree's own column order, which is what
`docs/host.md`'s transcript writes (`[[13,12,"https://a","https://a","A",1769260331,"chromium",1]]`):
the visit tuple is `[id parent url canonical title at engine visits]`, the
bookmark tuple is `[path name url added tags checked_at status moved_to]`, and the
outline tuple is `[store node parent url title depth]`.  One batch carries at most 4,096 nodes, a count bound beside the line's byte bound.  A `null` canonical is
deliberate: the column exists now and M4-04's merge is what fills it.  The
answers are the triple a caller acts on: `tree.subtree` and `tree.siblings` answer
`nodes` in that same tuple shape (in pre-order for a subtree), `tree.search`
answers `rows` of `{id, score, title, url}`, and `tree.rebuild` answers the count
and not the nodes, because ten thousand nodes do not fit one line and the core
already owns the tree it asked to have indexed.

`id 65` is `capability-missing`: the outline tree's rows are written by
`tree.append` and are not answered by `tree.search` in this build, because an
outline node's identity is `(store, node)` and a query that carries one integer
would be a different question.  `id 66` is `store-failed`: the store's own
sentence travels in the message, with the line and column of the file it refused,
because a rebuild that replaced the visit table with a file it could not read
would be history a person lost without an error to explain it.

# invalid-m4.jsonl

Sixteen lines, each rejected for a different reason, and each a message a peer
could plausibly send: a `tree.append` naming `download`, a tree the schema's
`$defs.tree` does not have; a visit tuple with seven items, one column short of
the eight a visit has; a visit whose `parent` is the string `"12"` rather than a
number; a bookmark whose `tags` is one string instead of a list of them; a
`tree.append` whose `nodes` is an object; a `tree.subtree` with no `id`; one whose
`depth` is 100,000, past the index's own walk guard; a `tree.search` with a zero
`limit`; one whose `query` is a number; a `tree.rebuild` that names no file; a
`tree.siblings` whose `id` is text; a `download.finished` whose `status` is
`paused`, which is not one of the three ends; a `download.progress` with no byte
count; one whose `received` is negative; a `download.cancel` that names no
download; and a visit whose root `parent` is the boolean `false` -- the shape a
core sends when it encodes Scheme's `#f` instead of the null the schema names.

# invalid-m0.jsonl

One line per rejection kind, and each line stays rejected:

1. a line that is not JSON at all (a truncated request);
2. a request with no `id`, which nothing could be answered to;
3. a request naming `view.show`, a method that belongs to a later task and is
   therefore an unknown method here -- an unknown method is an error, unlike an
   unknown field;
4. an error response whose kind is not in the schema's closed vocabulary;
5. an event whose name the core does not know;
6. a response whose `ok` is neither `true` nor `false`.

The test is written so that a line that starts passing -- because someone
loosened the schema -- fails the suite: for every line it asserts that the line
is either not JSON or not schema-valid, so a line that becomes valid turns the
suite red instead of being skipped.

# Adding a fixture

Add to `valid-<milestone>.jsonl` or `invalid-<milestone>.jsonl` rather than
editing these, unless the change **is** the M0 minimum.  The test globs
`protocol/fixtures/valid-*.jsonl` and `invalid-*.jsonl`, so a new file with one
of those names is picked up with no test change.

# keys-emacs.json

Not a transcript: one line of JSON, and the compiled keymap snapshot the core
hands the host (README.md, the key routing and compiled policy; task M1-03).  It is here because
it is the same kind of artefact as the corpus above -- a value that crosses the
seam between the two processes -- and because it has two readers that must agree:

- the **core** writes it.  `scripts/policy-snapshot.scm` prints the emacs scheme's
  snapshot, and `core/tests/veritas/unit/keys.scm` fails when the module stops
  compiling to exactly this text.  Regenerate it with

  ```
  guile scripts/policy-snapshot.scm > protocol/fixtures/keys-emacs.json
  ```

  and a change to a binding, a prefix, a passthrough or the leader lands as a diff
  in this file rather than as a surprise in the host.
- the **host** decodes it.  `host/crates/input/tests/snapshot.rs` decodes it into
  `anansi_input::Snapshot`, re-spells every sequence in the chord grammar to
  prove the two languages agree on what a key is called, and routes `C-x C-f` to
  the command the core bound it to.

The six fields are the key routing's: `which-key` (the optional `enabled` and
`delay-ms` presentation object), `mode` (which engine mode the bindings apply
in), `bindings` (canonical sequence to command name), `prefixes` (the sequences
that are half-typed grammar), `passthrough` (the chords the page keeps) and
`leader` (the one chord the core receives in every engine mode).  Unknown fields
are ignored by the decoder, which is the IPC's envelope rule applied to the
same kind of value: a newer core stays loadable in an older host.

# policy.json

Not a transcript either: one line of JSON, and the whole **policy bundle** the core
compiles for the host to execute (README.md, compiled policy; task M3-06).  It is
the larger sibling of `keys-emacs.json` -- the keys section is that same snapshot
-- with the other six sections beside it: `events`, `prompt`, `intercept`,
`chrome`, `content` and `capabilities`.

It has the same two readers, for the same reason:

- the **core** writes it.  `scripts/policy-bundle.scm` prints the bundle for a
  session on the table's defaults, and `core/tests/veritas/unit/policy.scm`
  compares the running session's bundle with this text byte for byte.
  Regenerate it with

  ```
  guile scripts/policy-bundle.scm > protocol/fixtures/policy.json
  ```

  and a new default, a new binding or a new face lands as a diff in this file
  rather than as a surprise in the window.
- the **host** decodes it.  `host/crates/anansi-host/src/policy.rs` is the decoder,
  and `host/crates/anansi-host/tests/m3_06_policy.rs` decodes this file and asserts
  the refusals around it: a version the host does not speak, a missing section, a
  rule with an action or a kind nobody implements, a content rule with both a text
  and a URL.  `anansi --dump-policy` prints the file's own bytes after that decoder
  has accepted them, so a person never reads a bundle the host could not run.

A section is an object field, so the IPC's envelope rule applies: an unknown
section is ignored and kept for a dump, which is what lets a newer core stay
loadable in an older host.  An absent **prompt** is `false`, not `null`, because
the core's absent value is Scheme's `#f` and `(json)` writes it as `false`; the
decoder accepts a `null` too.

# window-state.jsonl

The window state line (M8-03): one line of the host-to-window pipe, the value
`host/crates/chrome/src/window.rs` writes and a chrome window program on another
platform reads.  It is not a socket message and `protocol/schema.json` does not
describe it; the contract is `docs/port-contract.md`, and the fixture is pinned
byte for byte by `the_window_state_fixture_is_the_line_this_writer_makes` in that
file's tests, so a field added to the chrome state or the panes cannot land
without the document and the fixture moving with it.
