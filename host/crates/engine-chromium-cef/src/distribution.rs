// anansi-engine-chromium-cef -- the CEF distribution's version, without a browser
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! What CEF version a distribution holds, read from its own header (M6-03).
//!
//! CEF is a pinned runtime, and the bindings are generated for one API version
//! (ADR-041).  A distribution older than the pin is not a slower browser: it is
//! a library whose structs have a different layout, so loading it is how a
//! browser crashes at its first view instead of saying what is wrong.  This
//! module answers the question *before* the library is loaded, from a file the
//! distribution carries and no browser is needed to read:
//! `<distribution>/include/cef_version.h`.
//!
//! # What a version is
//!
//! `CEF_VERSION "158.0.7+g8900448+chromium-158.0.8127.108"` is the header's own
//! sentence, and it carries two versions: CEF's (the first number) and
//! Chromium's (after `chromium-`).  The first is the one this adapter compares
//! with its pin; the second is a fact a person reads in `--doctor`, because
//! "CEF 158.0.7" tells a bug report less than "Chromium 158.0.8127.108" does.
//!
//! # What is absent, and what is unknown
//!
//! A root that holds no `libcef.so` and no version header is [absent]: naming it
//! is a configuration that does not point at a distribution.  A root that holds
//! the library but no header is [unversioned]: a release may ship the runtime
//! without the C++ headers, and a missing header is not evidence of an old
//! engine, so that distribution is not refused for it.  Only a version the
//! header *states* can be older than the minimum.
//!
//! [absent]: Discovery::Absent
//! [unversioned]: Discovery::Unversioned

use std::fmt;
use std::fs;
use std::path::{Path, PathBuf};

/// The CEF release the `cef` and `cef-dll-sys` crates pin.
///
/// It is read by a test from `Cargo.lock`, so a bump of the bindings without this
/// line fails the gate instead of leaving `--doctor` naming a version the browser
/// does not run.  It is the version after the `+` in the crates' own version
/// (`158.0.0+158.0.7`), because that is the distribution their build script
/// fetches.
pub const PINNED_VERSION: &str = "158.0.7";

/// The Chromium version inside [`PINNED_VERSION`]: what the pinned CEF release
/// embeds, as its own `CEF_VERSION` string spells it.
pub const PINNED_CHROMIUM_VERSION: &str = "158.0.8127.108";

/// The oldest CEF release this adapter will load.
///
/// CEF's API version is a major-only number (`15800` for 158), and the structs
/// the bindings were generated for were fixed at 158.0.7.  A 157 distribution is
/// a different API version and is refused; a 158 one is the same ABI family and
/// is allowed, so a patch release newer than the pin is not a reason to refuse a
/// working browser.  The number is a floor, not a pin: [PINNED_VERSION] is the
/// evidence, this is the line a refusal names.
pub const MINIMUM_VERSION: &str = "158.0.0";

/// One CEF version: the three numbers a `CEF_VERSION` string begins with.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Version {
    major: u32,
    minor: u32,
    patch: u32,
}

impl Version {
    /// Read `major.minor.patch` from the start of `text`.
    ///
    /// The rest of the string is ignored, so a `CEF_VERSION` value with a commit
    /// hash and a Chromium version after it parses; a string that does not begin
    /// with three dot-separated numbers is `None`, because a version this module
    /// guessed at would be worse than one it said it could not read.
    #[must_use]
    pub fn parse(text: &str) -> Option<Self> {
        let mut numbers = text.split('.');
        let major = number(numbers.next()?)?;
        let minor = number(numbers.next()?)?;
        let patch = number(numbers.next()?)?;
        Some(Self {
            major,
            minor,
            patch,
        })
    }
}

impl fmt::Display for Version {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "{}.{}.{}", self.major, self.minor, self.patch)
    }
}

/// One Chromium version: the four numbers CEF's header states.
///
/// It is its own type because Chromium's version has four parts and CEF's three,
/// and a report that dropped the fourth would name a release that does not exist.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct ChromiumVersion {
    major: u32,
    minor: u32,
    build: u32,
    patch: u32,
}

impl ChromiumVersion {
    /// Read `major.minor.build.patch` from the start of `text`.
    #[must_use]
    pub fn parse(text: &str) -> Option<Self> {
        let mut parts = text.split('.');
        Some(Self {
            major: number(parts.next()?)?,
            minor: number(parts.next()?)?,
            build: number(parts.next()?)?,
            patch: number(parts.next()?)?,
        })
    }
}

impl fmt::Display for ChromiumVersion {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            formatter,
            "{}.{}.{}.{}",
            self.major, self.minor, self.build, self.patch
        )
    }
}

/// The first field of `text` as a number, or `None` when it is not one.
///
/// A trailing field is the patch and may carry a suffix (`7+g8900448`), so the
/// digits are taken and the rest is left to the caller's slice.
fn number(text: &str) -> Option<u32> {
    let digits: String = text.chars().take_while(char::is_ascii_digit).collect();
    if digits.is_empty() {
        return None;
    }
    digits.parse().ok()
}

/// One distribution's versions, read from its own header.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Distribution {
    /// The directory the header was found under.
    pub root: PathBuf,
    /// CEF's own version.
    pub cef: Version,
    /// Chromium's version, when the header states one.
    pub chromium: Option<ChromiumVersion>,
}

impl Distribution {
    /// Whether this version is old enough to be refused.
    ///
    /// The floor is [MINIMUM_VERSION]; a version equal to it is supported, and so
    /// is every version above it.  This is the one comparison the doctor and the
    /// startup refusal share.
    #[must_use]
    pub fn is_supported(&self) -> bool {
        Self::minimum_floor().is_none_or(|minimum| self.cef >= minimum)
    }

    /// `MINIMUM_VERSION` as a value.  It is a constant this crate states, so a
    /// value it cannot parse is a programming error the tests catch; `None` here
    /// keeps a hypothetical typo from refusing every engine instead.
    fn minimum_floor() -> Option<Version> {
        Version::parse(MINIMUM_VERSION)
    }

    /// The sentence a refusal uses, naming the versions and the floor.
    #[must_use]
    pub fn refusal(&self) -> String {
        format!(
            "the CEF distribution at {} is {}, older than the minimum {} this adapter speaks; \
             the bindings are generated for CEF {} (Chromium {}), and an older runtime is \
             refused instead of being loaded and failing inside the engine",
            self.root.display(),
            self.cef,
            MINIMUM_VERSION,
            PINNED_VERSION,
            PINNED_CHROMIUM_VERSION
        )
    }
}

/// What a root turned out to be.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Discovery {
    /// A distribution whose version header was read.
    Versioned(Distribution),
    /// A distribution with `libcef.so` but no readable version header.
    Unversioned {
        /// The root that was probed.
        root: PathBuf,
    },
    /// Nothing under the root looks like a CEF distribution.
    Absent,
}

/// Read what a CEF cache root holds (M6-03).
///
/// The root is the directory `ANANSI_CEF` or `CEF_PATH` names, or the standard
/// cache `maak cef-fetch` fills.  The bindings unpack a distribution under
/// `<root>/<version>/<os>_<arch>`, so the search is bounded to three levels and
/// looks for the two files that make a directory a distribution: the header this
/// module reads and the library the browser loads.
#[must_use]
pub fn discover(root: &Path) -> Discovery {
    // A cache can hold more than one unpacked release.  The one the loader uses
    // is the newest supported one; refusing because an older directory sits
    // beside it would turn a stale cache entry into a broken browser.  When no
    // version is supported, the newest one is the refusal's subject, because it
    // is the closest the machine came to a usable engine.
    let mut newest: Option<Distribution> = None;
    let mut newest_supported: Option<Distribution> = None;
    for header in find_all(root, "include/cef_version.h") {
        let Ok(text) = fs::read_to_string(&header) else {
            continue;
        };
        let Some(distribution) = parse_header(root, &text) else {
            continue;
        };
        if newest
            .as_ref()
            .is_none_or(|known| distribution.cef > known.cef)
        {
            newest = Some(distribution.clone());
        }
        if distribution.is_supported()
            && newest_supported
                .as_ref()
                .is_none_or(|known| distribution.cef > known.cef)
        {
            newest_supported = Some(distribution);
        }
    }
    if let Some(distribution) = newest_supported.or(newest) {
        return Discovery::Versioned(distribution);
    }
    if find(root, "libcef.so").is_some() {
        return Discovery::Unversioned {
            root: root.to_path_buf(),
        };
    }
    Discovery::Absent
}

/// Read a header's text into the two versions it states.
///
/// `CEF_VERSION` is the canonical line, and the commits and Chromium version
/// after the CEF number are ignored.  A header without it is read from
/// `CEF_VERSION_MAJOR`, `_MINOR` and `_PATCH` instead, because a generated header
/// that kept the parts and dropped the sentence is still a version statement.
/// Chromium's version comes from the `+chromium-` suffix, then from the
/// `CHROME_VERSION_*` parts.
fn parse_header(root: &Path, text: &str) -> Option<Distribution> {
    let cef = define(text, "CEF_VERSION")
        .and_then(|value| Version::parse(&value))
        .or_else(|| {
            let major = define(text, "CEF_VERSION_MAJOR")?;
            let minor = define(text, "CEF_VERSION_MINOR")?;
            let patch = define(text, "CEF_VERSION_PATCH")?;
            Version::parse(&format!("{major}.{minor}.{patch}"))
        })?;
    let chromium = define(text, "CEF_VERSION")
        .and_then(|value| {
            let (_, chromium) = value.split_once("+chromium-")?;
            ChromiumVersion::parse(chromium)
        })
        .or_else(|| {
            Some(ChromiumVersion {
                major: define(text, "CHROME_VERSION_MAJOR")?.parse().ok()?,
                minor: define(text, "CHROME_VERSION_MINOR")?.parse().ok()?,
                build: define(text, "CHROME_VERSION_BUILD")?.parse().ok()?,
                patch: define(text, "CHROME_VERSION_PATCH")?.parse().ok()?,
            })
        });
    Some(Distribution {
        root: root.to_path_buf(),
        cef,
        chromium,
    })
}

/// One `#define NAME "value"` or `#define NAME 123` from a header.
fn define(text: &str, name: &str) -> Option<String> {
    for line in text.lines() {
        let line = line.trim();
        let Some(rest) = line.strip_prefix("#define ") else {
            continue;
        };
        let Some(rest) = rest.strip_prefix(name) else {
            continue;
        };
        let rest = rest.trim_start();
        // `NAME_MAJOR` must not answer for `NAME`, and `158` is a whole value.
        if !rest
            .starts_with(|character: char| character == '"' || character.is_ascii_alphanumeric())
        {
            continue;
        }
        if let Some(quoted) = rest.strip_prefix('"') {
            let end = quoted.find('"')?;
            return Some(quoted[..end].to_owned());
        }
        let value: String = rest
            .chars()
            .take_while(|character| character.is_ascii_alphanumeric())
            .collect();
        if !value.is_empty() {
            return Some(value);
        }
    }
    None
}

/// The first `suffix` under `root`, three directory levels deep.
///
/// The bound is the layout `cef-dll-sys` writes (`<root>/<version>/<os>_<arch>`),
/// and sorting the candidates makes the answer the same on a root with more than
/// one unpacked distribution: the first by path, never whichever entry a
/// directory listed first.
fn find(root: &Path, suffix: &str) -> Option<PathBuf> {
    find_all(root, suffix).into_iter().next()
}

/// Every `suffix` under `root`, three directory levels deep, sorted by path.
///
/// The bound is the layout `cef-dll-sys` writes (`<root>/<version>/<os>_<arch>`),
/// and sorting the candidates makes the answer the same on every filesystem, so
/// a test can name the one it expects.
fn find_all(root: &Path, suffix: &str) -> Vec<PathBuf> {
    let mut found = Vec::new();
    let direct = root.join(suffix);
    if direct.is_file() {
        found.push(direct);
    } else {
        collect(root, suffix, 3, &mut found);
    }
    found.sort();
    found
}

/// Collect `suffix` under `directory`, descending at most `depth` more levels.
fn collect(directory: &Path, suffix: &str, depth: usize, found: &mut Vec<PathBuf>) {
    let Ok(entries) = fs::read_dir(directory) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_file() {
            if path.ends_with(suffix) {
                found.push(path);
            }
        } else if path.is_dir() && depth > 0 {
            collect(&path, suffix, depth - 1, found);
        }
    }
}

/// The reason a probed root may not be used, or `None` when it may.
///
/// This is the one gate the startup and the doctor share: a versioned
/// distribution older than the floor is refused with [`Distribution::refusal`];
/// an absent root names what would have to be there; an unversioned one is
/// allowed, because a missing header is not evidence about the library.
#[must_use]
pub fn refusal(root: &Path) -> Option<String> {
    match discover(root) {
        Discovery::Versioned(distribution) if !distribution.is_supported() => {
            Some(distribution.refusal())
        }
        Discovery::Versioned(_) | Discovery::Unversioned { .. } => None,
        Discovery::Absent => Some(format!(
            "{} holds no CEF distribution: expected libcef.so or include/cef_version.h up to \
             three directories below it (ADR-041)",
            root.display()
        )),
    }
}

#[cfg(test)]
mod tests {
    //! The parser and the two verdicts, against headers written for the test.
    //!
    //! The real distribution's header is the same file this test copies the shape
    //! of; the test writes it, so a machine without CEF can still prove what the
    //! gate does with a supported, an old and a missing engine.

    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU32, Ordering};

    use super::{
        Discovery, MINIMUM_VERSION, PINNED_CHROMIUM_VERSION, PINNED_VERSION, Version, discover,
        refusal,
    };

    /// A counter so two tests running at once never share a directory.
    static NEXT: AtomicU32 = AtomicU32::new(0);

    /// Write a test distribution and return its root.
    ///
    /// `palette` is the version its header states, and the layout is the one
    /// `cef-dll-sys` unpacks: `<root>/<version>/linux/include/cef_version.h`.
    fn sample(palette: &str, chromium: Option<&str>) -> PathBuf {
        let root = std::env::temp_dir().join(format!(
            "anansi-cef-version-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        let include = root.join(palette).join("linux").join("include");
        std::fs::create_dir_all(&include).expect("a temporary distribution");
        let chromium = chromium
            .map(|version| format!("+chromium-{version}"))
            .unwrap_or_default();
        let mut parts = palette.split('.');
        let major = parts.next().unwrap_or("0");
        let minor = parts.next().unwrap_or("0");
        let patch = parts.next().unwrap_or("0");
        std::fs::write(
            include.join("cef_version.h"),
            format!(
                "#define CEF_VERSION \"{palette}{chromium}\"\n\
                 #define CEF_VERSION_MAJOR {major}\n\
                 #define CEF_VERSION_MINOR {minor}\n\
                 #define CEF_VERSION_PATCH {patch}\n"
            ),
        )
        .expect("a header");
        root
    }

    #[test]
    fn a_version_is_three_numbers_and_a_display() {
        let text = format!("{PINNED_VERSION}+g8900448+chromium-{PINNED_CHROMIUM_VERSION}");
        let version = Version::parse(&text).expect("the real shape parses");
        assert_eq!(version.to_string(), PINNED_VERSION);
        assert_eq!(
            Version::parse("158.0"),
            None,
            "two numbers are not a version"
        );
        assert_eq!(Version::parse("nothing"), None);
        assert!(Version::parse("158.0.0") < Version::parse("158.0.1"));
    }

    #[test]
    fn the_pin_matches_the_library_the_bindings_hold() {
        // `Cargo.lock` is the one place the CEF version is pinned; a bump there
        // without this line would make `--doctor` name a version nobody runs.
        let lock = include_str!("../../../../Cargo.lock");
        let major = PINNED_VERSION
            .split('.')
            .next()
            .expect("a major version");
        let prefix = format!("version = \"{major}.");
        let suffix = format!("+{PINNED_VERSION}\"");
        let pinned = lock
            .lines()
            .filter(|line| line.starts_with(&prefix) && line.ends_with(&suffix))
            .count();
        assert!(
            pinned >= 2,
            "Cargo.lock does not pin the cef and cef-dll-sys crates at +{PINNED_VERSION}"
        );
        assert!(
            Version::parse(MINIMUM_VERSION).is_some(),
            "the minimum is a version the parser reads"
        );
        assert!(
            Version::parse(MINIMUM_VERSION).expect("a version")
                <= Version::parse(PINNED_VERSION).expect("a version"),
            "the floor cannot be above the pin"
        );
    }

    #[test]
    fn a_supported_distribution_is_discovered_with_both_versions() {
        let root = sample(PINNED_VERSION, Some(PINNED_CHROMIUM_VERSION));
        let Discovery::Versioned(distribution) = discover(&root) else {
            panic!("a distribution with a header is versioned: {root:?}");
        };
        assert_eq!(distribution.cef.to_string(), PINNED_VERSION);
        assert_eq!(
            distribution.chromium.map(|version| version.to_string()),
            Some(PINNED_CHROMIUM_VERSION.to_owned())
        );
        assert!(distribution.is_supported());
        assert_eq!(refusal(&root), None, "a supported engine is not refused");
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn an_old_distribution_is_refused_with_the_versions_it_found() {
        let root = sample("157.0.2", None);
        let Discovery::Versioned(distribution) = discover(&root) else {
            panic!("a distribution with a header is versioned: {root:?}");
        };
        assert!(!distribution.is_supported());
        let reason = refusal(&root).expect("an old engine is refused");
        assert!(
            reason.contains("157.0.2") && reason.contains(MINIMUM_VERSION),
            "the sentence names both versions: {reason}"
        );
        assert!(
            reason.contains("older than the minimum"),
            "the sentence says why: {reason}"
        );
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn a_missing_distribution_names_what_would_have_to_be_there() {
        let root = std::env::temp_dir().join(format!(
            "anansi-cef-missing-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir_all(&root).expect("an empty root");
        assert_eq!(discover(&root), Discovery::Absent);
        let reason = refusal(&root).expect("an empty root is refused");
        assert!(
            reason.contains("no CEF distribution") && reason.contains("libcef.so"),
            "the sentence names what is missing: {reason}"
        );
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn two_unpacked_versions_prefer_the_supported_one() {
        // A cache can accumulate releases.  The newest supported one is the
        // engine, and an older directory beside it is not a reason to refuse.
        let root = sample("157.0.2", None);
        let newer = root
            .join(PINNED_VERSION)
            .join("linux")
            .join("include");
        std::fs::create_dir_all(&newer).expect("a second distribution");
        std::fs::write(
            newer.join("cef_version.h"),
            format!(
                "#define CEF_VERSION \"{PINNED_VERSION}+g8900448+chromium-{PINNED_CHROMIUM_VERSION}\"\n"
            ),
        )
        .expect("a header");
        let Discovery::Versioned(distribution) = discover(&root) else {
            panic!("two headers are still a versioned distribution");
        };
        assert_eq!(distribution.cef.to_string(), PINNED_VERSION);
        assert_eq!(refusal(&root), None, "the supported release is the engine");
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn the_parts_answer_when_the_sentence_is_missing() {
        // A generated header that kept the parts and dropped `CEF_VERSION` is
        // still a version statement, and Chromium's four parts are its answer.
        let root = std::env::temp_dir().join(format!(
            "anansi-cef-parts-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        let include = root
            .join(PINNED_VERSION)
            .join("linux")
            .join("include");
        std::fs::create_dir_all(&include).expect("a temporary distribution");
        let mut cef = PINNED_VERSION.split('.');
        let mut chromium = PINNED_CHROMIUM_VERSION.split('.');
        std::fs::write(
            include.join("cef_version.h"),
            format!(
                "#define CEF_VERSION_MAJOR {}\n\
                 #define CEF_VERSION_MINOR {}\n\
                 #define CEF_VERSION_PATCH {}\n\
                 #define CHROME_VERSION_MAJOR {}\n\
                 #define CHROME_VERSION_MINOR {}\n\
                 #define CHROME_VERSION_BUILD {}\n\
                 #define CHROME_VERSION_PATCH {}\n",
                cef.next().expect("major"),
                cef.next().expect("minor"),
                cef.next().expect("patch"),
                chromium.next().expect("major"),
                chromium.next().expect("minor"),
                chromium.next().expect("build"),
                chromium.next().expect("patch"),
            ),
        )
        .expect("a header");
        let Discovery::Versioned(distribution) = discover(&root) else {
            panic!("the parts are a version");
        };
        assert_eq!(distribution.cef.to_string(), PINNED_VERSION);
        assert_eq!(
            distribution.chromium.map(|version| version.to_string()),
            Some(PINNED_CHROMIUM_VERSION.to_owned())
        );
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn a_library_without_a_header_is_present_and_not_refused() {
        // A release may ship the runtime without the C++ headers.  A missing
        // header is not evidence of an old engine, so the library is the finding
        // and the version is left unknown.
        let root = std::env::temp_dir().join(format!(
            "anansi-cef-runtime-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        let platform = root.join(PINNED_VERSION).join("linux");
        std::fs::create_dir_all(&platform).expect("a temporary distribution");
        std::fs::write(platform.join("libcef.so"), b"not a real library").expect("a file");
        let Discovery::Unversioned { root: found, .. } = discover(&root) else {
            panic!("a library without a header is still a distribution");
        };
        assert_eq!(found, root);
        assert_eq!(
            refusal(&root),
            None,
            "an unversioned library is not refused for its missing header"
        );
        std::fs::remove_dir_all(&root).ok();
    }
}
