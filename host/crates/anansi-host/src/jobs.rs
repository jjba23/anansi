// anansi-host -- the job table: which program a job kind runs, and the wire rules.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! `job.start` and `job.cancel` at the host (task M3-09).
//!
//! [`crate::serve`] answers the two methods and the frame clock publishes what the
//! children say.  This module is the part in between: it decodes the request, picks
//! the program a kind runs, and turns [`anansi_jobs::JobEvent`]s into the protocol's
//! `job.progress` and `job.finished` payloads.
//!
//! # Why the kind table is here
//!
//! A request carries a *kind* -- `crawl`, `check-bookmarks`, `import-history`,
//! `fetch-list` -- and never a command line (README.md, the IPC).  Otherwise a
//! compromised core, or a mode that talked to the socket, could run any program
//! the host's uid can: the table is the whole of the answer to "what may a job
//! be?".  A kind the table does not have is refused with `capability-missing`
//! naming it, which is the protocol's rule for anything this side cannot do,
//! rather than a guess.
//!
//! # What the kinds run today
//!
//! The launcher, with the subcommand its own CLI names: `anansi crawl --url URL`
//! (M6-06) plus the outline and `--sitemap-first` a request may add (M6-07),
//! `anansi check-bookmarks` (M4-07), `anansi import-history FILE` and
//! `anansi fetch-list` (issue #60).
//! A subcommand that does not exist yet fails with the launcher's usage sentence,
//! which is what a supervised job does with a program that cannot do the work.
//!
//! `ANANSI_LAUNCHER` names the program when the host was started from somewhere the
//! launcher is not beside (packaged trees, tests); the default is the executable
//! named `anansi` in the host's own directory, and then on `PATH`.

use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use anansi_ipc::{ErrorBody, ErrorKind, EventName, Value};
use anansi_jobs::{Budget, JobEvent, Spec, Supervisor};
use serde_json::{Map, json};

/// The variable that names the launcher a job kind runs.
pub const LAUNCHER_VARIABLE: &str = "ANANSI_LAUNCHER";

/// The kinds the table knows, and the arguments each one adds.
///
/// It is a table and not a match so that a report, a test and the refusal can all
/// read it; the order is the order a person sees them in.
const KINDS: [&str; 4] = ["crawl", "check-bookmarks", "import-history", "fetch-list"];

/// Whether `kind` is one this host has a program for.
#[must_use]
pub fn is_kind(kind: &str) -> bool {
    KINDS.contains(&kind)
}

/// The kinds this host knows, in the order it lists them.
#[must_use]
pub fn kinds() -> &'static [&'static str] {
    &KINDS
}

/// The program a job kind runs.
///
/// `ANANSI_LAUNCHER` wins; otherwise the `anansi` beside this executable; otherwise
/// the name on `PATH`.  A path that does not exist is not checked here: the spawn
/// is what reports it, with the operating system's sentence, which is more specific
/// than anything this function could say.
#[must_use]
pub fn launcher() -> PathBuf {
    if let Some(path) = std::env::var_os(LAUNCHER_VARIABLE) {
        return PathBuf::from(path);
    }
    if let Ok(executable) = std::env::current_exe()
        && let Some(directory) = executable.parent()
    {
        let beside = directory.join("anansi");
        if beside.is_file() {
            return beside;
        }
    }
    PathBuf::from("anansi")
}

/// The arguments a request's kind adds to the launcher.
///
/// The table below says what each kind takes and how it reaches the command line:
/// `crawl` needs the URL it starts from and may add an outline file and
/// `--sitemap-first`, `import-history` the file it reads, `check-bookmarks` the
/// file it reads and the file it writes, and `fetch-list` one or more newline-
/// separated `"URL = PATH"` source rows plus its timeout and byte cap.  An
/// argument the kind does not take is refused by name: a request that carried
/// `{"url": …}` to a link check meant something the host cannot honour, and
/// silently ignoring it would run a job about something else.
fn arguments(kind: &str, given: Option<&Map<String, Value>>) -> Result<Vec<String>, ErrorBody> {
    let empty = Map::new();
    let given = given.unwrap_or(&empty);
    let takes: &[Taken] = match kind {
        "crawl" => &CRAWL_TAKES,
        "import-history" => &IMPORT_HISTORY_TAKES,
        "check-bookmarks" => &CHECK_BOOKMARKS_TAKES,
        "fetch-list" => &FETCH_LIST_TAKES,
        _ => &[],
    };
    for name in given.keys() {
        if !takes.iter().any(|taken| taken.name == name.as_str()) {
            return Err(ErrorBody::new(
                ErrorKind::Malformed,
                format!("the {kind} job takes no argument named {name}"),
            ));
        }
    }
    let mut arguments = Vec::new();
    for taken in takes {
        let Some(value) = given.get(taken.name) else {
            if matches!(taken.shape, Shape::Value | Shape::Lines) {
                return Err(ErrorBody::new(
                    ErrorKind::Malformed,
                    format!("the {kind} job needs a {}", taken.name),
                ));
            }
            continue;
        };
        match taken.shape {
            Shape::Switch => {
                // The flag is bare, so the value only says whether to pass it: the
                // four words below are the protocol's "yes", and anything else is a
                // request that asked for nothing the host could run.
                if !value.as_str().is_some_and(is_on) {
                    return Err(ErrorBody::new(
                        ErrorKind::Malformed,
                        format!(
                            "the {kind} job's {} argument is 1, true, yes or on, not {value}",
                            taken.name
                        ),
                    ));
                }
                arguments.push(format!("--{}", taken.name));
            }
            Shape::Lines => match value.as_str() {
                // One protocol string carries a list of rows, and each non-empty
                // line becomes the same repeated flag a person would type.
                Some(text) => {
                    let rows: Vec<&str> = text
                        .lines()
                        .map(str::trim)
                        .filter(|row| !row.is_empty())
                        .collect();
                    if rows.is_empty() {
                        return Err(ErrorBody::new(
                            ErrorKind::Malformed,
                            format!("the {kind} job's {} argument names no rows", taken.name),
                        ));
                    }
                    for row in rows {
                        arguments.push(format!("--{}", taken.name));
                        arguments.push(row.to_string());
                    }
                }
                None => {
                    return Err(ErrorBody::new(
                        ErrorKind::Malformed,
                        format!("the {kind} job needs a {}", taken.name),
                    ));
                }
            },
            Shape::Value | Shape::OptionalValue => match value.as_str() {
                // Flags, not a bare pair: the launcher's subcommand parses its own
                // options, and `--file F` is what a person would type too.
                Some(text) => {
                    arguments.push(format!("--{}", taken.name));
                    arguments.push(text.to_string());
                }
                None if taken.shape == Shape::Value => {
                    return Err(ErrorBody::new(
                        ErrorKind::Malformed,
                        format!("the {kind} job needs a {}", taken.name),
                    ));
                }
                None => {}
            },
        }
    }
    Ok(arguments)
}

/// Whether a request's switch argument asked for on.
///
/// The protocol carries an argument as a string, and a caller has four ways to say
/// yes.  A host that guessed at the fifth would run a job about something else; a
/// core that is not asked at all reads the variable as off, which is the same fact
/// spelled once.
fn is_on(value: &str) -> bool {
    matches!(value, "1" | "true" | "yes" | "on")
}

/// How one of a kind's arguments reaches the launcher's command line.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Shape {
    /// A value, `--name VALUE`, that a request must carry.
    Value,
    /// A value, `--name VALUE`, that a request may leave out.
    OptionalValue,
    /// An on/off value that becomes the bare `--name` when it is on.
    Switch,
    /// A newline-separated list that becomes one `--name VALUE` per row.
    Lines,
}

/// One argument a request may carry, and the flag it becomes.
struct Taken {
    /// The name in the request, which is also the flag's name.
    name: &'static str,
    /// What a present value becomes.
    shape: Shape,
}

/// The arguments the `crawl` kind takes, in the order the launcher receives them
/// (M6-06, M6-07).
///
/// The seed is what a crawl cannot be without, the outline names the file it
/// writes, and `sitemap-first` asks the core to read the site's sitemap before it
/// walks, falling back to the walk when there is none.
const CRAWL_TAKES: [Taken; 3] = [
    Taken {
        name: "url",
        shape: Shape::Value,
    },
    Taken {
        name: "outline",
        shape: Shape::OptionalValue,
    },
    Taken {
        name: "sitemap-first",
        shape: Shape::Switch,
    },
];

/// The arguments the `import-history` kind takes: the file it reads.
const IMPORT_HISTORY_TAKES: [Taken; 1] = [Taken {
    name: "file",
    shape: Shape::Value,
}];

/// The arguments the `check-bookmarks` kind takes: the file it reads and the file
/// it writes.
const CHECK_BOOKMARKS_TAKES: [Taken; 2] = [
    Taken {
        name: "file",
        shape: Shape::OptionalValue,
    },
    Taken {
        name: "results",
        shape: Shape::OptionalValue,
    },
];

/// The arguments the `fetch-list` kind takes (issue #60): one or more
/// newline-separated `"URL = PATH"` source rows, the per-URL timeout in seconds
/// and the body size cap in bytes.
const FETCH_LIST_TAKES: [Taken; 3] = [
    Taken {
        name: "source",
        shape: Shape::Lines,
    },
    Taken {
        name: "timeout",
        shape: Shape::OptionalValue,
    },
    Taken {
        name: "max-bytes",
        shape: Shape::OptionalValue,
    },
];

/// The jobs this host is supervising, behind a lock because two things reach it: the
/// request handler (start, cancel) and the frame clock (tick).
pub struct Jobs {
    supervisor: Mutex<Supervisor>,
    /// The program a kind's subcommand is given to: the launcher in a real run, and
    /// whatever a test names, so the whole path can be driven without a checkout's
    /// launcher sitting beside the test binary.
    program: PathBuf,
}

impl std::fmt::Debug for Jobs {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        // A supervisor holds children and locks, which have no useful spelling; a
        // job table in a log is its running ids.
        match self.supervisor.lock() {
            Ok(supervisor) => write!(formatter, "Jobs({:?})", supervisor.running()),
            Err(_) => formatter.write_str("Jobs(<poisoned>)"),
        }
    }
}

impl Default for Jobs {
    fn default() -> Self {
        Self {
            supervisor: Mutex::new(Supervisor::new()),
            program: launcher(),
        }
    }
}

impl Jobs {
    /// A host with no jobs, running the launcher this host found.
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    /// A host with no jobs, running @var{program} for every kind.
    ///
    /// It is what a test uses to drive the whole path -- `job.start`, a real child, a
    /// `job.finished` -- without depending on where a checkout's launcher happens to
    /// be.  The kinds are still the table's: only the program changes.
    #[must_use]
    pub fn with_program(program: impl Into<PathBuf>) -> Self {
        Self {
            supervisor: Mutex::new(Supervisor::new()),
            program: program.into(),
        }
    }

    /// Answer `job.start`: spawn the kind's program and answer its id.
    ///
    /// # Errors
    ///
    /// `capability-missing` for a kind this host has no program for (the reason
    /// names the kind), `malformed` for a bad budget or an argument the kind does
    /// not take, and `failed` when the program cannot be started -- a job that never
    /// began has no id to supervise.
    pub fn start(&self, params: &Value) -> Result<Value, ErrorBody> {
        let object = params.as_object().ok_or_else(|| {
            ErrorBody::new(
                ErrorKind::Malformed,
                "job.start takes an object of parameters",
            )
        })?;
        let kind = object
            .get("kind")
            .and_then(Value::as_str)
            .filter(|kind| !kind.is_empty())
            .ok_or_else(|| ErrorBody::new(ErrorKind::Malformed, "job.start needs a kind"))?;
        if !is_kind(kind) {
            return Err(ErrorBody::new(
                ErrorKind::CapabilityMissing,
                format!("this host has no program for a job of kind {kind}"),
            )
            .with_reason("job"));
        }
        let budget = budget(object.get("budget"))?;
        let arguments = arguments(kind, object.get("arguments").and_then(Value::as_object))?;
        let mut supervisor = self
            .supervisor
            .lock()
            .map_err(|_| ErrorBody::new(ErrorKind::Malformed, "the job table is unusable"))?;
        let id = supervisor
            .start(
                Spec::new(kind, self.program.to_string_lossy(), arguments, budget),
                Instant::now(),
            )
            .map_err(|error| {
                ErrorBody::new(
                    ErrorKind::CapabilityMissing,
                    format!("the {kind} job could not be started: {error}"),
                )
                .with_reason("job")
            })?;
        Ok(json!({ "job": id }))
    }

    /// Answer `job.cancel`: signal the job and wait for its child to be gone.
    ///
    /// # Errors
    ///
    /// `malformed` for a request with no job id.  An id nobody is running is *not* an
    /// error: the caller wanted the job over, and it is.
    pub fn cancel(&self, params: &Value) -> Result<Value, ErrorBody> {
        let job = params
            .get("job")
            .and_then(Value::as_str)
            .filter(|job| !job.is_empty())
            .ok_or_else(|| ErrorBody::new(ErrorKind::Malformed, "job.cancel needs a job"))?;
        if let Ok(mut supervisor) = self.supervisor.lock() {
            supervisor.cancel(job);
        }
        Ok(json!({}))
    }

    /// Collect what the children have said since the last tick, as the payloads the
    /// core reads.
    ///
    /// A progress report is the newest per job (the crate coalesces), and the end is
    /// one per job; both carry the job's id and kind so a report read on its own
    /// says what it is about.
    #[must_use]
    pub fn tick(&self) -> Vec<(EventName, Value)> {
        let Ok(mut supervisor) = self.supervisor.lock() else {
            return Vec::new();
        };
        supervisor
            .tick(Instant::now())
            .into_iter()
            .map(payload)
            .collect()
    }
}

/// One job event as the event name and payload the protocol carries.
fn payload(event: JobEvent) -> (EventName, Value) {
    match event {
        JobEvent::Progress {
            job,
            kind,
            fraction,
            urls,
            message,
        } => {
            let mut object = Map::new();
            object.insert("event".to_string(), json!("job.progress"));
            object.insert("job".to_string(), json!(job));
            object.insert("kind".to_string(), json!(kind));
            object.insert("fraction".to_string(), json!(fraction));
            if let Some(urls) = urls {
                object.insert("urls".to_string(), json!(urls));
            }
            if let Some(message) = message {
                object.insert("message".to_string(), json!(message));
            }
            (EventName::JobProgress, Value::Object(object))
        }
        JobEvent::Finished {
            job,
            kind,
            status,
            code,
            reason,
        } => {
            let mut object = Map::new();
            object.insert("event".to_string(), json!("job.finished"));
            object.insert("job".to_string(), json!(job));
            object.insert("kind".to_string(), json!(kind));
            object.insert("status".to_string(), json!(status.as_str()));
            if let Some(code) = code {
                object.insert("code".to_string(), json!(code));
            }
            if let Some(reason) = reason {
                object.insert("reason".to_string(), json!(reason));
            }
            (EventName::JobFinished, Value::Object(object))
        }
    }
}

/// The budget a request carries: both bounds are required, because a job with no
/// clock could hang and one with no URL bound could fetch without end.
fn budget(value: Option<&Value>) -> Result<Budget, ErrorBody> {
    let object = value
        .and_then(Value::as_object)
        .ok_or_else(|| ErrorBody::new(ErrorKind::Malformed, "job.start needs a budget"))?;
    let seconds = object
        .get("seconds")
        .and_then(Value::as_u64)
        .filter(|seconds| (1..=86_400).contains(seconds))
        .ok_or_else(|| {
            ErrorBody::new(
                ErrorKind::Malformed,
                "a job's budget.seconds is a whole number from 1 through 86400",
            )
        })?;
    let urls = object
        .get("urls")
        .and_then(Value::as_u64)
        .filter(|urls| (1..=1_000_000).contains(urls))
        .ok_or_else(|| {
            ErrorBody::new(
                ErrorKind::Malformed,
                "a job's budget.urls is a whole number from 1 through 1000000",
            )
        })?;
    Ok(Budget::new(Duration::from_secs(seconds), urls))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The argv a request's `arguments` object decodes to.
    fn argv(kind: &str, given: Value) -> Result<Vec<String>, ErrorBody> {
        arguments(kind, given.as_object())
    }

    #[test]
    fn the_kind_table_is_the_one_a_report_lists() {
        assert_eq!(
            kinds(),
            ["crawl", "check-bookmarks", "import-history", "fetch-list"]
        );
        assert!(is_kind("crawl"));
        assert!(is_kind("fetch-list"));
        assert!(!is_kind("rm-rf"));
    }

    #[test]
    fn a_kind_this_host_does_not_have_is_refused_by_name() {
        let jobs = Jobs::new();
        let refusal = jobs
            .start(&json!({
                "kind": "teleport",
                "budget": { "seconds": 5, "urls": 5 }
            }))
            .expect_err("an unknown kind is refused");
        assert_eq!(refusal.kind, ErrorKind::CapabilityMissing);
        assert!(refusal.message.contains("teleport"), "{refusal:?}");
        assert_eq!(refusal.reason.as_deref(), Some("job"));
    }

    #[test]
    fn a_budget_is_required_and_bounded() {
        let jobs = Jobs::new();
        for budget in [
            json!({}),
            json!({ "seconds": 0, "urls": 1 }),
            json!({ "seconds": 1, "urls": 0 }),
            json!({ "seconds": 1 }),
            json!(null),
        ] {
            let refusal = jobs
                .start(&json!({ "kind": "crawl", "budget": budget }))
                .expect_err("a bad budget is refused");
            assert_eq!(refusal.kind, ErrorKind::Malformed, "{budget}");
        }
    }

    #[test]
    fn an_argument_a_kind_does_not_take_is_refused_by_field() {
        let jobs = Jobs::new();
        let refusal = jobs
            .start(&json!({
                "kind": "check-bookmarks",
                "arguments": { "url": "https://example.org/" },
                "budget": { "seconds": 5, "urls": 5 }
            }))
            .expect_err("a link check takes no url");
        assert_eq!(refusal.kind, ErrorKind::Malformed);
        assert!(refusal.message.contains("url"), "{refusal:?}");
    }

    #[test]
    fn a_crawl_job_passes_the_url_the_outline_and_the_sitemap_first_flag() {
        for on in ["1", "true", "yes", "on"] {
            assert_eq!(
                argv(
                    "crawl",
                    json!({
                        "url": "https://example.org/",
                        "outline": "/tmp/outline.scm",
                        "sitemap-first": on,
                    })
                )
                .expect("the arguments should decode"),
                [
                    "--url",
                    "https://example.org/",
                    "--outline",
                    "/tmp/outline.scm",
                    "--sitemap-first",
                ],
                "the seed, then the outline, then the bare flag"
            );
        }
    }

    #[test]
    fn a_crawl_job_with_only_a_url_passes_only_the_url() {
        assert_eq!(
            argv("crawl", json!({ "url": "https://example.org/" }))
                .expect("the arguments should decode"),
            ["--url", "https://example.org/"],
            "the two optional arguments leave no trace when they are absent"
        );
    }

    #[test]
    fn a_sitemap_first_value_that_is_not_a_yes_is_refused_by_name() {
        let refusal = argv(
            "crawl",
            json!({ "url": "https://example.org/", "sitemap-first": "maybe" }),
        )
        .expect_err("a switch has four words, and maybe is not one of them");
        assert_eq!(refusal.kind, ErrorKind::Malformed);
        assert!(refusal.message.contains("sitemap-first"), "{refusal:?}");
        assert!(
            argv(
                "crawl",
                json!({ "url": "https://x/", "sitemap": "out.xml" })
            )
            .expect_err("a crawl takes no sitemap argument")
            .message
            .contains("sitemap"),
            "an argument the kind does not take is still refused by name"
        );
    }

    #[test]
    fn a_fetch_list_job_passes_each_source_and_the_two_bounds() {
        assert_eq!(
            argv(
                "fetch-list",
                json!({
                    "source": "https://example.org/a.txt = /tmp/a.txt\nhttps://example.org/b.txt = /tmp/b.txt\n",
                    "timeout": "45",
                    "max-bytes": "2048",
                })
            )
            .expect("the fetch-list arguments should decode"),
            [
                "--source",
                "https://example.org/a.txt = /tmp/a.txt",
                "--source",
                "https://example.org/b.txt = /tmp/b.txt",
                "--timeout",
                "45",
                "--max-bytes",
                "2048",
            ],
            "one protocol string becomes one repeated flag per source row"
        );
    }

    #[test]
    fn a_fetch_list_job_needs_a_source_row_and_leaves_optional_bounds_out() {
        assert_eq!(
            argv(
                "fetch-list",
                json!({ "source": "https://example.org/a.txt = /tmp/a.txt" })
            )
            .expect("a source row is the one required argument"),
            ["--source", "https://example.org/a.txt = /tmp/a.txt"],
            "the timeout and cap leave no trace when absent"
        );
        for value in [
            json!({}),
            json!({ "source": "   \n  " }),
            json!({ "source": 7 }),
        ] {
            let refusal = argv("fetch-list", value.clone())
                .expect_err("a fetch-list job needs at least one source row");
            assert_eq!(refusal.kind, ErrorKind::Malformed, "{value}");
            assert!(refusal.message.contains("source"), "{refusal:?}");
        }
        assert!(
            argv(
                "fetch-list",
                json!({
                    "source": "https://example.org/a.txt = /tmp/a.txt",
                    "url": "https://example.org/"
                })
            )
            .expect_err("a fetch-list job takes no url argument")
            .message
            .contains("url"),
            "an argument the kind does not take is still refused by name"
        );
    }

    #[test]
    fn a_cancel_without_a_job_is_malformed_and_an_unknown_job_is_not() {
        let jobs = Jobs::new();
        assert_eq!(
            jobs.cancel(&json!({})).expect_err("no id").kind,
            ErrorKind::Malformed
        );
        assert!(
            jobs.cancel(&json!({ "job": "j99" })).is_ok(),
            "cancelling what is not running is the answer the caller wanted"
        );
    }

    #[test]
    fn a_progress_report_carries_the_fields_the_core_reads() {
        let (name, payload) = payload(JobEvent::Progress {
            job: "j1".to_string(),
            kind: "crawl".to_string(),
            fraction: 0.5,
            urls: Some(3),
            message: Some("three pages in".to_string()),
        });
        assert_eq!(name, EventName::JobProgress);
        assert_eq!(payload["job"], "j1");
        assert_eq!(payload["kind"], "crawl");
        assert_eq!(payload["fraction"], 0.5);
        assert_eq!(payload["urls"], 3);
        assert_eq!(payload["message"], "three pages in");
    }

    #[test]
    fn a_finished_report_carries_its_status_and_only_the_fields_it_has() {
        let (name, payload) = payload(JobEvent::Finished {
            job: "j2".to_string(),
            kind: "import-history".to_string(),
            status: anansi_jobs::Status::Budget,
            code: None,
            reason: Some("the URL budget of 10 ran out after 11 addresses".to_string()),
        });
        assert_eq!(name, EventName::JobFinished);
        assert_eq!(payload["status"], "budget");
        assert!(payload.get("code").is_none(), "a killed child has no code");
        assert!(
            payload["reason"]
                .as_str()
                .unwrap_or_default()
                .contains("URL budget"),
            "{payload}"
        );
    }
}
