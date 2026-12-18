// anansi-jobs -- supervised background children (M3-09).
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Supervision for the work a browser does *about* pages rather than to them: a
//! crawl, a link check, a history import (README.md, the event loop and the concurrency).
//!
//! # What this crate is
//!
//! A [`Supervisor`] starts a child process (`start`), watches what it says
//! (`tick`), stops it when the person or a budget says so (`cancel`), and answers
//! [`JobEvent`]s that the host puts on the wire as `job.progress` and
//! `job.finished`.  Nothing here evaluates Scheme, reads a page or knows what a
//! crawl is: a job is a program with a budget, and this crate is the part that
//! makes it supervised rather than merely spawned.
//!
//! # The three properties the milestone asks for
//!
//! *Coalesced progress.*  A child may print a line per URL and a crawl visits
//! thousands; the core needs the newest fraction and URL count, not the history.
//! `tick` therefore answers at most one `job.progress` per job, and a line that
//! arrives between two ticks replaces the one before it.  The events are the
//! schema's: coalescible progress, one reliable end.
//!
//! *A time and a URL budget.*  A job carries a [`Budget`], and the supervisor
//! enforces both: the clock is the host's (the process's own start instant plus
//! the budget), and the URL count is the child's, because only the child knows how
//! many addresses it visited.  Passing either bound cancels the child and says
//! *which* bound ran out -- `budget` is a status of its own so a caller does not
//! have to read a sentence to know whether a failure was a fault.
//!
//! *Cancellation by signal, and a wait.*  `cancel` signals the child and then waits
//! for it to be gone, so the answer to `job.cancel` means the process is over: a
//! caller that starts a replacement knows it is not running beside the old one.
//! The `job.finished` that follows says how it ended and why.
//!
//! # What is deliberately not here
//!
//! - *No threads per job for control.*  The supervisor polls (`try_wait`) on a
//!   tick the host already has, so there is no thread to join and no lock between a
//!   frame and a child.  The one thread a job does have reads its standard output,
//!   because a blocking pipe read cannot be polled without a runtime.
//! - *No process groups, no setsid, no sandbox.*  A job is an ordinary child of the
//!   host, unprivileged, with the host's environment minus nothing: the privacy
//!   work that hardens that is M5-05 and a threat-model review, not this task, and a
//!   half-built sandbox would be worse than an honest ordinary child.
//! - *No interpretation of a child's output beyond one line at a time.*  A line is
//!   JSON (`{"fraction":0.5,"urls":12,"message":"…"}`) or plain text, and plain text
//!   is a message and nothing else.
//!
//! The crate is portable Rust but its tests spawn `sh`, so they are POSIX tests;
//! the milestone's platforms are Linux first (README.md, the roadmap).

#![deny(missing_docs)]
#![deny(unsafe_op_in_unsafe_fn)]
#![forbid(unsafe_code)]

use std::collections::VecDeque;
use std::io::{BufRead, BufReader};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// How long a cancelled job has to run its own finish path before it is killed.
///
/// Two seconds is enough for a crawl to close its sitemap and write its outline;
/// a child that ignores SIGTERM is killed after it.
const STOP_GRACE: Duration = Duration::from_secs(2);

/// How long a budgeted job has to stop.  A budget is a hard bound, so its grace
/// is shorter than a person's cancel; the process still gets the chance to write
/// what it has.
const BUDGET_GRACE: Duration = Duration::from_millis(500);

/// What a job may spend before the supervisor stops it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Budget {
    /// The wall-clock budget.
    pub time: Duration,
    /// How many addresses the job may visit.
    pub urls: u64,
}

impl Budget {
    /// A budget of `time` and `urls`.
    #[must_use]
    pub fn new(time: Duration, urls: u64) -> Self {
        Self { time, urls }
    }
}

/// What the supervisor runs: a kind, a program, and the budget it must keep to.
///
/// The *host* builds this from a `job.start` request, because the kind-to-program
/// table is the host's policy (a request carries a kind, never a command line).
#[derive(Clone, Debug)]
pub struct Spec {
    /// What kind of job this is, as the protocol spells it.
    pub kind: String,
    /// The program to run.
    pub program: String,
    /// Its arguments.
    pub arguments: Vec<String>,
    /// What it may spend.
    pub budget: Budget,
}

impl Spec {
    /// A spec for `program` with `arguments`, running as `kind` under `budget`.
    #[must_use]
    pub fn new(
        kind: impl Into<String>,
        program: impl Into<String>,
        arguments: Vec<String>,
        budget: Budget,
    ) -> Self {
        Self {
            kind: kind.into(),
            program: program.into(),
            arguments,
            budget,
        }
    }
}

/// How a job ended.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Status {
    /// The child exited with status 0.
    Exited,
    /// The child exited with a non-zero status, or could not be waited for.
    Failed,
    /// The core, the user or the host asked it to stop.
    Cancelled,
    /// Its time or URL budget ran out.
    Budget,
}

impl Status {
    /// The status's name on the wire, exactly as the schema spells it.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Exited => "exited",
            Self::Failed => "failed",
            Self::Cancelled => "cancelled",
            Self::Budget => "budget",
        }
    }
}

/// What one job reports: progress while it runs, one end when it stops.
#[derive(Clone, Debug, PartialEq)]
pub enum JobEvent {
    /// A coalesced progress report.
    Progress {
        /// The job's id.
        job: String,
        /// The job's kind.
        kind: String,
        /// How far it says it has got, from 0 to 1.
        fraction: f64,
        /// How many addresses it has visited, when it said.
        urls: Option<u64>,
        /// One line about what it is doing, when it said anything.
        message: Option<String>,
    },
    /// The job is over.
    Finished {
        /// The job's id.
        job: String,
        /// The job's kind.
        kind: String,
        /// How it ended.
        status: Status,
        /// Its exit code, when it exited normally.
        code: Option<i32>,
        /// One sentence about why it ended.
        reason: Option<String>,
    },
}

impl JobEvent {
    /// The job's id.
    #[must_use]
    pub fn job(&self) -> &str {
        match self {
            Self::Progress { job, .. } | Self::Finished { job, .. } => job,
        }
    }

    /// The event's name on the wire.
    #[must_use]
    pub const fn name(&self) -> &'static str {
        match self {
            Self::Progress { .. } => "job.progress",
            Self::Finished { .. } => "job.finished",
        }
    }
}

/// One line the child printed, as the supervisor last read it.
#[derive(Clone, Debug, Default)]
struct Report {
    fraction: Option<f64>,
    urls: Option<u64>,
    message: Option<String>,
}

/// One line of a child's standard output, decoded.
///
/// A JSON object with the fields this crate reads is a structured report; anything
/// else is a message, taken verbatim.  A line is never an error: a child mid-crawl
/// that printed a warning is not a job that failed, and a supervisor that dropped
/// its output would be hiding the one thing a person wants to read.
fn decode_line(line: &str) -> Report {
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return Report::default();
    }
    if let Ok(value) = serde_json::from_str::<serde_json::Value>(trimmed)
        && let Some(object) = value.as_object()
    {
        let fraction = object
            .get("fraction")
            .and_then(serde_json::Value::as_f64)
            .filter(|fraction| (0.0..=1.0).contains(fraction));
        let urls = object.get("urls").and_then(serde_json::Value::as_u64);
        let message = object
            .get("message")
            .and_then(serde_json::Value::as_str)
            .map(str::to_string);
        if fraction.is_some() || urls.is_some() || message.is_some() {
            return Report {
                fraction,
                urls,
                message,
            };
        }
    }
    Report {
        fraction: None,
        urls: None,
        message: Some(trimmed.to_string()),
    }
}

/// The lines a child's reader thread has collected but the supervisor has not
/// taken yet.  A shared queue rather than a channel because the supervisor reads it
/// on its own tick and never blocks: a child that prints faster than the browser
/// ticks costs memory in this queue and nothing else.
type Lines = Arc<Mutex<VecDeque<String>>>;

/// Read everything the child has printed since the last call, keeping only the
/// newest report and remembering the last line it said.
fn absorb(job: &mut Running) {
    if let Ok(mut queued) = job.lines.lock() {
        while let Some(line) = queued.pop_front() {
            let report = decode_line(&line);
            if let Some(urls) = report.urls {
                job.urls = job.urls.max(urls);
            }
            if let Some(message) = &report.message {
                job.last_message = Some(message.clone());
            }
            job.pending = Some(report);
        }
    }
}

/// Wait -- briefly -- for the child's readers to reach end of file, so the last
/// line it wrote is part of the reason its end is reported with.
///
/// The wait is bounded because a grandchild can inherit the pipe and keep it open
/// after the supervised child is gone; a browser that waited forever for a line
/// that will never come would be a worse bug than a reason without it.
fn settle(job: &mut Running) {
    let deadline = Instant::now() + Duration::from_millis(250);
    loop {
        absorb(job);
        if job.readers_done.load(Ordering::SeqCst) >= job.readers {
            return;
        }
        if Instant::now() >= deadline {
            return;
        }
        std::thread::sleep(Duration::from_millis(1));
    }
}

/// One running job: its child, when it started, and what it has said.
struct Running {
    id: String,
    kind: String,
    child: Child,
    started: Instant,
    budget: Budget,
    lines: Lines,
    /// The newest report the child has made, waiting for the next tick.
    pending: Option<Report>,
    /// The highest URL count seen, which is what the URL budget is enforced
    /// against: a child that visits a thousand URLs and prints one line about each
    /// must be stopped even if two lines arrive in one tick.
    urls: u64,
    /// The last line the child printed, for the finished report's reason.
    last_message: Option<String>,
    /// How many reader threads this job has, and how many have reached end of
    /// file.  A child can exit before its reader thread has pushed the last line
    /// it wrote, so a finished report waits for these to agree -- bounded, because
    /// a grandchild holding the pipe open must not wedge the browser.
    readers: usize,
    readers_done: Arc<AtomicUsize>,
}

/// The supervisor: the running jobs, and the events they have produced.
#[derive(Default)]
pub struct Supervisor {
    running: Vec<Running>,
    events: VecDeque<JobEvent>,
    next_id: u64,
    /// The signal the supervisor sends to stop a job, as a name for the report.
    /// It asks with SIGTERM and kills only after a grace; the name in the report
    /// is the signal that was asked for, because that is the one a child's finish
    /// path saw.
    signal: &'static str,
}

impl Supervisor {
    /// A supervisor with no jobs.
    #[must_use]
    pub fn new() -> Self {
        Self {
            signal: "SIGTERM",
            ..Self::default()
        }
    }

    /// Start `spec` as a child and answer its id.
    ///
    /// The child's standard output and standard error are read by one thread that
    /// pushes lines into a queue the supervisor drains.  A child that cannot be
    /// started is an `Err`: the caller has no job to supervise, and inventing an id
    /// for a process that never existed would make `job.start` lie.
    ///
    /// # Errors
    ///
    /// The operating system's error from `spawn`, which a host turns into a
    /// `failed` finished report naming the program.
    pub fn start(&mut self, spec: Spec, now: Instant) -> std::io::Result<String> {
        self.next_id += 1;
        let id = format!("j{}", self.next_id);
        let mut child = Command::new(&spec.program)
            .args(&spec.arguments)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()?;
        let lines: Lines = Arc::new(Mutex::new(VecDeque::new()));
        let readers_done = Arc::new(AtomicUsize::new(0));
        let mut readers = 0;
        for stream in [
            child
                .stdout
                .take()
                .map(|out| Box::new(out) as Box<dyn std::io::Read + Send>),
            child
                .stderr
                .take()
                .map(|err| Box::new(err) as Box<dyn std::io::Read + Send>),
        ]
        .into_iter()
        .flatten()
        {
            readers += 1;
            let sink = Arc::clone(&lines);
            let done = Arc::clone(&readers_done);
            std::thread::spawn(move || {
                for line in BufReader::new(stream).lines() {
                    match line {
                        Ok(line) => {
                            if let Ok(mut queued) = sink.lock() {
                                queued.push_back(line);
                            }
                        }
                        Err(_) => break,
                    }
                }
                done.fetch_add(1, Ordering::SeqCst);
            });
        }
        self.running.push(Running {
            id: id.clone(),
            kind: spec.kind,
            child,
            started: now,
            budget: spec.budget,
            lines,
            pending: None,
            urls: 0,
            last_message: None,
            readers,
            readers_done,
        });
        Ok(id)
    }

    /// Whether `id` is running.
    #[must_use]
    pub fn is_running(&self, id: &str) -> bool {
        self.running.iter().any(|job| job.id == id)
    }

    /// The ids of the running jobs, oldest first.
    #[must_use]
    pub fn running(&self) -> Vec<&str> {
        self.running.iter().map(|job| job.id.as_str()).collect()
    }

    /// Stop `id` and wait for its child to be gone.
    ///
    /// Answers `true` when a running job was signalled, and `false` when there was
    /// nothing to stop -- a job that already finished, or an id nobody minted.  The
    /// `job.finished` that goes with the stop is queued for the next [`tick`], so a
    /// caller that answers `job.cancel` first still delivers the end.
    ///
    /// [`tick`]: Supervisor::tick
    pub fn cancel(&mut self, id: &str) -> bool {
        let Some(index) = self.running.iter().position(|job| job.id == id) else {
            return false;
        };
        {
            let job = &mut self.running[index];
            stop(&mut job.child, STOP_GRACE);
            // The wait in `stop` is what makes the answer true: a caller that
            // starts a replacement must not have two children on the same files.
            // A child the operating system cannot reap is a failed job, not a
            // hung host.
        }
        let job = self.running.remove(index);
        self.events.push_back(JobEvent::Finished {
            job: job.id,
            kind: job.kind,
            status: Status::Cancelled,
            code: None,
            reason: Some(format!("{} from the browser asked it to stop", self.signal)),
        });
        true
    }

    /// Collect what the children have said and what has become of them, and answer
    /// the events to publish.
    ///
    /// At most one `job.progress` per running job, carrying the newest report, and
    /// exactly one `job.finished` per job that ended.  A job that passes its time or
    /// URL budget is stopped here, and its finished report says which budget it was.
    pub fn tick(&mut self, now: Instant) -> Vec<JobEvent> {
        let mut ended: Vec<(usize, Status, Option<i32>, Option<String>)> = Vec::new();
        let mut progress: Vec<JobEvent> = Vec::new();
        for (index, job) in self.running.iter_mut().enumerate() {
            // Read what the child printed since the last tick, keeping only the
            // newest report and counting the URLs it named.
            absorb(job);
            let elapsed = now.saturating_duration_since(job.started);
            let over_urls = job.urls > job.budget.urls;
            let over_time = elapsed > job.budget.time;
            if over_urls || over_time {
                let reason = if over_urls {
                    format!(
                        "the URL budget of {} ran out after {} addresses",
                        job.budget.urls, job.urls
                    )
                } else {
                    format!(
                        "the time budget of {} seconds ran out",
                        job.budget.time.as_secs()
                    )
                };
                stop(&mut job.child, BUDGET_GRACE);
                ended.push((index, Status::Budget, None, Some(reason)));
                continue;
            }
            match job.child.try_wait() {
                Ok(Some(status)) => {
                    // The child is gone, but the line that says why may still be
                    // in the pipe: read to the end (bounded) before composing the
                    // reason, because "it exited with status 3" without the
                    // child's own sentence is the half of the answer a person
                    // needs.
                    settle(job);
                    let code = status.code();
                    let (overall, reason) = match code {
                        Some(0) => (Status::Exited, None),
                        Some(code) => (
                            Status::Failed,
                            Some(match &job.last_message {
                                Some(message) => format!("it exited with status {code}: {message}"),
                                None => format!("it exited with status {code}"),
                            }),
                        ),
                        None => (
                            Status::Failed,
                            Some(match &job.last_message {
                                Some(message) => {
                                    format!("a signal ended it before it was asked: {message}")
                                }
                                None => "a signal ended it before it was asked".to_string(),
                            }),
                        ),
                    };
                    ended.push((index, overall, code, reason));
                }
                Ok(None) => {
                    let fraction = match job.pending.as_ref().and_then(|report| report.fraction) {
                        Some(fraction) => fraction,
                        // No estimate from the child: the share of the time budget
                        // it has spent is the honest guess, and it is what makes a
                        // silent job's bar move.
                        None => {
                            let total = job.budget.time.as_secs_f64();
                            if total > 0.0 {
                                (elapsed.as_secs_f64() / total).min(1.0)
                            } else {
                                0.0
                            }
                        }
                    };
                    if let Some(report) = job.pending.take() {
                        progress.push(JobEvent::Progress {
                            job: job.id.clone(),
                            kind: job.kind.clone(),
                            fraction,
                            urls: report.urls,
                            message: report.message,
                        });
                    } else if job.urls > 0 {
                        // A tick that read lines but found no report still moved the
                        // URL count, and a bar that stops moving looks stuck.
                        progress.push(JobEvent::Progress {
                            job: job.id.clone(),
                            kind: job.kind.clone(),
                            fraction,
                            urls: Some(job.urls),
                            message: None,
                        });
                    }
                }
                Err(_) => {
                    ended.push((
                        index,
                        Status::Failed,
                        None,
                        Some("the child could not be waited for".to_string()),
                    ));
                }
            }
        }
        // Remove the jobs that ended, newest index first so the earlier ones keep
        // their positions while they are being removed.
        ended.sort_by_key(|(index, ..)| std::cmp::Reverse(*index));
        for (index, status, code, reason) in ended {
            let job = self.running.remove(index);
            self.events.push_back(JobEvent::Finished {
                job: job.id,
                kind: job.kind,
                status,
                code,
                reason,
            });
        }
        let mut events: Vec<JobEvent> = progress;
        events.extend(self.events.drain(..));
        events
    }

    /// The events that have been produced but not yet answered by a [`tick`].
    ///
    /// A host that has no tick yet (or a test) reads them here; a `job.finished`
    /// waits in this queue until it is delivered, which is what makes the end
    /// reliable.
    ///
    /// [`tick`]: Supervisor::tick
    #[must_use]
    pub fn pending(&self) -> Vec<JobEvent> {
        self.events.iter().cloned().collect()
    }
}

/// Ask `child` to stop, give it `grace`, and kill it if it is still there.
///
/// SIGTERM is what lets a crawl close its sitemap and write the pages it has;
/// SIGKILL is the fallback for a child that ignores it.  `std` can only send
/// SIGKILL through `Child::kill`, so the terminate request goes through the
/// POSIX `kill` program.  If that program is absent the child is killed at once,
/// which is the old behaviour and still leaves no orphan.
fn stop(child: &mut Child, grace: Duration) {
    let pid = child.id();
    let asked = Command::new("kill")
        .arg("-TERM")
        .arg(pid.to_string())
        .status()
        .map(|status| status.success())
        .unwrap_or(false);
    if asked {
        let deadline = Instant::now() + grace;
        loop {
            match child.try_wait() {
                Ok(Some(_)) => return,
                Ok(None) if Instant::now() < deadline => {
                    std::thread::sleep(Duration::from_millis(25));
                }
                _ => break,
            }
        }
    }
    let _ = child.kill();
    let _ = child.wait();
}
