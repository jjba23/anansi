// navigisto-platform-linux -- the Linux implementation of the platform services.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The platform services of README.org, Section 3.5, and this build's honest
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
//! The list half is [`Service`], which is every service of Section 3.5 plus the
//! socket's peer-credential gate that Section 5.3 assigns to this crate.  Each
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
//! permission model; substituting one for the other is precisely what Section 3.5
//! forbids.  This crate therefore takes no GTK, D-Bus or portal dependency either:
//! a build dependency this milestone does not need is worse than a sentence that
//! says what is missing.

use std::fmt;

use serde::{Serialize, Serializer};

/// Every service this crate is responsible for, and whether this build has it.
///
/// The first eleven are README.org, Section 3.5's list minus paths -- paths are
/// not a service that can be missing, because [`crate::paths`] implements them.
/// [`Service::PeerCredentials`] is the twelfth because Section 5.3 assigns the
/// socket's third gate to this crate, and a gate that is not in place is exactly
/// the kind of absence `--doctor` exists to report.
///
/// The variants are the inventory, not a menu of what could be added later: adding
/// one is adding a line to [`Service::ALL`] and a reason, which is the point of
/// keeping the reasons in one place.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Service {
    /// The system clipboard: text in and out of the user's other programs.
    Clipboard,
    /// Desktop notifications: telling the user something happened.
    Notifications,
    /// Handling `navigisto:` URLs from other programs.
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
    /// The syscall that proves which user is on the other end of the socket
    /// (README.org, Section 5.3).
    PeerCredentials,
}

impl Service {
    /// Every service, in the order the doctor report prints them.
    ///
    /// The order is the design's: the services the user meets first, then the ones
    /// that answer questions about the session, then the socket's gate.  A report
    /// that reordered itself between runs would be a report nobody could diff.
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

    /// The service's name in a report, an error and a JSON field: kebab-case, one
    /// word where it can be.
    ///
    /// This is the single source of the spelling: [`Service::serialize`] and
    /// [`Display`](fmt::Display) both write it, so a report, an error and a test
    /// cannot disagree about what a service is called.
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

    /// The sentence that says what this service still needs.
    ///
    /// Every service refuses today, so every arm is a sentence.  Each one names the
    /// thing that is missing -- a backend, a portal, a toolkit, a syscall -- rather
    /// than saying "not supported", because the reader of this string is either a
    /// user filing a report or the next person implementing the service, and both
    /// of them need to know what to install or write.
    ///
    /// The day a backend lands, its arm is what changes: the service returns
    /// [`Ok`] from [`Service::availability`] and the reason moves into the module
    /// documentation that explains why the emulation is still refused.
    #[must_use]
    pub const fn reason(self) -> &'static str {
        match self {
            Self::Clipboard => CLIPBOARD_REASON,
            Self::Notifications => NOTIFICATIONS_REASON,
            Self::UrlScheme => URL_SCHEME_REASON,
            Self::SingleInstance => SINGLE_INSTANCE_REASON,
            Self::Ime => IME_REASON,
            Self::Menus => MENUS_REASON,
            Self::FileDialogs => FILE_DIALOGS_REASON,
            Self::Fonts => FONTS_REASON,
            Self::DarkMode => DARK_MODE_REASON,
            Self::PowerEvents => POWER_EVENTS_REASON,
            Self::SigningHooks => SIGNING_HOOKS_REASON,
            Self::PeerCredentials => PEER_CREDENTIALS_REASON,
        }
    }

    /// The refusal a call into this service returns today.
    ///
    /// A service implementation answers with this rather than with a sentence of
    /// its own, so that the reason a caller sees and the reason the doctor reports
    /// are the same bytes.  A [`ServiceError`] is found by the caller in the
    /// `Result` of the call it made, and [`Service::availability`] is the way to ask
    /// before making it.
    #[must_use]
    pub const fn refusal(self) -> ServiceError {
        ServiceError {
            service: self,
            reason: self.reason(),
        }
    }

    /// Whether this build can use the service, and, when it cannot, why.
    ///
    /// Every arm is `Err` today, and that is the honest report rather than a
    /// placeholder: the clipboard has no backend, the notification client is not
    /// written, there is no chrome to hold a menu and no portal client to ask.
    /// The [`Ok`] arm exists because the doctor's question is "can this build use
    /// it", which has two possible answers, and a signature that could not say
    /// "yes" would have to be replaced the day the first backend lands.
    pub fn availability(self) -> Result<(), ServiceError> {
        Err(self.refusal())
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
/// The type is the whole of the platform contract's error side.  It carries a
/// `&'static str` reason because every reason in this build is a sentence compiled
/// into the crate: a service that formed its reason at run time would be a service
/// with a backend, and a backend would answer [`Ok`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ServiceError {
    /// The service that refused.
    pub service: Service,
    /// What the service still needs, in one sentence.
    pub reason: &'static str,
}

impl ServiceError {
    /// A refusal of `service`, in the words of [`Service::reason`].
    ///
    /// A service implementation writes `ServiceError::new(Service::Menus)` rather
    /// than a sentence of its own, because the doctor report and the caller's error
    /// must not be able to say different things about the same absence.
    #[must_use]
    pub const fn new(service: Service) -> Self {
        service.refusal()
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
/// The trait exists so that a caller asks for the clipboard and not for a Linux
/// clipboard: the host's chrome will call this, get [`Err`] from the only
/// implementation that exists today, and report the degradation (invariant 6,
/// "capabilities, not assumptions").  Two methods and no richer request type: the
/// clipboard's own promise is "text in, text out", and a structure for MIME types,
/// images or selections would be a promise this build cannot keep either.
pub trait Clipboard {
    /// The clipboard's current text.
    ///
    /// Fails with [`ServiceError`] when there is no clipboard to read, which is
    /// every call in this build: the error's reason says what a backend would be.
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
/// Like [`Clipboard`], the trait is the portable half and the Linux
/// implementation is the one that refuses today.  A notification is deliberately
/// two strings: a summary and a body are what the notification's promise is about,
/// and icons, urgency and actions belong to the backend that can honour them.
pub trait Notifications {
    /// Post a notification with a short `summary` and a longer `body`.
    ///
    /// Fails with [`ServiceError`] while there is no notification client, which is
    /// every call in this build.  Nothing is printed to a terminal in its place: a
    /// browser that logged a notification into its own stderr would be telling the
    /// user something in a place they are not looking.
    fn notify(&self, summary: &str, body: &str) -> Result<(), ServiceError>;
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
    "different semantics is not a substitute (README.org, Section 3.5)"
);

/// Why notifications refuse.
const NOTIFICATIONS_REASON: &str = concat!(
    "no notification client is linked into this build: a notification on Linux is a ",
    "call to org.freedesktop.Notifications on the session bus, and that client is ",
    "part of this crate's platform completion task; notify-send is not spawned in its ",
    "place, because a program that formats the notification is a different service ",
    "with different semantics (README.org, Section 3.5)"
);

/// Why the URL scheme is not registered.
const URL_SCHEME_REASON: &str = concat!(
    "the navigisto: URL scheme is not claimed: claiming one means shipping a .desktop ",
    "entry with MimeType=x-scheme-handler/navigisto and telling the desktop about ",
    "it, and this build has neither the entry nor the chrome the entry would start; ",
    "both belong to the URL-scheme task"
);

/// Why a second copy of the browser is not refused.
const SINGLE_INSTANCE_REASON: &str = concat!(
    "there is no single-instance lock, so a second navigisto starts a second ",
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

/// Why the socket's peer-credential gate is not in place.
const PEER_CREDENTIALS_REASON: &str = concat!(
    "the socket's third gate is not in place: reading the uid of the process on the ",
    "other end means SO_PEERCRED (or SCM_CREDENTIALS) on the connected socket, which ",
    "is a syscall reached through libc, and this crate has no unsafe code and no libc ",
    "dependency; the mode 0600 socket and the handshake token are what v0 has ",
    "(README.org, Section 5.3)"
);
