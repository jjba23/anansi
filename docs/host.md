# anansi — The host (Rust) and the engine layer

*the host and the engine layer of the anansi spec*

> This is part of the anansi spec, whose entry point is [the README](../README.md).  The
> documentation map in the README says which chapter holds what; when the source
> names a chapter's heading -- "the IPC", "the object model" -- it means that
> chapter, wherever it now lives.

# The host (Rust)

## Modules

| Module | Owns | Must never |
| --- | --- | --- |
| `platform-*` | paths, clipboard, IME, notifications, menus, URL scheme, single instance, signing | leak OS types into the core |
| `view-native` | CEF child views, WebKitGTK widgets, WKWebView views, native input and focus; show/hide and release a tab's view | contain browser policy |
| `view-texture` | CEF OSR, Servo texture, WebView2 visual, GPU texture composition, released on unload | know about modes |
| `view-frame` | CDP screencast / screenshot stream (fallback and CI) | be the normal path |
| `chrome` (native, page, headless) | the declarative chrome state: mode lines, prompt, echo, hints, and the tab strip in all four layouts, rendered by whichever backend the build carries | draw page content, or decide which tab is current |
| `engines` | discover, launch, supervise, restart engines; capability probe | parse HTML |
| `engine-chromium-cef` | CEF lifecycle, OSR/native view, requests, downloads, permissions, devtools | leak CEF types upward |
| `engine-webkit` | WebKitGTK 6.0 adapter (M9, Linux): in-process view, snapshot frames, events, capability table, behind `webkit-runtime` | leak WebKit types upward, or hold a GTK main loop of its own |
| `engine-servo` | `libservo` 0.9 on a software rendering surface (M12, experimental, ADR-082): frames, events, evaluate, zoom, screenshot, behind `servo-runtime` | be a 1.0 dependency, or a release gate |
| `input` | pointer/key/wheel/IME routing, compiled keymap, mode-aware focus | call the core per frame |
| `ipc` | codec, versioning, request ids, timeouts, backpressure | eval untrusted payloads |
| `prompt-rank` | the fuzzy scorer crate (hittir port): internal and benchmarked, no wire method since ADR-098 | own a prompt's sources, actions or previews |
| `store` | the derived SQLite index: visit, bookmark and outline tables; migrations; rebuild from s-expression | be the truth, or expose SQL to the core |
| `jobs` | spawning and supervising `anansi crawl/check/import/fetch-list` children, progress, cancellation | fetch or render a page itself |
| `downloads` (`anansi-host` module) | the download table: the safe name and directory, the two events, and the opener `download.open`/`download.reveal` run | write the file (the engine does), or decide what a download means |
| `guile-safe` | audited libguile boundary (config tooling, tests, future embedding) | store `Scm` in a Rust struct |

## Concurrency

- `native` and `texture` backends use the platform event loop and GPU
  surface; they share host state and the command path.
- Engine control runs on per-engine async tasks; replies are normalised and
  forwarded to the core, and the view backend never awaits them.
- Storage runs on a blocking pool behind a channel.
- The IPC server is async; commands are validated then handled or forwarded.
- Every engine call has a timeout, a cancellation and a crash path.
- Only the visible tab of a frame is attached; hidden tabs are hidden by the
  host, and an unloaded tab has no engine surface at all.

  The idle policy (1800 seconds by default, `ANANSI_TAB_UNLOAD_IDLE`) and
  `tab-unload` send `view.suspend`, which destroys the backend attachment and
  drops the control handle; `view.resume` rebuilds it under the same view id.

  A hidden live tab keeps its engine until one of those releases it, which is
  what makes a tab switch instant and an idle tab cheap.
- WebKit runs in the host (ADR-064): WebKitGTK's view is a GTK 4 widget, so it
  lives on the host's main thread beside the current-thread tokio runtime, the
  default GLib context is pumped from the frame clock, and WebKit's own
  sandboxed web and network processes are the isolation.

  No helper process speaks a control socket today.  Servo runs behind its own
  crate boundary or helper process.

## What the host may not own

The host renders, transports, probes and schedules; it keeps no table of browser
policy (ADR-095).

A user-facing table or rule is written in Scheme, compiled by the core and
carried to the host as data -- the stylesheet as faces, the theme, the layout
and the strip's drawing constants as `chrome.layout`, the grammar and the
which-key panel's caps as the keymap snapshot, the intercept and content rules,
the download rule in the bundle's `downloads` section, the window's title beside
the mode line, the start, error and crash pages, and the search endpoints
(ADR-098).

A constant that stays in Rust is one of three things and says so where it is
defined:

- **the frame loop's own**: the input router and the compiled keymap it routes
  against (invariant 2), the frame clock that eases a wheel notch, the page
  surface, the two-pass input method's claimed chords;
- **a platform or engine fact**: GTK, CEF, WebKit and libservo, the monitors and
  the scale a display reports, the platform's opener, a download's safe file name
  and directory (ADR-099), the engine capability audits and the pinned CEF
  distribution;
- **a limit or a pre-bundle default**: the bounds a schema or a toolkit states,
  and the table a host uses while it has heard from no core
  (`EXECUTABLE_EXTENSIONS` in `anansi-host` is the worked example).

A change that needs a new piece of policy in Rust is a design conversation, not
a patch: either it is one of the three above and says so, or it is a contract
change with an ADR.

## IPC

The port contract a chrome window on another platform implements -- the window
state line, the window's own lines, the page surface and (for a port that
executes policy) the policy bundle -- is [the port contract](port-contract.md).

- Transport: private socket in the runtime directory (Unix domain socket, or
  named pipe/loopback on Windows), mode `0600`, and a handshake token of 32
  random bytes written as 64 lowercase hex characters.

  The socket itself is the platform crate's (M8-02): `anansi-ipc` binds and
  connects through `Platform::bind_local` and `Platform::connect_local_stream`
  and holds only the portable `LocalStream`, so the protocol crate names no OS
  type.

  The socket's mode keeps other users out and the token proves the process that
  connected is the one the launcher started; they are two independent gates on
  purpose.

  Peer-credential verification is the third gate and is **not** in v0: it is a
  per-OS syscall, so it lands with the platform crate that owns the socket
  (M0-04 declares the service and refuses it with a reason until then), and
  until it exists the mode and the token are what there is.
- Encoding: newline-delimited JSON for v0, debuggable with `socat`, one message
  per line and a line bounded to 1 MiB.

  One schema file, `protocol/schema.json` (JSON Schema 2020-12), is the single
  source of truth for every line that crosses the socket: its method table and
  event table are the closed lists a message may name, and the `anansi-ipc`
  crate mirrors them so the host can be written against names it cannot
  misspell.

  Both peers validate the **envelope** as they decode it; the per-method
  `params` tables are enforced by the conformance corpus and by the handler,
  because a shipping peer carries no schema validator.

  MessagePack or a shared-memory ring only if measurements demand it.
- Version handshake at connect: `hello` (protocol version, the sender's name and
  version, and the launcher's token) answered by `hello-ack` (the protocol
  version agreed to, and the engine adapter the host was asked to drive).

  The engine is how the core starts a buffer on the adapter that is really
  attached instead of guessing the default; it is optional, so a host with no
  engine still completes the handshake, and when present it must be one of
  `protocol/schema.json` `$defs.engine`, because a name outside that enum is a
  malformed handshake rather than an engine the core could record.

  The ack is a handshake, not a promise that the build has that adapter: a host
  with no Chromium still names the requested engine and reports the absence at
  the first `view.create`, which is the same refusal a build without the adapter
  has always given.

  The handshake is its own envelope rather than a request, because it happens
  before any request may be sent, and a refused handshake is not answered at
  all: there is no id to answer, so the socket is closed and the refusing side
  reports `unsupported-version` (or a bad token) locally.

  Unknown **fields** are ignored, unknown **methods** are errors; every message
  is size-bounded.
- Requests carry ids and may time out; a method that takes no parameters still
  carries `params`, an empty object, so a peer never has to read an absent field
  as "defaults".

  Events carry no id and are either coalescible (title, URL, load progress, a
  crash, a view's rectangle or focus) or reliable (download, permission,
  command), and an event's **direction** is part of its declaration: v0's event
  table holds the host -> core view events (`view.load-changed`,
  `view.title-changed`, `view.url-changed`, `view.crashed`), while the core ->
  host notifications (`tree.append`, `view.suspend`, `view.show`, `view.focus`)
  join the same table with the task that first sends them.

  A receiver refuses an event sent the wrong way instead of applying it
  backwards.
- The core can request a state snapshot at any time; after a reconnect the
  host asks for a state diff.
- Tree traffic is delta-first: the core sends `tree.append` nodes and the host
  applies them to the index; queries (`tree.subtree`, `tree.search`,
  `tree.siblings`) go the other way and are answered with vectors, never with
  one message per node.

  `tree.rebuild` is the only method that writes the index from a file.

  Prompt ranking is the core's: the prompt ranks over the rows its sources
  answer with `(anansi orderless)`, and a source larger than one line belongs to
  the host index (`tree.search`) rather than to a wire scorer.

  `prompt.rank` was retired from the protocol and the host's dispatch (ADR-098);
  the `anansi-prompt-rank` crate remains the host's internal, benchmarked scorer
  and is not a method.
- Jobs are started with `job.start` (kind, arguments, budget) and report
  coalescible `job.progress` events plus one reliable `job.finished`;
  `job.cancel` sends a signal and waits for the exit.

  The supervisor is `host/crates/jobs/` (M3-09): a reader thread per child, the
  newest report per tick, both budgets enforced (the clock from the host's
  instant, the URL count from what the child reports), and one of four statuses
  at the end -- `exited`, `failed`, `cancelled` or `budget` -- so only `failed`
  reads as a fault.

  The kind table lives in `anansi-host`'s `jobs` module and is the whole answer
  to what a job may be: a request carries a kind, never a command line, and an
  unknown kind is refused with `capability-missing` naming it.
- Downloads are host state and the host's own table (M4-09).

  The engine writes the file through its adapter's download handler, and the
  host chooses the safe name and the directory (ADR-099: the engine's
  destination callback is synchronous, so a core round trip in front of a
  streaming file would block it; the user-facing unsafe-extension rule is the
  core's in the bundle's `downloads` section), holds one row per download for
  the session, and sends one coalescible `download.progress` and one reliable
  `download.finished` for each.

  The row lives in the browser, not in the serving loop, because the engine's
  reports arrive on the same frame clock the view events do and a download
  outlives the page that started it.

  `download.cancel` asks the engine to stop a running file, `download.open` and
  `download.reveal` run the desktop's opener on it (or on its directory), and
  all three answer named refusals for an id this host does not hold, a download
  with no whole file, a file that is gone and a machine with no opener.  A row
  the core restored from its downloads file carries a `path` beside the
  `download` id: when the table does not hold that id (it was minted by an
  earlier host process), the host checks the path is a file and uses it, so a
  restored row can still be opened or revealed after a restart; an id the table
  holds always wins.

  A Chromium cancellation is applied on the engine's next download report,
  because CEF's cancel callback is valid only inside its own callback; the
  schema says so rather than implying otherwise.
- Tab visibility and the strip are host-visible but core-owned: `view.show` and
  `view.hide` move a tab's view between attached and hidden, and
  `view.suspend`/`view.resume` release and rebuild its engine surface without
  changing its view id.

  The host keeps the handle, rectangle and last page facts while suspended;
  suspend clears focus, and the core follows a resume with `view.focus` as it
  does for any activation.

  `view.command` and `view.show` answer `capability-missing` with reason
  `suspended` until the core resumes it.  Resuming a live view is a no-op, so a
  retry after a refused activation is safe.

  The core publishes the whole horizontal strip with `tab.strip` (revision, and
  a row per tab or group with id, title, active, pinned, depth, lifecycle, kind,
  collapsed, has-children, colour and group facts) only when a rendered row
  changes; the engine may ask for a tab with a `view.new-tab-request` event
  (`target`_blank=, popups), and the core decides where it lands
  (`open-new-tab-policy`).  Group rows draw a header; a collapsed row's
  descendants are absent from the snapshot, and the core uses the strip's
  existing surfaces rather than a second tree protocol.

  A secondary click is the host's: it consumes the press and release, so
  Chromium's own menu never opens, and sends `view.context-menu` with the
  click's point, the link under it and the page's selected text when they exist;
  the core opens its context menu for that page and puts the link and selection
  rows first.

  With the `context-menu` setting at `traditional` (the default) the core
  publishes the prompt with style `menu` and a frame anchor for the click point;
  the window draws that prompt as a popup at the anchor, reports mouse motion
  over its rows as `prompt.input` kind `hover`, and the core selects that row.

  With `emacs` the core publishes the ordinary bottom prompt and the window
  sends no hover input.

  The host refuses a menu prompt that has no anchor and an ordinary prompt that
  carries one, and answers hover input only for a menu prompt that names an open
  row; `M-x context-menu` is always the ordinary prompt.

  `tab-unload` and the idle policy both send `view.suspend`; activation sends
  `view.resume` for the handles the tab kept.

  A gesture on a tab-strip row is the host's: the window's rows hit-test it and
  the host sends `tab.click` with the core's node id and `activate` (a primary
  click), `close` (a middle click or close mark), `collapse` (a click on the
  collapse triangle) or `move` (a drag with `target` and `placement` `before`,
  `after` or `into`), so the mouse uses the tree rules the keyboard commands do.
  A null target on a move is the top-level end of the root run; the host checks
  that the row and any named target are still in the strip it last drew.  The
  strip's `+` button hits its own `new-tab` line:
  the window sends that line, `WindowInput::NewTab` makes the host send the
  existing `command` event with `command` `new-tab` and `sequence`
  `new-tab-button`, and the core runs its zero-argument `new-tab` toward the
  configured start page (ADR-104).

  The mouse's back and forward buttons are the visit tree's `back` and
  `forward`: the host consumes both halves and sends the same `command` event a
  bound chord does, so the page never sees a button it has no use for.

```
core -> host   {"hello":{"protocol":1,"name":"anansi-core","version":"0.5.0","token":"9f2a…"}}
host -> core   {"hello-ack":{"protocol":1,"engine":"chromium"}}
core -> host   {"id":41,"method":"view.create","params":{"buffer":"b7","engine":"chromium"}}
host -> core   {"id":41,"ok":true,"value":{"view":"v7"}}
host -> core   {"event":"view.load-changed","view":"v7","state":"finished","url":"..."}
host -> core   {"event":"view.crashed","view":"v7","reason":"the renderer process crashed (status 1)"}
core -> host   {"id":42,"method":"view.command","params":{"view":"v7","command":"evaluate","arguments":{"script":"document.title"}}}
core -> host   {"event":"tree.append","tree":"visit","nodes":[[13,12,"https://a","https://a","A",1769260331,"chromium",1]]}
core -> host   {"id":43,"method":"tree.search","params":{"tree":"visit","query":"lisp","limit":50}}
core -> host   {"id":45,"method":"view.command","params":{"view":"v7","command":"find","arguments":{"query":"lisp","forward":true,"matchCase":false,"regex":false}}}
host -> core   {"id":46,"ok":true,"value":{}}
host -> core   {"event":"view.find-changed","view":"v7","query":"lisp","matches":17,"active":3,"final":true}
core -> host   {"id":44,"method":"job.start","params":{"kind":"check-bookmarks","budget_s":600}}
host -> core   {"event":"job.progress","job":"j2","done":120,"total":480}
host -> core   {"id":44,"ok":true,"value":{"job":"j2","pid":8814}}
host -> core   {"event":"view.new-tab-request","view":"v7","url":"https://example.org/x","disposition":"foreground"}
host -> core   {"event":"view.context-menu","view":"v7","x":320,"y":180,"link":"https://example.org/a-link","selection":"selected words"}
host -> core   {"event":"tab.click","tab":2,"action":"activate"}
host -> core   {"event":"tab.click","tab":2,"action":"collapse"}
host -> core   {"event":"tab.click","tab":2,"action":"move","target":3,"placement":"into"}
core -> host   {"event":"view.suspend","view":"v3"}
core -> host   {"event":"view.show","view":"v9","rect":[0,48,1280,672]}
core -> host   {"event":"view.focus","view":"v9","focused":true}
core -> host   {"event":"tab.strip","revision":7,"tabs":[{"id":1,"title":"A","active":false,"pinned":true,"depth":0,"lifecycle":"live","kind":"tab","collapsed":false,"has-children":false,"color":"","group-id":null,"group-name":"","group-color":""},{"id":3,"title":"Work","active":false,"pinned":false,"depth":1,"lifecycle":"live","kind":"group","collapsed":true,"has-children":true,"color":"blue","group-id":3,"group-name":"Work","group-color":"blue"},{"id":2,"title":"B","active":true,"pinned":false,"depth":1,"lifecycle":"live","kind":"tab","collapsed":false,"has-children":false,"color":"blue","group-id":3,"group-name":"Work","group-color":"blue"}]}
host -> core   {"event":"download.progress","download":"d1","name":"report.pdf","path":"/home/joe/Downloads/report.pdf","url":"https://example.org/report.pdf","received":51380224,"total":104857600}
host -> core   {"event":"download.finished","download":"d1","status":"completed","path":"/home/joe/Downloads/report.pdf"}
core -> host   {"id":47,"method":"download.cancel","params":{"download":"d2"}}
host -> core   {"id":47,"ok":true,"value":{}}
host -> core   {"event":"download.finished","download":"d2","status":"cancelled","path":"/home/joe/Downloads/archive.tar.gz","reason":"the download was cancelled"}
core -> host   {"id":48,"method":"download.open","params":{"download":"d1"}}
host -> core   {"id":48,"ok":true,"value":{}}
```

The `view.suspend` line above is a release, not a close: the handle stays in the
core's frame and buffers, and the next activation sends `view.resume` with the
same id before navigating it back to its page.

A repeated suspend is a no-op, and a suspend of the active tab is something the
core does not send -- the idle policy skips the active tab and `tab-unload`
first makes the survivor active.

The engine named in `hello-ack` is the one `view.create` accepts, when the host
has its adapter.

A request naming another engine is answered `capability-missing`, with both
engines in the sentence and the requested one in the reason: the host owns the
adapter it attaches, but it never substitutes one silently, because the core
records the engine in the buffer and a buffer that names an engine which is not
rendering it is the silent approximation the engine capability matrix refuses.

A name outside the engine enum is `malformed` before any adapter is considered,
because it is not an engine this protocol can record at all.

Switching a buffer to an engine the running host does not drive is therefore a
named refusal that leaves the buffer and its views untouched (M1-05); a host
that gains a second adapter answers by switching.

Two shapes in that transcript are worth reading twice.

A command's own parameters travel under `arguments` -- `navigate` takes
`{"url"}`, `reload` and `stop` take `{}`, `zoom` takes `{"factor"}`, `scroll`
takes `{"deltaX","deltaY"}` in logical points, `evaluate` takes `{"script"}`,
`find` takes `{"query","forward","matchCase","regex"}` -- so that each command
is validated against its own schema instead of against a bag of fields, and a
command that grows an argument does not grow the envelope.

And `view.load-changed` carries `state` (`started`, `finished` or `failed`) plus
the URL, with the engine's own reason in an optional `error` when it failed: an
engine that fails without saying why still failed, and inventing a reason would
be worse than reporting none.

A `view.crashed` is not a load state: it says the renderer ended and carries the
engine's optional sentence about how.

The view handle stays valid -- the host accepts a navigation on it and creates a
new renderer -- and the adapter suppresses the dead document's trailing load
reports until that navigation, so a sad tab cannot overwrite the core's crash
page.

A find is the third shape, and it is an event for the same reason a load is
(M2-04): an engine counts a page it is still searching, so the call is accepted
and the number arrives when the engine knows it --
`{"event":"view.find-changed","view":"v7","query":"lisp","matches":17,"active":3,"final":true}`.
`matches` is how many the page has, `active` is the one-based ordinal of the
match the engine moved to (0 for none), and `final` says the count is settled,
so a core shows one number instead of every partial one.

The query is echoed because the core owns it: a report for text the person has
typed past is dropped rather than shown.

An empty query is the protocol's **stop** -- the engine clears its selection and
reports zero matches -- which is how a cancelled search is told apart from one
that found nothing, and why next and previous are the same command with the
other orientation instead of a second method.

A scroll is not a find: the engine keeps its match state per view, so the count
survives one.

**The two processes find each other through the environment the launcher sets.**
`ANANSI_IPC_SOCKET` is the socket the host binds and the core connects to;
`ANANSI_IPC_TOKEN` is the token both compare.

The launcher itself reads `ANANSI_RUNTIME_DIR` (else `$XDG_RUNTIME_DIR/anansi`,
else a per-run directory under the temp dir, created `0700`), `ANANSI_GUILE`
(the interpreter that runs the core, default `guile`), `ANANSI_CORE_DIR` (its
load path, default `core`) and `ANANSI_HOST` (the host binary, default the one
beside the launcher).

Three more variables are read by the children, and they are what makes a session
**start somewhere**: `ANANSI_OPEN_URL` (the URL the core opens once it is
connected; unset means a session with no page, which is what the launcher starts
when it was given no argument), `ANANSI_ENGINE` (the engine the host is asked
for: `chromium` by default, and `mock` for the scripted double that makes the
whole pipeline runnable with no browser installed) and `ANANSI_CEF` (where a
source checkout's pinned CEF distribution lives, ADR-041).

For the editor client endpoint (ADR-049, ADR-083) the launcher mints a second
token and sets `ANANSI_CLIENT_SOCKET` and `ANANSI_CLIENT_TOKEN` for the core;
the core binds `client.sock` only when the run asks and publishes the token mode
`0600` as `client.token`.  In v0 it spawns both, waits for the socket to appear
without consuming it, and on `SIGINT`/`SIGTERM` it stops both children, removes
the socket and exits 0; if a child leaves on its own first, the other gets a
second to go and the launcher exits with that child's code.

The restart policy of the failure model belongs to a later task, and until it
exists a launcher that cannot start its children says which one failed and exits
non-zero.

The wire format is not only a document: =cargo test -p anansi-ipc --test
socat= drives a real `socat` process through a handshake, a `view.create`, an
unknown method and a `quit`, and the gate prints the transcript it recorded.  A
machine without `socat` skips exactly that test and says why.

## Key routing and the compiled keymap

The core owns keymaps and pushes a compiled snapshot on every change, before its
first request:

```
{"event":"keymap.changed",
 "mode":"normal",
 "bindings":{"C-x C-f":"open","M-x":"execute-extended-command","g":"reload"},
 "prefixes":["C-x","C-c","M-g"],
 "passthrough":["C-z"],
 "leader":"ESC",
 "which-key":{"enabled":true,"delay-ms":600}}
```

The six fields are the whole contract.  `which-key` is the optional presentation
object: `enabled` says whether a pending prefix shows its choices, and
`delay-ms` is the pause before it does (the core's `which-key` and
`which-key-delay` rows).

`mode` names the engine mode the bindings apply in, so a host that needs the
`insert` rows routes them with an `insert` snapshot instead of inventing a
branch.

`leader` is the one chord the table below sends to the core in every mode, which
is what makes a page the user is typing into escapable; it is `ESC` unless a
scheme says otherwise.

| Focus / mode | Key | Goes to |
| --- | --- | --- |
| chrome/prompt | any | chrome -> core |
| engine, `insert` | any except the leader | engine directly |
| engine, `normal` | bound chord or prefix | core (command event) |
| engine, `normal` | unbound chord | engine directly |
| engine, `passthrough` | any except the leader | engine directly |
| pointer/wheel over page | any | engine directly |
| mouse back/forward button | any | core (`back` / `forward` command) |

A right click is the core's context menu; a mouse's back and forward buttons are
the visit tree's `back` and `forward`; everything else about the pointer reaches
the page directly.

The page's computed CSS cursor is read beside the frame and travels to the
window as the pane's optional `cursor` name (ADR-093), which the window applies
under the pointer without a core request.

A key that completes a bound chord -- a plain `g`, or `C-x` followed by `C-c` --
is sent back to the core as a reliable command event:

```
{"event":"command","command":"reload","sequence":"g"}
```

`sequence` is the chord as it was typed, for a diagnostic; `command` is the name
the core runs through the same interactively-called path `M-x` uses.

`C-v`, `M-v`, `PGDN` and `PGUP` scroll the focused page because the core
compiles them to `scroll-page-down` and `scroll-page-up`, which send
`view.command` `scroll` with a step of 90% of the focused pane's height.

`HOME`, `END`, `M-<` and `M->` (plus `C-HOME`/`C-END` in CUA and `gg`/`G` in vi)
run `scroll-to-top` and `scroll-to-end`, which evaluate one page script calling
`window.scrollTo` on the document's scrolling element.

A shifted character keeps the character the toolkit reported (`Shift+h` is `H`,
`Alt+Shift+comma` is `M-<`) without a second `S-` modifier; named keys keep
theirs (`S-TAB`, `S-LEFT`, `S-F3`).

The host sends no arguments, because a chord carries none: a no-argument command
runs, while a command that needs an argument refuses by name and says to give it
after the command's name in `M-x`.

The press and its release and text are consumed for a bound chord, so the page
never sees a `g` that reloaded; everything the snapshot does not claim takes the
direct-to-engine path above.  A prefix alone is held, not sent.

While the core has a prompt open, the host takes the chrome/prompt row: text,
the named editing keys and a clicked row are reliable `prompt.input` events, and
every other key is consumed so the page cannot see what was meant for the
prompt.

The core owns the input, selection and actions; the host only names what was
typed or clicked.

```
{"event":"prompt.input","kind":"text","value":"code"}
{"event":"prompt.input","kind":"key","value":"RET"}
{"event":"prompt.input","kind":"row","value":"context:reload"}
```

`kind` is `text` to append `value`, `key` with one of `RET`, `ESC`, `BS`, `UP`,
`DOWN`, `PGUP`, `PGDN`, `HOME`, `END`, `C-r` or `C-s`, or `row` with the id of a
visible row.

The host maps the Emacs, CUA and vi spellings of a movement to those canonical
keys before sending: the arrows, `C-p` / `C-n`, `TAB` / `S-TAB` and `M-p` /
`M-n` move by a row, `PGUP` / `PGDN` and `M-v` / `C-v` by a page, `HOME` / `END`
and `M-<` / `M->` to the ends, and `C-g` is sent as `ESC`.

`RET` runs the selected or marked rows and closes the prompt, `row` runs exactly
the clicked row and closes it, `ESC` aborts it without running a row, `BS`
removes one character, and `C-r` / `C-s` move backward and forward inside the
find prompt.

The window's prompt labels hit-test the click, so the host never computes a row
rectangle.  A pointer press in the page area while a prompt is open sends `ESC`
and is swallowed; a press on the page background outside or between its panes
reports the same outside choice.

The chrome's title, input, preview, tab strip, mode line and echo area report it
too, so a click outside the rows closes the prompt without acting on the page
behind.  Each edit is followed by a fresh `prompt` snapshot from the core, so
the host never edits a prompt the core has not stated.

The prompt input has no cursor yet: typing appends, `BS` removes from the end,
and the Delete key is consumed and does nothing rather than editing a page
behind the prompt.

The live window routes every row: `normal` bindings and prefixes become command
events, an unbound chord goes to the engine, and `insert` and `passthrough` send
every key but the leader to the engine.

The leader is the one chord the host sends to the core in every mode; it does so
as the `escape` command, which returns the session to normal.  A mode change
arrives as the next `keymap.changed` snapshot, `mode` included, so the host
needs no branch for it.

A snapshot whose mode is `insert` or `passthrough` carries no bindings, prefixes
or passthrough list: the key routing gives those modes the page's keyboard, and
routing a browser binding there would take a letter a person is typing.

This is how an Emacs-like single-key browser stays fast: typing, scrolling and
video never cross into Lisp, while the command grammar stays in Lisp.

Wheel notches and `view.command` `scroll` are the one place the host shapes a
page movement before the engine sees it (ADR-087): each view keeps a pending
distance, and `Browser::tick` sends at most one eased `ScrollEvent` per 16 ms
frame, taking 28% of what is left and at most 72 logical points at a time.

An unmodified wheel notch adds 80 points; a notch with a modifier goes straight
to the engine's `wheel` so Ctrl-wheel and Shift-wheel keep their engine
meanings, and a trackpad's fractional `ScrollEvent` also goes straight through.
A navigation, reload, hide or suspend drops a scroll in flight.

The chrome the core owns crosses the same way.  `chrome.mode-line` carries the
mode line as a row of spans, and the window draws them without composing
anything:

```
{"event":"chrome.mode-line",
 "spans":[{"role":"mode","text":"b2"},
          {"role":"mode","text":"reader"},
          {"role":"load","text":"finished"},
          {"role":"title","text":"Example Domain"},
          {"role":"url","text":"https://example.org/"}]}
```

`role` is the drawing vocabulary -- `mode`, `load`, `title`, `url` -- so the
window styles a span without deciding what it means, and an empty `text` is a
fact of length zero rather than a missing fact.

The event is sent once after the handshake, after `keymap.changed` and
`faces.changed`, and again only when a rendered span changes: a title, an
address, a load state, a focus change, a tab switch, or a mode enabled or
disabled (ADR-051).

The echo area travels the same way as `chrome.rows`, one string per row, and the
host writes neither.

# The engine layer

## The renderer interface

One engine-neutral protocol with per-engine capability flags (the engine capability matrix),
expressed in host terms and surfaced in Scheme as generics:
`create-view`, `destroy-view`, `navigate`, `reload`, `stop`, `back`,
`forward`, `evaluate`, `add-preload-script`, `inject-css`, `find`, `zoom`,
`viewport`, `blocklist`, `intercept`, `cookies`, `clear-storage`, `proxy`,
`downloads`, `permissions`, `screenshot`, `print`, `devtools`, `a11y-tree`.

Capability negotiation is mandatory.  The interface is deliberately wider
than any one engine: an adapter implements a capability natively or reports
it missing, and the core never asks which engine is underneath.

`find` is the first of those generics with a negotiation that is more than a
yes-or-no, so it is worth stating as the pattern the rest will follow (M2-04).

A literal search is the engine's when the engine claims
`EngineCapability::Find`: Chromium's own find counts the page's matches and
reports them as `view.find-changed`, and the adapter only echoes the query it
sent.

Two searches no engine's native find can take -- a regular expression, and any
search at all on an engine that cannot find -- are the host's, run as a
**content script** the engine evaluates inside the page: it walks the page's
text nodes, counts non-overlapping matches (literally or with `RegExp`), moves
the active match into view and shows the matches through the browser's highlight
API, and it never mutates the document, because a find that rewrote the page
would search something else the second time.

It answers `{"matches":n,"active":k}` and that is what the host puts on the wire
as the same event.  When the engine can do neither, the refusal is
`capability-missing` with `find` in the reason and a sentence that says what the
engine lacks -- never a silent no-op, and never a count the host invented.

Storage is the engine's and is counted: Chromium reads and deletes cookies
through the view's request context, runs a page script for local storage, Cache
Storage and service-worker registrations, and answers the four counts.

The `cache` row is Cache Storage and not the profile's HTTP cache, which has no
per-origin API.  The decoded bundle reaches the host as `policy.set` after the
core's handshake and whenever a config reload, mode change or focus move changes
its request or content rules.

The host installs the request rules and gives them to every open, new and
resumed view before its first navigation.  Request rules can match a literal
path prefix, page hosts, first or third party and eight resource types; an
`allow` rule wins over any matching `block` rule regardless of order.

It applies the content rules after a document finishes: a sheet becomes a
constructable stylesheet in `document.adoptedStyleSheets`, a script is
evaluated, and a new bundle removes the old sheets first.  A rule with `sites`
or `exclude-sites` is guarded by the page's hostname before its sheet, script or
document-start preload runs, with an exclusion winning over an inclusion; a
generic rule has no guard.

An adopted sheet is used because a strict `style-src` policy blocks an inserted
`style` element and would silently disable every mode.

A `document-start` rule is the one content rule that is not applied after the
load, and since `v0.44.0` it is a path of its own (ADR-065).

`EngineCapability::Preload` (report name `preload`) means "the engine can run a
script in a document before the document starts", and `Engine` carries a
defaulted `set_preload_scripts(view, scripts)` that installs scripts to run in
every document of that view before the page's own scripts, replacing any set
already installed; an empty slice removes it.

The host's `Browser::set_policy` asks the engine whether it answers `Preload`:
an engine that does not still gets the refusal ADR-059 described,
`capability-missing` with `content` in the reason and the same sentence that
says the rule must use `document-end`, before any part of the bundle is applied.

An engine that does gets the rule compiled into preload scripts -- the rule's
file is read at policy-set time, not per document -- installed on every open
view that is not suspended, again in `view.create` for a new view, and again on
`view.resume` for a suspended one; a bundle that drops the rule sends an empty
list.

`document-end` rules still go through `evaluate` after the load and skip a rule
whose `when` is `document-start`, so a rule has one path.

Chromium answers `Preload` `no`, so its refusal is exactly the one it had in
v0.43.0; the scripted double answers `yes` by default, records the call as
`Received::PreloadScripts` (the view and the script list) and refuses when it is
built with `anansi_engine_mock::without(EngineCapability::Preload)`, which is
how the host's tests cover both halves.

Permissions belong to the core, and both real adapters route a page's request
through it (M6-01c).

The engine holds the page's callback and queues `ViewEvent::PermissionRequest`;
the host carries it to the core as the reliable `view.permission-request` with
the view, canonical origin and kind, and the core's `view.permission-decision`
reaches `Engine::apply_permission` for that view, origin and kind only.

A stored decision and a fresh prompt's answer take the same host path, so the
host cannot tell them apart and the core is the one owner of whether a page is
asked.

Chromium's `PermissionHandler` holds CEF's prompt or media callback, sends one
request per kind, waits for every kind of a multi-kind prompt and resets CEF's
content setting before the next visit or reload so a profile answer cannot
bypass the core; WebKit queues a `WebKitPermissionRequest` and resolves it
through `apply_permission`.

## Chromium (required, M0)

- **Embedding**: CEF on Linux, macOS and Windows; WebView2 is an optional
  Windows alternative decided in the M11 spike.  CEF bundles Chromium, so the
  browser ships a pinned CEF and updates it with security releases.
- **View**: a CEF child view where the platform supports it (default), CEF OSR
  into a GPU shared texture where the host must composite (fallback), WebView2
  visual on Windows.  The sandbox is never disabled.
- **Control**: `CefBrowser`/`CefFrame` for load, history, JavaScript, find,
  zoom, print, download, permissions, request interception, cookies and
  DevTools; CDP for automation and tests.

  Permissions is `yes` since `v1.1.7`: `PermissionHandler` holds CEF's
  callbacks, reports `view.permission-request` and applies
  `view.permission-decision` on the requesting view and origin; CEF's own
  content setting is reset before the next visit so the core's privacy store
  answers every request.

  The page's accessibility tree is `yes` since `v1.1.8` (M7-03, #10, ADR-081):
  the render handler returns CEF's accessibility handler,
  `on_before_command_line_processing` appends `--force-renderer-accessibility`,
  and Chromium's `AXTreeUpdate` stream is applied to a per-view tree -- the main
  frame's tree chosen by its missing `parent_tree_id`, iframes kept by their
  `ax_tree_id`, `node_id_to_clear` and `root_id` applied -- then exported as
  JSON (`source: "cef-ax"`, `engine: "chromium"`, capped at 1,200 nodes and
  depth 40).
- **Process model**: CEF's browser, renderer, GPU and utility processes; one
  browser per profile with request contexts for isolation.
- **Packaging**: pinned CEF distribution, helper binaries and resources,
  codesign/notarize on macOS, sandbox on Linux.
- **Discovery**: `$ANANSI_CEF`, the bundled CEF, or the system WebView2 runtime;
  `--engines` and `--doctor` report versions.

  The doctor names the pin, the floor, the probed root and the version the
  distribution's own `cef_version.h` states, and the host refuses a distribution
  below the floor before it loads the library (M6-03).

  `anansi --doctor`, `anansi --engines` and `anansi --capabilities` forward the
  host's flags and exit status; the host owns the reports, and the launcher
  knows where the host is.

  `--capabilities` prints the engine capability matrix's rows with evidence for
  each answer, not a second availability probe.

  All three adapters answer rows in this tree (Chromium, WebKit and the
  experimental Servo of §6.4); an engine with no adapter would be absent
  whatever its variable names and have no capability rows.
- **Open risk**: CEF OSR accelerated paint on Linux.  Mitigation: ship the
  native child view first, measure both in M0, and pick per platform from
  measurement (issue #27 tracks that question).

## WebKit (M9 Linux, M10 macOS)

- **Embedding** (ADR-064, M9-01's decision): an in-process WebKitGTK 6.0
  `WebKitWebView` on GTK 4, owned by the host on its main thread, one view per
  WebView.

  Each view sits in a fixed-size, undecorated, minimized GTK window: the window
  exists so the GTK surface is **mapped** (a snapshot fails without one) and is
  minimized and undecorated so the surface is not in the user's face.

  It is not the browser window, which is still `anansi-window` (ADR-043).
  WKWebView as an `NSView` is macOS (M10); no Windows.
- **Loop**: the host runs a current-thread tokio runtime, as ADR-042 chose for
  Chromium, and pumps the default GLib main context from its frame clock and
  from the engine calls that need progress.

  WebKitGTK has no external message pump, so there is no `do_message_loop_work`
  equivalent to call.

  A helper process with a control socket was the other option and is deferred:
  it would add a wire and a second process model before anything needs the crash
  boundary.
- **The crate and its feature**: `host/crates/engine-webkit`, package
  `anansi-engine-webkit`, crate `anansi_engine_webkit`, over the `webkit6` 0.6.1
  bindings on GTK 4.  The `webkit-runtime` feature gates the real adapter,
  exactly as `cef-runtime` gates Chromium's, and is off by default so `maak ci`
  needs no WebKitGTK.

  Without it the crate still compiles and answers its capabilities and its
  availability with a named reason.

  `anansi-host` grows a `webkit-runtime` feature that forwards to it, an
  `Engines::WebKit` arm, `ANANSI_ENGINE=webkit`, and WebKit in `--engines`,
  `--doctor` and `--capabilities`: availability is the build feature plus the
  library, and the rows are the adapter's always-compiled capability audit (the
  shape Chromium's rows have, so a build with no WebKitGTK still prints them).
- **In the window, since `v1.1.0` (ADR-080)**: a **windowed** session whose
  engine is WebKit hosts the adapter in `anansi-window` instead.

  The host opens it with `--engine webkit`, the window builds the `WebKitEngine`
  and hands it the page area's `gtk::Fixed` (`host_in_panes`), and each view's
  `WebKitWebView` is a child of it at the pane's rectangle plus the frame's
  origin.

  Page control stays the host's, so `anansi-chrome::engine_wire` carries every
  engine call across the window's pipe (one `engine` request line, an answer by
  id, `engine-event` and `engine-download` lines pushed back, a 30 s deadline)
  and `anansi_chrome::WindowEngine` is the host's `Engine` over it;
  `anansi-host` gains `Engines::Hosted` for that arm.

  No frames cross in this shape (`take_frame` answers `None`), the page surface
  stays empty, and input is still ADR-045's: the window reports, the host routes
  the core's compiled keymap and forwards the rest, and the widget is neither a
  pointer target nor a focus widget.

  The accessibility export works in this shape too: each pane's wrapper is a
  labelled accessible group (`anansi webkit view <n>`) around its
  `WebKitWebView`, so the AT-SPI walk finds each view's page in a split (#45,
  ADR-080).

  `anansi-chrome` grows a `webkit-runtime` feature that forwards to the
  adapter's, and `anansi-host`'s forwards to both.
- **Frames**: `webkit_web_view_get_snapshot` answers a `GdkTexture` in
  `B8g8r8a8Premultiplied`; the adapter downloads it to premultiplied BGRA and
  resamples it to the contract's `device_size(rect, scale)`.

  It is then the existing path (ADR-044): `Bitmap` and `BitmapError` moved to
  `anansi-view`, so the host writes either engine's frame into the view's page
  surface and the window composites it.
- **Sessions, proxy and cache**: each view gets its own ephemeral
  `NetworkSession`, so a per-view proxy (`WebKitNetworkProxySettings`) and
  per-view cookies and storage are the engine's own facilities rather than a
  shared jar with a filter in front.

  `ANANSI_CACHE_DIR` is honoured as the data directory when the session is not
  ephemeral.

  Since `v0.48.0` every session is created with WebKit's Intelligent Tracking
  Prevention on (ADR-069), and the probe asserts it beside the cross-view cookie
  isolation.
- **Control**: in-process adapter calls (WebKitGTK APIs) for load, script, user
  styles, find, zoom, print, screenshot, downloads, permissions, cookies,
  storage, proxy and the Web Inspector.

  There is no `webkit-webdriver` adapter: M9-04 retired it (ADR-076).

  The CI and headless path is the real adapter and its named skip —
  `maak conformance-webkit`, `maak webkit-probe` and `maak bench-webkit` skip
  with a sentence when `webkitgtk-6.0.pc` is absent or no display exists, and
  the build without WebKitGTK still compiles.
- **Not WebDriver**: the spike behind ADR-076 measured `WebKitWebDriver` 2.50.3
  and found it can navigate, evaluate, find, type, click and screenshot, and
  cannot do anything M9 was measured on — no content blockers, no permission
  or download policy, no inspector, no accessibility tree, no print-to-PDF and
  no request interception, each of them an `unknown command` — and that it
  needs a display like any other GTK program, so it does not reach a headless
  runner either.
- **Native strengths**: `WebKitUserContentManager`/`WebKitUserContentFilter`
  block rules, `WebKitUserScript` at `Start` for a document-start preload,
  `WebKitWebsiteDataManager` ephemeral sessions and per-origin removal,
  `WebKitCookieManager`, `WebKitNetworkSession` proxy/cookies,
  `WebKitFindController` (search and `found-text` for the count),
  `WebKitDownload` (decide-destination, received-data, finished, failed),
  permission requests (a `permission-request` queues a
  `WebKitPermissionRequest`, which `apply_permission` resolves -- including a
  decision stored before the request arrives), WebKit's media pipelines,
  print/PDF and its Web Inspector.
- **Devtools**: developer extras are enabled on each view and `open_devtools`
  calls `WebKitWebInspector::show()`, requiring WebKit to create an inspector
  view (the adapter holds the `WebViewBase` wrapper alive while it checks).

  The probe's check "the Web Inspector opens and creates an inspector view" is
  the evidence behind `devtools` being `yes` since `v0.44.0`.
- **Permissions**: `yes` since `v0.44.0`.  The adapter enables the media stream and
  the probe loads a `getUserMedia({audio:true})` page on two local origins:
  `apply_permission(..., "microphone", false)` makes the page reject with
  `NotAllowedError`, and `apply_permission(..., "microphone", true)` lets the
  request past the permission step (it may then fail for missing hardware, which
  is not a permission denial).
- **Preloads**: `EngineCapability::Preload` is `yes`.  `set_preload_scripts`
  calls the view's `WebKitUserContentManager`'s `remove_all_scripts()` and then
  adds one `UserScript::new(source, AllFrames, Start, ...)` per script
  (ADR-065).

  The probe proves the preload ran before the page's inline script, and that
  clearing it makes the next load see nothing.
- **Downloads**: the session's `download-started`, `WebKitDownload`'s
  `decide-destination`, `received-data`, `finished` and `failed`; the probe
  downloads a real attachment, reads its bytes back, and (since `v0.44.0`)
  cancels one by id: the terminal report is `Cancelled` and a second cancel is
  refused.

  The adapter only attaches a URL to the cancel report when it has one.
- **Version and availability**: `anansi-engine-webkit::version()` asks the
  library this build links (`webkit_get_major_version`, `_minor_`, `_micro_`)
  and answers `None` without the `webkit-runtime` feature, so `--doctor` reports
  what the machine that renders the page holds.

  `--doctor` has a `webkit` object -- `adapter`, `version` and `reason`, the
  last two omitted when they do not apply -- and `--engines` carries `version`
  on the WebKit entry when there is one.
- **Sandbox**: bubblewrap and the Web/Network processes stay on;
  `WEBKIT_DISABLE_SANDBOX` is never set.  A distribution that cannot build
  the sandbox reports WebKit unavailable.
- **Print and screenshots**: a 24-bit BMP from the snapshot and, since
  `v0.45.0`, a headless PDF: `print_pdf` drives `WebKitPrintOperation::print()`
  to GTK's "Print to File" backend (printer, `pdf` format, a `file://` output
  URI) and requires the file to begin with `%PDF-` (ADR-066).

  The row is `yes`.
- **The page's accessibility tree**: WebKitGTK 6.0's public API has no
  accessibility call, so since `v0.46.0` the adapter reads the tree from the
  session's AT-SPI bus, where WebKit publishes it for assistive technology
  (ADR-067): `org.a11y.Bus.GetAddress`, the registry's application list, this
  process's own application root, the view's window by title, and the node the
  web content process serves under `/org/a11y/webkit/`; each node's children are
  followed with the bus name and path the reference carries, because the page's
  nodes are served by a different connection than the window's.

  The walk runs on its own thread while the host's thread pumps the GLib
  context, because the window's own objects are answered by that context.  The
  row is `yes`.
- **The filter store**: the saved filter's identifier is a hash of its own JSON, so
  the same rules are a no-op and rules a previous run saved are loaded
  (`webkit_user_content_filter_store_load`) instead of compiled; a rule set that
  is replaced or cleared takes its saved filter with it, and clearing also takes
  the filter off every view (ADR-069).
- **Request rules**: since `v0.47.0` the content filter's trigger names the
  request's host in `url-filter` -- `if-domain` answers about the top-level
  document, not the request, and a rule built with it blocked nothing to another
  page's subresource (ADR-068).

  `block` is applied; `upgrade` and `headers` use the content blocker's
  `make-https` and `modify-headers` actions, which WebKitGTK 2.50.3 parses and
  does not apply, and there is no redirect action, so the three are refused by
  name and a set holding one is refused whole.
- **What the off-screen shape does not do**: no widget embedded in the chrome
  window process -- that is the **windowed** shape's job, and since `v1.1.0` it
  is what a windowed WebKit session is (ADR-080, the bullet above).

  The preload only reaches a document the view loads after it is set; a rule's
  file is read at policy-set time.
- **Fallback**: if WebKit cannot be built or packaged, `--engines` says so and
  nothing else changes.  WebKit is never a build requirement.

## Servo (M12, experimental)

- Embeddable Rust engine (`libservo`: LibWeb, LibJS, WebRender) that proves
  the renderer seam with something that is neither Chromium nor WebKit.  Its
  first slice lands in `v1.1.8` as an opt-in experiment (ADR-082).
- **The crate and its feature**: `host/crates/engine-servo`, package
  `anansi-engine-servo`, behind `servo-runtime` (off by default, so `maak ci`
  compiles no libservo).

  The always-compiled half is its engine capability matrix audit and the named
  absence `UNAVAILABLE_REASON`; `version()` is the pin, because libservo has no
  version call.

  The dependency is pinned exactly: `servo = "=0.9.0"`, with
  `default-features = false` and only `aws-lc-rs`, `bundled`, `js_jit` and
  `harfrust` -- no devtools, clipboard, multiprocess or optional web features.
- **Embedding**: one `libservo` `Servo` per process, one
  `SoftwareRenderingContext` and one `WebView` per view at the view's device
  size, all on the thread that called `bootstrap` (the host runs a
  current-thread runtime for Servo, ADR-042's shape).

  A frame is `WebView::paint` + `read_to_image`, converted from straight RGBA to
  the contract's premultiplied BGRA; `save_screenshot` writes a 24-bit BMP.

  Events come from a `WebViewDelegate` (URL, title, load status, frame-ready,
  crash); the WebView's own initial `about:blank` load settles in `attach`
  before the core's first navigation, with its events suppressed.
- **Control**: navigate and reload (`WebView::load`/`reload`),
  `evaluate_javascript` waited on while `spin_event_loop` turns,
  `set_page_zoom`, resize and HiDPI scale, `notify_input_event` for pointer,
  wheel, keyboard and composition, and committed text as an input-method commit
  (libservo's `EditingAction` carries only clipboard actions).

  `stop` and `find` refuse with their capability named: libservo 0.9's WebView
  has neither, and the host's content-script find counts through `evaluate`.
- **Honest gaps**: no document-start preload, no `document.adoptedStyleSheets`
  (so the host's content script cannot inject a sheet), no request rules,
  downloads, permissions, per-view cookies/storage/proxy, devtools or
  accessibility export; no print-to-PDF.

  Each is a `no`/`negotiated` row in the audit with its reason, and
  `capabilities::answer` is tested row by row.
- **Experimental on every report**: `--engines` sets `experimental: true` on
  Servo alone, `--doctor` carries a `servo` object (adapter, `experimental`,
  pin, reason), and the host prints one sentence on the first session that asks
  for Servo.

  `maak servo-probe` is the adapter's evidence and the CI Servo job is opt-in
  (the repository variable `ANANSI_SERVO_CI`): Servo is never a release gate,
  and `continue-on-error` is not a legal key on a job that calls a reusable
  workflow (ADR-094's update).
- **Limits**: web compatibility, media/DRM, accessibility and security maturity.
  Unprivileged, not for credentials, no sandbox claim until proven; the adapter
  builds no multiprocess shape yet.
- **Exit ramp**: promote it if the embedding API stabilizes (multiprocess,
  devtools, native find are the next slice), keep it a lab engine if not, and
  say which in `--engines`.

  Removing the crate and its feature leaves the browser intact.

## Failure model

| Failure | Detection | Recovery |
| --- | --- | --- |
| engine crashes | process exit / target destroyed | buffer shows a crash page; `R` restarts the view; history kept |
| engine hangs | control timeout | cancel, offer restart, keep the last frame |
| view lost | view/texture destroyed | recreate at the same URL |
| core dies | IPC socket closes | host keeps views and chrome alive; launcher restarts the core and restores the session |
| host dies | launcher wait | restart host; core reconnects; views recreated |
| chrome UI dies | child exit | relaunch chrome and re-send the state snapshot |

The launcher owns the restart policy (backoff, max attempts, safe mode
without user config).  Every failure is visible in `*Messages*` and the
status area.

## Engine build presets

Every engine in the previous three sections is a feature of `anansi-host`, off
by default: `cef-runtime`, `webkit-runtime` and `servo-runtime`.

The host names one preset per engine and one for all three -- `chromium`,
`webkit`, `servo` and `all-engines` -- as aliases over those features, and the
`maak` tasks `build-chromium`, `build-webkit`, `build-servo` and
`build-all-engines` build the workspace with one preset and name a missing
prerequisite (a CEF root, `webkitgtk-6.0.pc`) before cargo starts.

A plain `maak build` and the gate carry no engine: a build that links none is
the distribution package's and the gate's shape, and it still answers
`--engines`, `--doctor` and `--capabilities` with what each adapter would need.
