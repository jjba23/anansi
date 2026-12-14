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

use std::io;
use std::os::unix::net::UnixStream;
use std::path::Path;

use anansi_platform::LocalConnection;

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

#[cfg(test)]
mod tests {
    //! The transport's own tests: a real socket, in this process, with no other
    //! OS and no display.

    use std::io::{BufRead, BufReader, Write};
    use std::os::unix::net::UnixListener;

    use super::connect_local;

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
}
