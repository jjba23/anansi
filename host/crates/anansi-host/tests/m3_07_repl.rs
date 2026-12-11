// anansi-host -- `anansi repl`, through the real launcher and a real socket.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M3-07's client half: a person's terminal talking to the core's REPL socket.
//!
//! The core's half is asserted in `(veritas unit repl)` -- the socket is 0600, a
//! form is evaluated on the loop, and the round trip stays inside 5 ms.  What this
//! file proves is the other end: the `anansi repl` program finds the socket the
//! launcher named, sends what a person typed, prints the answers where a person
//! reads them, and says one sentence when there is nothing to talk to.
//!
//! The server here is a *fake* one -- a `UnixListener` that answers lines with the
//! core's JSON shape -- because the claim is about the client's reading and writing,
//! not about Scheme.  The two halves meet in the protocol, and the core's suite
//! proves its side of the same shape.

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::time::{SystemTime, UNIX_EPOCH};

/// The socket's file name, which both sides spell the same way.
const SOCKET_NAME: &str = "repl.sock";

fn temporary_dir() -> PathBuf {
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("the clock should be after the epoch")
        .as_nanos();
    let path = std::env::temp_dir().join(format!(
        "anansi-repl-client-{}-{}",
        std::process::id(),
        nonce
    ));
    std::fs::create_dir_all(&path).expect("the temporary directory should be made");
    path
}

/// Run `anansi repl` with the runtime directory the launcher would have made, and
/// with FORMS on its standard input.
fn run_repl(runtime: &Path, forms: &str) -> Output {
    let mut child = Command::new(env!("CARGO_BIN_EXE_anansi"))
        .arg("repl")
        .env("ANANSI_RUNTIME_DIR", runtime)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("the launcher should start");
    child
        .stdin
        .as_mut()
        .expect("standard input is piped")
        .write_all(forms.as_bytes())
        .expect("the forms should be written");
    child
        .wait_with_output()
        .expect("the launcher should finish")
}

#[test]
fn the_client_prints_values_and_reports_refusals() {
    let runtime = temporary_dir();
    let path = runtime.join(SOCKET_NAME);
    let listener = UnixListener::bind(&path).expect("the fake core should bind its socket");
    let server = std::thread::spawn(move || {
        let (stream, _) = listener.accept().expect("a client connects");
        let mut reader = BufReader::new(stream.try_clone().expect("the socket clones"));
        let mut writer = stream;
        let mut line = String::new();
        // The first form is answered with a value, the second with a refusal, so
        // the client's two paths are both driven.
        reader.read_line(&mut line).expect("the first form arrives");
        assert_eq!(line.trim_end(), "(+ 1 2)", "the form crosses verbatim");
        writeln!(writer, r#"{{"ok":true,"value":"3"}}"#).expect("the answer is written");
        writeln!(writer, r#"{{"ok":false,"error":"the form raised: boom"}}"#)
            .expect("the refusal is written");
        writer.flush().expect("the answers are flushed");
        // One more read, so the client's second line is known to have arrived.
        line.clear();
        let _ = reader.read_line(&mut line);
    });
    let output = run_repl(&runtime, "(+ 1 2)\n(car 1)\n");
    let _ = std::fs::remove_dir_all(&runtime);
    server.join().expect("the fake core should finish");

    assert!(
        output.status.success(),
        "the client exits cleanly: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let printed = String::from_utf8_lossy(&output.stdout);
    assert_eq!(printed.trim_end(), "3", "the value goes to standard output");
    let reported = String::from_utf8_lossy(&output.stderr);
    assert!(
        reported.contains("the form raised: boom"),
        "the refusal goes to standard error, where a terminal shows it: {reported}"
    );
}

#[test]
fn a_missing_repl_is_one_sentence_naming_the_row() {
    let runtime = temporary_dir();
    let output = run_repl(&runtime, "(+ 1 2)\n");
    let _ = std::fs::remove_dir_all(&runtime);
    assert_eq!(output.status.code(), Some(1), "there is nothing to talk to");
    let reported = String::from_utf8_lossy(&output.stderr);
    assert!(
        reported.contains("no REPL is listening on"),
        "the sentence names what is missing: {reported}"
    );
    assert!(
        reported.contains("(anansi! 'repl 'on)"),
        "and the row that would open one: {reported}"
    );
    assert!(
        output.stdout.is_empty(),
        "nothing was printed as an answer: {}",
        String::from_utf8_lossy(&output.stdout)
    );
}

#[test]
fn an_answer_the_client_cannot_read_is_reported_not_printed() {
    let runtime = temporary_dir();
    let path = runtime.join(SOCKET_NAME);
    let listener = UnixListener::bind(&path).expect("the fake core should bind its socket");
    let server = std::thread::spawn(move || {
        let (stream, _) = listener.accept().expect("a client connects");
        let mut reader = BufReader::new(stream.try_clone().expect("the socket clones"));
        let mut writer = stream;
        let mut line = String::new();
        reader.read_line(&mut line).expect("the form arrives");
        writeln!(writer, "this is not an answer").expect("the answer is written");
        writer.flush().expect("the answer is flushed");
        line.clear();
        let _ = reader.read_line(&mut line);
    });
    let output = run_repl(&runtime, "(+ 1 2)\n");
    let _ = std::fs::remove_dir_all(&runtime);
    server.join().expect("the fake core should finish");

    assert!(
        output.status.success(),
        "a bad answer is not a broken session"
    );
    let reported = String::from_utf8_lossy(&output.stderr);
    assert!(
        reported.contains("not JSON"),
        "the client says what it could not read: {reported}"
    );
}
