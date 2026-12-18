// anansi-platform -- the portable platform contract.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The platform contract: what every `platform-*` crate answers about itself
//! (README.md, the platform model and tiers; task M8-02).
//!
//! The design gives one crate per tier -- `platform-linux`, `platform-macos` and
//! `platform-windows` -- and says they implement one trait, with paths and the
//! services of the platform model and tiers and a missing service a runtime error with a reason
//! rather than a silent no-op.  This crate is that trait, and the small portable
//! value a service's state is reported as.  It names no operating system and
//! calls no system service, so its tests run on every tier without needing the
//! other two.
//!
//! # What the trait answers today
//!
//! [`Platform::platform`], [`Platform::tier`] and [`Platform::version`] are the
//! identity the tier table (the platform model and tiers) gives: Linux is tier 1, macOS tier 2
//! and Windows tier 3.  [`Platform::services`] is the inventory: one
//! [`ServiceStatus`] per service in [`SERVICE_NAMES`], with the reason it is
//! unavailable or `None` when this build has it.  The names are the contract's
//! own [`SERVICE_NAMES`], and [`check_inventory`] is the shared assertion the
//! platform crates' tests make, so three crates cannot disagree about the list.
//!
//! The trait extends [`Clipboard`] and [`Notifications`], which is where the two
//! service calls the chrome makes live.  On top of that it carries the three
//! groups of capabilities the host used to reach an OS for on its own:
//!
//! - the *directories*: [`Platform::paths`] and [`Platform::create_paths`], with
//!   the [`Paths`] value and its [`PathError`] in [`paths`];
//! - the *private filesystem*: [`Platform::make_private_directory`],
//!   [`Platform::make_private_socket`] and [`Platform::is_socket`], so no file
//!   mode is set outside a platform crate;
//! - the *process and the local transport*: [`Platform::exec`] (a one-shot
//!   action that becomes the core), [`Platform::stop_request`] (the session
//!   asking this process to stop) and [`Platform::connect_local`] (a connected
//!   socket as its two directions), so the launcher and the REPL client name no
//!   OS type either.
//!
//! Every one of them has a default that refuses with a sentence naming what is
//! missing, never a silent no-op: a tier that cannot do something says so, which
//! is what makes the macOS and Windows stubs compile-checks rather than
//! emulators (README.md, the platform model and tiers).
//!
//! [`doctor`] is the `--doctor` report the contract derives from those answers:
//! one report for every tier, asking the platform for its identity, its
//! directories, its services and its own version, so `anansi --doctor` prints a
//! macOS report on macOS without the host growing a second reporter.

#![deny(missing_docs)]
#![forbid(unsafe_code)]

pub mod doctor;
pub mod local;
pub mod paths;

use std::fmt;
use std::future::Future;
use std::io::{self, Read, Write};
use std::path::Path;
use std::pin::Pin;
use std::process::Command;

use serde::{Serialize, Serializer};

pub use local::{BoxedConnect, BoxedStream, LocalListener, LocalStream, PeerCredentials};
pub use paths::{
    BOOKMARKS_FILE, DirKind, HISTORY_FILE, PathError, Paths, SESSION_FILE, SOCKET_FILE,
};

/// The twelve services of the platform model and tiers plus the socket's peer-credential gate, in
/// the order every platform crate reports them.
///
/// The names are kebab-case and are the wire spelling `--doctor` prints.  The
/// list is canonical: a platform crate's [`Platform::services`] reports one entry
/// per name here, and its test checks the two agree.
pub const SERVICE_NAMES: [&str; 12] = [
    "clipboard",
    "notifications",
    "url-scheme",
    "single-instance",
    "ime",
    "menus",
    "file-dialogs",
    "fonts",
    "dark-mode",
    "power-events",
    "signing-hooks",
    "peer-credentials",
];

/// One platform service, as the portable vocabulary names it.
///
/// The variants and their order are the contract [`SERVICE_NAMES`] spells in
/// strings: a platform crate maps a variant to its own reason, and a caller that
/// wants a reason asks the platform (`Platform::services`), not the enum.  The
/// enum lives here so three platform crates and the host name one vocabulary
/// instead of three copies that could drift.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Service {
    /// The system clipboard: text in and out of the user's other programs.
    Clipboard,
    /// Desktop notifications: telling the user something happened.
    Notifications,
    /// Handling `anansi:` URLs from other programs.
    UrlScheme,
    /// Refusing to start a second copy of the browser.
    SingleInstance,
    /// Text composition for languages that need it.
    Ime,
    /// The window's menu bar.
    Menus,
    /// Open and save dialogs.
    FileDialogs,
    /// Enumerating fonts and resolving the fallback chain.
    Fonts,
    /// The desktop's light or dark preference.
    DarkMode,
    /// Sleep, resume and battery state.
    PowerEvents,
    /// The hook the packaging task signs releases through.
    SigningHooks,
    /// The syscall that proves which user is on the other end of the socket.
    PeerCredentials,
}

impl Service {
    /// Every service, in the order [`SERVICE_NAMES`] lists them.
    pub const ALL: [Self; 12] = [
        Self::Clipboard,
        Self::Notifications,
        Self::UrlScheme,
        Self::SingleInstance,
        Self::Ime,
        Self::Menus,
        Self::FileDialogs,
        Self::Fonts,
        Self::DarkMode,
        Self::PowerEvents,
        Self::SigningHooks,
        Self::PeerCredentials,
    ];

    /// The service's name in a report, an error and a JSON field: kebab-case,
    /// exactly as [`SERVICE_NAMES`] spells it.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::Clipboard => "clipboard",
            Self::Notifications => "notifications",
            Self::UrlScheme => "url-scheme",
            Self::SingleInstance => "single-instance",
            Self::Ime => "ime",
            Self::Menus => "menus",
            Self::FileDialogs => "file-dialogs",
            Self::Fonts => "fonts",
            Self::DarkMode => "dark-mode",
            Self::PowerEvents => "power-events",
            Self::SigningHooks => "signing-hooks",
            Self::PeerCredentials => "peer-credentials",
        }
    }
}

impl fmt::Display for Service {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.name())
    }
}

/// The name `Service::name` writes, and nothing else: no wrapper object, no
/// variant tag, so that a report field reads `"clipboard"`.
///
/// The implementation is written out rather than derived with
/// `#[serde(rename_all = "kebab-case")]` because the derive would be a *second*
/// table of names beside [`Service::name`], and two tables of names drift.
impl Serialize for Service {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(self.name())
    }
}

/// Why a call into a platform service failed: which service, and what it needs.
///
/// The type is the portable error side of the platform contract.  A platform
/// crate supplies the `&'static str` reason, because the sentence is that
/// platform's and every reason in this build is compiled in: a service that
/// formed its reason at run time would be a service with a backend, and a
/// backend would answer `Ok`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ServiceError {
    /// The service that refused.
    pub service: Service,
    /// What the service still needs, in one sentence.
    pub reason: &'static str,
}

impl ServiceError {
    /// A refusal of `service` with the platform's sentence `reason`.
    #[must_use]
    pub const fn new(service: Service, reason: &'static str) -> Self {
        Self { service, reason }
    }
}

impl fmt::Display for ServiceError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        // The phrase is "the <service> service is not available: <reason>", which
        // is what a user reads in `*Messages*` and what `--doctor` prints for the
        // same service.
        write!(
            formatter,
            "the {} service is not available: {}",
            self.service, self.reason
        )
    }
}

impl std::error::Error for ServiceError {}

/// Reading and replacing the system clipboard's text.
///
/// The trait exists so that a caller asks for the clipboard and not for one
/// platform's clipboard: the host's chrome calls this on the `Platform`, gets
/// `Err` from a backend-less tier, and reports the degradation (invariant 6,
/// "capabilities, not assumptions").  Two methods and no richer request type: the
/// clipboard's own promise is "text in, text out", and a structure for MIME types,
/// images or selections would be a promise a backend-less tier cannot keep either.
pub trait Clipboard {
    /// The clipboard's current text.
    ///
    /// Fails with [`ServiceError`] when there is no clipboard to read: the error's
    /// reason says what a backend would be.
    fn text(&self) -> Result<String, ServiceError>;

    /// Replace the clipboard's contents with `text`.
    ///
    /// Fails for the same reason [`Clipboard::text`] does.  A caller must treat a
    /// refusal as "the clipboard is not available" and not as "the copy failed":
    /// the two call for different words on screen.
    fn set_text(&self, text: &str) -> Result<(), ServiceError>;
}

/// Posting a desktop notification.
///
/// Like [`Clipboard`], the trait is the portable half and each platform crate is
/// the implementation.  A notification is deliberately two strings: a summary
/// and a body are what the notification's promise is about, and icons, urgency
/// and actions belong to the backend that can honour them.
pub trait Notifications {
    /// Post a notification with a short `summary` and a longer `body`.
    ///
    /// Fails with [`ServiceError`] while there is no notification client.
    /// Nothing is printed to a terminal in its place: a browser that logged a
    /// notification into its own stderr would be telling the user something in a
    /// place they are not looking.
    fn notify(&self, summary: &str, body: &str) -> Result<(), ServiceError>;
}

/// A connected local socket, as the two directions a caller reads and writes.
///
/// The halves are separate handles rather than one stream with a `try_clone`,
/// because a clone is the Unix socket's word for "a second handle" and the
/// caller -- the REPL client -- needs exactly one end for each direction.  What
/// the socket *is* stays the platform crate's business: a Unix socket on Linux,
/// and a named pipe on the Windows tier when it arrives (M11).
pub struct LocalConnection {
    /// What the peer sent.
    pub reader: Box<dyn Read + Send>,
    /// What this end sends.
    pub writer: Box<dyn Write + Send>,
}

impl fmt::Debug for LocalConnection {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("LocalConnection")
    }
}

/// A pending request that this process stop, from the session or the user.
///
/// The type is a boxed [`Future`] and not a stream, because the launcher asks one
/// question -- "has this process been asked to stop?" -- and awaits the answer
/// beside the two children it is waiting for.  Which mechanism delivers it
/// (`SIGINT` and `SIGTERM` on Linux, the console's control handler on the
/// Windows tier) is the platform crate's, and nothing above it learns which.
pub type StopFuture = Pin<Box<dyn Future<Output = ()> + Send>>;

/// One service's state on one platform: its name and, when it is unavailable,
/// the sentence saying what it still needs.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ServiceStatus {
    /// The service's name, one of [`SERVICE_NAMES`].
    pub name: &'static str,
    /// Why the service is unavailable, or `None` when this build has it.  A
    /// reason is a clause a report completes: it names what is missing and never
    /// ends in a period.
    pub reason: Option<&'static str>,
}

impl ServiceStatus {
    /// A service this build can use.
    #[must_use]
    pub const fn available(name: &'static str) -> Self {
        Self { name, reason: None }
    }

    /// A service this build cannot use, with the clause saying what it needs.
    #[must_use]
    pub const fn unavailable(name: &'static str, reason: &'static str) -> Self {
        Self {
            name,
            reason: Some(reason),
        }
    }

    /// Whether this build can use the service.
    #[must_use]
    pub const fn is_available(&self) -> bool {
        self.reason.is_none()
    }
}

/// One platform crate's answer about itself, its services and its capabilities.
///
/// The host builds against one platform crate and asks it through this trait, so
/// a caller writes `Platform` and not `LinuxPlatform`; the three crates are
/// interchangeable at compile time, and the macOS and Windows ones are
/// compile-checked stubs today.  The trait extends [`Clipboard`] and
/// [`Notifications`], so one value answers the identity, the service inventory,
/// the directories, the private-filesystem capabilities, the process and local
/// transport capabilities, and the two service traits M0-04 named.
pub trait Platform: Clipboard + Notifications + Send + Sync {
    /// The platform's name, as the tier table spells it: `linux`, `macos` or
    /// `windows`.
    fn platform(&self) -> &'static str;

    /// The platform tier: Linux 1, macOS 2, Windows 3 (README.md, the platform model and tiers).
    fn tier(&self) -> u8;

    /// The version the platform crate was built as.
    fn version(&self) -> &'static str;

    /// The platform crate's own name, as `--doctor`'s version section spells it:
    /// `anansi-platform-linux`, `anansi-platform-macos` or
    /// `anansi-platform-windows`.
    ///
    /// It is the crate the version belongs to, which is what a bug report needs
    /// beside the number: two tiers can carry the same version of the contract and
    /// different answers.
    fn crate_name(&self) -> &'static str;

    /// The service inventory, one [`ServiceStatus`] per [`SERVICE_NAMES`] entry,
    /// in that order.
    fn services(&self) -> Vec<ServiceStatus>;

    /// Create `path` as a directory only this user can enter (mode 0700 on
    /// Linux), creating any missing parents.
    ///
    /// The default refuses with [`io::ErrorKind::Unsupported`] naming the path: a
    /// platform crate that has not implemented this capability must not leave a
    /// world-readable directory behind a silent success.
    ///
    /// # Errors
    ///
    /// The operating system's error when the directory cannot be created or made
    /// private, or [`io::ErrorKind::Unsupported`] from the default.
    fn make_private_directory(&self, path: &Path) -> io::Result<()> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            format!(
                "this platform crate has no private-directory support yet: {}",
                path.display()
            ),
        ))
    }

    /// Make the socket at `path` readable and writable only by its owner (mode
    /// 0600 on Linux).
    ///
    /// The default refuses; see [`Platform::make_private_directory`].
    ///
    /// # Errors
    ///
    /// The operating system's error when the mode cannot be set, or
    /// [`io::ErrorKind::Unsupported`] from the default.
    fn make_private_socket(&self, path: &Path) -> io::Result<()> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            format!(
                "this platform crate has no private-socket support yet: {}",
                path.display()
            ),
        ))
    }

    /// Whether `path` is a socket.
    ///
    /// The default refuses; see [`Platform::make_private_directory`].
    ///
    /// # Errors
    ///
    /// The operating system's error when the path cannot be inspected (including
    /// [`io::ErrorKind::NotFound`] for a missing path), or
    /// [`io::ErrorKind::Unsupported`] from the default.
    fn is_socket(&self, path: &Path) -> io::Result<bool> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            format!(
                "this platform crate cannot tell a socket yet: {}",
                path.display()
            ),
        ))
    }

    /// Resolve the four directories this process uses (README.md, the configuration).
    ///
    /// The default refuses with [`PathError::Unsupported`]: a platform crate that
    /// has not implemented its rules must not invent directories or guess a home.
    ///
    /// # Errors
    ///
    /// The platform's [`PathError`] when a directory cannot be resolved, or the
    /// default's `Unsupported`.
    fn paths(&self) -> Result<Paths, PathError> {
        Err(PathError::Unsupported {
            reason: "this platform crate has no path rules yet",
        })
    }

    /// Create the four directories `paths` names, with the modes the design
    /// promises.
    ///
    /// The default refuses with [`PathError::Unsupported`].
    ///
    /// # Errors
    ///
    /// The platform's [`PathError`] when a directory cannot be created, or the
    /// default's `Unsupported`.
    fn create_paths(&self, paths: &Paths) -> Result<(), PathError> {
        let _ = paths;
        Err(PathError::Unsupported {
            reason: "this platform crate cannot create its directories yet",
        })
    }

    /// Replace this process with `command`.
    ///
    /// This is the launcher's one-shot shape (README.md, the REPL): a job
    /// the supervisor started -- a crawl, a bookmark check, a history import --
    /// must *become* the core, so that a cancel reaches the process doing the
    /// work instead of a wrapper that would leave it behind.  On success this
    /// call does not return; it returns the operating system's error when the
    /// replacement could not be made.
    ///
    /// The default refuses with [`io::ErrorKind::Unsupported`] naming the
    /// program: a tier that cannot replace a process has to say so, because a
    /// launcher that fell back to waiting would silently orphan the child.
    fn exec(&self, command: Command) -> io::Error {
        io::Error::new(
            io::ErrorKind::Unsupported,
            format!(
                "this platform crate cannot replace itself with {}",
                command.get_program().to_string_lossy()
            ),
        )
    }

    /// A future that completes when the session asks this process to stop.
    ///
    /// `SIGINT` and `SIGTERM` on Linux; whatever the tier's console asks with
    /// elsewhere.  The future answers once and is not a stream: the launcher's
    /// question is "was this session asked to stop?", and the answer ends the
    /// session.
    ///
    /// The default refuses with [`io::ErrorKind::Unsupported`].  A default that
    /// answered `never` would turn a launcher that cannot listen into one that
    /// ignores its user.
    ///
    /// # Errors
    ///
    /// The platform's error when it cannot listen, or [`io::ErrorKind::Unsupported`]
    /// from the default.
    fn stop_request(&self) -> io::Result<StopFuture> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "this platform crate cannot listen for a stop request yet",
        ))
    }

    /// Connect to the local socket at `path`, as its two directions.
    ///
    /// The socket is how two anansi processes reach each other: the core's REPL
    /// (README.md, the REPL) and, with its own framing, the host's half of
    /// the protocol.  The platform crate answers with a connection, so a caller
    /// holds two ends and no OS type -- which is what keeps the REPL client free
    /// of `std::os::unix`.
    ///
    /// The default refuses with [`io::ErrorKind::Unsupported`] naming the path.
    ///
    /// # Errors
    ///
    /// The platform's error when nothing is listening or the connection is
    /// refused (including [`io::ErrorKind::NotFound`]), or
    /// [`io::ErrorKind::Unsupported`] from the default.
    fn connect_local(&self, path: &Path) -> io::Result<LocalConnection> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            format!(
                "this platform crate cannot connect to a local socket yet: {}",
                path.display()
            ),
        ))
    }

    /// Bind the local endpoint at `path`: the socket the host serves on.
    ///
    /// This is the listening half of the same transport [`Platform::connect_local`
    /// and `connect_local_stream`] connect to, and the difference is who is
    /// listening: the host binds, and the core -- or a probe, or a test -- connects.
    /// The platform crate binds the socket and nothing else: the caller removes a
    /// stale socket first and sets the file mode after, because those are two
    /// questions the trait already answers separately ([`Platform::is_socket`] and
    /// [`Platform::make_private_socket`]) and a bind that also guessed at a mode
    /// would be a second answer to the same question.
    ///
    /// The default refuses with [`io::ErrorKind::Unsupported`] naming the path.
    ///
    /// *Where it is called.*  Binding a local endpoint registers it with the
    /// asynchronous runtime that will accept on it, so this is called from inside
    /// that runtime -- the host's serving loop, or a test's.  That is the same
    /// context [`Platform::stop_request`] needs, and for the same reason: the
    /// platform crate owns no runtime of its own.
    ///
    /// # Errors
    ///
    /// The platform's error when the endpoint cannot be bound (including
    /// [`io::ErrorKind::AddrInUse`]), or [`io::ErrorKind::Unsupported`] from the
    /// default.
    fn bind_local(&self, path: &Path) -> io::Result<Box<dyn LocalListener>> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            format!(
                "this platform crate cannot bind a local endpoint yet: {}",
                path.display()
            ),
        ))
    }

    /// Connect to the local endpoint at `path`, as an asynchronous stream.
    ///
    /// The same connection [`Platform::connect_local`] makes, in the shape
    /// `anansi-ipc` holds: the protocol's framing is asynchronous, and a host that
    /// had to block to connect would be a host that blocks its own event loop.  The
    /// synchronous form is beside it for the REPL client, which is a person typing
    /// lines and has no event loop to block.
    ///
    /// The default answers with a future that fails with
    /// [`io::ErrorKind::Unsupported`], so a tier without a transport fails on the
    /// first `await` of a call that cannot be answered rather than at a distance.
    ///
    /// # Errors
    ///
    /// The platform's error when nothing is listening at `path`, or
    /// [`io::ErrorKind::Unsupported`] from the default.
    fn connect_local_stream(&self, path: &Path) -> BoxedConnect {
        let message = format!(
            "this platform crate cannot open a local stream yet: {}",
            path.display()
        );
        Box::pin(async move { Err(io::Error::new(io::ErrorKind::Unsupported, message)) })
    }
}

/// Check that `services` covers [`SERVICE_NAMES`] in order and that every stated
/// reason is a non-empty clause, answering the first problem.
///
/// It is the shared assertion each platform crate's own test makes, so the three
/// crates cannot disagree about the inventory or ship an empty reason.
///
/// # Errors
///
/// Returns the sentence naming the first mismatch: a wrong length, a service out
/// of order, or a reason that is blank.
pub fn check_inventory(services: &[ServiceStatus]) -> Result<(), String> {
    if services.len() != SERVICE_NAMES.len() {
        return Err(format!(
            "the inventory has {} services and the contract names {}",
            services.len(),
            SERVICE_NAMES.len()
        ));
    }
    for (status, expected) in services.iter().zip(SERVICE_NAMES) {
        if status.name != expected {
            return Err(format!(
                "the inventory lists {} where the contract names {expected}",
                status.name
            ));
        }
        if let Some(reason) = status.reason
            && reason.trim().is_empty()
        {
            return Err(format!(
                "{} has an empty reason, which says nothing",
                status.name
            ));
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    //! The contract's own tests: a fake platform implements the trait without
    //! any operating system, which is what M8-02 asks of the platform trait.

    use super::{
        Clipboard, Notifications, PathError, Paths, Platform, SERVICE_NAMES, Service, ServiceError,
        ServiceStatus, check_inventory,
    };

    /// A platform nobody ships: it exists only to prove the trait is implementable
    /// and testable with no other OS.
    struct FakePlatform;

    impl Clipboard for FakePlatform {
        fn text(&self) -> Result<String, ServiceError> {
            Err(ServiceError::new(
                Service::Clipboard,
                "the test platform has no clipboard",
            ))
        }

        fn set_text(&self, _text: &str) -> Result<(), ServiceError> {
            Err(ServiceError::new(
                Service::Clipboard,
                "the test platform has no clipboard",
            ))
        }
    }

    impl Notifications for FakePlatform {
        fn notify(&self, _summary: &str, _body: &str) -> Result<(), ServiceError> {
            Err(ServiceError::new(
                Service::Notifications,
                "the test platform has no notifications",
            ))
        }
    }

    impl Platform for FakePlatform {
        fn platform(&self) -> &'static str {
            "test"
        }

        fn tier(&self) -> u8 {
            0
        }

        fn version(&self) -> &'static str {
            "0.0.0"
        }

        fn crate_name(&self) -> &'static str {
            "anansi-platform-test"
        }

        fn services(&self) -> Vec<ServiceStatus> {
            SERVICE_NAMES
                .into_iter()
                .map(|name| ServiceStatus::unavailable(name, "the test platform has no service"))
                .collect()
        }
    }

    #[test]
    fn the_path_capabilities_refuse_by_name() {
        let platform = FakePlatform;
        assert!(
            matches!(platform.paths(), Err(PathError::Unsupported { .. })),
            "a platform with no path rules refuses with Unsupported"
        );
        let paths = Paths::new(
            std::path::PathBuf::from("/x/config"),
            std::path::PathBuf::from("/x/data"),
            std::path::PathBuf::from("/x/cache"),
            std::path::PathBuf::from("/x/runtime"),
            true,
        );
        assert!(
            matches!(
                platform.create_paths(&paths),
                Err(PathError::Unsupported { .. })
            ),
            "a platform that cannot create directories refuses with Unsupported"
        );
    }

    #[test]
    fn the_service_enum_names_match_the_string_contract() {
        let names: Vec<&str> = Service::ALL.iter().map(|service| service.name()).collect();
        assert_eq!(
            names, SERVICE_NAMES,
            "Service::ALL and SERVICE_NAMES must agree"
        );
        assert_eq!(
            FakePlatform.text().unwrap_err().service,
            Service::Clipboard,
            "the clipboard refuses as the clipboard"
        );
        assert_eq!(
            FakePlatform.notify("a", "b").unwrap_err().service,
            Service::Notifications,
            "a notification refuses as notifications"
        );
    }

    #[test]
    fn the_unimplemented_capabilities_refuse_by_name() {
        let platform = FakePlatform;
        for error in [
            platform
                .make_private_directory(std::path::Path::new("/x"))
                .unwrap_err(),
            platform
                .make_private_socket(std::path::Path::new("/x"))
                .unwrap_err(),
            platform.is_socket(std::path::Path::new("/x")).unwrap_err(),
        ] {
            assert_eq!(error.kind(), std::io::ErrorKind::Unsupported);
            assert!(
                error.to_string().contains("/x"),
                "the refusal names the path: {error}"
            );
        }
    }

    #[test]
    fn the_process_and_transport_capabilities_refuse_by_name() {
        let platform = FakePlatform;
        let refused = platform.exec(std::process::Command::new("anansi-core"));
        assert_eq!(refused.kind(), std::io::ErrorKind::Unsupported);
        assert!(
            refused.to_string().contains("anansi-core"),
            "the refusal names the program: {refused}"
        );

        let stop = match platform.stop_request() {
            Err(error) => error,
            Ok(_) => panic!("a tier with no signal handling refuses"),
        };
        assert_eq!(stop.kind(), std::io::ErrorKind::Unsupported);
        assert!(
            stop.to_string().contains("stop request"),
            "the refusal says what it cannot do: {stop}"
        );

        let connect = platform
            .connect_local(std::path::Path::new("/run/anansi/repl.sock"))
            .expect_err("a tier with no local socket refuses");
        assert_eq!(connect.kind(), std::io::ErrorKind::Unsupported);
        assert!(
            connect.to_string().contains("/run/anansi/repl.sock"),
            "the refusal names the path: {connect}"
        );
    }

    #[test]
    fn the_async_local_transport_refuses_by_name() {
        let platform = FakePlatform;
        let bind = match platform.bind_local(std::path::Path::new("/run/anansi/anansi.sock")) {
            Err(error) => error,
            Ok(_) => panic!("a tier with no local endpoint refuses"),
        };
        assert_eq!(bind.kind(), std::io::ErrorKind::Unsupported);
        assert!(
            bind.to_string().contains("/run/anansi/anansi.sock"),
            "the refusal names the path: {bind}"
        );

        // The connect's refusal is the future's: a caller learns it on the first
        // await, which is where a caller of an async connect is looking.
        let answered = tokio::runtime::Builder::new_current_thread()
            .build()
            .expect("a runtime for one future")
            .block_on(
                platform.connect_local_stream(std::path::Path::new("/run/anansi/anansi.sock")),
            );
        let connect = match answered {
            Err(error) => error,
            Ok(_) => panic!("a tier with no local stream refuses"),
        };
        assert_eq!(connect.kind(), std::io::ErrorKind::Unsupported);
        assert!(
            connect.to_string().contains("/run/anansi/anansi.sock"),
            "the refusal names the path: {connect}"
        );
    }

    #[test]
    fn the_trait_is_implementable_and_testable_without_another_os() {
        let platform = FakePlatform;
        assert_eq!(platform.platform(), "test");
        assert_eq!(platform.tier(), 0);
        assert_eq!(platform.version(), "0.0.0");
        let services = platform.services();
        assert_eq!(services.len(), SERVICE_NAMES.len());
        check_inventory(&services).expect("the fake platform covers the inventory");
    }

    #[test]
    fn an_inventory_with_a_wrong_name_or_empty_reason_is_refused() {
        let mut services: Vec<ServiceStatus> = SERVICE_NAMES
            .into_iter()
            .map(|name| ServiceStatus::unavailable(name, "a clause long enough to say something"))
            .collect();
        check_inventory(&services).expect("the baseline inventory is valid");

        services[0] = ServiceStatus::unavailable("clipboard", "   ");
        assert!(
            check_inventory(&services).is_err(),
            "an empty reason is refused"
        );

        services[0] = ServiceStatus::available("clipboard");
        check_inventory(&services)
            .expect("an available service is legitimate once a backend lands");
        assert!(services[0].is_available());

        services[1] = ServiceStatus::unavailable("nope", "a clause");
        assert!(
            check_inventory(&services).is_err(),
            "a name the contract does not list is refused"
        );
    }
}
