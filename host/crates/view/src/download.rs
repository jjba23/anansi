// anansi-view -- the download value a control plane reports, and the names it may use.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! One download, as the host's control plane reports it (M4-09).
//!
//! A download is not a view event.  It outlives the page that started it, it can
//! finish while the tab that asked for it is closed, and the engine's own download
//! handler is a control-plane callback rather than a report from a rendering view.
//! So the value is its own type, here beside [`Engine`](crate::Engine), and the
//! two engine adapters that can write a file speak it: the host turns each update
//! into `download.progress` or `download.finished`, and the core only ever sees
//! those two events.
//!
//! # Why the name is decided here
//!
//! A page proposes a file name; a page must not decide where a file lands.  The
//! host takes the last component of the suggestion, rewrites everything a
//! filesystem refuses (separators, control characters, the Windows device names)
//! and resolves it under [`download_directory`], adding a number when the name is
//! taken.  [`safe_file_name`] is that rewrite, and it is a free function with its
//! own tests because it is the one rule in this feature that can be checked without
//! an engine, a window or a file: a name that came from a page is untrusted text.
//!
//! # What is not here
//!
//! No writing, no opening, no `Command`, no progress bar: the engine writes the
//! file (it is the thing already holding the HTTP response) and the platform crate
//! opens one.  This module is the value and the naming rule, exactly as the rest of
//! the crate is types and traits.

use std::ffi::OsString;
use std::fmt;
use std::path::{Path, PathBuf};

/// The environment variable that moves the download directory.
///
/// It exists for the same reason the other directory variables do: a test and a
/// packaged build must be able to say where a browser writes without changing a
/// person's `XDG_DOWNLOAD_DIR`.  Empty means "not set", because a variable set to
/// nothing is a script's accident and not a directory called nothing.
pub const DOWNLOAD_DIR_VARIABLE: &str = "ANANSI_DOWNLOAD_DIR";

/// The most bytes [`safe_file_name`] keeps, before the extension's own length.
///
/// Most filesystems accept 255 bytes for one component, and 200 leaves room for
/// the ` (12)` a duplicate adds and for a UTF-8 character whose bytes must not be
/// split.  A longer suggestion is truncated at a character boundary rather than
/// refused: a page with a long name still has a file worth downloading.
pub const MAX_NAME_BYTES: usize = 200;

/// The name a suggestion becomes when nothing usable is left of it.
pub const FALLBACK_NAME: &str = "download";

/// How a download ended, or that it has not.
///
/// `completed`, `cancelled` and `failed` are the three ends the protocol's
/// `$defs.downloadStatus` names; [`DownloadStatus::InProgress`] is the fourth
/// answer a *report* has and the wire does not: an update that is still writing is
/// a `download.progress` event, and only a terminal status becomes
/// `download.finished`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum DownloadStatus {
    /// The engine is writing the file.
    InProgress,
    /// The whole file is on disk.
    Completed,
    /// Somebody asked the engine to stop, and it did.
    Cancelled,
    /// The engine gave up: a refused request, a full disk, a broken connection.
    Failed,
}

impl DownloadStatus {
    /// Every status, in the order a report prints them.
    pub const ALL: [Self; 4] = [
        Self::InProgress,
        Self::Completed,
        Self::Cancelled,
        Self::Failed,
    ];

    /// The status's name on the wire, which is `protocol/schema.json`'s spelling.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::InProgress => "in-progress",
            Self::Completed => "completed",
            Self::Cancelled => "cancelled",
            Self::Failed => "failed",
        }
    }

    /// Whether this status ends the download.
    ///
    /// It is the one question a caller asks of a status: a terminal update is a
    /// `download.finished` event and a late progress report must not move it, and a
    /// non-terminal one is a `download.progress` event that may be coalesced.
    #[must_use]
    pub const fn is_terminal(self) -> bool {
        matches!(self, Self::Completed | Self::Cancelled | Self::Failed)
    }
}

impl fmt::Display for DownloadStatus {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.name())
    }
}

/// One report about one download, from an engine adapter to the host.
///
/// It is a value and not an event because the adapter's queue is not the wire:
/// [`crate::Engine`] speaks view events, and a download is a control-plane report
/// the host's download table turns into a protocol event.  The fields are the
/// protocol's, spelled the same way, so the mapping is a rename and not a
/// transformation; `path` is a [`PathBuf`] here because the host and the opener
/// act on a file, and the wire's string is what a person reads.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DownloadUpdate {
    id: String,
    url: Option<String>,
    name: String,
    path: PathBuf,
    received: u64,
    total: Option<u64>,
    status: DownloadStatus,
    reason: Option<String>,
}

impl DownloadUpdate {
    /// A download `id` that has begun writing `name` at `path`.
    ///
    /// The status starts [`DownloadStatus::InProgress`] with no bytes and no total,
    /// which is what an adapter knows at the moment it chooses the path: the engine
    /// has not read a byte yet and a response's length is not known until its
    /// headers are.  The builder methods below add what the next reports learn.
    #[must_use]
    pub fn new(id: impl Into<String>, name: impl Into<String>, path: impl Into<PathBuf>) -> Self {
        Self {
            id: id.into(),
            url: None,
            name: name.into(),
            path: path.into(),
            received: 0,
            total: None,
            status: DownloadStatus::InProgress,
            reason: None,
        }
    }

    /// The same report with the address the file came from.
    #[must_use]
    pub fn with_url(mut self, url: impl Into<String>) -> Self {
        self.url = Some(url.into());
        self
    }

    /// The same report with `received` bytes written.
    #[must_use]
    pub fn with_received(mut self, received: u64) -> Self {
        self.received = received;
        self
    }

    /// The same report knowing the whole file is `total` bytes.
    #[must_use]
    pub fn with_total(mut self, total: u64) -> Self {
        self.total = Some(total);
        self
    }

    /// The same report with another status.
    #[must_use]
    pub fn with_status(mut self, status: DownloadStatus) -> Self {
        self.status = status;
        self
    }

    /// The same report with the engine's sentence about why it ended.
    #[must_use]
    pub fn with_reason(mut self, reason: impl Into<String>) -> Self {
        self.reason = Some(reason.into());
        self
    }

    /// The id the host minted for this download.
    #[must_use]
    pub fn id(&self) -> &str {
        &self.id
    }

    /// The address the file came from, when the engine had one.
    #[must_use]
    pub fn url(&self) -> Option<&str> {
        self.url.as_deref()
    }

    /// The file's name after [`safe_file_name`] rewrote the page's suggestion.
    #[must_use]
    pub fn name(&self) -> &str {
        &self.name
    }

    /// Where the engine is writing the file.
    #[must_use]
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// How many bytes are written.
    #[must_use]
    pub const fn received(&self) -> u64 {
        self.received
    }

    /// How many bytes the whole file is, when the engine knows.
    #[must_use]
    pub const fn total(&self) -> Option<u64> {
        self.total
    }

    /// Whether the download is still being written or has ended, and how.
    #[must_use]
    pub const fn status(&self) -> DownloadStatus {
        self.status
    }

    /// The engine's sentence about the end, when it gave one.
    #[must_use]
    pub fn reason(&self) -> Option<&str> {
        self.reason.as_deref()
    }

    /// The share of the file written, from 0 to 1, when the total is known.
    ///
    /// It is the one number a progress bar needs, and it is derived rather than
    /// carried so that the two byte counts cannot disagree.  A total of zero is no
    /// share at all, which is why it answers `None` rather than a division.
    #[must_use]
    pub fn fraction(&self) -> Option<f64> {
        let total = self.total?;
        if total == 0 {
            return None;
        }
        #[allow(clippy::cast_precision_loss)]
        Some((self.received as f64 / total as f64).clamp(0.0, 1.0))
    }
}

/// The directory downloads are written to, from the environment.
///
/// The order is the platform's usual one: [`DOWNLOAD_DIR_VARIABLE`] first, then the
/// desktop's `XDG_DOWNLOAD_DIR`, then `$HOME/Downloads`, then a directory under the
/// temporary directory for a process with no home at all.  The last case is not a
/// fallback a person should meet, but a host that refused to download anything on a
/// machine without `HOME` would be a browser that cannot save a page because of
/// where it was started.
#[must_use]
pub fn download_directory() -> PathBuf {
    download_directory_from(|name| std::env::var_os(name))
}

/// [`download_directory`] over a lookup, so that its order is testable.
///
/// The argument is the same shape `std::env::var_os` has, which is what makes the
/// real call above a one-word adapter and the test below free of a process-wide
/// environment it would have to mutate.
#[must_use]
pub fn download_directory_from(lookup: impl Fn(&str) -> Option<OsString>) -> PathBuf {
    if let Some(directory) = lookup(DOWNLOAD_DIR_VARIABLE).filter(|value| !value.is_empty()) {
        return PathBuf::from(directory);
    }
    if let Some(directory) = lookup("XDG_DOWNLOAD_DIR").filter(|value| !value.is_empty()) {
        return PathBuf::from(directory);
    }
    if let Some(home) = lookup("HOME").filter(|value| !value.is_empty()) {
        return PathBuf::from(home).join("Downloads");
    }
    std::env::temp_dir().join("anansi-downloads")
}

/// Rewrite a page's suggested file name into one this browser will write.
///
/// The rules, in order, and each one a test below:
///
/// 1. only the last component survives, so `../../etc/passwd` is `passwd` and a
///    Windows path keeps its file;
/// 2. every control character and every character a filesystem refuses (`/`, `\`,
///    `:`, `*`, `?`, `"`, `<`, `>`, `|`) becomes `_`;
/// 3. leading and trailing dots and spaces go, which removes `.` and `..`, hidden
///    files and the trailing dot Windows strips for you;
/// 4. a Windows device name (`CON`, `NUL`, `COM1`, `LPT9`, with or without an
///    extension) is prefixed with `_`, because such a name is not a file there;
/// 5. an over-long name is cut at a UTF-8 boundary to [`MAX_NAME_BYTES`];
/// 6. nothing left is [`FALLBACK_NAME`].
///
/// The result is a name, never a path: the directory is
/// [`download_directory`]'s and the caller joins the two.
#[must_use]
pub fn safe_file_name(suggested: &str) -> String {
    let component = suggested.rsplit(['/', '\\']).next().unwrap_or(suggested);
    let mut name = String::with_capacity(component.len());
    for character in component.chars() {
        if character.is_control() || matches!(character, ':' | '*' | '?' | '"' | '<' | '>' | '|') {
            name.push('_');
        } else {
            name.push(character);
        }
    }
    let trimmed = name.trim_matches(['.', ' ']);
    let bounded = truncate_at_boundary(trimmed, MAX_NAME_BYTES);
    let trimmed = bounded.trim_end_matches(['.', ' ']);
    if trimmed.is_empty() {
        return FALLBACK_NAME.to_owned();
    }
    if is_device_name(trimmed) {
        return format!("_{trimmed}");
    }
    trimmed.to_owned()
}

/// The path a download called `name` may be written to under `directory`.
///
/// The first free name wins: `report.pdf`, then `report (1).pdf`, `report (2).pdf`
/// and so on.  A download never overwrites a file it did not create, which is the
/// rule that makes a page's suggestion harmless -- a page cannot replace a person's
/// document by proposing its name.  The number is inserted before the extension so
/// that the desktop still knows what the file is.
#[must_use]
pub fn unique_download_path(directory: &Path, name: &str) -> PathBuf {
    let first = directory.join(name);
    if !first.exists() {
        return first;
    }
    let (stem, extension) = split_extension(name);
    for number in 1..10_000_u32 {
        let candidate = directory.join(format!("{stem} ({number}){extension}"));
        if !candidate.exists() {
            return candidate;
        }
    }
    // Ten thousand files with one name in one directory is not a person; it is a
    // page trying to make listing the directory expensive.  The process's own id
    // still gives a free name without looping forever.
    directory.join(format!("{stem}-{}{extension}", std::process::id()))
}

/// Whether `name` is a device name Windows reserves, so that a file may not use it.
///
/// The check is on the stem and case-insensitive, because `NUL.txt` is as reserved
/// as `nul`.  A name that already begins with `_` is not checked: it is a name this
/// function (or the page) chose, and prefixing it again would be a second rewrite
/// of the same name.
fn is_device_name(name: &str) -> bool {
    const RESERVED: [&str; 22] = [
        "CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8",
        "COM9", "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
    ];
    let (stem, _) = split_extension(name);
    let stem = stem.to_ascii_uppercase();
    RESERVED.contains(&stem.as_str())
}

/// A name split into its stem and its extension, the extension keeping its dot.
///
/// A leading dot is part of the name and not an extension: `.bashrc` has no
/// extension, which is why the search for the dot stops at index one.
fn split_extension(name: &str) -> (&str, &str) {
    match name.rfind('.') {
        Some(index) if index > 0 => name.split_at(index),
        _ => (name, ""),
    }
}

/// The longest prefix of `text` that is at most `limit` bytes and ends a character.
fn truncate_at_boundary(text: &str, limit: usize) -> &str {
    if text.len() <= limit {
        return text;
    }
    let mut end = limit;
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    &text[..end]
}

#[cfg(test)]
mod tests {
    use super::{
        DownloadStatus, DownloadUpdate, MAX_NAME_BYTES, download_directory_from, safe_file_name,
        unique_download_path,
    };
    use std::ffi::OsString;
    use std::path::PathBuf;

    #[test]
    fn a_suggestion_keeps_only_its_last_component() {
        // The one rule that matters most: a page cannot choose a directory.
        assert_eq!(safe_file_name("../../etc/passwd"), "passwd");
        assert_eq!(safe_file_name("/etc/shadow"), "shadow");
        assert_eq!(safe_file_name("C:\\Users\\joe\\report.pdf"), "report.pdf");
        assert_eq!(safe_file_name(".."), "download");
        assert_eq!(safe_file_name("."), "download");
        assert_eq!(safe_file_name(""), "download");
        assert_eq!(safe_file_name("   "), "download");
    }

    #[test]
    fn the_characters_a_filesystem_refuses_are_rewritten() {
        assert_eq!(
            safe_file_name("a:b*c?d\"e<f>g|h.txt"),
            "a_b_c_d_e_f_g_h.txt"
        );
        assert_eq!(safe_file_name("tab\there.txt"), "tab_here.txt");
        assert_eq!(safe_file_name("line\nbreak.txt"), "line_break.txt");
        // A space inside a name is a name, not a defect.
        assert_eq!(
            safe_file_name("annual report 2026.pdf"),
            "annual report 2026.pdf"
        );
    }

    #[test]
    fn leading_dots_and_trailing_dots_and_spaces_go() {
        assert_eq!(safe_file_name(".bashrc"), "bashrc");
        assert_eq!(safe_file_name("report.pdf..."), "report.pdf");
        assert_eq!(safe_file_name("report.pdf   "), "report.pdf");
        assert_eq!(safe_file_name("...report.pdf..."), "report.pdf");
        assert_eq!(safe_file_name("..."), "download");
    }

    #[test]
    fn a_windows_device_name_is_prefixed_rather_than_kept() {
        for name in ["CON", "con", "NUL.txt", "Com1.log", "LPT9"] {
            let safe = safe_file_name(name);
            assert!(
                safe.starts_with('_'),
                "{name} is a device name on Windows and must be rewritten, got {safe}"
            );
        }
        // A name that merely contains one is an ordinary name.
        assert_eq!(safe_file_name("console.log"), "console.log");
        assert_eq!(safe_file_name("_CON"), "_CON");
    }

    #[test]
    fn a_long_name_is_cut_at_a_character_boundary() {
        let long = "é".repeat(MAX_NAME_BYTES);
        let safe = safe_file_name(&long);
        assert!(safe.len() <= MAX_NAME_BYTES, "the name is bounded in bytes");
        assert!(
            safe.chars().count() == MAX_NAME_BYTES / 2,
            "no character is split"
        );
        assert!(safe.chars().all(|character| character == 'é'));
    }

    #[test]
    fn a_taken_name_gets_a_number_before_its_extension() {
        let directory = std::env::temp_dir().join(format!(
            "anansi-view-download-{}-{}",
            std::process::id(),
            std::line!()
        ));
        let _ = std::fs::remove_dir_all(&directory);
        std::fs::create_dir_all(&directory).expect("the test directory must be creatable");
        assert_eq!(
            unique_download_path(&directory, "report.pdf"),
            directory.join("report.pdf"),
            "a free name is used as it is"
        );
        std::fs::write(directory.join("report.pdf"), b"first").expect("the file must be writable");
        assert_eq!(
            unique_download_path(&directory, "report.pdf"),
            directory.join("report (1).pdf"),
            "a taken name gets the first free number before its extension"
        );
        std::fs::write(directory.join("report (1).pdf"), b"second").expect("the file is writable");
        assert_eq!(
            unique_download_path(&directory, "report.pdf"),
            directory.join("report (2).pdf"),
            "and then the next one"
        );
        assert_eq!(
            unique_download_path(&directory, "README"),
            directory.join("README"),
            "a name with no extension is still a name"
        );
        let _ = std::fs::remove_dir_all(&directory);
    }

    #[test]
    fn the_download_directory_follows_the_variables_in_order() {
        let lookup = |values: Vec<(&'static str, &'static str)>| {
            move |name: &str| {
                values
                    .iter()
                    .find(|(key, _)| *key == name)
                    .map(|(_, value)| OsString::from(*value))
            }
        };
        assert_eq!(
            download_directory_from(lookup(vec![
                ("ANANSI_DOWNLOAD_DIR", "/tmp/explicit"),
                ("XDG_DOWNLOAD_DIR", "/tmp/xdg"),
                ("HOME", "/home/joe"),
            ])),
            PathBuf::from("/tmp/explicit"),
            "the browser's own variable wins"
        );
        assert_eq!(
            download_directory_from(lookup(vec![
                ("XDG_DOWNLOAD_DIR", "/tmp/xdg"),
                ("HOME", "/home/joe"),
            ])),
            PathBuf::from("/tmp/xdg"),
            "then the desktop's"
        );
        assert_eq!(
            download_directory_from(lookup(vec![("HOME", "/home/joe")])),
            PathBuf::from("/home/joe/Downloads"),
            "then the home directory's own Downloads"
        );
        assert!(
            download_directory_from(lookup(vec![])).ends_with("anansi-downloads")
                || download_directory_from(lookup(vec![])).is_absolute(),
            "a process with no home still has a directory"
        );
    }

    #[test]
    fn a_progress_report_says_what_is_written_and_how_much_is_left() {
        let update = DownloadUpdate::new("d1", "report.pdf", "/home/joe/Downloads/report.pdf")
            .with_url("https://example.org/report.pdf")
            .with_received(25)
            .with_total(100);
        assert_eq!(update.id(), "d1");
        assert_eq!(update.name(), "report.pdf");
        assert_eq!(update.url(), Some("https://example.org/report.pdf"));
        assert_eq!(
            update.path(),
            std::path::Path::new("/home/joe/Downloads/report.pdf")
        );
        assert_eq!(update.received(), 25);
        assert_eq!(update.total(), Some(100));
        assert_eq!(update.status(), DownloadStatus::InProgress);
        assert!(!update.status().is_terminal());
        assert!(
            (update.fraction().expect("a known total has a share") - 0.25).abs() < f64::EPSILON
        );
        assert_eq!(update.reason(), None);
    }

    #[test]
    fn a_total_of_zero_is_no_share_and_an_unknown_total_is_none() {
        let unknown = DownloadUpdate::new("d1", "a.bin", "/tmp/a.bin").with_received(10);
        assert_eq!(unknown.fraction(), None, "no total is no share");
        let zero = DownloadUpdate::new("d2", "b.bin", "/tmp/b.bin").with_total(0);
        assert_eq!(zero.fraction(), None, "a zero total is not a division");
        let over = DownloadUpdate::new("d3", "c.bin", "/tmp/c.bin")
            .with_received(200)
            .with_total(100);
        assert_eq!(over.fraction(), Some(1.0), "a share is inside 0..1");
    }

    #[test]
    fn the_three_ends_are_terminal_and_writing_is_not() {
        assert!(!DownloadStatus::InProgress.is_terminal());
        for status in [
            DownloadStatus::Completed,
            DownloadStatus::Cancelled,
            DownloadStatus::Failed,
        ] {
            assert!(status.is_terminal(), "{status} ends a download");
        }
        assert_eq!(
            DownloadStatus::ALL.map(DownloadStatus::name).as_slice(),
            ["in-progress", "completed", "cancelled", "failed"]
        );
    }
}
