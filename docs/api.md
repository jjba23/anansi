# anansi -- API reference

This is the public Scheme surface, generated from the running `(anansi api)`
module: every name it exports and the docstring the live image holds for it
(README.md, the hackability contract, item 10).  Do not edit it by hand: `maak api-docs`
rewrites it, and `maak docs` fails when the file and the live module disagree.

## `accessibility-tree`

Show the focused page's accessibility tree, or say why this engine has none.

This is the `accessibility-tree` command.  The answer is the engine's own export,
reported as its size, because the tree is the page's and the core does not
re-render it.  Both real engines export one: WebKit reads the page from the
session's AT-SPI bus (ADR-067) and Chromium from CEF's windowless accessibility
handler (ADR-081).  An engine that cannot -- the scripted double -- makes the
host answer capability-missing with `accessibility-tree` as the reason and the
command refuses with that sentence (the engine capability matrix).

```
(accessibility-tree session)
```

## `adblock-allow-hosts`

Return the host-only patterns `compilation` allows.

The list is sorted and duplicate-free; its entries are the host-only
`@@||host^` rules plus the `adblock-allow` patterns the caller passed
to `adblock-compile`.  Path- or option-scoped allow rules are not here:
their full shape is in `adblock-intercept-rules`.

## `adblock-block-hosts`

Return the host patterns of `compilation`'s block rules.

The list is sorted, duplicate-free and lower-cased; a host with two block rules
that differ only in their path or options is named once.  A block rule that is a
subdomain of a broader host-only block rule is collapsed into its parent.

## `adblock-compilation?`

Return `#t` when `value` is a compiled adblock rule set.

## `adblock-compile`

Compile filter-list `texts` into one engine-neutral rule set.

`texts` is a list of strings in Adblock Plus (EasyList) syntax, hosts-file
syntax, or bare hostnames per line.  The compiler keeps the rules the policy
bundle can enforce without guessing: host-anchored block rules
(`||host^`), path rules (`||host/ads/`), options the contract carries
(`$domain=`, `$third-party` and `$first-party`, and the resource
types `script`, `image`, `stylesheet`, `font`, `media`,
`subdocument`, `xmlhttprequest` and `ping`), allow rules
(`@@...`), hosts-file entries, bare hostnames, generic element-hiding
rules (`##selector`), site-scoped hiding
(`example.com##selector`, `~example.com##selector`) and hiding
exceptions (`example.com#@#selector`).

Exceptions, including the host patterns in `allow` such as the
`adblock-allow` row, compile to `allow` rules and win over every
matching block rule; an allow rule scoped by path or options carves only the
requests it matches.  A selector's hide and exception domains are resolved into
disjoint sites on the content rules.

Rules this compiler cannot apply faithfully are counted by reason in
`adblock-skipped` instead of being widened: `option` (another option,
a negated resource type or a mixed include/exclude `$domain=` list),
`path` (a path pattern with a wildcard or separator), `pattern`
(another network pattern, wildcard or regular expression),
`cosmetic-extended`, `scriptlet`, and `invalid` (a malformed
hosts entry, selector or domain list).

```
(adblock-compile (list "||ads.example.com^\n##.ad-banner\n"))
```

## `adblock-content-rules`

Return the content rules `compilation` contributes.

Selectors with the same effective site scope share one CSS sheet: one
`display: none !important` rule per selector, so one selector the engine
cannot parse does not take the others down with it.  A scoped sheet carries
`sites` and/or `exclude-sites` vectors; a generic sheet carries
neither.  When the compilation hides nothing the answer is the empty list,
because a mode with no element-hiding rules must add no empty sheet.

## `adblock-hide-selectors`

Return every CSS selector `compilation` hides somewhere.

The list is sorted and duplicate-free.  A selector came from a generic
`##selector` rule or a site-scoped rule; a selector an exception removes on
every site is not here.  Each selector's sites are in the content rules.

## `adblock-intercept-rules`

Return the intercept rules `compilation` contributes.

Every block rule comes first, in host order, and every allow rule after it, so
an engine that applies rules in order gives the allow rule the last word.  Each
rule is the policy bundle's mode-rule shape: an alist with string keys
`action` (`block` or `allow`) and `pattern`, plus the
optional `path`, `domains`, `exclude-domains`, `party` and
`types` keys the rule carries.

## `adblock-skipped`

Return the rules `compilation` could not enforce, as a `(reason . count)' alist.

The reasons are the symbols `option`, `path`, `pattern`,
`cosmetic-extended`, `scriptlet` and `invalid`; a reason with no
rules is omitted.  The alist is in that fixed order, so two compiles of the same
lists compare equal.

## `add-hook-handler!`

Add `handler` to the hook `name` in `registry`, and return the hook.

Handlers run in the order they were added: the first added runs first, and a later
one cannot jump the queue.  `handler` is a procedure called as
`(HANDLER session event)`, and an unknown name, a value that is not a
procedure and a handler already on the hook are each refused by name -- the last one
because removing a handler would otherwise be ambiguous.

## `anansi-version`

Return the version of this checkout as a string.

The result is a semantic version, `"MAJOR.MINOR.PATCH"`, such as
`"0.10.0"`.  It names the tree the running core was read from and it is
the string the host reports, so a user filing a report and a developer reading
the checkout are talking about one thing.

```
(anansi-version)
=> "0.22.0"
```

## `apply-appearance!`

Rewrite `registry`'s faces for the configured appearance and return it.

`glass?` turns on the frosted glass: every surface face's hex background
becomes an `rgba(...)` colour whose alpha is `opacity` percent, and the
surface faces gain `:backdrop-blur` with `blur` pixels unless they
already name one.  `accent` is a CSS colour that replaces the accent
faces' foreground, or `#f` (or the empty string) to keep the defaults.  `interface` is
`browser` or `emacs`; the Emacs interface draws its mode line inverse
so the status row reads the way an Emacs user expects.  `scale` is the UI
scale as a whole percentage from 50 through 300: every `px` length the
faces name -- font sizes, padding, borders, radii and shadows -- is multiplied
by it, so the chrome's text and spacing grow or shrink together; the blur
radius stays `blur`'s and a transition's timings stay times.

This is a transformation of the faces the registry already holds, not a second
palette: `defface` stays the only place a face is defined, and a mode that
redefines a face after this runs still wins.  Every argument is checked by name,
so a bad blur radius, opacity or scale is a sentence rather than a stylesheet
GTK drops half of.

## `apply-auto-rules!`

Enable the modes `session`'s auto-rules ask for on `buffer`'s page.

This is the whole of what a rule does, and it is called when a page commits, when
a reload changes the rules and by the two commands that edit them.  The rules
that match the buffer's URL name the modes the page should have: the ones the
buffer does not have yet are enabled (the rule is the person's instruction, so
their capabilities are granted rather than asked about), and the modes a rule
turned on for a page that no longer matches are disabled.  A mode the person
enabled by hand stays on, because only the names in the buffer's
`auto-rule-modes` variable are ever turned off.

A rule whose mode name this session does not have enables nothing, and a mode
callback that fails is a row rather than a refusal; answers those rows, oldest
first, and writes no echo of its own.

```
(apply-auto-rules! session session-buffer)
```

## `apply-configured-auto-rules!`

Read the configuration's `auto-rules' row and re-apply it to every buffer.

Answers the finding rows: a row that is not a rule, a rule that names a mode this
session does not have, and any row a mode change raised.  Every buffer the
session shows is re-armed, so a reload that added a rule turns its modes on
without a navigation and a reload that dropped one takes its modes away again --
the same rule `reload-config' applies the `modes' row by.

```
(apply-configured-auto-rules! session (session-config session))
```

## `argument-kind-prompt`

Return the words that name `kind` to a user, without punctuation.

It is what a prompt shows before the cursor -- `"URL"` for `url` --
and it lives here rather than in the prompt so that two callers cannot ask the
same question in two ways.  `kind` must be one of `argument-kinds`;
anything else is refused by name, because a question nobody knows how to word is
a bug in the command that asked it.

```
(argument-kind-prompt 'url)
=> "URL"
```

## `argument-kinds`

Return the kinds an interactive spec may name, as a list of symbols.

A kind is both the way an argument is asked for and the way its answer is
checked, so this list is what a mode author reads before writing
`#:interactive`.  It holds `url`, `number`, `engine` and
`id`: `open-url` asks for an address, `zoom` asks for a zoom
factor, `switch-engine` asks for an engine name and the precise activation
commands ask for a tab or buffer id, and a vocabulary of kinds nobody uses is a
shape later work would have to undo.

```
(argument-kinds)
=> (url number engine id)
```

## `argument-value-valid?`

Return `#t` when `value` is an answer to a question of `kind`.

This is the check between the prompt and the command: what a prompt answers is a
string somebody typed, and a command applied to an empty URL would fail a frame
deeper, with a sentence about a URL instead of a sentence about the question.
`url` is a non-empty string; canonicalisation and the
scheme-versus-search decision are araneola's and the trees', not this
predicate's.  `number` is a real number, or a string that `string->number'
reads as one: a prompt returns text, and the command that asked for a number is
where its range is checked.  `engine` is one of the names
`protocol/schema.json` `$defs.engine` declares
(`chromium`, `webkit`, `servo`, `mock`): a name outside
that vocabulary would make the `view.create` that follows an invalid
message, so it is refused before anything is sent.  Which of the names the
running host can actually serve is a different question, answered by the host.
`id` is a non-empty string or a positive whole number, the two shapes a
tab's or a buffer's id reaches a command as from a typed line or from a
client's JSON arguments.

```
(argument-value-valid? 'url "https://example.org/")
=> #t
(argument-value-valid? 'url "")
=> #f
(argument-value-valid? 'number "1.5")
=> #t
```

## `auto-rule-add`

Add a rule that turns modes on for the sites the rule matches.

This is the `auto-rule-add` command.  Its prompt takes one line typed the
way a configuration row is written: a host such as `example.com`, which
covers that host and its subdomains, or an absolute URL prefix such as
`https://example.com/docs`, then the mode names to enable there, separated
by spaces.  The row previews what the rule would do while it is typed, and a row
that is not a rule says why.  Return adds the rule to this session and re-arms
every buffer at once, so the page in focus changes without a reload; a mode name
this session does not have, and a pattern the configuration's `auto-rules`
row already rules, are refused by name.  A rule added here lives until the
session ends: the configuration's row is what survives a restart.

```
(auto-rule-add session)
```

## `auto-rule-delete`

Remove a rule this session added, choosing from the rules in force.

This is the `auto-rule-delete` command.  Its prompt lists every rule in
force -- the configuration's row first, then the rules commands added -- with the
modes each enables and where it came from.  Choosing one this session holds
removes it and re-arms every buffer, so a page whose modes the rule turned on
loses them at once; choosing one the configuration's `auto-rules` row gave
is refused by name, because the row is the file's and a reload would put the rule
back.  A session with no rules says so and opens no prompt.

```
(auto-rule-delete session)
```

## `back`

Go back to the visit before the focused buffer's page.

This is the `back` command.  The browser's history is the session's visit
tree and a buffer's place in it is a cursor, so going back is a move to the
parent visit -- not the engine's own back list, which belongs to the engine
(the trees).  Every pane showing the buffer is navigated to the parent's URL
and the buffer's cursor moves with it; no visit is recorded, because the page was
already visited.

A buffer that has not navigated yet, a cursor at the root of its branch, and a
focused window with no view each refuse by name: there is nothing for the command
to go back to, and a silent no-op would leave the user unsure whether the key
arrived.  The buffer is returned, as `open-url' and `reload' return theirs.

## `bookmark-jump`

Choose a bookmark and open it.

This is the `bookmark-jump` command.  Its rows are every link in the session's
bookmark tree, depth first, labelled with the name the link was given and detailed
with the folder it sits in, so two bookmarks of the same page in two folders are
two rows a person can tell apart.  Choosing a row runs `open-url`, so the jump
is an ordinary navigation and becomes a new child of the current visit.  A tree
with no link opens a prompt with nothing in it rather than refusing: M-x reaches
this command whether or not anything has been bookmarked yet, and an empty list of
bookmarks is not an error in the command somebody just typed.

## `buffer-activate`

Make the buffer ID the focused buffer, activating the tab that shows it.

This is the `buffer-activate` command.  It is the precise half of
`switch-buffer`: a client or a mode that already knows which buffer it
wants names it by id instead of choosing from a prompt.  ID is a buffer id such
as `"b1"` or its number (`1`); a buffer in another tab activates that
tab first, and an id no window shows is refused by name.

## `buffer-engine`

Return the name of the engine that renders `buffer`, as a string.

`"chromium"` was the only engine M0 had; M1-05 makes the slot switchable,
and the name is still data and not a decision: no code in the core branches on
the result (the processes).  An engine is added by adding an adapter and a
capability table.

## `buffer-id`

Return `buffer`'s id, as the string the core minted.

The id is what the host records when it creates a view for a pane showing this
buffer and what every message about this buffer repeats (`"buffer"` in
`view.create`), so it is the one part of a buffer that never changes.  It is
not an engine view handle: a buffer may have several panes showing it, each with
its own view (`window-view`).

## `buffer-load-state`

Return `buffer`'s load state as one of four symbols.

The four are `unloaded`, `started`, `finished` and `failed`.
`unloaded` is the core's own -- a buffer nobody has navigated -- and the
other three are the protocol's `$defs.loadState`.  The state says what the
*core* last did or was told; a load the engine gave up on is
`failed` once its event has been applied.

## `buffer-modes`

Return the names of the modes enabled on `buffer`, in enable order.

The names are symbols and the mode values live in the session's mode registry
(M3-01), so a buffer records *what* it has on and the session owns what a mode
is.  An empty list is a buffer with no modes -- every new buffer -- and the order
is the order they were enabled, which is the tie-break `compose-modes' reads for
two modes of equal priority.

The list is the buffer's own: read it, and enable or disable a mode with
`enable-mode' and `disable-mode', not by writing this list behind the session's
back.

## `buffer-page`

Return the internal page `buffer` is showing, or `#f`.

`#f` is an ordinary page addressed by `buffer-url'; `start` is the
start page (M1-04) and `error` is the page shown after a load failed.  The
page is the buffer's state, not the pane's, because every pane showing this
buffer shows the same page.

## `buffer-page-url`

Return the data URL the engine loads for `buffer`'s internal page.

It is `#f` when the buffer is on an ordinary page.  The URL is kept apart
from `buffer-url' so that a mode line names `anansi:start` or the URL
that failed rather than the percent-encoded document an engine is given.

## `buffer-title`

Return `buffer`'s title as the engine last reported it, or `#f`.

`#f` means no title has been reported yet, which is the honest answer both
before a page has loaded and for a page that has none: the engine is the
authority on titles (the IPC), so the core never composes one.

## `buffer-url`

Return `buffer`'s URL as the core last set it, or `#f`.

The URL is kept exactly as the user spelled it.  It is not canonicalised -- that
is araneola's job (the trees) -- and it is not the engine's report of what it
loaded, which arrives as a `view.url-changed` event.

## `buffer-variable`

Return `buffer`'s variable `name`, or `default` when it has none.

A variable is one `(name . value)' entry of `buffer-variables', and a name is a
symbol.  The zoom a buffer's page is shown at and the search it is running live
here, and so does the state a mode keeps for one buffer (M3-08): the buffer is
where a per-page value belongs, because a tab switch must not lose it.
`default` is what a buffer that has never set the variable answers, so a
reader does not need a second `#f' test for "never set" and "set to #f".

## `buffer-variables`

Return `buffer`'s buffer-local variables as an alist.

The list is empty until something puts a variable in it; modes are what will
(M1), and this module only carries it so that the state has one home from the
start rather than being added to every caller later.

## `buffer-visit-cursor`

Return `buffer`'s cursor into the session's visit tree, or `#f`.

The cursor is the id of the visit this buffer is on -- the node in
`session-history` that records the page -- and `#f` until the buffer's
first navigation.  It is an id and not a node: the tree owns its nodes (invariant
4, one writer per state), the buffer owns which of them this page is.  Back and
forward move the cursor; a reload, an engine switch or a crash recovery leave it
alone, because the visit is the same visit.

## `buffer?`

Return `#t` when `value` is a buffer.

A buffer is what `make-buffer` returns and what a window shows, and nothing
else in the core is one.  This is the predicate to write before reaching into a
value a caller handed over.

## `call-interactively`

Run the command `session` knows as `name`, reading its arguments.

This is `M-x`: give it a name -- what completion answered, what a key binding
stores -- and it asks for whatever the command's interactive spec says it needs,
then dispatches with the answers.  `(call-interactively session 'open-url)`
asks one question through the session's `#:prompt` capability, checks that
the answer is a URL, and runs `open-url' with it, so the command that runs is the
one `session-dispatch' runs and the messages on the wire are the same ones.

`arguments` is the other way M-x reads them: a list the caller has already
read, which is what the palette passes when a person types the answers after the
command's name (`M-x tab-new example.org`).  The list is dispatched as it is
-- `session-dispatch' checks its length against the command's spec -- so there is
one place that runs a command whether its answers came from a prompt or from a
line.

Four refusals, each naming what M-x cannot do:

- an unknown name, which is completion's bug rather than the user's -- a name
  that never reached the registry cannot be described either;
- a command with no interactive spec (`#f`), which was defined for the REPL
  or for another command and is not reachable from `M-x' at all;
- arguments given to a command that asks none, or a count the command's spec does
  not promise, which `session-dispatch' refuses by name;
- a core with no prompt, for a command that has an argument to ask for and no
  arguments were given.

A command with an empty interactive spec -- `quit` -- asks nothing and runs
at once, which is why the empty spec and `#f` are different values and not
both "no spec".

```
(call-interactively session 'open-url)
=> #<buffer b3>
(call-interactively session 'tab-new #:arguments (list "https://example.org/"))
```

## `certificate-exception-add`

Accept the focused https page's certificate for a chosen number of days (M5).

This is the `certificate-exception-add` command.  The exception is bound to the
page's origin and expires; there is no global bypass, and http pages refuse by
name because they have no certificate to accept.

## `certificate-exception-entries`

Return every certificate exception in `store`, sorted by origin.

## `certificate-exception-expiry`

Return `exception`'s expiry time, or `#f` when it never expires.

## `certificate-exception-origin`

Return the origin `exception` accepts a certificate for.

## `certificate-exception-remove`

Choose a certificate exception and remove it (M5).

## `certificate-exception-valid?`

Return `#t` when `origin` has an exception that has not expired at `now`.

`now` is a whole number of seconds.  An exception that expires at exactly
`now` is not valid: a deadline that has arrived is over.  An expired entry is
left in the store so a report can say what expired; it never answers `#t`.

## `certificate-exception?`

Return `#t` when `value` is a certificate exception.

## `certificate-exceptions`

Show every certificate exception SESSION remembers (M5).

This is the `certificate-exceptions` command.  A session with none says so in one
sentence.

## `clear-storage`

Clear the focused page's cookies, local storage, cache and service workers (M5-05).

This is the `clear-storage` command.  It names one origin -- the focused page's,
canonicalised by `(anansi privacy)` -- and asks the window's view to remove the four
stores a person means by clearing the site.  The answer names each store it
removed and gives its count, so an empty store is readable as empty and not as a
failure.  It signs the person out of the site, and it does not ask for
confirmation: the command is explicit.

The engine must claim the `storage` capability.  Chromium clears the focused
origin's cookies, local storage, Cache Storage and service workers and answers
the four counts (M6-01); an engine without the capability refuses by name.  An
internal page has no origin, so there is nothing to clear; a window with no view has no
engine to ask.

```
(clear-storage session)
```

## `command-arguments`

Return `command`'s argument spec, as the list of argument names it takes.

`(url)` means one argument, the URL; `()` means none.  The list is the
names in the order the implementation receives them, and it is what a dispatcher
checks a call against before making it.

## `command-documentation`

Return `command`'s docstring.

It is never absent: `define-command' refuses a command without one, so
everything a registry holds can be described (the hackability contract, item 4).  It is one
sentence a user reads in `M-x' and `describe-command', not the implementation's
own manual entry -- though for the core's own commands the two say the same thing
on purpose.

## `command-documentation-findings`

Return what the docs gate would report about `registry`, as an alist.

Each entry is `(@var{name` . `sentence`)}, in the order the commands
were defined, and an empty list means the gate passes.  The five things it
reports are the five ways a registry entry can be undiscoverable:

- no docstring at all -- impossible through `define-command`, which refuses
  one, and checked anyway, because the gate must not depend on the only writer
  there happens to be;
- a first line that does not begin with a capital letter, because `C-h f' shows
  that line on its own and a docstring is a sentence, not a label;
- a first line that is not a complete sentence, for the same reason;
- a first line longer than `79` characters, for the same reason;
- a command that takes arguments and has no interactive spec, so `M-x' cannot ask
  for them -- the hackability contract, item 4 asks that *every* command be in `M-x'.

Reporting is not refusing: the gate returns findings and its caller decides
whether to fail (the `docs' task in `maak.scm') or to show them (a REPL).  That
is why this is a procedure over data and not an exception, and why the same
data is what `describe-command' and the generated manual read.

```
(command-documentation-findings registry)
=> ((open-url . "it takes 1 argument and has no interactive spec, ..."))
```

## `command-interactive-spec`

Return `command`'s interactive spec, as `#f` or a list of kinds.

`#f` means the command has none and cannot be run from `M-x'.
`()` means it can be run there and asks nothing.  `(url)` means it asks
one question -- a URL -- and the answer is its one argument; the kinds are
`argument-kinds`, and the list is as long as the command's argument spec,
because the Nth kind produces the Nth argument.

The list is a value and not a procedure: what the question looks like, what
completes it and how it is asked belong to the prompt (M2-01) and to whoever
reads the answer, and a spec that was a procedure would be a command that cannot
be described without being run.

## `command-name`

Return `command`'s name, as the symbol it is called by.

The name is what `M-x' lists, what `C-h k' reports after a key ran it, and what a
key binding stores: a binding names a command, it does not copy one.

## `command-registry-commands`

Return every command `registry` holds, in the order they were defined.

The order is the one the definitions happened in and not the order the alist
keeps them (newest first): it is the order a human wrote them, which is what a
generated manual reads (the configuration).  `M-x' sorts the commands it shows by
name.  The result is a fresh list, so a caller may sort or filter it without
changing the registry.

## `command-registry-completions`

Return the commands of `registry` whose name starts with `prefix`.

This is the registry's prefix completion, and it answers *commands* rather than
names so that a caller can show each one's docstring beside it -- the whole point
of `M-x' being the same data as the manual (the object model).  `M-x' itself filters
by substring over command names and sorts the matches.  The comparison here is a
case-sensitive prefix on the printed name: fuzzy ranking over a hundred thousand
rows is M2-02's business in Rust, and a completion here that guessed at it would
be a ranking the prompt would have to undo.

A prefix nobody's name starts with answers the empty list, which is an empty
completion and not an error -- the caller decides whether to show "no match" or
to keep typing.

```
(map command-name (command-registry-completions registry "open"))
=> (open-url)
```

## `command-registry-ref`

Return the command `registry` holds under `name`, or `#f`.

The lookup is by name, which is the whole of a command's public identity: a key
binding, a `M-x' entry and a call from the REPL all name a command the same way.
`#f` means no such command, and the caller decides whether that is an empty
answer (completion) or a refusal (`session-dispatch').

## `command-registry?`

Return `#t` when `value` is a command registry.

A registry is what `make-command-registry` returns and what
`define-command` writes into; nothing else in the core is one.

## `command?`

Return `#t` when `value` is a command.

A command is what `define-command` returns and what a registry holds;
nothing else in the core is one.

## `compose-modes`

Compose `base` and the enabled `modes` into one keymap, and return it.

`base` is the session's key scheme's keymap -- the lowest layer -- and
`modes` is the enabled modes of one buffer, in the order they were enabled.
The result is a `composition': the keymap `composition-keymap' reads, and the
disagreements `composition-conflicts' reads, which is what makes priority a rule
a person can inspect instead of a guess.

The layers are laid down from lowest precedence to highest: `base` first, then
the modes by ascending priority, with the later-enabled of two equal priorities
last, because the person who enabled it last asked for it now.  A higher layer's
binding replaces a lower one for the same sequence, drops a lower binding it stands
in a prefix relation with (the host routes one sequence at a time, so the snapshot
could not hold both), and takes a chord back from a layer that gave it to the page.
A higher layer's passthrough does the same in the other direction: it gives the
page a chord a lower layer bound.  Two layers that agree -- the same command for
the same key, or both passing it through -- are not a conflict.

A conflict is the list `(sequence winner loser kind)`, where `winner` and
`loser` are layer names (a mode's name, or the base keymap's name) and
`kind` is one of:

- `binding`: the winner bound the sequence to a different command;
- `prefix`: the winner's binding dropped the loser's, because one sequence is
  a strict prefix of the other;
- `browser`: the winner's binding took a chord the loser gave to the page;
- `page`: the winner's passthrough gave the page a chord the loser bound.

The conflicts are in the order they arose, which is the order of the layers: the
first entry names the lowest pair of layers that disagreed.

```
(composition-conflicts (compose-modes (key-scheme 'emacs) (list dark reader)))
=> (("C-x d" dark reader binding))
```

## `composition-conflicts`

Return `composition`'s conflicts, as `(sequence winner loser kind)` lists.

An empty list means every layer agreed.  The kinds and their meanings are on
`compose-modes'; the order is the order they arose, the first entry naming the
lowest pair of layers that disagreed, and it is a fresh list so a caller may sort
or print it.

## `composition-keymap`

Return `composition`'s keymap, as the one map the host would route.

It is a fresh keymap named `effective`, built from the winning bindings and
passthroughs, with no prefix relations left in it; `keymap-ref', `keymap-snapshot'
and `describe-key' read it like any other map.

## `composition?`

Return `#t` when `value` is a mode composition.

A composition is what `compose-modes` returns: the keymap a buffer's keys
route with and the conflicts that building it resolved.

## `config-value`

Return NAME's effective value in CONFIG: its explicit value or its default.

CONFIG may be `#f` -- a session that started without a file -- and then the
answer is the table's default, which is what that session is running.  The
alternative, refusing, would make every reader of a row handle two shapes for one
question, and the default is not a guess: it is the row's own.

## `consult`

Search every place a person goes, and every command, in one prompt.

This is the `consult` command: one vertical list whose sources are the
session's buffers, bookmarks, history, commands and finished downloads.  It is
the multi-source half of the completion stack; each row keeps the preview and
action its own command gives it, its id is prefixed with its source so marks and
refreshes cannot confuse two rows, and its annotation says the source and the
fact that command knows (a buffer's engine, a visit's site, a command's key).
Typing is orderless -- words match in any order -- and the title's match outranks
a detail's, so a buffer named after what was typed comes before a visit whose
detail merely mentions it.  Choosing a row runs the same action the dedicated
command would: `switch-buffer' for a buffer, `open-url' for a visit or bookmark,
`call-interactively' for a command, and `download-open' for a file.

## `consult-open`

Open a place in the focused window, chosen from buffers, bookmarks, history and downloads.

This is the `consult-open` command, bound to `M-s l` in the emacs
scheme.  It is the open half of `consult`: one prompt over the session's
buffers, bookmarks, history and finished downloads, each row's annotation naming
its source, and choosing a row runs the same action the dedicated command would
-- a buffer activates its tab, a visit or bookmark opens its URL through
`open-url', and a finished download asks the host to open the file.  Commands are
not offered here; `M-x' and `consult-search' list them.

## `consult-search`

Search places, commands and the web in one prompt that updates as you type.

This is the `consult-search` command, bound to `M-s r` in the emacs
scheme.  It is the interactive half of the completion stack: every character you
type narrows buffers, bookmarks, history, commands and finished downloads, and a
non-empty query adds one row that searches the web for it on the engine the
`search-engine` setting names, the same classification `open' makes.
Choosing a place opens it, choosing a command runs it, and choosing the search
row opens the search in the focused window.

## `context-menu`

Open the context menu for SESSION's focused page.

This is the `context-menu` command.  A secondary click opens it through the host's
`view.context-menu` event; `M-x context-menu` opens it from the keyboard.  The
rows are ordinary commands, so Back, Reload, Find in page, Reader mode and the
rest run exactly as their keys do.  A LINK under the click and a SELECTION in the
page become the first rows, because they act on what the person pointed at.
With ANCHOR, an `(x . y)` frame point, the prompt is presented as a menu at
that point; without one it is the ordinary prompt.  The menu rows can always be
run with the arrows, Return and ESC.

```
(context-menu session)
```

## `credential-default-name`

Return the display name of a credential for ORIGIN and USERNAME.

The name is `web/SCHEME/HOST[:PORT]/USERNAME`, the path the shipped `pass`
backend uses, because a person reading a prompt should see where the backend
keeps the entry.
A backend with another shape replaces it through `make-credential`'s
`#:name`.

## `credential-extract-script`

Return the JavaScript expression that reads a login form's two values.

The answer is a JSON string: `{"username":...,"password":...`} on a form,
or `{"error":"no-login-form"`} when the page has no pair.  The session
parses it and refuses an empty or missing value before the backend is called.

## `credential-fill-script`

Return the JavaScript expression that fills CREDENTIAL's login form.

The script finds the username and password inputs, sets both values through the
input prototype's native setter (so a framework's model sees the change), and
dispatches `input` and `change`.  It returns `filled` on success or
`no-login-form` when the page has no pair.  It never submits the form: a
person decides when to sign in.

## `credential-name`

Return the backend's own name for `credential`'s entry, such as a `pass` path.

## `credential-origin`

Return the canonical origin `credential` signs in to.

## `credential-same-origin?`

Return `#t` when CREDENTIAL belongs to ORIGIN, after canonicalising both.

## `credential-secret`

Return the secret `credential` holds; never print it.

## `credential-username`

Return the username `credential` signs in with.

## `credential?`

Return `#t` when `value` is a saved credential.

## `default-privacy-file`

Return the privacy file a run uses when nothing names another, or `#f`.

The rule is the XDG one, because the file is state:
`$XDG_STATE_HOME/anansi/privacy.scm`, or
`$HOME/.local/state/anansi/privacy.scm` when that variable is unset.  A
machine with neither variable answers `#f`, and the caller decides whether
that is a run without persistence or a refusal.

## `defface`

Define `name` in `registry` and return the face.

`documentation` is the paragraph `describe-face' prints.  `class` is the
CSS class a renderer draws the face with, or `#f` for a face that is only a
value.  `light` and `dark` are attribute alists, each entry one of
`:foreground`, `:background`, `:weight`, `:slant`,
`:underline`, `:font`, `:padding`, `:box`,
`:border-radius`, `:opacity`, `:shadow`, `:backdrop-blur`
and `:transition`.  `:hover` is the one entry whose value is another
alist of those attributes:
what the element does while the pointer is over it, rendered as
`.class:hover` right after the face's own rule (ADR-095).

A name that is already in the registry is replaced, which is what makes a mode's
redefinition a restyle rather than a second face with the same name.  A face
whose attributes are not this vocabulary is refused by name, because a typo in a
face is a colour nobody sees and a sentence nobody reads.

## `define-command`

Register a command and return it.

`registry` is the registry to write into.  `name` is the symbol the
command is called by -- the name `M-x' lists, the name a key binding names, and
the name the session dispatches on.  `arguments` is the argument spec: the
names of the arguments the command takes, in the order it takes them, such as
`(url)` for a command that takes one URL and `()` for a command that
takes nothing.  `documentation` is the docstring, and it is *required*: an
absent, empty or whitespace-only one is refused here, at definition time,
because a command without a docstring is a command a user cannot discover
(the hackability contract, item 4).  `implementation` is the procedure that runs it.

`interactive` is the interactive spec, and it has three shapes.  `#f`,
the default, means the command has none: it is reachable from the REPL and from
another command but not from `M-x', which is what a helper wants.
`'()` means `M-x' can run it and there is nothing to ask for.
`'(url)` declares one argument kind -- a URL -- and `call-interactively'
reads it: from the session's argument prompt when it has one, or from the words
typed after the command's name in `M-x'.  Either way the answer becomes the
command's one argument.  There is one kind per declared argument, in the same
order, and the kinds are `argument-kinds`.  `M-x' lists such a command, and
choosing it by name alone refuses by name and says what to type after the name,
because this core opens no argument prompt of its own.

The registry never calls `implementation`: what a command is called with is
the dispatcher's business.  `(anansi session)'s `session-dispatch' calls it
with the session and then the command's arguments, and its `call-interactively'
turns an interactive spec into those arguments when it can.

Registering the same name twice is refused: a registry that kept both would make
`M-x' show one and a key binding run the other, and the difference would depend
on which of them was defined last.

```
(define-command registry 'open-url '(url)
  "Open URL in the current buffer."
  open-url
  #:interactive '(url))
```

## `define-default-faces!`

Define the chrome's default faces in `registry` and return it.

The set is the chrome the window draws -- the window, the tab strip, the mode
line, the echo area and the prompt -- plus a few values a mode will want
(`link', `region', `warning', `success', `shadow').  The colours are the light
and dark sets a person expects from a browser: readable text on a quiet
background, one accent colour for the current tab and a URL, and a red that is
red in both themes.

## `define-hook`

Define a hook in `registry` and return it.

This is what a mode's file calls when it is loaded: a hook is defined once for
the session, and its handlers are added at load and removed when the file is
unloaded (M3-05).  Enable and disable are per buffer and never touch the registry;
a session-wide hook hears every event, whichever buffer is focused.
`name` is the event the hook listens for (a symbol such as
`view.load-changed`), `documentation` says what it is for, `budget-ms`
is the whole number of milliseconds it may spend within any one second, and
`strict?` says whether going over that budget disables it.  The defaults are
50 milliseconds and non-strict mode.

```
(define-hook (session-hooks session) 'view.load-changed
  "Follow a page's title after a load."
  #:budget-ms 40)
```

A name that is already defined is refused: a registry that held both would make an
event run one and a report name the other, and the difference would depend on which
file was loaded last.  Two modes that want one event share its hook: the second
looks it up with `hook-registry-ref' and adds its handler, rather than defining the
name again.  A file cannot redefine a hook in place yet; M3-05's reload will
replace the registry rather than edit it.

## `define-key`

Bind `sequence` in `keymap` to `command`, and return `keymap`.

`sequence` is a string (`"C-x C-f"`) or a list of chords, and
`command` is the symbol a command is called by -- a binding names a command,
it does not copy one, which is what lets `M-x' and a key report agree (the object model).
Binding a sequence twice replaces the earlier binding: last write wins, as
the configuration says a repeated setting does.

Two sequences may not stand in a prefix relation, in either direction: `C-x` and
`C-x C-f` in one map would leave the host guessing whether the user is waiting or
done, and the snapshot's `prefixes' list would stop being a decision.  The
refusal says which of the two is already there.

```
(define-key (make-keymap 'my-keys) "C-x C-f" 'open-url)
```

## `define-mode`

Define a mode in `registry` and return it.

This is what a mode's file calls.  The arguments are exactly `make-mode`'s,
with `registry` first and `name` and `documentation` positional, so a
file reads like a definition:

```
(define-mode (session-modes session) 'blocklist
  "Block network requests matching RULES."
  #:keymap keys
  #:priority 20
  #:events '(view.load-changed)
  #:capabilities '(network)
  #:intercept (list (list (cons "action" "block")
                          (cons "pattern" "ads.example.com"))))
```

A name that is already defined is refused: a registry that held both would make
`M-x' enable one and a report name the other, and the difference would depend on
which file was loaded last.  A file cannot redefine a name in place yet; M3-05's
reload will replace the registry rather than edit it.

## `define-passthrough`

Give `chord` to the page in `keymap`, and return `keymap`.

A passthrough chord is one the browser never takes: the key routing's table sends it
to the engine in every mode, which is how a page keeps a shortcut the browser
would otherwise eat.  It is one chord and not a sequence, because a passthrough is
a key the page sees and a page sees keys, not grammars -- a multi-chord
passthrough would mean the browser reads the first chord to know to stop reading,
which is the opposite of passing it through.

A chord that is already bound is refused: a key cannot both be the browser's and
the page's, and the host's routing table would answer whichever arm it tested
first.

## `define-ui-preset`

Define (or replace) a UI preset called `name` in `registry`.

A definition with a name the registry already has replaces that preset in place,
so the prompt's order does not move; a new name is appended.  The answer is the
preset.  This is what a mode file calls to offer a preset of its own, and what
`make-session' calls to install the presets the core ships.

## `describe-bindings`

List every binding of the focused buffer's grammar in the *Bindings* buffer.

This is the `describe-bindings` command: the cheat sheet for the grammar
that is actually in force -- the session's key scheme with the focused buffer's
enabled modes composed over it, in the engine mode the keyboard is in -- one line
per key sequence, in the keymap's own order, with the command each one runs.  The
first line names the scheme and the mode and counts the bindings.  It reads the
same composed keymap `C-h k' reads and the host routes with, so what it prints is
what a key does; `C-h k` answers for one sequence and this answers for all of
them.  The report opens in a buffer of its own (`anansi:bindings'); the rows are
returned.

## `describe-command`

Return a description of the command `registry` holds as `name`.

The description is a string with three paragraphs: what the command is called
and what arguments it takes, its docstring, and how it can be reached -- what it
asks for and that M-x reads the answer after its name, or that it is not
reachable from `M-x'.  It is
what `describe-command' shows and what a generated manual prints for one entry,
so it reads like the command, not like the record: the record is what a program
wants and this is what a user wants (the object model).

An unknown name is refused, because `describe-command' is a lookup somebody asked
for by name; completion asks `command-registry-ref' instead, where `#f` is a
useful answer.

```
(display (describe-command registry 'open-url))
@print{} open-url (url)

         Open URL in the current buffer, creating its buffer and view.

         Interactively it asks for URL (url); M-x reads the answer after the
         command's name.
```

## `describe-face-text`

Return `face` as the lines `describe-face' prints.

The first line is the name, the second the documentation, then one line per
theme and the class the renderer draws it with.  It is text and not a value
because what a person reads is the point of the command.

## `describe-key`

Return what `sequence` does in `keymap`, as a string a user reads.

This is `C-h k`: give it the key you pressed and it says what will happen.  The
answer is one of four things, and all four name the keymap so that a reader knows
*which* grammar answered:

- a command -- the sequence, the command's name, and then the whole of
  `describe-command`: what it takes, what it does and what it asks for.  A
  binding that names a command the registry does not hold is reported as
  such, because that is a bug in a keymap and not something to paper over;
- a prefix -- the bindings under it, so the user can see the rest of the grammar;
- a passthrough -- that the page gets the key;
- nothing -- that the key is unbound, and that an unbound key goes to the page
  (the key routing's `engine, normal, unbound` row).

```
(describe-key registry (key-scheme 'emacs) "C-x C-f")
=> "C-x C-f runs open.\n\nopen ()\n\n..."
```

## `describe-mode`

Describe the modes enabled in the focused buffer, in the *Mode* buffer.

This is the `describe-mode` command, and it is where a mode's documentation,
its declared events and capabilities, the keys it claims and the conflicts
composition resolved become something a person reads.  The report opens in a
buffer of its own (`anansi:mode'); the text is returned.

## `describe-modes`

Return a description of `modes` and the keymap they compose with `base`.

This is what the `describe-mode` command prints.  The first line counts the
modes and the conflicts, then each mode gets a paragraph -- its name and priority,
its documentation, the events and capabilities it declares, the capabilities a
person has granted it (`grants`, the session's alist of mode name to granted
capabilities; a mode the session has granted nothing prints no granted line) and
the keys it claims -- and, when two layers disagreed, a final section lists every
conflict in the order it arose, naming which layer won and which lost.  The
conflicts are computed by `compose-modes', so the report and the keymap cannot
disagree about what happened.

An empty `modes` list answers the first line and nothing else: a buffer with
no modes is a fact worth stating, not an error.

```
(describe-modes (key-scheme 'emacs) (list dark))
@print{} 1 mode is enabled, and 0 key conflicts are reported.
```

## `devtools`

Open the focused page's inspector, or say why this engine has none.

This is the `devtools` command.  The engine either opens its inspector or refuses
by name: Chromium opens CEF's native DevTools window with `ShowDevTools` and
WebKit shows `WebKitWebInspector`; an adapter without the capability answers
capability-missing with `devtools` as the reason and that sentence is this
command's refusal.  A refusal a person can read is the engine capability matrix's rule; a key
that
does nothing would leave them unsure the key arrived.

```
(devtools session)
```

## `disable-frosted-glass`

Turn the chrome's frosted glass off and republish the faces.

This is the `disable-frosted-glass` command.  It sets the
`frosted-glass` row to `#f` and republishes the default sheet's
colours at once, so the surfaces are opaque again without a reload.

## `disable-mode`

Disable the mode `name` on `buffer` and return the mode.

This is the other half of `enable-mode', and the same refusals apply: an unknown
name, a buffer that is not one and a mode that is not enabled are named instead of
ignored.  The disable callback runs while the buffer still records the mode, so a
callback that fails leaves the mode enabled rather than half removed; the buffer
stops claiming it only after the callback has returned.  A callback may disable a
companion mode, so the name is removed from the list the buffer has after the
callback, not from a copy taken before it.  A callback that reaches this mode
again is refused by name rather than recursing.  The composed keymap is published
when the buffer has the keyboard.

## `download-cancel`

Choose a running download and cancel it.

This is the `download-cancel` command: it opens a prompt over the downloads still
running, and the chosen row asks the host to stop the file's write.  A session with no
running download says so by name instead of opening an empty prompt, and the end arrives
as a `download.finished` event and is left in *Messages*.

```
(download-cancel session)
```

## `download-open`

Choose a finished download and open it with the desktop's own program.

This is the `download-open` command: it opens a prompt over the downloads that completed
*and* are not executable or installer files, and the chosen row asks the host to open the
file.  An executable file is never offered, because opening one would run a program the
page chose; `download-reveal` still shows it in the file manager, where the person
decides.  A session with nothing openable says so by name -- naming the executable
downloads when that is what it has -- and the core never names a program or a path
itself: opening is the host's (invariant 12).

```
(download-open session)
```

## `download-reveal`

Choose a finished download and show it in the desktop's file manager.

This is the `download-reveal` command: it is `download-open`'s sibling, with the same
prompt and the same refusal for a session that has downloaded nothing whole, and the
chosen row asks the host to show the file's directory.  What revealing means on this
machine is the host's answer, not the core's.

```
(download-reveal session)
```

## `downloads`

Show the *Downloads* buffer: every file this session downloaded, and how it ended.

This is the `downloads` command.  The page is built from the registry with the same rows
the echo area gets, so the buffer and the message cannot disagree, and it is a buffer of
its own so a person can keep it beside the page they are reading.  A session that has
downloaded nothing gets one sentence rather than an empty page.

```
(downloads session)
```

## `enable-frosted-glass`

Turn the chrome's frosted glass on and republish the faces.

This is the `enable-frosted-glass` command.  It sets the
`frosted-glass` row to `#t` with the blur and opacity in force and
applies the new stylesheet at once, so the chrome's surfaces turn translucent
without editing a file or restarting.  The change lasts until the next reload or
UI preset, which is what makes it reversible.

## `enable-mode`

Enable the mode `name` on `buffer` and return the mode.

This is the procedure a mode file calls, and the only writer of a buffer's mode
list.  The mode is looked up in `session-modes'; a name the session does not have,
a buffer that is not one, and a mode already enabled are refused by name, because
silence would hide a typo in a file the user cannot debug.  The mode's enable
callback runs *before* the buffer records the mode, so a callback that fails
leaves this mode off the buffer -- though a companion the callback already
enabled stays enabled.  A callback is user code and may enable a companion mode
itself; the buffer's list is read again after it returns, so the companion stays
and this mode is appended once.  A callback that reaches this mode again is
refused by name rather than recursing.  When the buffer has the keyboard the
composed keymap is published in the same step, which is how a mode's keys reach
the host while the browser is running.

`buffer` defaults to the focused buffer; naming another buffer is what a mode
file uses to prepare a tab it is not showing.

A mode that declares capabilities (M7-06's R-3) is asked about first: the
capabilities the session has not been granted open a prompt -- Allow records the
grant for this session and enables the mode, Deny leaves the mode off and says so
-- and the call answers `#f` rather than a mode.  `grant` skips the
question for a caller that is the person's own instruction (the configuration's
`modes` row passes `#:grant #t`) and records the grant instead.

```
(enable-mode session 'blocklist)
```

## `execute-extended-command`

Read a command name and its arguments, and run the command the registry holds.

This is the `M-x` command.  It opens a prompt listing every command with an
interactive spec, in alphabetical order and with the first line of each docstring
beside its name.  It shows ten matches at a time; the list scrolls as the
selection moves, so every command is reachable with the arrow keys.  Typing
filters by command name, so an exact name sorts ahead of its longer prefixes.  A
command that takes arguments is given
them on the same line -- `tab-new example.org`, `switch-engine webkit`
-- one word per argument after the name, and choosing the row runs it with them.
Choosing an argument-taking command by name alone refuses by name and says what
to type, which is as far as this core can go without an argument prompt.  Choose
a row and it runs the same `call-interactively` a key or `M-x` runs.

## `face-attributes`

Return `face`'s attributes for `theme`, which is `light' or `dark'.

## `face-attributes?`

Return `#t` when `attributes` is an alist this module can render.

`attributes` is an alist of attribute names to values, each name one of the
vocabulary `defface' knows, each value of the right shape, and no name twice.

## `face-class`

Return the CSS class `face` is drawn with, or `#f`.

The class is the renderer's hook and not a colour: the native backend already
carries `anansi-url', `anansi-tab-active' and the rest, and this is the
name that connects a face to one of them.  A face with no class is a value a
mode can name and `describe-face' can explain; nothing draws it until a renderer
asks for it.

## `face-css`

Return the resting CSS rule for the face `name` in `theme`, or `#f`.

It is the rule `faces-css' puts in the chrome stylesheet for that face, as a
value on its own: the page's hint labels are drawn by a page script rather
than the chrome, and they read their look from here so a mode's `defface'
restyles them exactly as it restyles a tab (ADR-094).  A face's `:hover' rule
stays in the chrome stylesheet: page labels are not pointer targets, so they
have no hover state to render.  A face the registry does not hold, or one with
no CSS class, answers `#f`; a theme that is not `light` or `dark`
is refused by name.

## `face-dark`

Return `face`'s attributes for the dark theme, as an alist.

## `face-documentation`

Return `face`'s documentation paragraph.

## `face-light`

Return `face`'s attributes for the light theme, as an alist.

## `face-name`

Return `face`'s name, the symbol `defface' registered it under.

The name is the face's whole public identity: `describe-face' looks it up,
`list-faces' prints it, and a mode that redefines it replaces the one that was
there.

## `face-names`

Return the names of every face `registry` holds, in definition order.

## `face-registry-add!`

Put `face` into `registry` under its name and return `face`.

A face already registered under that name is replaced in place, so a redefinition
keeps the order `list-faces` prints and a mode's own face survives a
rebuild.  This is the writer `defface` and `apply-appearance!` both
use: there is one place a face enters a registry.

## `face-registry-faces`

Return every face `registry` holds, in the order they were defined.

## `face-registry-ref`

Return the face `registry` holds under `name`, or `#f`.

## `face-registry?`

Return `#t` when `value` is a face registry.

## `face?`

Return `#t` when `value` is a face.

## `faces-css`

Return `registry`'s faces as the stylesheet for `theme`.

One rule per face that has a class and at least one attribute, in definition
order, so the stylesheet is a value a test can compare and a diff a person can
read.  A face whose attributes carry `:hover` states what its element does while
the pointer is over it, and that rule -- `.class:hover { ... }` -- follows the
face's own rule in the sheet, so the window installs one stylesheet and keeps no
interaction rules of its own (ADR-095).  A face with no class is not in the
sheet: nothing draws it yet, and a rule for a class no widget carries would be
dead CSS.

## `find-active`

Return the one-based ordinal of the match the engine is on, or `0`.

It is what a person reads as the first number of "3 of 17".  `0` means the
engine is on no match, which is the state of a search that found nothing and of
one that was just made and has not moved to its first match yet.

## `find-match-case?`

Answer whether `state`'s search tells upper and lower case apart.

`#f` -- the default -- is the case-insensitive search a person expects from
a find bar: typing `anansi' then finds `Anansi' too.

## `find-matches`

Return how many matches the engine found for `state`'s query.

The number is the engine's, never the core's guess: a page is a document only the
engine has laid out.  Zero is a real answer -- a search that found nothing -- and
it is also what a search that has not been counted yet answers, which is why
`find-summary' says "no match" and never "nothing has happened yet".

## `find-open?`

Answer whether `state` names a search a person could move through.

It is true exactly when the query is not empty.  The empty query is the
protocol's "stop the find": there is nothing to move to, so a next or previous
refuses by name rather than sending a search for nothing, and `find-summary' says
the search was cancelled.  A page that finds no match still has an *open* search:
the query is what a person asked for, and the count is only the answer.

## `find-query`

Return `state`'s query, as the string a person typed.

The empty string means no search is running: it is the protocol's way of saying
"stop the find", and `find-open?' is the procedure to ask rather than comparing
the answer to `""` at every call site.

## `find-regex?`

Answer whether `state`'s query is a regular expression rather than literal text.

`#f` -- the default -- means every character is matched as itself.  The core
does not interpret the expression: it sends the flag, and the host searches with a
content script when the flag is true, because no engine's native find takes one.

## `find-state?`

Return `#t` when `value` is a page search.

A page search is what `make-find-state' returns and what every procedure of this
module takes or answers; nothing else in the core is one.  This is the predicate
to write before reaching into a value a caller handed over, and it is what
`set-buffer-find-state!' checks before it stores one.

## `find-summary`

Return the one sentence the echo area shows for `state`.

The wording is fixed, and it is what the tests compare character for character:

@itemize
@item `3 of 17 matches for "x"` -- the engine is on the third of
seventeen, which is what a find bar shows while a person walks the matches;
@item `17 matches for "x"` -- seventeen matches and none of them active,
because the engine has not moved to one;
@item `no match for "x"` -- a search that found nothing;
@item `find: cancelled` -- the empty query, which is not a search at all.
@end itemize

The query is printed as the person typed it, between quote characters, and no
escaping is applied: the sentence is for reading, not for re-parsing.  A sentence
about a search that ran carries the options it ran with -- ` (case-sensitive)`
and then ` (regular expression)`, either or both -- because a count without
them would not say what was counted.  The cancelled sentence carries no options:
nothing was searched, so there is no search whose options they could describe.

```
(find-summary (make-find-state #:query "x" #:matches 17 #:active 3))
=> "3 of 17 matches for \"x\""
```

## `forward`

Go forward to the newest visit from the focused buffer's page.

This is the `forward` command, and it is the other half of `back'.  The
cursor moves to the newest child of the visit the buffer is on -- the last
navigation taken from that page -- because the tree keeps branches, not a second
linear stack, and the newest branch is the one the user made most recently.  Every
pane showing the buffer is navigated and no visit is recorded, exactly as `back'
does.

A buffer that has not navigated, a visit with no children, and a focused window
with no view refuse by name.  The buffer is returned.

## `frame-focus`

Return `frame`'s focused window.

Focus is the window's own flag (the object model) and a frame has exactly one focused
window (the tabs), so this is the walk for the pane that says `#t`.  A
frame whose every window says `#f` -- which nothing in this module can build --
answers with its first window rather than `#f`: a frame with no focused window
is a frame no command could apply to, and inventing one is better than letting
`C-x o' fail on it.

## `frame-focus-window!`

Focus `window` in `frame`, unfocus the rest, and return `frame`.

`window` has to be one of the frame's windows: a window from another frame, or
one that was closed, is refused by name rather than focused into a frame that does
not draw it.  Every other window is unfocused in the same pass, so the frame is
left with one focused window however many it had.

The host is not told: moving focus on the wire is `view.focus', and that is the
session's to send (the key routing).

## `frame-layout`

Return every window of `frame` with the rectangle it occupies.

The result is a list of `(window x y width height)` entries, whole pixels, in
`frame-windows' order, with `(0 . 0)` at the frame's top-left.  The rectangles
partition the frame exactly: no gaps, no overlaps, and two children of a split
sum to the dimension they divide, so an odd size leaves the extra pixel to the
second child rather than to nobody.

This is the value the core turns into one `view.show' per view: the layout is
policy and lives here, and drawing it is the host's (invariant 2).

```
(frame-layout (make-frame #:window window #:width 1280 #:height 800))
=> ((#<window> 0 0 1280 800))
```

## `frame-mode-line`

Return the mode line of `window` in `frame`, as one line of text, or `#f`.

The line is `frame-mode-line-spans' joined left to right, with the buffer's
engine appended: the same facts the walking skeleton printed, so a reader who has
watched `maak demo` recognises it:

```
b1  finished  Example Domain  https://example.org/  chromium
```

It is what a run with no window prints.  A window draws the row itself, one span
per fact, because a terminal has one colour and a mode line has roles
(`frame-mode-line-spans').  A pane showing no buffer answers `#f`, because
there is no line to draw, and a `window` this frame does not draw is refused.

## `frame-mode-line-spans`

Return the mode line of `window` in `frame`, as a row of pairs.

Each pair is a role and the text it carries, in drawing order, and the roles are
the chrome's own vocabulary: `mode` for the buffer's name and for each mode
enabled on it, `load` for the load state the engine reported, `title`
for the page's title, `url` for the buffer's address, `zoom` for a page
that is zoomed away from its own size (nothing when it is at 100%) and `find`
for the page search the buffer carries (nothing when nothing is searched).  The
row is the value the window draws, so *which* facts a mode line carries and in
which order is decided here, in Scheme, and the window styles the spans it is sent
without composing anything (ADR-051).

An empty title or URL is an empty string and not a missing pair: the field is
there and nothing has filled it, which is a different fact from a mode line that
has no title field at all, so a title that becomes empty is a change.  A pane
showing no buffer has no row to draw and answers the empty list; `window` has
to belong to `frame`, because a mode line for a pane this frame does not draw
is a bug in the caller.

`frame-mode-line' is the same row as the one line a windowless run prints, so the
two cannot say different things about the same buffer.

## `frame-other-window!`

Focus the next window of `frame`, wrapping at the end, and return it.

This is what `C-x o' moves: `frame-windows' order, so the next pane is the one
below or to the right in reading order, and the last wraps to the first.  A frame
with one window has nowhere to move, so focus stays where it is and that window is
the answer -- which is why the command that calls this does not tell the host
anything when the two are the same.

The answer is the *newly* focused window, not the frame: a caller that has a
`view.focus' to send needs to know which pane gained it and which lost it.

## `frame-record?`

Return `#t` when `value` is a frame.

A frame is what `make-frame` returns and what a session holds one of;
nothing else in the core is one.  This is the predicate to write before reaching
into a value a caller handed over.

The name is `frame-record?` and not `frame?` because `(guile)`
already binds `frame?` to its VM stack frames: a module exporting that name
would make every importer of `(anansi api)` shadow the interpreter's own
predicate, which is the same reason `quit' is published as `quit-session`.
The name of the predicate is a fact about Guile; the value is a frame.

## `frame-size`

Return `frame`'s size as `(width . height)` in whole pixels.

It is the size the core laid the frame out in, which is the size the host was last
told; a frame resized by the window manager is a `set-frame-size!' the event loop
will make once it owns the resize (M0-09).

## `frame-split-below!`

Split `frame`'s focused window in two, stacked, and return the new window.

This is `C-x 2': the focused pane keeps its place at the top, the new pane shows
the same buffer below it, and focus stays on the original.  The new window has no
view and no scroll position of its own yet; the session that calls this asks the
host for a view and sends both rectangles.

The split's ratio is one half.  A caller that wants another proportion -- a
resize command, a mode's saved layout -- has the same tree and can be given the
keyword when it needs it; guessing at its interface here would be a shape invented
before the task that uses it.

## `frame-split-right!`

Split `frame`'s focused window in two, side by side, and return the new one.

This is `C-x 3', the horizontal twin of `frame-split-below!': the focused pane
stays on the left, the new pane shows the same buffer to its right, and focus
stays on the original.

## `frame-windmove!`

Move focus to the nearest window of `frame` in `direction` and return it.

`direction` is `left`, `right`, `up` or `down`.  The
candidate is the pane whose rectangle lies that way from the focused pane with
the smallest gap, preferring one that overlaps the focused pane across the other
axis; ties keep `frame-windows' order.  Unlike `frame-other-window!' the move
does not wrap: with no pane in that direction focus stays where it is and the
focused window is returned.

## `frame-windows`

Return `frame`'s windows, depth first from the top-left one.

The order is the one `frame-layout' answers in and the one `C-x o' walks: the
first child of a split comes before its second, so a frame split below lists the
top pane and then the bottom one, and a frame split right lists the left pane and
then the right one.  Nested splits flatten in the same pass, which is what makes
the order stable however deeply the frame is split.

## `hint`

Label every link, button and field the focused page shows and follow the one you pick.

This is the `hint` command -- the keyboard answer to "which link is that?".
It evaluates one script in the page that paints a short label (a, b, ..., then aa,
ab, ...) over each visible link, button, form control, `summary` and ARIA
link or button, then opens a prompt with one row per label: the title is the
label itself, the detail is the words the element shows, the annotation names the
kind and the site, and the preview is the address a link would open.  Typing the
label narrows the prompt to that row, so the whole gesture is pressing the key,
reading the label off the page, typing it and pressing Return.  The chosen row
clicks the element through one more script -- a link follows, a button presses, a
field takes the caret -- and says which hint it followed.  The page's visible
same-origin frames are read with it, and a cross-origin frame is named in the
echo area rather than left out silently.  The labels wear the `hint-label`
face of the session's theme, and the focused buffer's modes may include or
exclude selectors from the hintable set.  A page that changed since the labels
were painted is refused by name as stale rather than acted on.  The labels are
removed when the prompt closes, whichever way it closes: Return, `ESC`, or
another prompt replacing it.  A page with nothing to hint says so and opens no
prompt, and a host that cannot evaluate a script refuses by name.

```
(hint session)
```

## `hint-new-tab`

Label the focused page's links and open the one you pick in a new tab.

This is the `hint-new-tab` command: the same labels and the same prompt as
`hint`, over the links alone -- a button or a field has no address to open in
a tab -- and the chosen row opens its address through `tab-new`, so the new
tab is a child of this one by the session's `open-new-tab-policy`.  The
labels are removed before the tab opens, because the page they were painted on is
no longer the one the person is looking at.  A page with no links says so and
opens no prompt; a cross-origin frame the script could not read is named in the
echo area.

## `history-list`

Show the *History* buffer: every visit this session remembers, newest first.

This is the `history-list` command.  The report is a buffer of its own
(`anansi:history') built from the same tree `history-search' offers: one row per
visit with its title and address, newest first, so a person can read where they
have been and keep it beside the page they are on.  Answers the buffer.

## `history-list-rows`

Return the *History* buffer's rows for HISTORY, newest visit first.

A row names the title the engine reported when it had one (the address alone when
the title is the address), then the visit count when the visit was made more than
once.  The rows are the visits `history-search' offers, ordered by the time the
visit was made rather than by the tree's depth-first order, because a history
page is read newest first.

## `history-node`

Return `history`'s node `id`, or `#f`.

A node is a visit: its id is stable, its parent is the visit it was opened from,
and its fields carry the URL, title, time, engine and visit count.  An id the
tree does not hold answers `#f`, not an error.

## `history-node-id`

Return `node`'s id, the number a buffer's visit cursor stores.

The id is the node's identity in the tree and in the canonical s-expression; two
visits to the same URL are two ids, because they are two navigations.

## `history-node-title`

Return the title `node` records, or `#f`.

A visit records the title the buffer had when the navigation began, which is
usually `#f`: the page reports its title later, through
`view.title-changed`, and `history-retitle!' writes that report onto the
same visit.  The rows `history-chrome' draws prefer this title when there is one
and the URL otherwise.

## `history-node-url`

Return the URL `node` records, as the address that was asked for.

It is kept verbatim -- no canonicalisation, no redirect following, no rewriting
to a display URL -- because the engine is the authority on what it loaded and
araneola is the authority on canonical form (the trees).  The start page's
visit records `anansi:start`, the name a person recognises, not the data
URL the engine loaded.

## `history-search`

Choose a visit from the session's history and open it again.

This is the `history-search` command.  Its rows are every visit in the one
session tree, depth first and oldest first, labelled with the title the engine
reported and detailed with the URL.  Choosing a row runs `open-url`, so the
jump is an ordinary navigation and becomes a new child of the current visit.

## `hook-budget-ms`

Return the milliseconds `hook` may spend within any one second.

The budget is a stopwatch over a one-second window, not a deadline per event: an
event that arrives many times a second cannot let a hook take the second.  A hook
that goes over is reported once for that window, and disabled in strict mode.

## `hook-documentation`

Return `hook`'s documentation, the paragraph that says what it is for.

A hook without one is refused at definition time, for the same reason a command
without one is: a thing a user cannot discover is a thing that will surprise them.

## `hook-enabled?`

Return `#t` while `hook` still runs its handlers.

A strict hook is disabled by `dispatch-hook!' when it goes over its budget; every
other hook stays enabled.  A disabled hook is not removed from the registry, so a
report can still say what it was, but `dispatch-hook!' runs nothing for it.

## `hook-handlers`

Return `hook`'s handlers, in the order they will run.

A handler is a procedure called as `(HANDLER session event)` by
`dispatch-hook!'.  The result is a fresh list, so a caller may read or sort it
without changing the hook; `add-hook-handler!' and `remove-hook-handler!' are the
writers.

## `hook-name`

Return `hook`'s name, the event it listens for, as a symbol.

The name is a symbol like `view.load-changed` and is compared with the
`event` field of the message the host sent, converted to a symbol.  It is the
whole of a hook's public identity: a mode names it, an event triggers it, and a
report prints it.

## `hook-record?`

Return `#t` when `value` is a hook.

A hook is what `define-hook` files in a registry: the name of the event it
listens for, its documentation, its ordered handlers, its budget and its strictness
(M3-02).

## `hook-registry-ref`

Return the hook `registry` holds under `name`, or `#f`.

The lookup is by name, which is the whole of a hook's identity.  `#f` means
no such hook -- an empty answer a caller can turn into a refusal that lists the
names it does have.

## `hook-strict?`

Return `#t` when `hook` is disabled after it goes over its budget.

In strict mode the handlers that have not run yet in that dispatch do not run, and
later dispatches skip the hook; a non-strict hook is reported and keeps running.

## `insert-char`

Insert a Unicode character in the focused page's editable field.

This is the `insert-char` command, bound to `C-x 8 RET` in the emacs
scheme as Emacs binds it.  It opens one prompt over a curated table of common
characters -- accents, dashes, quotations, spaces, currency, mathematics,
arrows, Greek, fractions, box drawing and symbols -- searchable by name, alias
or code point.  A code point typed as hex (`2014`, `#x2014`,
`U+2014`) or decimal (`#d8212`) adds that character at the top even
when no table holds it.  The
preview shows the glyph, name, code points and aliases; choosing a row inserts
the character at the caret of the page's focused editable field and says so in
the echo area.  A page with no focused editable field refuses by name.

## `insert-emoji`

Insert an emoji in the focused page's editable field.

This is the `insert-emoji` command, bound to `C-x 8 e` in the emacs
scheme.  It opens one prompt over a curated table of emoji grouped as smileys,
gestures and people, animals and nature, food and drink, travel and places,
activities, objects, symbols and flags.  A query matches a row's name, group,
alias words or code points, so `grin`, `heart love` and
`U+1F600` each find the rows a person means.  Choosing a row inserts the
emoji at the caret of the page's focused editable field and says so in the echo
area; a page with no focused editable field refuses by name.

## `job-cancel`

Choose a running job and cancel it.

This is the `job-cancel` command: it opens a prompt over the running jobs, and the
chosen row asks the host to signal the job and wait for its child.  A session with no
running job says so by name instead of opening an empty prompt.

## `job-finished`

Return the seconds since the epoch when `job` ended, or `#f` while it runs.

## `job-message`

Return the newest line `job` said, or `#f`.

## `job-reason`

Return why `job` ended, or `#f` for a clean exit.

## `job-registry-latest`

Return the newest job in `registry` whose kind is `kind`, or `#f`.

It is the one question a report about the last refresh asks: the registry keeps
the ended jobs, and the first job of a kind in newest-first order is the run a
person means.

## `job-started`

Return the seconds since the epoch when `job` was minted.

## `job-status`

Return `job`'s status: `running` or one of the four ends.

## `job-summary`

Return `job` as one line a person reads.

A running job says its kind, its percentage and its URL count; an ended one says
its kind and how it ended, with the reason when it had one.  It is one line because
the *Jobs* buffer is a list and the echo area is a row, and a job that needed two
lines would be a job the two places draw differently.

## `jobs`

Show the *Jobs* buffer: every job this session has watched, and how it ended.

This is the `jobs` command.  The page is built from the registry with the same rows
the echo area gets, so the buffer and the message cannot disagree, and it is a buffer
of its own so a person can keep it beside the page they are reading.

## `jump-heading`

List the focused page's headings and scroll to the one you pick.

This is the `jump-heading` command, nyxt's `jump-to-heading`: the
focused page's `h1` through `h6` and ARIA headings that are showing, in
document order, as one prompt.  Each row's title is the heading's words, its detail
is the level (`h2`), and its annotation is as many `#` as the level --
so a long article reads as its outline and a deep section is visible at a glance.
The prompt is orderless like every other one, so typing two words finds a section
whose title holds them in any order.  Choosing a row scrolls that heading to the
top of the page with `scrollIntoView` through one more script; the page keeps
its own scroll position until a row is chosen, and `ESC` leaves it alone.  A
page with no heading says so and opens no prompt.

## `keepassxc-entry-path`

Return the KeePassXC entry path for USERNAME at ORIGIN.

The group is `web/SCHEME/HOST[:PORT]`, the same origin-keyed layout the
`pass` adapter uses, and the entry title is USERNAME with a slash, a backslash
and a control character replaced by `-`.  The UserName attribute keeps the
exact name, so cleaning the title never changes the login.

## `key-scheme`

Return the key scheme called `name`, as a fresh keymap.

`name` is one of `key-schemes`.  The map is a new value every time, so a
mode or a user that binds a key into it cannot reach the next session's copy.

## `key-schemes`

Return the names of the key schemes a session can be started with.

They are `emacs` (the default), `cua` and `vi`; `key-scheme'
turns any of the three names into the keymap, and the session's scheme is chosen
by the `ANANSI_KEYS` setting until a settings file owns it (the configuration,
M3-04).

The order is the order a report prints them and the order a refusal lists them,
and `emacs` is first because it is the default: a scheme list that did not
say which one a session starts on would leave a reader to guess.

## `key-sequence->string`

Return `sequence` as the canonical string a snapshot and a report use.

Takes what `parse-key-sequence` takes or the list it answers, so a caller can
canonicalise an input once and print it many times.

```
(key-sequence->string '("C-x" "C-f"))
=> "C-x C-f"
```

## `keymap-bindings`

Return `keymap`'s bindings, as an alist of sequence to command name.

The list is sorted by sequence and is what the snapshot puts on the wire, so a
golden file compares one way for every build.  The pairs are fresh, so a caller
may sort or filter them without changing the keymap.

## `keymap-name`

Return `keymap`'s name, as the symbol it was made with.

It is what a snapshot reports as the mode the bindings apply in and what
`describe-key' names when it says a key is unbound.

## `keymap-passthrough`

Return the chords `keymap` gives to the page, sorted.

They are single chords and none of them is bound, which is what makes the
snapshot's `passthrough' list something the host can test before its own lookup.

## `keymap-prefixes`

Return the sequences `keymap` holds as prefixes, sorted.

A prefix is a strict prefix of a binding: it is not a command and not a page key,
it is the state the host waits in for the next chord (the key routing).  It is
computed from the bindings rather than stored, so it cannot disagree with them.

## `keymap-ref`

Return the command `sequence` runs in `keymap`, or `#f`.

`#f` means the sequence is not bound: it is a prefix, a passthrough or
nothing at all, and the caller asks `keymap-prefixes` and
`keymap-passthrough` to tell those apart.  A completion or a `C-h k' asks
about sequences all the time, so an empty answer is not an error.

## `keymap?`

Return `#t` when `value` is a keymap.

A keymap is what `make-keymap` returns and what `key-scheme` answers;
nothing else in the core is one.

## `list-auto-rules`

List the auto-rules in force and what each matches, in the *Auto-rules* buffer.

This is the `list-auto-rules` command: the answer to "why is reader mode
on for this site?".  It prints every rule in force -- the configuration's
`auto-rules` row first, then the rules commands added -- with the modes it
enables, where it came from and whether it matches the page in focus, in a
buffer of its own (`anansi:auto-rules').  The report's rows are returned.

```
(list-auto-rules session)
```

## `list-faces-text`

Return one line per face in `registry`: its name and its documentation.

The line is what `list-faces' writes to the echo area, so it is one row per face
and no wrapping: a face's documentation is a paragraph, and the row is its first
sentence.

## `load-privacy-file`

Return the privacy store in `path`, or an empty store when it cannot be read.

A missing file is the first run of a browser and is not an error.  A file this
build cannot read is ignored rather than loaded: the answer is an empty store and
`on-torn` receives one sentence saying why.  The bad file is left untouched.

## `make-buffer`

Return a new buffer.

`id` is required: it is what the host records and what every message about
this buffer repeats, so a buffer without one is refused rather than built and
given a name later.  `mint-buffer-id` makes one from a number the caller
owns.

The rest default to a buffer that has been asked for nothing: no URL, no title,
the load state `unloaded`, the engine `"chromium"` and no variables.
`url` and `title` are strings or `#f`, `engine` is one of the
protocol's engine names (never a branch in the core: `switch-engine' changes the
slot, no code asks which engine it holds), `variables` is an alist, and
`modes` is the list of mode names the buffer has enabled (empty for a new
buffer; `enable-mode' fills it, M3-01).

There is no keyword for an engine view: since M1-01 the handle belongs to the
pane that shows this buffer (`window-view`), because one buffer may be shown
in more than one window and each pane needs a view of its own (the tabs).

The cursor into the visit tree is not a keyword: a new buffer has been nowhere
and reads `#f`, and the session writes the id of the visit it is on when it
navigates (`set-buffer-visit-cursor!`).

```
(make-buffer #:id (mint-buffer-id 1))
=> a buffer with no URL and an empty variable list
```

## `make-credential`

Return a credential for ORIGIN, USERNAME and SECRET.

ORIGIN is canonicalised with `(anansi privacy)'s `url-origin', so a path never
makes a second login.  USERNAME and SECRET are one non-empty line each; NAME is
the backend's display name and defaults to `web/SCHEME/HOST[:PORT]/USERNAME`.  The secret
is returned by `credential-secret' for the fill script and by nothing else.

## `make-face-registry`

Return an empty face registry.

A registry is a value, not a global: `defface' writes into the one it is handed,
so a test starts from an empty one and the session holds the one its chrome
reads.  `define-default-faces!' is what fills a session's registry, and a mode
that redefines a face replaces the row rather than adding a second one.

## `make-find-state`

Return a page search, with no search running and no count unless told otherwise.

`query` is the text a person typed, as a string; the empty string -- the
default -- is the absence of a search, which is also how the protocol spells
"stop the find".  `match-case` is whether upper and lower case are told
apart and `regex` is whether the query is a regular expression; both default
to `#f`, the case-insensitive literal search a browser's find bar does.

`matches` and `active` are the engine's answer: how many matches the page
holds, and the one-based ordinal of the match the engine moved to, or `0`
when it is on none.  They default to zero because a search that has just been
made has not been counted yet, and zero is what "nothing was reported" is worth
here -- never `#f`.

Each of the five is checked, and a value that is not one is refused by name with a
sentence that names it, because a search built half-valid would fail later in a
sentence about something else.

```
(make-find-state #:query "anansi" #:match-case #t)
=> the same search, case-sensitive, with no count yet
```

## `make-frame`

Return a new frame, a layout of windows with one of them focused.

`window` is the leaf the frame starts with -- a window, focused or not.
Omitted, it is a fresh empty focused window, because a frame with no window is a
frame with nowhere to put a page and the empty case would then be special in every
caller.

`width` and `height` are the size the host drew the frame in, in whole
pixels.  The core computes the layout from them, so it is the number that decides
where every pane goes; `set-frame-size!' changes it and `frame-layout' answers the
new rectangles.

```
(make-frame #:window (make-window #:buffer (make-buffer #:id "b1")))
=> a 1280 by 800 frame whose one pane is focused
```

## `make-keepassxc-backend`

Return a password backend over a KeePassXC database, using RUNNER for every command.

RUNNER is called as `(runner MODE ARGUMENTS STDIN)` and answers
`(STATUS . OUTPUT)`; it supplies the `keepassxc-cli` executable.
DATABASE is the `.kdbx` path.  PASSWORD is a thunk that answers the
database password, or `#f` for a database with no password; the answer goes
to standard input, never to an argument.  KEY-FILE is an optional key-file path,
passed as `-k`.  A database with neither a password nor a key file is
opened with `--no-password`.

The entries live under the same `web/SCHEME/HOST[:PORT]` group the `pass`
adapter uses, and the entry title is the cleaned user name.  A save updates an
existing entry with `edit` and creates a new one with `add`, making
the group path with `mkdir` first; both put the database password and the
entry secret on standard input.  A missing
`keepassxc-cli`, a locked database and a missing entry are named refusals.

## `make-keymap`

Return an empty keymap called `name`.

`name` is a symbol a report prints -- `'emacs`, `'cua`, or the name
of the mode that owns the map -- and it is what `describe-key` says a key is
not bound in.  A keymap starts empty and is filled with `define-key` and
`define-passthrough`; the two schemes of this module are ordinary keymaps
built that way, because a scheme is not a special case, it is a keymap a user's
setting picks.

## `make-mode`

Return a new mode called `name`.

`name` is a symbol -- the name `M-x' will list and a report prints -- and
`documentation` is what the mode is for, a non-empty string.  A mode without
one is refused here, for the same reason `define-command' refuses an undocumented
command: a thing a user cannot discover is a thing that will surprise them.

`keymap` is the keys the mode claims, or `#f` for a mode that adds
behaviour and no keys.  It is an ordinary keymap of `(anansi keys)'; a mode
builds one with `make-keymap' and `define-key', exactly as a user would.
`priority` is a whole number, and the higher it is the later the mode's
bindings are laid over the layers below it -- which is how two modes that claim
one key resolve, and why `describe-modes` can say which one lost.
`events` and `capabilities` are the declarations the object model gives a mode:
the events it wants delivered and what it may ask the platform for.

`intercept` and `content` are the rules the mode compiles into the
policy bundle's `intercept' and `content' sections (M3-08).  An intercept rule is
an alist with an `action` and a `pattern`: `block` refuses to fetch
a matching request, `upgrade` sends a matching http request as https, and
`headers` carries its own `headers` alist of name/value pairs, which the
host applies to matching requests in its own resource handler (M6-01b) -- the core
compiles the rule and nothing more.  A content rule is an alist with a `kind`
(`css` or `script`) and exactly one of `text` or `url`, plus
an optional `when` of `document-start` or `document-end`.  Both may
also be a procedure called as `(RULES session buffer mode)` when the bundle
is compiled, which is how a mode whose rules come from the configuration (the
blocklist's patterns, the user CSS file) declares them.  The host executes the
rules; no request and no page text crosses into Lisp.

`hints` is the mode's element-hint policy (ADR-094's update): an alist rule
per entry with an `action` of `include` or `exclude` and a CSS
`selector`.  An include selector joins the elements `hint' labels; an
element an exclude selector matches (or contains) is skipped.  Like the other
rule sections it may be a procedure called as `(RULES session buffer mode)`
when `hint' builds its page script.

`enable` and `disable` are optional callbacks, called as
`(@var{enable` session buffer mode)} when the mode is turned on for a buffer
and with the same three arguments when it is turned off.  They are where a mode
does the work it names -- registering a hook (M3-02), asking the host for
something -- and the session calls them in that order: enable before the buffer
records the mode, disable while the buffer still claims it, so a callback that
fails leaves the mode enabled rather than half removed.

```
(make-mode 'blocklist
           "Block network requests matching RULES."
           #:keymap keys
           #:priority 20
           #:events '(view.load-changed)
           #:capabilities '(network)
           #:intercept (list (list (cons "action" "block")
                                   (cons "pattern" "ads.example.com"))))
```

An intercept rule may also carry the optional matchers `path' (a literal URL
path prefix), `domains' and `exclude-domains' (vectors of page hosts), `party'
(`first-party' or `third-party' for the page), and `types' (a vector of
resource types: `script', `image', `stylesheet', `font', `media',
`subdocument', `xmlhttprequest', `ping').  An `allow' rule is an exception
that wins over a matching block rule.  A redirect rule names its destination
in `to`.

A content rule may carry `sites' and `exclude-sites', vectors of page hosts the
sheet or script applies to and the hosts it excludes.

A headers rule is the one intercept rule that carries a second alist, so a mode
that rewrites headers spells it as one entry more:

```
(make-mode 'nosniff
           "Ask example.com for same-origin responses only."
           #:capabilities '(network)
           #:intercept (list (list (cons "action" "headers")
                                   (cons "pattern" "example.com")
                                   (cons "headers"
                                         (list (cons "X-Frame-Options"
                                                     "sameorigin"))))))
```

## `make-mode-registry`

Return an empty mode registry.

A registry is a value, not a global: `define-mode' writes into the one it is
handed, so a test starts from an empty one and the session holds the one its
buffers read.  Nothing is registered by default -- even the modes M3-08 ships are
files that register themselves -- so what a registry contains is always the answer
to "who put it there?".

## `make-onepassword-backend`

Return a password backend over 1Password, using RUNNER for every command.

RUNNER is called as `(runner MODE ARGUMENTS STDIN)` and answers
`(STATUS . OUTPUT)`; it supplies the `op` executable.  MODE is
`read` for `op item list` and `op item get`, and `write-read` for
`op item create` and `op item edit`, which write an item JSON template on
standard input and answer with the command's output.  VAULT is an optional vault
name or ID; `#f` lets `op` use the account's default vault.

LIST reads `op item list --categories login --format json`, gets each login
item, keeps the items whose website matches the canonical origin, and answers
their credentials sorted by user name.  Each credential's name is the 1Password
item ID.  SAVE updates the existing item for the same origin and user name, or
creates a new Login item with the origin as its website; both send the item JSON
template on standard input, never the secret in an argument.  `op` handles
sign-in itself, so a missing executable, a locked account and a signed-out CLI
are named refusals.

## `make-pass-backend`

Return a password backend over `pass`, using RUNNER for every command.

RUNNER is called as `(runner MODE ARGUMENTS STDIN)` and answers
`(STATUS . OUTPUT)`.  ARGUMENTS are the subcommand and its own arguments;
the runner supplies the executable, once.  MODE is `read' for `pass ls` and
`pass show', and `write' for `pass insert'; STDIN is the text to write or `#f'.
The adapter never resolves a password-store path and never puts a secret in an
argument: a saved secret goes to `pass insert` on standard input, and only the
entry path is an argument.  A standard store is used, so the entries are `pass`
entries a person can read outside anansi.

## `make-password-backend`

Return a password backend named NAME with LIST and SAVE procedures.

LIST is called with a canonical origin and answers a list of credentials.  SAVE
is called with one credential and answers the stored credential (or the same one
when the backend has no richer value).  Either may raise `password-error' with a
sentence that says why, which is how a locked store is reported.  A `#f' SAVE
makes the backend read-only; the save command refuses it by name rather than
pretending the secret was stored.

## `make-policy`

Return a policy bundle with the sections the caller compiled.

`keys` is the six-field keymap snapshot `keymap.changed' already carries;
`events` a vector of event names; `prompt` the open prompt's descriptor
(a title, its input and the selected row's index) or `#f`; `intercept`
and `content` are vectors, empty until a mode compiles a rule; `chrome`
is the theme and both stylesheets; `capabilities` a vector of the names
the enabled modes declared; and `downloads` the extension list the host
refuses to open a finished download with, as `(unsafe-extensions . #(...))`.

Every section is checked, and a section that is not wire-ready is refused by
name: a bundle with a symbol or a procedure in it would fail where nobody can
read the sentence.

## `make-privacy-store`

Return an empty privacy store.

The store holds permission decisions and certificate exceptions in memory.  It
starts with no file; `write-privacy-file!' writes it and `load-privacy-file'
reads one, and a command decides when a change is worth saving.

```
(privacy-store? (make-privacy-store))
=> #t
```

## `make-prompt`

Return an open prompt titled TITLE that shows at most LIMIT rows.

LIMIT is a positive whole number.  The prompt starts with no source, no input,
no row selected and no row marked; a caller adds sources with
`prompt-add-source!' and starts them with `prompt-refresh!'.  Every match is
kept in order and a window of at most LIMIT is shown; moving the selection past
the window's edge scrolls it, so every match is reachable.

## `make-prompt-row`

Return a prompt row with ID, TITLE, DETAIL, ATTRIBUTES, ANNOTATION and PREVIEW.

ID is a non-empty string and is the row's identity; TITLE, DETAIL and
ANNOTATION are text the filter searches; ATTRIBUTES is an alist of symbols to
strings.  ACTION is a procedure of the row run when it is chosen, and PREVIEW is
a string or a procedure of the row that returns one.  Both may be #f, which
means the row is shown but cannot be acted on or previewed.

## `make-proxy-context`

Return a proxy context of `kind` at `host`:`port`.

`kind` is one of `proxy-kinds`.  `direct` has no endpoint: its
host is the empty string and its port is zero, whatever was passed.  Every other
kind needs a bare host (no scheme, path or colon) and a whole port from 1 to
65535; a bad one is refused here, once, so a reader downstream never has to
check it again.

The default endpoint is the Tor daemon's `127.0.0.1:9050`, which is why
`(make-proxy-context #:kind 'tor)` is the ordinary Tor context.  A caller
that wants a Tor Browser's endpoint, or a daemon on another machine, passes its
own `host` and `port`.

## `make-session`

Return a session, with the commands of the core registered in it.

`request` is the procedure the session asks the host through: it is called
as `(@var{request` METHOD PARAMS)} and returns the value of the host's
response, exactly as `ipc-request' does.  `close` takes no arguments and
closes the connection, exactly as `ipc-close' does.  They are arguments rather
than a connection so that this module does not depend on the transport, and so
that a caller can hand it the real ones (`main' does) or a pair that answers
from a script.

`send` is the procedure the session *tells* the host through: it is called
with one association list message -- `(("event" . "view.show") ...)` --
exactly as `ipc-send' takes one, and it answers nothing.  It is what the layout
and focus commands use, because their messages have no answer to lose.  `#f`
-- the default -- means this core cannot tell the host where a view sits or which
one has the keyboard, so `open-url', the two splits and `other-window' refuse by
name, naming the event they could not send, instead of silently laying out panes
the user cannot see.

`prompt` is the procedure the session asks a *user* through: it is called as
`(@var{prompt` NAME KIND TEXT)}, where `NAME` is the argument's name,
`KIND` one of `argument-kinds` and `TEXT` the words a prompt shows
(`"URL"`), and it returns the answer.  It is what `call-interactively'
reads a command's arguments with, and it is a capability for the same reason
`request` is: the prompt buffer of M2-01 is the real one, and a test hands
over a procedure that answers from a list.  `#f` -- the default -- means
this core has no prompt, so a command that asks for an argument cannot run
here yet, and `call-interactively' says so by name instead of guessing.

`engine` is the engine the session asks the host for: every view it creates
names it (the IPC), and a buffer that is created later inherits the current
buffer's engine, so a switch with `switch-engine' (M1-05) also decides what the
next buffer starts on.  It defaults to `"chromium"`, the required engine;
`main' passes the engine the host named in `hello-ack` instead, so a host
driving the mock double gets a first buffer that records the mock.

`config` and `config-file` are the configuration the session runs and the
file it was read from (M3-05).  `main' reads the file before it connects and hands
both over, so `reload-config' knows what to read again without resolving a path of
its own; a caller that names neither gets a session on the key table's defaults
that has nothing to reload and says so by name.

`install-modes` is the procedure that puts the modes a program ships into the
session's registry (M3-08).  It is called once, with the session, before the
configuration's `modes' row is enabled, so a mode file can define its mode, its
commands and its hooks where the session will find them.  The default -- no
installer -- leaves the registry empty, which is what a test wants: a registry
holds exactly what its caller put in it.

`mode-directory` is the drop-in directory user mode files are read from
(ADR-106), or `#f` for none.  Each `.scm` file there is evaluated in
filename order in a fresh module with `(anansi api)` available and the session
bound as `session`, after the program's installer has run and before the
configuration's `ui-preset` and `modes` rows apply.  A missing directory is not
a finding; a file that cannot be read or raises is left in *Messages* and the
rest still load.  The files are trusted Scheme, not configuration; the config
language's sandbox does not apply to them.

The `modes' row of `config` names modes to enable at start-up; a reload
applies the row to every open buffer.  A name the registry does not have is
appended to *Messages* as a finding and the start-up continues; a name it has is
enabled through `enable-mode', so its callback runs and its keys are in the first
keymap the host is sent.

`bookmarks` is the bookmark tree the session owns (M4-05), and the default --
an empty tree with no file -- is what a test wants and what a session that has not
met its bookmarks file yet has.  Nothing is read from disk here: a browser must
start without a data directory, and a session must not touch a person's files
merely by existing.  The first bookmark command that changes the tree attaches the
path `bookmark-file' answers and reads what is already there, and every change
after that writes it (the trees, rule 3: the file is the truth).

`theme` is the theme the chrome draws with: `light`, `dark` or
`system`.  It is the config row's value, and `system` is published as
itself rather than guessed at -- the window is what knows which theme the system
prefers.  The session's face registry starts with the chrome's default faces
(`define-default-faces!'), and a mode may redefine any of them.

The session starts with one tab, whose frame holds one focused window showing
the start buffer -- the page M1-04 renders from SXML -- which is the pane the
first URL opens in.  The buffer has a readable URL (`anansi:start`) and the data URL
the engine will load, but the view is created when `show-start-page' is called:
`make-session' holds the state, and the program with a connection is what tells
the host about it.  It is filled with `open-url`, `reload`,
`stop`, `restart`, `back`, `forward`, `visit-tree`,
`zoom`, `switch-engine`, `quit`, the six tab commands and the
three layout commands, and the next buffer id is at 2 because the start buffer is
b1.  The tab forest, the strip and the new-tab policy are M1-09's: the workspace
is reachable through `session-workspace' and the policy through
`session-open-new-tab-policy'.

```
(make-session #:request (lambda (method params) (ipc-request connection method params))
              #:send (lambda (message) (ipc-send connection message))
              #:close (lambda () (ipc-close connection))
              #:prompt (lambda (name kind text) (read-a-URL-from-the-prompt text)))
```

## `make-ui-preset`

Return a new UI preset called `name`, documented by `documentation`.

`name` is a symbol a person types after `ui-preset', and `documentation`
a non-empty string said in the prompt's preview.  `rows` is a list of
`(setting . value)` pairs, each naming a row of the configuration inventory
and carrying a value that row accepts -- the check is `config-check-value''s, so
a preset that names a setting the table does not have, or a value its row would
refuse, is refused here where its author is looking and not when a person chooses
it.  A preset with no rows is refused too: it would be a name that does nothing.

## `make-window`

Return a new window, a pane showing `buffer`.

`buffer` is a buffer or `#f`: a pane with no buffer is what a frame has
before the first page is opened, and refusing it would make the empty case
special in every caller.

`focus` says whether this is the frame's focused window.  It defaults to
`#t` because the window a frame is built with is the one the user can type
into; a window a split creates is made with `#:focus #f`, because a frame
has exactly one focused window and the split keeps focus where it was.

`scroll` is the scroll anchor: the vertical position, in whole CSS pixels, a
pane keeps when it is resized or re-shown, with `0` at the top.  Scrolling
does not cross into Lisp (invariant 3), so this is where the core remembers a
position it was told, not a stream of wheel events.

`view` is the engine view handle `view.create` answered with, or
`#f` before the host has answered.  It belongs to the pane and not to the
buffer, because one buffer may be shown in several windows and each pane needs a
view of its own (the tabs).

```
(make-window #:buffer (make-buffer #:id "b1"))
=> a focused window showing that buffer, anchored at the top, with no view
```

## `marginalia-bytes`

Return COUNT bytes as a short annotation: `512 B`, `1.5 KiB`.

COUNT is a whole number of bytes, as the host reported it.  The unit grows to
KiB, MiB and GiB; one decimal is enough to tell two files apart without turning
an annotation into a measurement.

## `marginalia-count`

Return COUNT with the word for it: `1 visit`, `3 visits`.

## `marginalia-domain`

Return the site part of URL, for an annotation: `example.org`.

The scheme, a path, a query and a fragment are left out, so a row's detail can
show the whole address while its annotation says which site it belongs to.  An
address with no host, such as an empty string, answers an empty string; the
caller decides whether to leave it out with `marginalia-join`.

## `marginalia-join`

Join PARTS into one annotation, leaving out empty parts.

PARTS is a list of strings or `#f`; a `#f` or empty string is a fact
the row does not have, not an empty slot in the sentence.  Two parts are joined
with a middle dot, as in `"C-x C-f · URL"`.

## `marginalia-keys`

Return KEYS as one annotation, separated by commas: `C-x C-f, F5`.

KEYS is a list of canonical key sequences.  A command with no binding answers
an empty string, which `marginalia-join` leaves out.

## `marginalia-truncate`

Return TEXT cut to WIDTH characters, with an ellipsis when it was cut.

WIDTH is a positive whole number.  The ellipsis is part of the width, so an
annotation column stays the width its caller asked for.  A string that already
fits is returned unchanged.

## `mode-capabilities`

Return the capabilities `mode` declares, as a list of symbols.

They are what the mode may ask the platform for -- `network`,
`filesystem`, `clipboard` and the rest of the testing and CI chapter's table -- and
they
are declared rather than discovered so that a policy bundle (M3-06) and a user
reading `describe-mode' can account for them.

## `mode-content`

Return the sheets and scripts `mode` compiles, or the procedure that answers them.

The rules become the policy bundle's `content' section, which the host injects
into the page (M3-08): a `kind` of `css` or `script` and its
`text` or `url`.  A mode whose sheet comes from a file declares a
procedure instead; `mode-content-rules' is the reader that resolves both.

## `mode-content-rules`

Return `mode`'s content rules for `session` and `buffer`, resolved.

This is the other half of `mode-intercept-rules', with the same rule: a declared
list comes back as itself, a producer is called once and its answer is checked.
The result is a fresh list, empty when the mode injects nothing.

## `mode-documentation`

Return `mode`'s documentation, as the paragraph a user reads.

It is never absent: `make-mode` refuses a mode without one, so everything a
registry holds can be described.

## `mode-events`

Return the events `mode` declares it wants delivered, as a list of symbols.

It is a declaration, not a subscription: a mode that wants them defines the hook
of the same name and adds its handler once when its file loads; enable/disable
run per buffer and do not touch the session's hook registry (M3-02).  M3-06's
policy bundle checks the declaration against the events the host forwards, but it
does not narrow forwarding yet.  `describe-mode' prints it so a user can see what
a mode touches.

## `mode-hint-rules`

Return `mode`'s element-hint rules for `session` and `buffer`, resolved.

A declared list comes back as itself, a producer is called once and its answer
is checked.  The result is a fresh list, empty when the mode leaves hinting as
the base selector defines it.

## `mode-hints`

Return the element-hint rules `mode` compiles, or the procedure that answers them.

The rules are the mode's hint policy (ADR-094's update): an `action` of
`include` or `exclude` and the CSS `selector` it applies to.
`hint' and `hint-new-tab' compile the enabled modes' rules into the collect
script they evaluate, so a mode whose rules come from the configuration declares
a procedure instead; `mode-hint-rules' is the reader that resolves both.

## `mode-intercept`

Return the request rules `mode` compiles, or the procedure that answers them.

The rules become the policy bundle's `intercept' section, which the host executes
on the request path (M3-08): an `action` of `block`,
`upgrade` or `headers` and the `pattern` it applies to.  A
`headers` rule also carries a `headers` alist of name/value pairs, which
the host adds to the matching requests in its own resource handler (M6-01b) and
which the core only passes through.  A mode whose rules come from the
configuration declares a procedure instead, called as
`(RULES session buffer mode)` when the bundle is compiled;
`mode-intercept-rules' is the reader that resolves both.

## `mode-intercept-rules`

Return `mode`'s intercept rules for `session` and `buffer`, resolved.

A declared list comes back as itself; a producer is called with
`(session buffer mode)` and its answer is validated like a declared list, so
a mode cannot smuggle a rule the host cannot execute into the bundle.  The result
is a fresh list, empty when the mode intercepts nothing.

## `mode-keymap`

Return `mode`'s keymap, or `#f` when it claims no keys.

The keymap is the one the mode was built with, not a copy: a mode is a value and
its keys are part of it.  Composition reads it through `keymap-bindings` and
`keymap-passthrough`, so a binding the mode made after it was defined is in
the next composition and not in a snapshot taken at definition time.

## `mode-name`

Return `mode`'s name, as the symbol it is defined and enabled by.

It is the name `M-x' will complete over, the name a report prints and the name a
buffer records in `buffer-modes`.  Two modes may not share it.

## `mode-priority`

Return `mode`'s priority, as a whole number.

Higher wins.  Two modes that claim one key resolve by this number, and the later
of two equal priorities wins because it was enabled last; `describe-modes`
reports which one won and which one lost.

## `mode-registry-modes`

Return every mode `registry` holds, in the order they were defined.

The order is the one the definitions happened in and not the order the alist keeps
them (newest first): it is the order a mode file was loaded in, which is what a
report reads and what completion lists before a user types.  The result is a fresh
list, so a caller may sort or filter it without changing the registry.

## `mode-registry-ref`

Return the mode `registry` holds under `name`, or `#f`.

The lookup is by name, which is the whole of a mode's public identity: a mode file
defines it, `enable-mode' names it, and a buffer records it.  `#f` means no
such mode -- an empty answer a completion can use and a caller can turn into a
refusal that lists the names it does have.

## `mode-registry?`

Return `#t` when `value` is a mode registry.

A registry is what `make-mode-registry` returns and what `define-mode`
writes into; nothing else in the core is one.

## `mode?`

Return `#t` when `value` is a mode.

A mode is what `make-mode` returns and `define-mode` files away;
nothing else in the core is one.

## `new-buffer`

Show a fresh buffer in the focused window, leaving the other panes alone.

This is the `new-buffer` command.  It mints a new buffer showing the start page
and points the focused window at it; any other pane or tab keeps the buffer it
was showing.  It is the explicit half of `split-buffer`'s `independent` split: a
pane gets a page of its own without navigating away from the one it had.

## `new-tab`

Open a new tab showing the start page, as a child of the active tab by policy.

This is the `new-tab` command behind the tab strip's + button and CUA's
`C-t`: the new tab is a fresh buffer on the configured start page, it
follows the same `open-new-tab-policy` parent rule as `tab-new`, and
it becomes the active tab.  The tab is returned.

## `open-location`

Open URL or search text in the focused window.

This is the `open` command.  It opens a one-row prompt; typing a URL or a
search filters that row, and choosing it opens `http`, `mailto`,
`magnet` and the other schemes in `url-schemes' as URLs while plain text
becomes a search on the engine the `search-engine` setting names
(DuckDuckGo by default).  The scheme list, not a per-command branch, decides:
`codeberg.org/x' is host-shaped, and `mailto:someone@example.org' and
`magnet:?xt=...' name schemes this browser already knows.

## `open-url`

Open URL in the focused window, creating its buffer and view.

This is the `open-url` command.  It takes one argument, the URL, and it is
what M0-07's exit criteria name: a Scheme command that opens a URL on a real
engine.  The URL is sent verbatim -- canonicalisation is araneola's job
(the trees), and a core that rewrote URLs would be an authority the engine
already is.

What it sends, in this order, is the message sequence the milestones ask for.
First `view.create`, with the buffer's id and the engine's name, once per
*window*: its answer is the view handle, which is stored in the pane before
anything else is said to that view.  Then `view.show`, with that handle and
the rectangle the pane occupies in the frame -- a view the host has created but
been told nothing about is a view nobody can see.  Then `view.focus`, so the
host knows this pane is the one the keyboard belongs to.  Then
`view.command` with the command `navigate` and the argument
`"url"` -- a command's own arguments travel under `arguments` so that
each one is validated against its own schema (the IPC).  A window that
already has a view reuses it: the same page in the same pane keeps the view it
was given.

The buffer is created if the session has none, and the focused window is pointed
at it: that is the one pane a command applies to, and a second window on the same
page is what a split is for.  The load state becomes `started`: the core has
asked for a load, and what the engine makes of it arrives as a
`view.load-changed` event that M0-08 applies.  Nothing is drawn here -- the
mode line is chrome, and `(anansi frame)' composes its text.

The buffer is returned.  A failure to talk to the host propagates as the
transport's `ipc-error', and the buffer keeps the URL, title, page and visit
cursor it had: a refused navigation is not a page the user reached, so the mode
line and the tree still agree.  A core with no
`#:send` refuses before it creates anything, because a view it cannot place
is a request that bought nothing.

## `open-url-new-buffer`

Open URL in a new independent buffer in the focused window.

This is `open-url-new-buffer`.  It is `open-url` with a new buffer: the focused
window is pointed at a fresh buffer (minted here) and navigated to URL, and both
the buffer the window was showing and any other pane or tab that showed it stay
exactly where they were.  A URL that is not a non-empty string is refused by
name, as `open-url` refuses it, and a core with no `#:send` refuses before it
mints anything.

## `orderless-match?`

Answer whether TERMS match FIELDS, in the sense `orderless-score` uses.

## `orderless-parse`

Return QUERY as a list of orderless terms.

Each term is one whitespace-separated word.  A plain word asks for a
case-insensitive substring; `^word` asks for a prefix, `word$` for a
suffix, `=word` for the whole field, `~word` for a flexible
subsequence and `'word` for the initials of the field's words.  A leading
`!` negates a term, and a backslash makes the next character literal.  An
empty or whitespace-only query has no terms, which matches every row.

## `orderless-score`

Return how well TERMS match FIELDS, or `#f` when they do not.

Every positive term must match at least one field, and no negated term may
match any.  Each field is a pair of a weight and its text, so a caller can say
that a title match is worth more than a detail match; the prompt uses 300 for the
title, 200 for the detail and 100 for the annotation.  The score is the sum of the
best field score for each positive term, plus a small bonus for an early match
and a word start.  An empty term list scores 0, which means every row matches:
an empty query is not a filter.

## `orderless-term-kind`

Return `term`'s kind, the query syntax it was written with.

## `orderless-term-negated?`

Return `#t` when `term` must not match a row.

## `orderless-term-text`

Return `term`'s text, the word or pattern to match.

## `orderless-term?`

Return `#t` when `value` is an orderless query term.

## `other-window`

Move focus to the next pane of this frame, wrapping.

This is `C-x o' (the key routing, M1-01).  Focus is core state, so the core moves it
first and then tells the host twice: `view.focus` with `#f` for the
pane that lost the keyboard and `view.focus` with `#t` for the one that
gained it.  Both are told on purpose -- a host that hears only about the gaining
view would have to infer which one gave focus up (the IPC).

The order is `frame-windows' order -- the pane below, or to the right -- and the
last wraps to the first.  A frame with one pane has nowhere to move, so nothing is
sent and that window is returned.

## `page-tree`

Write the browser's page tree to its page tree file and say where it went.

This is the `page-tree` command: every tab in the strip, its children, and each
pane's buffer, written atomically to the XDG state file
`$XDG_STATE_HOME/anansi/page-tree.scm` (mode 0600) as a versioned
`anansi-page-tree` file with a digest.  A machine that names neither state
directory nor home refuses by name.  `accessibility-tree' is the page's own
tree; this is the browser's.

```
(page-tree session)
```

## `parse-form-extraction`

Return `(username . password)` from EXTRACT-SCRIPT's TEXT, or raise `password-error'.

A missing form, a value that is not a string, or an empty value is refused by
name.  The parser accepts only the object the script builds; a page cannot smuggle
a second field into the answer.

## `parse-key-sequence`

Return `sequence` as a list of canonical chords, refusing a bad one.

`sequence` is either the string a user writes -- `"C-x C-f"` -- or the
list of chords it parses to.  Each chord becomes the canonical spelling the key routing's
snapshot uses: modifiers in the order `C`, `M`, `S`, then the
key -- a character as the toolkit reports it, or a named key in upper case
(`RET`, `TAB`, `ESC`, `SPC`, `DEL`, `BS`, the arrow
and page keys, `F1` to `F24`).

The refusal names the chord and says what a chord is, because a malformed binding
is a bug in a mode's source and the sentence the author reads is the whole of what
they get.

```
(parse-key-sequence "C-x C-f")
=> ("C-x" "C-f")
(parse-key-sequence "M-C-x")
=> ("C-M-x")
(parse-key-sequence "C-x C-return")
=> ("C-x" "C-RET")
```

## `parse-pass-output`

Return `(secret . username)` from one `pass show` OUTPUT and its PATH.

The first line is the secret.  A later line of the form
`username: VALUE` is the user name; without one the path's last component is
the user name.  An empty output is a refusal naming PATH.

## `pass-entry-path`

Return the `pass` path for USERNAME at ORIGIN.

The layout is `web/SCHEME/HOST[:PORT]/USERNAME`; the scheme and port keep
two origins that share a host from sharing one password.

## `pass-list-output->names`

Return the entry names in `pass ls`'s OUTPUT, in the order it printed them.

The names are one level under the root the caller asked for.  The tree's
box-drawing characters, its ASCII stand-ins and the spaces that indent them are
decoration, not part of a name, and the root, a nested entry and a name with a
path or a trailing slash are not returned.  A subdirectory that `tree` prints as
a plain name is returned, because that drawing has no mark for one; the backend
asks `pass show` whether the name is a leaf.  Decoration is matched as whole
tokens, so a name that starts with `-' or `+' -- `-alice', `++both' -- keeps
every character.

## `password-backend-list`

Return `backend`'s list procedure, which answers its saved credentials.

## `password-backend-name`

Return `backend`'s name, the word a report and the configuration use.

## `password-backend-save`

Return `backend`'s save procedure, which stores one credential.

## `password-backend?`

Return `#t` when `value` is a password backend.

## `password-fill`

Fill a saved login for the focused page (M5-03).

This is the `password-fill` command.  With one saved credential it fills it
immediately; with several it opens a prompt over their user names.  With none it
says so.  A missing backend, a locked store and a page without a login form are
refused by name.

```
(password-fill session)
```

## `password-list`

Show the saved logins for the focused page (M5-03).

This is the `password-list` command.  The rows show the user name and the
backend's entry name, never the secret.  A locked store and a missing backend
are refused by name.

## `password-save`

Save the focused page's login through the password backend (M5-03).

This is the `password-save` command.  It reads the username and password values
from the page's form and gives them to the backend.  An http page is allowed:
passwords belong to the site, and a password form on http is a page the person
chose to use.  The secret is not echoed.

## `permission-answer!`

Answer whether `origin` may use `kind`, consuming a `once` decision.

The answer is `allow`, `deny` or `#f` when there is no decision
and the caller must ask.  A `once` decision is removed by this call, whichever
way it answered; `session` and `always` stay.

```
(permission-answer! store https://example.org/ 'camera)
=> allow
```

## `permission-decision`

Ask for a permission on the focused page and remember the answer (M5).

This is the `permission-decision` command.  The first prompt chooses a permission
kind; the second chooses allow or deny and whether the answer lasts once, for the
session or always.  A non-http page refuses by name, because a permission is for
an origin and an internal page has none.

```
(permission-decision session)
```

## `permission-duration`

Return how long `permission` lasts: `once`, `session` or `always`.

## `permission-duration?`

Return `#t` when `value` is one of `permission-durations'.

## `permission-durations`

Return the durations a permission decision may have.

`once` answers one request, `session` lasts until this session ends,
and `always` is the one persistence keeps.

```
(permission-durations)
=> (once session always)
```

## `permission-entries`

Return every permission decision in `store`, sorted by origin and kind.

The order is stable, which is what makes a prompt, a report and a test compare
the same list.

## `permission-entry`

Return the decision `store` holds for `origin` and `kind`, or `#f`.

The entry is returned without consuming a `once` decision; `permission-answer!`
is the request path and does consume it.

## `permission-kind`

Return the permission `permission` answers, one of `permission-kinds'.

## `permission-kind?`

Return `#t` when `value` is one of `permission-kinds'.

## `permission-kinds`

Return the permission kinds a site may ask for, in a stable order.

The names are symbols: `camera`, `microphone`, `geolocation`,
`notifications`, `clipboard-read`, `fullscreen`,
`pointer-lock` and `downloads`.  The list is the engine-neutral
vocabulary the engine adapter maps its own permission enum to; the core never
sees an engine-specific number.

```
(permission-kinds)
=> (camera microphone geolocation notifications clipboard-read
           fullscreen pointer-lock downloads)
```

## `permission-origin`

Return the canonical origin `permission` is about.

## `permission-revoke`

Choose a remembered permission and revoke it (M5).

This is the `permission-revoke` command.  Revoking is not the same as denying:
it removes the decision, so the next request asks again.

## `permission-verdict`

Return `permission`'s verdict: `allow` or `deny`.

## `permission-verdict?`

Return `#t` when `value` is `allow` or `deny`.

## `permission-verdicts`

Return the two answers a permission decision may hold: `allow` and
`deny`.

## `permission?`

Return `#t` when `value` is a stored permission decision.

## `permissions`

Show every permission SESSION remembers, sorted by origin and kind (M5).

This is the `permissions` command.  The rows are the store's own order, so two
runs of the command show the same list.  A session with no decisions says so in
one sentence instead of opening an empty prompt.

```
(permissions session)
```

## `policy->alist`

Return `policy` as the alist the JSON encoder writes.

The version comes first, then the eight sections in the spec's order, so a dump
of the same bundle is the same text twice.  Every value is already wire-ready;
`make-policy' is what keeps that true.

## `policy-capabilities`

Return the capability names the bundle carries, as a vector of strings.

## `policy-changed?`

Return `#t` when `before` and `after` are different bundles.

## `policy-chrome`

Return the bundle's chrome section: the theme and both stylesheets.

## `policy-content`

Return the content scripts the bundle carries, as a vector.

## `policy-declared-capabilities`

Return the capabilities the enabled `modes` declared, as a sorted vector.

The names are the platform's vocabulary (`network', `filesystem', `clipboard',
...; the testing and CI chapter), carried as strings because the bundle is data the host reads
and not Scheme it evaluates.

## `policy-diff`

Return the sections that differ between `before` and `after`.

The result is a list of section names in the spec's order, empty when the two
bundles are equal.  A section is compared with `equal?', because every section
is plain data by construction; a change that compares equal is a change the
encoder would write the same, and the host could not see it either.

## `policy-downloads`

Return the bundle's downloads section: the extensions the host never opens.

The list is `(unsafe-extensions . #(...))`, compiled from `(anansi
download)'.  It is the core's rule travelling to the host so the host needs no
copy of its own (ADR-095).

## `policy-events`

Return the event names the bundle forwards, as a vector of strings.

## `policy-forwarded-events`

Return the event names the host forwards, as a sorted vector of strings.

The result is the protocol's host-to-core set.  The enabled `modes`'
`#:events' declarations are checked against it: a mode may only name an event
the protocol forwards, because a name the host has no route for would be a
promise this section cannot keep.  A declaration does not grow the set today --
the ten are the whole forwarding vocabulary -- and it can never shrink it: a
mode that quietly stopped a report would be a browser where another mode's hook
never fires.

## `policy-intercept`

Return the intercept rules the bundle carries, as a vector.

## `policy-keys`

Return the keymap snapshot the bundle's keys section carries.

## `policy-prompt`

Return the open prompt's descriptor the bundle carries, or `#f`.

## `policy-report`

Return `policy` as one line per section, for the echo area.

It is the readable half of `--dump-policy': the same sections the host would
execute, with counts where the full value would be thousands of characters
(the stylesheets), so a person can see what a reload or a mode changed without
the whole bundle scrolling past.  The script `scripts/policy-bundle.scm' prints
the JSON for a reader who wants all of it.

## `policy-section`

Return `policy`'s section `name`, which is one of `policy-sections'.

## `policy-sections`

Return the bundle's section names, in the order a dump prints them.

## `policy-version`

Return the policy bundle's version: a whole number, 3 today.

## `policy?`

Return `#t` when `value` is a compiled policy bundle.

## `privacy-file-version`

Return the privacy file version this module writes and reads.

Version 1 holds a list of permissions and a list of certificate exceptions.
```
(privacy-file-version)
=> 1
```

## `privacy-store?`

Return `#t` when `value` is a privacy store.

## `prompt-add-source!`

Add the source NAME, whose FETCH offers rows, and return the prompt.

FETCH is called as `(FETCH QUERY DELIVER)` on every refresh.  A
synchronous source returns a list of prompt rows; an asynchronous source
returns #f immediately and calls `(DELIVER ROWS)` later, normally from
another thread.  Adding a source does not ask it for rows; `prompt-refresh!'
starts every source, so a caller can compose a prompt before opening it.

## `prompt-close!`

Close PROMPT and return it.

A closed prompt keeps its value for a caller that still holds it, but it no
longer accepts a merge from an asynchronous source and no longer runs an action;
the session drops it from what the chrome draws.  Closing twice is a no-op.

## `prompt-first!`

Select the first matching row and return PROMPT.

The move does not wrap; on a prompt with no matches the selection stays at
zero.

## `prompt-input`

Return the text typed into `prompt` so far.

## `prompt-last!`

Select the last matching row and return PROMPT.

The move does not wrap; on a prompt with no matches the selection stays at
zero.

## `prompt-limit`

Return the most rows `prompt` shows at once.

## `prompt-marked?`

Answer whether ROW's id is marked in PROMPT.

## `prompt-marks`

Return the marked row ids, in the order they were marked.

## `prompt-next!`

Select the next matching row, scrolling the window when the selection leaves
it, and wrap from the last match to the first.

## `prompt-next-page!`

Select the matching row one page below the selection, clamped to the last
match, and return PROMPT.

A page is `(prompt-limit prompt)` rows -- the size of the window the
prompt publishes -- so repeating it reaches every match and stops at the end.

## `prompt-open?`

Answer whether PROMPT is open.

## `prompt-preview`

Return the selected row's preview string, or #f when it has none.

## `prompt-previous!`

Select the previous matching row, scrolling the window when the selection
leaves it, and wrap from the first match to the last.

## `prompt-previous-page!`

Select the matching row one page above the selection, clamped to the first
match, and return PROMPT.

## `prompt-refresh!`

Ask every source for rows for the prompt's current input.

A synchronous source's list is applied before this returns.  An asynchronous
source returns #f and its delivery is applied by `prompt-tick!'; this procedure
does not wait for it.  Refreshing starts a new generation, so a delivery for an
older query is ignored even if it arrives after this call.  A source that raises
contributes no row for this refresh; it does not abort the other sources.  A
snapshot whose rows share an id is refused before any source's rows are replaced.

## `prompt-row-action`

Return `row`'s action: a procedure of the row, or `#f` when it has none.

## `prompt-row-annotation`

Return `row`'s margin text, the short fact beside its title.

## `prompt-row-attributes`

Return `row`'s attributes as an alist of symbols to strings.

## `prompt-row-detail`

Return `row`'s secondary line, or the empty string when it has none.

## `prompt-row-id`

Return `row`'s id, the core's string identity for the row.

## `prompt-row-preview`

Return `row`'s preview: a string, a procedure of the row, or `#f`.

## `prompt-row-title`

Return `row`'s title, the text a person reads and the filter searches.

## `prompt-row-with-annotation`

Return ROW with ANNOTATION as its margin text, and everything else unchanged.

A command that composes a row from another source uses this to add the fact its
own vocabulary supplies without rebuilding the row and risking a lost action.

## `prompt-row-with-id`

Return ROW with ID as its identity, and everything else unchanged.

A caller combining rows from several sources uses this to keep their ids from
colliding: a prompt's ids are its identity across a refresh and a mark, and two
sources that both call a row `1' would make the combined snapshot ambiguous.

## `prompt-row?`

Return `#t` when `value` is a prompt row.

## `prompt-rows`

Return the window of rows PROMPT shows now, best first and at most its limit.

## `prompt-run!`

Run the selected row's action, or every marked row's action, and return the results.

With marks, every marked row is run in mark order; the actions are checked
before any runs, so a marked row without an action refuses the whole operation
instead of leaving half a multi-action done.  If a marked row is no longer
offered, the run refuses rather than silently falling back to the selected row:
a mark is the user's decision, and a refresh must not redirect it.  With no
marks the selected row is run.  The results are a list in the same order.

## `prompt-select!`

Select the visible row at INDEX and return the prompt.

INDEX is zero-based and must name a visible row; a prompt with no rows refuses
every index, because there is nothing to select.

## `prompt-selected-index`

Return the zero-based index of PROMPT's selected row in its visible rows.

The index addresses `prompt-rows', not the whole match list; `prompt-event'
carries the window's offset beside it, so a reader can name the row's place in
the list.

## `prompt-selected-row`

Return the row PROMPT has selected, or #f when it has no visible row.

## `prompt-set-input!`

Set PROMPT's orderless query to QUERY, refresh its sources and return it.

QUERY is a string.  The selection returns to the first visible row, because the
row that was selected may no longer be in the filtered list.

## `prompt-tick!`

Apply asynchronous deliveries that have arrived and return whether any did.

Deliveries for a query older than the prompt's current generation are dropped:
they describe rows the user has already typed past.  A malformed delivery, or one
whose rows share an id with another source, is ignored rather than allowed to
break the prompt loop; a source is not trusted to be the prompt's memory.

## `prompt-title`

Return `prompt`'s title, the question the prompt asks.

## `prompt-toggle-mark!`

Mark the selected row, or unmark it when it is already marked, and return the prompt.

Marks are row ids, so a refresh or a different filter keeps a mark on the row
it was put on; a row that is no longer offered keeps its mark until it is
toggled again, which lets a multi-action outlive a narrowed query.

## `prompt-total`

Return how many rows match PROMPT's input, before the limit.

The visible rows are a window of these; the window scrolls with the selection
and a chrome draws `(offset + selected + 1)/total' from the event, which is the
count a vertical completion list shows even when it cannot fit every match on
screen.

## `prompt?`

Return `#t` when `value` is a prompt.

## `proxy-context-arguments`

Return `context` as the arguments of a protocol `view.command proxy`.

The answer is an alist the session hands to the host: one entry naming the
`kind` for the direct route, and `kind`, `host` and `port`
for a proxy.  A Tor context is sent as `socks5`: Tor is not a scheme an
engine implements, and the endpoint it is told is the one this context holds.

The alist is fresh on every call, so a caller can add to it without changing the
context or another caller's request.

## `proxy-context-description`

Return a sentence fragment that names `context`'s route.

It is what a command echoes and what a report can show: `a direct
connection`, `Tor through SOCKS5 at 127.0.0.1:9050`, `an HTTP proxy at
proxy.example:8080`.  The fragment is lowercase and has no final stop, so a
caller can put it after its own words.

## `proxy-context-direct?`

Return `#t` when `context` is the engine's direct route.

A direct context has no endpoint, so this is also the test for whether the host
and port accessors have anything to say.

## `proxy-context-host`

Return the host `context`'s proxy runs on.

## `proxy-context-kind`

Return `context`'s kind: `socks5` or another route the engine names.

## `proxy-context-port`

Return the port `context`'s proxy listens on.

## `proxy-context?`

Return `#t` when `value` is a proxy context.

## `proxy-direct`

Return the focused buffer's page to the engine's direct connection (M5-04).

This is the `proxy-direct` command.  Every view showing the buffer is told to
clear its proxy context, and the buffer stores the direct context, so a later
split starts direct too.  A buffer that was already direct is told again rather
than treated as an error: asking for the route it is already on is a request the
engine can accept.

## `proxy-direct-context`

Return the context that uses the engine's own route to the network.

It is the same value as `(make-proxy-context #:kind 'direct)`, named for
the place it is used: clearing a proxy is choosing this context.

## `proxy-state`

Say which network route the focused buffer's page uses (M5-04).

This is the `proxy-state` command.  It reports the stored context, or says that
no context is set and the engine's direct connection is in use.  It sends
nothing to the engine and opens no socket.

## `proxy-tor`

Route the focused buffer's page through Tor (M5-04).

This is the `proxy-tor` command.  Tor is reached through the SOCKS5 endpoint
`127.0.0.1:9050`, where a Tor daemon listens by default; the route is a
context stored in the buffer and given to every view showing it, so a split does
not leave one pane going out directly.

The engine must be able to give the view its own request context.  An engine that
cannot refuses by name, naming `proxy`, and the buffer keeps the route it
had: a page is never quietly loaded outside Tor after the person asked for it.

```
(proxy-tor session)
```

## `proxy-tor-context`

Return a Tor context, by default at `host`:`port` `127.0.0.1:9050`.

Tor is reached over SOCKS5, so the context's kind is `tor` and its wire
arguments say `socks5`: the name is the person's and the transport is the
engine's.  The endpoint is not probed; a Tor daemon that is not running is the
engine's failure to report when a page loads, not a validation error here.

## `quit-session`

Ask the host to shut down and close the connection.

This is the `quit` command, and the second half of M0-07's exit criteria: a
Scheme command that quits.  The order is the point.  The core *asks* first, with
the protocol's `quit` request, so the host tears down the window and the
engines it supervises in its own order and answers before it goes (the processes);
only then does the core close the socket.

The connection is closed even when the request fails, because a core that says
"quit" has nothing left to say on that socket, and the transport's close is
safe to call more than once.  The failure is then re-raised, so a quit nobody
heard is not reported as a clean exit.

Calling it a second time raises the transport's `closed': the session has one
connection and it has gone.

## `read-privacy-file`

Return the privacy store in the file at `path`.

The file must hold exactly one datum and nothing but whitespace after it.  A
missing file, a torn digest, an unknown version and a malformed entry are
refused by name.  `load-privacy-file' is the tolerant reader a browser starts
with.

## `reload`

Reload the page in the focused window, asking the engine for it again.

This is the `reload` command.  It sends `view.command` `reload`
for the focused window's view; the engine reloads the page it is already showing,
so the page keeps its history, form state and scroll position as the engine
defines them, and the core does not navigate to the URL it happens to hold.  The
buffer's URL is still checked because a window with no page has nothing to
reload, and the browser's history remains its visit tree (M1-08), not the
engine's back/forward list.

A buffer showing the error page is one exception: its engine view holds the
error document, so reloading it would show the same failure again.  The command
navigates to the URL that failed instead, which is what `g' after an error should
mean, and the visit tree keeps the visit the failure belongs to: a retry of the
place the user is standing is not a new place.  A crash page is the other: its
document is the core's explanation, and `g' recovers the page the buffer kept,
exactly as `R' does, rather than reloading the crash document.  A session whose
buffer has no URL says so by name instead of asking the engine to reload
`#f`, and a window whose view is gone
says so rather than creating one without placing it.  The buffer is returned, as
`open-url` returns it.

## `remove-hook-handler!`

Remove `handler` from the hook `name` in `registry`, and return the hook.

A handler that is not on the hook is refused rather than silently ignored: a mode
that removed the wrong procedure would otherwise keep running a handler it thinks
is gone.  An unknown hook name is refused the same way.

## `resize-frame!`

Make `session`'s frame `width` by `height` pixels and tell the host.

The size is core state -- the core laid the frame out, so the core is what knows
the new rectangles -- and every window that has a view is told with one
`view.show'.  That is the message that reaches both engines when the window the
user dragged belongs to two panes: a second `view.show' for a view *is* a resize
(the IPC), so there is nothing else to send.

This is a procedure and not a command: the size arrives from the host's window
manager, not from a keystroke, and the event loop that will carry it is M0-09's.
The frame is returned, so a caller can read the new layout at once.

## `restart`

Restart the page in the focused window after its renderer crashed.

This is the `R` command.  A crash leaves the buffer and its address in place
and shows the crash page, so restarting is a navigation back to the address the
buffer already holds -- not a new visit, and not the engine's own reload of a dead
renderer.  When that address is the start page's `anansi:start`, the
address is a name for people and not a document, so the command loads the start
document from `start-page-url' and records the buffer as being on the start page
again.  The page marker is otherwise cleared before the navigation, because the
document the view is about to load is the ordinary page again, and the load state
becomes `started` as it does for every navigation.

A buffer that is not showing the crash page refuses by name: `reload' is the
command for a page that is there, and a restart that silently reloaded a healthy
page would hide which report the user was answering.  A window whose view is
gone also refuses rather than minting a view the crash check did not test, and
the buffer is returned as `open-url` and `reload` return theirs.

## `save-page`

Save the focused page as a PDF or a BMP screenshot.

This is the `save-page` command.  It asks for one destination path, and the
suffix chooses the format: `.pdf` prints the page with the engine's PDF writer,
while `.bmp` saves the next painted frame as a 24-bit bitmap.  Any other suffix
is refused before the engine is asked, because a file whose name promises a
format it does not hold is worse than no file.  The host writes the file; the
core never resolves the path or opens it (invariant 12).

The engine must claim the print/PDF/screenshot capability.  Chromium writes a
PDF and a BMP in a real page check (M6-01); the scripted double has no page to
save and refuses by name.  A window with no view has no page to save, so the
command refuses before it opens a prompt.

```
(save-page session)
```

## `scroll-page-down`

Scroll the focused page down by most of one pane, and return its window.

This is the `scroll-page-down` command, what `C-v` and `PGDN`
run in every scheme.  It asks the host's `view.command` `scroll` to
move `deltaY` down by 90% of the focused pane's height, rounded to a whole
pixel, and the host eases that movement over frames.  The buffer's URL and load
state are untouched: a scroll is a reading position, not a navigation.  A window
with no page or with no view refuses by name before anything is sent.

## `scroll-page-up`

Scroll the focused page up by most of one pane, and return its window.

This is the `scroll-page-up` command, what `M-v` and `PGUP`
run in every scheme.  It is `scroll-page-down` with the sign reversed: the
same 90% of the focused pane's height, eased upward by the host.  A window with
no page or with no view refuses by name before anything is sent.

## `scroll-to-end`

Scroll the focused page to its end, and return its window.

This is the `scroll-to-end` command, the downward twin of
`scroll-to-top`.  It is bound to `END` in all three schemes, to
`M->` in the emacs scheme, to `C-END` in the cua scheme and to
`G` in vi.  The page script reads the scrolling element's full height and
scrolls to it, leaving the horizontal position alone; a window with no page or
no view refuses by name before any script is evaluated.

## `scroll-to-top`

Scroll the focused page to its top, and return its window.

This is the `scroll-to-top` command.  It is bound to `HOME` in all
three schemes, to `M-<` in the emacs scheme, to `C-HOME` in the cua
scheme and to `gg` in vi.  It evaluates one page script that calls
`window.scrollTo` on the document's scrolling element, so the page jumps
to its top whatever the engine or the document's height.  A window with no page
or with no view refuses by name before any script is evaluated, and a host that
cannot evaluate a script refuses with the page script's own sentence.

## `session-add-bookmark!`

Add URL to SESSION's bookmark tree and return SESSION.

The link goes into the root of the tree, named TITLE -- or URL when there is no
title -- because a bookmark that named itself nothing would be a row of blank
space.  A link whose address the root already holds replaces that link where it
stands, so bookmarking a page twice does not make two rows that jump to the same
place.  The tree's file, when it has one, is written at once; a session whose tree
is still in memory writes nothing, which is what a test's session does.

## `session-auto-rules`

Return the auto-rules in force in `session`, in the order they were added.

The configuration's `auto-rules` row first, then the rules a command added
to this session, as `(anansi auto-rule)' rules.  The list is a value: reading it
changes nothing, and `apply-auto-rules!' is what acts on it.  A session on the
key table's defaults has none, which is why a page matches nothing until a rule
names it.

## `session-bookmarks`

Return the bookmark tree `session` owns.

The tree is the session's own value: `session-bookmarks' is how a mode, a test or
another command reads it, and the bookmark commands are how it is changed.  It
replaced the `(url . title)' pairs M2-03 kept here, because M4-05 makes the tree
the one place bookmarks live (the trees, rules 1 and 3): a list beside a tree
would be a second source of truth for the same rows.

## `session-buffer`

Return the buffer `session` is currently showing, or `#f`.

A fresh session answers its start buffer, not `#f`: M1-04 gives the browser
something to show before the first URL.  The buffer is the focused window's of
the active tab, read through the layout rather than kept in a second slot: with
tabs, the buffer a command applies to is whichever one the active tab is
showing, and a copy could disagree with it the moment the user switched.

## `session-buffer-for-view`

Return the buffer the pane holding `view` shows, or `#f`.

A view handle belongs to a pane, and a pane belongs to a window, so this is the
walk from one to the other: an event that names a view names a page, and a
handler that wants to act on the page -- a mode's, not the core's -- asks here.
`#f` is a view this session does not show, which is what a report for a
destroyed pane looks like.

## `session-buffers`

Return every buffer a window of SESSION shows, once each, in tab and window order.

## `session-certificate-exception-add!`

Record ORIGIN's certificate exception until EXPIRES-AT and return the exception.

EXPIRES-AT is a whole number of seconds since the epoch and must be after the
current second.  ORIGIN must be https; there is no global bypass.  The engine
adapter does not yet ask this store, so the exception is policy recorded for the
bridge rather than a certificate Chromium has already accepted.

## `session-certificate-exception-remove!`

Remove ORIGIN's certificate exception, save the store, and answer whether one was there.

## `session-close-prompt!`

Close the session's prompt, publish `prompt.close', and answer the session.

Closing an already-closed session is a no-op.  The prompt value is closed before
the event is sent, so a source delivery that arrives afterwards cannot reopen
it.

## `session-command`

Return the command `session` knows as `name`, or `#f`.

The name is a symbol: `'open-url`, `'quit`.  A lookup that answers
`#f` is not an error -- completion asks about names all the time -- so the
refusal for an unknown name lives in `session-dispatch', which is the caller that
promised to run something.

## `session-config`

Return the configuration `session` is running, or `#f`.

It is the value `load-config-file' answered for the file the session started with
(M3-05).  A successful `reload-config' replaces it; a failed one leaves it
alone, which is what makes a mistaken edit a report rather than a session that
stopped working.  A session a caller built without a configuration answers
`#f`: it runs on the key table's defaults, and that is a different fact
from a configuration whose values happen to be the defaults.

## `session-dispatch`

Run the command `session` knows as `name` with `arguments`.

`name` is a symbol and `arguments` is the list the command's argument
spec promises, so `(session-dispatch session 'open-url (list url))` is one
argument and `(session-dispatch session 'quit '())` is none.  The
implementation is applied to the session and then those arguments, and its value
is returned.

This is what a key binding calls, and the second half of what `M-x' does:
`call-interactively' decides *what* the arguments are by asking, and this decides
who runs.  An unknown name, or an argument count that is not the command's spec,
raises `command-error' with a sentence naming the command -- a command that
silently ignored its arguments would be a command whose test proves nothing.

```
(session-dispatch session 'open-url (list "https://example.org/"))
```

## `session-downloads`

Return `session`'s download registry: what the host reported, newest first.

It is the value `(anansi download)' describes and the *Downloads* buffer draws.  An
ended download stays in the registry: a person who looks after a file that failed wants
to see why, and an ended row is what `download-open` and `download-reveal` choose from.

## `session-frame`

Return the frame of `session`'s active tab.

The session owns a tab forest (M1-09); the frame is the active tab's layout, and
`session-frame' is how a caller reads it.  The frame is where the layout
(`frame-layout'), the windows in reading order (`frame-windows') and one pane's
mode line (`frame-mode-line') are read; switching tabs replaces which frame is
active and nothing else, so a hidden tab keeps its split tree and its panes.

## `session-history`

Return the visit tree `session` records its navigations in.

The tree is the browser's history: each node is one navigation, its parent is the
page it was opened from, and a buffer's cursor (`buffer-visit-cursor`) names
the node that buffer is on.  One tree is shared by every buffer of the session, so
a branch is the browser-wide record of where the user went, and opening a page
appends a child of the buffer's cursor rather than replacing anything.

The tree is in memory only until M4-02 writes its canonical s-expression and
M4-03 indexes it; `history->sexp' is already the shape those tasks read.

## `session-hooks`

Return `session`'s hook registry.

The registry is where a mode file defines the hooks it needs and where an event's
name is looked up (M3-02).  It is a value the session owns, like the mode and
command registries: a test builds a session and defines the hooks it needs, and a
running browser holds the hooks its files defined.

## `session-input-prompt`

Return the single-line input prompt `session` has open, or `#f`.

It is the prompt `show-input-prompt!' opened (M3-07): a question with one line of
text and no rows, whose Return runs the action the command registered.  Keeping it
apart from the find prompt is what lets `session-prompt-input!' send a keystroke to
the right reader -- a page search or a form the person is typing.

## `session-jobs`

Return `session`'s job registry: what the host reported, newest first.

It is the value `(anansi job)' describes and the *Jobs* buffer draws.  The registry
holds a job until it is ended, and the ended ones stay: a person who looks after a
crawl is gone wants to see how it ended.

## `session-key-mode`

Return `session`'s engine mode: `normal`, `insert` or `passthrough`.

It is the mode the host routes the engine's keys by (the key routing, M3-03).  A
session starts in `normal`; `insert-mode' and `passthrough-mode' change it,
and `escape' -- what the leader sends -- returns it to `normal`.

## `session-keymap`

Return the normal-mode keymap `session`'s focused buffer routes keys with.

It is the session's key scheme with the focused buffer's enabled modes composed
over it, in priority order (M3-01).  With no modes enabled it is the scheme's own
map, which is what a session starts with; with modes it is the map
`session-keymap-snapshot' sends in normal mode and `describe-key' can read.  Modes
are normal-mode grammar: an insert or passthrough page has no browser bindings.

## `session-modes`

Return `session`'s mode registry.

The registry is where a mode file defines its mode and where `enable-mode' looks
one up (M3-01).  It is a value the session owns, like the command registry: a test
builds a session and defines the modes it needs, and a running browser holds the
modes its files defined.  A buffer records the names of the modes enabled on it
(`buffer-modes'); this is where those names are given a meaning.

## `session-open-new-tab-policy`

Return where `session` puts a page that asks for a new tab.

The value is `child' (the tab that asked is the parent, the default), `sibling'
(the new tab joins the asking tab's siblings) or `window' (which v0 refuses: the
session has one window, and opening a second is not a tab).  It applies to a
`view.new-tab-request' from the engine and to the `tab-new' command; a settings
file sets it at M3-04.

## `session-page-tree`

Return `session`'s pages as an `anansi-page-tree` datum.

This is the browser's page tree: one node per tab, in the strip's order, with
its parent, its title, its pin and lifecycle, whether it is expanded (it has a
parent in the strip, which is how the strip draws a child), its depth, and the
panes of its frame -- each pane's focus and scroll and the buffer it shows.

It is a value, not a file: `page-tree' writes it and `(anansi page-tree)' owns
the envelope.  The page's *content* tree is the engine's and is
`accessibility-tree'; this one is the core's, and a screen reader or a test can
walk it without a display.

```
(car (session-page-tree session))
=> anansi-page-tree
```

## `session-password-backend`

Return the password backend SESSION asks, or `#f` when it has none.

The backend is a value the caller passed to `make-session`; this session
never reads the password store itself.  A mode can inspect the backend without
touching a credential.

## `session-password-fill!`

Fill CREDENTIAL's login form in SESSION's focused page and return the result.

The form is found by the conservative selector in `(anansi password)'; the
username and secret travel into the page as JSON literals.  A page with no form,
and a host that cannot evaluate a script, are refusals by name.  The form is not
submitted: the person signs in.

## `session-password-save!`

Read the focused page's login form, save it through the backend, and return the credential.

The page is read with one evaluate; the two values are parsed as the JSON object
the script builds.  An empty or missing value is refused before the backend is
called, and the secret is never put in an echo row, a prompt row or a message.

## `session-permission-deny!`

Deny KIND for ORIGIN with DURATION, save the store, and return the permission.

## `session-permission-grant!`

Record a grant of KIND for ORIGIN with DURATION and return the permission.

ORIGIN is canonicalised by `(anansi privacy)`.  `always` is written to the
session's privacy file when it has one; `once` and `session` stay in memory, and
`once` is consumed by `permission-answer!` when the page asks again.  A page's
request reaches this store through `session-permission-request!` (M6-01c).

## `session-permission-revoke!`

Revoke the decision for KIND at ORIGIN, save the store, and answer whether one was there.

## `session-privacy`

Return the privacy store SESSION owns.

The store is the value the session was made with, or an empty one.  Reading it
does not read a file; `session-privacy-for-writing` loads the session's privacy
file once before a decision is changed.

```
(session-privacy session)
```

## `session-privacy-path`

Return the privacy file SESSION reads and writes, or `#f` when it has none.

## `session-prompt-buffer`

Return the prompt this session has open, or #f when none is.

## `session-prompt-input!`

Apply KIND and VALUE to SESSION's open prompt and answer SESSION.

KIND is `text` to append VALUE to the prompt's input, `key` with
VALUE naming a prompt key, `row` with VALUE the id of a visible row, or
`hover` with VALUE the id of a visible row of a menu prompt.  `RET`
runs the selected or marked rows and closes the prompt; `row` runs exactly
the row a pointer clicked; `hover` moves the selection to the row under
the pointer without running it; `ESC`, `C-g` and the host's other
abort chords close it; `BS` removes one character; `UP`, `C-p`
and `S-TAB` select the previous row; `DOWN`, `C-n`, `TAB`
and `M-n` select the next; `PGUP`/`M-v` and `PGDN`/`C-v`
move a page; `HOME`/`M-<` and `END`/`M->` move to the ends;
and in the find prompt `C-r` and `C-s` walk matches backward and
forward while the prompt stays open.  A menu prompt ignores text and `BS`,
so typing cannot filter a traditional menu away.  A session with no open prompt
ignores the edit rather than refusing a keystroke that raced a close.  The
refreshed prompt is published, so the host draws the new rows and input from the
same value the core will act on.

The find prompt is the exception the session owns: it has no rows, so text and
`BS` edit the page search and send it as it changes, `RET` keeps the
search and closes, and `ESC` or `C-g` stops the search before closing.
Every other prompt is edited exactly as it was before M2-04.

## `session-prompt-tick!`

Apply the prompt's asynchronous deliveries and publish any change.

It answers the session, so an event loop can call it once a frame or once a
tick; a session with no open prompt is a no-op.

## `session-proxy-context`

Return the proxy context the focused buffer uses.

A buffer with no stored context answers a direct context, because that is the
route its engine is on: a caller never has to test for `#f` before naming
the route.  A session whose focused window does not show a buffer also answers a
direct context; there is no page whose route could be anything else.

## `session-registry`

Return the command registry `session` dispatches against.

The registry is a value the session owns: `M-x' reads
`command-registry-commands' and `command-registry-completions' from it,
`describe-command' describes what it holds, and a mode will add to it with
`define-command'.  It holds the core's own commands -- `open-url`,
`open`, `switch-buffer`, `history-search`, `bookmark-jump`,
`execute-extended-command`, `reload`, `stop`, `restart`,
`back`, `forward`, `visit-tree`, `zoom`, the five find
commands, `switch-engine`, `quit`, the tab commands,
`split-window-below`, `split-window-right` and `other-window` --
and nothing else.

## `session-show-prompt!`

Show BUFFER as the session's prompt and publish its snapshot.

BUFFER is an open prompt from `(anansi prompt)'; the session keeps at most
one, so showing another closes the one it replaces.  A closed prompt is refused
before the old one is touched.  A session with no `#:send' keeps the value and
sends nothing, which is what a headless test needs.

## `session-split-buffer`

Return what a split gives the new pane in `session`: `same' or `independent'.

`same` is Emacs's `C-x 2`: both panes show the focused pane's buffer.
`independent` gives the new pane a fresh clone of that buffer, so the two
panes navigate on their own.  It is the config row of the same name, and a
reload writes it.

## `session-start-job!`

Ask the host to start a job of `kind`, and return the job it minted.

`arguments` is an alist of string names to string values, which the host's kind
table decides about: `crawl` takes a URL, `import-history` a file, and a kind with
no argument is given none.  `seconds` and `urls` are the budget the host
enforces; a job that passed either is stopped by the host and reported as `budget`.

The request answers the job's id, which is put in the registry before this returns,
so the `job.progress` that may arrive immediately afterwards finds a job to describe.
A host that refuses the request is reported as its own failure and no job is
recorded: an id nobody minted would be a row nothing could ever end.

## `session-submit-prompt!`

Run a row of SESSION's open prompt, close it, and return the action's results.

With no ROW-ID, a mark makes the prompt's own `prompt-run!' run every marked row;
with no mark it runs the selected one.  A ROW-ID runs exactly that row, whatever
is marked, because a pointer click names the row it chose and its id survives a
refresh that moves it.  A session with no open prompt refuses by name.  The prompt
is closed only after the action returns, so an action that navigates and then
throws leaves the prompt open for the person to retry rather than swallowing the
failure.

## `session-ui-presets`

Return `session`'s UI-preset registry.

A session owns it as it owns the mode registry: the shipped presets start in
it, a mode file may add one, and a test builds a session with exactly the presets
it defined.

## `session-window`

Return the focused window of `session`'s active tab.

A session always has a window: it starts with one frame holding one window showing
the start buffer, and a split adds panes to that frame rather than replacing it.
So the answer is never `#f` for a session `make-session' built, and this is
the pane `open-url' points at and the pane a command applies to, because it is the
focused one.

```
(window-buffer (session-window session))
=> #<buffer b1>
```

## `session-workspace`

Return the tab forest `session` owns, a workspace value.

A workspace holds the tabs in strip order, the active tab, the next id and the
strip's revision; `session-frame' is its active tab's frame.  A mode reads the
forest with `workspace-tabs', `workspace-strip' and the tab accessors rather than
reaching into this module's state, which is why the workspace itself is the value
that leaves through here.

## `session?`

Return `#t` when `value` is a session.

A session is what `make-session` returns and what every procedure in this
module takes; nothing else in the core is one.

## `set-accent-color`

Read a CSS colour in a prompt and use it as the chrome's accent.

This is the `set-accent-color` command.  The text typed in the prompt is the
CSS colour the `accent-color` row sets; an empty line restores the built-in
accent.  The accent reaches the faces at once, so the URL and the other accent
faces change without a reload.

## `set-blur`

Set the frosted glass blur radius in pixels, from 0 through 64.

This is the `set-blur` command.  It takes a whole number in the range the
`blur` row accepts and refuses anything else by name with the row's bounds.
The blur is applied at once and shows on the chrome's surfaces while frosted
glass is on.

## `set-buffer-variable!`

Set `buffer`'s variable `name` to `value` and return `buffer`.

This is the one-variable writer a mode uses for its per-buffer state (M3-08):
the entry is replaced in place and the order of the other variables is kept, so
two modes setting one variable cannot reorder a third's.  The whole-list writer,
`set-buffer-variables!', is what the session uses for the state it owns -- the
zoom, the search -- where replacing the list is the honest shape.

## `set-chrome-opacity`

Set the chrome's translucency as a percentage, from 20 through 100.

This is the `set-chrome-opacity` command.  It takes a whole number in the
range the `chrome-opacity` row accepts and refuses anything else by name
with the row's bounds.  The alpha is applied at once and shows on the chrome's
surfaces while frosted glass is on.

## `set-frame-size!`

Make `frame` `width` by `height` pixels and return it.

Both are positive whole numbers.  The layout is not stored: `frame-layout'
recomputes it from the new size every time it is asked, which is why a resize can
never leave a stale rectangle behind.

## `set-theme`

Choose the chrome's theme from light, dark and system.

This is the `set-theme` command.  It opens a prompt listing the three theme
rows with the one in force marked `current`; choosing one applies its
stylesheet at once, and `system` leaves the choice to the window.

## `set-ui-scale`

Set the chrome's UI scale as a percentage, from 50 through 300.

This is the `set-ui-scale` command.  It takes a whole number in the range
the `ui-scale` row accepts and refuses anything else by name with the row's
bounds.  The faces are republished at once, so the tab strip, the mode line, the
prompt and every chrome face grow or shrink without a reload; the page's own
size is the separate `zoom` command.

## `set-window-view!`

Set the engine view handle of `window` to `view` and return the window.

`view` is what a successful `view.create` answered with, or `#f` to
say the pane has no view again -- an engine crash, an unloaded tab (the tabs).
It is a non-empty handle or `#f`, never an empty string, for the reason
`make-window' gives.

This writes the pane and not the buffer it shows: the buffer is content and keeps
its own state, and the view is what draws that content in this one rectangle.

## `show-input-prompt!`

Show a single-line prompt titled `title`, and run `action` on Return.

`action` is called as `(ACTION session text)` when the person presses
Return, with the prompt still open so a refusal can leave the text where it was.
The prompt has no rows and no source: what is typed is the line, not a filter, and
`session-prompt-input!' edits it through the same `prompt' event the host already
sends.  Answers the prompt it opened.

## `show-start-page`

Show the start page in the focused window and return its buffer.

This is what a browser does before the first URL: the session already holds the
start buffer and its SXML document, and this procedure asks the host for the
pane's view, places and focuses it, and sends `view.command` `navigate`
with the data URL `start-page-url' built.  The buffer's readable URL stays
`anansi:start`, so the mode line and the visit tree name a place a
person recognises.

A core with no `#:send` refuses before it creates a view, the same way
`open-url' does: a view nobody can place is a request that bought nothing.

## `sitemap`

Read the focused site's sitemap as a job and offer the pages it lists.

This is the `sitemap` command.  It starts the host's `crawl` job with the focused
buffer's address, the outline file `(anansi outline-file)` derives for that site,
and `sitemap-first`, so the child reads robots.txt and the site's sitemaps
without fetching a page and falls back to a bounded crawl when the site publishes
none.  The job's id and its outline path are recorded, and when the job ends the
pages the outline lists open as one prompt titled `Pages (sitemap)` or
`Pages (crawl)`; choosing a row is an ordinary `open-url`.

A page that is not on the web refuses by name before any job is started, because
a sitemap is a thing a *site* publishes, and an outline with no page says so
instead of opening an empty prompt.

```
(sitemap session)
```

## `split-window-below`

Split the focused pane, showing its buffer below it.

This is `C-x 2' (the object model, M1-01).  The focused window keeps its place at the
top and stays focused; the new pane below it shows the same buffer, and the two
`view.show' events are what makes both engines resize.  The new window is
returned.

## `split-window-right`

Split the focused pane, showing its buffer to its right.

This is `C-x 3`, the horizontal twin of `split-window-below': the focused window
keeps the left half and stays focused, and the new pane shows the same buffer
beside it.  The new window is returned.

## `stop`

Stop the load in the focused window, if one is running.

This is the `stop` command.  It sends `view.command` `stop` for
every pane showing the buffer; the engine cancels the load it is already running
and ends it with a terminal `failed`, which is its word for a load that did
not finish.  That failure is the end of a request the user made, not a page
error: the core keeps what the engine painted, records that the load ended, and
does not show the error page.  The command sends no URL and keeps the buffer's
URL and title, and the browser's history remains the visit tree (M1-08), not the
engine's own back/forward list.

Stopping a view that is not loading is not an error -- there is simply nothing to
cancel -- but a window with no buffer or no view says so by name, because there is
no engine view to address the command to.  The buffer is returned, as
`open-url` and `reload` return theirs.

## `strip-row-active?`

Return `#t` when `row` is the tab or collapsed group that is current.

## `strip-row-collapsed?`

Return `#t` when `row`'s children are collapsed.

## `strip-row-color`

Return `row`'s group colour name, or the empty string outside a group.

## `strip-row-depth`

Return how far `row` is nested under a parent, 0 for a root.

## `strip-row-group-color`

Return the colour name of `row`'s group, or the empty string.

## `strip-row-group-id`

Return the id of `row`'s group (its own id for a group row), or `#f`.

## `strip-row-group-name`

Return the name of `row`'s group, or the empty string outside a group.

## `strip-row-has-children?`

Return `#t` when `row` has at least one child node.

## `strip-row-kind`

Return `tab` or `group`, the kind of node `row` draws.

## `strip-row-lifecycle`

Return `row`'s tab lifecycle: `live`, `unloaded` or
`crashed`; a group row is `live`.

## `strip-row-pinned?`

Return `#t` when the tab `row` draws is pinned.

## `strip-row-tab-id`

Return the id of the tab or group `row` draws.

Tab rows and group rows share one id space; the kind accessor says which one a
row is.

## `strip-row-title`

Return the title `row` draws: the tab's title or the group's name.

## `strip-row?`

Return `#t` when `value` is a strip row.

## `switch-buffer`

Switch the focused window to a buffer the session already has.

This is the `switch-buffer` command.  Its prompt lists every buffer any tab
shows; choosing one activates that buffer's tab when needed and focuses the pane
that already shows it, without navigating or reloading the page.

## `switch-buffer-here`

Point the focused window at a buffer the session already has.

This is the `switch-buffer-here` command.  Its prompt lists every buffer any
tab shows, and choosing one points the *focused* window at it: the buffer is
shown here, without activating the tab or moving focus to another pane that
already shows it.  It is how a split's panes are combined with any buffer the
session holds; `switch-buffer' instead goes to the pane that already shows one.
A buffer on another engine gets a view of its own for this pane, and the pane is
navigated to the page the buffer is on.

## `switch-engine`

Recreate the focused buffer's views on `engine`, and return its buffer.

This is the `switch-engine` command (M1-05).  The buffer is the same buffer
-- same id, URL, title, load state, page and variables -- and only two things
change: its engine slot, and the view handle in every pane that shows it.  Modes
and history are the two other things the milestone asks to keep; they live in the
buffer's variables and in its cursor into the visit tree, so this command writes
neither.

A view belongs to a pane, so every pane showing the buffer gets a new view from
the new engine.  The whole switch is prepared before it is committed: every new
view is created, placed, focused and navigated to `buffer-address' (with the
buffer's zoom, through `navigate-view!') while the panes still hold their old
views and the buffer still names the old engine.  Only after all of that has
succeeded do the pane handles and the buffer's engine change; then the old views
are destroyed.  A host that refuses any part of the preparation -- a
"capability-missing" answer, or a malformed handle -- leaves every pane showing
exactly the view it had, and the buffer still naming the engine it was using;
the new views are destroyed and the refusal is raised as a `command-error'
carrying the host's sentence and reason, because it is a refusal of *this
command* and not a dead host.  A transport failure that is not a refusal rolls
the same state back and propagates as the transport's `ipc-error', because a
host that stopped answering ends the session.

Switching to the engine the buffer already uses is a no-op and sends nothing:
recreating identical views would flicker the page to say nothing changed.

A core with no `#:send` refuses before it creates a view, because it could
not place or focus the new ones.  A failure after the commit -- destroying an
old view, say -- is not undone: the switch has happened, so it propagates as
the transport failure it is and ends the session.

## `tab-activate`

Make the tab ID active, revealing a hidden branch and resuming an unloaded tab.

This is the `tab-activate` command, the precise half of `tab-switch`:
a client or a mode that already knows which tab it wants names it by id instead
of choosing from a prompt.  ID is a tab's whole number or its decimal text, and
an id the workspace does not hold is refused by name.

## `tab-buffer`

Return the buffer shown by `tab`'s focused window, or `#f`.

The tab's title, load state and address are its focused buffer's, which is the
pane a person is reading and the one the strip names.  A tab built before its
first page answers `#f` rather than inventing a buffer.

## `tab-close`

Close the active tab's branch and return the tab that becomes active.

This is the `tab-close` command.  Closing takes the active tab and every
descendant it has -- children and descendants inside groups -- and pushes the
whole branch onto the reopen stack, where `tab-reopen` brings it back.  A
branch holding every tab in the workspace is refused, because a workspace with
no layout has nowhere to put a page.  When the configuration row
`tab-close-subtree-confirm` is on and the branch has descendants, this
opens a small prompt first and closes only when the person chooses Close; a leaf
tab closes at once.  The survivor is shown before the closing views are
destroyed, so a host refusal leaves the branch active and intact; a failure
during cleanup is reported without undoing the committed close.

## `tab-collapsed?`

Return `#t` when `tab`'s children are hidden in the strip.

## `tab-frame`

Return the frame `tab` shows, the split tree the tab owns.

## `tab-group`

Put the active tab in a new named group and return the group's prompt.

This is the `tab-group` command: it asks for a group name on a one-line
prompt, then wraps the active tab in a new group at the tab's place among its
siblings.  The group takes the next colour from the fixed palette (blue, green,
purple, orange, red, teal, yellow, pink) and owns no frame or view, so grouping
never reloads the page.  A pinned root tab stays outside groups and is refused
by name.  A blank name is refused and the prompt stays open for another try.
Return the prompt it opened.

## `tab-group-collapsed?`

Return `#t` when `group`'s children are hidden in the strip.

## `tab-group-color`

Return `group`'s colour name from the core's fixed palette.

## `tab-group-id`

Return `group`'s id, the same id space as the tabs' ids.

## `tab-group-name`

Return `group`'s human-readable name.

## `tab-group-parent`

Return the id of the node `group` hangs from, or `#f` for a root.

## `tab-group-rename`

Rename the group around the active tab and return the prompt.

This is the `tab-group-rename` command: the target is the nearest group
that contains the active tab.  It asks for a new name on a one-line prompt and
keeps the group's colour, children and collapse state; a blank name is refused
and the prompt stays open.  A tab outside every group is refused by name.
Return the prompt it opened.

## `tab-group?`

Return `#t` when `value` is a tab group.

## `tab-id`

Return `tab`'s id, the core's positive whole number for the tab.

## `tab-lifecycle`

Return `tab`'s lifecycle: `live`, `unloaded` or `crashed`.

## `tab-load-state`

Return the load state of `tab`'s focused buffer.

It is a buffer's state, read through the tab; a tab with no buffer answers
`unloaded`, the same state a buffer nobody navigated has.

## `tab-move`

Move the active tab OFFSET places among its siblings and return it.

This is `tab-move` (M1-09's v0 of it): the argument is a whole number,
negative for earlier and positive for later, and the move stops at either end.
A tab's children move with it, so a branch stays a branch; re-parenting and the
prompt-driven move are M2-08's.  Moving a pinned root does not unpin it.

## `tab-name`

Return the name set by `tab-rename`, or `#f` when the page names it.

## `tab-new`

Open URL in a new tab, as a child of the active tab by policy.

This is the `tab-new` command (the tabs).  The session's
`open-new-tab-policy` decides the parent: `child` (the default) makes
the new tab a child of the active one, `sibling` puts it beside it, and
`window` is refused because v0 has one window.  The new tab becomes active
and the tab it left keeps its split tree, its views and their scroll anchors,
which is what a tab switch must never destroy.  The tab is returned.

## `tab-next`

Make the next tab in strip order active and return it.

Strip order is `workspace-tabs': a root, its children, then the next root, with
a pinned root first.  The last tab wraps to the first.  A workspace with one tab
answers that tab and sends nothing; the switch itself keeps every hidden tab's
layout and view alive.

## `tab-parent`

Return the id of the node `tab` hangs from, or `#f` for a root.

The parent is another tab, a group or `#f`; a moved tab reports its new
parent immediately.

## `tab-pin`

Pin or unpin the active tab and return it.

A pinned root stays at the front of the strip, outside groups (the tabs); its
frame, view and children do not move.  A child cannot be pinned in v0, because
being outside groups has no meaning until groups exist (M2-10) and reparenting it
would rewrite where the page came from.

## `tab-pinned?`

Return `#t` when `tab` is pinned to the front of the strip.

## `tab-previous`

Make the previous tab in strip order active and return it, wrapping.

## `tab-rename`

Give the active tab a custom name and return the prompt.

This is the `tab-rename` command: it asks for a name on a one-line prompt
and sets it on the active tab's row instead of the page's own title.  The
buffer and its page title are not touched, and the tab's row falls back to the
page title when the name is cleared with an empty answer.  Return the prompt
it opened.

## `tab-reopen`

Reopen the branch `tab-close' closed most recently and make it active.

This is the `tab-reopen` command: closing is undoable because `tab-close'
pushes the closed branch -- every tab and group in it, with addresses, names,
colours, pins, collapse flags and internal parents -- onto the session's reopen
stack (twenty branches deep).  This command pops the newest branch and builds
it again with fresh buffers, groups and frames, loading only the branch's active
tab at once; the other tabs come back unloaded and load when they are first
activated, the same rule a session restore uses.  Groups come back with their
names, colours and collapse state; custom tab names, pins and collapse flags
come back too.  When a close also removed an emptied group around the closed
branch, that group is part of the reopened branch.  The branch returns under
the tab or group it hung from, or at the top level when that parent has since
closed; it returns before the sibling that followed it when that sibling is
still a child of the same parent, and otherwise at the end of the parent's
children.  The tab that was active in the branch becomes active again.  A
session whose reopen stack is empty -- nothing was closed, or every closed
branch was reopened -- refuses by name rather than opening the start page.

## `tab-reparent`

Choose a new parent for the active tab and return the prompt.

This is the `tab-reparent` command, the keyboard equal of dragging a tab
onto another tab or group.  It opens a prompt listing the top level and every
tab and group except the active tab's own branch; choosing a row moves the
active tab's whole branch under that node (or to the top level), with its frame,
views and children intact and nothing reloaded.  A pinned root cannot move under
a node and is refused by name; moving into its own descendant is not offered and
would be refused too.  Sibling reordering stays on `tab-move`.

## `tab-switch`

Choose a tab from the whole tree and make it active.

This is the `tab-switch` command: it opens a prompt listing every tab in
tree order, including tabs hidden under a collapsed parent or group, with the
tab's title and where it sits in the tree.  Choosing a row is an ordinary tab
activation: a tab inside a collapsed branch reveals its ancestors so its row
appears in the strip, an unloaded tab resumes, and every other tab keeps its
frame, views and cursor.  Return the prompt it opened.

## `tab-title`

Return the title `tab` shows in the strip.

A custom name set by `tab-rename' wins while it is set.  Otherwise the focused
buffer's title is used when the page reported one, its URL when it has an
address but no title yet, and `"New tab"` when it has neither.  The title
is read from the buffer every time and never copied: the tab cannot disagree with
the page it is showing.

## `tab-toggle-collapse`

Collapse or expand the active tab's branch (or its group) and return the node.

This is the `tab-toggle-collapse` command.  When the active tab has
descendants of its own, the command toggles that tab node: a collapsed tab hides
its descendants from the strip and from `tab-next`/`tab-previous`, and
expanding shows them again.  When the active tab is a leaf inside a group, it
toggles the nearest group instead, so a keyboard can fold a group without a
mouse click on the group's row.  The subtree itself is untouched and nothing is
reloaded.

## `tab-unload`

Unload the active tab, releasing its engine views and returning the tab.

This is the `tab-unload` command (M1-10).  The tab is not closed: its frame,
split tree, windows, buffers, URLs, visit cursors and variables stay in the
workspace, and its views stay named by the panes.  What goes is each view's
engine surface: the core sends `view.suspend`, the host destroys the engine
browser and backend attachment but keeps the handle, and the tab is marked
`unloaded`.  The survivor rule is the close rule without close's parent
refusal: the tab before it in strip order becomes active, and the next tab takes
over when the unloaded tab was first.  Activation then sends `view.resume`
for each existing handle and navigates it to `buffer-address`, so an unloaded
ordinary page comes back at the same URL under the same view and an internal page
comes back as the same crash, error or start document.  Each window keeps its
scroll anchor in the core; the rebuilt engine starts at its default until the
protocol has a scroll command, and the kept anchor is what a later restore can
use.

A pinned tab is refused by name: the idle policy must never evict one, and a
manual command that did would make the pin a promise it cannot keep.  The last
tab is refused too, because there is no tab to switch to and a workspace with no
live layout has nowhere to put the window.  Unloading an already unloaded tab is
a no-op and sends nothing.

Once the switch commits, a suspend or publication refusal is reported but does
not undo the unload: the tab is already marked unloaded, and a later activation
resumes every handle idempotently.  The remaining views are still suspended even
when one refusal is reported, which is the same post-commit cleanup rule as
`tab-close`.

## `tab?`

Return `#t` when `value` is a tab.

## `toggle-frosted-glass`

Turn the chrome's frosted glass on or off, whichever it is not.

This is the `toggle-frosted-glass` command: one command for the switch, so
a person does not have to remember whether the glass is on to put it the other
way.  It runs the enable or the disable command for the value in force, so the
sentence in the echo area says which shape the command just chose.

## `toggle-which-key`

Show the which-key panel, or hide it if it is showing.

This is the `toggle-which-key` command: it flips the `which-key` row
and republishes the compiled keymap, which is where the setting travels to the
host.  The row is the toggle the configuration names, so the choice lasts until
the next reload or UI preset.

## `ui-preset`

Choose a UI preset -- Emacs-shaped, Chrome-shaped, modal or a mode's own -- and apply it now.

This is the `ui-preset' command.  It opens one prompt listing the presets the
session has, each with the rows it would set, the one in force marked
`current` and last, and a preview of what the preset is for.  Choosing one
applies its settings at once: the keys, the interface, the tab strip, which-key
and the glass change without a restart and without editing the configuration, and
everything the session holds stays where it was.  The preset's rows win over the
settings in force until the next reload or preset, so choosing another one is all
it takes to switch back.

```
(ui-preset session)
```

## `ui-preset-apply!`

Apply the UI preset `name` to `session` now and return the preset.

This is what the `ui-preset' command runs.  The preset's rows are overlaid on the
settings in force -- here the preset wins, because choosing it is the
instruction -- and the keymap, the faces, the layout and the policy are rebuilt
and published the way a reload publishes them.  Everything else the session holds
-- its buffers, tabs, visit tree and an open prompt -- stays, and the settings
stay until the next reload or preset, which is what makes the switch reversible.
A name the session has no preset for is refused by name.

## `ui-preset-documentation`

Return `preset`'s documentation, as the sentence a person reads.

## `ui-preset-list`

Return every preset in `registry`, in definition order.

## `ui-preset-name`

Return `preset`'s name, as the symbol a person types after `ui-preset'.

## `ui-preset-names`

Return the names of the presets in `registry`, in definition order.

## `ui-preset-ref`

Return the preset called `name` in `registry`, or `#f`.

## `ui-preset-rows`

Return the `(setting . value)` rows `preset` sets, in written order.

## `url-origin`

Return the origin of `value`, or `#f` when it is not an http(s) URL.

The origin is `scheme://host[:port]`: the scheme and host are lower-cased,
an explicit default port is dropped, and the path, query, fragment and user
information are not part of it.  An origin is what a permission decision and a
certificate exception are keyed by, so two pages of one site share one answer.

```
(url-origin `https://Example.COM:443/a?q=1`)
=> `https://example.com`
```

## `visit-tree`

Render the focused buffer's visit tree as chrome rows.

This is the `C-x h` command.  The rows are `history-chrome''s: the path back
to the root, then the branch point's subtree with the buffer's visit marked, one
visit per row and a title or URL per visit.  They are left in the session's echo
area and returned, so a caller can read what it rendered; the program prints and
clears the echo after the command, and the host's chrome tree that draws arbitrary
rows is the policy bundle's (M3-06).

A buffer that has not navigated has no visit to draw and refuses by name.

## `windmove-down`

Move focus to the nearest pane below the focused pane and return it.

This is the `windmove-down` command, what Shift-Down runs in the emacs
scheme.  The move is directional and does not wrap.

## `windmove-left`

Move focus to the nearest pane left of the focused pane and return it.

This is the `windmove-left` command, what Shift-Left runs in the emacs
scheme.  The move is directional and nearest by rectangle, and it does not wrap:
with no pane to the left, focus stays where it is and the focused pane is
returned.

## `windmove-right`

Move focus to the nearest pane right of the focused pane and return it.

This is the `windmove-right` command, what Shift-Right runs in the emacs
scheme.  The move is directional and does not wrap.

## `windmove-up`

Move focus to the nearest pane above the focused pane and return it.

This is the `windmove-up` command, what Shift-Up runs in the emacs scheme.
The move is directional and does not wrap.

## `window-buffer`

Return the buffer `window` shows, or `#f` when it shows none.

One buffer may be shown in more than one window (the tabs), so this is a
reference to the buffer itself and not a copy: closing the window leaves the
buffer alone, and the buffer lives until its last window closes.

## `window-focus?`

Return `#t` when `window` is the focused window of its frame.

Focus is core state: the host forwards a keystroke on the fast path without
asking (invariant 3), and the core is what decides which pane a *command* applies
to.  A frame has exactly one focused window, and `C-x o' is the key that moves it.

## `window-scroll`

Return `window`'s scroll anchor, in whole CSS pixels.

`0` is the top of the page.  It is a position the core remembers so that a
layout change or a session restore can put the reading position back, and not a
live scroll offset: the wheel goes to the engine and never through here.

## `window-view`

Return the engine view handle that draws `window`, or `#f`.

`#f` means the host has not answered `view.create` for this pane yet.
The handle belongs to the pane and not to the buffer it shows: a buffer may be
shown in more than one window (the tabs) and each pane needs a view of its own,
so two windows on one buffer hold two different handles, and a window that is
pointed at another buffer needs a view for that one.

The handle is opaque: the core stores it and repeats it in every message about
that view, and never interprets it.  A view the host loses in an engine crash is
replaced without the pane or its buffer noticing (the failure model).

## `window?`

Return `#t` when `value` is a window.

A window is what `make-window` returns and what a frame arranges; nothing
else in the core is one.  This is the predicate to write before reading a value a
caller handed over.

## `workspace-active-tab`

Return the tab `workspace` is showing.

The active tab is the one whose frame the session lays out and whose focused
buffer commands act on; it is never `#f` for a workspace `make-workspace'
built, because a workspace always has at least one tab.

## `workspace-group-count`

Return how many groups `workspace` holds.

## `workspace-groups`

Return every group of `workspace` in tree pre-order.

## `workspace-node-depth`

Return how many ancestors the node `node` has in `workspace`.

`node` is a tab or group record or its id; a root is 0, a tab inside a group
is 1, and a grandchild is 2.  An unknown node is refused by name.

## `workspace-strip`

Return `workspace`'s strip as a list of rows, top to bottom.

Each row is a `strip-row' carrying its kind (`tab` or `group`), its
id, the title (`tab-title' for a tab, the group's name for a group), whether it
is active, whether it is pinned, its depth, lifecycle, collapse flag, whether
it has children, colour and group facts.  A collapsed tab or group hides its
descendants.  Reading the strip changes nothing and bumps no revision.

## `workspace-strip-revision`

Return the number that orders `workspace`'s strip mutations.

It starts at 1 and moves on every add, activate, close, move, re-parent, pin,
rename, collapse and `workspace-touch!', and does not move when a reader asks
for the strip or when the active tab is activated again.  It is the ordering
number that travels with a snapshot; it is not a promise that a row changed,
because a report can touch a row and leave its text alone.  The publisher
compares the rows it would draw and sends nothing when they are equal.

## `workspace-tab`

Return the tab of `workspace` called `id`, or `#f`.

An id the workspace does not hold, or that names a group, is `#f`.

## `workspace-tab-count`

Return how many tabs `workspace` holds.

Every tab counts, including the children of a tab and the tabs inside a group;
groups are not tabs and are counted by `workspace-group-count'.

## `workspace-tab-depth`

Return how many ancestors the tab `tab` has in `workspace`.

`tab` is a tab record or its id, and a tab the workspace does not hold (or a
group id) is refused by name.  A root is 0 and a child inside a group is 1.

## `workspace-tab-of-buffer`

Return the first tab of `workspace` with a window showing `buffer`.

The title and load state of that buffer are what the tab's strip row draws, so
the session touches the tab when a page reports a new title.  A buffer in no
window of the workspace answers `#f`; one buffer shown in two tabs answers
the first in strip order, which is the one whose row is read first.

## `workspace-tabs`

Return every tab of `workspace` in tree pre-order, collapsed or not.

A pinned root comes before an unpinned root; siblings keep the order they were
opened in.  This is the whole forest (including hidden descendants of a
collapsed node), which is what the session walks for lifecycles; the strip uses
`workspace-strip' and `workspace-visible-tabs', which skip collapsed branches.

## `workspace-visible-tabs`

Return the tabs of `workspace` the strip draws, in strip order.

A collapsed tab or group hides its descendants, so only the tabs a person can
see are answered; `tab-next' and `tab-previous' walk this same list.

## `workspace?`

Return `#t` when `value` is a workspace.

## `write-privacy-file!`

Write `store` to `path` atomically and return `path`.

The file is mode 0600: it says which sites a person trusted and which
certificates they accepted, and another user has no business reading it.

## `zoom`

Zoom the focused window's buffer to `factor`, and return its buffer.

This is the `zoom` command.  `factor` is a positive number -- `1.0`
is the page's own size, `1.5` is 150%, `0.5` is half -- and the core
accepts 0.25 through 5.0.  A prompt answers with a string, so a numeric string is
accepted too; the command checks the range and refuses a factor outside it by
name rather than clamping a request nobody made.

The command sends `view.command` `zoom` with the factor as its
`factor` argument to every pane showing the buffer, then records the factor
in the buffer's variables; a split made later applies it to the new pane too.  It
does not touch the load state or the URL: zoom is how the page is drawn, not what
the page is.  A window with no page says so before it sends anything, and a view
the host has not created says so too, because there is no engine view to zoom.
# Names without a docstring

These names are exported and carry no docstring (record predicates,
accessors and a few macros the docs gate's rules do not require one
from).  They are listed so the reference is complete and the gap is
visible: `dokgen check' reports the same names.

- `face-themes`
- `proxy-kinds`
- `ui-preset?`
