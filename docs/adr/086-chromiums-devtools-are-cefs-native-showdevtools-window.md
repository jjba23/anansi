# ADR-086 — Chromium's DevTools are CEF's native ShowDevTools window

- Status: accepted
- Date: 2026-12-17
- Milestone: M6-01/the engine capability matrix (the devtools row for Chromium)
- Related: ADR-064 (the WebKit adapter and its inspector), ADR-081 (Chromium's accessibility tree from CEF's handler)

## Context

Chromium's the engine capability matrix devtools row was a named refusal from
M6-01 onward: `open_devtools` answered =capability-missing= with =devtools= as
the reason, and the probe checked that refusal.

The adapter is a windowless CEF view, but CEF already ships and owns the
DevTools front end and exposes it on the browser host.  Adding a DevTools
endpoint would be a new security surface; refusing the capability after the user
asked for Chrome DevTools support leaves the row honest but incomplete.

## Decision

**The adapter asks CEF to show its own DevTools window.**

The Chromium adapter declares the =Devtools= capability =yes= with evidence
naming =CefBrowserHost::ShowDevTools= and =HasDevTools=.  =open_devtools(view)=
gets the view's browser host, calls =CefBrowserHost::show_dev_tools(None, None,
None, None)=, and then pumps CEF's external message loop with
=cef::do_message_loop_work()=, sleeping briefly between pumps, until
=HasDevTools()= answers non-zero or a five-second bound expires.

The call returns success once DevTools exists and a named refusal when there is
no browser or the window does not appear.  No remote-debugging port or CDP
endpoint is opened: the DevTools window talks to the view's own browser inside
CEF.

**The existing command and contract do not change shape.**
=Engine::open_devtools= and =view.command devtools= keep their names and answer;
=M-x devtools= forwards the focused view's request as before.

The adapter's capability audit, the CLI's the engine capability matrix evidence
and the manual now say =yes= for Chromium.

The CEF probe requires the capability and opens DevTools after its accessibility
check; the host's =cef_capture= test sends =view.command devtools= through the
real host and requires the empty successful answer.

The demo film's last scene opens =M-x devtools= and captures the native DevTools
window resized to the film's frame.

## Alternatives considered

- **A CDP endpoint with =--remote-debugging-port=.**

  It would give a remote endpoint rather than an in-browser window, but opening
  a control channel on every browser is a security decision of its own, needs a
  port and lifecycle policy, and is not what =M-x devtools= means to a person
  using the browser.
- **A custom inspector rendered in the chrome.**  It would duplicate DevTools and
  push a large UI into the tree; CEF's own front end is the engine's DevTools.
- **Keep the named refusal.**  It is honest, but it is not support.

  CEF's browser-host API provides the operation directly, and the bounded wait
  proves the window appears instead of returning a silent success.
- **Wait asynchronously on a future.**  The engine contract's call is synchronous
  and the view call must return success or a refusal; the bounded pump loop is
  the smallest proof that the native window was created.

## Consequences

- =M-x devtools= works on Chromium: it opens a native DevTools window whose
  target is the focused page.  DevTools is a separate native window even for a
  windowless off-screen view, and the external message loop must be pumped for
  it to appear.
- The adapter's capability table reports devtools =yes= for Chromium; WebKit
  stays =yes= through =WebKitWebInspector=, and Servo keeps its named refusal.
- The CEF probe and =cef_capture= exercise real DevTools; the README demo GIF
  shows the window, and docs/architecture.md, docs/manual.md, docs/design.md
  and README.md no longer describe a Chromium DevTools refusal.
