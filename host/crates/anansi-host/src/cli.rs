// anansi-host -- the platform side of anansi: window, views, input, IPC.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The command line: what `anansi-host` answers before it serves anything.
//!
//! Three questions a person asks of a browser, one index they may need to rebuild,
//! and one answer that has to be honest about what is missing (README.md,
//! The roadmap, M0-09; M4-03):
//!
//! - `--version` says what this binary is: the smallest answer, and the one a
//!   bug report needs.
//! - `--engines` lists the engines this build can *actually* drive, with a
//!   sentence for each one it cannot.  It is not a list of engines anansi
//!   intends to support: an engine that is not installed is reported absent with
//!   what would have to be there, because a capability assumed rather than probed
//!   is the failure the engine capability matrix names.
//! - `--doctor` asks the whole host: the platform tier, the resolved directories,
//!   every platform service with its reason, the view backends compiled in, the
//!   engines discovered, and the versions this build can report without guessing.
//! - `--capabilities` prints the engine capability matrix as this build
//!   answers it: one row per line, with evidence for a `yes` and a sentence for a
//!   `no` (M6-01).  `--engines` says whether Chromium can be driven here; this
//!   report says what the adapter declares once it is.
//! - `--rebuild-index FILE [--database PATH]` rebuilds the derived SQLite index
//!   from a canonical history file and prints how many nodes it wrote.  The index
//!   is derived from the core's trees, so this is the whole of losing it: delete
//!   the database, run this, and every search answers what it answered before
//!   (docs/core.md the trees, rule 3).
//!
//! Everything but `--version` and `--rebuild-index` prints JSON, because a report
//! only a human can read is a report no test can assert, and the tests here assert
//! the shape of every one.  A rebuild prints one line with the count, because that
//! number is what a script checks and what a person reads to know the file was
//! understood.
//!
//! The report is *composed*, not restated: the platform half is
//! [`anansi_platform::doctor::Doctor`] flattened into it, the backend half is
//! each backend's own capability set, and the engine half is the probe below.
//! A second copy of any of those answers is the drift this report exists to
//! prevent.

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use serde::Serialize;

use anansi_platform::doctor::Doctor;
use anansi_view::{Capability, ViewBackend};

use crate::cef::{CefReport, named_cef_root};
// The CEF policy lives in `crate::cef`; these names stay here because they were
// the report's public surface in v0.18.0 and the CLI was their only caller.
pub use crate::cef::{CEF_PATH_VARIABLE, CEF_VARIABLE, cef_root, engine_refusal};

/// What a `anansi-host` invocation was asked to do.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Mode {
    /// Print the name and version, and exit.
    Version,
    /// Print the engines this build can drive, as JSON.
    Engines,
    /// Print the whole host report, as JSON.
    Doctor,
    /// Print the engine capability matrix, as JSON.
    Capabilities,
    /// Rebuild the derived index from a canonical history file, and print how many
    /// nodes it wrote (M4-03).
    RebuildIndex {
        /// The s-expression to read: an
        /// `(anansi-history (version 1) (node ...))` form.
        file: PathBuf,
        /// The database to write, when `--database` named one.  `None` means the
        /// session's own index: `ANANSI_INDEX`, or `index.sqlite` in the runtime
        /// directory.
        database: Option<PathBuf>,
    },
    /// Print the usage, and exit successfully.
    Help,
}

/// Why an invocation was not understood.
///
/// Two variants because there are two different mistakes: an option this program
/// does not have, and an option whose own argument is missing or is (another flag).
/// A user who typed `--rebuild-index` needs to be told which one it was, and a
/// single "not an option" sentence for both would hide the file.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CliError {
    /// An argument that is not one of [`OPTIONS`].
    Unknown {
        /// The argument as it was given.
        argument: String,
    },
    /// An option whose argument is missing, or is another flag.
    Incomplete {
        /// The message to show, naming the option and what it needs.
        message: String,
    },
}

impl std::fmt::Display for CliError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Unknown { argument } => write!(
                formatter,
                "{argument} is not an option this program knows; try --help"
            ),
            Self::Incomplete { message } => formatter.write_str(message),
        }
    }
}

impl std::error::Error for CliError {}

/// The options this program accepts: one table, read by the parser and the usage.
///
/// A usage line written by hand beside a parser written by hand is two answers to
/// the same question, and they drift; this is one.
pub const OPTIONS: &[(&str, &str)] = &[
    ("--version", "print the name and version"),
    (
        "--engines",
        "print the engines this build can drive, as JSON",
    ),
    ("--doctor", "print the whole host report, as JSON"),
    (
        "--capabilities",
        "print the engine capability matrix, as JSON",
    ),
    (
        "--rebuild-index FILE",
        "rebuild the derived index from a canonical history file",
    ),
    (
        "--database PATH",
        "the database --rebuild-index writes, instead of the session's index",
    ),
    ("--help", "print this list"),
];

/// Parse the arguments (without the program name) into a [`Mode`].
///
/// No arguments is not a mode: it means "start", which the caller decides from
/// the environment.  An argument this build does not know is an error rather than
/// being ignored, because a browser that silently ignores `--doctr` is a browser
/// whose diagnostics cannot be trusted.
///
/// # Errors
///
/// [`CliError::Unknown`] naming the first argument that is not one of [`OPTIONS`],
/// or [`CliError::Incomplete`] when an option's own argument is missing or is
/// another flag -- `--rebuild-index --database x` named no file.
pub fn parse(arguments: &[String]) -> Result<Option<Mode>, CliError> {
    let mut rest = arguments.iter();
    let mut mode = None;
    while let Some(argument) = rest.next() {
        let requested = match argument.as_str() {
            "--version" => Mode::Version,
            "--engines" => Mode::Engines,
            "--doctor" => Mode::Doctor,
            "--capabilities" => Mode::Capabilities,
            "--help" | "-h" => Mode::Help,
            "--rebuild-index" => return rebuild_index(&mut rest).map(Some),
            other => {
                return Err(CliError::Unknown {
                    argument: other.to_owned(),
                });
            }
        };
        mode = Some(requested);
    }
    Ok(mode)
}

/// Parse `--rebuild-index FILE [--database PATH]`, the file already consumed.
///
/// The file is required and the database is not: a rebuild with no `--database`
/// writes the index the session would use, which is the case a person who deleted
/// their database is in.  A following argument that begins with `-` is the next
/// flag and not a path, because a file whose name starts with a dash is a
/// `./-file` away and a missing path is the mistake worth naming.
fn rebuild_index(rest: &mut std::slice::Iter<'_, String>) -> Result<Mode, CliError> {
    let file = rest.next().ok_or_else(|| CliError::Incomplete {
        message: "--rebuild-index needs the history file to read".to_owned(),
    })?;
    if file.starts_with('-') {
        return Err(CliError::Incomplete {
            message: format!("--rebuild-index needs a file, and {file} is another flag"),
        });
    }
    let mut database = None;
    while let Some(argument) = rest.next() {
        match argument.as_str() {
            "--database" => {
                let path = rest.next().ok_or_else(|| CliError::Incomplete {
                    message: "--database needs the path to write".to_owned(),
                })?;
                if path.starts_with('-') {
                    return Err(CliError::Incomplete {
                        message: format!("--database needs a path, and {path} is another flag"),
                    });
                }
                database = Some(PathBuf::from(path));
            }
            other => {
                return Err(CliError::Unknown {
                    argument: other.to_owned(),
                });
            }
        }
    }
    Ok(Mode::RebuildIndex {
        file: PathBuf::from(file),
        database,
    })
}

/// The usage text, built from [`OPTIONS`].
#[must_use]
pub fn usage() -> String {
    let mut text = format!("usage: {} [OPTION]\n\noptions:\n", crate::NAME);
    for (option, explanation) in OPTIONS {
        text.push_str(&format!("  {option:<22} {explanation}\n"));
    }
    text.push_str(&format!(
        "  {:<22} {}\n",
        "--rebuild-index FILE [--database PATH]", "rebuild, then exit 0 printing the node count"
    ));
    text.push_str(&format!(
        "\nWith no option, {} starts: it serves the core over the IPC socket when\n\
         ANANSI_IPC_SOCKET and ANANSI_IPC_TOKEN are set, and otherwise prints\n\
         its name and version.\n\n\
         The engines above are the ones a user can browse with.  ANANSI_ENGINE=mock\n\
         drives the scripted double instead -- a page nothing renders, which reports\n\
         everything -- so that `maak demo` can run the whole pipeline before an engine\n\
         adapter exists (M0-06).  It is never chosen for you.\n\n\
         --rebuild-index reads an (anansi-history (version 1) (node ...)) file and\n\
         writes the session's derived SQLite index from it.  The index is derived, so\n\
         this is how a deleted one comes back; nothing else in the host reads a history\n\
         file (README.md, the trees; M4-03).\n",
        crate::NAME
    ));
    text
}

/// Something this build can or cannot drive, with the reason when it cannot.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Availability {
    /// The engine's name, as the user sees it.
    pub name: String,
    /// Whether this build can drive it.
    pub available: bool,
    /// Why not, when it cannot; left out when it can.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    /// The version the discovered engine reports, when one could be read.
    ///
    /// It is the distribution's own header, not the pin: a report that answered
    /// the pin for every engine would be a report of what this tree wants rather
    /// than of what the machine has (M6-03).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    /// Whether this engine is an *experimental* one (M12, ADR-082).
    ///
    /// Only Servo is: the embedding API is young, several capabilities are named
    /// refusals and it is never a release gate.  The flag is left out of the JSON
    /// for the engines that are not experimental, so an existing report of
    /// Chromium or WebKit reads exactly as it did.
    #[serde(skip_serializing_if = "is_false")]
    pub experimental: bool,
}

/// Serde's `skip_serializing_if` helper: false is not written out.
fn is_false(value: &bool) -> bool {
    !*value
}

impl Availability {
    /// An entry for something this build can drive.
    #[must_use]
    pub fn present(name: &str) -> Self {
        Self {
            name: name.to_owned(),
            available: true,
            reason: None,
            version: None,
            experimental: false,
        }
    }

    /// An entry for something this build cannot drive, with the reason.
    #[must_use]
    pub fn absent(name: &str, reason: &str) -> Self {
        Self {
            name: name.to_owned(),
            available: false,
            reason: Some(reason.to_owned()),
            version: None,
            experimental: false,
        }
    }

    /// This entry with the version the discovered engine reports.
    #[must_use]
    pub fn with_version(mut self, version: Option<String>) -> Self {
        self.version = version;
        self
    }

    /// This entry marked as an experimental engine (M12, ADR-082).
    #[must_use]
    pub fn with_experimental(mut self) -> Self {
        self.experimental = true;
        self
    }
}

/// One view backend, with the capability report it gives for itself.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct BackendEntry {
    /// The backend's name.
    pub name: String,
    /// Every capability, as the backend answers it.
    pub capabilities: Vec<CapabilityEntry>,
}

/// One capability of one backend.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct CapabilityEntry {
    /// The capability's name.
    pub capability: String,
    /// The one word the backend answers: `yes`, `negotiated` or `no`.
    pub support: String,
    /// The sentence behind it, when there is one.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

/// The whole `--capabilities` report.
///
/// The rows are the table in the engine capability matrix of `docs/architecture.md`, and each adapter
/// in this tree answers its column: Chromium, WebKit and the experimental Servo.
/// An engine with no adapter would be listed without rows: a table of what an absent
/// adapter might do would be a projection, not a capability (invariant 6).
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct CapabilitiesReport {
    /// Where the row names come from.
    pub source: &'static str,
    /// How to read a row beside `available`: a declaration is not a running engine.
    pub note: &'static str,
    /// One entry per engine this build knows, in [`ENGINES`]'s order.
    pub engines: Vec<CapabilitiesEngine>,
}

/// One engine in the `--capabilities` report.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct CapabilitiesEngine {
    /// The engine's name, as `--engines` spells it.
    pub engine: String,
    /// Whether this build can drive it, from the same probe `--engines` uses.
    pub available: bool,
    /// Why it cannot, when it cannot.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    /// Every the engine capability matrix, when an adapter in this build answers them.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rows: Option<Vec<Section36Entry>>,
}

/// One the engine capability matrix 's answer.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Section36Entry {
    /// The row's kebab-case name, stable across reports.
    pub capability: String,
    /// The row's wording in the table.
    pub row: String,
    /// The one word the adapter answers: `yes`, `negotiated` or `no`.
    pub support: String,
    /// The sentence behind a `no` or a `negotiated`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    /// The test, probe or absent path behind the answer.
    pub evidence: String,
}

/// The whole `--doctor` report.
///
/// The platform half is the platform crate's own [`Doctor`], flattened rather
/// than copied: it owns the directories, the services and their reasons.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Report {
    /// This host: its name and the version it was built as.
    pub host: Availability,
    /// The platform tier, directories, services and versions.
    #[serde(flatten)]
    pub platform: Doctor,
    /// The view backends compiled into this build.
    pub view_backends: Vec<BackendEntry>,
    /// The CEF versions this build pins and the machine holds (M6-03).
    pub cef: CefReport,
    /// The WebKitGTK adapter this build carries and the library version it links (M9).
    pub webkit: WebKitReport,
    /// The experimental Servo adapter this build carries and the libservo pin (M12).
    pub servo: ServoReport,
    /// The engines this build can drive, and why it cannot drive the others.
    pub engines: Vec<Availability>,
}

/// What this build knows about the WebKitGTK adapter and the library it links.
///
/// Unlike CEF, WebKitGTK is a system library rather than a pinned download, so the
/// only question is whether the adapter was compiled in and which version of the
/// shared library answers `webkit_get_*_version()` (ADR-064).
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct WebKitReport {
    /// Whether the adapter is compiled into this build (`webkit-runtime`).
    pub adapter: bool,
    /// The WebKitGTK version the linked library reports, when this build links it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    /// Why this build cannot drive WebKit, when the adapter is not compiled in.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

/// What this build knows about the experimental Servo adapter (M12, ADR-082).
///
/// `libservo` has no version call of its own, so `version` is the pin the adapter is
/// compiled against rather than a probe of the machine.  `experimental` is always
/// true: the report says what the engine is, not only what it can do.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct ServoReport {
    /// Whether the adapter is compiled into this build (`servo-runtime`).
    pub adapter: bool,
    /// Whether this engine is experimental: always true, and never a release gate.
    pub experimental: bool,
    /// The `libservo` version this build is pinned to, when the adapter is compiled in.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    /// Why this build cannot drive Servo, when the adapter is not compiled in.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

/// The engines anansi knows how to talk to, and why this build cannot drive each.
///
/// Data, not a branch: adding an engine is adding a row and a crate, which is what
/// README.md, the processes, means by "an engine is not a branch in the core".  Chromium,
/// WebKit and the experimental Servo each answer from their own adapter and build
/// feature; a directory is not an engine (invariant 6).
pub const ENGINES: &[(&str, &str)] = &[
    (
        "chromium",
        "the CEF distribution is not installed or bundled: ANANSI_CEF names the cache \
         root the bindings find their pinned distribution in, and this build was compiled \
         without the adapter's cef-runtime feature (ADR-041)",
    ),
    (
        "webkit",
        "the WebKit adapter is not compiled into this build: WebKitGTK 6.0 is a system \
         library and the adapter needs the webkit-runtime feature plus the webkitgtk-6.0 \
         development files on pkg-config's path (ADR-064)",
    ),
    (
        "servo",
        "the experimental Servo adapter is not compiled into this build: it needs the \
         servo-runtime feature, which links libservo 0.9 (ADR-082)",
    ),
];

/// The engines this build can drive, with the reason for each it cannot.
///
/// The mock engine is a test double and is deliberately not in this table: it would
/// open a page nothing renders, which is worse than an honest absence (README
/// the engine portfolio).  It is reachable, by name and never by default, through
/// `ANANSI_ENGINE=mock`, which is what `maak demo` sets; `usage` says so, because a
/// capability a user cannot discover is one this project treats as absent.
#[must_use]
pub fn engines() -> Vec<Availability> {
    let named = named_cef_root(environment).is_some();
    engines_with(&CefReport::probe(cef_root(environment).as_deref(), named))
}

/// The engines, with a CEF report the caller already probed.
///
/// The doctor and `--engines` both use this function, so the two reports cannot
/// disagree about whether an engine is available (M6-03).  It reads nothing: the
/// report carries the named flag and the distribution, so the answer is a function
/// of its argument and a test can compose one without touching the environment.
#[must_use]
pub fn engines_with(cef: &CefReport) -> Vec<Availability> {
    ENGINES
        .iter()
        .map(|(name, reason)| match *name {
            "chromium" => chromium(cef, reason),
            "webkit" => webkit(reason),
            "servo" => servo(reason),
            // No adapter, no engine.  The old probe only asked whether the variable
            // named an existing directory, which made a folder a WebKit or a Servo.
            _ => Availability::absent(name, reason),
        })
        .collect()
}

/// Chromium's answer, which is three questions and not one.
///
/// A directory in the environment is not an adapter: a build compiled without the
/// `cef-runtime` feature cannot drive Chromium however well configured it is.  So
/// the named root is asked first, then the adapter, and the distribution's version
/// is attached to whichever answer is given: an engine older than the floor is
/// absent with the version it found, not a browser that crashes on its first view.
/// The standard cache is a discovery, never proof of what the loader will open.
fn chromium(cef: &CefReport, reason: &str) -> Availability {
    if cef.named {
        if let Some(refusal) = cef.refusal() {
            return Availability::absent("chromium", &refusal)
                .with_version(cef.discovered_version());
        }
        if cef.distribution.is_none() {
            // A named root that holds nothing is the configuration's fault, and
            // that sentence is more useful than "the adapter is missing".
            let why = cef.reason.as_deref().unwrap_or(reason);
            return Availability::absent("chromium", why);
        }
    }
    if let Some(why) = anansi_engine_chromium_cef::unavailable_reason() {
        // The adapter is out, but a distribution may still be there; naming its
        // version is what separates "this build cannot drive it" from "nothing is
        // installed" in a bug report.
        return Availability::absent("chromium", why).with_version(cef.discovered_version());
    }
    if !cef.named {
        // A cache in ~/.cache is not the library the loader opens.
        return Availability::absent("chromium", reason).with_version(cef.discovered_version());
    }
    Availability::present("chromium").with_version(cef.discovered_version())
}

/// WebKit's answer.
///
/// Unlike CEF, WebKitGTK is a system library the adapter links against rather than a
/// pinned distribution fetched into a cache, so the question is the build's: a build
/// compiled with `webkit-runtime` carries the adapter and answers available, and one
/// without it says what the feature is and where the development files belong
/// (ADR-064).
fn webkit(reason: &str) -> Availability {
    if let Some(why) = anansi_engine_webkit::unavailable_reason() {
        return Availability::absent("webkit", why).with_version(anansi_engine_webkit::version());
    }
    if cfg!(feature = "webkit-runtime") {
        Availability::present("webkit").with_version(anansi_engine_webkit::version())
    } else {
        Availability::absent("webkit", reason)
    }
}

/// Servo's answer, marked experimental (M12, ADR-082).
///
/// `libservo` is a pinned library rather than a system service like WebKitGTK or a
/// fetched distribution like CEF, so the question is the build's: a build compiled
/// with `servo-runtime` carries the adapter and answers available with the pinned
/// version, and one without says what the feature is.  Either way the answer is
/// marked `experimental`: Servo is never a release gate and its report says so.
fn servo(reason: &str) -> Availability {
    if let Some(why) = anansi_engine_servo::unavailable_reason() {
        return Availability::absent("servo", why)
            .with_version(anansi_engine_servo::version())
            .with_experimental();
    }
    if cfg!(feature = "servo-runtime") {
        Availability::present("servo")
            .with_version(anansi_engine_servo::version())
            .with_experimental()
    } else {
        Availability::absent("servo", reason).with_experimental()
    }
}

/// The process's environment, as the report reads it.
fn environment(name: &str) -> Option<OsString> {
    std::env::var_os(name)
}

/// The view backends this build carries, each asked for its own capability set.
#[must_use]
pub fn view_backends() -> Vec<BackendEntry> {
    let native = anansi_view_native::NativeBackend::new(anansi_view::RecordingSurface::new());
    let texture = anansi_view_texture::TextureBackend::new(anansi_view::RecordingSurface::new());
    // The serialised-screen backend is reported even on a machine with a display: a
    // report that hid a compiled-in path would make `--doctor` a list of the paths this
    // build happens to prefer, which is not the question it answers.
    let frame = anansi_view_frame::FrameBackend::new(anansi_view::RecordingSurface::new());
    vec![entry_for(&native), entry_for(&texture), entry_for(&frame)]
}

/// One backend's entry, built from the backend itself rather than from a list.
///
/// It takes the trait object, not a concrete backend: the report asks every
/// backend the same question, or it is a report about two special cases.
fn entry_for(backend: &dyn ViewBackend) -> BackendEntry {
    let capabilities = backend.capabilities();
    BackendEntry {
        name: backend.name().to_owned(),
        capabilities: Capability::ALL
            .into_iter()
            .map(|capability| {
                let support = capabilities.support(capability);
                CapabilityEntry {
                    capability: capability.name().to_owned(),
                    support: support.state().to_owned(),
                    reason: support.reason().map(str::to_owned),
                }
            })
            .collect(),
    }
}

/// the engine capability matrix, as this build answers it.
///
/// Chromium's, WebKit's and Servo's rows come from each adapter's own audit, not
/// from a copy here; the availability column comes from [`engines`], so this report
/// and `--engines` cannot disagree about whether the engine can run.  Servo's answer
/// is the experimental one (ADR-082) and is marked so.
#[must_use]
pub fn capabilities() -> CapabilitiesReport {
    let chromium_rows: Vec<Section36Entry> = anansi_engine_chromium_cef::capabilities::section36()
        .into_iter()
        .map(|answer| Section36Entry {
            capability: answer.row.name().to_owned(),
            row: answer.row.table().to_owned(),
            support: answer.support.state().to_owned(),
            reason: answer.support.reason().map(str::to_owned),
            evidence: answer.evidence.to_owned(),
        })
        .collect();
    let webkit_rows: Vec<Section36Entry> = anansi_engine_webkit::capabilities::section36()
        .into_iter()
        .map(|answer| Section36Entry {
            capability: answer.row.name().to_owned(),
            row: answer.row.table().to_owned(),
            support: answer.support.state().to_owned(),
            reason: answer.support.reason().map(str::to_owned),
            evidence: answer.evidence.to_owned(),
        })
        .collect();
    let servo_rows: Vec<Section36Entry> = anansi_engine_servo::capabilities::section36()
        .into_iter()
        .map(|answer| Section36Entry {
            capability: answer.row.name().to_owned(),
            row: answer.row.table().to_owned(),
            support: answer.support.state().to_owned(),
            reason: answer.support.reason().map(str::to_owned),
            evidence: answer.evidence.to_owned(),
        })
        .collect();
    CapabilitiesReport {
        source: "docs/architecture.md#3.6",
        note: "rows are the adapter's declarations; available says whether this build can drive the engine",
        engines: engines()
            .into_iter()
            .map(|engine| {
                let rows = match engine.name.as_str() {
                    "chromium" => Some(chromium_rows.clone()),
                    "webkit" => Some(webkit_rows.clone()),
                    "servo" => Some(servo_rows.clone()),
                    _ => None,
                };
                CapabilitiesEngine {
                    engine: engine.name,
                    available: engine.available,
                    reason: engine.reason,
                    rows,
                }
            })
            .collect(),
    }
}

/// The whole report for this process.
#[must_use]
pub fn report() -> Report {
    let named = named_cef_root(environment).is_some();
    let cef = CefReport::probe(cef_root(environment).as_deref(), named);
    let engines = engines_with(&cef);
    Report {
        host: Availability::present(&format!("{} {}", crate::NAME, crate::version())),
        platform: Doctor::for_platform(&crate::platform::platform()),
        view_backends: view_backends(),
        cef,
        webkit: WebKitReport {
            adapter: anansi_engine_webkit::unavailable_reason().is_none(),
            version: anansi_engine_webkit::version(),
            reason: anansi_engine_webkit::unavailable_reason().map(str::to_owned),
        },
        servo: ServoReport {
            adapter: anansi_engine_servo::unavailable_reason().is_none(),
            experimental: true,
            version: anansi_engine_servo::version(),
            reason: anansi_engine_servo::unavailable_reason().map(str::to_owned),
        },
        engines,
    }
}

/// Render a report as the pretty JSON the printing modes write.
#[must_use]
pub fn render<T: Serialize>(value: &T) -> String {
    serde_json::to_string_pretty(value).expect("the report is plain data")
}

/// Run one of the printing modes and give the process its exit code.
///
/// Each is a question with an answer, so each exits 0: a report that could fail is
/// a report nobody would put in a script.  A rebuild is the one mode that can fail,
/// and it says so with the store's own sentence and a non-zero code -- a script that
/// indexed nothing must not read as success.
pub fn run(mode: Mode) -> ExitCode {
    match mode {
        Mode::Version => println!("{} {}", crate::NAME, crate::version()),
        Mode::Engines => println!("{}", render(&engines())),
        Mode::Doctor => println!("{}", render(&report())),
        Mode::Capabilities => println!("{}", render(&capabilities())),
        Mode::Help => print!("{}", usage()),
        Mode::RebuildIndex { file, database } => return rebuild(&file, database.as_deref()),
    }
    ExitCode::SUCCESS
}

/// Rebuild the index and print how many nodes it now holds.
///
/// The database is the one `--database` named, or the session's own -- which is the
/// same resolution the running host uses, so a rebuild with no `--database` fills
/// the index the next session reads.  The one line this prints is the count, because
/// that is the number a script checks and what tells a person the file was
/// understood.
fn rebuild(file: &Path, database: Option<&Path>) -> ExitCode {
    let database = database.map_or_else(crate::store::default_path, Path::to_path_buf);
    match crate::store::rebuild(&database, file) {
        Ok(nodes) => {
            println!(
                "indexed {nodes} nodes from {} into {}",
                file.display(),
                database.display()
            );
            ExitCode::SUCCESS
        }
        Err(error) => {
            eprintln!("{}: the index was not rebuilt: {error}", crate::NAME);
            ExitCode::FAILURE
        }
    }
}

/// A small helper so a caller can ask whether a capability is relied on.
///
/// The report prints the word, but code wants the question answered: only `Yes`
/// is a yes, because a negotiated capability is one the backend cannot answer on
/// its own (invariant 6).
#[must_use]
pub fn relies_on(capabilities: &anansi_view::BackendCapabilities, capability: Capability) -> bool {
    capabilities.supports(capability)
}

#[cfg(test)]
mod tests {
    //! The parser as a value: what each shape of command line decodes to, and what a
    //! mistaken one is told.  The end-to-end half -- that the binary exits 0, prints
    //! its count and answers the same search after a rebuild -- lives beside the store,
    //! where it can open the index the rebuild wrote (M4-03).

    use std::path::PathBuf;

    use super::{CliError, Mode, parse};

    /// Parse a command line built from string literals.
    fn parse_of(arguments: &[&str]) -> Result<Option<Mode>, CliError> {
        parse(
            &arguments
                .iter()
                .map(|value| (*value).to_string())
                .collect::<Vec<_>>(),
        )
    }

    #[test]
    fn the_printing_modes_parse_as_they_did() {
        assert_eq!(parse_of(&["--version"]), Ok(Some(Mode::Version)));
        assert_eq!(parse_of(&["--engines"]), Ok(Some(Mode::Engines)));
        assert_eq!(parse_of(&["--doctor"]), Ok(Some(Mode::Doctor)));
        assert_eq!(parse_of(&["--capabilities"]), Ok(Some(Mode::Capabilities)));
        assert_eq!(parse_of(&["--help"]), Ok(Some(Mode::Help)));
        assert_eq!(parse_of(&[]), Ok(None), "no argument means serve");
    }

    #[test]
    fn a_rebuild_names_a_file_and_may_name_a_database() {
        assert_eq!(
            parse_of(&["--rebuild-index", "history.sexp"]),
            Ok(Some(Mode::RebuildIndex {
                file: PathBuf::from("history.sexp"),
                database: None,
            }))
        );
        assert_eq!(
            parse_of(&[
                "--rebuild-index",
                "history.sexp",
                "--database",
                "index.sqlite"
            ]),
            Ok(Some(Mode::RebuildIndex {
                file: PathBuf::from("history.sexp"),
                database: Some(PathBuf::from("index.sqlite")),
            }))
        );
    }

    #[test]
    fn a_rebuild_without_its_file_says_which_option_needs_one() {
        for (arguments, needle) in [
            (
                &["--rebuild-index"][..],
                "--rebuild-index needs the history file",
            ),
            (
                &["--rebuild-index", "--database", "index.sqlite"][..],
                "is another flag",
            ),
            (
                &["--rebuild-index", "history.sexp", "--database"][..],
                "--database needs the path",
            ),
            (
                &["--rebuild-index", "history.sexp", "--database", "--help"][..],
                "is another flag",
            ),
            (
                &["--rebuild-index", "history.sexp", "--force"][..],
                "not an option this program knows",
            ),
        ] {
            let error = parse_of(arguments).expect_err("this command line is not a mode");
            assert!(
                error.to_string().contains(needle),
                "{arguments:?} must be refused with {needle:?}: {error}"
            );
        }
    }

    #[test]
    fn the_usage_mentions_every_option_including_the_rebuild() {
        let text = super::usage();
        for (option, explanation) in super::OPTIONS {
            assert!(text.contains(option), "--help does not mention {option}");
            assert!(
                text.contains(explanation),
                "--help does not explain {option}"
            );
        }
        assert!(
            text.contains("--rebuild-index FILE"),
            "the usage shows how a rebuild is spelled:\n{text}"
        );
    }
}
