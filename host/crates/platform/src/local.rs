// anansi-platform -- the portable local transport.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The local transport: the socket two anansi processes reach each other through
//! (README.md, the platform model and tiers and the IPC; task M8-02).
//!
//! The host and the core are two processes, and the protocol between them is
//! newline-delimited JSON over a local socket: a Unix socket on Linux, a named
//! pipe on the Windows tier when it arrives (M11).  *Which* socket a tier offers
//! is the platform's, and it is the only thing about the transport that differs:
//! the framing, the handshake and the deadlines are the same bytes on every tier
//! and belong to `anansi-ipc`.
//!
//! So this module is the shape the protocol crate holds, and nothing more:
//!
//! - [`LocalStream`] -- a connected stream, as the framing needs it (async read,
//!   async write, `Unpin`, `Send`).  A blanket implementation hands the trait to
//!   every type that already is one, so a platform crate boxes its own socket
//!   and `anansi-ipc` never names that socket.
//! - [`LocalListener`] -- a bound endpoint, whose one question is "accept the
//!   next connection" (the host serves exactly one, which is the protocol's own
//!   rule; a second accept is not this module's business to refuse).
//! - [`BoxedStream`] and [`BoxedConnect`] -- what the two answer with, so the
//!   [`Platform`](crate::Platform) trait stays object-safe: the ipc crate holds a
//!   `&dyn Platform` and cannot be generic over a tier.
//!
//! # Why the futures are boxed
//!
//! Accepting and connecting are asynchronous, and an `async fn` in a trait is
//! not callable through `&dyn Platform`.  A boxed future is the price of a
//! trait that three crates implement and one crate holds as a trait object; the
//! allocation is per connection, not per message, so nothing on the framed path
//! pays it.
//!
//! # What is not here
//!
//! No framing, no handshake, no token, no deadline.  A deadline is the protocol
//! crate's `Deadline` and the socket's own timeouts are the caller's; a
//! `connect` here waits as long as the operating system makes it wait, which on
//! a local socket is either immediate or `ECONNREFUSED`.  Nothing in this module
//! retries, and nothing here decides that a connection is valid.

use std::future::Future;
use std::io;
use std::pin::Pin;
use std::task::{Context, Poll};

use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};

/// A connected local stream: what the protocol's framed lines travel on.
///
/// A blanket implementation covers every type that is already an asynchronous
/// byte stream, so a platform crate writes `Box::new(unix_stream)` and no crate
/// above it learns which socket type that was.
pub trait LocalStream: AsyncRead + AsyncWrite + Unpin + Send {}

impl<T: AsyncRead + AsyncWrite + Unpin + Send> LocalStream for T {}

/// What the operating system said about the process on the other end of a local
/// stream (M7-06's R-2, `docs/security.md`).
///
/// Three numbers and no OS type: the uid and gid the peer runs as, and its pid when
/// the tier reports one (Linux does through `SO_PEERCRED`; a tier whose socket has
/// no such call answers `None` for the whole value rather than guessing).  The
/// numbers are what [`Platform`](crate::Platform) compares against its own -- this
/// crate never calls `getuid` itself, so the credential check has one home per tier
/// and no OS conditional above them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct PeerCredentials {
    /// The user id the peer runs as.
    pub uid: u32,
    /// The group id the peer runs as.
    pub gid: u32,
    /// The peer's process id, when the tier reports one.
    pub pid: Option<u32>,
}

impl std::fmt::Display for PeerCredentials {
    /// `uid 1000 gid 1000 pid 4242`, which is what a refusal sentence wants.
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self.pid {
            Some(pid) => write!(formatter, "uid {} gid {} pid {pid}", self.uid, self.gid),
            None => write!(formatter, "uid {} gid {}", self.uid, self.gid),
        }
    }
}

/// A connected stream as a value the protocol crate can hold.
///
/// A trait object and not a generic, because `anansi-ipc` holds one connection
/// per process and asks the platform for it through a `&dyn Platform`: a generic
/// stream type would make every function that touches a connection generic too,
/// for a value that is only ever the tier's own socket.
///
/// It carries the peer credentials the tier read when it accepted the connection
/// (M7-06, R-2): the protocol crate checks them against the user the endpoint
/// belongs to, and it can only do that if the accept hands them over with the
/// stream.  A connect has no peer to describe yet in the same sense -- the server's
/// credentials are the listener's business -- so that side passes `None`.
pub struct BoxedStream {
    /// The tier's own socket, as the framing needs it.
    inner: Box<dyn LocalStream>,
    /// Who the accept said is on the other end, when the tier can say.
    credentials: Option<PeerCredentials>,
}

impl std::fmt::Debug for BoxedStream {
    /// A stream is its credentials and nothing else: the socket behind it has no
    /// `Debug`, and a report that printed it would be printing an fd.
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("BoxedStream")
            .field("credentials", &self.credentials)
            .finish_non_exhaustive()
    }
}

impl BoxedStream {
    /// A stream and what the accept learned about its peer.
    #[must_use]
    pub fn new(inner: Box<dyn LocalStream>, credentials: Option<PeerCredentials>) -> Self {
        Self { inner, credentials }
    }

    /// Who is on the other end, when the tier that accepted it knows.
    ///
    /// `None` is a tier whose socket has no peer-credential call (M10, M11) or a
    /// client-side stream: a refusal or a check cannot be built on it, which is
    /// what the `peer-credentials` service row reports.
    #[must_use]
    pub fn credentials(&self) -> Option<PeerCredentials> {
        self.credentials
    }
}

impl AsyncRead for BoxedStream {
    fn poll_read(
        mut self: Pin<&mut Self>,
        context: &mut Context<'_>,
        buffer: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        Pin::new(&mut *self.inner).poll_read(context, buffer)
    }
}

impl AsyncWrite for BoxedStream {
    fn poll_write(
        mut self: Pin<&mut Self>,
        context: &mut Context<'_>,
        buffer: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut *self.inner).poll_write(context, buffer)
    }

    fn poll_flush(mut self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut *self.inner).poll_flush(context)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut *self.inner).poll_shutdown(context)
    }
}

/// The future a connect answers with.
///
/// It owns what it needs -- the path it was handed -- so it borrows nothing and
/// every caller awaits it wherever it likes.  One path's worth of allocation for
/// one connection, which is the same price the boxed future already pays.
pub type BoxedConnect = Pin<Box<dyn Future<Output = io::Result<BoxedStream>> + Send + 'static>>;

/// A bound local endpoint: the host's side of the socket.
///
/// One question and no more.  Binding, the file mode and the removal of a stale
/// socket are the platform's own business -- [`Platform::bind_local`] answers
/// them -- and a listener that also framed or timed would be a second protocol
/// implementation.
///
/// [`Platform::bind_local`]: crate::Platform::bind_local
pub trait LocalListener: Send + Sync {
    /// Accept the next connection.
    ///
    /// The future resolves when a peer connects, and fails with the
    /// operating system's error when the accept itself fails.
    fn accept(&self) -> Pin<Box<dyn Future<Output = io::Result<BoxedStream>> + Send + '_>>;

    /// The user this endpoint belongs to, when the tier can say.
    ///
    /// A socket in a private runtime directory belongs to the process that bound
    /// it, so the only peer an accept should admit is one running as the same
    /// user (M7-06, R-2).  The answer is the *listener's* credentials -- taken when
    /// it was bound -- so a caller can compare the peer's uid with it without an
    /// OS call of its own.  `None` is a tier that does not report them; the
    /// `peer-credentials` service row says which tiers do.
    fn owner(&self) -> Option<PeerCredentials> {
        None
    }
}
