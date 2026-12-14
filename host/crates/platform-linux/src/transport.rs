// anansi-platform-linux -- the Linux implementation of the platform services.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Connecting to a local socket, as the two directions a caller reads and writes
//! (README.org, Sections 3.5 and 4.8; task M8-02).
//!
//! On Linux a local socket is a `AF_UNIX` socket at a path, and this module is
//! the one place in the tree where connecting to one names that.  The portable
//! half is [`anansi_platform::LocalConnection`]: a reader and a writer, which is
//! all the REPL client needs and all it can use.
//!
//! # Why two handles and not one stream
//!
//! The REPL protocol is one line in and one line out, and the client reads and
//! writes on either side of the same round trip: a single stream borrowed for
//! both would have to be interleaved by hand.  On a Unix socket a second handle
//! is `try_clone`, which duplicates the descriptor; the platform crate makes it
//! so that the caller never has to know that is how a socket is cloned, and the
//! Windows tier's named pipe answers the same question its own way (M11).
//!
//! # What is not here
//!
//! No listener, no deadline, no framing.  The listener is the *core's* -- it
//! binds the REPL socket and answers one line per line of Scheme (Section 4.8) --
//! and the host's own listener is the IPC crate's, which speaks tokio's async
//! transport and a protocol this module has no business knowing.  A connect is a
//! single blocking call, and a caller that needs it to give up needs a deadline
//! of its own, not a second one hidden here.

use std::future::Future;
use std::io;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::pin::Pin;

use anansi_platform::{BoxedConnect, BoxedStream, LocalConnection, LocalListener};

/// Connect to the local socket at `path`, as a reader and a writer.
///
/// The error is the operating system's, unchanged: a missing socket is
/// [`io::ErrorKind::NotFound`], a refused one is
/// [`io::ErrorKind::ConnectionRefused`], and the sentence a caller prints names
/// the path so a person reading it knows which socket.  Turning "nothing is
/// listening" into a sentence of this crate's own would lose which of the two it
/// was.
///
/// # Errors
///
/// The operating system's error when nothing is listening at `path`, the path is
/// not a socket, or a second handle for the writer cannot be made.
pub(crate) fn connect_local(path: &Path) -> io::Result<LocalConnection> {
    let stream = UnixStream::connect(path)?;
    let writer = stream.try_clone()?;
    Ok(LocalConnection {
        reader: Box::new(stream),
        writer: Box::new(writer),
    })
}

/// Bind the local endpoint at `path`, as a listener the protocol crate can hold.
///
/// A Unix socket at a path: `AF_UNIX`, `SOCK_STREAM`, through tokio so that the
/// accept is asynchronous.  The file's mode and the removal of a stale socket are
/// the caller's, through `make_private_socket` and `is_socket`, because both
/// questions already have one answer in this crate and a bind that also chose a
/// mode would be a second.
///
/// # Errors
///
/// The operating system's error when the socket cannot be bound: a path already in
/// use, a directory that does not exist, a permission refused.
pub(crate) fn bind_local(path: &Path) -> io::Result<Box<dyn LocalListener>> {
    let listener = tokio::net::UnixListener::bind(path)?;
    Ok(Box::new(LinuxListener { listener }))
}

/// The Linux listener: a bound Unix socket, and nothing else.
struct LinuxListener {
    /// The bound socket the accept is asked of.
    listener: tokio::net::UnixListener,
}

impl LocalListener for LinuxListener {
    fn accept(&self) -> Pin<Box<dyn Future<Output = io::Result<BoxedStream>> + Send + '_>> {
        Box::pin(async move {
            let (stream, _) = self.listener.accept().await?;
            Ok(Box::new(stream) as BoxedStream)
        })
    }
}

/// Connect to the local endpoint at `path`, as an asynchronous stream.
///
/// The same `AF_UNIX` connect [`connect_local`] makes, without the second handle
/// and without blocking: the framing in `anansi-ipc` splits the stream itself, so
/// what it wants is one stream and no opinion about halves.  The synchronous form
/// stays for the REPL client, which is a person typing lines and has no event loop
/// to block.
///
/// # Errors
///
/// The operating system's error when nothing is listening at `path` or the
/// connection is refused.
pub(crate) fn connect_local_stream(path: &Path) -> BoxedConnect {
    let path = path.to_path_buf();
    Box::pin(async move {
        let stream = tokio::net::UnixStream::connect(&path).await?;
        Ok(Box::new(stream) as BoxedStream)
    })
}

#[cfg(test)]
mod tests {
    //! The transport's own tests: a real socket, in this process, with no other
    //! OS and no display.

    use std::io::{BufRead, BufReader, Write};
    use std::os::unix::net::UnixListener;

    use super::{bind_local, connect_local, connect_local_stream};

    /// A socket path of this process's own under the temporary directory.
    fn socket_path(tag: &str) -> std::path::PathBuf {
        std::env::temp_dir().join(format!(
            "anansi-transport-{tag}-{}.sock",
            std::process::id()
        ))
    }

    #[test]
    fn connect_local_connects_and_carries_bytes_both_ways() {
        let path = socket_path("round-trip");
        let _ = std::fs::remove_file(&path);
        let listener = UnixListener::bind(&path).expect("a listener in the temporary directory");

        let peer = std::thread::spawn({
            move || {
                let (stream, _) = listener.accept().expect("one connection");
                let mut reader = BufReader::new(stream.try_clone().expect("a second handle"));
                let mut line = String::new();
                reader.read_line(&mut line).expect("the client's line");
                let mut writer = stream;
                writeln!(writer, "echo:{}", line.trim_end()).expect("an answer");
            }
        });

        let mut connection = connect_local(&path).expect("the socket is listening");
        writeln!(connection.writer, "(anansi-version)").expect("the form reaches the core");
        connection.writer.flush().expect("the form is sent");
        let mut answer = String::new();
        BufReader::new(connection.reader)
            .read_line(&mut answer)
            .expect("the core's answer");
        assert_eq!(
            answer.trim_end(),
            "echo:(anansi-version)",
            "the two halves read and write the same connection"
        );

        peer.join().expect("the peer finished");
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn connecting_to_a_path_with_nothing_behind_it_is_the_os_error() {
        let path = socket_path("nothing");
        let _ = std::fs::remove_file(&path);
        let error = connect_local(&path).expect_err("nothing is listening");
        assert_eq!(
            error.kind(),
            std::io::ErrorKind::NotFound,
            "a missing socket is NotFound, not a sentence of this crate's own: {error}"
        );
    }

    /// The listener's half: one connection, and the bytes go both ways.
    ///
    /// This is the pair the protocol crate holds -- `bind_local` answers the
    /// listener, `connect_local_stream` answers the client, and the two meet on
    /// one stream -- proved with nothing above this crate.
    #[test]
    fn the_bound_listener_accepts_a_stream_and_the_two_talk() {
        use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _, BufReader};

        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .expect("a runtime with a reactor");

        let path = socket_path("async-round-trip");
        let _ = std::fs::remove_file(&path);
        runtime.block_on(async {
            let listener = bind_local(&path).expect("the endpoint binds");
            let client_path = path.clone();
            let client = tokio::spawn(async move {
                let mut stream = connect_local_stream(&client_path)
                    .await
                    .expect("the endpoint is listening");
                stream
                    .write_all(b"(anansi-version)\n")
                    .await
                    .expect("the form is sent");
                stream.flush().await.expect("the form is flushed");
                let mut answer = String::new();
                BufReader::new(stream)
                    .read_line(&mut answer)
                    .await
                    .expect("the answer is read");
                answer
            });

            let accepted = listener.accept().await.expect("one connection");
            let mut reader = BufReader::new(accepted);
            let mut line = String::new();
            reader
                .read_line(&mut line)
                .await
                .expect("the client's line");
            assert_eq!(line.trim_end(), "(anansi-version)");
            let mut stream = reader.into_inner();
            stream.write_all(b"\"0.40.0\"\n").await.expect("an answer");
            stream.flush().await.expect("the answer is flushed");

            let answer = client.await.expect("the client finished");
            assert_eq!(
                answer.trim_end(),
                "\"0.40.0\"",
                "the two halves of the platform's transport meet on one stream"
            );
        });
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn binding_a_path_that_is_taken_is_the_os_error() {
        // Binding registers the listener with the runtime's reactor, so this runs
        // in a runtime, the way the host does.
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .expect("a runtime with a reactor");
        runtime.block_on(async {
            let path = socket_path("taken");
            let _ = std::fs::remove_file(&path);
            let _held = bind_local(&path).expect("the endpoint binds");
            let error = match bind_local(&path) {
                Err(error) => error,
                Ok(_) => panic!("a second bind on the same path is refused"),
            };
            assert_eq!(
                error.kind(),
                std::io::ErrorKind::AddrInUse,
                "a taken path is AddrInUse, which is what the caller reports: {error}"
            );
            let _ = std::fs::remove_file(&path);
        });
    }
}
