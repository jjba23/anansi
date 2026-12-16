// anansi-ipc -- the socket, the handshake and the line framing.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The transport: the line framing, the handshake, and the two calls into the
//! platform that put bytes on a socket.
//!
//! It is deliberately the only module in this crate that touches the operating
//! system, and since M8-02 it does not touch it directly: the socket itself --
//! binding it, connecting it, accepting on it -- is asked of the `Platform`
//! trait, so this file names no OS type.  The codec is pure, the client and the
//! server are protocol logic, and this file holds the line framing and the
//! handshake over an [`anansi_platform::LocalStream`].
//!
//! # The contract this file implements (README.org, Section 5.3)
//!
//! - `ANANSI_IPC_SOCKET` is the absolute path of the socket.  The *host* binds
//!   it, the *core* connects, and the file is mode 0600.
//! - `ANANSI_IPC_TOKEN` is 64 lowercase hex characters (32 random bytes),
//!   compared byte for byte in the handshake.  A wrong token fails the handshake
//!   and closes the connection; there is no error response for it, because there
//!   is no id to answer and no peer to trust yet.
//! - Exactly one core connection per host in v0, which is why [`crate::Server`]
//!   serves one connection and returns rather than looping over accepts.
//!
//! A completed handshake yields an [`Accepted`]: the connection *and* the [`Peer`]
//! that said hello.  The identity is part of the result because the host's own
//! log line is about it (`core connected (anansi-core 0.2.1)`), and a host that
//! had to frame the handshake itself to read it would be a second implementation
//! of this module's job.
//!
//! # What authenticates a peer, and what does not
//!
//! The mode and the token are two independent gates: the mode keeps other users
//! out of the socket, and the token proves the process that connected is the one
//! the launcher started.  The token comparison is a plain byte-for-byte
//! comparison, which is enough here because the socket is private to the user,
//! the token lives in an environment variable of the two processes the launcher
//! started, and it is not a long-lived secret -- a timing attack would have to
//! already be inside the one process that could read the environment.
//!
//! Peer-credential verification (`SO_PEERCRED`, or its per-OS equivalent) is
//! deliberately *not* here.  It is a syscall that differs per OS, it belongs to
//! `platform-linux` (M0-04) behind a portable capability, and inventing a
//! half-check now would make the transport look verified when it is not.  The
//! mode and the token are what v0 has.
//!
//! # Windows
//!
//! This module names no OS type and carries no OS conditional: no
//! `cfg(target_os)` and no `cfg!(windows)`.  The socket is the platform's -- a
//! Unix socket on Linux, and a named pipe on the Windows tier when it arrives
//! (M11) -- obtained through `Platform::bind_local`, `Platform::connect_local_stream`
//! and the [`anansi_platform::LocalListener`] a bind answers with.  Everything
//! above those calls is the same on every tier: [`Endpoint`], [`Listener`],
//! [`Connection`] and the two `connect` functions.  That is invariant 12 in
//! README.org, Section 2: the OS call belongs to a platform crate, and nothing
//! above it ever learns which OS it is running on.
//!
//! # Deadlines, not sleeps
//!
//! Every wait here takes a [`Deadline`] and is driven by `tokio::time`, so a
//! receive that gives up is cancelled rather than left sleeping on a thread.  A
//! deadline is an absolute instant computed once by the caller: a request loop
//! that re-armed a relative timeout on every message it skipped would let a peer
//! extend the deadline by talking, which is how a timeout stops being one.

use std::fmt;
use std::io;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use anansi_platform::{BoxedStream, LocalListener, PeerCredentials, Platform};
use tokio::io::{AsyncReadExt, AsyncWriteExt, ReadHalf, WriteHalf};
use tokio::time;

use crate::PROTOCOL_VERSION;
use crate::codec::{self, DecodeError, MAX_LINE_BYTES, Message};

/// The environment variable that names the socket.  The host binds it, the core
/// connects to it.
pub const SOCKET_VARIABLE: &str = "ANANSI_IPC_SOCKET";

/// The environment variable that carries the launcher's handshake token.
pub const TOKEN_VARIABLE: &str = "ANANSI_IPC_TOKEN";

/// How many random bytes the launcher's token is made of.
///
/// 32 bytes is a 256-bit value, which no guess reaches; the number is spelled
/// here because the token's *length* on the wire is derived from it, and a
/// generator that quietly changed the size would break every reader's
/// expectation of 64 hex characters.
const TOKEN_BYTES: usize = 32;

/// How many characters a token of [`TOKEN_BYTES`] bytes has in lowercase hex.
const TOKEN_HEX_CHARS: usize = TOKEN_BYTES * 2;

/// How many bytes are read from the socket in one go.
///
/// It is deliberately unrelated to [`MAX_LINE_BYTES`]: a read of this size keeps
/// the syscall count low for a burst of small messages, and the frame bound is
/// enforced on the accumulated buffer, not on the read.
const READ_CHUNK: usize = 8192;

/// Where the host's socket is and what token proves the peer is the core.
///
/// The two values are the whole of the environment contract, and they are one
/// type because a path without its token is not usable: [`Listener::bind`] and
/// [`connect`] both need both, so passing them separately would only create a
/// chance to pass the wrong pair.  The fields are private so that a token cannot
/// be edited into something the environment rule would have rejected.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Endpoint {
    path: PathBuf,
    token: String,
}

impl Endpoint {
    /// An endpoint from its two values, checked against the environment rule.
    ///
    /// The checks are here rather than in [`Endpoint::from_env`] so that every
    /// way of building an endpoint is held to the same rule: the path must be
    /// absolute, because a relative one would resolve differently in the two
    /// processes, and the token must be 64 lowercase hex characters, because
    /// that is what the launcher mints and what "compared byte for byte" means.
    pub fn new(path: impl Into<PathBuf>, token: impl Into<String>) -> Result<Self, EndpointError> {
        let path: PathBuf = path.into();
        if !path.is_absolute() {
            return Err(EndpointError::NotAbsolute { path });
        }
        let token: String = token.into();
        if token.len() != TOKEN_HEX_CHARS {
            return Err(EndpointError::InvalidToken {
                reason: format!(
                    "it is {} characters and the contract says {TOKEN_HEX_CHARS}",
                    token.len()
                ),
            });
        }
        if !token
            .bytes()
            .all(|byte| byte.is_ascii_hexdigit() && !byte.is_ascii_uppercase())
        {
            return Err(EndpointError::InvalidToken {
                reason: "it is not lowercase hexadecimal".to_owned(),
            });
        }
        Ok(Self { path, token })
    }

    /// The endpoint the launcher published in the environment.
    ///
    /// Both variables are read, and a missing one is named rather than described:
    /// "ANANSI_IPC_TOKEN is not set" is a sentence a launcher author can act on,
    /// where "the IPC environment is incomplete" is not.
    pub fn from_env() -> Result<Self, EndpointError> {
        Self::from_lookup(|variable| std::env::var(variable).ok())
    }

    /// The endpoint built from a lookup function, which is the testable half of
    /// [`Endpoint::from_env`].
    ///
    /// It exists because a Rust test cannot safely set a process-wide environment
    /// variable (`std::env::set_var` is unsafe in edition 2024, and this crate
    /// forbids unsafe code), and a test that mutated the environment would race
    /// every other test in the same process.  A lookup seam is the honest way to
    /// test the *rules* -- a missing variable is named, a relative path is
    /// refused, a short token is refused -- while `from_env` stays a two-line
    /// wrapper a reader can check by eye.
    pub fn from_lookup<F>(lookup: F) -> Result<Self, EndpointError>
    where
        F: Fn(&str) -> Option<String>,
    {
        let path = lookup(SOCKET_VARIABLE).ok_or(EndpointError::Missing {
            variable: SOCKET_VARIABLE,
        })?;
        let token = lookup(TOKEN_VARIABLE).ok_or(EndpointError::Missing {
            variable: TOKEN_VARIABLE,
        })?;
        Self::new(path, token)
    }

    /// The endpoint for a path, with a fresh random token.
    ///
    /// This is the launcher's side of the contract: it mints the token, puts it
    /// in the environment of both processes and hands the path over.  The
    /// randomness comes from the operating system's own source via `getrandom`,
    /// which is a few hundred lines of audited syscall wrapper rather than a
    /// generator with a personality; it is not used anywhere in the codec,
    /// because a codec that needed entropy could not be tested deterministically.
    pub fn with_generated_token(path: impl Into<PathBuf>) -> Result<Self, EndpointError> {
        use std::fmt::Write as _;

        let mut bytes = [0_u8; TOKEN_BYTES];
        getrandom::fill(&mut bytes).map_err(|error| EndpointError::Entropy {
            reason: error.to_string(),
        })?;
        let mut token = String::with_capacity(TOKEN_HEX_CHARS);
        for byte in bytes {
            write!(token, "{byte:02x}").expect("writing to a String cannot fail");
        }
        Self::new(path, token)
    }

    /// The socket's path.
    #[must_use]
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// The handshake token, which the peer echoes byte for byte.
    #[must_use]
    pub fn token(&self) -> &str {
        &self.token
    }
}

/// Why an endpoint could not be built.
#[derive(Debug)]
pub enum EndpointError {
    /// One of the two environment variables is not set.
    Missing {
        /// The variable that is missing, named so the launcher's author can fix
        /// the launcher rather than guess.
        variable: &'static str,
    },
    /// The socket path is not absolute.
    NotAbsolute {
        /// The path as it was given, kept for the error sentence.
        path: PathBuf,
    },
    /// The token is not the 64 lowercase hex characters the contract fixes.
    InvalidToken {
        /// Which rule the token broke.
        reason: String,
    },
    /// The operating system's random number source failed.
    Entropy {
        /// What the source said.
        reason: String,
    },
}

impl fmt::Display for EndpointError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Missing { variable } => {
                write!(formatter, "{variable} is not set")
            }
            Self::NotAbsolute { path } => write!(
                formatter,
                "the socket path {} is not absolute, and a relative one would mean different files in the two processes",
                path.display()
            ),
            Self::InvalidToken { reason } => write!(
                formatter,
                "{TOKEN_VARIABLE} is not a usable token: {reason}"
            ),
            Self::Entropy { reason } => {
                write!(
                    formatter,
                    "the operating system's entropy source failed: {reason}"
                )
            }
        }
    }
}

impl std::error::Error for EndpointError {}

/// Who the peer said it was in the handshake.
///
/// The `hello` carries the sender's name and version for one reason: the host has
/// to be able to *say* who connected -- `anansi-host`'s second observation
/// line is `core connected (anansi-core 0.2.1)` -- and a host that re-read the
/// hello itself would be a second handshake beside this one.  So the handshake
/// hands the identity out with the connection instead of consuming it, and the
/// server passes it to the handler by reference, which means a host that logs it
/// per request clones nothing.
///
/// The version here is the *program* version the peer sent, which is reported and
/// never compared; `protocol` is the wire version, which was compared and agreed
/// before this value existed.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Peer {
    /// The sender's own name, as a process listing and a log line spell it.
    pub name: String,
    /// The sender's own program version, for a log line and `--doctor`.
    pub version: String,
    /// The protocol version the peer declared.  For an accepted handshake it is
    /// always [`PROTOCOL_VERSION`], because anything else is refused; it is kept
    /// because a log line that quotes what the peer *said* is more honest than one
    /// that repeats what this side assumed.
    pub protocol: u32,
}

impl fmt::Display for Peer {
    /// `name version`, which is the shape a log line wants.
    ///
    /// The display is here rather than at the host's call site so that the two
    /// sides cannot disagree about how a peer is named in a report, and so that a
    /// missing name surfaces as an empty string in one place instead of in each
    /// log line.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "{} {}", self.name, self.version)
    }
}

/// What [`Listener::accept`] returns: a handshaken connection and who is on it.
///
/// The two travel together because a connection without its peer is what left the
/// host printing `core connected (…)` only after the core's *first request*, and
/// the peer without its connection is useless.  A caller that has no use for the
/// identity can ignore it (`accepted.connection`), and [`Accepted::serve`] runs
/// the request loop without taking it apart at all.
#[derive(Debug)]
pub struct Accepted {
    /// The connection, handshaken and ready for requests.
    pub connection: Connection,
    /// Who the peer said it was.
    pub peer: Peer,
}

/// Why a listener could not be bound.
#[derive(Debug)]
pub enum BindError {
    /// The socket file could not be removed, created or made private.
    Io(io::Error),
    /// Something that is not a socket is already at the path.
    Occupied {
        /// The path that is in the way.
        path: PathBuf,
    },
}

impl fmt::Display for BindError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(error) => write!(formatter, "the socket could not be bound: {error}"),
            Self::Occupied { path } => write!(
                formatter,
                "{} exists and is not a socket, so it is not stale state this host may delete",
                path.display()
            ),
        }
    }
}

impl std::error::Error for BindError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Io(error) => Some(error),
            Self::Occupied { .. } => None,
        }
    }
}

/// An absolute instant after which a wait gives up.
///
/// A deadline rather than a duration, because the caller computes it once: the
/// handshake, each request and each event wait share one, so a peer cannot
/// extend a timeout by sending something the receiver has to skip first.
#[derive(Clone, Copy, Debug)]
pub struct Deadline {
    at: Option<Instant>,
}

impl Deadline {
    /// A deadline that never expires.
    ///
    /// The server receives with this, because a request may legitimately take as
    /// long as the engine takes: the *client* owns the timeout of a request, and
    /// the server answering with a second timeout of its own would only turn one
    /// deadline into two.
    #[must_use]
    pub const fn never() -> Self {
        Self { at: None }
    }

    /// A deadline `timeout` from now.
    ///
    /// A timeout so large that the monotonic clock cannot represent it is treated
    /// as no deadline at all, which is what a caller passing the largest possible
    /// duration means; the alternative would be a panic on an argument.
    #[must_use]
    pub fn after(timeout: Duration) -> Self {
        Self {
            at: Instant::now().checked_add(timeout),
        }
    }

    /// What is left of the deadline, or [`None`] when it never expires.
    ///
    /// A zero duration means the deadline has passed; the caller does not need a
    /// second question to tell the two apart.
    #[must_use]
    pub fn remaining(&self) -> Option<Duration> {
        self.at
            .map(|at| at.saturating_duration_since(Instant::now()))
    }

    /// Whether the deadline has passed.
    #[must_use]
    pub fn expired(&self) -> bool {
        self.remaining().is_some_and(|left| left.is_zero())
    }
}

/// The host's end of the socket: bound, private, and ready to accept the core.
pub struct Listener {
    listener: Box<dyn LocalListener>,
    path: PathBuf,
    token: String,
}

impl Listener {
    /// Bind the endpoint's path as a private Unix socket.
    ///
    /// A stale socket left by a host that was killed is removed first, because a
    /// restart is the normal case the launcher has to survive and refusing to
    /// bind would make every unclean exit permanent.  A path occupied by anything
    /// that is not a socket is *not* removed: deleting a file this host did not
    /// create, because it was passed the wrong path, is worse than failing.
    ///
    /// The mode is set immediately after the bind.  Between the two there is a
    /// window in which the socket exists with the process's umask -- a window
    /// nobody can widen from outside, and one the token covers: a peer that
    /// connects in it still cannot get past the handshake.
    ///
    /// `platform` supplies the two operations this module must not name a unix
    /// API for itself (M8-02): whether a path is a socket, and the mode the
    /// socket file is given.
    pub fn bind(endpoint: &Endpoint, platform: &dyn Platform) -> Result<Self, BindError> {
        let path = endpoint.path().to_path_buf();
        match platform.is_socket(&path) {
            Ok(true) => {
                std::fs::remove_file(&path).map_err(BindError::Io)?;
            }
            Ok(false) => return Err(BindError::Occupied { path }),
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(BindError::Io(error)),
        }

        let listener = platform.bind_local(&path).map_err(BindError::Io)?;
        if let Err(error) = platform.make_private_socket(&path) {
            // A socket that cannot be made private must not be left behind: a
            // peer could connect to it, and the mode is one of the two gates.
            let _ = std::fs::remove_file(&path);
            return Err(BindError::Io(error));
        }
        Ok(Self {
            listener,
            path,
            token: endpoint.token().to_owned(),
        })
    }

    /// The path the socket is bound to.
    #[must_use]
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// The user this endpoint belongs to, when the tier that bound it reports one.
    ///
    /// It is the uid an accepted peer has to run as (M7-06, R-2), and it is here so
    /// a report or a test can say which user a socket is for without an OS call of
    /// its own.
    #[must_use]
    pub fn owner(&self) -> Option<PeerCredentials> {
        self.listener.owner()
    }

    /// Accept the core's connection and complete the handshake.
    ///
    /// The hello is validated in the order that matters: the line must be a
    /// hello, the token must match this listener's byte for byte, and only then
    /// is the version agreement written back.  Every failure drops the
    /// connection, which is the protocol's own rule -- a rejected handshake is a
    /// closed socket, not an error answer -- because there is no agreed version
    /// to shape an error in and no id to address one to.
    ///
    /// The sender's name and version come back with the connection as a [`Peer`],
    /// because they exist for exactly one purpose: letting the host say who
    /// connected.  A caller that only wants the socket reads `accepted.connection`
    /// and ignores the rest.
    pub async fn accept(&self, handshake_timeout: Duration) -> Result<Accepted, HandshakeError> {
        self.accept_with_engine(handshake_timeout, None).await
    }

    /// Accept the core's connection, and tell it which engine this host drives.
    ///
    /// The engine travels in `hello-ack` because it is a fact about the host that
    /// the core needs before its first `view.create`: the core names the engine it
    /// wants in every view, and a host that quietly attached another one would be
    /// the silent approximation the project refuses.  A host with no engine passes
    /// `None`, and the core keeps its own default.
    ///
    /// # Errors
    ///
    /// The same failures as [`Listener::accept`]: a bad token, a version this host
    /// does not speak, a timeout, or a socket error.
    pub async fn accept_with_engine(
        &self,
        handshake_timeout: Duration,
        engine: Option<&str>,
    ) -> Result<Accepted, HandshakeError> {
        let mut connection = self.accept_raw().await.map_err(HandshakeError::Io)?;
        // The third gate, and the first one asked: a socket in a private runtime
        // directory belongs to the user who bound it, so a peer running as another
        // user is refused before it is allowed to say anything at all (M7-06, R-2).
        // A tier that cannot report credentials answers `None` on both sides and the
        // check is skipped -- the mode-0600 socket and the token are still the two
        // gates that hold there.
        if let (Some(peer), Some(owner)) = (connection.credentials(), self.listener.owner())
            && peer.uid != owner.uid
        {
            return Err(HandshakeError::ForeignPeer {
                uid: peer.uid,
                expected: owner.uid,
            });
        }
        let hello = connection.recv(Deadline::after(handshake_timeout)).await?;
        let (protocol, name, version, token) = match hello {
            Message::Hello {
                protocol,
                name,
                version,
                token,
            } => (protocol, name, version, token),
            other => {
                return Err(HandshakeError::Unexpected {
                    envelope: other.envelope(),
                });
            }
        };
        if token != self.token {
            return Err(HandshakeError::BadToken);
        }
        if protocol != PROTOCOL_VERSION {
            return Err(HandshakeError::UnsupportedVersion {
                got: protocol,
                expected: PROTOCOL_VERSION,
            });
        }
        connection
            .send(&Message::HelloAck {
                protocol: PROTOCOL_VERSION,
                engine: engine.map(str::to_owned),
            })
            .await
            .map_err(HandshakeError::Io)?;
        Ok(Accepted {
            connection,
            peer: Peer {
                name,
                version,
                protocol,
            },
        })
    }

    /// Accept a connection without the handshake.
    ///
    /// The handshake is the normal path; this exists for the two callers that
    /// must speak first, and both are honest: a test that has to send a
    /// deliberately wrong hello cannot go through [`Listener::accept`], which
    /// would reject it before the test saw anything, and a future transport that
    /// negotiates differently can reuse the framing.  A caller that uses this
    /// owns the handshake, which means it owns the token check.
    pub async fn accept_raw(&self) -> Result<Connection, io::Error> {
        let stream = self.listener.accept().await?;
        Ok(Connection::new(stream))
    }
}

impl fmt::Debug for Listener {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("Listener")
            .field("path", &self.path)
            .finish_non_exhaustive()
    }
}

/// Why a handshake did not complete.
///
/// Every variant means the connection is closed; they differ in what the host
/// should say about it.  A `BadToken` is a peer that is not the core and is worth
/// a log line and a policy decision, while `Closed` is a core that went away
/// before it said hello and is worth a restart.
#[derive(Debug)]
pub enum HandshakeError {
    /// The peer did not say anything within the handshake timeout.
    Timeout,
    /// The peer closed the connection before the handshake finished.
    Closed,
    /// The socket failed.
    Io(io::Error),
    /// The peer's first line was not a message this version can read.
    Decode(DecodeError),
    /// The token the peer sent is not this host's token.
    BadToken,
    /// The peer declared a protocol version this side does not speak.
    UnsupportedVersion {
        /// The version the peer asked for.
        got: u32,
        /// The version this side speaks.
        expected: u32,
    },
    /// The socket said the peer runs as another user.
    ForeignPeer {
        /// The uid the operating system reported for the peer.
        uid: u32,
        /// The uid the endpoint belongs to.
        expected: u32,
    },
    /// The peer's first line was a message, but not a `hello` or a `hello-ack`.
    Unexpected {
        /// The envelope the peer sent instead.
        envelope: &'static str,
    },
}

impl fmt::Display for HandshakeError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Timeout => formatter.write_str("the peer did not complete the handshake in time"),
            Self::Closed => formatter.write_str("the peer closed the connection before the handshake"),
            Self::Io(error) => write!(formatter, "the handshake failed on the socket: {error}"),
            Self::Decode(error) => write!(formatter, "the handshake line is not a message: {error}"),
            Self::BadToken => formatter.write_str(
                "the peer's handshake token does not match this host's, so it is not the process the launcher started",
            ),
            Self::UnsupportedVersion { got, expected } => write!(
                formatter,
                "the peer speaks protocol {got} and this side speaks {expected}"
            ),
            Self::ForeignPeer { uid, expected } => write!(
                formatter,
                "the peer runs as uid {uid} and this endpoint belongs to uid {expected}, so it is refused: the socket in the runtime directory is its owner's (README.org, Section 5.3)"
            ),
            Self::Unexpected { envelope } => write!(
                formatter,
                "the peer sent a {envelope} where the handshake belongs"
            ),
        }
    }
}

impl std::error::Error for HandshakeError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Io(error) => Some(error),
            Self::Decode(error) => Some(error),
            Self::Timeout
            | Self::Closed
            | Self::BadToken
            | Self::UnsupportedVersion { .. }
            | Self::Unexpected { .. }
            | Self::ForeignPeer { .. } => None,
        }
    }
}

impl From<RecvError> for HandshakeError {
    fn from(error: RecvError) -> Self {
        match error {
            RecvError::Timeout => Self::Timeout,
            RecvError::Closed => Self::Closed,
            RecvError::Io(error) => Self::Io(error),
            // A handshake line that declares another protocol version is the
            // handshake's own failure, not a decoding accident: the caller needs
            // "the peer speaks 2" to decide whether to report a version skew or a
            // corrupt peer, and the decoder already knows which it is.
            RecvError::Decode {
                error: DecodeError::UnsupportedVersion { got, expected },
                ..
            } => Self::UnsupportedVersion { got, expected },
            RecvError::Decode { error, .. } => Self::Decode(error),
            RecvError::TooLarge { len } => Self::Decode(DecodeError::TooLarge { len }),
        }
    }
}

/// Why a receive did not produce a message.
///
/// The variants are split by what the receiver can still do: `Decode` means the
/// frame was intact and the *message* was wrong, so the connection can continue
/// and the peer can be told; `TooLarge` and `Closed` mean the stream itself is
/// finished.  That distinction is exactly the one the server needs to decide
/// between answering `malformed` and closing.
#[derive(Debug)]
pub enum RecvError {
    /// The deadline passed with no complete line.
    Timeout,
    /// The peer closed the connection at a line boundary.
    Closed,
    /// The peer sent a line longer than [`MAX_LINE_BYTES`] without a newline.
    TooLarge {
        /// How many bytes were buffered when the bound was crossed.
        len: usize,
    },
    /// A complete line was read but is not a message, with the line kept so the
    /// receiver can tell whether it can still be answered.
    Decode {
        /// Why the line is not a message.
        error: DecodeError,
        /// The line, as it arrived, without its newline.
        line: String,
    },
    /// The socket failed.
    Io(io::Error),
}

impl fmt::Display for RecvError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Timeout => formatter.write_str("no message arrived before the deadline"),
            Self::Closed => formatter.write_str("the peer closed the connection"),
            Self::TooLarge { len } => write!(
                formatter,
                "the peer sent more than {MAX_LINE_BYTES} bytes ({len} so far) without a newline"
            ),
            Self::Decode { error, .. } => write!(formatter, "{error}"),
            Self::Io(error) => write!(formatter, "the socket failed: {error}"),
        }
    }
}

impl std::error::Error for RecvError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Io(error) => Some(error),
            Self::Decode { error, .. } => Some(error),
            Self::Timeout | Self::Closed | Self::TooLarge { .. } => None,
        }
    }
}

/// A connected peer: framed lines in, framed lines out.
///
/// The buffer belongs to the connection, not to the call, so a message split
/// across two socket reads is still one message, and a receive that gives up on
/// its deadline leaves the bytes it already read in place: a timeout costs the
/// caller the wait, never a message.
pub struct Connection {
    reader: ReadHalf<BoxedStream>,
    writer: WriteHalf<BoxedStream>,
    buffer: Vec<u8>,
    credentials: Option<PeerCredentials>,
}

impl Connection {
    /// A connection over a stream this side already has.
    ///
    /// Used by [`Listener`] after an accept, and by a caller that has to speak
    /// first -- a test sending a deliberately wrong hello, or a launcher that
    /// negotiates in its own order.  A caller that builds one by hand owns the
    /// handshake.
    #[must_use]
    pub fn new(stream: BoxedStream) -> Self {
        // The accept read the peer's credentials off the socket before it handed
        // the stream over (M7-06, R-2), so they travel with the connection: the
        // handshake is where they are checked, and nothing below it can lose them.
        let credentials = stream.credentials();
        let (reader, writer) = tokio::io::split(stream);
        Self {
            reader,
            writer,
            buffer: Vec::new(),
            credentials,
        }
    }

    /// Who the operating system said is on the other end, when the tier that
    /// accepted this connection reports peer credentials.
    ///
    /// `None` is a client-side connection or a tier whose socket has no
    /// peer-credential call; the `peer-credentials` service row in `--doctor` says
    /// which tiers report them.
    #[must_use]
    pub fn credentials(&self) -> Option<PeerCredentials> {
        self.credentials
    }

    /// Send one message as one line.
    ///
    /// The newline is added here and nowhere else, and the flush is part of the
    /// send: a caller that writes an answer and then closes the socket must not
    /// lose it to a buffer, so "sent" means handed to the OS.
    pub async fn send(&mut self, message: &Message) -> Result<(), io::Error> {
        self.send_line(&codec::encode(message)).await
    }

    /// Send a line verbatim.
    ///
    /// This exists for the receivers, not for the senders: a test has to be able
    /// to put a malformed line on a real socket to prove that the other side
    /// rejects it, and a diagnostic tool has to be able to replay one.  A line
    /// that contains a newline would break the framing, so it is refused rather
    /// than quietly split into two messages.
    pub async fn send_line(&mut self, line: &str) -> Result<(), io::Error> {
        if line.contains('\n') {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "a message is one line, and this one contains a newline",
            ));
        }
        let mut framed = String::with_capacity(line.len() + 1);
        framed.push_str(line);
        framed.push('\n');
        self.writer.write_all(framed.as_bytes()).await?;
        self.writer.flush().await
    }

    /// Receive the next message, giving up at the deadline.
    ///
    /// Blank lines are skipped: a stray newline is framing noise from a peer or a
    /// tool, not a message, and killing a working connection over one would be a
    /// worse answer than ignoring it.  A trailing carriage return is stripped for
    /// the same reason -- a peer that writes CRLF is still speaking the protocol.
    pub async fn recv(&mut self, deadline: Deadline) -> Result<Message, RecvError> {
        loop {
            if let Some(index) = self.buffer.iter().position(|byte| *byte == b'\n') {
                let mut line: Vec<u8> = self.buffer.drain(..=index).collect();
                line.pop();
                if line.last() == Some(&b'\r') {
                    line.pop();
                }
                if line.is_empty() {
                    continue;
                }
                let line = String::from_utf8(line).map_err(|_| RecvError::Decode {
                    error: DecodeError::NotJson {
                        reason: "the line is not valid UTF-8".to_owned(),
                    },
                    line: String::new(),
                })?;
                return codec::decode_line(&line)
                    .map_err(|error| RecvError::Decode { error, line });
            }

            if self.buffer.len() > MAX_LINE_BYTES {
                return Err(RecvError::TooLarge {
                    len: self.buffer.len(),
                });
            }

            let mut chunk = [0_u8; READ_CHUNK];
            let read = self.reader.read(&mut chunk);
            let count = match deadline.remaining() {
                None => read.await.map_err(RecvError::Io)?,
                Some(left) if left.is_zero() => return Err(RecvError::Timeout),
                Some(left) => match time::timeout(left, read).await {
                    Ok(result) => result.map_err(RecvError::Io)?,
                    Err(_) => return Err(RecvError::Timeout),
                },
            };
            if count == 0 {
                return Err(if self.buffer.is_empty() {
                    RecvError::Closed
                } else {
                    RecvError::Decode {
                        error: DecodeError::NotJson {
                            reason: "the connection closed in the middle of a line".to_owned(),
                        },
                        line: String::from_utf8_lossy(&self.buffer).into_owned(),
                    }
                });
            }
            self.buffer.extend_from_slice(&chunk[..count]);
        }
    }
}

impl fmt::Debug for Connection {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("Connection")
            .field("buffered", &self.buffer.len())
            .finish_non_exhaustive()
    }
}

/// Connect to the host and complete the handshake as the core does.
///
/// The sender's name and version are this crate's, because that is what a Rust
/// caller in this workspace is: a test, a diagnostic or the launcher's helper.
/// A caller with its own identity uses [`connect_as`].
pub async fn connect(
    platform: &dyn Platform,
    endpoint: &Endpoint,
    handshake_timeout: Duration,
) -> Result<Connection, HandshakeError> {
    connect_as(
        platform,
        endpoint,
        env!("CARGO_PKG_NAME"),
        env!("CARGO_PKG_VERSION"),
        handshake_timeout,
    )
    .await
}

/// Connect to the host, saying who is connecting.
///
/// The hello names the sender because the host's `--doctor` and its log want to
/// report *what* asked for a view, and the protocol carries the field for exactly
/// that.  The token is the endpoint's, sent verbatim: a mismatch is the host's
/// decision to make, and this side only learns of it by the socket closing.
pub async fn connect_as(
    platform: &dyn Platform,
    endpoint: &Endpoint,
    name: &str,
    version: &str,
    handshake_timeout: Duration,
) -> Result<Connection, HandshakeError> {
    let stream = platform
        .connect_local_stream(endpoint.path())
        .await
        .map_err(HandshakeError::Io)?;
    let mut connection = Connection::new(stream);
    let deadline = Deadline::after(handshake_timeout);
    connection
        .send(&Message::Hello {
            protocol: PROTOCOL_VERSION,
            name: name.to_owned(),
            version: version.to_owned(),
            token: endpoint.token().to_owned(),
        })
        .await
        .map_err(HandshakeError::Io)?;
    match connection.recv(deadline).await? {
        Message::HelloAck {
            protocol,
            engine: _,
        } if protocol == PROTOCOL_VERSION => Ok(connection),
        Message::HelloAck { protocol, .. } => Err(HandshakeError::UnsupportedVersion {
            got: protocol,
            expected: PROTOCOL_VERSION,
        }),
        other => Err(HandshakeError::Unexpected {
            envelope: other.envelope(),
        }),
    }
}

#[cfg(test)]
mod tests {
    //! M7-06's R-2, the half a test can drive: the credential check itself.
    //!
    //! A test cannot become another user, so the listener's answer about whose
    //! endpoint it is is wrapped: the socket is real, the accept is real, and only
    //! the owner's uid is the one a foreign peer would not match.  What is proved
    //! is the *order* -- the check comes before the peer is allowed to say hello --
    //! which is the decision the ADR records.

    use std::future::Future;
    use std::pin::Pin;

    use anansi_platform::{BoxedStream, LocalListener, PeerCredentials, Platform};
    use anansi_platform_linux::LinuxPlatform;

    use super::{Endpoint, HandshakeError, Listener};

    /// A real listener that claims to belong to somebody else.
    struct Foreign {
        /// The real listener, whose accept, credentials and socket are untouched.
        inner: Box<dyn LocalListener>,
        /// The user the test says the endpoint belongs to.
        owner: PeerCredentials,
    }

    impl LocalListener for Foreign {
        fn accept(
            &self,
        ) -> Pin<Box<dyn Future<Output = std::io::Result<BoxedStream>> + Send + '_>> {
            self.inner.accept()
        }

        fn owner(&self) -> Option<PeerCredentials> {
            Some(self.owner)
        }
    }

    #[tokio::test]
    async fn a_peer_that_is_not_the_endpoints_user_is_refused_before_it_can_say_hello() {
        let directory =
            std::env::temp_dir().join(format!("anansi-ipc-foreign-{}", std::process::id()));
        std::fs::create_dir_all(&directory).expect("a temporary directory");
        let path = directory.join("anansi.sock");
        let endpoint = Endpoint::with_generated_token(&path).expect("a token");
        let platform = LinuxPlatform::new();

        let real = platform.bind_local(&path).expect("the socket binds");
        let owner = real.owner().expect("Linux reports the owner");
        let foreign = Foreign {
            inner: real,
            owner: PeerCredentials {
                uid: owner.uid.wrapping_add(1),
                ..owner
            },
        };
        let listener = Listener {
            listener: Box::new(foreign),
            path: path.clone(),
            token: endpoint.token().to_owned(),
        };

        let client_path = path.clone();
        let client = tokio::spawn(async move {
            // The foreign peer connects and says nothing: the refusal must not
            // wait for a hello it was never allowed to send.
            tokio::net::UnixStream::connect(&client_path)
                .await
                .expect("the socket is listening")
        });

        let refused = listener
            .accept_with_engine(std::time::Duration::from_secs(1), None)
            .await
            .expect_err("a peer from another user is refused");
        match refused {
            HandshakeError::ForeignPeer { uid, expected } => {
                assert_eq!(
                    uid, owner.uid,
                    "the refusal names the uid the kernel reported"
                );
                assert_eq!(
                    expected,
                    owner.uid.wrapping_add(1),
                    "and the uid the endpoint belongs to"
                );
            }
            other => panic!("the refusal must be the credential gate, got {other:?}"),
        }
        let sentence = refused.to_string();
        assert!(
            sentence.contains("uid") && sentence.contains("belongs to"),
            "the sentence names both uids: {sentence}"
        );
        let _ = client.await;
        let _ = std::fs::remove_dir_all(&directory);
    }
}
