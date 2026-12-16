// Tests that the real socket, the handshake and the deadlines behave as promised.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The transport gate: a listener in a temporary directory, the socket's mode,
//! the handshake, and the three failures the milestone is measured by -- a
//! timeout, an unknown method and a malformed line.
//!
//! Every test here goes through a real Unix socket in a real directory, because
//! the properties being claimed are about the file and the fd, not about a
//! struct: "the socket is mode 0600" is a claim about the filesystem, and only a
//! filesystem can prove it.

use std::path::{Path, PathBuf};
use std::time::Duration;

use serde_json::{Value, json};
use tokio::net::UnixStream;

use anansi_ipc::transport::{self, Listener};
use anansi_ipc::{
    Client, ClientError, Connection, Deadline, Endpoint, ErrorBody, ErrorKind, EventName,
    HandshakeError, Message, Method, Outgoing, Peer, RecvError, ServeError, Served, Server,
};
use anansi_platform_linux::LinuxPlatform;

/// How long a handshake may take in a test.  It is short because a test that
/// waits on a broken handshake should fail quickly, and because a peer that
/// cannot say hello within a second is not going to say it at all.
const HANDSHAKE: Duration = Duration::from_secs(1);

/// How long a test waits for an answer it expects.  It is generous so that a
/// loaded machine does not turn a working test red, and only the timeout test
/// uses a short deadline of its own.
const ANSWER: Duration = Duration::from_secs(5);

/// A socket path in a directory of this test's own, under the system temporary
/// directory.
///
/// The system directory is used rather than the repository so that a test never
/// leaves state in the tree, and the name carries the process id and the test's
/// own label so that two tests, or two copies of the suite, cannot collide.  The
/// path stays short on purpose: a Unix socket path has a small fixed limit and a
/// deep temporary directory is the usual way a test discovers it.
fn socket_path(label: &str) -> PathBuf {
    let directory = std::env::temp_dir().join(format!("anansi-ipc-{}-{label}", std::process::id()));
    std::fs::create_dir_all(&directory).expect("the temporary directory must be creatable");
    directory.join("anansi.sock")
}

/// Remove a test's temporary directory, ignoring a failure to do so.
///
/// A leftover directory is litter, not a failed test, so the cleanup cannot be
/// what makes a run red.
fn clean(path: &Path) {
    if let Some(directory) = path.parent() {
        let _ = std::fs::remove_dir_all(directory);
    }
}

/// The handler the round-trip tests serve: it echoes the parameters it was given,
/// so a test can prove they crossed the socket rather than being reconstructed.
fn echo_handler(_peer: &Peer, method: Method, params: Value) -> Result<Value, ErrorBody> {
    match method {
        Method::ViewCreate => Ok(json!({
            "view": "v7",
            "buffer": params["buffer"].clone(),
            "engine": params["engine"].clone(),
        })),
        Method::ViewCommand => Err(ErrorBody::new(
            ErrorKind::CapabilityMissing,
            "the walking skeleton has no engine to command",
        )
        .with_reason("evaluate")),
        Method::ViewDestroy => Ok(json!({})),
        Method::PromptRank => Ok(json!({ "rows": [] })),
        // The derived index is not served by this round-trip handler; the methods
        // exist so the match is exhaustive, and a test of what they answer lives in
        // the host's store module (M4-03).
        Method::TreeSubtree => Ok(json!({ "nodes": [] })),
        Method::TreeSiblings => Ok(json!({ "nodes": [] })),
        Method::TreeSearch => Ok(json!({ "rows": [] })),
        Method::TreeRebuild => Ok(json!({ "nodes": 0 })),
        Method::JobStart => Ok(json!({ "job": "j1" })),
        Method::JobCancel => Ok(json!({})),
        // The download table is the host's, and this round-trip handler serves no
        // files: the methods are here so the match is exhaustive, and what they
        // answer is proved in the host's downloads module (M4-09).
        Method::DownloadCancel | Method::DownloadOpen | Method::DownloadReveal => Ok(json!({})),
        // The policy plane is asynchronous and has no file table; a round-trip
        // handler accepts it, and the host's reading is proved in its own suite.
        Method::PolicySet => Ok(json!({})),
        Method::Quit => Ok(Value::Null),
    }
}

/// The file mode of a path, as the low nine bits a reader cares about.
fn mode(path: &Path) -> u32 {
    use std::os::unix::fs::PermissionsExt;
    std::fs::metadata(path)
        .expect("the socket exists")
        .permissions()
        .mode()
        & 0o777
}

#[test]
fn the_endpoint_names_a_missing_variable_and_refuses_a_loose_one() {
    use anansi_ipc::EndpointError;

    // Both variables missing: the first one is named, so a launcher author has
    // something to fix.
    assert!(
        matches!(
            Endpoint::from_lookup(|_| None),
            Err(EndpointError::Missing {
                variable: transport::SOCKET_VARIABLE
            })
        ),
        "a missing socket variable must be named"
    );

    // Only the socket present: the token is the one that is named now.
    assert!(
        matches!(
            Endpoint::from_lookup(|variable| (variable == transport::SOCKET_VARIABLE)
                .then(|| "/run/user/1000/anansi.sock".to_owned())),
            Err(EndpointError::Missing {
                variable: transport::TOKEN_VARIABLE
            })
        ),
        "a missing token variable must be named"
    );

    // Both present and well formed.
    let endpoint = Endpoint::from_lookup(|variable| match variable {
        transport::SOCKET_VARIABLE => Some("/run/user/1000/anansi.sock".to_owned()),
        _ => Some("0123456789abcdef".repeat(4)),
    })
    .expect("a well-formed environment yields an endpoint");
    assert_eq!(endpoint.path(), Path::new("/run/user/1000/anansi.sock"));
    assert_eq!(endpoint.token().len(), 64);

    // A relative path is refused: it would mean different files in the two
    // processes.
    assert!(matches!(
        Endpoint::new("run/anansi.sock", "0".repeat(64)),
        Err(EndpointError::NotAbsolute { .. })
    ));

    // A token that is short, or not lowercase hex, is refused.
    assert!(matches!(
        Endpoint::new("/tmp/anansi.sock", "0123"),
        Err(EndpointError::InvalidToken { .. })
    ));
    assert!(matches!(
        Endpoint::new("/tmp/anansi.sock", "A".repeat(64)),
        Err(EndpointError::InvalidToken { .. })
    ));

    // A generated token is 64 lowercase hex characters, and two of them are not
    // the same token.
    let first = Endpoint::with_generated_token("/tmp/anansi.sock")
        .expect("a generated token must be mintable");
    let second = Endpoint::with_generated_token("/tmp/anansi.sock")
        .expect("a generated token must be mintable");
    assert_eq!(first.token().len(), 64);
    assert!(
        first
            .token()
            .bytes()
            .all(|byte| byte.is_ascii_hexdigit() && !byte.is_ascii_uppercase()),
        "a generated token is lowercase hex, got {}",
        first.token()
    );
    assert_ne!(first.token(), second.token());
}

#[tokio::test]
async fn binding_replaces_a_stale_socket_but_never_someone_elses_file() {
    let path = socket_path("bind");
    let endpoint =
        Endpoint::with_generated_token(&path).expect("a generated token must be mintable");

    // The first bind creates the socket; dropping the listener leaves the file
    // behind, which is exactly the state a killed host leaves.
    let first =
        Listener::bind(&endpoint, &LinuxPlatform::new()).expect("the first bind must succeed");
    assert_eq!(mode(&path), 0o600, "a fresh socket is mode 0600");
    drop(first);
    assert!(path.exists(), "a dropped listener leaves the socket file");

    // The second bind removes the stale socket and takes the path back.
    let second = Listener::bind(&endpoint, &LinuxPlatform::new())
        .expect("a stale socket must not stop a restart");
    assert_eq!(mode(&path), 0o600);
    drop(second);

    // A regular file at the path is not stale state this host may delete.
    std::fs::remove_file(&path).expect("the socket is removable");
    std::fs::write(&path, b"not a socket").expect("a regular file is writable");
    assert!(
        matches!(
            Listener::bind(&endpoint, &LinuxPlatform::new()),
            Err(anansi_ipc::BindError::Occupied { .. })
        ),
        "a regular file at the socket path must be reported, not deleted"
    );
    assert_eq!(
        std::fs::read(&path).expect("the file is still there"),
        b"not a socket"
    );

    clean(&path);
}

#[tokio::test]
async fn the_handshake_tells_the_handler_who_connected() {
    // The peer is the *handshaking* client, not a default and not the server's
    // own name: the name and version below appear nowhere else in the crate, and
    // the handler echoes them back so the client can check what the host was told.
    const PROBE_NAME: &str = "anansi-core-probe";
    const PROBE_VERSION: &str = "0.2.1+peer-probe";

    let path = socket_path("peer-identity");
    let endpoint =
        Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
    let served_endpoint = endpoint.clone();
    let server = tokio::spawn(async move {
        Server::bind(&served_endpoint, HANDSHAKE, &LinuxPlatform::new())
            .expect("the socket must bind")
            .serve(|peer: &Peer, method: Method, _params: Value| match method {
                Method::Quit => Ok(Value::Null),
                _ => Ok(json!({
                    "name": peer.name.clone(),
                    "version": peer.version.clone(),
                    "protocol": peer.protocol,
                    "display": peer.to_string(),
                })),
            })
            .await
    });
    wait_for_socket(&path).await;

    let mut client = Client::new(
        transport::connect_as(
            &LinuxPlatform::new(),
            &endpoint,
            PROBE_NAME,
            PROBE_VERSION,
            HANDSHAKE,
        )
        .await
        .expect("the handshake must succeed"),
    );
    let seen = client
        .request(
            Method::ViewCreate,
            json!({"buffer": "b7", "engine": "chromium"}),
            ANSWER,
        )
        .await
        .expect("view.create must be answered");
    assert_eq!(
        seen["name"],
        json!(PROBE_NAME),
        "the handler must be told the name the client handshook with, got {seen}"
    );
    assert_eq!(
        seen["version"],
        json!(PROBE_VERSION),
        "the handler must be told the version the client handshook with, got {seen}"
    );
    assert_eq!(seen["protocol"], json!(anansi_ipc::PROTOCOL_VERSION));
    assert_eq!(
        seen["display"],
        json!(format!("{PROBE_NAME} {PROBE_VERSION}")),
        "a peer displays as `name version`, which is the shape a log line wants"
    );

    client
        .request(Method::Quit, Value::Null, ANSWER)
        .await
        .expect("quit must be answered");
    let served = server
        .await
        .expect("the server task must not panic")
        .expect("serving must not fail");
    assert!(matches!(served, Served::Quit), "got {served:?}");
    clean(&path);
}

#[tokio::test]
async fn an_accepted_connection_carries_the_credentials_the_kernel_reported() {
    // M7-06's R-2: the socket's third gate.  A listener in a private directory
    // belongs to the user that bound it, and the accept says who is on the other
    // end -- `SO_PEERCRED` through the platform crate, so this test reads both
    // answers from the contract and makes no OS call of its own.
    let path = socket_path("peer-credentials");
    let endpoint =
        Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
    let listener = Listener::bind(&endpoint, &LinuxPlatform::new()).expect("the socket must bind");
    let owner = listener
        .owner()
        .expect("Linux reports the user the socket belongs to")
        .uid;

    let client_endpoint = endpoint.clone();
    let client = tokio::spawn(async move {
        transport::connect_as(
            &LinuxPlatform::new(),
            &client_endpoint,
            "anansi-core-credentials",
            "0.2.1",
            HANDSHAKE,
        )
        .await
    });

    let accepted = listener
        .accept(HANDSHAKE)
        .await
        .expect("the same user's handshake passes");
    let credentials = accepted
        .connection
        .credentials()
        .expect("Linux reports the peer's credentials on an accepted socket");
    assert_eq!(
        credentials.uid, owner,
        "the peer runs as the user the socket belongs to"
    );
    assert_eq!(
        credentials.pid,
        Some(std::process::id()),
        "the kernel names the process on the other end, which for this test is this one"
    );
    client
        .await
        .expect("the client task must not panic")
        .expect("the same user completes the handshake");
    clean(&path);
}

#[tokio::test]
async fn an_accepted_connection_carries_the_peer_and_serves_itself() {
    // The path a host takes when it has something to do at the moment of the
    // handshake -- print who connected -- rather than at the first request.
    const PROBE_NAME: &str = "anansi-core-accepted";
    const PROBE_VERSION: &str = "0.2.1+accepted";

    let path = socket_path("peer-accepted");
    let endpoint =
        Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
    let listener = Listener::bind(&endpoint, &LinuxPlatform::new()).expect("the socket must bind");

    let client_endpoint = endpoint.clone();
    let client = tokio::spawn(async move {
        let platform = LinuxPlatform::new();
        let mut client = Client::new(
            transport::connect_as(
                &platform,
                &client_endpoint,
                PROBE_NAME,
                PROBE_VERSION,
                HANDSHAKE,
            )
            .await
            .expect("the handshake must succeed"),
        );
        client
            .request(Method::Quit, Value::Null, ANSWER)
            .await
            .expect("quit must be answered")
    });

    let accepted = listener
        .accept(HANDSHAKE)
        .await
        .expect("the handshake must succeed");
    assert_eq!(accepted.peer.name, PROBE_NAME);
    assert_eq!(accepted.peer.version, PROBE_VERSION);
    assert_eq!(accepted.peer.protocol, anansi_ipc::PROTOCOL_VERSION);
    assert_eq!(
        accepted.peer.to_string(),
        format!("{PROBE_NAME} {PROBE_VERSION}")
    );

    let served = accepted
        .serve(|peer: &Peer, method: Method, _params: Value| match method {
            Method::Quit => Ok(Value::Null),
            _ => Ok(json!({"name": peer.name.clone()})),
        })
        .await
        .expect("serving must not fail");
    assert!(matches!(served, Served::Quit), "got {served:?}");
    assert_eq!(
        client.await.expect("the client task must not panic"),
        Value::Null
    );
    clean(&path);
}

#[tokio::test]
async fn the_socket_is_private_and_a_client_round_trips() {
    let path = socket_path("round-trip");
    let endpoint =
        Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
    let served_endpoint = endpoint.clone();

    let server = tokio::spawn(async move {
        Server::bind(&served_endpoint, HANDSHAKE, &LinuxPlatform::new())
            .expect("the socket must bind")
            .serve(echo_handler)
            .await
    });

    // The server task binds on its own thread of execution, so the test waits for
    // the file rather than racing it: a race here would be a flaky test, not a
    // broken host.
    wait_for_socket(&path).await;

    // The mode is one of the two gates, so it is asserted against the filesystem
    // rather than trusted to the bind call.
    assert_eq!(mode(&path), 0o600, "the socket file must be mode 0600");

    let mut client = Client::connect(&LinuxPlatform::new(), &endpoint, HANDSHAKE)
        .await
        .expect("the handshake must succeed");
    assert_eq!(client.next_id(), 1, "request ids start at 1");

    let value = client
        .request(
            Method::ViewCreate,
            json!({"buffer": "b7", "engine": "chromium"}),
            ANSWER,
        )
        .await
        .expect("view.create must be answered");
    assert_eq!(value["view"], json!("v7"));
    assert_eq!(
        value["buffer"],
        json!("b7"),
        "the parameters must survive the socket"
    );
    assert_eq!(value["engine"], json!("chromium"));
    assert_eq!(client.next_id(), 2, "the next request gets the next id");

    // The host's refusal travels as the protocol's own error body, not as a
    // closed connection.
    let refusal = client
        .request(
            Method::ViewCommand,
            json!({"view": "v7", "command": "evaluate", "arguments": {"script": "1"}}),
            ANSWER,
        )
        .await
        .expect_err("the skeleton has no engine");
    match refusal {
        ClientError::Remote(body) => {
            assert_eq!(body.kind, ErrorKind::CapabilityMissing);
            assert_eq!(body.reason.as_deref(), Some("evaluate"));
        }
        other => panic!("expected the host's refusal, got {other:?}"),
    }

    // `quit` is answered before the host stops: the answer is what tells the core
    // the quit was accepted at all.
    let quit = client.request(Method::Quit, Value::Null, ANSWER).await;
    assert!(
        matches!(quit, Ok(Value::Null)),
        "quit must be answered with a value before the host stops: {quit:?}"
    );

    let served = server
        .await
        .expect("the server task must not panic")
        .expect("serving must not fail");
    assert!(
        matches!(served, Served::Quit),
        "the server must stop after answering quit, got {served:?}"
    );

    clean(&path);
}

#[tokio::test]
async fn the_handshake_refuses_a_wrong_token_without_serving() {
    let path = socket_path("wrong-token");
    let endpoint =
        Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
    let listener = Listener::bind(&endpoint, &LinuxPlatform::new()).expect("the socket must bind");
    let server = tokio::spawn(async move { listener.accept(HANDSHAKE).await });

    let impostor = Endpoint::new(&path, "a".repeat(64)).expect("a 64 hex-char token is valid");
    let error = Client::connect(&LinuxPlatform::new(), &impostor, HANDSHAKE)
        .await
        .expect_err("a wrong token must not complete the handshake");
    assert!(
        matches!(error, HandshakeError::Closed | HandshakeError::Io(_)),
        "the host answers a failed handshake by closing, not by an error message: {error}"
    );

    let rejection = server
        .await
        .expect("the server task must not panic")
        .expect_err("the host must refuse the handshake");
    assert!(
        matches!(rejection, HandshakeError::BadToken),
        "the host must name the token as the reason, got {rejection}"
    );

    clean(&path);
}

#[tokio::test]
async fn a_handshake_for_another_protocol_is_refused_on_both_sides() {
    // The host's side: a hello declaring protocol 2 is refused and the socket is
    // closed, not answered.
    let path = socket_path("protocol-host");
    let endpoint =
        Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
    let listener = Listener::bind(&endpoint, &LinuxPlatform::new()).expect("the socket must bind");
    let server = tokio::spawn(async move { listener.accept(HANDSHAKE).await });

    let mut raw = Connection::new(anansi_platform::BoxedStream::new(
        Box::new(
            UnixStream::connect(&path)
                .await
                .expect("the socket must accept a connection"),
        ),
        None,
    ));
    raw.send(&Message::Hello {
        protocol: 2,
        name: "anansi-core".to_owned(),
        version: "0.2.1".to_owned(),
        token: endpoint.token().to_owned(),
    })
    .await
    .expect("the hello must be writable");
    let answer = raw.recv(Deadline::after(HANDSHAKE)).await;
    assert!(
        matches!(answer, Err(RecvError::Closed)),
        "a refused handshake closes the socket without an answer, got {answer:?}"
    );

    let rejection = server
        .await
        .expect("the server task must not panic")
        .expect_err("protocol 2 must be refused");
    assert!(
        matches!(
            rejection,
            HandshakeError::UnsupportedVersion {
                got: 2,
                expected: 1
            }
        ),
        "the host must report the version mismatch, got {rejection}"
    );
    clean(&path);

    // The core's side: an ack declaring protocol 2 is a version mismatch, and the
    // client refuses it rather than speaking a language it does not know.
    let path = socket_path("protocol-client");
    let endpoint =
        Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
    let listener = Listener::bind(&endpoint, &LinuxPlatform::new()).expect("the socket must bind");
    let server = tokio::spawn(async move {
        let mut connection = listener
            .accept_raw()
            .await
            .expect("the accept must succeed");
        let hello = connection
            .recv(Deadline::after(HANDSHAKE))
            .await
            .expect("the hello must arrive");
        assert!(matches!(hello, Message::Hello { .. }));
        connection
            .send(&Message::HelloAck {
                protocol: 2,
                engine: None,
            })
            .await
            .expect("the ack must be writable");
    });

    let error = Client::connect(&LinuxPlatform::new(), &endpoint, HANDSHAKE)
        .await
        .expect_err("an ack for protocol 2 must be refused");
    assert!(
        matches!(
            error,
            HandshakeError::UnsupportedVersion {
                got: 2,
                expected: 1
            }
        ),
        "the client must name the version mismatch, got {error}"
    );
    server.await.expect("the server task must not panic");
    clean(&path);
}

#[tokio::test]
async fn a_request_without_an_answer_returns_a_timeout() {
    let path = socket_path("timeout");
    let endpoint =
        Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
    let listener = Listener::bind(&endpoint, &LinuxPlatform::new()).expect("the socket must bind");

    // A host that completes the handshake and then says nothing: the case a
    // timeout exists for.
    let server = tokio::spawn(async move {
        let accepted = listener
            .accept(HANDSHAKE)
            .await
            .expect("the handshake must succeed");
        tokio::time::sleep(Duration::from_secs(5)).await;
        drop(accepted);
    });

    let mut client = Client::connect(&LinuxPlatform::new(), &endpoint, HANDSHAKE)
        .await
        .expect("the handshake must succeed");
    let started = std::time::Instant::now();
    let answer = client
        .request(Method::Quit, Value::Null, Duration::from_millis(100))
        .await;
    let waited = started.elapsed();
    assert!(
        matches!(answer, Err(ClientError::Timeout)),
        "an unanswered request must time out, got {answer:?}"
    );
    assert!(
        waited < Duration::from_secs(2),
        "the deadline was 100 ms and the client waited {waited:?}"
    );

    server.abort();
    clean(&path);
}

#[tokio::test]
async fn an_unknown_method_is_answered_in_the_schemas_error_shape() {
    let path = socket_path("unknown-method");
    let endpoint =
        Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
    let served_endpoint = endpoint.clone();
    let server = tokio::spawn(async move {
        Server::bind(&served_endpoint, HANDSHAKE, &LinuxPlatform::new())
            .expect("the socket must bind")
            // A handler that would answer anything: if the unknown method reached
            // it, or was silently dropped, the test would see ok or nothing.
            .serve(|_, _, _| Ok(json!({"answered": "by the handler"})))
            .await
    });

    wait_for_socket(&path).await;

    let mut raw = handshaken_client(&endpoint).await;
    raw.send_line(r#"{"id":47,"method":"view.show","params":{"view":"v7"}}"#)
        .await
        .expect("the request must be writable");

    let answer = raw
        .recv(Deadline::after(ANSWER))
        .await
        .expect("the host must answer an unknown method");
    let Message::Response { id, result } = &answer else {
        panic!("expected an answer, got a {}", answer.envelope());
    };
    assert_eq!(*id, 47);
    let Err(body) = result else {
        panic!("an unknown method must not be answered ok");
    };
    assert_eq!(
        body.kind,
        ErrorKind::UnknownMethod,
        "the schema's kind for an unknown method is unknown-method, got {body:?}"
    );

    // And the answer is a line the schema accepts, not merely a line this test
    // likes.
    let validator = jsonschema::validator_for(&anansi_ipc::schema())
        .expect("the embedded schema does not compile");
    let line: Value =
        serde_json::from_str(&anansi_ipc::encode(&answer)).expect("an encoded answer is JSON");
    validator
        .validate(&line)
        .unwrap_or_else(|error| panic!("the schema rejects the error answer: {error}\n  {line}"));

    // The connection is still usable: an unknown method is a refusal, not a
    // reason to hang up on the core.
    raw.send(&Message::Request {
        id: 48,
        method: Method::Quit,
        params: json!({}),
    })
    .await
    .expect("the quit must be writable");
    let quit = raw
        .recv(Deadline::after(ANSWER))
        .await
        .expect("the host must answer quit");
    assert!(
        matches!(
            quit,
            Message::Response {
                id: 48,
                result: Ok(_)
            }
        ),
        "the connection must survive an unknown method, got {quit:?}"
    );

    let served = server
        .await
        .expect("the server task must not panic")
        .expect("serving must not fail");
    assert!(matches!(served, Served::Quit), "got {served:?}");
    clean(&path);
}

#[tokio::test]
async fn a_malformed_line_that_names_its_request_is_answered_malformed() {
    let path = socket_path("malformed-answerable");
    let endpoint =
        Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
    let served_endpoint = endpoint.clone();
    let server = tokio::spawn(async move {
        Server::bind(&served_endpoint, HANDSHAKE, &LinuxPlatform::new())
            .expect("the socket must bind")
            .serve(|_, _, _| Ok(json!({})))
            .await
    });

    wait_for_socket(&path).await;

    let mut raw = handshaken_client(&endpoint).await;
    raw.send_line(r#"{"id":49,"ok":"yes","value":{}}"#)
        .await
        .expect("the broken answer must be writable");

    let answer = raw
        .recv(Deadline::after(ANSWER))
        .await
        .expect("the host must answer a line it can still address");
    match answer {
        Message::Response { id, result } => {
            assert_eq!(id, 49, "the answer must carry the id the line named");
            let Err(body) = result else {
                panic!("a malformed line must not be answered ok");
            };
            assert_eq!(body.kind, ErrorKind::Malformed);
            assert!(
                body.reason.is_some(),
                "the answer must carry the decoder's reason, because that is what a bug report quotes"
            );
        }
        other => panic!("expected an answer, got a {}", other.envelope()),
    }

    // The connection continues: the frame was intact, the message was not.
    raw.send(&Message::Request {
        id: 50,
        method: Method::Quit,
        params: json!({}),
    })
    .await
    .expect("the quit must be writable");
    assert!(matches!(
        raw.recv(Deadline::after(ANSWER)).await,
        Ok(Message::Response {
            id: 50,
            result: Ok(_)
        })
    ));

    let served = server
        .await
        .expect("the server task must not panic")
        .expect("serving must not fail");
    assert!(matches!(served, Served::Quit), "got {served:?}");
    clean(&path);
}

#[tokio::test]
async fn a_line_that_cannot_be_answered_closes_the_connection() {
    // A line that is not JSON at all: there is no id, so there is nobody to
    // answer.  Closing is the honest reaction, and it is what the test asserts.
    let path = socket_path("malformed-not-json");
    let endpoint =
        Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
    let served_endpoint = endpoint.clone();
    let server = tokio::spawn(async move {
        Server::bind(&served_endpoint, HANDSHAKE, &LinuxPlatform::new())
            .expect("the socket must bind")
            .serve(|_, _, _| Ok(json!({})))
            .await
    });

    wait_for_socket(&path).await;

    let mut raw = handshaken_client(&endpoint).await;
    raw.send_line("{\"id\":49,\"method\":\"view.create\",\"params\":")
        .await
        .expect("the truncated line must be writable");
    let answer = raw.recv(Deadline::after(ANSWER)).await;
    assert!(
        matches!(answer, Err(RecvError::Closed)),
        "a line that cannot be addressed must close the connection, got {answer:?}"
    );

    let served = server
        .await
        .expect("the server task must not panic")
        .expect("serving must not fail");
    match served {
        Served::Rejected { reason } => assert!(
            reason.contains("cannot be answered"),
            "the host must say why it hung up, got {reason}"
        ),
        other => panic!("expected a rejection, got {other:?}"),
    }
    clean(&path);
}

#[tokio::test]
async fn a_request_with_no_id_is_not_answered_with_an_invented_one() {
    let path = socket_path("malformed-no-id");
    let endpoint =
        Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
    let served_endpoint = endpoint.clone();
    let server = tokio::spawn(async move {
        Server::bind(&served_endpoint, HANDSHAKE, &LinuxPlatform::new())
            .expect("the socket must bind")
            .serve(|_, _, _| Ok(json!({})))
            .await
    });

    wait_for_socket(&path).await;

    let mut raw = handshaken_client(&endpoint).await;
    raw.send_line(r#"{"method":"view.create","params":{"buffer":"b7","engine":"chromium"}}"#)
        .await
        .expect("the id-less request must be writable");
    let answer = raw.recv(Deadline::after(ANSWER)).await;
    assert!(
        matches!(answer, Err(RecvError::Closed)),
        "an id-less request has nobody to answer, got {answer:?}"
    );

    let served = server
        .await
        .expect("the server task must not panic")
        .expect("serving must not fail");
    assert!(matches!(served, Served::Rejected { .. }), "got {served:?}");
    clean(&path);
}

#[tokio::test]
async fn a_line_over_the_bound_closes_the_connection() {
    let path = socket_path("oversize");
    let endpoint =
        Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
    let served_endpoint = endpoint.clone();
    let server = tokio::spawn(async move {
        Server::bind(&served_endpoint, HANDSHAKE, &LinuxPlatform::new())
            .expect("the socket must bind")
            .serve(|_, _, _| Ok(json!({})))
            .await
    });

    wait_for_socket(&path).await;

    let mut raw = handshaken_client(&endpoint).await;
    // A line with no newline in it, longer than the bound: the receiver must stop
    // buffering rather than grow without limit.
    let flood = "x".repeat(anansi_ipc::MAX_LINE_BYTES + 1);
    raw.send_line(&flood)
        .await
        .expect("the flood must be writable");
    let answer = raw.recv(Deadline::after(ANSWER)).await;
    assert!(
        matches!(answer, Err(RecvError::Closed | RecvError::Io(_))),
        "an oversize line must end the connection, got {answer:?}"
    );

    let served = server
        .await
        .expect("the server task must not panic")
        .expect("serving must not fail");
    // The host had to buffer the line to know it was over the bound, so the
    // rejection names the bound rather than an unframed stream.
    match served {
        Served::Rejected { reason } => assert!(
            reason.contains("bound"),
            "the host must say what it refused, got {reason}"
        ),
        other => panic!("expected a rejection, got {other:?}"),
    }
    clean(&path);
}

#[tokio::test]
async fn an_unframed_flood_is_refused_at_the_bound() {
    // The other half of the size rule: a peer that never sends a newline must not
    // be able to grow the receiver's buffer.  A socket pair is enough here, and it
    // is the only honest way to write bytes the framing layer has not seen, since
    // every message this crate sends is framed.
    use tokio::io::AsyncWriteExt as _;

    let (received, mut sent) = UnixStream::pair().expect("a socket pair must be creatable");
    let mut connection =
        Connection::new(anansi_platform::BoxedStream::new(Box::new(received), None));
    // The flood is written from its own task: a socket's buffer is far smaller
    // than the bound, so writing it before reading would block the writer and
    // deadlock the test rather than the code under test.
    let writer = tokio::spawn(async move {
        let flood = vec![b'x'; anansi_ipc::MAX_LINE_BYTES + 1];
        let _ = sent.write_all(&flood).await;
    });
    let error = connection.recv(Deadline::after(ANSWER)).await;
    writer.abort();
    assert!(
        matches!(error, Err(RecvError::TooLarge { .. })),
        "an unframed flood must be refused at the bound, got {error:?}"
    );
}

#[tokio::test]
async fn a_reply_with_an_unknown_id_is_an_error_and_an_event_is_not_lost() {
    // A scripted host, so that the client can be shown the two things it does
    // *not* get from this crate's own server: an answer under an id nobody asked
    // for, and an event that arrives before the answer it is queued behind.
    let path = socket_path("ids-and-events");
    let endpoint =
        Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
    let listener = Listener::bind(&endpoint, &LinuxPlatform::new()).expect("the socket must bind");
    let server = tokio::spawn(async move {
        let mut connection = listener
            .accept(HANDSHAKE)
            .await
            .expect("the handshake")
            .connection;
        let first = connection
            .recv(Deadline::after(ANSWER))
            .await
            .expect("the first request");
        let Message::Request { id, .. } = first else {
            panic!("expected a request, got a {}", first.envelope());
        };
        // The answer to request `id`, sent under an id the client never used.
        connection
            .send(&Message::Response {
                id: id + 1,
                result: Ok(json!({})),
            })
            .await
            .expect("the mislabelled answer");

        let second = connection
            .recv(Deadline::after(ANSWER))
            .await
            .expect("the second request");
        let Message::Request { id, .. } = second else {
            panic!("expected a request, got a {}", second.envelope());
        };
        connection
            .send(&Message::Event {
                name: EventName::ViewTitleChanged,
                payload: json!({"view": "v7", "title": "Example Domain"}),
            })
            .await
            .expect("the event");
        connection
            .send(&Message::Response {
                id,
                result: Ok(json!({"view": "v7"})),
            })
            .await
            .expect("the answer");
    });
    wait_for_socket(&path).await;

    let mut client = Client::connect(&LinuxPlatform::new(), &endpoint, HANDSHAKE)
        .await
        .expect("the handshake must succeed");
    let error = client
        .request(
            Method::ViewCreate,
            json!({"buffer": "b7", "engine": "chromium"}),
            ANSWER,
        )
        .await
        .expect_err("an answer under an id nobody asked for must not be accepted");
    match error {
        ClientError::Protocol(reason) => assert!(
            reason.contains("was owed an answer"),
            "the error must say which id was expected, got {reason}"
        ),
        other => panic!("expected a protocol error, got {other:?}"),
    }

    // The next request is answered normally, and the event that arrived during it
    // is handed over afterwards rather than dropped.
    let value = client
        .request(
            Method::ViewCreate,
            json!({"buffer": "b7", "engine": "chromium"}),
            ANSWER,
        )
        .await
        .expect("the second request must be answered");
    assert_eq!(value["view"], json!("v7"));
    let (name, payload) = client
        .next_event(ANSWER)
        .await
        .expect("the event that arrived during the request");
    assert_eq!(name, EventName::ViewTitleChanged);
    assert_eq!(payload["title"], json!("Example Domain"));

    server.await.expect("the server task must not panic");
    clean(&path);
}

#[tokio::test]
async fn a_serve_failure_names_the_handshake() {
    // The host's other failure path: a peer that connects and says nothing.  The
    // server must come back with the handshake problem rather than hanging.
    let path = socket_path("silent-peer");
    let endpoint =
        Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
    let served_endpoint = endpoint.clone();
    let server = tokio::spawn(async move {
        Server::bind(&served_endpoint, HANDSHAKE, &LinuxPlatform::new())
            .expect("the socket must bind")
            .serve(|_, _, _| Ok(json!({})))
            .await
    });

    wait_for_socket(&path).await;

    // Connect and stay silent until the handshake deadline passes.
    let silent = UnixStream::connect(&path)
        .await
        .expect("the socket must accept a connection");
    let served = server
        .await
        .expect("the server task must not panic")
        .expect_err("a silent peer must not be served");
    assert!(
        matches!(
            served,
            ServeError::Handshake(HandshakeError::Timeout)
                | ServeError::Handshake(HandshakeError::Closed)
        ),
        "a silent peer must be reported as a handshake failure, got {served}"
    );
    drop(silent);
    clean(&path);
}

/// A connection to `endpoint` that has completed the handshake by hand, so that a
/// test can put lines on a real socket that the client would never produce.
async fn handshaken_client(endpoint: &Endpoint) -> Connection {
    let mut connection = Connection::new(anansi_platform::BoxedStream::new(
        Box::new(
            UnixStream::connect(endpoint.path())
                .await
                .expect("the socket must accept a connection"),
        ),
        None,
    ));
    connection
        .send(&Message::Hello {
            protocol: anansi_ipc::PROTOCOL_VERSION,
            name: "anansi-ipc-tests".to_owned(),
            version: "0.2.1".to_owned(),
            token: endpoint.token().to_owned(),
        })
        .await
        .expect("the hello must be writable");
    let ack = connection
        .recv(Deadline::after(HANDSHAKE))
        .await
        .expect("the host must acknowledge the hello");
    assert!(
        matches!(
            ack,
            Message::HelloAck {
                protocol: anansi_ipc::PROTOCOL_VERSION,
                engine: _
            }
        ),
        "the host must agree to this protocol, got {ack:?}"
    );
    connection
}

/// Wait until the socket file exists, so that a test never races a spawned
/// server.
///
/// The wait is a bounded poll of the filesystem rather than a fixed sleep: a
/// fixed sleep is either too short on a loaded machine or waste on an idle one,
/// and the bound turns a server that never binds into a failing test with a
/// sentence instead of a hang.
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

#[tokio::test]
async fn an_answer_precedes_the_events_it_caused_and_the_events_are_schema_valid() {
    // The order is the property: a core that has not yet been told its `navigate`
    // was accepted must not be reading the load it caused (README.org, Section
    // 5.3).  A handler that queued its events before answering would still pass a
    // test that only looked at the set of messages.
    use anansi_ipc::server::Outgoing;

    let path = socket_path("events");
    let endpoint =
        Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
    let served_endpoint = endpoint.clone();
    let server = tokio::spawn(async move {
        Server::bind(&served_endpoint, HANDSHAKE, &LinuxPlatform::new())
            .expect("the socket must bind")
            .serve_with_events(|_peer, method, _params, events| {
                if method == Method::ViewCommand {
                    events.push(Outgoing::new(
                        EventName::ViewLoadChanged,
                        json!({"view": "v7", "state": "finished", "url": "https://example.org/"}),
                    ));
                    events.push(Outgoing::new(
                        EventName::ViewTitleChanged,
                        json!({"view": "v7", "title": "Example Domain"}),
                    ));
                }
                Ok(json!({}))
            })
            .await
    });

    wait_for_socket(&path).await;

    let mut raw = handshaken_client(&endpoint).await;
    raw.send_line(
        r#"{"id":51,"method":"view.command","params":{"view":"v7","command":"navigate","arguments":{"url":"https://example.org/"}}}"#,
    )
    .await
    .expect("the request must be writable");

    let answer = raw
        .recv(Deadline::after(ANSWER))
        .await
        .expect("the host must answer the command");
    assert!(
        matches!(answer, Message::Response { id: 51, .. }),
        "the answer comes first, got a {}",
        answer.envelope()
    );

    let mut events = Vec::new();
    for _ in 0..2 {
        let message = raw
            .recv(Deadline::after(ANSWER))
            .await
            .expect("the host must send the events it queued");
        assert!(matches!(message, Message::Event { .. }));
        events.push(message);
    }
    assert_eq!(
        events
            .iter()
            .map(|event| match event {
                Message::Event { name, .. } => name.as_str(),
                other => panic!(
                    "an answer arrived where an event belongs: {}",
                    other.envelope()
                ),
            })
            .collect::<Vec<_>>(),
        vec!["view.load-changed", "view.title-changed"],
        "the events arrive in the order the handler queued them"
    );

    let validator = jsonschema::validator_for(&anansi_ipc::schema())
        .expect("the embedded schema does not compile");
    for event in &events {
        let line: Value =
            serde_json::from_str(&anansi_ipc::encode(event)).expect("an encoded event is JSON");
        assert!(
            validator.is_valid(&line),
            "the schema must accept the event the host sent: {line}"
        );
    }

    let _ = raw
        .send_line(r#"{"id":52,"method":"quit","params":{}}"#)
        .await;
    let _ = server.await;
    clean(&path);
}

#[tokio::test]
async fn a_core_event_reaches_the_host_and_the_connection_keeps_serving() {
    // M1-01's direction: the core states where a view sits and who has focus,
    // and the host applies it.  An event is not a request -- it has no id and is
    // never answered -- so the proof is that it arrives, that the handler keeps
    // being called afterwards, and that a later request is still answered.
    use std::sync::{Arc, Mutex};

    let path = socket_path("core-events");
    let endpoint =
        Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
    let served_endpoint = endpoint.clone();
    let seen: Arc<Mutex<Vec<(String, Value)>>> = Arc::new(Mutex::new(Vec::new()));
    let recorded = Arc::clone(&seen);
    let server = tokio::spawn(async move {
        Server::bind(&served_endpoint, HANDSHAKE, &LinuxPlatform::new())
            .expect("the socket must bind")
            .serve_with_notifications(
                |_peer, _method, _params, _events| Ok(json!({})),
                move |name, payload| {
                    recorded
                        .lock()
                        .expect("the test's lock is not poisoned")
                        .push((name.as_str().to_owned(), payload));
                    Ok(())
                },
            )
            .await
    });

    wait_for_socket(&path).await;

    let mut raw = handshaken_client(&endpoint).await;
    raw.send_line(r#"{"event":"view.show","view":"v7","rect":[0,0,1280,400]}"#)
        .await
        .expect("a core event must be writable");
    raw.send_line(r#"{"event":"view.focus","view":"v7","focused":true}"#)
        .await
        .expect("a core event must be writable");
    raw.send_line(r#"{"id":61,"method":"quit","params":{}}"#)
        .await
        .expect("the quit must be writable");

    let answer = raw
        .recv(Deadline::after(ANSWER))
        .await
        .expect("the host must still answer after the events");
    assert!(
        matches!(answer, Message::Response { id: 61, .. }),
        "an event must not consume the request loop, got {}",
        answer.envelope()
    );

    let served = server
        .await
        .expect("the server task must not panic")
        .expect("serving must not fail");
    assert!(matches!(served, Served::Quit), "got {served:?}");

    let seen = seen.lock().expect("the test's lock is not poisoned");
    assert_eq!(seen.len(), 2, "both events must arrive: {seen:?}");
    assert_eq!(seen[0].0, "view.show");
    assert_eq!(seen[0].1["rect"], json!([0, 0, 1280, 400]));
    assert_eq!(seen[1].0, "view.focus");
    assert_eq!(seen[1].1["focused"], json!(true));

    clean(&path);
}

#[tokio::test]
async fn a_routed_command_reaches_the_core_between_requests() {
    // A window key is not an answer to anything: the user types while the core is
    // waiting for a page event.  The host's serving loop must write the command on
    // the socket without a request to hang it on, and keep serving afterwards.
    let path = socket_path("routed-command");
    let endpoint =
        Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
    let served_endpoint = endpoint.clone();
    let (commands, command_events) = tokio::sync::mpsc::unbounded_channel();
    let server = tokio::spawn(async move {
        Server::bind(&served_endpoint, HANDSHAKE, &LinuxPlatform::new())
            .expect("the socket must bind")
            .serve_with_notifications_and_commands(
                |_peer, _method, _params, _events| Ok(json!({})),
                |_name, _payload| Ok(()),
                Some(command_events),
                None,
            )
            .await
    });

    wait_for_socket(&path).await;
    let mut raw = handshaken_client(&endpoint).await;
    commands
        .send(Outgoing::new(
            EventName::Command,
            json!({ "command": "reload", "sequence": "g" }),
        ))
        .expect("the window's command is sendable");

    let event = raw
        .recv(Deadline::after(ANSWER))
        .await
        .expect("the host must write the routed command");
    match event {
        Message::Event { name, payload } => {
            assert_eq!(name, EventName::Command);
            assert_eq!(payload["command"], json!("reload"));
            assert_eq!(payload["sequence"], json!("g"));
        }
        other => panic!("expected the routed command, got {}", other.envelope()),
    }

    raw.send_line(r#"{"id":62,"method":"quit","params":{}}"#)
        .await
        .expect("the quit must be writable");
    let answer = raw
        .recv(Deadline::after(ANSWER))
        .await
        .expect("the host must still answer after a routed command");
    assert!(matches!(answer, Message::Response { id: 62, .. }));

    let served = server
        .await
        .expect("the server task must not panic")
        .expect("serving must not fail");
    assert!(matches!(served, Served::Quit), "got {served:?}");
    clean(&path);
}

#[tokio::test]
async fn an_event_in_the_wrong_direction_closes_the_connection() {
    // A core that sent `view.title-changed` would be reporting something only the
    // host can know.  Ignoring it would leave the host running on a contract it
    // cannot trust, so the connection ends with a sentence instead.
    let path = socket_path("core-event-wrong-way");
    let endpoint =
        Endpoint::with_generated_token(&path).expect("a generated token must be mintable");
    let served_endpoint = endpoint.clone();
    let server = tokio::spawn(async move {
        Server::bind(&served_endpoint, HANDSHAKE, &LinuxPlatform::new())
            .expect("the socket must bind")
            .serve_with_notifications(
                |_peer, _method, _params, _events| Ok(json!({})),
                |_name, _payload| Ok(()),
            )
            .await
    });

    wait_for_socket(&path).await;

    let mut raw = handshaken_client(&endpoint).await;
    raw.send_line(r#"{"event":"view.title-changed","view":"v7","title":"Example Domain"}"#)
        .await
        .expect("the event must be writable");
    let answer = raw.recv(Deadline::after(ANSWER)).await;
    assert!(
        matches!(answer, Err(RecvError::Closed)),
        "a wrong-direction event must close the connection, got {answer:?}"
    );

    let served = server
        .await
        .expect("the server task must not panic")
        .expect("serving must not fail");
    match served {
        Served::Rejected { reason } => assert!(
            reason.contains("host-to-core"),
            "the host must name the declared direction, got {reason}"
        ),
        other => panic!("expected a rejection, got {other:?}"),
    }

    clean(&path);
}
