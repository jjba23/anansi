// anansi-host -- `anansi repl`, the client half of the core's REPL socket.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The REPL's client (task M3-07, README.org, Section 4.8).
//!
//! The core's half is `(anansi repl)`: a Unix socket in the runtime directory,
//! mode 0600, that answers one line of JSON per line of Scheme.  This module is the
//! person's half: standard input goes to the socket, the answer's value comes back
//! on standard output, and the protocol is small enough that `socat - UNIX-CONNECT:`
//! drives the same socket.
//!
//! *Why a client and not a Guile in the loop.*  `guile -c '(connect ...)'` would
//! work for one form and would need the core's modules to parse the answer; a
//! hundred-line Rust client needs neither, prints an answer as it arrives, and is
//! the thing a person types.  It also keeps the one rule the design cares about:
//! the *core* decides what a form means, and this side only carries bytes.
//!
//! *Nothing here evaluates anything.*  A line is sent verbatim; the JSON that comes
//! back is either a value to print or a sentence to report, and neither is parsed as
//! Scheme.  A REPL client that tried to understand its answers would be a second
//! language implementation.
//!
//! The socket is not opened by this program: `anansi --config` and the run it starts
//! own that, and the row is `(anansi! 'repl 'on)`.  A missing socket is one sentence
//! naming the path -- the honest answer when somebody forgot the row.

use std::io::{BufRead, BufReader, Write};
use std::path::Path;
use std::process::ExitCode;

use anansi_platform::Platform;
use anansi_platform_linux::LinuxPlatform;

/// The file name of the core's REPL socket, which the launcher's runtime
/// directory holds (M3-07).  The core's `(anansi repl)` spells the same name, and
/// it composes it beside the IPC socket the launcher named, so the two processes
/// agree about one path without either of them naming a directory.
pub const SOCKET_NAME: &str = "repl.sock";

/// What one answer from the core means to a person.
#[derive(Debug, PartialEq, Eq)]
enum Answer {
    /// A value, printed as Scheme source by the core.
    Value(String),
    /// A refusal, as the one sentence the core's exception produced.
    Refusal(String),
}

/// Decode one line of the core's answer.
///
/// The shape is the core's: `{"ok":true,"value":"..."}` or
/// `{"ok":false,"error":"..."}`.  Anything else is a line this client cannot read,
/// which is reported rather than printed: a client that echoed an unknown line would
/// hide the disagreement between it and the core.
fn decode(line: &str) -> Result<Answer, String> {
    let value: serde_json::Value = serde_json::from_str(line)
        .map_err(|error| format!("the core's answer is not JSON: {error}"))?;
    let object = value
        .as_object()
        .ok_or_else(|| "the core's answer is not an object".to_string())?;
    match object.get("ok").and_then(serde_json::Value::as_bool) {
        Some(true) => object
            .get("value")
            .and_then(serde_json::Value::as_str)
            .map(|text| Answer::Value(text.to_string()))
            .ok_or_else(|| "an answer that is ok carries a value".to_string()),
        Some(false) => object
            .get("error")
            .and_then(serde_json::Value::as_str)
            .map(|text| Answer::Refusal(text.to_string()))
            .ok_or_else(|| "a refusal carries its sentence".to_string()),
        None => Err("the core's answer has no ok field".to_string()),
    }
}

/// Carry forms from `input` to the socket at `path`, and answers to `output`.
///
/// It is the whole loop, with its two streams as arguments so a test can drive it
/// without a terminal: one line in, one line out, until the input ends.  A blank
/// line is sent (the core answers an empty value) because it is what a person
/// pressed, and an answer the client cannot read is reported on `errors` and the
/// loop goes on -- a REPL whose typo ended the session would be a REPL nobody could
/// use.
fn run_with(
    path: &Path,
    mut input: impl BufRead,
    mut output: impl Write,
    mut errors: impl Write,
) -> ExitCode {
    let connection = match LinuxPlatform::new().connect_local(path) {
        Ok(connection) => connection,
        Err(error) => {
            eprintln!(
                "anansi: no REPL is listening on {}: {error}",
                path.display()
            );
            eprintln!("anansi: start the browser with (anansi! 'repl 'on) to open one");
            return ExitCode::FAILURE;
        }
    };
    let mut writer = connection.writer;
    let mut reader = BufReader::new(connection.reader);
    let mut line = String::new();
    loop {
        line.clear();
        match input.read_line(&mut line) {
            Ok(0) => return ExitCode::SUCCESS,
            Ok(_) => {}
            Err(error) => {
                eprintln!("anansi: could not read standard input: {error}");
                return ExitCode::FAILURE;
            }
        }
        let form = line.trim_end_matches(['\n', '\r']);
        if writeln!(writer, "{form}").is_err() || writer.flush().is_err() {
            eprintln!("anansi: the REPL closed before the form was sent");
            return ExitCode::FAILURE;
        }
        let mut answer = String::new();
        match reader.read_line(&mut answer) {
            Ok(0) => {
                eprintln!("anansi: the REPL closed without answering");
                return ExitCode::FAILURE;
            }
            Ok(_) => {}
            Err(error) => {
                eprintln!("anansi: could not read the answer: {error}");
                return ExitCode::FAILURE;
            }
        }
        match decode(answer.trim_end()) {
            Ok(Answer::Value(text)) => {
                let _ = writeln!(output, "{text}");
                let _ = output.flush();
            }
            Ok(Answer::Refusal(sentence)) => {
                let _ = writeln!(errors, "{sentence}");
                let _ = errors.flush();
            }
            Err(message) => {
                let _ = writeln!(errors, "anansi: {message}");
                let _ = errors.flush();
            }
        }
    }
}

/// Run `anansi repl` against the socket at `path`, on this process's streams.
pub fn run(path: &Path) -> ExitCode {
    let stdin = std::io::stdin();
    let stdout = std::io::stdout();
    let stderr = std::io::stderr();
    run_with(
        path,
        BufReader::new(stdin.lock()),
        stdout.lock(),
        stderr.lock(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_ok_answer_is_the_value_and_a_refusal_is_the_sentence() {
        assert_eq!(
            decode(r#"{"ok":true,"value":"3"}"#),
            Ok(Answer::Value("3".to_string()))
        );
        assert_eq!(
            decode(r#"{"ok":false,"error":"the form raised: boom"}"#),
            Ok(Answer::Refusal("the form raised: boom".to_string()))
        );
    }

    #[test]
    fn a_line_that_is_not_an_answer_is_a_sentence() {
        assert!(decode("not json").unwrap_err().contains("not JSON"));
        assert!(decode("[]").unwrap_err().contains("not an object"));
        assert!(
            decode(r#"{"ok":"yes"}"#)
                .unwrap_err()
                .contains("no ok field")
        );
        assert!(
            decode(r#"{"ok":true}"#)
                .unwrap_err()
                .contains("carries a value")
        );
        assert!(
            decode(r#"{"ok":false}"#)
                .unwrap_err()
                .contains("its sentence")
        );
    }
}
