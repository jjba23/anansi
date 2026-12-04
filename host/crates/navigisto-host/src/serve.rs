// navigisto-host -- the host's side of the core/host socket.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Serve mode: the `navigisto-host` program as the IPC server the core connects
//! to (README.org, Section 5.3, and task M0-02 in Section 11).
//!
//! The host owns the socket.  It binds it at the path the launcher put in
//! `NAVIGISTO_IPC_SOCKET`, it accepts exactly one core, it answers that core's
//! requests, and it stops when the core says `quit` or goes away.  v0 has one
//! connection and no events, because one launcher starts one core and one host
//! (Section 3.2) and the events of Section 5.3 arrive with the tasks that first
//! send them.
//!
//! # What this module answers, and what it refuses
//!
//! - `quit` is answered `ok` with an empty object, and then the host stops.  The
//!   answer is written and flushed *before* the socket closes, because the core
//!   reads a closed socket as a session that ended and a missing answer as a
//!   slow host, and only one of those is what happened.
//! - `view.create`, `view.command` and `view.destroy` are answered
//!   `capability-missing`, with the capability's name in `reason`.  There is no
//!   view backend and no engine process in this build: the view backends arrive
//!   with M0-05, the CEF adapter with M0-06, and until then an honest refusal is
//!   worth more than a silent no-op or an invented view handle (invariant 6,
//!   "capabilities, not assumptions").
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
//! navigisto-host: core connected (navigisto-core 0.6.0)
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
//! `serve` runs the loop, so the only host policy in this module is which answer a
//! method gets.  The token and version checks, the `unknown-method` and
//! `malformed` answers, the size bound and the "answer `quit` before the socket
//! closes" rule are therefore the ones the ipc crate's own tests gate, not a copy
//! of them that could drift.

use std::io::{self, Write as _};
use std::time::Duration;

use navigisto_ipc::transport::{SOCKET_VARIABLE, TOKEN_VARIABLE};
use navigisto_ipc::{
    BindError, Endpoint, EndpointError, ErrorBody, ErrorKind, HandshakeError, Listener, Method,
    ServeError, Served, Value,
};
use serde_json::json;

use crate::NAME;

/// How long the core has to complete the handshake.
///
/// Five seconds is the number the core itself uses for the same wait
/// (`core/navigisto/core.scm`): a peer that cannot agree on a protocol version
/// in five seconds is not going to agree later, and a host that waits forever
/// behind a window that will never appear is worse than one that reports the
/// failure and lets the launcher decide what comes next (Section 6.5).
pub const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(5);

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
    let outcome = answer_core(&listener).await;
    // The socket this host bound is removed on the way out, so that a finished
    // session leaves no path behind for the next one to trip over.  The launcher
    // removes it as well, because a host that is killed cannot -- a killed
    // process runs no cleanup -- so one of the two covers each way a session
    // ends.
    drop(listener);
    remove_socket(endpoint);
    outcome
}

/// Accept the core, say who connected, and answer it until the connection ends.
///
/// The peer is printed as soon as the handshake has completed, which is the whole
/// reason the ipc crate hands the identity out of `accept`: a line printed at the
/// first request would report a connection that had not been made yet at the
/// moment it was reported.
async fn answer_core(listener: &Listener) -> Result<Served, HostError> {
    let accepted = listener.accept(HANDSHAKE_TIMEOUT).await?;
    announce(&format!("core connected ({})", accepted.peer));
    accepted
        .serve(|_peer, method, params| answer(method, params))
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

/// The host's policy for v0: quit is real, everything about views is not there
/// yet.
///
/// The parameters are not read.  A `quit` that carried parameters would still be
/// a quit, and the view methods are refused before anything they carry could
/// matter; reading them now would be inventing an interface the milestone that
/// implements them has not settled on.
fn answer(method: Method, _params: Value) -> Result<Value, ErrorBody> {
    match method {
        Method::Quit => Ok(json!({})),
        Method::ViewCreate => Err(no_engine("create a view", "create-view")),
        Method::ViewCommand => Err(no_engine("command a view", "view-command")),
        Method::ViewDestroy => Err(no_engine("destroy a view", "destroy-view")),
    }
}

/// The refusal a view method gets while the host has no engine to attach.
///
/// The sentence names what is missing in the words a user reads, and `reason`
/// carries the capability's own name -- the name the core switches on and the
/// one `--doctor` reports -- in the vocabulary of the capability table in
/// README.org, Section 3.6.  The view backends do exist (M0-05); what is absent
/// is an engine process to put inside one, which is M0-06's adapter, so the
/// refusal says exactly that rather than blaming a layer that has shipped.
fn no_engine(action: &str, capability: &'static str) -> ErrorBody {
    ErrorBody::new(
        ErrorKind::CapabilityMissing,
        format!(
            "there is no engine process to attach a view to, so the host cannot {action}: the view backends and their capability sets exist, and the Chromium adapter that fills one arrives with M0-06"
        ),
    )
    .with_reason(capability)
}

/// Print one observation line, flushed before it is relied on.
///
/// The flush is explicit because the caller is a pipe as often as a terminal --
/// the launcher inherits this stdout, and the integration test reads it -- and a
/// line that is waiting in a buffer when a child is killed is a line nobody
/// observes.
fn announce(message: &str) {
    println!("{NAME}: {message}");
    let _ = io::stdout().flush();
}
