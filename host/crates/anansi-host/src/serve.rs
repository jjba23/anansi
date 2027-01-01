// anansi-host -- the host's side of the core/host socket.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Serve mode: the `anansi-host` program as the IPC server the core connects
//! to (README.md, the IPC, and task M0-02 in the roadmap).
//!
//! The host owns the socket.  It binds it at the path the launcher put in
//! `ANANSI_IPC_SOCKET`, it accepts exactly one core, it answers that core's
//! requests, it applies the events that core sends, and it stops when the core says
//! `quit` or goes away.  v0 has one connection, because one launcher starts one core
//! and one host (the processes).
//!
//! # Both directions, and which of them is answered
//!
//! A request is answered; an event is not.  The core states two things rather than
//! asking for them -- where a view sits (`view.show`) and which view the keyboard
//! belongs to (`view.focus`), because a frame's layout and its focused window are
//! core state (README.md, the object model, M1-01) -- and those arrive as events, carry
//! no id, and are handed to [`Browser::apply_event`] (see [`crate::browser`]).  The
//! connection keeps serving after one, so a session that stated a layout still has
//! its requests answered.
//!
//! # What this module answers, and what it refuses
//!
//! - `quit` is answered `ok` with an empty object, and then the host stops.  The
//!   answer is written and flushed *before* the socket closes, because the core
//!   reads a closed socket as a session that ended and a missing answer as a
//!   slow host, and only one of those is what happened.
//! - `view.create`, `view.command` and `view.destroy` belong to the browser, which
//!   answers them for the engine this build can really drive: `capability-missing`
//!   with the reason when there is no engine to attach, and the view's own handle
//!   when there is (M0-05, M0-06, M1-06).  This module turns the browser's answer
//!   into the protocol's and decides nothing else about it.
//! - `tree.subtree`, `tree.siblings`, `tree.search` and `tree.rebuild` belong to
//!   [`crate::store`], which owns the derived SQLite index, and so does the
//!   `tree.append` event: the core owns the trees, the host applies their deltas and
//!   answers the questions that need an index (M4-03).  A store that fails answers
//!   `store-failed` with its own sentence, never a panic.
//! - an event the host cannot apply is not answered -- an event has no id to answer
//!   -- so it ends the connection with its reason: a host that dropped a layout it
//!   could not apply would go on drawing a frame nobody asked for.  An event sent in
//!   the wrong direction ends the connection for a stronger version of the same
//!   reason, and the ipc crate is what checks the direction and closes.
//! - an unknown method is answered `unknown-method` by the codec before it ever
//!   reaches this module's handler, and a line that is not a message is answered
//!   `malformed` when it still names a request id and closes the connection when
//!   it does not.  Both are the ipc crate's rules; this module only decides which
//!   of them applies.
//!
//! # The two lines this module prints
//!
//! ```text
//! anansi-host: listening on /run/user/1000/anansi/anansi.sock
//! anansi-host: core connected (anansi-core 0.2.1)
//! ```
//!
//! They exist because the launcher and the integration tests observe the
//! session through them: the first says the socket is bindable, the second says
//! the core got through the handshake.  M0-09's logging replaces both, which is
//! why they are two calls to one function and not a framework.  The handshake
//! *token* is never printed, by these lines or by any error: it is the secret
//! that proves which process connected, and a log line that leaks it makes the
//! mode-0600 socket decorative.
//!
//! # How little protocol this module contains
//!
//! None: the handshake, the request loop and every refusal the protocol defines
//! belong to `anansi_ipc`, and this file is three calls into it.  `accept`
//! hands back the connection *and* a [`Peer`](anansi_ipc::Peer) -- the name and
//! version the core sent in its `hello` -- which is what makes the second
//! observation line possible without a second handshake beside the real one; and
//! `serve_with_notifications` runs the loop in both directions, so the only host
//! policy in this module is which answer a method gets and which browser call an
//! event becomes.  The token and version checks, the `unknown-method` and
//! `malformed` answers, the size bound and the "answer `quit` before the socket
//! closes" rule are therefore the ones the ipc crate's own tests gate, not a copy
//! of them that could drift.

use std::cell::RefCell;
use std::collections::VecDeque;
use std::io;
use std::time::Duration;

use crate::platform::platform;
use anansi_chrome::{ChromeWindow, WindowInput};
use anansi_ipc::transport::{SOCKET_VARIABLE, TOKEN_VARIABLE};
use anansi_ipc::{
    Accepted, BindError, Endpoint, EndpointError, ErrorBody, EventName, HandshakeError, Listener,
    Method, Outgoing, ServeError, Served, Value,
};
use serde_json::json;
use tokio::sync::mpsc::error::TrySendError;
use tokio::sync::oneshot;

use crate::NAME;
use crate::browser::{Browser, Engines};
use crate::jobs::Jobs;
use crate::store::Index;

/// How long the core has to complete the handshake.
///
/// Five seconds is the number the core itself uses for the same wait
/// (`core/anansi/core.scm`): a peer that cannot agree on a protocol version
/// in five seconds is not going to agree later, and a host that waits forever
/// behind a window that will never appear is worse than one that reports the
/// failure and lets the launcher decide what comes next (the failure model).
pub const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(5);

/// How often a windowed session pumps the engine for a new page.
///
/// It is the window's own frame interval, and the one number ADR-044 turns on: an
/// off-screen engine paints when the message loop is pumped, and its paint is a timer's
/// work, so the loop has to be pumped *over wall-clock time* for a frame to arrive at
/// all.  Sixty times a second is smooth for a page, cheap for an idle one (a pump with
/// no paint is a few message-loop turns), and leaves each turn the milliseconds CEF's
/// compositor asks for between frames.
pub const FRAME_INTERVAL: Duration = Duration::from_millis(16);

/// How many view events may wait at each stage of the handoff.
///
/// It bounds each half: the bounded channel beside the socket and the [`Outbox`] the
/// frame clock fills, so a stalled core leaves at most 129 reports in this handoff --
/// 64 in the channel, 64 in the outbox, and one the serving loop took out and is blocked
/// writing -- plus the browser's own per-view pending lists.  A page that renames itself
/// every frame cannot make either half grow.  At the limit the oldest report is
/// dropped, which may be a distinct view's only one; that is the price of a hard bound,
/// and the next title or URL from that view replaces it if the engine reports again.
/// Commands travel on the separate unbounded channel because a keystroke is reliable
/// and may not be dropped.
const OUTGOING_EVENTS: usize = 64;

/// The variable that asks this host for a chrome window, and what it must say.
///
/// `1` opens the window and anything else -- including an unset variable -- does not;
/// both this process and the core read the same variable, so they cannot disagree about
/// whether a user is there.  The core's half is that a windowed session waits for its
/// user instead of quitting when the page settles (`core/anansi/core.scm`).
pub const WINDOW_VARIABLE: &str = "ANANSI_WINDOW";

/// Whether the environment asks for the chrome window.
///
/// The value is compared and not interpreted: `1` is the only yes, because an
/// environment this process half-understands is a launcher bug and not a request
/// (the failure model).  Only `1` is accepted so that the host and the core, which reads the
/// same variable with the same rule, always make the same decision.
#[must_use]
pub fn window_requested() -> bool {
    std::env::var(WINDOW_VARIABLE).is_ok_and(|value| value == "1")
}

/// How a windowed session ended.
///
/// It is this crate's type and not [`Served`]: `Served` is the protocol's answer about a
/// core connection, and a user closing the window is not something the core did.  `main`
/// is the only caller and needs exactly this distinction to print the right sentence.
#[derive(Debug)]
pub enum Ended {
    /// The core connection ended, for one of [`Served`]'s reasons.
    Core(Served),
    /// The window was closed, so the session is over from the user's side.
    Window,
}

/// What the environment asks the `anansi-host` program to do.
///
/// Both values are decisions about *this process*, which is why they are an
/// enum and not a `bool`: "serve" carries the endpoint, and "misconfigured"
/// carries the reason, so `main` cannot print the name and version of a host
/// that was told to serve and could not.
#[derive(Debug)]
pub enum Start {
    /// Neither IPC variable is set: this is a plain `anansi-host` run, which
    /// prints its name and version and exits successfully.
    Skeleton,
    /// Both variables are set and usable: bind this endpoint and serve the core.
    Serve(Endpoint),
    /// At least one variable is set and the pair is unusable, with the problem
    /// named.  A half-set environment is a launcher bug, not a request to serve
    /// and not a request to print a version.
    Misconfigured(EndpointError),
}

/// What the environment of this process asks for.
///
/// There is no lookup seam here, unlike in the ipc crate: the *binary* is the
/// only caller, and the tests observe the real environment by starting the real
/// binary (as a launcher would), so a seam would test a function nobody calls.
#[must_use]
pub fn start_from_env() -> Start {
    let set = |variable: &str| std::env::var_os(variable).is_some();
    if !set(SOCKET_VARIABLE) && !set(TOKEN_VARIABLE) {
        return Start::Skeleton;
    }
    match Endpoint::from_env() {
        Ok(endpoint) => Start::Serve(endpoint),
        Err(error) => Start::Misconfigured(error),
    }
}

/// Bind the endpoint, take one core connection, and serve it until it ends.
///
/// The two observation lines of the module documentation are printed from here,
/// at the two moments they are about: after the socket is bound, and after the
/// handshake has completed.  A handshake that fails prints nothing, because no
/// core connected -- the honest report of a refused handshake is the error
/// returned to `main`.
///
/// # Errors
///
/// [`HostError::Bind`] when the socket cannot be bound (a path someone else
/// occupies, a directory that does not exist, a path too long), and
/// [`HostError::Serve`] when the handshake fails or the socket breaks while
/// requests are being answered.
pub async fn run(endpoint: &Endpoint) -> Result<Served, HostError> {
    let listener = Listener::bind(endpoint, &platform()).map_err(HostError::Bind)?;
    announce(&format!("listening on {}", listener.path().display()));
    // One block for the whole session, so a handshake that fails still reaches the
    // cleanup below instead of leaving its socket behind.
    let outcome = async {
        // The engine's name is what the ack carries, so it is read before the
        // engine is built; the browser itself still attaches after the handshake, and
        // the session's lines keep their order: the socket, the core, the engine.
        let engine = Engines::announced_name();
        let accepted = listener
            .accept_with_engine(HANDSHAKE_TIMEOUT, engine.as_deref())
            .await?;
        announce(&format!("core connected ({})", accepted.peer));
        // The browser is built once a core is here to use it, so the engine attaches
        // after the handshake and the session's lines tell their story in that order:
        // the socket, the core, the engine.
        let browser = RefCell::new(Browser::new());
        // The headless session has no window to route keys or draw frames, but the
        // engine's events still have to reach the core while it is idle: the pump is
        // the same one the windowed session runs, with no input channel and no routed
        // commands.  The event channel is bounded; the pump's outbox is the second,
        // coalescing bound.
        let (reports, report_events) = tokio::sync::mpsc::channel(OUTGOING_EVENTS);
        let jobs = Jobs::new();
        // The derived index is opened by the first tree message and not before: a
        // session that never visits or searches creates no database, and a directory
        // that is not writable cannot stop the browser from serving (M4-03).
        let index = Index::from_env();
        let pump = pump(&browser, &jobs, &reports, None);
        tokio::select! {
            served = serve(accepted, &browser, &index, &jobs, None, Some(report_events)) => served,
            () = pump => unreachable!("the frame pump is an endless clock"),
        }
    }
    .await;
    // The socket this host bound is removed on the way out, so that a finished
    // session leaves no path behind for the next one to trip over.  The launcher
    // removes it as well, because a host that is killed cannot -- a killed
    // process runs no cleanup -- so one of the two covers each way a session
    // ends.
    drop(listener);
    remove_socket(endpoint);
    outcome
}

/// Serve one core with a chrome window beside it, and end the session when either side
/// ends.
///
/// It is [`run`] plus the window: the same socket, the same handshake, the same answers,
/// and a fourth way for the session to be over -- the user closed the window.
/// `closed` is the other half of the window's handle: the window fires it once when the
/// user closes it with the window manager, and a sender that goes away without firing
/// counts the same, because a window thread that is gone is a window nobody can see.
/// `C-x C-c` is not this path: it is a compiled key the core runs as `quit`, and the
/// core's `quit` is what ends the socket and then the window (ADR-048).
/// `inputs` is the window's other channel: every event the page area produced, in the
/// order the window saw it, which the frame clock forwards to the view's engine
/// (ADR-045).
///
/// # Errors
///
/// What [`run`] answers: the socket could not be bound, or serving failed.  A closed
/// window is not an error -- it is a clean end, which is why it has an [`Ended`] of its
/// own.
pub async fn run_windowed(
    endpoint: &Endpoint,
    window: ChromeWindow,
    mut closed: oneshot::Receiver<()>,
    inputs: tokio::sync::mpsc::UnboundedReceiver<WindowInput>,
) -> Result<Ended, HostError> {
    let listener = Listener::bind(endpoint, &platform()).map_err(HostError::Bind)?;
    announce(&format!("listening on {}", listener.path().display()));
    let outcome = async {
        // The window can be closed before a core ever connects, and that is a session
        // nobody can see: it ends at once, handshake or not.
        let engine = Engines::announced_name();
        let accepted = tokio::select! {
            accepted = listener.accept_with_engine(HANDSHAKE_TIMEOUT, engine.as_deref()) => accepted?,
            _ = &mut closed => return Ok(Ended::Window),
        };
        announce(&format!("core connected ({})", accepted.peer));
        // One browser, reached from both halves of the loop: the requests answer through
        // it, the frame ticker pumps the engines it holds (ADR-044), and the two
        // channels carry what the core hears while it is waiting -- reliable routed
        // keys on one, coalesced view reports on a bounded other.  A `RefCell` and not
        // two browsers, because two would be two engines and two sets of views -- and
        // because `select!` polls both futures on this one thread, a borrow never
        // crosses an await.
        let (commands, command_events) = tokio::sync::mpsc::unbounded_channel();
        let (reports, report_events) = tokio::sync::mpsc::channel(OUTGOING_EVENTS);
        let mut browser = Browser::windowed(window);
        browser.set_command_sink(commands);
        let browser = RefCell::new(browser);
        let jobs = Jobs::new();
        let index = Index::from_env();
        let ticker = pump(&browser, &jobs, &reports, Some(inputs));
        tokio::select! {
            served = serve(
                accepted,
                &browser,
                &index,
                &jobs,
                Some(command_events),
                Some(report_events),
            ) => served.map(Ended::Core),
            // The ticker has no way to finish: it is a frame clock, and the session is
            // what ends it.  Naming that here keeps the `select!` exhaustive without a
            // `_` arm that would swallow a future nobody meant to end.
            () = ticker => unreachable!("the frame ticker is an endless clock"),
            _ = closed => Ok(Ended::Window),
        }
    }
    .await;
    // The same cleanup as `run`: the socket goes with the session that bound it, whichever
    // side ended it.
    drop(listener);
    remove_socket(endpoint);
    outcome
}

/// The view reports waiting for the core, coalesced and bounded.
///
/// A title or URL is a *fact*, not a log line: only its newest value is meaningful, and
/// the protocol says so (`coalescible: true`).  A newer title or URL for the same view
/// therefore replaces the one already waiting and moves to the back, because its
/// arrival is what the queue is ordering; a different kind or a different view keeps
/// its own place.  A load state is coalescible too, but this outbox keeps every load
/// transition: a load that starts and finishes inside one frame still tells the core it
/// began, and the queue's bound limits a flood even without replacing those reports.
///
/// The queue is bounded: if a session has more live reports than slots, the oldest
/// non-crash report is dropped first.  A crash is the one report whose loss leaves a
/// dead view with no page and no way to tell the user recovery exists, so unrelated
/// chatter must not evict it; only when every slot already holds a crash does the
/// oldest crash go.
///
/// The outbox is drained into a bounded channel when the core has room.  A core that
/// stops reading leaves the channel full and the outbox at its limit, not a growing
/// allocation; the next tick replaces the newest title or URL and tries again.  Commands
/// do not live here: a routed key is reliable and travels on its own unbounded channel.
#[derive(Debug)]
struct Outbox {
    queue: VecDeque<Outgoing>,
    limit: usize,
}

impl Outbox {
    /// An empty outbox that holds at most `limit` reports.
    fn new(limit: usize) -> Self {
        Self {
            queue: VecDeque::new(),
            limit,
        }
    }

    /// Add one report, replacing an older title or URL for the same view.
    fn push(&mut self, event: Outgoing) {
        if self.limit == 0 {
            return;
        }
        let key = report_key(&event);
        if let Some((name, view)) = key
            && let Some(index) = self
                .queue
                .iter()
                .position(|queued| report_key(queued) == Some((name, view)))
        {
            self.queue.remove(index);
        }
        if self.queue.len() >= self.limit {
            let victim = self
                .queue
                .iter()
                .position(|queued| queued.name != EventName::ViewCrashed)
                .unwrap_or(0);
            self.queue.remove(victim);
        }
        self.queue.push_back(event);
    }

    /// Send as many reports as the bounded channel accepts, newest last.
    ///
    /// A full channel leaves the rest in the outbox for the next tick.  A channel whose
    /// receiver is gone means the session is ending; dropping the queue is the only
    /// useful answer, and the serving loop is about to return anyway.
    fn flush(&mut self, sender: &tokio::sync::mpsc::Sender<Outgoing>) {
        while let Some(event) = self.queue.pop_front() {
            match sender.try_send(event) {
                Ok(()) => {}
                Err(TrySendError::Full(event)) => {
                    self.queue.push_front(event);
                    break;
                }
                Err(TrySendError::Closed(_)) => {
                    self.queue.clear();
                    break;
                }
            }
        }
    }

    /// The reports still waiting, oldest first, for a test.
    #[cfg(test)]
    fn drain(&mut self) -> Vec<Outgoing> {
        self.queue.drain(..).collect()
    }
}

/// The `(kind, view)` a report coalesces with, or `None` for a report this outbox keeps
/// as its own entry.
///
/// Title, URL and crash coalesce, because each is a fact with one newest value: a later
/// title or URL replaces the one waiting, and a later crash for the same view replaces
/// an undelivered earlier one while keeping its own place against other views.  The
/// schema permits coalescing a load state too, but a load that starts and finishes
/// within one frame would then reach the core only as "finished"; keeping both
/// transitions is worth a few of the outbox's slots, and the bound still applies.
fn report_key(event: &Outgoing) -> Option<(EventName, &str)> {
    match event.name {
        EventName::ViewTitleChanged | EventName::ViewUrlChanged | EventName::ViewCrashed => Some((
            event.name,
            event.payload.get("view").and_then(Value::as_str)?,
        )),
        EventName::ViewLoadChanged
        | EventName::Command
        | EventName::PromptInput
        | EventName::TabClick
        | EventName::WindowResized
        | EventName::ViewPermissionDecision
        | EventName::ViewShow
        | EventName::ViewHide
        | EventName::ViewSuspend
        | EventName::ViewResume
        | EventName::ViewFocus
        | EventName::KeymapChanged
        | EventName::FacesChanged
        | EventName::ChromeLayout
        | EventName::ChromeModeLine
        | EventName::ChromeRows
        | EventName::TabStrip
        | EventName::Prompt
        | EventName::PromptClose => None,
        // A page may ask for two tabs faster than the core reads them, so a
        // request is its own entry: replacing the first with the second would
        // silently drop a tab the person clicked.  A permission request is reliable
        // for the same reason: replacing one waiting prompt with another would leave
        // a page holding a callback nobody answers (M6-01c).  `view.hide` and
        // `view.permission-decision` are the core's to send and never reach this
        // outbox, but the names are still in the schema's list and the match is
        // exhaustive.
        EventName::ViewNewTabRequest | EventName::ViewContextMenu => None,
        EventName::ViewPermissionRequest => None,
        // A find's report echoes the query it belongs to, so the core can drop the
        // one it has typed past itself: coalescing here by view would replace a
        // report for one query with a report for another, and two integers are
        // cheaper than a rule the core already implements (M2-04).  The schema
        // permits coalescing it, which is what makes that a choice and not a duty.
        EventName::ViewFindChanged => None,
        // A job's progress is a fact like a title: only the newest one for a job is
        // worth drawing, so an undelivered one is replaced (M3-09).
        EventName::JobProgress => Some((
            event.name,
            event.payload.get("job").and_then(Value::as_str)?,
        )),
        // A job's end is reliable: dropping it would leave a job on screen forever.
        // One per job, so it needs no coalescing key.
        EventName::JobFinished => None,
        // A download's progress is a fact like a job's: only the newest byte count for
        // one download is worth drawing, so an undelivered one is replaced (M4-09).
        EventName::DownloadProgress => Some((
            event.name,
            event.payload.get("download").and_then(Value::as_str)?,
        )),
        // A download's end is reliable for the same reason a job's is: a dropped one
        // leaves a row downloading forever.
        EventName::DownloadFinished => None,
        // `tree.append` is the core telling the host to write its index (M4-03).  It is
        // the core's event and never this outbox's -- it has no view to draw and no
        // window to show it -- but the name is in the schema's list, so the match says
        // so rather than falling through.
        EventName::TreeAppend => None,
    }
}

/// Pump the browser on the frame clock, coalescing the view reports it queued and
/// sending the core what it has room for.
///
/// This is the other half of the serving loop: requests are answered as they arrive, and
/// this future is what makes a load's progress reach the core while the core is waiting
/// for an event.  Without it, `view.command navigate` would have to wait for the whole
/// load and carry its events back in the answer, and a `C-g` pressed during that wait
/// could not reach the core until it was over -- the one moment `stop` exists for.  A
/// windowed session also feeds this clock the page input the window collected, because
/// the engine's frames and its input are the same wall-clock work (ADR-044, ADR-045).
///
/// The browser's own 64-event `pending` list bounds one view between two ticks; this
/// pump coalesces what it takes into [`Outbox`] and hands it to the core through a
/// bounded channel, so a core that stops reading cannot grow the host's memory.
async fn pump(
    browser: &RefCell<Browser>,
    jobs: &Jobs,
    outgoing: &tokio::sync::mpsc::Sender<Outgoing>,
    mut inputs: Option<tokio::sync::mpsc::UnboundedReceiver<WindowInput>>,
) {
    let mut outbox = Outbox::new(OUTGOING_EVENTS);
    let mut interval = tokio::time::interval(FRAME_INTERVAL);
    loop {
        interval.tick().await;
        let mut browser = browser.borrow_mut();
        // The window's events are drained before the frame's tick, for the same
        // clock and the same reason: both are things the window did between two
        // requests, and a page that is being typed into deserves the latency a
        // frame gets (ADR-045).  A wheel or a scroll in flight added here takes
        // its first eased step in the tick below, and a view that is gone drops
        // its events in `Browser::input`; nothing here needs the outcome.
        if let Some(inputs) = inputs.as_mut() {
            while let Ok(input) = inputs.try_recv() {
                match input {
                    WindowInput::Page(input) => browser.input(&input),
                    WindowInput::PromptRow(id) => {
                        browser.prompt_row(&id);
                    }
                    WindowInput::PromptHover(id) => {
                        browser.prompt_hover(&id);
                    }
                    WindowInput::PromptOutside => {
                        browser.prompt_outside();
                    }
                    WindowInput::TabClick {
                        id,
                        action,
                        target,
                        placement,
                    } => {
                        browser.tab_click(id, action, target, placement);
                    }
                    WindowInput::NewTab => {
                        browser.new_tab();
                    }
                    WindowInput::Back => {
                        browser.navigate_back();
                    }
                    WindowInput::Forward => {
                        browser.navigate_forward();
                    }
                    WindowInput::Display(display) => {
                        browser.display_changed(display);
                    }
                    WindowInput::Resized { width, height } => {
                        browser.window_resized(width, height);
                    }
                }
            }
        }
        browser.tick();
        for event in browser.take_events() {
            outbox.push(event);
        }
        // The jobs' children are read on the same clock, and for the same reason: a
        // progress line is something that happened between two requests (M3-09).
        for (name, payload) in jobs.tick() {
            outbox.push(Outgoing::new(name, payload));
        }
        outbox.flush(outgoing);
    }
}

/// Answer one handshaken core until the connection ends.
///
/// The caller has already accepted the connection and printed who connected, which is
/// the whole reason the ipc crate hands the identity out of `accept`: a line printed at
/// the first request would report a connection that had not been made yet at the moment
/// it was reported.
async fn serve(
    accepted: Accepted,
    browser: &RefCell<Browser>,
    index: &Index,
    jobs: &Jobs,
    commands: Option<tokio::sync::mpsc::UnboundedReceiver<Outgoing>>,
    reports: Option<tokio::sync::mpsc::Receiver<Outgoing>>,
) -> Result<Served, HostError> {
    // The browser belongs to the caller, which is what lets a windowed session's frame
    // ticker reach it between requests ([`run_windowed`]).  Neither borrow outlives its
    // closure, so the cell is only ever borrowed for the length of one message.
    let mut events = Vec::new();
    accepted
        .serve_with_notifications_and_commands(
            |_peer, method, params, outgoing| {
                // The queue is the transport's, so a request that fails still sends
                // whatever it had already queued: an error is not a reason to lose the
                // events of the call that produced it.
                events.append(outgoing);
                answer(
                    &mut browser.borrow_mut(),
                    index,
                    jobs,
                    method,
                    params,
                    outgoing,
                )
            },
            // Two addressees, and the name decides which: a node of one of the core's
            // trees belongs to the derived index (M4-03), and everything else the core
            // states -- its layout, focus, keymap, strip, prompt -- belongs to the
            // browser.  An event neither can apply is still an error that ends the
            // connection, which is why this returns the answer rather than dropping it.
            |name, payload| match name {
                EventName::TreeAppend => index.append(&payload),
                other => browser.borrow_mut().apply_event(other, &payload),
            },
            commands,
            reports,
        )
        .await
        .map_err(HostError::Serve)
}

/// Remove the socket file, saying so if it will not go.
///
/// A missing file is not an error: the launcher may have got there first, and a
/// host that never bound has nothing to remove.
fn remove_socket(endpoint: &Endpoint) {
    let path = endpoint.path();
    match std::fs::remove_file(path) {
        Ok(()) => {}
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => eprintln!(
            "{NAME}: the socket {} could not be removed: {error}",
            path.display()
        ),
    }
}

/// Why the host stopped serving, or never started.
///
/// Two variants, because the two things that can go wrong are the two halves of
/// the transport: the socket could not be created, or the peer/socket failed
/// afterwards.  Anything finer is already a variant inside the ipc crate's own
/// error types, which is where a caller looks for it.
#[derive(Debug)]
pub enum HostError {
    /// The socket could not be bound at the endpoint's path.
    Bind(BindError),
    /// Accepting the core, handshaking with it, or answering it failed.
    Serve(ServeError),
}

impl From<HandshakeError> for HostError {
    /// A handshake that did not complete is a serving failure.
    ///
    /// The conversion is what lets [`run`] use `?` on `Listener::accept`, whose
    /// own error is a [`HandshakeError`].  Everything the accept can fail with --
    /// a wrong token, a peer that never said `hello`, a version this host does not
    /// speak, and now also a socket that broke during the accept, which arrives as
    /// `HandshakeError::Io` -- therefore reaches `main` as one
    /// [`HostError::Serve`], so the exit code and the sentence stay what they were
    /// before this host accepted the connection itself.
    fn from(error: HandshakeError) -> Self {
        Self::Serve(ServeError::from(error))
    }
}

impl std::fmt::Display for HostError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Bind(error) => write!(formatter, "{error}"),
            Self::Serve(error) => write!(formatter, "{error}"),
        }
    }
}

impl std::error::Error for HostError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Bind(error) => Some(error),
            Self::Serve(error) => Some(error),
        }
    }
}

/// The host's policy: `quit` is a quit, the three view methods belong to the
/// browser, and the tree methods belong to the derived index.
///
/// This module still owns the *answer* and not the work: `Browser` ([`crate::browser`])
/// owns the views and the engine, [`Index`] owns the database, and this function is
/// what turns their answers into the protocol's.  `quit` reads no parameters: a quit
/// that carried them would still be a quit, and inventing an interface for them now is
/// the guess this project refuses.
fn answer(
    browser: &mut Browser,
    index: &Index,
    jobs: &Jobs,
    method: Method,
    params: Value,
    events: &mut Vec<Outgoing>,
) -> Result<Value, ErrorBody> {
    match method {
        Method::Quit => Ok(json!({})),
        Method::ViewCreate => browser.create_from(&params),
        Method::ViewCommand => browser.command(&params, events),
        Method::ViewDestroy => browser.destroy(&params),
        Method::TreeSubtree => index.subtree(&params),
        Method::TreeSiblings => index.siblings(&params),
        Method::TreeSearch => index.search(&params),
        Method::TreeRebuild => index.rebuild(&params),
        Method::JobStart => jobs.start(&params),
        Method::JobCancel => jobs.cancel(&params),
        // The download table is the browser's, not the serving loop's: it is the engine
        // control plane's state, and the engine's reports enter it on the frame tick
        // (M4-09).
        Method::DownloadCancel => browser.download_cancel(&params),
        Method::DownloadOpen => browser.download_open(&params),
        Method::DownloadReveal => browser.download_reveal(&params),
        Method::PolicySet => browser.set_policy(&params),
    }
}

/// One observation line, from the browser's printer: the module has one, so a line
/// from the host and a line from the browser cannot be spelled two ways.
use crate::browser::announce;

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::path::PathBuf;
    use std::time::Duration;

    use anansi_engine_mock::{MockEngine, Received, Script};
    // The trait, for the three questions the tests ask the seam directly: the
    // listener they bind and the stream they connect are the platform's answers.
    use anansi_ipc::transport::{Listener, connect_as};
    use anansi_ipc::{
        Client, Connection, Deadline, Endpoint, EventName, Message, Method, Outgoing,
        PROTOCOL_VERSION, Served,
    };
    use anansi_platform::Platform as _;
    use anansi_view::{Engine as _, KeyEvent, Modifiers, ViewId};
    use serde_json::json;

    use super::{HANDSHAKE_TIMEOUT, OUTGOING_EVENTS, Outbox, pump, serve};
    use crate::browser::{Browser, Engines};
    use crate::jobs::Jobs;
    use crate::platform::platform;
    use crate::store::Index;
    use anansi_chrome::{PageEvent, PageInput};

    fn socket_path() -> PathBuf {
        let path = std::env::temp_dir().join(format!(
            "anansi-serve-key-{}-{}.sock",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .expect("the clock is after the epoch")
                .as_nanos()
        ));
        let _ = std::fs::remove_file(&path);
        path
    }

    /// An index handle for a session whose tests never send a tree message.
    ///
    /// The store is opened by the first tree message and never before, so naming a
    /// path here creates no file: these tests are about the view plane, and the index
    /// is a parameter of the serving loop whether or not a test touches it.
    fn unused_index() -> Index {
        Index::new(std::env::temp_dir().join("anansi-serve-unused-index.sqlite"))
    }

    #[tokio::test]
    async fn a_page_key_crosses_the_serving_loop_as_a_command() {
        // The missing join between the three boundary tests: a real socket, the
        // host's serving loop, the browser the window's frame ticker calls, and the
        // command channel that carries a routed key while the core waits.
        let path = socket_path();
        let endpoint =
            Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
        let listener = Listener::bind(&endpoint, &platform()).expect("the test socket must bind");
        let browser = RefCell::new(Browser::with_sink(
            Engines::Mock(MockEngine::new(Script::new().answering_any_url())),
            None,
            None,
        ));
        let (commands, command_events) = tokio::sync::mpsc::unbounded_channel();
        browser.borrow_mut().set_command_sink(commands);

        let server = async {
            let accepted = listener
                .accept(HANDSHAKE_TIMEOUT)
                .await
                .expect("the core must connect");
            serve(
                accepted,
                &browser,
                &unused_index(),
                &Jobs::new(),
                Some(command_events),
                None,
            )
            .await
        };
        let core = async {
            let mut connection = Connection::new(
                platform()
                    .connect_local_stream(&path)
                    .await
                    .expect("the test core must connect"),
            );
            connection
                .send(&Message::Hello {
                    protocol: PROTOCOL_VERSION,
                    name: "anansi-core-test".to_owned(),
                    version: "0.2.1".to_owned(),
                    token: endpoint.token().to_owned(),
                })
                .await
                .expect("the hello must be writable");
            let ack = connection
                .recv(Deadline::after(HANDSHAKE_TIMEOUT))
                .await
                .expect("the host must answer the hello");
            assert!(matches!(ack, Message::HelloAck { .. }));

            // The core's first line gives the host the grammar, then a request makes
            // the host create the view the key names.  The response is the barrier:
            // the keymap is applied before it can arrive.
            connection
                .send(&Message::Event {
                    name: EventName::KeymapChanged,
                    payload: json!({
                        "event": "keymap.changed",
                        "mode": "normal",
                        "bindings": { "g": "reload" },
                        "prefixes": [],
                        "passthrough": [],
                        "leader": "ESC"
                    }),
                })
                .await
                .expect("the keymap must be writable");
            connection
                .send(&Message::Request {
                    id: 1,
                    method: Method::ViewCreate,
                    params: json!({ "buffer": "b1", "engine": "mock" }),
                })
                .await
                .expect("view.create must be writable");
            let created = connection
                .recv(Deadline::after(HANDSHAKE_TIMEOUT))
                .await
                .expect("view.create must be answered");
            assert!(matches!(created, Message::Response { id: 1, .. }));

            // The window's frame ticker does exactly this call; the browser routes g
            // through the keymap and queues the command for the serving loop.
            browser.borrow_mut().input(&PageInput::new(
                ViewId::new(1),
                PageEvent::Key(KeyEvent::pressed("g")),
            ));
            let command = connection
                .recv(Deadline::after(HANDSHAKE_TIMEOUT))
                .await
                .expect("the routed command must cross the socket");
            match command {
                Message::Event { name, payload } => {
                    assert_eq!(name, EventName::Command);
                    assert_eq!(payload["command"], "reload");
                    assert_eq!(payload["sequence"], "g");
                }
                other => panic!("expected the routed command, got {other:?}"),
            }

            connection
                .send(&Message::Request {
                    id: 2,
                    method: Method::Quit,
                    params: json!({}),
                })
                .await
                .expect("quit must be writable");
            let quit = connection
                .recv(Deadline::after(HANDSHAKE_TIMEOUT))
                .await
                .expect("quit must be answered");
            assert!(matches!(quit, Message::Response { id: 2, .. }));
        };

        let (served, ()) = tokio::join!(server, core);
        assert!(
            matches!(served, Ok(Served::Quit)),
            "the host must end on quit, got {served:?}"
        );
        let _ = std::fs::remove_file(&path);
    }

    #[tokio::test]
    async fn c_g_stops_a_held_load_through_the_serving_loop() {
        // The public stop path, one layer beyond the direct Browser test: the real
        // socket, the real serving loop, the real host key routing, and a load the
        // engine holds open until the stop arrives.  The core is the test's client,
        // because what a real core does with the command event is proved by the
        // Veritas C-g test; what this test adds is that the event, the stop request
        // and the load's end all reach their next hop without losing their order.
        let path = socket_path();
        let endpoint =
            Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
        let listener = Listener::bind(&endpoint, &platform()).expect("the test socket must bind");
        let engine = MockEngine::new(Script::new().answering_any_url());
        let control = engine.clone();
        let browser = RefCell::new(Browser::with_sink(Engines::Mock(engine), None, None));
        browser
            .borrow_mut()
            .apply_event(
                EventName::KeymapChanged,
                &json!({
                    "event": "keymap.changed",
                    "mode": "normal",
                    "bindings": { "C-g": "stop" },
                    "prefixes": [],
                    "passthrough": [],
                    "leader": "ESC"
                }),
            )
            .expect("the test keymap is valid");
        let (commands, command_events) = tokio::sync::mpsc::unbounded_channel();
        browser.borrow_mut().set_command_sink(commands);
        let (reports, report_events) = tokio::sync::mpsc::channel(OUTGOING_EVENTS);
        let jobs = Jobs::new();
        let pump = pump(&browser, &jobs, &reports, None);

        let server = async {
            let accepted = listener
                .accept(HANDSHAKE_TIMEOUT)
                .await
                .expect("the core must connect");
            serve(
                accepted,
                &browser,
                &unused_index(),
                &jobs,
                Some(command_events),
                Some(report_events),
            )
            .await
        };
        let core = async {
            let connection = connect_as(
                &platform(),
                &endpoint,
                "anansi-core-test",
                "0.2.1",
                HANDSHAKE_TIMEOUT,
            )
            .await
            .expect("the host must complete the handshake");
            let mut client = Client::new(connection);
            let created = client
                .request(
                    Method::ViewCreate,
                    json!({ "buffer": "b1", "engine": "mock" }),
                    HANDSHAKE_TIMEOUT,
                )
                .await
                .expect("view.create must be answered");
            let handle = created["view"]
                .as_str()
                .expect("view.create names the view")
                .to_owned();
            let id = ViewId::new(1);
            control
                .hold_load(id)
                .expect("the attached view's next load can be held");
            let answer = client
                .request(
                    Method::ViewCommand,
                    json!({
                        "view": handle,
                        "command": "navigate",
                        "arguments": { "url": "https://example.org/" }
                    }),
                    HANDSHAKE_TIMEOUT,
                )
                .await
                .expect("navigate must be accepted before its load ends");
            assert_eq!(
                answer,
                json!({}),
                "navigate answers as soon as it is accepted"
            );

            loop {
                let (name, payload) = client
                    .next_event(HANDSHAKE_TIMEOUT)
                    .await
                    .expect("the load's started event must be pushed");
                if name == EventName::ViewLoadChanged && payload["state"] == "started" {
                    break;
                }
            }

            // What the window does when it sees the key, through the real router.
            let c_g = KeyEvent::pressed("g").with_modifiers(Modifiers::NONE.with_control());
            browser
                .borrow_mut()
                .input(&PageInput::new(id, PageEvent::Key(c_g)));

            let command = loop {
                let (name, payload) = client
                    .next_event(HANDSHAKE_TIMEOUT)
                    .await
                    .expect("the routed key must cross the socket");
                match name {
                    EventName::Command => break payload,
                    EventName::ViewLoadChanged if payload["state"] == "finished" => {
                        panic!("the held load finished before the stop arrived: {payload}")
                    }
                    _ => continue,
                }
            };
            assert_eq!(command["command"], "stop");

            let answer = client
                .request(
                    Method::ViewCommand,
                    json!({"view": handle, "command": "stop", "arguments": {}}),
                    HANDSHAKE_TIMEOUT,
                )
                .await
                .expect("stop must be accepted while the load is held");
            assert_eq!(answer, json!({}));
            assert!(
                control
                    .record()
                    .entries()
                    .contains(&Received::Stopped { view: id }),
                "the held load reached the engine as a stop, got {:?}",
                control.record()
            );

            loop {
                let (name, payload) = client
                    .next_event(HANDSHAKE_TIMEOUT)
                    .await
                    .expect("the stopped load's end must be pushed");
                if name == EventName::ViewLoadChanged && payload["state"] == "finished" {
                    assert_eq!(payload["url"], "https://example.org/");
                    break;
                }
            }

            client
                .request(Method::Quit, json!({}), HANDSHAKE_TIMEOUT)
                .await
                .expect("quit must be answered");
        };

        let (served, ()) = tokio::select! {
            result = async { tokio::join!(server, core) } => result,
            () = pump => unreachable!("the frame pump is an endless clock"),
        };
        assert!(
            matches!(served, Ok(Served::Quit)),
            "the host must end on quit, got {served:?}"
        );
        let _ = std::fs::remove_file(&path);
    }

    #[tokio::test]
    async fn a_title_and_url_burst_crosses_the_serving_loop_coalesced() {
        // The same burst as the pump test, one layer further: the real socket and the
        // real serving loop.  The core must see only the newest title and URL for the
        // view, in order, and the whole burst must fit the report handoff's bound.
        let path = socket_path();
        let endpoint =
            Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
        let listener = Listener::bind(&endpoint, &platform()).expect("the test socket must bind");
        let engine = MockEngine::new(Script::new().answering_any_url());
        let mut control = engine.clone();
        let browser = RefCell::new(Browser::with_sink(Engines::Mock(engine), None, None));
        let (reports, report_events) = tokio::sync::mpsc::channel(OUTGOING_EVENTS);
        let jobs = Jobs::new();
        let pump = pump(&browser, &jobs, &reports, None);

        let server = async {
            let accepted = listener
                .accept(HANDSHAKE_TIMEOUT)
                .await
                .expect("the core must connect");
            serve(
                accepted,
                &browser,
                &unused_index(),
                &jobs,
                None,
                Some(report_events),
            )
            .await
        };
        let core = async {
            let connection = connect_as(
                &platform(),
                &endpoint,
                "anansi-core-test",
                "0.2.1",
                HANDSHAKE_TIMEOUT,
            )
            .await
            .expect("the host must complete the handshake");
            let mut client = Client::new(connection);
            client
                .request(
                    Method::ViewCreate,
                    json!({ "buffer": "b1", "engine": "mock" }),
                    HANDSHAKE_TIMEOUT,
                )
                .await
                .expect("view.create must be answered");
            for number in 0..100 {
                control
                    .navigate(ViewId::new(1), &format!("https://example.org/{number}"))
                    .expect("the mock engine must navigate its view");
            }

            let mut titles = 0;
            let mut urls = 0;
            let mut total = 0;
            loop {
                let (name, payload) = client
                    .next_event(HANDSHAKE_TIMEOUT)
                    .await
                    .expect("the host must push the burst");
                total += 1;
                match name {
                    EventName::ViewTitleChanged => {
                        titles += 1;
                        assert_eq!(payload["title"], json!("https://example.org/99"));
                    }
                    EventName::ViewUrlChanged => {
                        urls += 1;
                        assert_eq!(payload["url"], json!("https://example.org/99"));
                    }
                    EventName::ViewLoadChanged
                        if payload["state"] == "finished"
                            && payload["url"] == "https://example.org/99" =>
                    {
                        break;
                    }
                    _ => {}
                }
                assert!(
                    total <= 2 * OUTGOING_EVENTS,
                    "the burst must stay bounded, got {total} reports"
                );
            }
            assert_eq!(titles, 1);
            assert_eq!(urls, 1);
            assert!(total <= OUTGOING_EVENTS, "the burst fit its bound: {total}");

            client
                .request(Method::Quit, json!({}), HANDSHAKE_TIMEOUT)
                .await
                .expect("quit must be answered");
        };

        let (served, ()) = tokio::select! {
            result = async { tokio::join!(server, core) } => result,
            () = pump => unreachable!("the frame pump is an endless clock"),
        };
        assert!(
            matches!(served, Ok(Served::Quit)),
            "the host must end on quit, got {served:?}"
        );
        let _ = std::fs::remove_file(&path);
    }

    #[tokio::test]
    async fn a_tree_append_event_reaches_the_index_and_the_queries_answer_it() {
        // The wiring M4-03 adds to the serving loop, at the layer that only a real
        // socket can prove: an event the core sends is applied to the derived index
        // (it has no id, so the *next* request is what shows it arrived), and the
        // three queries answer from the rows it wrote.  The request must be answered
        // after the event that filled it, which is why the two are sent in that order
        // and read back in that order.
        let path = socket_path();
        let endpoint =
            Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
        let listener = Listener::bind(&endpoint, &platform()).expect("the test socket must bind");
        let database = path.with_extension("sqlite");
        let _ = std::fs::remove_file(&database);
        let browser = RefCell::new(Browser::with_sink(
            Engines::Mock(MockEngine::new(Script::new().answering_any_url())),
            None,
            None,
        ));
        let index = Index::new(database.clone());
        let jobs = Jobs::new();

        let server = async {
            let accepted = listener
                .accept(HANDSHAKE_TIMEOUT)
                .await
                .expect("the core must connect");
            serve(accepted, &browser, &index, &jobs, None, None).await
        };
        let core = async {
            let mut connection = Connection::new(
                platform()
                    .connect_local_stream(&path)
                    .await
                    .expect("the test core must connect"),
            );
            connection
                .send(&Message::Hello {
                    protocol: PROTOCOL_VERSION,
                    name: "anansi-core-test".to_owned(),
                    version: "0.2.1".to_owned(),
                    token: endpoint.token().to_owned(),
                })
                .await
                .expect("the hello must be writable");
            let ack = connection
                .recv(Deadline::after(HANDSHAKE_TIMEOUT))
                .await
                .expect("the host must answer the hello");
            assert!(matches!(ack, Message::HelloAck { .. }));

            connection
                .send(&Message::Event {
                    name: EventName::TreeAppend,
                    payload: json!({
                        "event": "tree.append",
                        "tree": "visit",
                        "nodes": [
                            [1, null, "https://example.org/", null, "Example", 10, "chromium", 1],
                            [2, 1, "https://example.org/lisp", null, "A Lisp browser", 11,
                             "chromium", 1]
                        ]
                    }),
                })
                .await
                .expect("the append must be writable");

            connection
                .send(&Message::Request {
                    id: 1,
                    method: Method::TreeSearch,
                    params: json!({ "tree": "visit", "query": "lisp", "limit": 10 }),
                })
                .await
                .expect("tree.search must be writable");
            let search = connection
                .recv(Deadline::after(HANDSHAKE_TIMEOUT))
                .await
                .expect("tree.search must be answered");
            match search {
                Message::Response {
                    id: 1,
                    result: Ok(value),
                } => {
                    assert_eq!(
                        value["rows"][0]["id"],
                        json!(2),
                        "the match is the Lisp page"
                    );
                    assert_eq!(value["rows"][0]["title"], json!("A Lisp browser"));
                }
                other => panic!("expected the search's answer, got {other:?}"),
            }

            connection
                .send(&Message::Request {
                    id: 2,
                    method: Method::TreeSubtree,
                    params: json!({ "tree": "visit", "id": 1 }),
                })
                .await
                .expect("tree.subtree must be writable");
            let subtree = connection
                .recv(Deadline::after(HANDSHAKE_TIMEOUT))
                .await
                .expect("tree.subtree must be answered");
            match subtree {
                Message::Response {
                    id: 2,
                    result: Ok(value),
                } => {
                    assert_eq!(
                        value["nodes"],
                        json!([
                            [
                                1,
                                null,
                                "https://example.org/",
                                null,
                                "Example",
                                10,
                                "chromium",
                                1
                            ],
                            [
                                2,
                                1,
                                "https://example.org/lisp",
                                null,
                                "A Lisp browser",
                                11,
                                "chromium",
                                1
                            ]
                        ]),
                        "the branch comes back as the tuples it was sent as"
                    );
                }
                other => panic!("expected the subtree's answer, got {other:?}"),
            }

            connection
                .send(&Message::Request {
                    id: 3,
                    method: Method::Quit,
                    params: json!({}),
                })
                .await
                .expect("quit must be writable");
            let quit = connection
                .recv(Deadline::after(HANDSHAKE_TIMEOUT))
                .await
                .expect("quit must be answered");
            assert!(matches!(quit, Message::Response { id: 3, .. }));
        };

        let (served, ()) = tokio::join!(server, core);
        assert!(
            matches!(served, Ok(Served::Quit)),
            "the host must end on quit, got {served:?}"
        );
        assert!(
            database.is_file(),
            "the event created the index it was applied to"
        );
        let _ = std::fs::remove_file(&database);
        let _ = std::fs::remove_file(&path);
    }

    fn load(view: &str, state: &str) -> Outgoing {
        Outgoing::new(
            EventName::ViewLoadChanged,
            json!({ "view": view, "state": state, "url": "https://example.org/" }),
        )
    }

    fn title(view: &str, number: usize) -> Outgoing {
        Outgoing::new(
            EventName::ViewTitleChanged,
            json!({ "view": view, "title": format!("title-{number}") }),
        )
    }

    fn url(view: &str, number: usize) -> Outgoing {
        Outgoing::new(
            EventName::ViewUrlChanged,
            json!({ "view": view, "url": format!("https://example.org/{number}") }),
        )
    }

    fn crash(view: &str, reason: &str) -> Outgoing {
        Outgoing::new(
            EventName::ViewCrashed,
            json!({ "view": view, "reason": reason }),
        )
    }

    #[test]
    fn a_crash_survives_a_full_queue_of_unrelated_page_chatter() {
        // The crash report is the feature's only delivery path: if a burst of titles
        // from another view could push it out, the core would never show the crash
        // page.  A full outbox makes room by dropping the oldest non-crash report.
        let mut outbox = Outbox::new(4);
        outbox.push(crash("view-a", "the renderer process was killed"));
        for number in 0..10 {
            outbox.push(title("view-b", number));
        }
        let reports = outbox.drain();
        // Ten titles for one view coalesce to one, so the queue holds the crash and
        // that newest title, not one report per title.
        assert_eq!(reports.len(), 2);
        assert!(
            reports
                .iter()
                .any(|report| report.name == EventName::ViewCrashed
                    && report.payload["view"] == json!("view-a")),
            "the crash must still be queued: {reports:?}"
        );
        assert_eq!(
            reports.last().expect("the newest report").payload["title"],
            json!("title-9")
        );
    }

    #[test]
    fn only_a_queue_full_of_crashes_evicts_a_crash() {
        // With every slot taken by a different view's crash there is no non-crash
        // report to drop; the oldest crash is the one that goes, so the newest still
        // fits and the bound holds.
        let mut outbox = Outbox::new(2);
        outbox.push(crash("view-a", "first"));
        outbox.push(crash("view-b", "second"));
        outbox.push(crash("view-c", "third"));
        let reports = outbox.drain();
        assert_eq!(reports.len(), 2);
        assert_eq!(reports[0].payload["view"], json!("view-b"));
        assert_eq!(reports[1].payload["view"], json!("view-c"));
    }

    #[test]
    fn a_later_crash_supersedes_an_undelivered_one_for_the_same_view() {
        // The core needs to know a view ended and the newest reason; a second crash
        // for that view before the first was delivered makes the first's reason stale.
        // A different view's crash is its own report and keeps its place.
        let mut outbox = Outbox::new(8);
        outbox.push(crash("view-a", "the first termination"));
        outbox.push(crash("view-b", "another view"));
        outbox.push(crash("view-a", "the second termination"));
        let reports = outbox.drain();
        assert_eq!(reports.len(), 2);
        assert_eq!(reports[0].name, EventName::ViewCrashed);
        assert_eq!(reports[0].payload["view"], json!("view-b"));
        assert_eq!(reports[1].name, EventName::ViewCrashed);
        assert_eq!(reports[1].payload["view"], json!("view-a"));
        assert_eq!(
            reports[1].payload["reason"],
            json!("the second termination")
        );
    }

    #[test]
    fn load_transitions_keep_their_order_within_one_tick() {
        // A load can start and finish between two frames.  Collapsing the two into
        // "finished" would hide the beginning from the core, so the outbox keeps both
        // and still bounds how many can wait.
        let mut outbox = Outbox::new(8);
        outbox.push(load("view", "started"));
        outbox.push(load("view", "finished"));
        let reports = outbox.drain();
        assert_eq!(reports.len(), 2);
        assert_eq!(reports[0].payload["state"], json!("started"));
        assert_eq!(reports[1].payload["state"], json!("finished"));
    }

    #[tokio::test]
    async fn a_renderer_crash_from_the_engine_crosses_the_pump_as_view_crashed() {
        // The conformance suite proves Chromium reports a real renderer death; this
        // test proves the next hop, which only the scripted double can drive without
        // an engine: `MockEngine::crash' queues `ViewEvent::Crashed', one browser tick
        // takes it, and the frame pump sends the core `view.crashed' with the reason.
        let engine = MockEngine::new(Script::new().answering_any_url());
        let control = engine.clone();
        let browser = RefCell::new(Browser::with_sink(Engines::Mock(engine), None, None));
        browser
            .borrow_mut()
            .create()
            .expect("the mock engine must attach a view");
        control
            .crash(ViewId::new(1), "the renderer process was killed")
            .expect("the mock engine must crash its view");
        browser.borrow_mut().tick();

        let (outgoing, mut received) = tokio::sync::mpsc::channel(OUTGOING_EVENTS);
        let jobs = Jobs::new();
        let pump = pump(&browser, &jobs, &outgoing, None);
        let collect = async {
            loop {
                let report = received
                    .recv()
                    .await
                    .expect("the pump must send the crash report");
                if report.name == EventName::ViewCrashed {
                    break report;
                }
            }
        };
        let report = tokio::time::timeout(Duration::from_secs(1), async {
            tokio::select! {
                () = pump => unreachable!("the frame pump is an endless clock"),
                report = collect => report,
            }
        })
        .await
        .expect("the crash must reach the core in time");

        assert_eq!(
            report.payload["reason"],
            json!("the renderer process was killed")
        );
        assert!(
            report.payload["view"].as_str().is_some(),
            "the crash must name the view it belongs to: {report:?}"
        );
    }

    #[tokio::test]
    async fn the_pump_coalesces_a_title_and_url_burst_before_the_core_reads_it() {
        // The production path, not only the outbox: a mock engine queues a hundred
        // navigations, one browser tick takes the last 64 reports its per-view pending
        // list holds, and the frame pump must coalesce their title and URL reports into
        // one each while keeping the load transitions.  The core sees one latest title,
        // one latest URL, ordered load endpoints, and a bounded total -- not the 400 the
        // engine produced or the 64 the browser held.
        let engine = MockEngine::new(Script::new().answering_any_url());
        let mut control = engine.clone();
        let browser = RefCell::new(Browser::with_sink(Engines::Mock(engine), None, None));
        browser
            .borrow_mut()
            .create()
            .expect("the mock engine must attach a view");
        for number in 0..100 {
            control
                .navigate(ViewId::new(1), &format!("https://example.org/{number}"))
                .expect("the mock engine must navigate its view");
        }
        browser.borrow_mut().tick();

        let (outgoing, mut received) = tokio::sync::mpsc::channel(OUTGOING_EVENTS);
        let jobs = Jobs::new();
        let pump = pump(&browser, &jobs, &outgoing, None);
        let collect = async {
            let mut reports = Vec::new();
            loop {
                reports.push(
                    received
                        .recv()
                        .await
                        .expect("the pump must send the coalesced burst"),
                );
                let latest = json!("https://example.org/99");
                let seen_title = reports.iter().any(|report| {
                    report.name == EventName::ViewTitleChanged && report.payload["title"] == latest
                });
                let seen_url = reports.iter().any(|report| {
                    report.name == EventName::ViewUrlChanged && report.payload["url"] == latest
                });
                let seen_finished = reports.iter().any(|report| {
                    report.name == EventName::ViewLoadChanged
                        && report.payload["state"] == "finished"
                        && report.payload["url"] == latest
                });
                if seen_title && seen_url && seen_finished {
                    break;
                }
                assert!(
                    reports.len() <= 2 * OUTGOING_EVENTS,
                    "the burst must stay bounded, got {} reports",
                    reports.len()
                );
            }
            reports
        };
        let reports = tokio::time::timeout(Duration::from_secs(1), async {
            tokio::select! {
                () = pump => unreachable!("the frame pump is an endless clock"),
                reports = collect => reports,
            }
        })
        .await
        .expect("the coalesced burst must reach the core in time");

        assert!(reports.len() <= 2 * OUTGOING_EVENTS);
        let titles: Vec<_> = reports
            .iter()
            .filter(|report| report.name == EventName::ViewTitleChanged)
            .collect();
        let urls: Vec<_> = reports
            .iter()
            .filter(|report| report.name == EventName::ViewUrlChanged)
            .collect();
        assert_eq!(titles.len(), 1);
        assert_eq!(urls.len(), 1);
        assert_eq!(titles[0].payload["title"], json!("https://example.org/99"));
        assert_eq!(urls[0].payload["url"], json!("https://example.org/99"));
        assert!(
            reports
                .iter()
                .filter(|report| report.name == EventName::ViewLoadChanged)
                .count()
                >= 2
        );
        assert_eq!(reports[0].payload["state"], json!("started"));
        assert_eq!(
            reports.last().expect("the burst had a last report").payload["state"],
            json!("finished")
        );
    }

    #[test]
    fn a_burst_of_title_and_url_reports_stays_ordered_and_bounded() {
        // Two views rename themselves on every frame.  Each kind of report supersedes
        // the one before it, so only the newest title and URL per view survive, in the
        // order their newest versions arrived -- and the queue never outgrows its limit.
        let mut outbox = Outbox::new(8);
        for number in 0..1_000 {
            outbox.push(title("view-a", number));
            outbox.push(url("view-a", number));
            outbox.push(title("view-b", number));
            outbox.push(url("view-b", number));
        }

        assert_eq!(outbox.queue.len(), 4);
        let reports = outbox.drain();
        let names: Vec<_> = reports.iter().map(|report| report.name).collect();
        assert_eq!(
            names,
            [
                EventName::ViewTitleChanged,
                EventName::ViewUrlChanged,
                EventName::ViewTitleChanged,
                EventName::ViewUrlChanged,
            ]
        );
        let views: Vec<_> = reports
            .iter()
            .map(|report| report.payload["view"].as_str().expect("the view"))
            .collect();
        assert_eq!(views, ["view-a", "view-a", "view-b", "view-b"]);
        assert_eq!(reports[0].payload["title"], json!("title-999"));
        assert_eq!(reports[1].payload["url"], json!("https://example.org/999"));
        assert_eq!(reports[2].payload["title"], json!("title-999"));
        assert_eq!(reports[3].payload["url"], json!("https://example.org/999"));

        // A bound smaller than the live reports: both coalescing and eviction happen
        // together, and the latest title and URL still survive.
        let mut tight = Outbox::new(4);
        tight.push(title("view-a", 0));
        tight.push(url("view-a", 0));
        tight.push(title("view-b", 0));
        tight.push(url("view-b", 0));
        tight.push(title("view-a", 1));
        tight.push(url("view-a", 1));
        tight.push(title("view-c", 1));
        tight.push(url("view-c", 1));
        assert_eq!(tight.queue.len(), 4);
        let reports = tight.drain();
        let views: Vec<_> = reports
            .iter()
            .map(|report| report.payload["view"].as_str().expect("the view"))
            .collect();
        assert_eq!(views, ["view-a", "view-a", "view-c", "view-c"]);
        assert_eq!(reports[0].payload["title"], json!("title-1"));
        assert_eq!(reports[1].payload["url"], json!("https://example.org/1"));
        assert_eq!(reports[2].payload["title"], json!("title-1"));
        assert_eq!(reports[3].payload["url"], json!("https://example.org/1"));

        // More distinct views than slots: the oldest report is the one the bound lets
        // go, and the newest reports keep their order.
        let mut wide = Outbox::new(4);
        for number in 0..100 {
            wide.push(title(&format!("view-{number}"), number));
        }
        assert_eq!(wide.queue.len(), 4);
        let drained = wide.drain();
        let views: Vec<_> = drained
            .iter()
            .map(|report| report.payload["view"].as_str().expect("the view"))
            .collect();
        assert_eq!(views, ["view-96", "view-97", "view-98", "view-99"]);
    }

    #[tokio::test]
    async fn a_core_that_stops_reading_cannot_grow_the_outgoing_handoff() {
        // The receiver stands in for a core that never reads: the channel fills to its
        // capacity and the outbox keeps only the newest title and URL.  Both halves stay
        // at their bounds no matter how long the burst runs, and the first reports the
        // core does read are still in arrival order.
        let (sender, mut receiver) = tokio::sync::mpsc::channel(OUTGOING_EVENTS);
        let mut outbox = Outbox::new(OUTGOING_EVENTS);
        for number in 0..1_000 {
            outbox.push(title("view", number));
            outbox.push(url("view", number));
            outbox.flush(&sender);
        }

        assert_eq!(receiver.len(), OUTGOING_EVENTS);
        assert_eq!(outbox.queue.len(), 2);
        assert!(receiver.len() + outbox.queue.len() <= 2 * OUTGOING_EVENTS);

        let first = receiver.try_recv().expect("the first report is waiting");
        let second = receiver.try_recv().expect("the second report is waiting");
        assert_eq!(first.name, EventName::ViewTitleChanged);
        assert_eq!(first.payload["title"], json!("title-0"));
        assert_eq!(second.name, EventName::ViewUrlChanged);
        assert_eq!(second.payload["url"], json!("https://example.org/0"));

        let waiting = outbox.drain();
        assert_eq!(waiting.len(), 2);
        assert_eq!(waiting[0].payload["title"], json!("title-999"));
        assert_eq!(waiting[1].payload["url"], json!("https://example.org/999"));
    }

    #[tokio::test]
    async fn a_job_starts_over_the_wire_and_its_end_reaches_the_core() {
        // The whole M3-09 path, with a real child: the core asks for a job of a kind
        // the table has, the host spawns the program the table names (a shell here,
        // which cannot run the kind's subcommand and so exits non-zero), and the end
        // arrives as one `job.finished` -- status failed, with the child's status and
        // its own line as the reason.
        let path = socket_path();
        let endpoint =
            Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
        let listener = Listener::bind(&endpoint, &platform()).expect("the test socket must bind");
        let browser = RefCell::new(Browser::with_sink(
            Engines::Mock(MockEngine::new(Script::new().answering_any_url())),
            None,
            None,
        ));
        let jobs = Jobs::with_program("/bin/sh");
        let (reports, report_events) = tokio::sync::mpsc::channel(OUTGOING_EVENTS);
        let pump = pump(&browser, &jobs, &reports, None);

        let server = async {
            let accepted = listener
                .accept(HANDSHAKE_TIMEOUT)
                .await
                .expect("the core must connect");
            serve(
                accepted,
                &browser,
                &unused_index(),
                &jobs,
                None,
                Some(report_events),
            )
            .await
        };
        let core = async {
            let connection = connect_as(
                &platform(),
                &endpoint,
                "anansi-core-test",
                "0.2.1",
                HANDSHAKE_TIMEOUT,
            )
            .await
            .expect("the host must complete the handshake");
            let mut client = Client::new(connection);
            let started = client
                .request(
                    Method::JobStart,
                    json!({
                        "kind": "crawl",
                        "arguments": { "url": "https://example.org/" },
                        "budget": { "seconds": 30, "urls": 10 }
                    }),
                    HANDSHAKE_TIMEOUT,
                )
                .await
                .expect("job.start answers");
            let job = started["job"].as_str().expect("job.start answers an id");
            assert!(!job.is_empty(), "the id is the host's");
            // The end is reliable and is the one event this test waits for.
            let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
            loop {
                let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
                let (name, payload) = client
                    .next_event(remaining)
                    .await
                    .expect("the job ends within the test's bound");
                if name == EventName::JobFinished {
                    assert_eq!(payload["job"], job, "the end names the job it ends");
                    assert_eq!(payload["kind"], "crawl");
                    assert_eq!(
                        payload["status"], "failed",
                        "a shell that cannot run the subcommand fails: {payload}"
                    );
                    assert!(
                        payload.get("code").is_some(),
                        "and its exit status comes with it: {payload}"
                    );
                    break;
                }
            }
            client
                .request(Method::Quit, json!({}), HANDSHAKE_TIMEOUT)
                .await
                .expect("the host answers quit");
        };
        tokio::select! {
            served = server => { let _ = served; }
            () = core => {}
            () = pump => unreachable!("the pump is an endless clock"),
        }
        let _ = std::fs::remove_file(&path);
    }

    #[tokio::test]
    async fn a_downloads_progress_and_its_cancelled_end_cross_the_serving_loop() {
        // The whole M4-09 path, over a real socket: the engine starts a download, the
        // frame pump turns its report into `download.progress`, the core asks for a
        // cancellation with `download.cancel`, and the one end it asked for arrives as
        // `download.finished` with status cancelled.  No view is created: a download
        // belongs to the session, and the page that started it may already be gone.
        let path = socket_path();
        let endpoint =
            Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
        let listener = Listener::bind(&endpoint, &platform()).expect("the test socket must bind");
        let engine = MockEngine::new(Script::new().answering_any_url());
        let control = engine.clone();
        let browser = RefCell::new(Browser::with_sink(Engines::Mock(engine), None, None));
        let jobs = Jobs::new();
        let (reports, report_events) = tokio::sync::mpsc::channel(OUTGOING_EVENTS);
        let pump = pump(&browser, &jobs, &reports, None);

        let server = async {
            let accepted = listener
                .accept(HANDSHAKE_TIMEOUT)
                .await
                .expect("the core must connect");
            serve(
                accepted,
                &browser,
                &unused_index(),
                &jobs,
                None,
                Some(report_events),
            )
            .await
        };
        let core = async {
            let connection = connect_as(
                &platform(),
                &endpoint,
                "anansi-core-test",
                "0.2.1",
                HANDSHAKE_TIMEOUT,
            )
            .await
            .expect("the host must complete the handshake");
            let mut client = Client::new(connection);
            let id = control.download("https://example.org/report.pdf", "report.pdf", Some(100));
            let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
            loop {
                let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
                let (name, payload) = client
                    .next_event(remaining)
                    .await
                    .expect("the download reports itself while the core waits");
                if name == EventName::DownloadProgress {
                    assert_eq!(payload["download"], id, "the report names the download");
                    assert_eq!(payload["name"], "report.pdf");
                    assert_eq!(payload["received"], 0);
                    assert_eq!(payload["total"], 100);
                    break;
                }
            }
            client
                .request(
                    Method::DownloadCancel,
                    json!({ "download": id }),
                    HANDSHAKE_TIMEOUT,
                )
                .await
                .expect("download.cancel answers once the engine accepted it");
            let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
            loop {
                let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
                let (name, payload) = client
                    .next_event(remaining)
                    .await
                    .expect("the cancelled download ends within the test's bound");
                if name == EventName::DownloadFinished {
                    assert_eq!(payload["download"], id);
                    assert_eq!(payload["status"], "cancelled");
                    assert!(
                        payload["reason"]
                            .as_str()
                            .is_some_and(|reason| reason.contains("cancel")),
                        "the end says who stopped it: {payload}"
                    );
                    break;
                }
            }
            client
                .request(Method::Quit, json!({}), HANDSHAKE_TIMEOUT)
                .await
                .expect("the host answers quit");
        };
        tokio::select! {
            served = server => { let _ = served; }
            () = core => {}
            () = pump => unreachable!("the pump is an endless clock"),
        }
        let _ = std::fs::remove_file(&path);
    }

    #[tokio::test]
    async fn a_kind_this_host_cannot_run_is_refused_by_name_over_the_wire() {
        let path = socket_path();
        let endpoint =
            Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
        let listener = Listener::bind(&endpoint, &platform()).expect("the test socket must bind");
        let browser = RefCell::new(Browser::with_sink(
            Engines::Mock(MockEngine::new(Script::new().answering_any_url())),
            None,
            None,
        ));
        let jobs = Jobs::new();
        let server = async {
            let accepted = listener
                .accept(HANDSHAKE_TIMEOUT)
                .await
                .expect("the core must connect");
            serve(accepted, &browser, &unused_index(), &jobs, None, None).await
        };
        let core = async {
            let connection = connect_as(
                &platform(),
                &endpoint,
                "anansi-core-test",
                "0.2.1",
                HANDSHAKE_TIMEOUT,
            )
            .await
            .expect("the host must complete the handshake");
            let mut client = Client::new(connection);
            let refusal = client
                .request(
                    Method::JobStart,
                    json!({ "kind": "teleport", "budget": { "seconds": 1, "urls": 1 } }),
                    HANDSHAKE_TIMEOUT,
                )
                .await
                .expect_err("an unknown kind is refused");
            let anansi_ipc::ClientError::Remote(body) = refusal else {
                panic!("an unknown kind is refused by the host: {refusal:?}");
            };
            assert_eq!(body.kind, anansi_ipc::ErrorKind::CapabilityMissing);
            assert!(
                body.message.contains("teleport"),
                "the refusal names the kind: {body:?}"
            );
            client
                .request(Method::Quit, json!({}), HANDSHAKE_TIMEOUT)
                .await
                .expect("the host answers quit");
        };
        tokio::select! {
            served = server => { let _ = served; }
            () = core => {}
        }
        let _ = std::fs::remove_file(&path);
    }
}
