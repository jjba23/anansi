// anansi-ipc -- the client side: request ids, deadlines and events.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The client: the end of the connection that asks for things.
//!
//! This is the shape a core-side caller (a test, the launcher's probe, a future
//! Rust core) uses: [`Client::request`] sends one request under a fresh id, waits
//! for the answer with that id, and returns the value or the host's error.  A
//! deadline belongs to the call, not to the connection, because one request may
//! take much longer than another and a socket-wide timeout would have to be as
//! slow as the slowest method.
//!
//! # Events
//!
//! Events are not answers: they arrive whenever the host has something to say,
//! including in the middle of a request.  When one arrives while an answer is
//! owed it is queued and handed out by [`Client::next_event`] afterwards, so a
//! caller can never lose the title of a page because it asked a question at the
//! wrong moment.
//!
//! Nothing is coalesced here.  The schema says all three v0 events are
//! coalescible, which is *permission* for the host to drop an undelivered one in
//! favour of a newer one of the same kind; whether that is worth doing depends on
//! what the receiver does with them, and a client that silently dropped the
//! middle of a sequence would be deciding that on the receiver's behalf.  So this
//! layer delivers every event it reads, in arrival order, and coalescing stays
//! where it can be justified: at the sender, which is the side that knows an
//! event is stale.
//!
//! # Timed-out requests
//!
//! A deadline ends the *wait*, not the host's work: the answer to a timed-out
//! request may still arrive.  The client remembers the ids it abandoned and drops
//! their late answers, because otherwise the next request would see a reply with
//! an id it never asked for and report a protocol violation the peer did not
//! commit.  The ids are remembered, not the requests: nothing is retried, since a
//! retry of a `navigate` is not the same request as the first one.

use std::collections::VecDeque;
use std::fmt;
use std::io;
use std::time::Duration;

use anansi_platform::Platform;
use serde_json::{Map, Value};

use crate::codec::{ErrorBody, MAX_LINE_BYTES, Message, Method};
use crate::transport::{self, Connection, Deadline, Endpoint, HandshakeError, RecvError};

/// A connection that sends requests and receives answers and events.
///
/// It owns the connection because the ids it allocates are only meaningful on
/// one connection: a core that reconnected would start again at 1, which is why
/// the counter is not a global.
pub struct Client {
    connection: Connection,
    next_id: u64,
    events: VecDeque<Message>,
    abandoned: Vec<u64>,
}

impl Client {
    /// A client over a connection that has already completed the handshake.
    #[must_use]
    pub fn new(connection: Connection) -> Self {
        Self {
            connection,
            next_id: 1,
            events: VecDeque::new(),
            abandoned: Vec::new(),
        }
    }

    /// Connect to the host and complete the handshake.
    ///
    /// The handshake is a convenience here because every Rust caller wants it
    /// first, and a client built over a connection that had not handshaked would
    /// only discover it when the host closed the socket.
    pub async fn connect(
        platform: &dyn Platform,
        endpoint: &Endpoint,
        handshake_timeout: Duration,
    ) -> Result<Self, HandshakeError> {
        Ok(Self::new(
            transport::connect(platform, endpoint, handshake_timeout).await?,
        ))
    }

    /// The id the next [`Client::request`] will use.
    ///
    /// It is exposed because a test that asserts "the first request is 1 and the
    /// second is 2" has to see the number somewhere, and because a log line about
    /// a slow request wants to name it before it is answered.
    #[must_use]
    pub fn next_id(&self) -> u64 {
        self.next_id
    }

    /// Send one request and wait for its answer.
    ///
    /// `params` must be a JSON object: the protocol says a request always carries
    /// one, and an empty object is how a method with no parameters says so.
    /// [`Value::Null`] is accepted as shorthand for that empty object, so a caller
    /// does not have to spell `json!({})` for `quit`.
    ///
    /// The answer is matched by id.  An answer with another id is an error rather
    /// than something to skip, because skipping it would leave the real answer to
    /// be reported against the next request -- one misunderstanding turning into a
    /// stream of them.
    pub async fn request(
        &mut self,
        method: Method,
        params: Value,
        timeout: Duration,
    ) -> Result<Value, ClientError> {
        let id = self.next_id;
        self.next_id = self.next_id.saturating_add(1);
        let params = match params {
            Value::Null => Value::Object(Map::new()),
            params if params.is_object() => params,
            _ => {
                return Err(ClientError::Protocol(
                    "a request's params must be a JSON object".to_owned(),
                ));
            }
        };
        self.connection
            .send(&Message::Request { id, method, params })
            .await
            .map_err(ClientError::Transport)?;

        let deadline = Deadline::after(timeout);
        loop {
            let message = match self.connection.recv(deadline).await {
                Ok(message) => message,
                Err(RecvError::Timeout) => {
                    self.abandoned.push(id);
                    return Err(ClientError::Timeout);
                }
                Err(error) => return Err(received(error)),
            };
            match message {
                Message::Response {
                    id: answered,
                    result,
                } => {
                    if self.forget_if_abandoned(answered) {
                        continue;
                    }
                    if answered != id {
                        return Err(ClientError::Protocol(format!(
                            "the host answered request {answered} while request {id} was owed an answer"
                        )));
                    }
                    return match result {
                        Ok(value) => Ok(value),
                        Err(body) => Err(ClientError::Remote(body)),
                    };
                }
                message @ Message::Event { .. } => self.events.push_back(message),
                other => {
                    return Err(ClientError::Protocol(format!(
                        "the host sent a {} while an answer was owed",
                        other.envelope()
                    )));
                }
            }
        }
    }

    /// Wait for the next event the host sends.
    ///
    /// The pair is the event's name and its payload, because that is what a
    /// handler switches on and then reads.  Events already queued by a request
    /// come first, so the order the host sent them in is the order they are
    /// handed over.
    pub async fn next_event(
        &mut self,
        timeout: Duration,
    ) -> Result<(crate::EventName, Value), ClientError> {
        if let Some(message) = self.events.pop_front() {
            return unpack_event(message);
        }
        let deadline = Deadline::after(timeout);
        loop {
            let message = match self.connection.recv(deadline).await {
                Ok(message) => message,
                Err(error) => return Err(received(error)),
            };
            match message {
                Message::Event { .. } => return unpack_event(message),
                Message::Response { id, .. } if self.forget_if_abandoned(id) => continue,
                other => {
                    return Err(ClientError::Protocol(format!(
                        "the host sent a {} while an event was owed",
                        other.envelope()
                    )));
                }
            }
        }
    }

    /// Forget a late answer to a request this client gave up on.
    ///
    /// Returns whether the id was one of the abandoned ones, which is the whole
    /// decision the callers need: a late answer is dropped, anything else is a
    /// protocol error.
    fn forget_if_abandoned(&mut self, id: u64) -> bool {
        match self.abandoned.iter().position(|abandoned| *abandoned == id) {
            Some(index) => {
                self.abandoned.remove(index);
                true
            }
            None => false,
        }
    }
}

impl fmt::Debug for Client {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("Client")
            .field("next_id", &self.next_id)
            .field("queued_events", &self.events.len())
            .finish_non_exhaustive()
    }
}

/// Why a request did not produce a value.
///
/// The four cases are the four things a caller can do about it: `Remote` is the
/// host saying no and carries its own kind and sentence, `Timeout` is "the host
/// did not answer in time" and is worth trying a cheaper thing or telling the
/// user, `Transport` is the connection being gone, and `Protocol` is the peer (or
/// this side) breaking the contract, which is a bug and not a condition.
#[derive(Debug)]
pub enum ClientError {
    /// No answer arrived before the deadline.
    Timeout,
    /// The host answered with an error body.
    Remote(ErrorBody),
    /// The connection failed or closed.
    Transport(io::Error),
    /// The exchange left the protocol: an answer nobody asked for, a message
    /// where an answer was owed, or a request that cannot be a message.
    Protocol(String),
}

impl fmt::Display for ClientError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Timeout => formatter.write_str("the host did not answer before the deadline"),
            Self::Remote(body) => write!(formatter, "the host refused the request: {body}"),
            Self::Transport(error) => write!(formatter, "the connection failed: {error}"),
            Self::Protocol(reason) => write!(formatter, "the exchange left the protocol: {reason}"),
        }
    }
}

impl std::error::Error for ClientError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Transport(error) => Some(error),
            Self::Remote(_) | Self::Timeout | Self::Protocol(_) => None,
        }
    }
}

/// Turn a receive failure into the client's own error.
///
/// A line that cannot be decoded is a protocol failure rather than a transport
/// one: the socket still works, and it is the message that was wrong.  A closed
/// connection is a transport failure with `UnexpectedEof`, because every caller
/// treats it as "the other process is gone" and that is exactly what the io error
/// kind says.
fn received(error: RecvError) -> ClientError {
    match error {
        RecvError::Timeout => ClientError::Timeout,
        RecvError::Closed => ClientError::Transport(io::Error::new(
            io::ErrorKind::UnexpectedEof,
            "the peer closed the connection",
        )),
        RecvError::Io(error) => ClientError::Transport(error),
        RecvError::Decode { error, .. } => ClientError::Protocol(format!(
            "the host sent a line that is not a message: {error}"
        )),
        RecvError::TooLarge { len } => ClientError::Protocol(format!(
            "the host sent a line of {len} bytes, over the {MAX_LINE_BYTES}-byte bound"
        )),
    }
}

/// The name and payload of an event message.
fn unpack_event(message: Message) -> Result<(crate::EventName, Value), ClientError> {
    match message {
        Message::Event { name, payload } => Ok((name, payload)),
        other => Err(ClientError::Protocol(format!(
            "the host sent a {} where an event was owed",
            other.envelope()
        ))),
    }
}
