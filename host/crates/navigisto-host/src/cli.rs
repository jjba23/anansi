// navigisto-host -- the platform side of navigisto: window, views, input, IPC.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The command line: what `navigisto-host` answers before it serves anything.
//!
//! Three questions a person asks of a browser, and one answer that has to be
//! honest about what is missing (README.org, Section 11, M0-09):
//!
//! - `--version` says what this binary is: the smallest answer, and the one a
//!   bug report needs.
//! - `--engines` lists the engines this build can *actually* drive, with a
//!   sentence for each one it cannot.  It is not a list of engines navigisto
//!   intends to support: an engine that is not installed is reported absent with
//!   what would have to be there, because a capability assumed rather than probed
//!   is the failure Section 3.6 names.
//! - `--doctor` asks the whole host: the platform tier, the resolved directories,
//!   every platform service with its reason, the view backends compiled in, the
//!   engines discovered, and the versions this build can report without guessing.
//!
//! Everything but `--version` prints JSON, because a report only a human can read
//! is a report no test can assert, and the tests here assert the shape of every
//! one.
//!
//! The report is *composed*, not restated: the platform half is
//! [`navigisto_platform_linux::Doctor`] flattened into it, the backend half is
//! each backend's own capability set, and the engine half is the probe below.
//! A second copy of any of those answers is the drift this report exists to
//! prevent.

use std::path::Path;
use std::process::ExitCode;

use serde::Serialize;

use navigisto_platform_linux::Doctor;
use navigisto_view::{Capability, ViewBackend};

/// What a `navigisto-host` invocation was asked to do.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mode {
    /// Print the name and version, and exit.
    Version,
    /// Print the engines this build can drive, as JSON.
    Engines,
    /// Print the whole host report, as JSON.
    Doctor,
    /// Print the usage, and exit successfully.
    Help,
}

/// Why an invocation was not understood.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CliError {
    /// The argument that was not understood, as it was given.
    pub argument: String,
}

impl std::fmt::Display for CliError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            formatter,
            "{} is not an option this program knows; try --help",
            self.argument
        )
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
/// Returns [`CliError`] naming the first argument that is not one of [`OPTIONS`].
pub fn parse(arguments: &[String]) -> Result<Option<Mode>, CliError> {
    let mut mode = None;
    for argument in arguments {
        let requested = match argument.as_str() {
            "--version" => Mode::Version,
            "--engines" => Mode::Engines,
            "--doctor" => Mode::Doctor,
            "--help" | "-h" => Mode::Help,
            other => {
                return Err(CliError {
                    argument: other.to_owned(),
                });
            }
        };
        mode = Some(requested);
    }
    Ok(mode)
}

/// The usage text, built from [`OPTIONS`].
#[must_use]
pub fn usage() -> String {
    let mut text = format!("usage: {} [OPTION]\n\noptions:\n", crate::NAME);
    for (option, explanation) in OPTIONS {
        text.push_str(&format!("  {option:<10} {explanation}\n"));
    }
    text.push_str(&format!(
        "\nWith no option, {} starts: it serves the core over the IPC socket when\n\
         NAVIGISTO_IPC_SOCKET and NAVIGISTO_IPC_TOKEN are set, and otherwise prints\n\
         its name and version.\n\n\
         The engines above are the ones a user can browse with.  NAVIGISTO_ENGINE=mock\n\
         drives the scripted double instead -- a page nothing renders, which reports\n\
         everything -- so that `maak demo` can run the whole pipeline before an engine\n\
         adapter exists (M0-06).  It is never chosen for you.\n",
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
}

impl Availability {
    /// An entry for something this build can drive.
    #[must_use]
    pub fn present(name: &str) -> Self {
        Self {
            name: name.to_owned(),
            available: true,
            reason: None,
        }
    }

    /// An entry for something this build cannot drive, with the reason.
    #[must_use]
    pub fn absent(name: &str, reason: &str) -> Self {
        Self {
            name: name.to_owned(),
            available: false,
            reason: Some(reason.to_owned()),
        }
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
    /// The engines this build can drive, and why it cannot drive the others.
    pub engines: Vec<Availability>,
}

/// The engines navigisto knows how to talk to, and what each needs to be there.
///
/// Data, not a branch: adding an engine is adding a row and a crate, which is what
/// README Section 3.2 means by "an engine is not a branch in the core".
pub const ENGINES: &[(&str, &str, &str)] = &[
    (
        "chromium",
        "NAVIGISTO_CEF",
        "the CEF distribution is not installed or bundled: NAVIGISTO_CEF names the cache \
         root the bindings find their pinned distribution in, and this build was compiled \
         without the adapter's cef-runtime feature (ADR-041)",
    ),
    (
        "webkit",
        "NAVIGISTO_WEBKIT",
        "WebKitGTK is not linked into this build: the WebKit adapter is the supported \
         second engine of M9, and no WebKit library was found",
    ),
    (
        "servo",
        "NAVIGISTO_SERVO",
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
/// `NAVIGISTO_ENGINE=mock`, which is what `maak demo` sets; `usage` says so, because a
/// capability a user cannot discover is one this project treats as absent.
#[must_use]
pub fn engines() -> Vec<Availability> {
    ENGINES
        .iter()
        .map(|(name, variable, reason)| {
            if *name == "chromium" {
                return chromium(variable, reason);
            }
            if engine_present(variable) {
                Availability::present(name)
            } else {
                Availability::absent(name, reason)
            }
        })
        .collect()
}

/// Chromium's answer, which is two questions and not one.
///
/// A directory in the environment is not an adapter: a build compiled without the
/// `cef-runtime` feature cannot drive Chromium however well configured it is, and
/// report it available would be the assumption invariant 6 forbids.  So the adapter
/// is asked first, and the distribution second.
fn chromium(variable: &str, reason: &str) -> Availability {
    if let Some(why) = navigisto_engine_chromium_cef::unavailable_reason() {
        return Availability::absent("chromium", why);
    }
    if engine_present(variable) {
        Availability::present("chromium")
    } else {
        Availability::absent("chromium", reason)
    }
}

/// The view backends this build carries, each asked for its own capability set.
#[must_use]
pub fn view_backends() -> Vec<BackendEntry> {
    let native = navigisto_view_native::NativeBackend::new(navigisto_view::RecordingSurface::new());
    let texture =
        navigisto_view_texture::TextureBackend::new(navigisto_view::RecordingSurface::new());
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
    Report {
        host: Availability::present(&format!("{} {}", crate::NAME, crate::version())),
        platform: Doctor::from_env(),
        view_backends: view_backends(),
        engines: engines(),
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
/// a report nobody would put in a script.
pub fn run(mode: Mode) -> ExitCode {
    match mode {
        Mode::Version => println!("{} {}", crate::NAME, crate::version()),
        Mode::Engines => println!("{}", render(&engines())),
        Mode::Doctor => println!("{}", render(&report())),
        Mode::Help => print!("{}", usage()),
    }
    ExitCode::SUCCESS
}

/// A small helper so a caller can ask whether a capability is relied on.
///
/// The report prints the word, but code wants the question answered: only `Yes`
/// is a yes, because a negotiated capability is one the backend cannot answer on
/// its own (invariant 6).
#[must_use]
pub fn relies_on(
    capabilities: &navigisto_view::BackendCapabilities,
    capability: Capability,
) -> bool {
    capabilities.supports(capability)
}
