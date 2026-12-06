// navigisto-host -- the host's side of the core/host socket.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Serve mode: the `navigisto-host` program as the IPC server the core connects
//! to (README.org, Section 5.3, and task M0-02 in Section 11).
//!
//! The host owns the socket.  It binds it at the path the launcher put in
//! `NAVIGISTO_IPC_SOCKET`, it accepts exactly one core, it answers that core's
//! requests, it applies the events that core sends, and it stops when the core says
//! `quit` or goes away.  v0 has one connection, because one launcher starts one core
//! and one host (Section 3.2).
//!
//! # Both directions, and which of them is answered
//!
//! A request is answered; an event is not.  The core states two things rather than
//! asking for them -- where a view sits (`view.show`) and which view the keyboard
//! belongs to (`view.focus`), because a frame's layout and its focused window are
//! core state (README.org, Section 4.2, M1-01) -- and those arrive as events, carry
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
//! navigisto-host: listening on /run/user/1000/navigisto/navigisto.sock
//! navigisto-host: core connected (navigisto-core 0.2.0)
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
//! belong to `navigisto_ipc`, and this file is three calls into it.  `accept`
//! hands back the connection *and* a [`Peer`](navigisto_ipc::Peer) -- the name and
//! version the core sent in its `hello` -- which is what makes the second
//! observation line possible without a second handshake beside the real one; and
//! `serve_with_notifications` runs the loop in both directions, so the only host
//! policy in this module is which answer a method gets and which browser call an
//! event becomes.  The token and version checks, the `unknown-method` and
//! `malformed` answers, the size bound and the "answer `quit` before the socket
//! closes" rule are therefore the ones the ipc crate's own tests gate, not a copy
//! of them that could drift.

use std::cell::RefCell;
use std::io;
use std::time::Duration;

use navigisto_chrome::{ChromeWindow, PageInput};
use navigisto_ipc::transport::{SOCKET_VARIABLE, TOKEN_VARIABLE};
use navigisto_ipc::{
    Accepted, BindError, Endpoint, EndpointError, ErrorBody, HandshakeError, Listener, Method,
    Outgoing, ServeError, Served, Value,
};
use serde_json::json;
use tokio::sync::oneshot;

use crate::NAME;
use crate::browser::Browser;

/// How long the core has to complete the handshake.
///
/// Five seconds is the number the core itself uses for the same wait
/// (`core/navigisto/core.scm`): a peer that cannot agree on a protocol version
/// in five seconds is not going to agree later, and a host that waits forever
/// behind a window that will never appear is worse than one that reports the
/// failure and lets the launcher decide what comes next (Section 6.5).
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

/// The variable that asks this host for a chrome window, and what it must say.
///
/// `1` opens the window and anything else -- including an unset variable -- does not;
/// both this process and the core read the same variable, so they cannot disagree about
/// whether a user is there.  The core's half is that a windowed session waits for its
/// user instead of quitting when the page settles (`core/navigisto/core.scm`).
pub const WINDOW_VARIABLE: &str = "NAVIGISTO_WINDOW";

/// Whether the environment asks for the chrome window.
///
/// The value is compared and not interpreted: `1` is the only yes, because an
/// environment this process half-understands is a launcher bug and not a request
/// (Section 6.5).  Only `1` is accepted so that the host and the core, which reads the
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

/// What the environment asks the `navigisto-host` program to do.
///
/// Both values are decisions about *this process*, which is why they are an
/// enum and not a `bool`: "serve" carries the endpoint, and "misconfigured"
/// carries the reason, so `main` cannot print the name and version of a host
/// that was told to serve and could not.
#[derive(Debug)]
pub enum Start {
    /// Neither IPC variable is set: this is a plain `navigisto-host` run, which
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
    let listener = Listener::bind(endpoint).map_err(HostError::Bind)?;
    announce(&format!("listening on {}", listener.path().display()));
    // One block for the whole session, so a handshake that fails still reaches the
    // cleanup below instead of leaving its socket behind.
    let outcome = async {
        let accepted = listener.accept(HANDSHAKE_TIMEOUT).await?;
        announce(&format!("core connected ({})", accepted.peer));
        // The browser is built once a core is here to use it, so the engine attaches
        // after the handshake and the session's lines tell their story in that order:
        // the socket, the core, the engine.
        let browser = RefCell::new(Browser::new());
        // The headless session has no window to route keys or draw frames, but the
        // engine's events still have to reach the core while it is idle: the pump is
        // the same one the windowed session runs, with no input channel.
        let (outgoing, outgoing_events) = tokio::sync::mpsc::unbounded_channel();
        let pump = pump(&browser, &outgoing, None);
        tokio::select! {
            served = serve(accepted, &browser, Some(outgoing_events)) => served,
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
    inputs: tokio::sync::mpsc::UnboundedReceiver<PageInput>,
) -> Result<Ended, HostError> {
    let listener = Listener::bind(endpoint).map_err(HostError::Bind)?;
    announce(&format!("listening on {}", listener.path().display()));
    let outcome = async {
        // The window can be closed before a core ever connects, and that is a session
        // nobody can see: it ends at once, handshake or not.
        let accepted = tokio::select! {
            accepted = listener.accept(HANDSHAKE_TIMEOUT) => accepted?,
            _ = &mut closed => return Ok(Ended::Window),
        };
        announce(&format!("core connected ({})", accepted.peer));
        // One browser, reached from both halves of the loop: the requests answer through
        // it, the frame ticker pumps the engines it holds (ADR-044), and the channel
        // carries both the key commands the window routed and the view events the
        // ticker drained, so the core hears either while it is waiting.  A `RefCell` and
        // not two browsers, because two would be two engines and two sets of views --
        // and because `select!` polls both futures on this one thread, a borrow never
        // crosses an await.
        let (outgoing, outgoing_events) = tokio::sync::mpsc::unbounded_channel();
        let mut browser = Browser::windowed(window);
        browser.set_command_sink(outgoing.clone());
        let browser = RefCell::new(browser);
        let ticker = pump(&browser, &outgoing, Some(inputs));
        tokio::select! {
            served = serve(accepted, &browser, Some(outgoing_events)) => served.map(Ended::Core),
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

/// Pump the browser on the frame clock, and send the core every event it queued.
///
/// This is the other half of the serving loop: requests are answered as they arrive, and
/// this future is what makes a load's progress reach the core while the core is waiting
/// for an event.  Without it, `view.command navigate` would have to wait for the whole
/// load and carry its events back in the answer, and a `C-g` pressed during that wait
/// could not reach the core until it was over -- the one moment `stop` exists for.  A
/// windowed session also feeds this clock the page input the window collected, because
/// the engine's frames and its input are the same wall-clock work (ADR-044, ADR-045).
///
/// The channel is unbounded because a routed key is reliable and a load event a dropped
/// one would make the core's page state a lie.  The browser's 64-event `pending` list
/// bounds one view between two ticks, not this channel; a core that stops reading its
/// socket for a long time is a core the launcher has to investigate, and a later
/// revision can coalesce the view reports at this boundary once a prompt can block the
/// core for long enough to make that necessary.
async fn pump(
    browser: &RefCell<Browser>,
    outgoing: &tokio::sync::mpsc::UnboundedSender<Outgoing>,
    mut inputs: Option<tokio::sync::mpsc::UnboundedReceiver<PageInput>>,
) {
    let mut interval = tokio::time::interval(FRAME_INTERVAL);
    loop {
        interval.tick().await;
        let mut browser = browser.borrow_mut();
        browser.tick();
        for event in browser.take_events() {
            // The serving loop owns the connection; if it is gone, the session is over
            // and the next frame has nowhere to go either.
            let _ = outgoing.send(event);
        }
        // The same clock as the frames, and for the same reason: both are things
        // the window did between two requests, and a page that is being typed
        // into deserves the latency a frame gets (ADR-045).  A view that is gone
        // drops its events in `Browser::input`; nothing here needs the outcome.
        if let Some(inputs) = inputs.as_mut() {
            while let Ok(input) = inputs.try_recv() {
                browser.input(&input);
            }
        }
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
    commands: Option<tokio::sync::mpsc::UnboundedReceiver<Outgoing>>,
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
                answer(&mut browser.borrow_mut(), method, params, outgoing)
            },
            |name, payload| browser.borrow_mut().apply_event(name, &payload),
            commands,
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

/// The host's policy: `quit` is a quit, and the three view methods belong to the
/// browser.
///
/// This module still owns the *answer* and not the work: `Browser` ([`crate::browser`])
/// owns the views and the engine, and this function is what turns its answer into the
/// protocol's.  `quit` reads no parameters: a quit that carried them would still be a
/// quit, and inventing an interface for them now is the guess this project refuses.
fn answer(
    browser: &mut Browser,
    method: Method,
    params: Value,
    events: &mut Vec<Outgoing>,
) -> Result<Value, ErrorBody> {
    match method {
        Method::Quit => Ok(json!({})),
        Method::ViewCreate => browser.create(),
        Method::ViewCommand => browser.command(&params, events),
        Method::ViewDestroy => browser.destroy(&params),
    }
}

/// One observation line, from the browser's printer: the module has one, so a line
/// from the host and a line from the browser cannot be spelled two ways.
use crate::browser::announce;

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::path::PathBuf;

    use navigisto_engine_mock::{MockEngine, Received, Script};
    use navigisto_ipc::transport::{Listener, connect_as};
    use navigisto_ipc::{
        Client, Connection, Deadline, Endpoint, EventName, Message, Method, PROTOCOL_VERSION,
        Served,
    };
    use navigisto_view::{KeyEvent, Modifiers, ViewId};
    use serde_json::json;
    use tokio::net::UnixStream;

    use super::{HANDSHAKE_TIMEOUT, pump, serve};
    use crate::browser::{Browser, Engines};
    use navigisto_chrome::{PageEvent, PageInput};

    fn socket_path() -> PathBuf {
        let path = std::env::temp_dir().join(format!(
            "navigisto-serve-key-{}-{}.sock",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .expect("the clock is after the epoch")
                .as_nanos()
        ));
        let _ = std::fs::remove_file(&path);
        path
    }

    #[tokio::test]
    async fn a_page_key_crosses_the_serving_loop_as_a_command() {
        // The missing join between the three boundary tests: a real socket, the
        // host's serving loop, the browser the window's frame ticker calls, and the
        // command channel that carries a routed key while the core waits.
        let path = socket_path();
        let endpoint =
            Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
        let listener = Listener::bind(&endpoint).expect("the test socket must bind");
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
            serve(accepted, &browser, Some(command_events)).await
        };
        let core = async {
            let mut connection = Connection::new(
                UnixStream::connect(&path)
                    .await
                    .expect("the test core must connect"),
            );
            connection
                .send(&Message::Hello {
                    protocol: PROTOCOL_VERSION,
                    name: "navigisto-core-test".to_owned(),
                    version: "0.2.0".to_owned(),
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
                    params: json!({}),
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
        let listener = Listener::bind(&endpoint).expect("the test socket must bind");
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
        let (outgoing, outgoing_events) = tokio::sync::mpsc::unbounded_channel();
        browser.borrow_mut().set_command_sink(outgoing.clone());
        let pump = pump(&browser, &outgoing, None);

        let server = async {
            let accepted = listener
                .accept(HANDSHAKE_TIMEOUT)
                .await
                .expect("the core must connect");
            serve(accepted, &browser, Some(outgoing_events)).await
        };
        let core = async {
            let connection =
                connect_as(&endpoint, "navigisto-core-test", "0.2.0", HANDSHAKE_TIMEOUT)
                    .await
                    .expect("the host must complete the handshake");
            let mut client = Client::new(connection);
            let created = client
                .request(Method::ViewCreate, json!({}), HANDSHAKE_TIMEOUT)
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
}
