// anansi-platform-linux -- the Linux implementation of the platform services.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The platform services of README.md, the platform model and tiers, and this build's honest
//! answer about each of them.
//!
//! The design gives a platform crate one list of services -- paths, clipboard,
//! IME, notifications, menus, URL scheme, single instance, file dialogs, fonts,
//! dark mode, power events, signing hooks -- and one rule about a service that is
//! missing: *it is a runtime error with a reason, reported by `--doctor`, never
//! emulated by a different service with different semantics*.  Both halves of that
//! rule are here.
//!
//! The error half is [`ServiceError`]: a service's name and a sentence saying what
//! the service still needs.  It is what every call into a service returns today,
//! and it is what `*Messages*` and the doctor report print.  There is no variant
//! for "did nothing and said nothing": a silent no-op is the one answer this
//! module refuses to have.
//!
//! The list half is [`Service`], which is every service of the platform model and tiers plus the
//! socket's peer-credential gate that the IPC assigns to this crate.  Each
//! value carries the reason it is missing, so the doctor can print the whole
//! inventory without a second table that could disagree with this one.
//!
//! # The two traits, and why there are only two
//!
//! [`Clipboard`] and [`Notifications`] are the two services M0-04 asks for, so
//! their shape is settled enough to write down: text in, text out; a summary and a
//! body.  The Linux implementations ([`LinuxClipboard`], [`LinuxNotifications`])
//! compile, are reachable from the host and refuse every call with
//! [`Service::Clipboard`]'s or [`Service::Notifications`]' reason.
//!
//! The other services are declared as [`Service`] values and no further: a trait
//! for URL-scheme registration fixes what a registration *is* (a `.desktop` file, a
//! portal call, an unregistration on quit), and inventing that before its task
//! exists is how an API becomes a guess.  What is honest today is that the service
//! is in the inventory and the inventory says what it needs.
//!
//! # What is never done to make a service appear to work
//!
//! Nothing is spawned and nothing is emulated.  `wl-copy` and `xclip` are programs,
//! `notify-send` is a second implementation of the notification protocol, and the
//! desktop portal is a different service with different semantics and a different
//! permission model; substituting one for the other is precisely what the platform model and tiers
//! forbids.  This crate therefore takes no GTK, D-Bus or portal dependency either:
//! a build dependency this milestone does not need is worse than a sentence that
//! says what is missing.

pub use anansi_platform::{Clipboard, Notifications, Service, ServiceError};

/// The Linux sentence for `service`, and the three questions built from it.
///
/// The portable [`Service`] enum and [`ServiceError`] live in `anansi-platform`;
/// the Linux words for each service live here, beside the implementations that
/// refuse with them.  This trait keeps the method names this crate has used since
/// M0-04 (`reason`, `refusal`, `availability`) on the shared enum, so a caller in
/// this crate writes `Service::Menus.reason()` without a free function.
pub trait LinuxServices {
    /// The sentence that says what this service still needs on Linux.
    fn reason(self) -> &'static str;

    /// The refusal a call into this service returns today.
    fn refusal(self) -> ServiceError;

    /// Whether this build can use the service, and, when it cannot, why.
    fn availability(self) -> Result<(), ServiceError>;
}

impl LinuxServices for Service {
    fn reason(self) -> &'static str {
        linux_reason(self)
    }

    fn refusal(self) -> ServiceError {
        ServiceError::new(self, linux_reason(self))
    }

    fn availability(self) -> Result<(), ServiceError> {
        match self {
            // M7-06's R-2: the listener reads `SO_PEERCRED` from every accepted
            // socket and hands the peer's uid, gid and pid over with the stream
            // (`transport.rs`), so this is the one service of the inventory this
            // build actually answers.
            Service::PeerCredentials => Ok(()),
            other => Err(other.refusal()),
        }
    }
}

/// Return the Linux sentence that says what `service` still needs.
///
/// Every arm is a sentence naming the missing thing -- a backend, a portal, a
/// toolkit, a syscall -- rather than saying "not supported", because the reader
/// of this string is either a user filing a report or the next person
/// implementing the service.  The day a backend lands, its arm is what changes.
#[must_use]
pub const fn linux_reason(service: Service) -> &'static str {
    match service {
        Service::Clipboard => CLIPBOARD_REASON,
        Service::Notifications => NOTIFICATIONS_REASON,
        Service::UrlScheme => URL_SCHEME_REASON,
        Service::SingleInstance => SINGLE_INSTANCE_REASON,
        Service::Ime => IME_REASON,
        Service::Menus => MENUS_REASON,
        Service::FileDialogs => FILE_DIALOGS_REASON,
        Service::Fonts => FONTS_REASON,
        Service::DarkMode => DARK_MODE_REASON,
        Service::PowerEvents => POWER_EVENTS_REASON,
        Service::SigningHooks => SIGNING_HOOKS_REASON,
        Service::PeerCredentials => PEER_CREDENTIALS_REASON,
    }
}

/// The Linux clipboard: declared, refusing, and honest about why.
///
/// A zero-sized value, because there is nothing to hold: no connection, no display,
/// no handle.  It is a real type with a real trait implementation and not a stub,
/// which is what makes the host's call site compilable and its degradation
/// testable before the backend exists.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct LinuxClipboard;

impl LinuxClipboard {
    /// The clipboard, which costs nothing to make.
    #[must_use]
    pub const fn new() -> Self {
        Self
    }
}

impl Clipboard for LinuxClipboard {
    fn text(&self) -> Result<String, ServiceError> {
        Err(Service::Clipboard.refusal())
    }

    fn set_text(&self, _text: &str) -> Result<(), ServiceError> {
        Err(Service::Clipboard.refusal())
    }
}

/// The Linux notification client: declared, refusing, and honest about why.
///
/// Zero-sized for the same reason [`LinuxClipboard`] is: a client that existed
/// would own a session-bus connection, and this build has no bus.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct LinuxNotifications;

impl LinuxNotifications {
    /// The notification client, which costs nothing to make.
    #[must_use]
    pub const fn new() -> Self {
        Self
    }
}

impl Notifications for LinuxNotifications {
    fn notify(&self, _summary: &str, _body: &str) -> Result<(), ServiceError> {
        Err(Service::Notifications.refusal())
    }
}

/// Why the clipboard refuses.
///
/// The reason names the missing *thing* (a Wayland or X11 clipboard client) and
/// says what was not used in its place, because the second half is the decision a
/// reader would otherwise assume was an oversight.
const CLIPBOARD_REASON: &str = concat!(
    "no clipboard backend is linked into this build: reading and writing the Linux ",
    "clipboard means a Wayland (wl_data_device) or X11 (selections) client, and that ",
    "client is part of this crate's platform completion task; wl-copy, xclip and the ",
    "desktop portal are not used in its place, because a different service with ",
    "different semantics is not a substitute (README.md, the platform model and tiers)"
);

/// Why notifications refuse.
const NOTIFICATIONS_REASON: &str = concat!(
    "no notification client is linked into this build: a notification on Linux is a ",
    "call to org.freedesktop.Notifications on the session bus, and that client is ",
    "part of this crate's platform completion task; notify-send is not spawned in its ",
    "place, because a program that formats the notification is a different service ",
    "with different semantics (README.md, the platform model and tiers)"
);

/// Why the URL scheme is not registered.
const URL_SCHEME_REASON: &str = concat!(
    "the anansi: URL scheme is not claimed: claiming one means shipping a .desktop ",
    "entry with MimeType=x-scheme-handler/anansi and telling the desktop about ",
    "it, and this build has neither the entry nor the chrome the entry would start; ",
    "both belong to the URL-scheme task"
);

/// Why a second copy of the browser is not refused.
const SINGLE_INSTANCE_REASON: &str = concat!(
    "there is no single-instance lock, so a second anansi starts a second ",
    "browser: the lock is a socket or a lock file taken before any window exists, ",
    "and it arrives with the single-instance task; a lock invented here would be ",
    "one that a crash leaves behind for the next run to trip over"
);

/// Why there is no input method.
const IME_REASON: &str = concat!(
    "no input method is attached: composing text needs a text-input v3 client inside ",
    "the chrome's event loop, and the chrome (GTK 4) arrives with M0-08; until then ",
    "non-Latin typing has no composition path, and the input router does not pretend ",
    "it has one"
);

/// Why there is no menu bar.
const MENUS_REASON: &str = concat!(
    "there is no menu: menus hang off the native chrome, which arrives with ",
    "M0-08, and the menu service itself follows it, so this build has no ",
    "window, no menu bar and nothing to attach a menu to"
);

/// Why no file dialog can be opened.
const FILE_DIALOGS_REASON: &str = concat!(
    "no file dialog can be opened: a dialog is either the desktop portal's ",
    "org.freedesktop.portal.FileChooser or a GTK dialog inside the chrome process, ",
    "and both arrive with the chrome that can host them (M0-08); nothing falls back ",
    "to a terminal prompt"
);

/// Why there is no font service.
const FONTS_REASON: &str = concat!(
    "no font enumeration and no fallback chain: both come from the chrome toolkit's ",
    "font map, and no toolkit is linked into this build; a list guessed by walking ",
    "the filesystem would be a different answer from the one the renderer uses"
);

/// Why the colour scheme preference is not read.
const DARK_MODE_REASON: &str = concat!(
    "the desktop's colour-scheme preference is not read: it comes from the settings ",
    "portal's org.freedesktop.appearance colour-scheme key, whose client arrives ",
    "with the portal services; guessing from GTK_THEME or from a wallpaper's ",
    "brightness answers a different question"
);

/// Why power events are not observed.
const POWER_EVENTS_REASON: &str = concat!(
    "sleep, resume and battery state are not observed: they arrive as logind's ",
    "PrepareForSleep signal and UPower's battery properties on the system bus, and ",
    "no bus connection exists in this build"
);

/// Why the signing hook has nothing behind it.
const SIGNING_HOOKS_REASON: &str = concat!(
    "there is nothing to sign yet: signing is packaging work (M8), where the hook ",
    "signs the release artefacts and verifies an update; this crate declares the hook ",
    "so that the packaging task finds one place to fill in"
);

/// What the peer-credential service does on Linux.
///
/// The one service of the inventory this crate answers: the listener reads
/// `SO_PEERCRED` from the accepted socket through tokio (no `unsafe` here, and no
/// libc dependency), so the peer's uid, gid and pid travel with the stream and the
/// protocol refuses a peer that is not the user the endpoint belongs to (M7-06,
/// R-2).  The sentence stays in this table so the doctor report has one line per
/// service and one table for all of them.
const PEER_CREDENTIALS_REASON: &str = concat!(
    "the peer-credential gate is in place on Linux: every accepted socket carries ",
    "the peer's uid, gid and pid from SO_PEERCRED, and the handshake refuses a peer ",
    "that is not the user the endpoint belongs to (README.md, the IPC)"
);
