# ADR-055 — A proxy context is the core's value and the engine's request context

- Status: accepted
- Date: 2026-12-12
- Milestone: M5-04 (proxy contexts), with M6-01

## Context

M5-04 asks for proxy and Tor contexts where the engine supports them, and an
honest capability error where it does not.  Three things must not be true when
it lands.  A proxy must not be a process-wide switch that sends every tab
through it.

The core must not claim a page went through Tor when the engine quietly kept its
default route.  And an engine that cannot give one view its own request context
must say so by name, not fail with a generic error or a silent no-op.

The layers are not symmetric.  The core owns policy: which page should use which
route, and what a person asked for.  The engine owns the request context: CEF,
WebKit and Servo each decide whether a view can have its own proxy settings and
when they take effect.

Tor is not a transport an engine implements; it is a SOCKS5 endpoint at a known
address, usually `127.0.0.1:9050`.

This tree has no Tor daemon, so a Chromium context can be checked against a
SOCKS5 stand-in but not against a real exit here. The decision has to make that
gap visible rather than paper over it.

## Decision

**The core owns a validated context value.**  `(anansi proxy)` defines a
`<proxy-context>` with a kind (`direct`, `http`, `https`, `socks5` or `tor`), a
bare host and a whole port from 1 to 65535. `direct` has no endpoint.

Tor defaults to `127.0.0.1:9050` and can name another endpoint without a second
kind.  The constructor refuses a host with a scheme, path or colon, an inexact
or out-of-range port, and an unknown kind, once, so no reader downstream has to
validate it again.

**The wire carries the transport, not the reason.**  `view.command proxy` takes
`kind`, `host` and `port`; a Tor context is sent as `socks5` with its endpoint.
An engine adapter therefore never learns what Tor is, and a future engine gets
the same three fields.

`direct` is the command that clears a context.

**The engine contract has a capability and a per-view call.**
`EngineCapability::Proxy` is the eleventh capability, and
`Engine::set_proxy(view, &ProxyConfig)` gives one view its route.

An engine that cannot do it returns `EngineError::Unsupported` naming `proxy`;
the host maps that to `capability-missing` with `proxy` as the reason, and the
core turns it into the command's own refusal.

An engine must not answer `Ok` and keep the default route: the person asking for
Tor would have no way to learn the page went out directly.

**The context belongs to the buffer and is applied before navigation.**  The
session stores it in the buffer's variables, sends it to every view showing the
buffer, and stores it only after every engine accepted.

A new view receives it before its first navigation, and `switch-engine` applies
it during preparation, so a refusal rolls the whole switch back.
`M-x proxy-tor`, `M-x proxy-direct` and `M-x proxy-state` are the commands; all
take no argument.

**The mock proves both answers; Chromium gives every view its own context.**
The scripted double accepts a context, records it, and can be built without the
capability to prove the refusal.  The conformance suite checks both answers.

The CEF adapter creates a `RequestContext` for each view, with that view's cache
directory, and passes it to `browser_host_create_browser_sync`, so the view's
proxy preference belongs to that context and not to the process.  `set_proxy`
sets CEF's `proxy` preference on that context before navigation.

A real Chromium test drives a view through a local SOCKS5 server that is the
only route to the page, and requires the page to arrive from it (M6-01).  The
adapter does not apply a process-wide proxy to make the command appear to work.

## Alternatives considered

- **Set Chromium's process-wide proxy.**  It would make every tab use the route,
  including tabs the person did not choose, and it would make the command look
  supported while breaking the per-page promise.

  A request context per view is the only shape that matches the model.
- **Put the proxy in the core's network stack.**  The core has no network stack;
  the engine loads pages.

  A core-side proxy would be a second browser.
- **Make Tor an engine kind.**  Tor is a route, not a renderer.

  An engine kind would multiply the adapter matrix and still need the same
  endpoint.
- **Declare `proxy` as `Negotiated` on Chromium.** Negotiated is not a yes, so
  the command would still refuse; the capability table would be less clear than
  a `No` with the reason and the task that closes it.
- **Verify the exit from the core.**  A core that opened a socket to check an
  exit would be a network client and would still not prove which connection the
  engine used.

  The check belongs to a release run with a real adapter and a known Tor
  circuit.

## Consequences

- Tor needs a daemon at the endpoint; anansi does not start or configure it.
- The Chromium context is proven through a local SOCKS5 stand-in, not a Tor
  exit: this machine has no Tor daemon, so `maak tor-exit` prints a named skip
  until one listens at `127.0.0.1:9050`. The manual and milestones say so.
- Request rules share the process, not the thread: CEF's resource request
  handler runs on its IO thread, so a thread-local set would be invisible where
  it is read.

  `Engine::set_intercept_rules` installs one process-wide set that the handler
  reads under a lock; the first matching rule wins.
- A proxy context is per buffer, not per session. A split and an engine switch
  keep it; a new tab starts direct unless a mode gives it a context.
- There is no PAC script, proxy authentication, bypass list or DNS-leak claim.
  A caller that needs one extends the context value and the wire together.
