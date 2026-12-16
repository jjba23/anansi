// anansi-host -- the host's serve mode, tested against the real binary.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The serve-mode gate: the `anansi-host` program, started for real, with a
//! real socket and a real client.
//!
//! Everything here goes through a process boundary on purpose.  The claims being
//! tested are about a *program*: that it binds the socket the launcher named,
//! that it prints exactly the two lines the launcher and the integration tests
//! observe the session through, that it answers `quit` before it exits, that a
//! capability it does not have is refused by name rather than faked, and that
//! the handshake token never reaches a stream a user or a log can read.  A test
//! that called a function would prove none of that; a test that starts the
//! binary proves all of it at once.
//!
//! The IPC names (`ANANSI_IPC_SOCKET`, `ANANSI_IPC_TOKEN`) come from the
//! ipc crate's transport constants, so this file cannot misspell the environment
//! the host actually reads.

use std::path::{Path, PathBuf};
use std::process::{ExitStatus, Stdio};
use std::time::Duration;

use anansi_host::platform::platform;
use anansi_ipc::transport::{SOCKET_VARIABLE, TOKEN_VARIABLE, connect_as};
use anansi_ipc::{
    Client, ClientError, Connection, Deadline, Endpoint, ErrorKind, Message, Method, RecvError,
};
use serde_json::json;
use tokio::io::{AsyncBufReadExt as _, AsyncReadExt as _, BufReader};
use tokio::process::{Child, ChildStderr, ChildStdout, Command};
use tokio::time::timeout;

/// How long a test waits for something it expects to happen.
///
/// It is generous because a loaded machine must not turn a working host red, and
/// it is a *timeout* rather than a sleep, so a fast machine spends none of it.
const PATIENCE: Duration = Duration::from_secs(15);

/// How long the handshake may take.  The host's own budget is five seconds, and a
/// test that allowed less would be testing the test.
const HANDSHAKE: Duration = Duration::from_secs(5);

/// The socket path for one test, in a directory of that test's own.
///
/// The system temporary directory is used so that a test never leaves state in
/// the tree, and the name carries the process id and the test's label so that two
/// tests, or two copies of the suite, cannot collide.
fn socket_path(label: &str) -> PathBuf {
    let directory =
        std::env::temp_dir().join(format!("anansi-host-{}-{label}", std::process::id()));
    let _ = std::fs::remove_dir_all(&directory);
    std::fs::create_dir_all(&directory).expect("the temporary directory must be creatable");
    directory.join("anansi.sock")
}

/// Remove a test's temporary directory, ignoring a failure to do so: leftover
/// litter is not a failed test.
fn clean(path: &Path) {
    if let Some(directory) = path.parent() {
        let _ = std::fs::remove_dir_all(directory);
    }
}

/// A `anansi-host` process, with its output being read as it runs.
///
/// The stdout is read line by line rather than collected at the end because the
/// two observation lines are a *promise about a moment*: a test that only looked
/// at the output after the process exited could not tell a line printed when the
/// socket was bound from one printed at any other time.
struct Host {
    child: Child,
    stdout: BufReader<ChildStdout>,
    stderr: ChildStderr,
    /// Every stdout line read so far, in order, so that the whole transcript can
    /// be asserted at the end.
    lines: Vec<String>,
}

impl Host {
    /// Start the host against `endpoint`.
    fn start(endpoint: &Endpoint) -> Self {
        let mut child = Command::new(env!("CARGO_BIN_EXE_anansi-host"))
            .env(SOCKET_VARIABLE, endpoint.path())
            .env(TOKEN_VARIABLE, endpoint.token())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            // A test that panics must not leave a host process behind, and a host
            // that is killed on drop is exactly what the cleanup below expects.
            .kill_on_drop(true)
            .spawn()
            .expect("cargo builds the binary before it runs its tests");
        let stdout = child.stdout.take().expect("stdout is piped");
        let stderr = child.stderr.take().expect("stderr is piped");
        Self {
            child,
            stdout: BufReader::new(stdout),
            stderr,
            lines: Vec::new(),
        }
    }

    /// Read stdout until a line contains `needle`, and return that line.
    ///
    /// Every line read on the way is kept, and the failure message quotes what
    /// the host did print: a test that reported only "no line matched" would make
    /// a wrong word in the host's output indistinguishable from a host that
    /// printed nothing at all.
    async fn expect_line(&mut self, needle: &str) -> String {
        loop {
            let mut buffer = String::new();
            match timeout(PATIENCE, self.stdout.read_line(&mut buffer)).await {
                Ok(read) => {
                    let count = read.expect("the host's stdout is readable");
                    let line = buffer.trim_end().to_owned();
                    if count == 0 {
                        panic!(
                            "the host closed its stdout before printing a line containing {needle:?}; it printed {:?}",
                            self.lines
                        );
                    }
                    self.lines.push(line.clone());
                    if line.contains(needle) {
                        return line;
                    }
                }
                Err(_) => panic!(
                    "the host printed no line containing {needle:?} within {PATIENCE:?}; it printed {:?}",
                    self.lines
                ),
            }
        }
    }

    /// Wait for the host to exit, and hand back everything it said.
    async fn finish(mut self) -> (ExitStatus, Vec<String>, String) {
        let status = timeout(PATIENCE, self.child.wait())
            .await
            .expect("the host must exit once its session ended")
            .expect("the host process must be waitable");
        let mut rest = String::new();
        self.stdout
            .read_to_string(&mut rest)
            .await
            .expect("the rest of the host's stdout is readable");
        for line in rest.lines() {
            self.lines.push(line.trim_end().to_owned());
        }
        let mut errors = String::new();
        self.stderr
            .read_to_string(&mut errors)
            .await
            .expect("the host's stderr is readable");
        (status, self.lines, errors)
    }
}

/// How many lines of `lines` contain `needle`.
fn count(lines: &[String], needle: &str) -> usize {
    lines.iter().filter(|line| line.contains(needle)).count()
}

#[tokio::test]
async fn the_host_announces_the_socket_and_the_core_and_answers_quit() {
    let path = socket_path("round-trip");
    let endpoint = Endpoint::with_generated_token(&path).expect("a token must be mintable");
    let mut host = Host::start(&endpoint);

    // The first observation line, and the moment it is about: the socket exists.
    let listening = host.expect_line("listening on").await;
    assert_eq!(
        listening,
        format!("anansi-host: listening on {}", path.display()),
        "the launch line names the socket the launcher asked for"
    );

    // The handshake, from a client that says who it is, so that the second line
    // can be compared with what was sent rather than with a guess.
    let connection = connect_as(&platform(), &endpoint, "anansi-core", "0.2.1", HANDSHAKE)
        .await
        .expect("the host must complete the handshake");
    let mut client = Client::new(connection);

    let connected = host.expect_line("core connected").await;
    assert_eq!(
        connected, "anansi-host: core connected (anansi-core 0.2.1)",
        "the second line reports the name and version the core sent in its hello"
    );

    // `quit` is answered with an empty object, and the answer arrives before the
    // socket closes: a closed socket would leave the core waiting for a reply
    // that is never coming.
    let answer = client
        .request(Method::Quit, json!({}), PATIENCE)
        .await
        .expect("quit must be answered");
    assert_eq!(answer, json!({}), "quit is answered with an empty object");

    let (status, lines, errors) = host.finish().await;
    assert_eq!(
        status.code(),
        Some(0),
        "a session that ended in quit exits 0; stderr was {errors:?}"
    );
    assert_eq!(
        count(&lines, "listening on"),
        1,
        "the launch line is printed exactly once, got {lines:?}"
    );
    assert_eq!(
        count(&lines, "core connected"),
        1,
        "the handshake line is printed exactly once, got {lines:?}"
    );
    assert!(
        !path.exists(),
        "the host removes the socket it bound, so a finished session leaves no path behind"
    );
    clean(&path);
}

#[tokio::test]
async fn the_host_answers_prompt_rank_over_the_socket() {
    let path = socket_path("prompt-rank");
    let endpoint = Endpoint::with_generated_token(&path).expect("a token must be mintable");
    let mut host = Host::start(&endpoint);
    host.expect_line("listening on").await;

    let connection = connect_as(&platform(), &endpoint, "anansi-core", "0.2.1", HANDSHAKE)
        .await
        .expect("the host must complete the handshake");
    let mut client = Client::new(connection);
    host.expect_line("core connected").await;

    let answer = client
        .request(
            Method::PromptRank,
            json!({
                "query": "code",
                "limit": 2,
                "rows": [
                    {"id": "middle", "title": "decode"},
                    {"id": "start", "title": "Codeberg", "detail": "a forge"}
                ]
            }),
            PATIENCE,
        )
        .await
        .expect("prompt.rank must be answered");
    assert_eq!(
        answer["rows"]
            .as_array()
            .expect("the answer carries ranked rows")
            .iter()
            .map(|row| row["id"].as_str().expect("an id"))
            .collect::<Vec<_>>(),
        vec!["start", "middle"],
        "the word-start match is first over the socket, got {answer}"
    );

    let answer = client
        .request(Method::Quit, json!({}), PATIENCE)
        .await
        .expect("quit must be answered");
    assert_eq!(answer, json!({}), "quit is answered with an empty object");

    let (status, _lines, errors) = host.finish().await;
    assert_eq!(
        status.code(),
        Some(0),
        "the session exits cleanly; {errors:?}"
    );
    clean(&path);
}

#[tokio::test]
async fn the_host_ranks_the_inline_cap_over_the_socket() {
    let path = socket_path("prompt-rank-cap");
    let endpoint = Endpoint::with_generated_token(&path).expect("a token must be mintable");
    let mut host = Host::start(&endpoint);
    host.expect_line("listening on").await;

    let connection = connect_as(&platform(), &endpoint, "anansi-core", "0.2.1", HANDSHAKE)
        .await
        .expect("the host must complete the handshake");
    let mut client = Client::new(connection);
    host.expect_line("core connected").await;

    let subjects = ["Codeberg", "Documentation", "Firefox", "History"];
    let rows: Vec<serde_json::Value> = (0..anansi_host::rank::MAX_ROWS)
        .map(|index| {
            if index + 1 == anansi_host::rank::MAX_ROWS {
                return json!({"id": index.to_string(), "title": "Example"});
            }
            json!({
                "id": index.to_string(),
                "title": format!(
                    "{} result {index:04} in the example index",
                    subjects[index % subjects.len()]
                ),
                "detail": format!(
                    "https://example.org/{}/path/{index:04}/documentation",
                    index % 97
                ),
            })
        })
        .collect();
    let answer = client
        .request(
            Method::PromptRank,
            json!({"query": "e", "limit": 10, "rows": rows}),
            PATIENCE,
        )
        .await
        .expect("the inline cap must be answered over the socket");
    assert_eq!(
        answer["rows"].as_array().map(Vec::len),
        Some(10),
        "the socket answer fills the prompt, got {answer}"
    );
    assert_eq!(
        answer["rows"][0]["id"].as_str(),
        Some((anansi_host::rank::MAX_ROWS - 1).to_string().as_str()),
        "the socket answer ranks the last row, not only the first ones"
    );

    let answer = client
        .request(Method::Quit, json!({}), PATIENCE)
        .await
        .expect("quit must be answered");
    assert_eq!(answer, json!({}), "quit is answered with an empty object");

    let (status, _lines, errors) = host.finish().await;
    assert_eq!(
        status.code(),
        Some(0),
        "the session exits cleanly; {errors:?}"
    );
    clean(&path);
}

#[tokio::test]
async fn the_three_view_methods_name_the_capability_they_are_missing() {
    let path = socket_path("capability");
    let endpoint = Endpoint::with_generated_token(&path).expect("a token must be mintable");
    let mut host = Host::start(&endpoint);
    host.expect_line("listening on").await;

    let connection = connect_as(&platform(), &endpoint, "anansi-core", "0.2.1", HANDSHAKE)
        .await
        .expect("the host must complete the handshake");
    let mut client = Client::new(connection);
    host.expect_line("core connected").await;

    // One row per view method that *needs* an engine: the method a core would send,
    // realistic parameters, and the capability the refusal must name.  The parameters
    // are realistic because a refusal that only held for an empty object would break
    // the moment the core sends anything.
    //
    // `view.destroy` is deliberately not in this table.  The schema says a destroy of
    // a view that is not there answers ok -- "the view being absent is what was asked
    // for" -- and a build with no engine holds no view, so refusing would be inventing
    // an error for a request that got exactly what it asked for.  It is asserted just
    // below instead.
    let cases = [
        (
            Method::ViewCreate,
            json!({"buffer": "b7", "engine": "chromium"}),
            "create-view",
        ),
        (
            Method::ViewCommand,
            json!({"view": "v7", "command": "evaluate", "arguments": {"script": "1"}}),
            "view-command",
        ),
    ];
    for (method, params, capability) in cases {
        match client.request(method, params, PATIENCE).await {
            Err(ClientError::Remote(body)) => {
                assert_eq!(
                    body.kind,
                    ErrorKind::CapabilityMissing,
                    "{method} must be refused as a missing capability, got {body:?}"
                );
                assert_eq!(
                    body.reason.as_deref(),
                    Some(capability),
                    "{method} must name {capability:?} in its reason, got {body:?}"
                );
                assert!(
                    body.message.contains("no engine process"),
                    "{method}'s sentence must say plainly that there is no engine, got {:?}",
                    body.message
                );
                assert!(
                    body.message.contains("cef-runtime") || body.message.contains("M0-06"),
                    "{method}'s sentence must name what is missing to drive an engine, got {:?}",
                    body.message
                );
            }
            other => panic!("{method} must be refused, got {other:?}"),
        }
    }

    // A destroy of a view this host does not have is ok, not an error (the schema's
    // own words, and the reason the row above is not a third case).
    let destroyed = client
        .request(Method::ViewDestroy, json!({"view": "v7"}), PATIENCE)
        .await
        .expect("destroying a view that is not there must be answered");
    assert_eq!(
        destroyed,
        json!({}),
        "the view being absent is what the request asked for"
    );

    // The refusals did not break the connection: quit still works, and the host
    // still ends cleanly.
    let answer = client
        .request(Method::Quit, json!({}), PATIENCE)
        .await
        .expect("quit must still be answered after three refusals");
    assert_eq!(answer, json!({}));
    let (status, _, errors) = host.finish().await;
    assert_eq!(status.code(), Some(0), "stderr was {errors:?}");
    clean(&path);
}

#[tokio::test]
async fn an_unknown_method_is_answered_unknown_method_over_the_real_socket() {
    let path = socket_path("unknown-method");
    let endpoint = Endpoint::with_generated_token(&path).expect("a token must be mintable");
    let mut host = Host::start(&endpoint);
    host.expect_line("listening on").await;

    // A raw connection, because a method this version does not know cannot be
    // named by the client's own enum -- which is the point: the closed method
    // list is what makes the refusal necessary, and only a line written by hand
    // can be on the other side of it.
    let mut raw: Connection = connect_as(&platform(), &endpoint, "anansi-core", "0.2.1", HANDSHAKE)
        .await
        .expect("the host must complete the handshake");
    host.expect_line("core connected").await;

    raw.send_line(r#"{"id":47,"method":"view.show","params":{"view":"v7"}}"#)
        .await
        .expect("the request must be writable");

    let answer = raw
        .recv(Deadline::after(PATIENCE))
        .await
        .expect("the host must answer a line it could read");
    let Message::Response { id, result } = &answer else {
        panic!("expected an answer, got a {}", answer.envelope());
    };
    assert_eq!(*id, 47, "the answer carries the id the request named");
    let Err(body) = result else {
        panic!("an unknown method must not be answered ok");
    };
    assert_eq!(
        body.kind,
        ErrorKind::UnknownMethod,
        "the codec's kind for an unknown method is unknown-method, got {body:?}"
    );
    assert!(
        body.reason.is_some(),
        "the refusal keeps the decoder's own words in its reason, got {body:?}"
    );

    // An unknown method is a refusal, not a reason to hang up: the connection
    // still answers quit, and the host still exits 0.
    raw.send(&Message::Request {
        id: 48,
        method: Method::Quit,
        params: json!({}),
    })
    .await
    .expect("the quit must be writable");
    assert!(
        matches!(
            raw.recv(Deadline::after(PATIENCE)).await,
            Ok(Message::Response {
                id: 48,
                result: Ok(_)
            })
        ),
        "the connection must survive an unknown method"
    );

    let (status, lines, errors) = host.finish().await;
    assert_eq!(status.code(), Some(0), "stderr was {errors:?}");
    assert_eq!(
        count(&lines, "core connected"),
        1,
        "one core is one handshake line, got {lines:?}"
    );
    clean(&path);
}

#[tokio::test]
async fn the_token_is_never_printed() {
    let path = socket_path("no-token");
    let endpoint = Endpoint::with_generated_token(&path).expect("a token must be mintable");
    let mut host = Host::start(&endpoint);
    host.expect_line("listening on").await;

    // A full session, because the streams a token could leak into are the ones a
    // session produces: the launch line, the handshake line, a refusal, and
    // whatever a failure writes to stderr.
    let connection = connect_as(&platform(), &endpoint, "anansi-core", "0.2.1", HANDSHAKE)
        .await
        .expect("the host must complete the handshake");
    let mut client = Client::new(connection);
    host.expect_line("core connected").await;
    let _ = client
        .request(Method::ViewCreate, json!({"buffer": "b7"}), PATIENCE)
        .await
        .expect_err("there is no view backend");
    client
        .request(Method::Quit, json!({}), PATIENCE)
        .await
        .expect("quit must be answered");

    let (_, lines, errors) = host.finish().await;
    let token = endpoint.token();
    assert_eq!(
        token.len(),
        64,
        "the token is 64 characters, so a search for it is a real search"
    );
    for line in &lines {
        assert!(
            !line.contains(token),
            "the token reached stdout in {line:?}; the mode and the token are the two gates and the token is a secret"
        );
    }
    assert!(
        !errors.contains(token),
        "the token reached stderr in {errors:?}"
    );
    // And the transcript is real, not empty: the socket path is allowed to be
    // there and must be, or the assertion above would pass on a host that said
    // nothing at all.
    assert!(
        lines
            .iter()
            .any(|line| line.contains(&path.display().to_string())),
        "the launch line must name the socket, got {lines:?}"
    );
    clean(&path);
}

#[tokio::test]
async fn a_half_set_environment_is_refused_rather_than_guessed_at() {
    let path = socket_path("misconfigured");
    let endpoint = Endpoint::with_generated_token(&path).expect("a token must be mintable");

    // Only the socket: the token is the variable that is named as missing.
    let output = Command::new(env!("CARGO_BIN_EXE_anansi-host"))
        .env(SOCKET_VARIABLE, endpoint.path())
        .env_remove(TOKEN_VARIABLE)
        .output()
        .await
        .expect("the host binary must run");
    assert_eq!(
        output.status.code(),
        Some(1),
        "a half-set environment is a launcher bug, not a request to serve"
    );
    let errors = String::from_utf8_lossy(&output.stderr);
    assert!(
        errors.contains(TOKEN_VARIABLE),
        "the sentence must name the variable that is missing, got {errors:?}"
    );
    assert!(
        String::from_utf8_lossy(&output.stdout).is_empty(),
        "a host that could not serve must not claim to be listening"
    );
    assert!(
        !path.exists(),
        "a host that never bound must not leave a socket behind"
    );
    clean(&path);
}

#[tokio::test]
async fn a_silent_peer_ends_in_a_named_handshake_failure() {
    let path = socket_path("silent-peer");
    let endpoint = Endpoint::with_generated_token(&path).expect("a token must be mintable");
    let mut host = Host::start(&endpoint);
    host.expect_line("listening on").await;

    // A peer that connects and never says hello: the case the handshake budget
    // exists for.
    let mut silent = Connection::new(anansi_platform::BoxedStream::new(
        Box::new(
            tokio::net::UnixStream::connect(&path)
                .await
                .expect("the socket must accept a connection"),
        ),
        None,
    ));

    let (status, lines, errors) = host.finish().await;
    assert_eq!(
        status.code(),
        Some(1),
        "a peer that never said hello is a failed session, and the failure is reported rather than waited out"
    );
    assert!(
        errors.contains("handshake"),
        "the sentence must name the handshake, got {errors:?}"
    );
    assert_eq!(
        count(&lines, "core connected"),
        0,
        "a peer that never shook hands is never announced as connected, got {lines:?}"
    );
    assert!(
        matches!(
            silent.recv(Deadline::after(PATIENCE)).await,
            Err(RecvError::Closed | RecvError::Io(_))
        ),
        "a refused handshake closes the socket instead of answering it"
    );
    clean(&path);
}

#[tokio::test]
async fn a_wrong_token_is_refused_without_serving() {
    let path = socket_path("wrong-token");
    let endpoint = Endpoint::with_generated_token(&path).expect("a token must be mintable");
    let mut host = Host::start(&endpoint);
    host.expect_line("listening on").await;

    let impostor = Endpoint::new(&path, "a".repeat(64)).expect("a 64 hex-character token is valid");
    let refused = connect_as(&platform(), &impostor, "anansi-core", "0.2.1", HANDSHAKE).await;
    assert!(
        refused.is_err(),
        "the host must not complete a handshake with the wrong token"
    );

    let (status, lines, errors) = host.finish().await;
    assert_eq!(status.code(), Some(1), "a refused handshake is a failure");
    assert!(
        errors.contains("token"),
        "the sentence must name the token as the reason, got {errors:?}"
    );
    assert_eq!(
        count(&lines, "core connected"),
        0,
        "an impostor is never announced as connected, got {lines:?}"
    );
    assert!(
        !errors.contains(endpoint.token()),
        "the refusal must not quote the real token, got {errors:?}"
    );
    clean(&path);
}
