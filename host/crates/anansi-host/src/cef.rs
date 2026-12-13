// anansi-host -- the CEF distribution, as the doctor reports it (M6-03)
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The CEF version report, and the gate that refuses an old engine.
//!
//! The adapter's `distribution` module reads the version from a header; this
//! module decides which root to read, what the report says, and when a session
//! may not start.  It is separate from [`crate::cli`] because it is one subject:
//! the pin, the floor, the discovered distribution and the refusal are four
//! answers about one engine, and a parser module should not grow a filesystem
//! policy beside its options.
//!
//! # Named, discovered, loaded
//!
//! Three roots are easy to confuse and this module keeps them apart:
//!
//! - a root the environment *names* (`ANANSI_CEF`, then `CEF_PATH`) is the one
//!   the bindings' build script used and the one a refusal may read;
//! - the standard cache `~/.cache/anansi/cef` is something a report may
//!   *discover*, so a person can see what `maak cef-fetch` left behind;
//! - the library the loader will actually open is neither of those, which is why
//!   a discovered cache cannot refuse a runtime shipped beside the binary.
//!
//! # The floor
//!
//! [`MINIMUM_VERSION`] is the oldest CEF release the adapter loads.  A named
//! distribution below it is a sentence before `bootstrap`, not a library that
//! fails inside the engine (ADR-058).  A distribution without
//! `include/cef_version.h` has no version to compare, so it is loaded and the
//! report says the version is unknown.
//!
//! [`MINIMUM_VERSION`]: anansi_engine_chromium_cef::distribution::MINIMUM_VERSION

use std::ffi::OsString;
use std::path::{Path, PathBuf};

use anansi_engine_chromium_cef::distribution::{
    self, Discovery, MINIMUM_VERSION, PINNED_CHROMIUM_VERSION, PINNED_VERSION,
};
use serde::Serialize;

/// The variable that names the CEF cache root, as `maak cef` and ADR-041 spell it.
pub const CEF_VARIABLE: &str = "ANANSI_CEF";

/// The variable `cef-dll-sys` reads for the same root.
pub const CEF_PATH_VARIABLE: &str = "CEF_PATH";

/// The CEF versions this build pins and accepts, and what the machine holds.
///
/// The pin, the floor and the discovery are three different answers: the first
/// two are facts about this build, the third is a fact about the machine (M6-03).
/// `named` says whether the root came from the environment or from the standard
/// cache, which is the difference between a refusal and a discovery.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct CefReport {
    /// The CEF release the bindings pin, from `Cargo.lock`.
    pub pinned: String,
    /// The Chromium release that pin embeds.
    pub chromium: String,
    /// The oldest CEF release this adapter loads.
    pub minimum: String,
    /// Whether the environment named the root, rather than a fallback finding it.
    pub named: bool,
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
    /// Probe `root`, which the environment named when `named` is true.
    #[must_use]
    pub fn probe(root: Option<&Path>, named: bool) -> Self {
        let pinned = PINNED_VERSION.to_owned();
        let chromium = PINNED_CHROMIUM_VERSION.to_owned();
        let minimum = MINIMUM_VERSION.to_owned();
        let Some(root) = root else {
            return Self {
                pinned,
                chromium,
                minimum,
                named,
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
                named,
                root: Some(root.display().to_string()),
                distribution: None,
                reason: distribution::refusal(root),
            };
        };
        Self {
            pinned,
            chromium,
            minimum,
            named,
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

    /// The sentence a refusal uses, when the discovered distribution is old.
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
/// bindings' build script reads.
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

/// What a root holds, as the doctor reports it.
#[must_use]
fn probe_root(root: &Path) -> Option<CefDistribution> {
    match distribution::discover(root) {
        Discovery::Versioned(found) => Some(CefDistribution {
            version: Some(found.cef.to_string()),
            chromium: found.chromium.map(|version| version.to_string()),
            supported: found.is_supported(),
            reason: (!found.is_supported()).then(|| found.refusal()),
        }),
        Discovery::Unversioned { .. } => Some(CefDistribution {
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
