# ADR-059 — Content rules are applied by the host after a load

- Status: accepted
- Date: 2026-12-13
- Milestone: M6-05 (the content path and the reading modes)

## Context

M6-05 asks for reader and small-web modes, and both are page changes rather than
request rules.  The policy bundle has carried a `content` section since M3-08:
each rule has a `kind` (`css` or `script`), text or a file URL, a `mode` name
and an optional `when` of `document-start` or `document-end`.

The core compiled the section -- dark and user CSS already produced rules -- but
the host decoded it and never applied it, so those modes did nothing on a real
page.

The engine contract is `Engine::evaluate(view, script)`.  It has no `inject_css`
or preload-script method, and adding one would change every adapter and the
conformance suite for a feature one adapter can already express.

CEF can run JavaScript only after the frame exists; a real document-start hook
needs a preload script or a document-created callback, which is a larger change
than this milestone.

Reader mode also has a product constraint: it must not blank a page that has no
article.  Replacing the DOM with an extracted article would make a refusal
indistinguishable from a successful read and would make disabling the mode
unable to restore the page.

## Decision

**The host applies content rules; the engine only evaluates.**  After a document
reaches `LoadChanged::Finished`, the host walks the bundle's content rules.

A `css` rule becomes a constructable `CSSStyleSheet`, kept by a stable id built
from the mode and the rule's position, and added to
`document.adoptedStyleSheets`; a `script` rule is wrapped in a function and
evaluated, because the engine's `evaluate` takes one expression.

A `url` rule's file is read at application time, not when the policy arrives, so
a sheet edited between two navigations takes effect on the next page.  The
`Engine` trait is unchanged.

**A sheet is adopted, not inserted.**  A `<style>` element obeys the page's
`style-src` policy, and a strict policy silently blocks it: the mode looks
broken and a reader's refusal sentence never appears.  A constructable sheet in
`adoptedStyleSheets` is allowed under the same policy.

The real check serves a page with `style-src 'none'`, proves an inserted
`<style>` is blocked, and then requires the adopted reader sheet to apply.

**A new bundle removes the old sheets first.**  When `policy.set` carries a
different content section, the host removes every `style[data-anansi-content]`
from each open, non-suspended view and applies the new rules.  This is what
makes a mode toggle act on an already-open page.

Script effects are not undone: the manual says that disabling a script mode
removes its sheet, not the DOM the script changed.

**`document-start` is refused by name before anything is applied.**  CEF cannot
inject before the document exists through `evaluate`, so a bundle containing a
document-start rule fails with `capability-missing` and `content` in the reason.

The refusal comes before the request rules are installed, so a refused bundle
leaves the engine as it was.  A `document-end` rule, or a rule with no `when`,
is applied after the load.

**A bad rule is skipped, not fatal to the page.**  A file that cannot be read is
reported on stderr with its mode and path and left out; the other rules still
apply.  One broken stylesheet must not leave a reader without its page.

**The core republishes when either section changes.**  `session-publish-policy!`
caches both the intercept and content rules, and the "only if changed" path
compares both.  Before this, a content-only mode toggle compiled a new bundle
that the host never received, so the page kept the old sheet.

**Reader mode refuses by state, not by replacement.**  Its script looks for an
`article`, `main` or `role="main"` element with at least 400 characters of
`innerText`, then sets `data-anansi-reader` to `on` or `refused` on the root.

The sheet is scoped by that attribute: `on` styles the article column and hides
navigation, `refused` shows a small fixed sentence.  A mutation observer runs
the same choice when the body changes, so an article a single-page app renders
after the load is read too.

Disabling the mode removes the sheet and the page is exactly as it was.
Small-web mode is one sheet with a 44rem measure and a serif; it does not look
for an article and hides nothing.

## Alternatives considered

- **Add `inject_css` and a preload API to `Engine`.**  It is the right long-term
  shape for document-start rules, but it changes the trait, every adapter and
  the conformance suite before a second adapter exists.

  M6-05 can be finished with `evaluate`; the preload API is a later task.
- **Replace the DOM with an extracted article.**  It is what some readers do,
  but a page with no article would become blank, and disabling the mode could
  not restore the original.

  The refusal state is visible and reversible.
- **Inject a `<style>` element.**  It is the obvious way to add a sheet, but a
  page with `style-src` refuses it without an error the host can see; every
  content mode would silently do nothing.

  A constructable sheet is local, inspectable through `adoptedStyleSheets`, and
  allowed under that policy.
- **Inject a data-URL stylesheet link instead of an adopted sheet.**  It would
  need a URL for every rule and a second request path; the adopted sheet is
  local and easy to remove.
- **Read `url` rules when the policy arrives.**  The policy can sit for a whole
  session; a sheet edited after it arrived would never apply.

  Reading at application time matches what a user stylesheet means.
- **Fail the whole policy on one unreadable file.**  A missing user stylesheet
  should not stop the blocklist or the reader.

  The failure is reported and the remaining rules apply.

## Consequences

- Dark, user CSS, reader and small-web now change a real page.  Before this they
  compiled rules the host ignored.
- A `document-start` rule is a named capability gap, not a silently late sheet.
  A mode that needs one must wait for the engine preload API; the manual says so.
- A page can flash its own design before the content applies, because injection
  happens at document-end.  Reader and small-web accept that in exchange for no
  trait change.

  The reader's observer then follows a page that renders later.
- A strict `style-src` policy does not disable the sheets, because they are
  adopted rather than inserted; a `script-src` policy is not the content path's
  concern, because `evaluate` does not load a script resource.
- The host reads a file named by the core.  It is the same trust boundary as the
  configuration the core already reads, and the host does not fetch a URL.
- The scripts are evaluated in the page's own world.  They see the page's DOM
  but no privileged binding, and a script that throws is a page-level failure,
  not a host failure.
- A future `inject_css`/preload API can move CSS to a first-class call and
  document-start rules to a real hook without changing the bundle format.
