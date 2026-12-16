// anansi-platform-linux -- the portable platform contract, as Linux answers it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The Linux half of M8-02: `platform-linux` implements the portable
//! `anansi_platform::Platform` trait, and its service inventory matches the
//! contract's canonical names in `anansi_platform::SERVICE_NAMES`.

use anansi_platform::{
    Clipboard, Notifications, Paths, Platform, SERVICE_NAMES, Service, check_inventory,
};
use anansi_platform_linux::LinuxPlatform;

#[test]
fn linux_answers_the_platform_trait_and_covers_the_inventory() {
    let platform = LinuxPlatform::new();
    assert_eq!(platform.platform(), "linux");
    assert_eq!(platform.tier(), 1);
    assert_eq!(platform.version(), env!("CARGO_PKG_VERSION"));

    let services = platform.services();
    assert_eq!(
        services.len(),
        SERVICE_NAMES.len(),
        "the Linux inventory must report one service per contract name"
    );
    check_inventory(&services).expect("the Linux inventory matches the contract");
    for status in services {
        // M7-06's R-2: peer credentials are the one service Linux answers, so the
        // inventory reports that one available and every other row refusing.
        if status.name == "peer-credentials" {
            assert!(
                status.is_available(),
                "the listener reads SO_PEERCRED on every accepted socket"
            );
            continue;
        }
        assert!(
            status.reason.is_some(),
            "{} should refuse in this build",
            status.name
        );
    }
}

#[test]
fn linux_makes_directories_and_sockets_private() {
    use std::os::unix::fs::PermissionsExt as _;
    use std::os::unix::net::UnixListener;

    let root = std::env::temp_dir().join(format!(
        "anansi-platform-linux-{}-private",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&root);
    let nested = root.join("runtime");
    let platform = LinuxPlatform::new();

    platform
        .make_private_directory(&nested)
        .expect("a private runtime directory is created");
    let mode = std::fs::metadata(&nested)
        .expect("the directory exists")
        .permissions()
        .mode()
        & 0o777;
    assert_eq!(mode, 0o700, "the runtime directory is private to its owner");

    assert!(
        !platform
            .is_socket(&nested)
            .expect("a directory can be probed"),
        "a directory is not a socket"
    );
    let missing = platform
        .is_socket(&nested.join("missing"))
        .expect_err("a missing path is an error, not a socket");
    assert_eq!(missing.kind(), std::io::ErrorKind::NotFound);

    let socket = nested.join("anansi.sock");
    let listener = UnixListener::bind(&socket).expect("a unix socket binds");
    assert!(
        platform.is_socket(&socket).expect("a socket can be probed"),
        "a unix socket is reported as one"
    );
    platform
        .make_private_socket(&socket)
        .expect("the socket is made private");
    let mode = std::fs::metadata(&socket)
        .expect("the socket exists")
        .permissions()
        .mode()
        & 0o777;
    assert_eq!(mode, 0o600, "the socket is mode 0600");
    drop(listener);
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn linux_answers_the_clipboard_and_notification_traits_by_refusing() {
    let platform = LinuxPlatform::new();
    let clipboard = platform.text().expect_err("there is no clipboard backend");
    assert_eq!(clipboard.service, Service::Clipboard);
    let writing = platform
        .set_text("a clipboard this build cannot write")
        .expect_err("writing refuses the same way");
    assert_eq!(writing, clipboard);
    let notified = platform
        .notify("anansi", "a download finished")
        .expect_err("there is no notification client");
    assert_eq!(notified.service, Service::Notifications);
}

#[test]
fn linux_connects_a_local_socket_through_the_trait() {
    use std::io::{BufRead, BufReader, Write};
    use std::os::unix::net::UnixListener;

    let root = std::env::temp_dir().join(format!(
        "anansi-platform-linux-{}-connect",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(&root).expect("a directory for the socket");
    let socket = root.join("repl.sock");
    let listener = UnixListener::bind(&socket).expect("a unix socket binds");
    let peer = std::thread::spawn(move || {
        let (stream, _) = listener.accept().expect("one connection");
        let mut writer = stream;
        writeln!(writer, "42").expect("the answer is written");
    });

    let platform = LinuxPlatform::new();
    let connection = platform
        .connect_local(&socket)
        .expect("the trait connects to a listening socket");
    let mut answer = String::new();
    BufReader::new(connection.reader)
        .read_line(&mut answer)
        .expect("the answer is read");
    assert_eq!(answer.trim_end(), "42", "the reader half is the socket's");
    peer.join().expect("the peer finished");

    let missing = platform
        .connect_local(&root.join("nothing.sock"))
        .expect_err("nothing is listening there");
    assert_eq!(
        missing.kind(),
        std::io::ErrorKind::NotFound,
        "the refusal is the operating system's, not a sentence of this crate's: {missing}"
    );
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn linux_creates_the_four_directories_through_the_trait() {
    let root = std::env::temp_dir().join(format!(
        "anansi-platform-linux-{}-create-paths",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&root);
    let paths = Paths::new(
        root.join("config"),
        root.join("data"),
        root.join("cache"),
        root.join("runtime"),
        true,
    );
    let platform = LinuxPlatform::new();
    platform
        .create_paths(&paths)
        .expect("the four directories are created");
    for directory in [paths.config(), paths.data(), paths.cache(), paths.runtime()] {
        assert!(
            directory.is_dir(),
            "{} should be a directory",
            directory.display()
        );
    }
    let _ = std::fs::remove_dir_all(&root);
}
