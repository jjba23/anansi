// The M0-02 done-when: a real socat transcript of a real anansi conversation.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The `socat` transcript: proof that the wire is the one README.md, the IPC
//! describes, taken by a tool that is not this crate.
//!
//! A Rust client proving a Rust server works says nothing about whether the
//! protocol is *debuggable*, and debuggability is the reason v0 is
//! newline-delimited JSON at all: `socat - UNIX-CONNECT:<socket>` should be all a
//! person needs to talk to the host by hand.  So this test drives the host with
//! `socat`: it feeds a scripted hello, a `view.create`, an unknown method and a
//! `quit`, reads the replies until the socket closes, asserts the exchange, prints
//! the transcript (`cargo test -- --nocapture` shows it) and writes it to
//! `reports/ipc-socat-transcript.txt`, which is where the milestone's evidence
//! lives.
//!
//! When `socat` is not on `PATH` the test prints a named reason and returns:
//! README.md, the testing and CI chapter says a test that cannot run is skipped with a named
//! reason, never silently passed, and there is no way for a test to report "skip"
//! other than saying so and returning.

use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Duration;

use serde_json::{Value, json};

use anansi_ipc::{Endpoint, Served, Server};
use anansi_platform_linux::LinuxPlatform;

/// How long the handshake may take.
const HANDSHAKE: Duration = Duration::from_secs(2);

/// How long the whole `socat` exchange may take.  It is generous because the
/// process is spawned from a test, and short enough that a hang fails the suite
/// instead of stalling CI.
const EXCHANGE: Duration = Duration::from_secs(30);

/// A socket path in a directory of this test's own.
fn socket_path() -> PathBuf {
    let directory = std::env::temp_dir().join(format!("anansi-ipc-{}-socat", std::process::id()));
    std::fs::create_dir_all(&directory).expect("the temporary directory must be creatable");
    directory.join("anansi.sock")
}

/// Whether `socat` can be run at all, and if not, why.
///
/// The check is a real invocation rather than a `PATH` search, because a binary
/// that exists and cannot execute is not available either.
fn socat_reason() -> Result<(), String> {
    match Command::new("socat").arg("-V").output() {
        Ok(output) if output.status.success() => Ok(()),
        Ok(output) => Err(format!(
            "socat is on PATH but `socat -V` failed with {}: {}",
            output.status,
            String::from_utf8_lossy(&output.stderr).trim()
        )),
        Err(error) => Err(format!(
            "socat is not on PATH ({error}); M0-02's transcript needs the socat binary, so put it on PATH and run the suite again"
        )),
    }
}

/// The script socat feeds the host: a handshake, a request, an unknown method and
/// a quit, exactly as a person would type them.
fn script(token: &str) -> String {
    let hello = json!({
        "hello": {
            "protocol": anansi_ipc::PROTOCOL_VERSION,
            "name": "anansi-core",
            "version": "0.2.1",
            "token": token,
        }
    });
    let create = json!({
        "id": 41,
        "method": "view.create",
        "params": {"buffer": "b7", "engine": "chromium"},
    });
    let unknown = json!({"id": 47, "method": "view.show", "params": {"view": "v7"}});
    let quit = json!({"id": 46, "method": "quit", "params": {}});
    format!("{hello}\n{create}\n{unknown}\n{quit}\n")
}

/// The host side of the conversation: a handler that answers what the script asks
/// and nothing else, so a wrong answer is visible in the transcript.  The peer is
/// not used here; the transcript's point is the wire, not the identity.
fn handler(
    _peer: &anansi_ipc::Peer,
    method: anansi_ipc::Method,
    params: Value,
) -> Result<Value, anansi_ipc::ErrorBody> {
    match method {
        anansi_ipc::Method::ViewCreate => Ok(json!({"view": "v7"})),
        anansi_ipc::Method::Quit => Ok(Value::Null),
        other => Err(anansi_ipc::ErrorBody::new(
            anansi_ipc::ErrorKind::CapabilityMissing,
            format!("the transcript host does not implement {other}"),
        )
        .with_reason(params.to_string())),
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn the_socat_transcript_shows_a_working_conversation() {
    if let Err(reason) = socat_reason() {
        eprintln!("SKIPPED the_socat_transcript_shows_a_working_conversation: {reason}");
        return;
    }

    let path = socket_path();
    let endpoint =
        Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
    let served_endpoint = endpoint.clone();
    let server = tokio::spawn(async move {
        Server::bind(&served_endpoint, HANDSHAKE, &LinuxPlatform::new())
            .expect("the socket must bind")
            .serve(handler)
            .await
    });
    wait_for_socket(&path).await;

    let input = script(endpoint.token());
    let connect = format!("UNIX-CONNECT:{}", path.display());
    // `socat` forwards bytes between stdin/stdout and the socket, so the scripted
    // lines go in and the host's answers come out, unframed by anything of ours.
    // The work runs on a blocking thread because `std::process` is blocking I/O and
    // blocking the async runtime for a process would be the one thing this crate's
    // concurrency rules forbid.
    let exchange = tokio::task::spawn_blocking({
        let connect = connect.clone();
        move || run_socat(&connect, &input)
    });
    let transcript = tokio::time::timeout(EXCHANGE, exchange)
        .await
        .expect("socat must finish within the exchange deadline")
        .expect("the socat task must not panic")
        .expect("socat must run");

    // The transcript is printed, because the milestone's evidence is that a person
    // can read the exchange, not that a struct equals another struct.
    println!("--- socat {connect} ---");
    println!("{transcript}");
    println!("--- end of transcript ---");

    let answers: Vec<Value> = transcript
        .lines()
        .filter(|line| !line.trim().is_empty())
        .map(|line| {
            serde_json::from_str(line).unwrap_or_else(|error| {
                panic!("socat produced a line that is not JSON: {error}\n  {line}")
            })
        })
        .collect();

    // Four replies to four lines: the ack, the view, the unknown-method error and
    // the quit.
    assert_eq!(
        answers.len(),
        4,
        "the transcript should hold four answers, got {}:\n{transcript}",
        answers.len()
    );
    assert_eq!(
        answers[0],
        json!({"hello-ack": {"protocol": anansi_ipc::PROTOCOL_VERSION}}),
        "the host must acknowledge the handshake"
    );
    assert_eq!(
        answers[1],
        json!({"id": 41, "ok": true, "value": {"view": "v7"}}),
        "view.create must be answered with the view the host created"
    );
    assert_eq!(
        answers[2]["error"]["kind"],
        json!("unknown-method"),
        "an unknown method must be answered unknown-method over a real socket"
    );
    assert_eq!(
        answers[3],
        json!({"id": 46, "ok": true, "value": null}),
        "quit must be answered before the host stops"
    );

    // Every line of the exchange is a line the contract accepts.
    let validator = jsonschema::validator_for(&anansi_ipc::schema())
        .expect("the embedded schema does not compile");
    for answer in &answers {
        validator.validate(answer).unwrap_or_else(|error| {
            panic!("the schema rejects a line of the transcript: {error}\n  {answer}")
        });
    }

    let served = server
        .await
        .expect("the server task must not panic")
        .expect("serving must not fail");
    assert!(
        matches!(served, Served::Quit),
        "the host must stop after answering quit, got {served:?}"
    );

    write_report(&transcript, &path);
    if let Some(directory) = path.parent() {
        let _ = std::fs::remove_dir_all(directory);
    }
}

/// Run `socat` with the script on stdin and return everything it printed.
///
/// The stdin handle is held open until the socket closes: `socat` treats EOF on
/// stdin as "the conversation is over", so closing it early would cut the host's
/// answers off halfway through the transcript.
fn run_socat(connect: &str, input: &str) -> Result<String, String> {
    let mut child = Command::new("socat")
        .arg("-")
        .arg(connect)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|error| format!("socat could not be started: {error}"))?;
    let mut stdin = child.stdin.take().expect("stdin is piped");
    let mut stdout = child.stdout.take().expect("stdout is piped");
    stdin
        .write_all(input.as_bytes())
        .map_err(|error| format!("the script could not be written to socat: {error}"))?;
    stdin
        .flush()
        .map_err(|error| format!("the script could not be flushed to socat: {error}"))?;

    let mut transcript = String::new();
    let mut buffer = [0_u8; 4096];
    loop {
        match stdout.read(&mut buffer) {
            Ok(0) => break,
            Ok(count) => transcript.push_str(&String::from_utf8_lossy(&buffer[..count])),
            Err(error) => return Err(format!("reading socat's answers failed: {error}")),
        }
    }
    drop(stdin);

    let status = child
        .wait()
        .map_err(|error| format!("waiting for socat failed: {error}"))?;
    // socat exits non-zero when the peer closes the connection first, which is
    // exactly what a host does after answering `quit`; the transcript is the
    // evidence, not the exit status.
    if transcript.is_empty() {
        return Err(format!(
            "socat produced no answers (exit {status}); the host may not have been listening"
        ));
    }
    Ok(transcript)
}

/// Write the transcript to `reports/ipc-socat-transcript.txt`.
///
/// The report is a build artefact, not a source file: `reports/` is gitignored,
/// and the milestone's evidence is that the file was produced by a run.  A failure
/// to write it fails the test, because a report nobody can find is not evidence.
fn write_report(transcript: &str, path: &Path) {
    let reports = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../reports");
    std::fs::create_dir_all(&reports).expect("the reports directory must be creatable");
    let file = reports.join("ipc-socat-transcript.txt");
    let header = format!(
        "# anansi M0-02 socat transcript\n#\n# Recorded by `cargo test -p anansi-ipc --test socat`.\n# The host listened on {path}.\n#\n# The script fed to socat (the launcher's token is redacted; it is generated\n# per run and lives only in the two processes the launcher started):\n# {script}\n#\n",
        path = path.display(),
        script = script("<the launcher's token>").replace('\n', "\n# "),
    );
    std::fs::write(&file, format!("{header}{transcript}"))
        .unwrap_or_else(|error| panic!("cannot write {}: {error}", file.display()));
    println!("the transcript is in {}", file.display());
}

/// Wait until the host has bound its socket, so the test never races the server
/// task.
async fn wait_for_socket(path: &Path) {
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    while !path.exists() {
        assert!(
            std::time::Instant::now() < deadline,
            "the host never bound {}",
            path.display()
        );
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
}
