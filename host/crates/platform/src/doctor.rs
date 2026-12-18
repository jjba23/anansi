// anansi-platform -- the portable `--doctor` report.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The `--doctor` report: what this build is, where it keeps its files, and what
//! it cannot do (README.md, the platform model and tiers and the roadmap; task M8-02).
//!
//! A platform that cannot do something has to be able to *say so* before a user
//! discovers it by trying.  The platform model and tiers puts the sentence in one place: "a missing
//! service is a runtime error with a reason, reported by `--doctor`, never emulated
//! by a different service".  This module is the report that sentence names.
//!
//! The report is here, in the contract, because it is the same report on every
//! tier: the identity, the directories and the service answers are exactly what
//! [`Platform`] carries.  What *differs* per tier -- the tier number, the four
//! directories, the reason each service is missing -- is asked of the platform and
//! printed as it answered.  So `anansi --doctor` on the macOS port prints a macOS
//! report without the host growing a second reporter (M10).
//!
//! Three things go in it, in the order a user reads them:
//!
//! 1. *The platform*: the name and the tier of README.md, the platform model and tiers' table, so
//!    that a bug report from a terminal says which tier it came from.
//! 2. *The paths*: the four directories the platform resolved, plus the socket,
//!    because "where did it put my history?" is the first question a report of a
//!    missing file asks.
//! 3. *The services and the versions*: every service of [`Service::ALL`] with this
//!    build's answer, and the version of the platform crate that answered.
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

use crate::paths::{PathError, Paths};
use crate::{Platform as PlatformContract, Service, ServiceStatus};

/// The platform this build is: the tier, and its name.
///
/// The pair is the row of README.md, the platform model and tiers' tier table that a bug report
/// has to start with.  There is no session type here (Wayland or X11) on purpose:
/// which display protocol this session speaks is a question the clipboard and the
/// IME backends answer, and guessing it from `WAYLAND_DISPLAY` in a report would be
/// a guess wearing a report's clothes.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
pub struct Platform {
    /// The tier number from README.md, the platform model and tiers.  Linux is tier 1.
    pub tier: u8,
    /// The platform's name: `linux`, `macos` or `windows`.
    pub name: &'static str,
}

impl Platform {
    /// The tier table's row for `platform`, asked of the platform itself.
    ///
    /// There is no constructor that takes a tier and a name: the two are the
    /// platform's own answer, and a report that could be handed a third tier
    /// number would be a report that could lie.
    #[must_use]
    pub fn of(platform: &dyn PlatformContract) -> Self {
        Self {
            tier: platform.tier(),
            name: platform.platform(),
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
/// is no third possibility: either the platform names four directories or it does
/// not, and "not" is an answer the doctor exists to give.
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
    /// Ask `platform` about `service` and record the answer.
    ///
    /// The only constructor, and deliberately so: a report a caller assembled by
    /// hand could claim a service is available, and the doctor's whole value is
    /// that it cannot.
    #[must_use]
    pub fn ask(platform: &dyn PlatformContract, service: Service) -> Self {
        Self::from_status(
            service,
            platform
                .services()
                .iter()
                .find(|status| status.name == service.name()),
        )
    }

    /// Record one [`ServiceStatus`] as the service's entry.
    ///
    /// A service the platform's inventory does not list is reported unavailable
    /// with a sentence saying that, rather than being quietly dropped: a report
    /// that omitted a service would be a report that hid a gap in the inventory.
    #[must_use]
    pub fn from_status(service: Service, status: Option<&ServiceStatus>) -> Self {
        match status {
            Some(status) => Self {
                service,
                available: status.is_available(),
                reason: status.reason,
            },
            None => Self {
                service,
                available: false,
                reason: Some("the platform's service inventory does not list this service"),
            },
        }
    }
}

/// One library or program, and the version it reports.
///
/// A list rather than fields because the doctor's version section grows with the
/// components a build links: the Guile interpreter (`guile-safe`, M0-03) and the
/// CEF distribution (M0-06) each add an entry from the crate that knows how to ask.
/// The platform crate adds exactly one entry -- itself -- and nothing else, because
/// it links no library whose version it could report.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
pub struct VersionReport {
    /// The name of the library or program.
    pub name: &'static str,
    /// The version it reports.
    pub version: &'static str,
}

/// The `--doctor` report of anansi on one tier.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Doctor {
    /// The platform tier and name.
    pub platform: Platform,
    /// The directories this process would use, or why it could not decide.
    pub paths: PathsReport,
    /// Every service of [`Service::ALL`], each asked for its own answer.
    pub services: Vec<ServiceReport>,
    /// The versions that can be reported without guessing.
    pub versions: Vec<VersionReport>,
}

impl Doctor {
    /// The report for `platform`, reading its directories once.
    ///
    /// The path resolution is folded in rather than returned: see "Paths that do
    /// not resolve are part of the report" above.  This is what the CLI's
    /// `--doctor` calls.
    #[must_use]
    pub fn for_platform(platform: &dyn PlatformContract) -> Self {
        Self::from_resolution(platform, platform.paths())
    }

    /// The report for a path resolution that may have failed.
    ///
    /// The parameter is the `Result` itself and not the two cases, because the
    /// caller that already has one should not have to take it apart to hand it over.
    #[must_use]
    pub fn from_resolution(
        platform: &dyn PlatformContract,
        paths: Result<Paths, PathError>,
    ) -> Self {
        let report = match paths {
            Ok(paths) => PathsReport::Resolved(ReportedPaths::from(&paths)),
            Err(error) => PathsReport::Unresolved {
                reason: error.to_string(),
            },
        };
        Self::assembled(platform, report)
    }

    /// The report for paths that are already resolved.
    #[must_use]
    pub fn with_paths(platform: &dyn PlatformContract, paths: &Paths) -> Self {
        Self::assembled(platform, PathsReport::Resolved(ReportedPaths::from(paths)))
    }

    /// The one service's entry in this report.
    #[must_use]
    pub fn service(&self, service: Service) -> Option<&ServiceReport> {
        self.services.iter().find(|entry| entry.service == service)
    }

    /// Build the report around a path section that is already decided.
    fn assembled(platform: &dyn PlatformContract, paths: PathsReport) -> Self {
        Self {
            platform: Platform::of(platform),
            paths,
            services: Service::ALL
                .iter()
                .copied()
                .map(|service| ServiceReport::ask(platform, service))
                .collect(),
            // One entry, and honestly one: a platform crate links no Guile, no CEF
            // and no toolkit, so its own version is the only one it can state.  The
            // interpreter (M0-03) and the engine (M0-06) add theirs from the crates
            // that probe them.
            versions: vec![VersionReport {
                name: platform.crate_name(),
                version: platform.version(),
            }],
        }
    }
}

impl fmt::Display for Doctor {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        // The first version entry is the platform crate itself, which is the
        // header a bug report has to start with: its name, its version and the
        // tier table's row.  A report someone assembled with no versions at all
        // still prints its platform rather than nothing.
        match self.versions.first() {
            Some(crate_version) => writeln!(
                formatter,
                "{} {} on {} (tier {})",
                crate_version.name, crate_version.version, self.platform.name, self.platform.tier
            )?,
            None => writeln!(
                formatter,
                "anansi on {} (tier {})",
                self.platform.name, self.platform.tier
            )?,
        }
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

#[cfg(test)]
mod tests {
    //! The report's own tests: a platform nobody ships builds a complete report,
    //! so the whole shape is proved with no operating system involved.

    use super::{Doctor, PathsReport, ServiceReport};
    use crate::paths::{PathError, Paths};
    use crate::{
        Clipboard, Notifications, Platform, SERVICE_NAMES, Service, ServiceError, ServiceStatus,
    };

    /// A platform nobody ships: every service refuses, and its directories are
    /// four paths under `/nowhere`.
    struct Nowhere;

    impl Nowhere {
        /// The four directories this platform claims.
        fn paths() -> Paths {
            Paths::new(
                std::path::PathBuf::from("/nowhere/config"),
                std::path::PathBuf::from("/nowhere/data"),
                std::path::PathBuf::from("/nowhere/cache"),
                std::path::PathBuf::from("/nowhere/runtime"),
                true,
            )
        }
    }

    impl Clipboard for Nowhere {
        fn text(&self) -> Result<String, ServiceError> {
            Err(ServiceError::new(Service::Clipboard, "no clipboard here"))
        }

        fn set_text(&self, _text: &str) -> Result<(), ServiceError> {
            Err(ServiceError::new(Service::Clipboard, "no clipboard here"))
        }
    }

    impl Notifications for Nowhere {
        fn notify(&self, _summary: &str, _body: &str) -> Result<(), ServiceError> {
            Err(ServiceError::new(
                Service::Notifications,
                "no notifications here",
            ))
        }
    }

    impl Platform for Nowhere {
        fn platform(&self) -> &'static str {
            "nowhere"
        }

        fn tier(&self) -> u8 {
            0
        }

        fn version(&self) -> &'static str {
            "1.2.3"
        }

        fn crate_name(&self) -> &'static str {
            "anansi-platform-nowhere"
        }

        fn services(&self) -> Vec<ServiceStatus> {
            SERVICE_NAMES
                .into_iter()
                .map(|name| ServiceStatus::unavailable(name, "this tier has no service"))
                .collect()
        }

        fn paths(&self) -> Result<Paths, PathError> {
            Ok(Self::paths())
        }
    }

    #[test]
    fn a_report_is_built_from_the_trait_alone() {
        let doctor = Doctor::for_platform(&Nowhere);
        assert_eq!(doctor.platform.name, "nowhere");
        assert_eq!(doctor.platform.tier, 0);
        assert_eq!(
            doctor.services.len(),
            Service::ALL.len(),
            "every service of the inventory must be reported"
        );
        for (entry, service) in doctor.services.iter().zip(Service::ALL) {
            assert_eq!(entry.service, service);
            assert!(!entry.available, "{service} refuses on this tier");
            assert_eq!(entry.reason, Some("this tier has no service"));
        }
        assert_eq!(
            doctor.versions,
            vec![super::VersionReport {
                name: "anansi-platform-nowhere",
                version: "1.2.3",
            }],
            "the report carries the platform crate's own name and version"
        );
        match &doctor.paths {
            PathsReport::Resolved(paths) => {
                assert_eq!(paths.config, "/nowhere/config");
                assert_eq!(paths.socket, "/nowhere/runtime/anansi.sock");
            }
            other => panic!("the platform resolved its paths, got {other:?}"),
        }
    }

    #[test]
    fn a_report_for_a_resource_that_is_not_available_says_which_service() {
        let report = ServiceReport::ask(&Nowhere, Service::Menus);
        assert_eq!(report.service, Service::Menus);
        assert!(!report.available);

        let missing = ServiceReport::from_status(Service::Menus, None);
        assert!(!missing.available);
        assert!(
            missing
                .reason
                .is_some_and(|reason| reason.contains("inventory")),
            "a service the inventory omits is named as omitted: {missing:?}"
        );

        let available = ServiceStatus::available("menus");
        let entry = ServiceReport::from_status(Service::Menus, Some(&available));
        assert!(entry.available);
        assert_eq!(entry.reason, None);
    }

    #[test]
    fn a_path_failure_is_part_of_the_report_and_not_a_refusal_to_print() {
        let failure = PathError::Missing {
            kind: crate::DirKind::Config,
            variable: "HOME",
            because: "the fallback is $HOME/.config",
        };
        let reason = failure.to_string();
        let doctor = Doctor::from_resolution(&Nowhere, Err(failure));
        assert_eq!(
            doctor.paths,
            PathsReport::Unresolved {
                reason: reason.clone()
            }
        );
        assert_eq!(doctor.services.len(), Service::ALL.len());

        let human = doctor.to_string();
        assert!(human.contains("unresolved"), "{human}");
        assert!(human.contains("HOME"), "{human}");
        assert!(
            human.contains("anansi-platform-nowhere 1.2.3 on nowhere (tier 0)"),
            "the header names the crate, its version and the tier: {human}"
        );
    }

    #[test]
    fn the_report_serialises_with_the_four_sections_and_no_others() {
        let doctor = Doctor::with_paths(&Nowhere, &Nowhere::paths());
        let json = serde_json::to_value(&doctor).expect("the report serialises");
        let object = json.as_object().expect("the report is a JSON object");
        let mut keys: Vec<&str> = object.keys().map(String::as_str).collect();
        keys.sort_unstable();
        assert_eq!(keys, ["paths", "platform", "services", "versions"]);
        assert_eq!(json["platform"]["name"], "nowhere");
        assert_eq!(json["paths"]["state"], "resolved");
        assert_eq!(
            json["services"].as_array().map(Vec::len),
            Some(Service::ALL.len())
        );
    }
}
