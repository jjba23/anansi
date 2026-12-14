// anansi-ipc -- the server side: one connection, one handler, one answer each.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The server: the end of the connection the host owns.
//!
//! It is deliberately small, because the host's job is to *dispatch* an IPC
//! request to whatever in the host answers it, not to grow a second protocol
//! engine beside the codec.  There are two ways in and they share one loop:
//!
//! - [`Server::serve`] accepts the core, handshakes with it and answers it until
//!   the session ends.  This is the whole host in a few lines.
//! - [`Accepted::serve`] does the same for a connection that has *already* been
//!   handshaken through [`Listener::accept`], which is what a host needs when it
//!   has something to do the moment the core connects -- announcing it, printing
//!   the peer, sizing a buffer -- rather than at its first request.  Both paths
//!   run this file's one loop, so there is exactly one implementation of the
//!   request vocabulary.
//!
//! Either way the handler is told *who* connected: every request is handed a
//! [`Peer`] by reference, so a host can log the peer, branch on it, or refuse a
//! peer it did not launch, without a handshake of its own and without cloning a
//! string per request.
//!
//! # The three answers a request can get
//!
//! 1. The handler answers: `Ok(value)` becomes `{"id":..,"ok":true,"value":..}`,
//!    `Err(body)` becomes the error envelope.  A method this version does not
//!    know never reaches the handler; the codec refused it, and the server turns
//!    that refusal into the protocol's `unknown-method` error, because "I do not
//!    have that method" is a fact about the *request*, not a failure of the host.
//! 2. A line the server can frame but not read is answered `malformed` with the
//!    request's own id, when the line still names one.  Silence would make the
//!    core wait for its timeout and call a broken message a slow host.
//! 3. A line the server cannot answer at all -- not JSON, too large, no id --
//!    closes the connection.  There is nobody to address an answer to, and a
//!    reply with an invented id would be a lie the core has to defend against.
//!
//! # Quit
//!
//! `quit` is the one method whose answer is also its shutdown: the host's
//! handler still runs (the host owns what quitting means), its answer is written
//! and flushed, and only then does serving return.  The order matters: a socket
//! closed before the answer would turn the core's last request into a timeout,
//! which is the one message the core has no way to interpret.
//!
//! # One connection
//!
//! v0 has exactly one core connection per host, so serving accepts one, serves it
//! until it ends, and returns.  A host that serves again after a core restart
//! calls `serve` again with a fresh [`Listener`] or the same one: the listener
//! already removes a stale socket on bind, so the launcher's restart policy
//! (README.org, Section 6.5) is a policy decision the host makes, not something
//! this crate decides for it.

use std::fmt;
use std::io;
use std::path::Path;
use std::time::Duration;

use serde_json::Value;

use crate::codec::{
    ErrorBody, ErrorKind, EventDirection, EventName, MAX_LINE_BYTES, Message, Method, candidate_id,
};
use crate::transport::{
    Accepted, BindError, Deadline, Endpoint, HandshakeError, Listener, Peer, RecvError,
};

/// A listener plus the handshake timeout it will use.
///
/// The timeout is a field rather than an argument to [`Server::serve`] because it
/// belongs to the listener's lifetime, not to one connection: a host configures
/// it once and the value is the same for every peer that arrives.
pub struct Server {
    listener: Listener,
    handshake_timeout: Duration,
}

impl Server {
    /// Serve `listener`, allowing `handshake_timeout` for the handshake.
    #[must_use]
    pub fn new(listener: Listener, handshake_timeout: Duration) -> Self {
        Self {
            listener,
            handshake_timeout,
        }
    }

    /// Bind the endpoint and serve it, for a host that has nothing to do between
    /// the two.  `platform` supplies the private-filesystem operations the bind
    /// needs (M8-02).
    pub fn bind(
        endpoint: &Endpoint,
        handshake_timeout: Duration,
        platform: &dyn anansi_platform::Platform,
    ) -> Result<Self, BindError> {
        Ok(Self::new(
            Listener::bind(endpoint, platform)?,
            handshake_timeout,
        ))
    }

    /// The path the socket is bound to, for a log line or a diagnostic.
    #[must_use]
    pub fn path(&self) -> &Path {
        self.listener.path()
    }

    /// Accept the core, answer its requests, and return when the connection ends.
    ///
    /// This is [`Listener::accept`] followed by [`Accepted::serve`].  A host that
    /// wants to act on the peer at the moment of the handshake rather than at the
    /// first request calls those two itself; the answers are the same, because it
    /// is the same loop.
    pub async fn serve<H>(self, handler: H) -> Result<Served, ServeError>
    where
        H: FnMut(&Peer, Method, Value) -> Result<Value, ErrorBody>,
    {
        let accepted = self.listener.accept(self.handshake_timeout).await?;
        accepted.serve(handler).await
    }

    /// [`Server::serve`], for a host whose answers carry events.
    ///
    /// This is [`Listener::accept`] followed by
    /// [`Accepted::serve_with_events`], and it is here for the same reason `serve`
    /// is: a host that has nothing to do between binding and accepting should not
    /// spell out the two steps.
    pub async fn serve_with_events<H>(self, handler: H) -> Result<Served, ServeError>
    where
        H: FnMut(&Peer, Method, Value, &mut Vec<Outgoing>) -> Result<Value, ErrorBody>,
    {
        let accepted = self.listener.accept(self.handshake_timeout).await?;
        accepted.serve_with_events(handler).await
    }

    /// [`Server::serve_with_events`], for a host that also acts on core events.
    ///
    /// This is the accepting half of the loop that applies `view.show` and
    /// `view.focus` (README.org, Section 5.3, M1-01): the core states the layout
    /// and the focus it owns, and the host is told rather than asked.
    pub async fn serve_with_notifications<H, N>(
        self,
        handler: H,
        on_event: N,
    ) -> Result<Served, ServeError>
    where
        H: FnMut(&Peer, Method, Value, &mut Vec<Outgoing>) -> Result<Value, ErrorBody>,
        N: FnMut(EventName, Value) -> Result<(), ErrorBody>,
    {
        let accepted = self.listener.accept(self.handshake_timeout).await?;
        accepted.serve_with_notifications(handler, on_event).await
    }

    /// [`Server::serve_with_notifications`], plus the commands a window routed
    /// between requests and the coalescible view reports a frame clock collected.
    ///
    /// The accepting half of
    /// [`Accepted::serve_with_notifications_and_commands`]: a host that has nothing
    /// to do between binding and accepting should not spell out the two steps.
    pub async fn serve_with_notifications_and_commands<H, N>(
        self,
        handler: H,
        on_event: N,
        commands: Option<tokio::sync::mpsc::UnboundedReceiver<Outgoing>>,
        reports: Option<tokio::sync::mpsc::Receiver<Outgoing>>,
    ) -> Result<Served, ServeError>
    where
        H: FnMut(&Peer, Method, Value, &mut Vec<Outgoing>) -> Result<Value, ErrorBody>,
        N: FnMut(EventName, Value) -> Result<(), ErrorBody>,
    {
        let accepted = self.listener.accept(self.handshake_timeout).await?;
        accepted
            .serve_with_notifications_and_commands(handler, on_event, commands, reports)
            .await
    }
}

impl fmt::Debug for Server {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("Server")
            .field("path", &self.listener.path())
            .field("handshake_timeout", &self.handshake_timeout)
            .finish_non_exhaustive()
    }
}

impl Accepted {
    /// Answer this connection's requests until it ends.
    ///
    /// The handler runs for every request, is called in arrival order, and is the
    /// only place host policy lives.  It receives the peer for two reasons: the
    /// host's log line is about who connected, and a host that has more than one
    /// possible core (a restart, a test double) can tell them apart without
    /// re-reading the hello.  The reference is the same value for every request,
    /// so a handler that ignores it pays nothing.
    ///
    /// The handler cannot send events: request and answer are the whole of this
    /// method.  A host with events to send between requests uses
    /// [`Accepted::serve_with_notifications_and_commands`] instead, which keeps this
    /// request/answer path and adds the unsolicited ones beside it.
    pub async fn serve<H>(self, mut handler: H) -> Result<Served, ServeError>
    where
        H: FnMut(&Peer, Method, Value) -> Result<Value, ErrorBody>,
    {
        self.serve_with_events(|peer, method, params, _events| handler(peer, method, params))
            .await
    }

    /// Answer this connection's requests, and send the events each one caused.
    ///
    /// The handler is told which request arrived and is given the queue its events go
    /// on; it answers as [`Accepted::serve`] does.  The events are written after the
    /// answer, in the order they were queued, because a core that has not yet been told
    /// its `navigate` was accepted should not be reading its consequences.
    ///
    /// An event is a [`Message::Event`](crate::Message) -- a name from the protocol's
    /// closed vocabulary and a payload object -- and this method neither interprets nor
    /// validates one beyond that: the vocabulary belongs to the codec, and a host that
    /// sent an event the schema does not have would be a host whose `EventName` did not
    /// compile.
    ///
    /// A core event is refused here: a host that wants to apply `view.show` and
    /// `view.focus` uses [`Accepted::serve_with_notifications`], which is this loop
    /// plus the other direction.
    pub async fn serve_with_events<H>(self, handler: H) -> Result<Served, ServeError>
    where
        H: FnMut(&Peer, Method, Value, &mut Vec<Outgoing>) -> Result<Value, ErrorBody>,
    {
        self.serve_with_notifications(handler, |name, _payload| {
            Err(ErrorBody::new(
                ErrorKind::Malformed,
                format!("the core sent {name} where a request belongs"),
            ))
        })
        .await
    }
    /// Answer this connection's requests, and act on the events the core sends.
    ///
    /// The handler is the same one [`Accepted::serve_with_events`] takes; the
    /// second closure is the other direction of the same contract.  An event line
    /// from the core is not a request: it has no id, it is not answered, and the
    /// connection stays open after it.  The receiver checks the direction, because
    /// a core that sent `view.title-changed` would be reporting something only a
    /// host can know, and a host that applied it would be reading its own report
    /// back; a wrong-direction event closes the connection with the reason rather
    /// than being ignored.
    ///
    /// A refusal from `on_event` carries no id to answer, so it closes the
    /// connection too: the alternative is a host that dropped a message it could
    /// not apply and kept running with a layout it never made.
    ///
    /// # Errors
    ///
    /// [`ServeError::Io`] when the socket breaks; every protocol-level failure is
    /// returned as a [`Served`] outcome, because "the core sent something wrong"
    /// is a fact the caller reports, not an I/O error.
    pub async fn serve_with_notifications<H, N>(
        self,
        handler: H,
        on_event: N,
    ) -> Result<Served, ServeError>
    where
        H: FnMut(&Peer, Method, Value, &mut Vec<Outgoing>) -> Result<Value, ErrorBody>,
        N: FnMut(EventName, Value) -> Result<(), ErrorBody>,
    {
        self.serve_with_notifications_and_commands(handler, on_event, None, None)
            .await
    }

    /// Answer requests, act on core events, and deliver the events the host queued
    /// between requests.
    ///
    /// This is [`Accepted::serve_with_notifications`] plus the unsolicited traffic a
    /// host can send between requests.  A window's key router can decide a chord is
    /// the core's while the core is waiting for an event, so `commands` carries that
    /// command without a request to hang it on; `reports` carries coalescible view
    /// reports from the
    /// frame clock, on a bounded channel.  The two are separate because a key is
    /// reliable and must not be dropped, while a view report may be replaced by a
    /// newer one.  Either receiver is drained beside the socket, and each event is
    /// written as one line before the loop waits again.  The two channels are
    /// independent: each preserves its own order, but a command has no defined order
    /// relative to a report, so a caller that needs one must not rely on the other.
    ///
    /// `None` for either is a host with nothing of that kind to send.  A receiver that
    /// closes is forgotten, because a sender that is gone is a session that is ending,
    /// not a reason to spin.
    ///
    /// # Errors
    ///
    /// The same as [`Accepted::serve_with_notifications`], plus an I/O error writing
    /// an unsolicited event.
    pub async fn serve_with_notifications_and_commands<H, N>(
        self,
        mut handler: H,
        mut on_event: N,
        mut commands: Option<tokio::sync::mpsc::UnboundedReceiver<Outgoing>>,
        mut reports: Option<tokio::sync::mpsc::Receiver<Outgoing>>,
    ) -> Result<Served, ServeError>
    where
        H: FnMut(&Peer, Method, Value, &mut Vec<Outgoing>) -> Result<Value, ErrorBody>,
        N: FnMut(EventName, Value) -> Result<(), ErrorBody>,
    {
        let Self {
            mut connection,
            peer,
        } = self;

        loop {
            let next = tokio::select! {
                received = connection.recv(Deadline::never()) => Next::Received(received),
                command = async {
                    match commands.as_mut() {
                        Some(receiver) => receiver.recv().await,
                        None => std::future::pending().await,
                    }
                } => Next::Command(command),
                report = async {
                    match reports.as_mut() {
                        Some(receiver) => receiver.recv().await,
                        None => std::future::pending().await,
                    }
                } => Next::Report(report),
            };
            let received = match next {
                Next::Command(Some(event)) => {
                    connection
                        .send(&Message::Event {
                            name: event.name,
                            payload: event.payload,
                        })
                        .await
                        .map_err(ServeError::Io)?;
                    continue;
                }
                Next::Command(None) => {
                    commands = None;
                    continue;
                }
                Next::Report(Some(event)) => {
                    connection
                        .send(&Message::Event {
                            name: event.name,
                            payload: event.payload,
                        })
                        .await
                        .map_err(ServeError::Io)?;
                    continue;
                }
                Next::Report(None) => {
                    reports = None;
                    continue;
                }
                Next::Received(received) => received,
            };
            match received {
                Ok(Message::Request { id, method, params }) => {
                    let mut events = Vec::new();
                    let answer = handler(&peer, method, params, &mut events);
                    connection
                        .send(&Message::Response { id, result: answer })
                        .await
                        .map_err(ServeError::Io)?;
                    for event in events {
                        connection
                            .send(&Message::Event {
                                name: event.name,
                                payload: event.payload,
                            })
                            .await
                            .map_err(ServeError::Io)?;
                    }
                    if method == Method::Quit {
                        return Ok(Served::Quit);
                    }
                }
                Ok(Message::Event { name, payload }) => {
                    if name.direction() != EventDirection::CoreToHost {
                        return Ok(Served::Rejected {
                            reason: format!(
                                "the core sent {name}, which the protocol declares {}",
                                name.direction()
                            ),
                        });
                    }
                    if let Err(refusal) = on_event(name, payload) {
                        return Ok(Served::Rejected {
                            reason: format!(
                                "the host could not apply the core's {name}: {}",
                                refusal.message
                            ),
                        });
                    }
                }
                Ok(other) => {
                    return Ok(Served::Rejected {
                        reason: format!(
                            "the core sent a {} where a request belongs",
                            other.envelope()
                        ),
                    });
                }
                Err(RecvError::Decode { error, line }) => {
                    let Some(id) = candidate_id(&line) else {
                        return Ok(Served::Rejected {
                            reason: format!(
                                "the core sent a line that cannot be answered, because it names no request: {error}"
                            ),
                        });
                    };
                    connection
                        .send(&Message::Response {
                            id,
                            result: Err(refusal(&error)),
                        })
                        .await
                        .map_err(ServeError::Io)?;
                }
                Err(RecvError::Closed) => return Ok(Served::Disconnected),
                Err(RecvError::TooLarge { len }) => {
                    return Ok(Served::Rejected {
                        reason: format!(
                            "the core sent more than {MAX_LINE_BYTES} bytes ({len} so far) without a newline"
                        ),
                    });
                }
                Err(RecvError::Io(error)) => return Err(ServeError::Io(error)),
                Err(RecvError::Timeout) => {
                    unreachable!("a deadline of never() cannot expire")
                }
            }
        }
    }
}

/// One thing the serving loop can act on: a line from the core, a command the
/// window routed, or a view report the frame clock collected while no request was in
/// flight.
enum Next {
    /// The next line, or the error that ended the wait.
    Received(Result<Message, RecvError>),
    /// A routed command, or `None` when its sender has gone away.
    Command(Option<Outgoing>),
    /// A coalescible view report, or `None` when its sender has gone away.
    Report(Option<Outgoing>),
}

/// One event a handler queues while it answers a request.
///
/// The name is an [`EventName`](crate::EventName) and not a string, so a host cannot
/// queue an event the protocol does not have; the payload is the event's own fields,
/// which sit at the top level of the line beside `event` (README.org, Section 5.3).
#[derive(Clone, Debug, PartialEq)]
pub struct Outgoing {
    /// Which event this is.
    pub name: crate::EventName,
    /// The event's fields, as a JSON object without the `event` field.
    pub payload: Value,
}

impl Outgoing {
    /// One event, named and with its fields.
    #[must_use]
    pub fn new(name: crate::EventName, payload: Value) -> Self {
        Self { name, payload }
    }
}

/// How serving ended.
///
/// Every variant is a normal outcome the host has to survive, which is why none
/// of them is an error: the core quitting, the core dying and a core that broke
/// the protocol badly enough to be disconnected all leave the host with its
/// window and its views, and the launcher's restart policy decides what happens
/// next (README.org, Section 6.5).
#[derive(Debug)]
pub enum Served {
    /// The core asked to quit and its answer was written before the socket closed.
    Quit,
    /// The core closed the connection without quitting.
    Disconnected,
    /// The connection was closed because the core sent something unusable, with
    /// the sentence a log line wants.
    Rejected {
        /// Why the core was disconnected, in plain English.
        reason: String,
    },
}

/// Why serving failed.
#[derive(Debug)]
pub enum ServeError {
    /// The peer never became the core: a bad token, no hello, or a version this
    /// host does not speak.
    Handshake(HandshakeError),
    /// The socket failed while serving.
    Io(io::Error),
}

impl fmt::Display for ServeError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Handshake(error) => {
                write!(
                    formatter,
                    "the core did not complete the handshake: {error}"
                )
            }
            Self::Io(error) => write!(formatter, "serving failed on the socket: {error}"),
        }
    }
}

impl From<HandshakeError> for ServeError {
    /// A failed handshake is a failed serving, wrapped.
    ///
    /// The conversion exists so that a caller that accepts a connection itself --
    /// because it wants the peer at the moment of the handshake -- can use `?` in
    /// a function that returns [`ServeError`] instead of writing the two-step wrap
    /// by hand, which is the same expression written once here.
    fn from(error: HandshakeError) -> Self {
        Self::Handshake(error)
    }
}

impl std::error::Error for ServeError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Handshake(error) => Some(error),
            Self::Io(error) => Some(error),
        }
    }
}

/// The error body the host answers a line it could not read with.
///
/// The kind comes from the decoder, so an unknown method is answered as
/// `unknown-method` and everything else as `malformed`; the sentence says what
/// the host could not do, and the decoder's own words go in the reason, where a
/// log and a bug report can quote them.
fn refusal(error: &crate::codec::DecodeError) -> ErrorBody {
    let message = match error.kind() {
        ErrorKind::UnknownMethod => "the host does not know that method",
        _ => "the host could not read the line as an anansi message",
    };
    ErrorBody::new(error.kind(), message).with_reason(error.to_string())
}
