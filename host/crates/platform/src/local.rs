// anansi-platform -- the portable local transport.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The local transport: the socket two anansi processes reach each other through
//! (README.org, Sections 3.5 and 5.3; task M8-02).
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

use tokio::io::{AsyncRead, AsyncWrite};

/// A connected local stream: what the protocol's framed lines travel on.
///
/// A blanket implementation covers every type that is already an asynchronous
/// byte stream, so a platform crate writes `Box::new(unix_stream)` and no crate
/// above it learns which socket type that was.
pub trait LocalStream: AsyncRead + AsyncWrite + Unpin + Send {}

impl<T: AsyncRead + AsyncWrite + Unpin + Send> LocalStream for T {}

/// A connected stream as a value the protocol crate can hold.
///
/// A trait object and not a generic, because `anansi-ipc` holds one connection
/// per process and asks the platform for it through a `&dyn Platform`: a generic
/// stream type would make every function that touches a connection generic too,
/// for a value that is only ever the tier's own socket.
pub type BoxedStream = Box<dyn LocalStream>;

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
}
