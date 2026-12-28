# ADR-065 — the engine runs document-start preloads

- Status: accepted
- Date: 2026-12-15
- Milestone: M9 (continues the WebKit adapter's first gaps, 0.44.0)
- Related: ADR-059 (content rules are applied after a load), ADR-064 (the
  WebKit adapter is an in-process GTK view), ADR-058 (the engine's version is
  probed before it loads)

## Context

A mode can ask for a script to run in a page.  ADR-059 put every content rule
after the load: the host applies the bundle's content section once a document
finishes, a sheet becomes a constructable stylesheet in
`document.adoptedStyleSheets`, and a script is evaluated.

It also recorded why: neither adapter it was written for could inject before a
document starts, so a `document-start` rule was refused with
`capability-missing` and `content` in the reason before any part of the bundle
was applied.

That refusal is right for Chromium and was, for one release, right for WebKit
too.  It is also a blanket: the rule was refused because *no* engine in the tree
had the capability, and nothing in the engine contract let an engine say it
could.

A mode that has to make a change before a page's first inline script runs -- a
measurement shim, a `window` property the page's own bootstrap reads, an early
style decision -- had no path at all, and the reason a rule was refused named
the rule and not the engine.

Three facts press on that blanket.

- **An engine that can run a script before the document starts should be able to
  say so.**  Invariant 6 is that an engine advertises what it can do and the UI
  degrades explicitly.

  "No engine can" is not a capability answer; it is an absence of one, and it
  made the host's refusal a fact about the host rather than about the engine the
  host was driving.
- **WebKit has the mechanism.**

  `WebKitUserContentManager` takes `WebKitUserScript`s injected at
  `WebKitUserScriptInjectionTime::Start`, in every frame, before the document's
  own scripts, and `remove_all_scripts()` replaces the set.

  That is a document-start preload in the library the v0.43.0 adapter already
  holds open.
- **The host, not the engine, owns the policy.**

  A mode's content rule is Scheme's data and the host's to compile (invariant
  11).  Whatever the engine call is, the host has to say when it is made: at
  policy-set time, on a new view, and on a resumed one.

## Options

1. **Leave ADR-059's refusal in place.**  Chromium cannot inject before a
   document starts, so the rule stays refused for every engine and the WebKit
   adapter leaves the mechanism unused.

   It is honest, and it keeps one rule for both adapters -- but it makes the
   refusal a lie about WebKit, and it leaves a capability Chromium lacks
   permanently unrepresentable.
2. **Have the host emulate a document-start preload.**  Evaluate the script as
   early as it can after the load, or rewrite the document's HTML on the way in.

   The first is what `document-end` already is and does not run before the
   page's inline script; the second is the host parsing and rewriting HTML,
   which invariant 1 forbids and which would be a second implementation of the
   thing the engine does.
3. **A capability plus a defaulted trait method** (`EngineCapability::Preload`,
   `Engine::set_preload_scripts`).

   The contract says what the capability means, the trait carries the call, and
   the trait's default is the refusal, so an engine that has no path answers the
   truth without writing a line of code.
4. **A required method on every engine.**  Chromium would have to implement a
   call it cannot honor, which means a method body that always refuses -- a
   no-op with a name, which is exactly what the contract's refusals are meant to
   prevent.

## Decision

**Option 3.**

- **`EngineCapability::Preload`, report name `preload`.**  It joins the engine
  contract in `anansi-view` and means "the engine can run a script in a document
  before the document starts".

  The set is now fifteen: navigate, reload, stop, zoom, evaluate, **preload**,
  find, forwarded-input, frames, video, accessibility-tree, permissions,
  devtools, proxy, storage.

  The name is what a report, an error and a JSON field spell, and `preload` sits
  where it does in `EngineCapability::ALL` so a report's order is stable.
- **`Engine::set_preload_scripts(view, scripts)`, defaulted.**  It installs
  `scripts` to run in every document of `view` before the page's own scripts
  start, *replacing* any preload set installed for the view before.

  An empty slice removes the set, which is how a policy change that drops a
  `document-start` rule reaches a page that is already open.

  An engine that cannot do it refuses a non-empty slice with
  `EngineError::Unsupported` naming `Preload`; the default body is that refusal,
  so an adapter that does not override the method answers by name and not by
  silence.
- **The host checks the capability, not a blanket.**  `Browser::set_policy` no
  longer refuses every `document-start` content rule: it asks the engine whether
  it answers `Preload`.

  An engine that does not still gets the refusal ADR-059 described --
  `capability-missing` with `content` in the reason and the same sentence that
  says the rule must use `document-end` -- before any part of the bundle is
  applied.

  ADR-059 still stands for Chromium, and its sentence is unchanged on purpose: a
  user who saw it in v0.43.0 sees the same text.
- **The rules are compiled once, at policy-set time.**

  A `document-start` rule's file is read when the policy is set, not per
  document, and the resulting scripts are installed on every open view that is
  not suspended; they are installed again in `view.create` for a view that is
  new, and again on `view.resume` for a view that was suspended and comes back.

  A bundle that drops the rule sends an empty list, so the page's next load has
  no preload.

  `document-end` rules are untouched: they still run through `evaluate` after
  the load, and that path now skips a rule whose `when` is `document-start` --
  one rule, one path.
- **WebKit implements it with the view's `WebKitUserContentManager`.**

  `remove_all_scripts()` first, then one
  `UserScript::new(source, AllFrames, Start, ...)` per script, added to the
  manager.

  Replacing the set wholesale is what makes the empty list a clear rather than
  an accumulation.
- **The mock answers the capability and records the call.**

  The scripted double answers `Preload` `yes` in its default capability set, and
  `set_preload_scripts` records `Received::PreloadScripts { view, scripts }`, so
  the host's own tests can assert what it forwarded.

  A mock built with `anansi_engine_mock::without(EngineCapability::Preload)`
  answers the capability `no` and refuses the call, which is how the host's
  refusal test is written without a real engine.
- **The probe is the proof.**

  The WebKit probe sets a preload (`window.__anansiPreload = 'yes';`) and loads
  a page whose inline script sets
  `document.title = 'preload:' + String(window.__anansiPreload)`.  The check
  requires the title to be `preload:yes` -- a title the page could only produce
  if the preload ran first -- and then clears the set and requires the next load
  to report `preload:undefined`.

## Why the mock supports it and Chromium does not

The mock is the engine the host's unit tests drive, and it has no page and no
document, so "before the document starts" costs it nothing: it answers the
capability and records the call, and the host's forwarding is testable at all
because of that.

Without a mock that answers `yes`, the only engine that could exercise the
host's new path would be a real WebKitGTK, and the gate would need a browser to
test the host.

Chromium is the opposite case, and its `no` is a fact about the adapter and not
an opinion about CEF: the chromium adapter applies a content rule after the load
(ADR-059) and has no document-start path, so answering `yes` would be a claim
with no mechanism behind it.

It answers `Preload` `no`, the engine capability matrix stays `no`, and a
`document-start` rule on Chromium is refused with the reason it has had since
v0.43.0.  The mock saying yes is not the tree claiming Chromium can: they are
two adapters with two honest answers, and the capability exists so that the
difference can be said.

## Consequences

- **Fifteen capabilities, one new name.**  `EngineCapability::ALL`'s order is
  navigate, reload, stop, zoom, evaluate, preload, find, forwarded-input,
  frames, video, accessibility-tree, permissions, devtools, proxy, storage.

  An engine's capability report gains a `preload` field, and a caller can read
  it the way it reads the other fourteen.
- **the engine capability matrix's `evaluate script, preload scripts` row splits by engine.**
  WebKit's is `yes`, on the evidence of the probe's preload check; Chromium's
  stays `no`, with the reason it always gave.
- **A refusal is still a refusal.**  The host's behaviour for an engine without
  the capability is the sentence ADR-059 wrote, character for character, and the
  `capability-missing` reason is still `content`.

  Nothing about the refusal got softer; what changed is that it is now the
  engine's answer rather than the host's assumption.
- **The host reads a rule's file once.**  A preload is compiled at policy-set
  time and the compiled strings are what get installed on existing views, on new
  ones and on resumed ones.

  A file edited after the policy is set does not change the preload until the
  policy is set again, which is the rule the rest of the bundle already follows.
- **One rule, one path.**

  A `document-start` rule runs through `set_preload_scripts` and a
  `document-end` rule through `evaluate` after the load; neither path runs the
  other rule's rules, so a document is not given the same script twice.
- **The mock's default changed.**  A test that asserts the full capability set
  of the scripted double now sees `Preload` `yes`; a test that wants the refusal
  asks for it with `anansi_engine_mock::without(EngineCapability::Preload)`.

## What this does not decide

A preload path for Chromium (CEF has no document-start injection in this
adapter, and ADR-059's refusal is what Chromium keeps), preload *stylesheets*
(a `document-start` sheet would be the same capability with a different payload
and is not in this slice), per-frame or per-origin targeting of a preload (the
scripts go to all frames of the view), a preload for the macOS WKWebView adapter
(M10), and whether a preload may be cancelled or observed once it has run.
