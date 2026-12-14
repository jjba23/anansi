// anansi-platform-linux -- the Linux implementation of the platform services.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The `--doctor` report: what this build is, where it keeps its files, and what
//! it cannot do (README.org, Sections 3.5 and 11; task M0-04, printed by M0-09).
//!
//! A platform that cannot do something has to be able to *say so* before a user
//! discovers it by trying.  Section 3.5 puts the sentence in one place: "a missing
//! service is a runtime error with a reason, reported by `--doctor`, never emulated
//! by a different service".  This module is the report that sentence names.
//!
//! Three things go in it, in the order a user reads them:
//!
//! 1. *The platform*: the name and the tier of README.org, Section 3.5's table, so
//!    that a bug report from a terminal says which tier it came from.
//! 2. *The paths*: the four directories [`crate::paths`] resolved, plus the socket,
//!    because "where did it put my history?" is the first question a report of a
//!    missing file asks.
//! 3. *The services and the versions*: every service of [`Service::ALL`] with this
//!    build's answer, and the versions this crate can state without guessing.
//!
//! The report *derives* rather than decides: the services are asked for their own
//! availability and the reasons printed are the strings they returned, so the
//! report cannot say something the code does not do.  A report built from a second
//! table would be a second truth about the same absence, and the interesting
//! failures in a project like this are exactly the ones where two truths drift.
//!
//! # Paths that do not resolve are part of the report, not a failure of it
//!
//! A process with no `HOME` and no `XDG_*` variables is a real case (a service
//! unit, an `ssh`-into-a-container shell, a `sudo` that scrubbed the environment),
//! and it is the case where a diagnostic is worth the most.  So
//! [`Doctor::from_resolution`] folds the [`PathError`] into the report instead of
//! returning it: `--doctor` prints the reason the directories could not be
//! resolved, and every other section of the report is printed all the same.
//!
//! # Serialising
//!
//! The report is [`Serialize`] because the CLI prints it as JSON: M0-09's
//! `--doctor` is a machine-readable report first and a human one second, and a CLI
//! that rebuilt the JSON by hand would be a copy of this file that nobody
//! recompiles.  Paths are serialised as [`String`] through [`Path::display`], which
//! is lossy for a name that is not UTF-8; the [`Paths`] a caller holds keeps the
//! real `PathBuf`.  A report is for reading, and a report that refused to print
//! because one directory name had a byte JSON cannot carry would be a diagnostic
//! that fails exactly when something is already odd.
//!
//! [`Path::display`]: std::path::Path::display

use std::fmt;

use serde::Serialize;

use crate::paths::{PathError, Paths, PathsExt};
use crate::services::{LinuxServices, Service, ServiceError};
use crate::{NAME, PLATFORM, TIER, version};

/// The platform this build is: the tier, and its name.
///
/// The pair is the row of README.org, Section 3.5's tier table that a bug report
/// has to start with.  There is no session type here (Wayland or X11) on purpose:
/// which display protocol this session speaks is a question the clipboard and the
/// IME backends answer, and guessing it from `WAYLAND_DISPLAY` in a report would be
/// a guess wearing a report's clothes.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
pub struct Platform {
    /// The tier number from README.org, Section 3.5.  Linux is tier 1.
    pub tier: u8,
    /// The platform's name: `linux`.
    pub name: &'static str,
}

impl Platform {
    /// The platform this crate is.
    #[must_use]
    pub const fn linux() -> Self {
        Self {
            tier: TIER,
            name: PLATFORM,
        }
    }
}

/// The four directories, as a report prints them.
///
/// Strings, not paths, because this is what JSON can carry and what a person reads.
/// The socket is included although it is derived from the runtime directory: the
/// one thing a "the browser will not start" report needs to be actionable is the
/// path that could not be bound.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct ReportedPaths {
    /// The configuration directory.
    pub config: String,
    /// The data directory: trees, session, downloads.
    pub data: String,
    /// The cache directory.
    pub cache: String,
    /// The runtime directory: the socket and this run's state.
    pub runtime: String,
    /// The IPC socket inside the runtime directory.
    pub socket: String,
}

impl From<&Paths> for ReportedPaths {
    fn from(paths: &Paths) -> Self {
        Self {
            config: paths.config().display().to_string(),
            data: paths.data().display().to_string(),
            cache: paths.cache().display().to_string(),
            runtime: paths.runtime().display().to_string(),
            socket: paths.socket().display().to_string(),
        }
    }
}

/// Where the process's files would go, or why that could not be decided.
///
/// The two cases are one type because a report has to print one of them and there
/// is no third possibility: either the environment names four directories or it
/// does not, and "not" is an answer the doctor exists to give.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(tag = "state", rename_all = "kebab-case")]
pub enum PathsReport {
    /// The four directories, resolved.
    Resolved(ReportedPaths),
    /// The four directories could not be resolved; the reason names the variable.
    Unresolved {
        /// The [`PathError`]'s own sentence, so that the report and an error
        /// printed by the host say the same thing.
        reason: String,
    },
}

impl fmt::Display for PathsReport {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Resolved(paths) => {
                writeln!(formatter, "  config:  {}", paths.config)?;
                writeln!(formatter, "  data:    {}", paths.data)?;
                writeln!(formatter, "  cache:   {}", paths.cache)?;
                writeln!(formatter, "  runtime: {}", paths.runtime)?;
                write!(formatter, "  socket:  {}", paths.socket)
            }
            Self::Unresolved { reason } => write!(formatter, "  unresolved: {reason}"),
        }
    }
}

/// One service, and this build's answer about it.
///
/// `available` and `reason` are two fields rather than an enum so that a JSON
/// reader can ask `available` without unpacking a tag, and a reader that wants the
/// sentence finds it next to the answer.  They cannot disagree: the report is built
/// by asking the service, and a service that can be used returns no reason at all.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
pub struct ServiceReport {
    /// The service's name, in the spelling [`Service::name`] writes.
    pub service: Service,
    /// Whether this build can use it.
    pub available: bool,
    /// Why it cannot, when it cannot: the sentence the service itself returns.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<&'static str>,
}

impl ServiceReport {
    /// Ask `service` about itself and record the answer.
    ///
    /// The only constructor, and deliberately so: a report a caller assembled by
    /// hand could claim a service is available, and the doctor's whole value is
    /// that it cannot.
    #[must_use]
    pub fn ask(service: Service) -> Self {
        match service.availability() {
            Ok(()) => Self {
                service,
                available: true,
                reason: None,
            },
            Err(ServiceError { reason, .. }) => Self {
                service,
                available: false,
                reason: Some(reason),
            },
        }
    }
}

/// One library or program, and the version it reports.
///
/// A list rather than fields because the doctor's version section grows with the
/// components a build links: the Guile interpreter (`guile-safe`, M0-03) and the
/// CEF distribution (M0-06) each add an entry from the crate that knows how to ask.
/// This crate adds exactly one entry -- its own version -- and nothing else, because
/// it links no library whose version it could report.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
pub struct VersionReport {
    /// The name of the library or program.
    pub name: &'static str,
    /// The version it reports.
    pub version: &'static str,
}

/// The `--doctor` report of a Linux anansi build.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Doctor {
    /// The platform tier and name.
    pub platform: Platform,
    /// The directories this process would use, or why it could not decide.
    pub paths: PathsReport,
    /// Every service of [`Service::ALL`], each asked for its own answer.
    pub services: Vec<ServiceReport>,
    /// The versions this crate can report without guessing.
    pub versions: Vec<VersionReport>,
}

impl Doctor {
    /// The report for this process, reading the environment exactly once.
    ///
    /// The path resolution is folded in rather than returned: see "Paths that do
    /// not resolve are part of the report" above.  This is what the CLI's
    /// `--doctor` calls.
    #[must_use]
    pub fn from_env() -> Self {
        Self::from_resolution(Paths::from_env())
    }

    /// The report for a path resolution that may have failed.
    ///
    /// The parameter is the `Result` itself and not the two cases, because the
    /// caller that already has one should not have to take it apart to hand it over.
    #[must_use]
    pub fn from_resolution(paths: Result<Paths, PathError>) -> Self {
        let report = match paths {
            Ok(paths) => PathsReport::Resolved(ReportedPaths::from(&paths)),
            Err(error) => PathsReport::Unresolved {
                reason: error.to_string(),
            },
        };
        Self::assemble(report)
    }

    /// The report for paths that are already resolved.
    #[must_use]
    pub fn with_paths(paths: &Paths) -> Self {
        Self::assemble(PathsReport::Resolved(ReportedPaths::from(paths)))
    }

    /// The one service's entry in this report.
    #[must_use]
    pub fn service(&self, service: Service) -> Option<&ServiceReport> {
        self.services.iter().find(|entry| entry.service == service)
    }

    /// Build the report around a path section that is already decided.
    fn assemble(paths: PathsReport) -> Self {
        Self {
            platform: Platform::linux(),
            paths,
            services: Service::ALL
                .iter()
                .copied()
                .map(ServiceReport::ask)
                .collect(),
            // One entry, and honestly one: this crate links no Guile, no CEF and no
            // toolkit, so its own version is the only one it can state.  The
            // interpreter (M0-03) and the engine (M0-06) add theirs from the crates
            // that probe them.
            versions: vec![VersionReport {
                name: NAME,
                version: version(),
            }],
        }
    }
}

impl fmt::Display for Doctor {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        writeln!(
            formatter,
            "{} {} on {} (tier {})",
            NAME,
            version(),
            self.platform.name,
            self.platform.tier
        )?;
        writeln!(formatter, "paths:")?;
        writeln!(formatter, "{}", self.paths)?;
        writeln!(formatter, "services:")?;
        for entry in &self.services {
            match entry.reason {
                Some(reason) => writeln!(
                    formatter,
                    "  {:<18} unavailable: {reason}",
                    entry.service.name()
                )?,
                None => writeln!(formatter, "  {:<18} available", entry.service.name())?,
            }
        }
        writeln!(formatter, "versions:")?;
        for entry in &self.versions {
            writeln!(formatter, "  {} {}", entry.name, entry.version)?;
        }
        Ok(())
    }
}
