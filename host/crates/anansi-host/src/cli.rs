// anansi-host -- the platform side of anansi: window, views, input, IPC.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The command line: what `anansi-host` answers before it serves anything.
//!
//! Three questions a person asks of a browser, one index they may need to rebuild,
//! and one answer that has to be honest about what is missing (README.org,
//! Section 11, M0-09; M4-03):
//!
//! - `--version` says what this binary is: the smallest answer, and the one a
//!   bug report needs.
//! - `--engines` lists the engines this build can *actually* drive, with a
//!   sentence for each one it cannot.  It is not a list of engines anansi
//!   intends to support: an engine that is not installed is reported absent with
//!   what would have to be there, because a capability assumed rather than probed
//!   is the failure Section 3.6 names.
//! - `--doctor` asks the whole host: the platform tier, the resolved directories,
//!   every platform service with its reason, the view backends compiled in, the
//!   engines discovered, and the versions this build can report without guessing.
//! - `--rebuild-index FILE [--database PATH]` rebuilds the derived SQLite index
//!   from a canonical history file and prints how many nodes it wrote.  The index
//!   is derived from the core's trees, so this is the whole of losing it: delete
//!   the database, run this, and every search answers what it answered before
//!   (docs/core.org Section 4.5, rule 3).
//!
//! Everything but `--version` and `--rebuild-index` prints JSON, because a report
//! only a human can read is a report no test can assert, and the tests here assert
//! the shape of every one.  A rebuild prints one line with the count, because that
//! number is what a script checks and what a person reads to know the file was
//! understood.
//!
//! The report is *composed*, not restated: the platform half is
//! [`anansi_platform_linux::Doctor`] flattened into it, the backend half is
//! each backend's own capability set, and the engine half is the probe below.
//! A second copy of any of those answers is the drift this report exists to
//! prevent.

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use serde::Serialize;

use anansi_engine_chromium_cef::distribution::{
    self, Discovery, MINIMUM_VERSION, PINNED_CHROMIUM_VERSION, PINNED_VERSION,
};
use anansi_platform_linux::Doctor;
use anansi_view::{Capability, ViewBackend};

/// What a `anansi-host` invocation was asked to do.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Mode {
    /// Print the name and version, and exit.
    Version,
    /// Print the engines this build can drive, as JSON.
    Engines,
    /// Print the whole host report, as JSON.
    Doctor,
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
         file (README.org, Section 4.5; M4-03).\n",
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
        }
    }

    /// This entry with the version the discovered engine reports.
    #[must_use]
    pub fn with_version(mut self, version: Option<String>) -> Self {
        self.version = version;
        self
    }
}

/// The variable that names the CEF cache root, as `maak cef` and ADR-041 spell it.
pub const CEF_VARIABLE: &str = "ANANSI_CEF";

/// The variable `cef-dll-sys` reads for the same root.
pub const CEF_PATH_VARIABLE: &str = "CEF_PATH";

/// The CEF versions this build pins and accepts, and what the machine holds.
///
/// It is one section rather than fields on the engine entry because the pin, the
/// floor and the discovery are three different answers: the first two are facts
/// about this build, the third is a fact about the machine (M6-03).
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct CefReport {
    /// The CEF release the bindings pin, from `Cargo.lock`.
    pub pinned: String,
    /// The Chromium release that pin embeds.
    pub chromium: String,
    /// The oldest CEF release this adapter loads.
    pub minimum: String,
    /// The root that was probed, when one was found.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub root: Option<String>,
    /// What the root holds, when it holds a distribution.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub distribution: Option<CefDistribution>,
    /// Why no usable distribution was found, when that is the answer.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

/// One discovered CEF distribution, as the doctor reports it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct CefDistribution {
    /// The root the distribution was found under.
    pub path: String,
    /// The CEF version its header states, when the header could be read.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    /// The Chromium version that CEF release embeds.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub chromium: Option<String>,
    /// Whether the version is at or above the minimum this adapter speaks.
    pub supported: bool,
    /// Why it is not supported, or why its version is unknown.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

impl CefReport {
    /// Probe `root` and answer the pin, the floor and what the root holds.
    #[must_use]
    pub fn probe(root: Option<&Path>) -> Self {
        let pinned = PINNED_VERSION.to_owned();
        let chromium = PINNED_CHROMIUM_VERSION.to_owned();
        let minimum = MINIMUM_VERSION.to_owned();
        let Some(root) = root else {
            return Self {
                pinned,
                chromium,
                minimum,
                root: None,
                distribution: None,
                reason: Some(format!(
                    "no CEF distribution is named or in the standard cache: {CEF_VARIABLE} and \
                     {CEF_PATH_VARIABLE} are unset, and ~/.cache/anansi/cef does not exist \
                     (ADR-041)"
                )),
            };
        };
        let Some(distribution) = probe_root(root) else {
            return Self {
                pinned,
                chromium,
                minimum,
                root: Some(root.display().to_string()),
                distribution: None,
                reason: distribution::refusal(root),
            };
        };
        Self {
            pinned,
            chromium,
            minimum,
            root: Some(root.display().to_string()),
            distribution: Some(distribution),
            reason: None,
        }
    }

    /// The version a discovered engine reports, when one was read.
    #[must_use]
    pub fn discovered_version(&self) -> Option<String> {
        self.distribution
            .as_ref()
            .and_then(|distribution| distribution.version.clone())
    }

    /// Whether the discovered distribution is present and old enough to refuse.
    #[must_use]
    pub fn is_refused(&self) -> bool {
        self.distribution
            .as_ref()
            .is_some_and(|distribution| !distribution.supported)
    }

    /// The sentence a refusal uses, when the distribution is refused.
    #[must_use]
    pub fn refusal(&self) -> Option<String> {
        self.distribution
            .as_ref()
            .filter(|distribution| !distribution.supported)
            .and_then(|distribution| distribution.reason.clone())
    }
}

/// The CEF root the environment names, with no fallback.
///
/// The order is ADR-041's: `ANANSI_CEF` first, because it is this tree's name and
/// what every CEF task exports, and `CEF_PATH` second, because it is the name the
/// bindings' build script reads.  This is the root a *refusal* reads: a cache that
/// happens to exist is not proof that the library being loaded comes from it.
#[must_use]
pub fn named_cef_root(lookup: impl Fn(&str) -> Option<OsString>) -> Option<PathBuf> {
    lookup(CEF_VARIABLE)
        .filter(|value| !value.is_empty())
        .or_else(|| lookup(CEF_PATH_VARIABLE).filter(|value| !value.is_empty()))
        .map(PathBuf::from)
}

/// The CEF root this machine names, or the standard cache when it is there.
///
/// A report may look at the standard cache even when no root is named: it tells a
/// person what `maak cef-fetch` left behind.  The startup refusal asks
/// [`named_cef_root`] instead, because the loader does not promise to use that
/// cache.
#[must_use]
pub fn cef_root(lookup: impl Fn(&str) -> Option<OsString>) -> Option<PathBuf> {
    if let Some(named) = named_cef_root(&lookup) {
        return Some(named);
    }
    let standard = PathBuf::from(lookup("HOME")?).join(".cache/anansi/cef");
    standard.is_dir().then_some(standard)
}

/// What a root holds, as the doctor reports it.
#[must_use]
fn probe_root(root: &Path) -> Option<CefDistribution> {
    match distribution::discover(root) {
        Discovery::Versioned(found) => Some(CefDistribution {
            path: found.root.display().to_string(),
            version: Some(found.cef.to_string()),
            chromium: found.chromium.map(|version| version.to_string()),
            supported: found.is_supported(),
            reason: (!found.is_supported()).then(|| found.refusal()),
        }),
        Discovery::Unversioned { root, .. } => Some(CefDistribution {
            path: root.display().to_string(),
            version: None,
            chromium: None,
            supported: true,
            reason: Some(
                "the distribution has no include/cef_version.h, so its version cannot be read; \
                 it is loaded, because a missing header is not evidence of an old engine"
                    .to_owned(),
            ),
        }),
        Discovery::Absent => None,
    }
}

/// The reason to refuse a Chromium session before the library is loaded, if any.
///
/// This is the gate `main` asks before `bootstrap`: a versioned distribution older
/// than the floor is a sentence and a non-zero exit, not a browser that fails
/// inside the engine.  An absent root is not this function's refusal -- the
/// adapter's own sentence names that -- and an unversioned library is not refused
/// for its missing header.
#[must_use]
pub fn engine_refusal(lookup: impl Fn(&str) -> Option<OsString>) -> Option<String> {
    let root = named_cef_root(lookup)?;
    match distribution::discover(&root) {
        Discovery::Versioned(found) if !found.is_supported() => Some(found.refusal()),
        _ => None,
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
    /// The engines this build can drive, and why it cannot drive the others.
    pub engines: Vec<Availability>,
}

/// The engines anansi knows how to talk to, and what each needs to be there.
///
/// Data, not a branch: adding an engine is adding a row and a crate, which is what
/// README Section 3.2 means by "an engine is not a branch in the core".
pub const ENGINES: &[(&str, &str, &str)] = &[
    (
        "chromium",
        "ANANSI_CEF",
        "the CEF distribution is not installed or bundled: ANANSI_CEF names the cache \
         root the bindings find their pinned distribution in, and this build was compiled \
         without the adapter's cef-runtime feature (ADR-041)",
    ),
    (
        "webkit",
        "ANANSI_WEBKIT",
        "WebKitGTK is not linked into this build: the WebKit adapter is the supported \
         second engine of M9, and no WebKit library was found",
    ),
    (
        "servo",
        "ANANSI_SERVO",
        "Servo is not linked into this build: the experimental libservo adapter arrives \
         with M12 and is never a release gate",
    ),
];

/// Whether an engine's directory is actually there.
///
/// A path in the environment that does not exist is not a discovery: it is a
/// broken configuration, and the report says the engine is absent rather than
/// claiming it.
fn engine_present(variable: &str) -> bool {
    std::env::var_os(variable).is_some_and(|value| !value.is_empty() && Path::new(&value).exists())
}

/// The engines this build can drive, with the reason for each it cannot.
///
/// The mock engine is a test double and is deliberately not in this table: it would
/// open a page nothing renders, which is worse than an honest absence (README
/// Section 1.1).  It is reachable, by name and never by default, through
/// `ANANSI_ENGINE=mock`, which is what `maak demo` sets; `usage` says so, because a
/// capability a user cannot discover is one this project treats as absent.
#[must_use]
pub fn engines() -> Vec<Availability> {
    engines_with(&CefReport::probe(cef_root(environment).as_deref()))
}

/// The engines, with a CEF report the caller already probed.
///
/// The doctor and `--engines` both use this function, so the two reports cannot
/// disagree about whether an engine is available (M6-03).  The named roots are read
/// again because a report is a statement about this process's environment.
#[must_use]
pub fn engines_with(cef: &CefReport) -> Vec<Availability> {
    let named = std::env::var_os(CEF_VARIABLE).is_some_and(|value| !value.is_empty())
        || std::env::var_os(CEF_PATH_VARIABLE).is_some_and(|value| !value.is_empty());
    ENGINES
        .iter()
        .map(|(name, variable, reason)| {
            if *name == "chromium" {
                return chromium(named, cef, reason);
            }
            if engine_present(variable) {
                Availability::present(name)
            } else {
                Availability::absent(name, reason)
            }
        })
        .collect()
}

/// Chromium's answer, which is three questions and not one.
///
/// A directory in the environment is not an adapter: a build compiled without the
/// `cef-runtime` feature cannot drive Chromium however well configured it is, and
/// report it available would be the assumption invariant 6 forbids.  So the adapter
/// is asked first, then whether a root was named, and the distribution's version
/// last: an engine older than the floor is absent with the version it found, not a
/// browser that crashes on its first view.
fn chromium(named: bool, cef: &CefReport, reason: &str) -> Availability {
    // A version the header states is evidence, so it is answered before the
    // adapter's build: an old distribution is old in every build that can read it,
    // and `--doctor` must say so even when this one cannot drive it.
    if let Some(refusal) = cef.refusal() {
        return Availability::absent("chromium", &refusal).with_version(cef.discovered_version());
    }
    if let Some(why) = anansi_engine_chromium_cef::unavailable_reason() {
        // The adapter is out, but a distribution may still be there; naming its
        // version is what separates "this build cannot drive it" from "nothing is
        // installed" in a bug report.
        return Availability::absent("chromium", why).with_version(cef.discovered_version());
    }
    if !named {
        return Availability::absent("chromium", reason);
    }
    Availability::present("chromium").with_version(cef.discovered_version())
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
    vec![entry_for(&native), entry_for(&texture)]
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

/// The whole report for this process.
#[must_use]
pub fn report() -> Report {
    let cef = CefReport::probe(cef_root(environment).as_deref());
    let engines = engines_with(&cef);
    Report {
        host: Availability::present(&format!("{} {}", crate::NAME, crate::version())),
        platform: Doctor::from_env(),
        view_backends: view_backends(),
        cef,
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
