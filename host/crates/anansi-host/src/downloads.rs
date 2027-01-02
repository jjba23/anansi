// anansi-host -- the downloads the host is writing, and the two ways to reach one.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The download table (M4-09).
//!
//! A download is host state.  The engine writes the file -- it is the process holding
//! the HTTP response -- and the host is the side that chose the file's name and
//! directory, that holds the record while the download runs, and that can open or
//! reveal the result on the desktop.  The core never resolves a path and never spawns
//! a program; it names a download by the id this table minted and reads
//! `download.progress` and `download.finished` events (README.md, the persistence).
//!
//! # One row per download, two events
//!
//! An [`DownloadUpdate`] from an engine adapter is applied to the row it names.  A
//! running one becomes a `download.progress` event, coalesced here by id so that a
//! fast transfer cannot grow the queue: only the newest byte count of one download is
//! worth drawing.  A terminal one becomes exactly one `download.finished` event and
//! makes every later report about that download a no-op, which is what keeps a row
//! that ended from looking alive again.
//!
//! # Opening is a program, not a service this module emulates
//!
//! `download.open` and `download.reveal` run the desktop's opener -- `xdg-open` unless
//! [`OPENER_VARIABLE`] names another program -- on the file or on its directory.  That
//! is the desktop's documented way to ask it to open something, not an emulation of a
//! missing platform service: `anansi-platform-linux` refuses to fake clipboard or
//! notification calls with a program of a different kind, and a browser whose download
//! feature stopped one step short of the file would be the same kind of disappointment.
//! The program is a value, so a test hands over `/bin/true` and proves the request was
//! made without a desktop ever appearing.

use std::fmt;
use std::path::{Path, PathBuf};
use std::process::Command;

use anansi_ipc::{ErrorBody, ErrorKind, EventName, Outgoing};
use anansi_view::{DownloadStatus, DownloadUpdate};
use serde_json::{Value, json};

/// The variable that names the program opening a download.
///
/// `xdg-open` is the default because it is the desktop's own dispatcher; a test or a
/// different desktop names another program here.  Empty means "not set", because a
/// variable set to nothing is a script's accident and not a program with no name.
pub const OPENER_VARIABLE: &str = "ANANSI_OPENER";

/// The program that opens a file when [`OPENER_VARIABLE`] names none.
pub const DEFAULT_OPENER: &str = "xdg-open";

/// The downloads one host process knows, newest first.
///
/// It is the browser's field, not the serving loop's, because the engine updates arrive
/// on the frame tick and the events leave on the same tick: one owner means a download
/// cannot be reported to two queues.  A host that restarts loses the table and keeps the
/// files -- downloads are not written to the derived index in this build, and the
/// release notes say so rather than implying a history that does not exist.
pub struct Downloads {
    /// The rows, newest first, so the table reads the way a person lists downloads.
    entries: Vec<DownloadUpdate>,
    /// The events waiting for the serving loop, oldest first.
    pending: Vec<Outgoing>,
    /// The program `open` and `reveal` run.
    opener: PathBuf,
    /// The extensions `open` refuses, as the core's policy named them.
    unsafe_extensions: Vec<String>,
}

/// The extensions anansi never hands to the desktop's opener, before a bundle.
///
/// The list is executable and installer formats, not every file a person might not
/// want: a browser that refused a PDF would be a browser that could not open its own
/// downloads.  It is the host's *default*, not its rule: the core compiles the same
/// list from `(anansi download)` into the policy bundle's downloads section and
/// [`Downloads::set_unsafe_extensions`] installs it, so the table a running session
/// applies is the core's (ADR-095).  What is left here is what a host with no core
/// yet uses, and a defence beside the core's sentence (M5-05): a clear refusal in
/// the core is not a lock on the opener.
pub const EXECUTABLE_EXTENSIONS: [&str; 16] = [
    "apk", "appimage", "bat", "cmd", "com", "deb", "dmg", "exe", "jar", "msi", "pkg", "ps1", "rpm",
    "scr", "sh", "vbs",
];

/// Whether `name` ends in an executable or installer extension.
///
/// The comparison is ASCII-case-insensitive, because a file system that ignores case
/// would run `SETUP.EXE` exactly as it runs `setup.exe`.  A trailing dot or space is
/// trimmed first, for the same reason: Windows ignores both.  A leading dot is a
/// hidden file's name and not an extension, so `.bashrc` does not become `bashrc`.
#[must_use]
pub fn is_executable_name(name: &str) -> bool {
    ends_in_any_of(name, EXECUTABLE_EXTENSIONS.iter().copied())
}

/// Whether `name` ends in one of `extensions`, by the rule above.
///
/// The extensions are the ones the table's current list holds: the core's, once a
/// policy bundle has been installed, and [`EXECUTABLE_EXTENSIONS`] before that.
fn ends_in_any_of<'a>(name: &str, extensions: impl Iterator<Item = &'a str>) -> bool {
    let trimmed = name.trim_end_matches(['.', ' ']);
    match trimmed.rsplit_once('.') {
        Some((stem, extension)) if !stem.is_empty() => extensions
            .into_iter()
            .any(|known| extension.eq_ignore_ascii_case(known)),
        _ => false,
    }
}

impl Downloads {
    /// An empty table whose opener is the environment's.
    #[must_use]
    pub fn new() -> Self {
        Self::with_opener(opener_program())
    }

    /// An empty table whose opener is `program`, for a test or a caller that knows.
    #[must_use]
    pub fn with_opener(program: impl Into<PathBuf>) -> Self {
        Self {
            entries: Vec::new(),
            pending: Vec::new(),
            opener: program.into(),
            unsafe_extensions: EXECUTABLE_EXTENSIONS
                .iter()
                .map(|known| (*known).to_owned())
                .collect(),
        }
    }

    /// Install the unsafe extension list the core's policy bundle named.
    ///
    /// The list is the core's `(anansi download)` rule; installing it replaces the
    /// host's default with the table a session actually runs on (ADR-095).  The
    /// rows already in the table stay: a download that finished before a reload is
    /// still a download the new list judges.
    pub fn set_unsafe_extensions(&mut self, extensions: impl IntoIterator<Item = String>) {
        self.unsafe_extensions = extensions.into_iter().collect();
    }

    /// The extensions the table refuses to open, as the core last named them.
    #[must_use]
    pub fn unsafe_extensions(&self) -> &[String] {
        &self.unsafe_extensions
    }

    /// Whether `name` ends in one of the table's unsafe extensions.
    #[must_use]
    pub fn never_opens(&self, name: &str) -> bool {
        ends_in_any_of(
            name,
            self.unsafe_extensions
                .iter()
                .map(std::string::String::as_str),
        )
    }

    /// Apply one engine report, queueing the event it becomes.
    ///
    /// A report for a download that already ended changes nothing: a late progress
    /// line describes work nobody is waiting for, and a second end would be a second
    /// `download.finished` for one download, which the protocol's reliability rule
    /// forbids.
    pub fn note(&mut self, update: DownloadUpdate) {
        let id = update.id().to_owned();
        let index = self.entries.iter().position(|entry| entry.id() == id);
        if let Some(index) = index
            && self.entries[index].status().is_terminal()
        {
            return;
        }
        let status = update.status();
        match index {
            Some(index) => self.entries[index] = update.clone(),
            None => self.entries.insert(0, update.clone()),
        }
        if status.is_terminal() {
            // A finished report is reliable: it is never replaced by a later one, and
            // the serving loop's outbox is told not to coalesce it.
            let finished = finished_event(&update);
            self.pending.push(finished);
        } else {
            let progress = progress_event(&update);
            self.pending.retain(|queued| {
                queued.name != EventName::DownloadProgress
                    || queued.payload.get("download").and_then(Value::as_str) != Some(id.as_str())
            });
            self.pending.push(progress);
        }
    }

    /// Take every event waiting for the serving loop, oldest first.
    pub fn take(&mut self) -> Vec<Outgoing> {
        std::mem::take(&mut self.pending)
    }

    /// Point the table's opener at `program`.
    ///
    /// It moves the program and keeps the rows: a caller that changes where opening goes
    /// is not a caller who forgot the downloads it already reports.
    pub fn set_opener(&mut self, program: impl Into<PathBuf>) {
        self.opener = program.into();
    }

    /// The download `id` as the table holds it, or `None`.
    #[must_use]
    pub fn get(&self, id: &str) -> Option<&DownloadUpdate> {
        self.entries.iter().find(|entry| entry.id() == id)
    }

    /// Every download, newest first.
    #[must_use]
    pub fn entries(&self) -> &[DownloadUpdate] {
        &self.entries
    }

    /// Check a `download.cancel` request and answer the id to cancel.
    ///
    /// `Ok(None)` means there is nothing to do: the download already ended, and the
    /// answer means it is over, which is what the caller wanted either way.  An id the
    /// table does not hold is refused by name -- a cancel for something that never
    /// started is a peer's mistake, not a state to guess at.
    ///
    /// # Errors
    ///
    /// [`ErrorKind::Malformed`] naming `download` for a request that names no download
    /// or names one this host does not have.
    pub fn begin_cancel(&self, params: &Value) -> Result<Option<String>, ErrorBody> {
        let id = download_id(params, "download.cancel")?;
        match self.get(&id) {
            None => Err(no_such_download(&id)),
            Some(entry) if entry.status().is_terminal() => Ok(None),
            Some(_) => Ok(Some(id)),
        }
    }

    /// Check a `download.open` or `download.reveal` request and answer the file.
    ///
    /// Only a completed download has a file worth opening: a running one is half
    /// written, and a cancelled or failed one is a partial file whose name promises
    /// more than it holds.  A completed download whose file is gone is refused too,
    /// because starting an opener on a missing path would report the desktop's own
    /// error instead of the browser's fact.
    ///
    /// A row the core restored from its downloads file carries an id minted by an
    /// earlier host process, so the core sends the row's `path` beside the id.  The
    /// table always wins when it holds the id; when it does not, the path is used
    /// after checking it is a file, so a restored row can be opened or revealed
    /// after a restart.  An id the host does not hold and no path beside it is the
    /// same named refusal as before.
    ///
    /// # Errors
    ///
    /// [`ErrorKind::Malformed`] with `download` as the reason, and a sentence naming
    /// which of those three cases it is.
    pub fn target(&self, params: &Value, method: &str) -> Result<PathBuf, ErrorBody> {
        let id = download_id(params, method)?;
        if let Some(entry) = self.get(&id) {
            match entry.status() {
                DownloadStatus::Completed => {}
                DownloadStatus::InProgress => {
                    return Err(ErrorBody::new(
                        ErrorKind::Malformed,
                        format!(
                            "{id} is still being written, so there is nothing to open yet; cancel it or wait for it to finish"
                        ),
                    )
                    .with_reason("download"));
                }
                status => {
                    return Err(ErrorBody::new(
                        ErrorKind::Malformed,
                        format!("{id} ended {status}, so it has no whole file to open"),
                    )
                    .with_reason("download"));
                }
            }
            let path = entry.path();
            if !path.is_file() {
                return Err(ErrorBody::new(
                    ErrorKind::Malformed,
                    format!("{id}'s file is gone: {}", path.display()),
                )
                .with_reason("download"));
            }
            return Ok(path.to_path_buf());
        }
        if let Some(value) = params.get("path") {
            let Some(text) = value.as_str().filter(|text| !text.is_empty()) else {
                return Err(ErrorBody::new(
                    ErrorKind::Malformed,
                    format!(
                        "{method} needs a non-empty path string for a download this host does not hold"
                    ),
                )
                .with_reason("download"));
            };
            let path = PathBuf::from(text);
            if !path.is_file() {
                return Err(ErrorBody::new(
                    ErrorKind::Malformed,
                    format!("the restored download's file is gone: {}", path.display()),
                )
                .with_reason("download"));
            }
            return Ok(path);
        }
        Err(no_such_download(&id))
    }

    /// Check a `download.open` request and answer the file to open.
    ///
    /// It is [`Downloads::target`] plus the one rule opening needs and revealing does
    /// not: an executable or installer file is never handed to the desktop's opener.
    /// The download still exists, and `download.reveal` can show it in the file
    /// manager, where the person decides what to do with it (M5-05).
    ///
    /// # Errors
    ///
    /// What [`Downloads::target`] answers, and [`ErrorKind::Malformed`] with
    /// `download` as the reason for an executable file.
    pub fn open_target(&self, params: &Value) -> Result<PathBuf, ErrorBody> {
        let path = self.target(params, "download.open")?;
        if let Some(name) = path.file_name().and_then(|name| name.to_str())
            && self.never_opens(name)
        {
            return Err(ErrorBody::new(
                ErrorKind::Malformed,
                format!(
                    "{} is an executable file, and anansi does not start one from a download; use download.reveal to show it in the file manager",
                    path.display()
                ),
            )
            .with_reason("download"));
        }
        Ok(path)
    }

    /// Open `path` with the table's opener, waiting for the opener to exit.
    ///
    /// It waits because a failed opener is a fact worth reporting and because opening
    /// a download is a human-scale command, not a frame path: the browser answers after
    /// the desktop has accepted the file instead of leaving a child behind.
    ///
    /// # Errors
    ///
    /// [`OpenError`] when the program cannot be started or exits non-zero.
    pub fn open(&self, path: &Path) -> Result<(), OpenError> {
        run_opener(&self.opener, path)
    }

    /// Show `path` in the desktop's file manager, by opening the directory it is in.
    ///
    /// # Errors
    ///
    /// [`OpenError::NoParent`] for a path with no directory, and [`OpenError`]'s two
    /// program failures.
    pub fn reveal(&self, path: &Path) -> Result<(), OpenError> {
        let directory = path.parent().ok_or_else(|| OpenError::NoParent {
            path: path.to_path_buf(),
        })?;
        run_opener(&self.opener, directory)
    }
}

impl Default for Downloads {
    fn default() -> Self {
        Self::new()
    }
}

/// The program the environment names, or [`DEFAULT_OPENER`].
#[must_use]
pub fn opener_program() -> PathBuf {
    std::env::var_os(OPENER_VARIABLE)
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(DEFAULT_OPENER))
}

/// The protocol's event for a download that is still being written.
///
/// The payload carries the fields and not the event's own name: [`Outgoing`] is the
/// fields of one event, and the encoder writes `"event"` from the name it was given.
/// `total` is present only when the engine knows the file's size, and `url` only when
/// the engine had an address worth showing, because both are the protocol's optional
/// fields and inventing a zero for either would be a number nothing supports.
fn progress_event(update: &DownloadUpdate) -> Outgoing {
    let path = update.path().to_string_lossy().into_owned();
    let mut payload = json!({
        "download": update.id(),
        "name": update.name(),
        "path": path,
        "received": update.received(),
    });
    if let Some(url) = update.url() {
        payload["url"] = json!(url);
    }
    if let Some(total) = update.total() {
        payload["total"] = json!(total);
    }
    Outgoing::new(EventName::DownloadProgress, payload)
}

/// The protocol's event for a download that has ended.
///
/// The status is one of the three the schema's `$defs.downloadStatus` names, never
/// `in-progress`: [`Downloads::note`] only builds this event for a terminal status.
fn finished_event(update: &DownloadUpdate) -> Outgoing {
    let path = update.path().to_string_lossy().into_owned();
    let mut payload = json!({
        "download": update.id(),
        "status": update.status().name(),
        "path": path,
    });
    if let Some(reason) = update.reason() {
        payload["reason"] = json!(reason);
    }
    Outgoing::new(EventName::DownloadFinished, payload)
}

/// The `download` a method's params name, or the refusal that says what was missing.
///
/// It is this module's own reader and not `browser.rs`'s because the two answer
/// different envelopes: this one always says `download`, which is the field the
/// protocol's three download methods carry.
fn download_id(params: &Value, method: &str) -> Result<String, ErrorBody> {
    params
        .get("download")
        .and_then(Value::as_str)
        .filter(|value| !value.is_empty())
        .map(str::to_owned)
        .ok_or_else(|| {
            ErrorBody::new(
                ErrorKind::Malformed,
                format!("{method} needs a download, and this request has none"),
            )
            .with_reason("download")
        })
}

/// The refusal for a download id this host does not hold.
fn no_such_download(id: &str) -> ErrorBody {
    ErrorBody::new(
        ErrorKind::Malformed,
        format!("the host has no download called {id}; download.progress names the ones it has"),
    )
    .with_reason("download")
}

/// Why opening or revealing a download failed.
#[derive(Debug)]
pub enum OpenError {
    /// The opener could not be started: the program is not installed.
    Spawn {
        /// The program that was asked for.
        program: String,
        /// What the operating system said.
        reason: String,
    },
    /// The opener ran and refused, with its exit status.
    Failed {
        /// The program that was asked for.
        program: String,
        /// The status it exited with.
        status: String,
    },
    /// The path has no directory to show.
    NoParent {
        /// The path that has no parent.
        path: PathBuf,
    },
}

impl fmt::Display for OpenError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Spawn { program, reason } => write!(
                formatter,
                "the desktop's opener {program} could not be started: {reason}"
            ),
            Self::Failed { program, status } => {
                write!(
                    formatter,
                    "the desktop's opener {program} exited with {status}"
                )
            }
            Self::NoParent { path } => write!(
                formatter,
                "{} has no directory to show; it is a path with no parent",
                path.display()
            ),
        }
    }
}

impl std::error::Error for OpenError {}

/// Run `program` on `path` and wait for it, mapping its two failures to one error.
fn run_opener(program: &Path, path: &Path) -> Result<(), OpenError> {
    let name = program.display().to_string();
    let status = Command::new(program)
        .arg(path)
        .status()
        .map_err(|error| OpenError::Spawn {
            program: name.clone(),
            reason: error.to_string(),
        })?;
    if status.success() {
        Ok(())
    } else {
        Err(OpenError::Failed {
            program: name,
            status: status.to_string(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::{
        Downloads, OpenError, finished_event, is_executable_name, no_such_download, progress_event,
    };
    use anansi_ipc::{ErrorKind, EventName};
    use anansi_view::{DownloadStatus, DownloadUpdate};
    use serde_json::{Value, json};

    /// One update at `path`, with the fields a test wants to assert.
    fn update(id: &str, status: DownloadStatus) -> DownloadUpdate {
        DownloadUpdate::new(id, "report.pdf", "/tmp/anansi-downloads/report.pdf")
            .with_url("https://example.org/report.pdf")
            .with_received(10)
            .with_total(20)
            .with_status(status)
    }

    /// A table with one running download already noted.
    fn table() -> (Downloads, Vec<anansi_ipc::Outgoing>) {
        let mut downloads = Downloads::with_opener("/bin/true");
        downloads.note(update("d1", DownloadStatus::InProgress));
        let events = downloads.take();
        (downloads, events)
    }

    #[test]
    fn a_running_download_is_one_coalesced_progress_event() {
        let mut downloads = Downloads::with_opener("/bin/true");
        downloads.note(update("d1", DownloadStatus::InProgress));
        downloads.note(update("d1", DownloadStatus::InProgress).with_received(15));
        let events = downloads.take();
        assert_eq!(
            events.len(),
            1,
            "one running download is one pending report"
        );
        assert_eq!(events[0].name, EventName::DownloadProgress);
        assert_eq!(events[0].payload["download"], "d1");
        assert_eq!(events[0].payload["received"], 15);
        assert_eq!(events[0].payload["total"], 20);
        assert_eq!(events[0].payload["name"], "report.pdf");
        assert_eq!(events[0].payload["url"], "https://example.org/report.pdf");
        assert_eq!(
            events[0].payload.get("event"),
            None,
            "the payload is the fields; the encoder writes the event's own name"
        );
        assert!(
            downloads.take().is_empty(),
            "draining twice hands over nothing twice"
        );
    }

    #[test]
    fn a_finished_download_is_exactly_one_reliable_event() {
        let (mut downloads, _) = table();
        downloads.note(update("d1", DownloadStatus::Completed));
        downloads.note(update("d1", DownloadStatus::Completed));
        let events = downloads.take();
        assert_eq!(events.len(), 1, "one download ends once");
        assert_eq!(events[0].name, EventName::DownloadFinished);
        assert_eq!(events[0].payload["status"], "completed");
        assert_eq!(
            events[0].payload.get("reason"),
            None,
            "a clean end has nothing to explain"
        );

        // A late progress report changes nothing, and a late end does not repeat.
        downloads.note(update("d1", DownloadStatus::InProgress).with_received(19));
        assert!(downloads.take().is_empty());
        assert_eq!(
            downloads.get("d1").map(DownloadUpdate::received),
            Some(10),
            "the ended row is not moved by a report that arrives after it"
        );
    }

    #[test]
    fn a_cancelled_download_carries_the_reason_the_engine_gave() {
        let (mut downloads, _) = table();
        downloads.note(
            update("d1", DownloadStatus::Cancelled)
                .with_reason("the browser asked the engine to cancel the download"),
        );
        let events = downloads.take();
        assert_eq!(events[0].payload["status"], "cancelled");
        assert_eq!(
            events[0].payload["reason"],
            "the browser asked the engine to cancel the download"
        );
    }

    #[test]
    fn the_table_refuses_the_extensions_the_core_named() {
        let mut downloads = Downloads::with_opener("/bin/true");
        assert!(
            downloads.never_opens("setup.exe"),
            "the default list refuses an executable before any bundle arrives"
        );
        downloads.set_unsafe_extensions(["runme".to_owned()]);
        assert!(
            downloads.never_opens("installer.runme"),
            "the installed list is the rule the table applies"
        );
        assert!(
            !downloads.never_opens("setup.exe"),
            "the default list is replaced rather than kept beside the core's"
        );
        assert_eq!(downloads.unsafe_extensions(), ["runme".to_owned()]);
    }

    #[test]
    fn the_table_lists_the_newest_download_first() {
        let mut downloads = Downloads::with_opener("/bin/true");
        downloads.note(update("d1", DownloadStatus::InProgress));
        downloads.note(update("d2", DownloadStatus::InProgress));
        assert_eq!(
            downloads
                .entries()
                .iter()
                .map(DownloadUpdate::id)
                .collect::<Vec<_>>(),
            ["d2", "d1"]
        );
    }

    #[test]
    fn a_cancel_names_a_running_download_and_is_a_no_op_once_it_ended() {
        let (mut downloads, _) = table();
        assert_eq!(
            downloads
                .begin_cancel(&json!({ "download": "d1" }))
                .expect("a running download can be cancelled"),
            Some("d1".to_owned())
        );
        downloads.note(update("d1", DownloadStatus::Completed));
        assert_eq!(
            downloads
                .begin_cancel(&json!({ "download": "d1" }))
                .expect("cancelling a download that ended is still the answer wanted"),
            None
        );
    }

    #[test]
    fn a_request_that_names_no_download_or_an_unknown_one_is_refused_by_name() {
        let (downloads, _) = table();
        let missing = downloads
            .begin_cancel(&json!({}))
            .expect_err("a cancel needs a download");
        assert_eq!(missing.kind(), ErrorKind::Malformed);
        assert_eq!(missing.reason.as_deref(), Some("download"));
        assert!(missing.message.contains("needs a download"));

        let unknown = downloads
            .begin_cancel(&json!({ "download": "d9" }))
            .expect_err("no download d9 exists");
        assert!(unknown.message.contains("no download called d9"));
        assert_eq!(unknown.reason.as_deref(), Some("download"));
        assert_eq!(no_such_download("d9").kind(), ErrorKind::Malformed);
    }

    #[test]
    fn only_a_completed_download_has_a_file_to_open() {
        let directory = std::env::temp_dir().join(format!(
            "anansi-host-downloads-{}-{}",
            std::process::id(),
            std::line!()
        ));
        let _ = std::fs::remove_dir_all(&directory);
        std::fs::create_dir_all(&directory).expect("the test directory is creatable");
        let file = directory.join("report.pdf");
        let path = file.to_string_lossy().into_owned();
        let mut downloads = Downloads::with_opener("/bin/true");
        downloads.note(
            DownloadUpdate::new("d1", "report.pdf", &path)
                .with_received(10)
                .with_total(20),
        );
        let running = downloads
            .target(&json!({ "download": "d1" }), "download.open")
            .expect_err("a running download has nothing to open");
        assert!(running.message.contains("still being written"));
        assert_eq!(running.reason.as_deref(), Some("download"));

        downloads.note(
            DownloadUpdate::new("d2", "report.pdf", &path)
                .with_status(DownloadStatus::Failed)
                .with_reason("a refused request"),
        );
        let failed = downloads
            .target(&json!({ "download": "d2" }), "download.reveal")
            .expect_err("a failed download has no whole file");
        assert!(failed.message.contains("ended failed"));

        downloads.note(
            DownloadUpdate::new("d3", "report.pdf", &path).with_status(DownloadStatus::Completed),
        );
        let gone = downloads
            .target(&json!({ "download": "d3" }), "download.open")
            .expect_err("the file was never written");
        assert!(gone.message.contains("file is gone"));

        std::fs::write(&file, b"a whole file").expect("the file is writable");
        downloads.note(
            DownloadUpdate::new("d4", "report.pdf", &path).with_status(DownloadStatus::Completed),
        );
        assert_eq!(
            downloads
                .target(&json!({ "download": "d4" }), "download.open")
                .expect("a completed download with its file has something to open"),
            file
        );
        let _ = std::fs::remove_dir_all(&directory);
    }

    #[test]
    fn a_restored_download_row_opens_by_its_path_when_the_host_does_not_hold_its_id() {
        let directory = std::env::temp_dir().join(format!(
            "anansi-host-restored-{}-{}",
            std::process::id(),
            std::line!()
        ));
        let _ = std::fs::remove_dir_all(&directory);
        std::fs::create_dir_all(&directory).expect("the test directory is creatable");
        let file = directory.join("restored.pdf");
        std::fs::write(&file, b"a whole file").expect("the file is writable");
        let path = file.to_string_lossy().into_owned();
        let downloads = Downloads::with_opener("/bin/true");

        assert_eq!(
            downloads
                .target(&json!({ "download": "d9", "path": &path }), "download.open")
                .expect("a restored row's file opens by its path"),
            file
        );
        assert_eq!(
            downloads
                .target(
                    &json!({ "download": "d9", "path": &path }),
                    "download.reveal"
                )
                .expect("and reveals by the same path"),
            file
        );
        let missing = directory.join("gone.pdf");
        let refused = downloads
            .target(
                &json!({ "download": "d9", "path": missing.to_string_lossy() }),
                "download.open",
            )
            .expect_err("a restored row whose file is gone is refused by name");
        assert!(refused.message.contains("file is gone"), "{refused:?}");
        assert_eq!(refused.reason.as_deref(), Some("download"));
        let malformed = downloads
            .target(&json!({ "download": "d9", "path": 7 }), "download.open")
            .expect_err("a path that is not a string is refused by name");
        assert!(malformed.message.contains("path string"), "{malformed:?}");

        let executable = directory.join("install.sh");
        std::fs::write(&executable, b"#!/bin/sh\n").expect("the file is writable");
        let refused = downloads
            .open_target(&json!({ "download": "d9", "path": executable.to_string_lossy() }))
            .expect_err("a restored executable download is still not opened");
        assert!(refused.message.contains("executable file"), "{refused:?}");
        let _ = std::fs::remove_dir_all(&directory);
    }

    #[test]
    fn an_executable_download_is_never_handed_to_the_opener() {
        assert!(is_executable_name("setup.exe"));
        assert!(is_executable_name("Setup.EXE"));
        assert!(is_executable_name("anansi.AppImage"));
        assert!(is_executable_name("install.sh "));
        assert!(is_executable_name("package.deb."));
        assert!(!is_executable_name("report.pdf"));
        assert!(!is_executable_name("archive.tar.gz"));
        assert!(
            !is_executable_name(".bashrc"),
            "a leading dot is a hidden file's name, not an extension"
        );
        assert!(!is_executable_name("README"));

        let directory = std::env::temp_dir().join(format!(
            "anansi-host-executable-{}-{}",
            std::process::id(),
            std::line!()
        ));
        let _ = std::fs::remove_dir_all(&directory);
        std::fs::create_dir_all(&directory).expect("the test directory is creatable");
        let file = directory.join("install.sh");
        std::fs::write(&file, b"#!/bin/sh\n").expect("the file is writable");
        let mut downloads = Downloads::with_opener("/bin/true");
        downloads.note(
            DownloadUpdate::new("d1", "install.sh", &file).with_status(DownloadStatus::Completed),
        );
        let refusal = downloads
            .open_target(&json!({ "download": "d1" }))
            .expect_err("an executable download is not opened");
        assert!(refusal.message.contains("executable file"));
        assert_eq!(refusal.reason.as_deref(), Some("download"));
        assert_eq!(
            downloads
                .target(&json!({ "download": "d1" }), "download.reveal")
                .expect("revealing the file is still allowed"),
            file
        );
        let _ = std::fs::remove_dir_all(&directory);
    }

    #[test]
    fn opening_runs_the_opener_on_the_file_and_reveal_on_its_directory() {
        // `/bin/true` accepts any argument, so a success proves the program ran and the
        // path was accepted; `/bin/false` proves a non-zero exit is reported as one.
        let directory = std::env::temp_dir().join(format!(
            "anansi-host-open-{}-{}",
            std::process::id(),
            std::line!()
        ));
        let _ = std::fs::remove_dir_all(&directory);
        std::fs::create_dir_all(&directory).expect("the test directory is creatable");
        let file = directory.join("report.pdf");
        std::fs::write(&file, b"a whole file").expect("the file is writable");

        let downloads = Downloads::with_opener("/bin/true");
        downloads
            .open(&file)
            .expect("a working opener opens the file");
        downloads
            .reveal(&file)
            .expect("and reveals the directory it is in");

        let refusing = Downloads::with_opener("/bin/false");
        assert!(matches!(
            refusing.open(&file),
            Err(OpenError::Failed { .. })
        ));
        let missing = Downloads::with_opener("/nonexistent/anansi-opener");
        assert!(matches!(missing.open(&file), Err(OpenError::Spawn { .. })));
        assert!(matches!(
            refusing.reveal(std::path::Path::new("/")),
            Err(OpenError::NoParent { .. })
        ));
        let _ = std::fs::remove_dir_all(&directory);
    }

    #[test]
    fn the_events_carry_the_protocols_optional_fields_only_when_they_are_known() {
        let bare = DownloadUpdate::new("d1", "a.bin", "/tmp/a.bin");
        let progress = progress_event(&bare);
        assert_eq!(
            progress.payload.get("url"),
            None,
            "an engine with no address sends no url"
        );
        assert_eq!(
            progress.payload.get("total"),
            None,
            "and one with no length sends no total"
        );
        assert_eq!(progress.payload["received"], 0);
        let finished = finished_event(&bare.clone().with_status(DownloadStatus::Completed));
        assert_eq!(finished.name, EventName::DownloadFinished);
        assert_eq!(
            finished.payload.get("reason"),
            None,
            "a completed download explains nothing"
        );
        assert_eq!(
            Value::from(finished.payload["path"].as_str().expect("a path string")),
            json!("/tmp/a.bin")
        );
    }
}
