# ADR-109 — auto-rules are the configuration's per-site modes

- Status: accepted
- Date: 2026-12-31
- Milestone: the extension path (Nyxt's per-site modes; after ADR-106 and v1.1.39)
- Related: ADR-103, ADR-106 (user modes load from the config directory), ADR-094
  (what a page's elements are read for)

## Context

A mode is a value attached to a buffer, and the configuration's `modes` row
enables the ones a person wants everywhere (ADR-106).  That covers the modes
whose answer never depends on the site: `adblock`, `blocklist`, `user-css`.

It does not cover the modes whose answer *is* the site.  Reader mode is for the
articles of one publication, not for every page; dark mode is for the sites that
never shipped a dark theme; zoom is for the one intranet whose fonts are too
small; small web is for the corners of the web a person wants quiet.  Today the
only answer is to press the toggle on each page, every time, which is the
settings-page habit this browser exists to refuse.

Nyxt had auto-rules in its 3.x line: a list of rules, each a URL test and the
modes to include or exclude, kept in an auto-rules file and applied when a
buffer's URL matched (`auto-rules.lisp` in the 3.12.0 source).  Nyxt 4 and 5
dropped it, so this is a feature anansi takes from a Nyxt release that no longer
has it.

Two shapes were possible for anansi.  A mode could compile its own matching
rules, as `adblock` compiles filter lists, and each mode would answer "does this
URL want me?" in its own way: eight answers, eight syntaxes, one thing nobody
could read at a glance.  Or the browser could own the question -- which modes
does this address ask for? -- with one syntax, one table and one place the
answer is written down.

## Options

1. **An auto-rules registry nobody owns: modes compile their own matching rules.**

   Rejected: every mode would invent a syntax (a host, a regex, a glob), a
   person could not see the whole policy in one place, and the `modes` row would
   still be the only row the reload applies.

2. **Auto-rules as a prompt-only table, with no configuration row.**

   Rejected: the rules a person keeps are exactly the ones that must survive a
   restart.  A rule that only lives in a session is a note; the configuration
   file is where this browser keeps policy.

3. **A configuration row plus commands, one pattern per mode.**

   Rejected: a site usually wants two modes together (reader and zoom), and two
   rules for one host would be listed twice as two things that are one.

4. **A configuration row (`auto-rules`, one `"PATTERN mode ..."` line each), the
   commands that edit the session's own rules, and one place that applies them.**

   The pattern is a host (which covers its subdomains) or an absolute URL prefix.
   The core reads the row at start-up and on a reload, and re-applies the rules
   when a page commits.

## Decision

**Option 4.**

**A rule is a pattern and the modes it enables.**  The pattern is either a host,
such as `example.com`, which matches that host and every subdomain of it, or an
absolute URL prefix, such as `https://example.com/docs`, which matches every page
whose address starts with it.  A row is one line: `"example.com reader dark"`.
Anything else -- a pattern with a path and no scheme, a row with no mode, a token
that cannot be a mode name -- is refused with a sentence that says what a good
row looks like.

**`(anansi auto-rule)` owns what a rule is; the session owns what a rule does.**
The new module parses a row, validates the pattern and the mode names, matches a
rule against a URL and answers the mode names a list of rules asks for at one
address.  It knows no session, no buffer and no registry, so a test reads every
refusal and every match with no browser and no display -- the split
`(anansi hint)` and `(anansi adblock)` already make.  The module stays internal:
what a user runs is a command, as ADR-094 settled for the hint vocabulary.

**The configuration row is `auto-rules`: a string list of `"PATTERN mode ..."`
rows.**  It is read once at start-up and again on every `reload-config`, the same
two moments the `modes` row is read.  A row that is not a rule, and a rule naming
a mode the core does not have, are rows in `*Messages*`; neither stops the
start-up, the reload or the other rows.

**A page that commits gets the modes its rules name, and loses the ones a rule
turned on that no rule wants any more.**  `apply-auto-rules!` is the one
procedure, and it runs when a `view.load-changed` event reports `finished` for an
ordinary page, when a reload changes the rules, and when a command edits them.
A rule is the person's instruction, so the modes it enables are granted their
capabilities rather than asked about (M7-06's R-3); a mode callback that fails is
a row in `*Messages*` and stops nothing else.

**The buffer remembers what a rule turned on.**  The mode names a rule enabled
live in the buffer's `auto-rule-modes` variable, and only those are ever
disabled.  A mode the person turned on by hand -- even one a rule also names --
is not recorded, so a page that no longer matches never takes the person's own
mode away.  A disable that fails keeps its name recorded, so the next page tries
again instead of forgetting a mode that is still on.

**Three commands, all reachable from `M-x` and none of them bound to a key.**

- `auto-rule-add` opens a one-row prompt that reads a rule as it is typed and
  previews what it would do; Return puts the rule in this session and re-arms
  every buffer at once.  A mode name the session lacks, and a pattern the
  configuration's row already rules, are refused by name.
- `auto-rule-delete` lists the rules in force with their modes and their source,
  removes one this session added and re-arms every buffer; a rule the
  configuration's row gave is refused with the file named, because a reload would
  put it back.
- `list-auto-rules` opens the `*Auto-rules*` report: every rule, its modes, where
  it came from and whether it matches the page in focus -- the answer to "why is
  reader mode on for this site?".

A rule a command adds lives until the session ends.  The `auto-rules` row is what
survives a restart, and the commands say so rather than pretending to write a
file the browser does not own.

## Alternatives

- **Matching by regular expression.**  Rejected for the first slice: a regexp is
  a second language in a row a person reads, and `example.com` covering its
  subdomains covers the common case with no syntax to learn.  A URL prefix is the
  escape hatch for a path, and it is one a person can write from the address bar.
- **A `prompt` argument kind for a rule, so `M-x auto-rule-add example.com reader`
  is one line.**  Rejected: the kinds (`url`, `number`, `engine`) are answers with
  a value check, and a rule is validated against the session's registry, which is
  not a question `(anansi command)` can ask.  The prompt is the command's own,
  as `hint` and `insert-char` are.
- **Applying rules on `view.url-changed` instead of on a finished load.**
  Rejected: `url-changed` also fires for redirects, for `about:blank` at the
  start of a navigation and for a page that never commits.  A rule that fired on
  those would enable a mode for a page the person never saw.
- **Recording the modes per tab rather than per buffer.**  Rejected: a buffer can
  be shown in two panes and moved between tabs; the modes a page has belong to
  the page.
- **Writing the rule back into `config.scm` from `auto-rule-add`.**  Rejected: the
  browser does not rewrite the person's configuration file.  A command that saved
  would be a second writer of a file whose text is the person's.

## Consequences

A person writes one row -- `("example.com reader")` -- and every article on that
host opens in reader mode, with the mode's own keys and rules applied, and a page
elsewhere loses it.  The `modes` row stays what it was: the modes for every page.

The session gained two fields (the rules a reload gave, the rules commands gave),
one buffer variable and one call in the load path, and the core gained a module
that needs no browser to test: `(veritas unit auto-rule)` reads every refusal,
every match and every command row headless.

What it costs is a second place a mode can be turned on, and a rule a command
added that a restart forgets.  Both are named: `list-auto-rules` shows which rule
came from where, and the delete prompt refuses a configuration rule with the file
named instead of removing it.
