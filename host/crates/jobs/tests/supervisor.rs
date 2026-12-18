// anansi-jobs -- the supervisor's tests, with real children.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M3-09's *done when*, in one sentence: "a fake job that hangs is cancelled
//! within a second and reports why".
//!
//! Every test here runs a real child (`sh`, printing what a job prints), because the
//! things being asserted are properties of processes: a line arriving through a pipe,
//! a child outliving a tick, a signal ending it, a clock passing a budget.  A fake
//! `Child` would prove the supervisor agrees with the test's idea of one.
//!
//! The children are `sh -c`, which is POSIX; the tree's first platform is Linux
//! (README.md, the roadmap) and the tests name that rather than pretending.

use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anansi_jobs::{Budget, JobEvent, Spec, Status, Supervisor};

/// The program the tests' children run.
const SHELL: &str = "sh";

/// A spec that runs `script` under `budget`, as the kind `probe`.
fn spec(script: &str, budget: Budget) -> Spec {
    Spec::new(
        "probe",
        SHELL,
        vec!["-c".to_string(), script.to_string()],
        budget,
    )
}

/// A budget generous enough that nothing in a test reaches it.
fn roomy() -> Budget {
    Budget::new(Duration::from_secs(30), 1_000_000)
}

/// The one `job.finished` in `events`, or a panic naming what came instead.
fn finished(events: &[JobEvent]) -> &JobEvent {
    let ends: Vec<&JobEvent> = events
        .iter()
        .filter(|event| matches!(event, JobEvent::Finished { .. }))
        .collect();
    assert_eq!(ends.len(), 1, "one job ends once: {events:?}");
    ends[0]
}

/// Tick until `stop` says so or `limit` passes, answering every event seen.
///
/// The wait is what a host's frame clock does with a supervisor; a test that slept
/// one fixed time would be either slow or flaky.
fn tick_until(
    supervisor: &mut Supervisor,
    limit: Duration,
    mut stop: impl FnMut(&[JobEvent]) -> bool,
) -> Vec<JobEvent> {
    let deadline = Instant::now() + limit;
    let mut seen = Vec::new();
    while Instant::now() < deadline {
        let events = supervisor.tick(Instant::now());
        seen.extend(events);
        if stop(&seen) {
            return seen;
        }
        std::thread::sleep(Duration::from_millis(5));
    }
    panic!("the job did not get there within {limit:?}: {seen:?}");
}

#[test]
fn a_job_that_exits_cleanly_reports_its_code_and_nothing_else() {
    let mut supervisor = Supervisor::new();
    let id = supervisor
        .start(spec("echo 'visited 12 urls'", roomy()), Instant::now())
        .expect("the child starts");
    assert!(supervisor.is_running(&id));
    let events = tick_until(&mut supervisor, Duration::from_secs(5), |events| {
        events
            .iter()
            .any(|event| matches!(event, JobEvent::Finished { .. }))
    });
    match finished(&events) {
        JobEvent::Finished {
            job,
            status,
            code,
            reason,
            ..
        } => {
            assert_eq!(job, &id);
            assert_eq!(*status, Status::Exited, "a zero exit is not a failure");
            assert_eq!(*code, Some(0));
            assert_eq!(*reason, None, "a clean exit has nothing to explain");
        }
        _ => unreachable!("finished() answers a Finished"),
    }
    assert!(!supervisor.is_running(&id), "a finished job is forgotten");
}

#[test]
fn a_children_progress_is_coalesced_to_its_newest_state() {
    let mut supervisor = Supervisor::new();
    let id = supervisor
        .start(
            spec(
                r#"echo '{"fraction":0.1,"urls":1}'
                   echo '{"fraction":0.5,"urls":7,"message":"half way"}'
                   echo '{"fraction":0.9,"urls":9}'
                   exec sleep 5"#,
                roomy(),
            ),
            Instant::now(),
        )
        .expect("the child starts");
    // One tick, after the child has had time to print: the three reports become one.
    let events = tick_until(&mut supervisor, Duration::from_secs(2), |events| {
        events
            .iter()
            .any(|event| matches!(event, JobEvent::Progress { .. }))
    });
    let progress: Vec<&JobEvent> = events
        .iter()
        .filter(|event| matches!(event, JobEvent::Progress { .. }))
        .collect();
    assert_eq!(
        progress.len(),
        1,
        "one progress per job per tick: {events:?}"
    );
    match progress[0] {
        JobEvent::Progress {
            job,
            kind,
            fraction,
            urls,
            ..
        } => {
            assert_eq!(job, &id);
            assert_eq!(kind, "probe");
            assert!((fraction - 0.9).abs() < 1e-9, "the newest fraction wins");
            assert_eq!(*urls, Some(9), "and the newest URL count");
        }
        _ => unreachable!(),
    }
    assert!(supervisor.cancel(&id), "the child is still running");
}

#[test]
fn a_job_that_hangs_is_cancelled_within_a_second_and_says_why() {
    let mut supervisor = Supervisor::new();
    let id = supervisor
        .start(
            spec("echo 'crawling'; exec sleep 30", roomy()),
            Instant::now(),
        )
        .expect("the child starts");
    let started = Instant::now();
    assert!(supervisor.cancel(&id), "the running job was signalled");
    let took = started.elapsed();
    assert!(
        took < Duration::from_secs(1),
        "cancel answers once the child is gone, and that took {took:?}"
    );
    assert!(
        !supervisor.is_running(&id),
        "and the job is no longer running"
    );
    let events = supervisor.tick(Instant::now());
    match finished(&events) {
        JobEvent::Finished {
            status,
            reason,
            code,
            ..
        } => {
            assert_eq!(
                *status,
                Status::Cancelled,
                "a cancellation is its own status"
            );
            assert_eq!(*code, None, "a killed child has no exit code");
            let reason = reason.as_deref().unwrap_or_default();
            assert!(
                reason.contains("SIGTERM"),
                "the reason names the signal it asked for: {reason}"
            );
        }
        _ => unreachable!(),
    }
    // A second cancel has nothing to do, and is not an error.
    assert!(!supervisor.cancel(&id));
}

#[test]
fn a_cancelled_job_can_catch_terminate_and_leave_a_finished_file() {
    let directory = std::env::temp_dir().join(format!(
        "anansi-jobs-term-{}-{}",
        std::process::id(),
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("the clock is after 1970")
            .as_nanos()
    ));
    std::fs::create_dir_all(&directory).expect("a temporary directory");
    let caught = directory.join("caught");
    let script = format!(
        "trap 'echo caught > {}' TERM; while :; do sleep 0.05; done",
        caught.display()
    );
    let mut supervisor = Supervisor::new();
    let id = supervisor
        .start(spec(&script, roomy()), Instant::now())
        .expect("the child starts");
    // The shell installs its trap before the loop; without this wait the signal
    // can arrive while the default action is still in force.
    std::thread::sleep(Duration::from_millis(200));
    assert!(supervisor.cancel(&id), "the running job was signalled");
    assert_eq!(
        std::fs::read_to_string(&caught).unwrap_or_default().trim(),
        "caught",
        "the child ran its own SIGTERM path before it was gone"
    );
    let _ = std::fs::remove_dir_all(&directory);
}

#[test]
fn a_job_that_passes_its_url_budget_is_stopped_and_says_which_budget() {
    let mut supervisor = Supervisor::new();
    let budget = Budget::new(Duration::from_secs(30), 3);
    let id = supervisor
        .start(
            spec(
                r#"echo '{"urls":2}'
                   echo '{"urls":4}'
                   exec sleep 30"#,
                budget,
            ),
            Instant::now(),
        )
        .expect("the child starts");
    let events = tick_until(&mut supervisor, Duration::from_secs(5), |events| {
        events
            .iter()
            .any(|event| matches!(event, JobEvent::Finished { .. }))
    });
    match finished(&events) {
        JobEvent::Finished { status, reason, .. } => {
            assert_eq!(*status, Status::Budget, "a budget is not a fault");
            let reason = reason.as_deref().unwrap_or_default();
            assert!(
                reason.contains("URL budget of 3") && reason.contains('4'),
                "the reason names the bound and the count: {reason}"
            );
        }
        _ => unreachable!(),
    }
    assert!(!supervisor.is_running(&id));
}

#[test]
fn a_job_that_passes_its_time_budget_is_stopped_and_says_so() {
    let mut supervisor = Supervisor::new();
    let budget = Budget::new(Duration::from_millis(200), 1_000);
    supervisor
        .start(spec("exec sleep 30", budget), Instant::now())
        .expect("the child starts");
    let events = tick_until(&mut supervisor, Duration::from_secs(5), |events| {
        events
            .iter()
            .any(|event| matches!(event, JobEvent::Finished { .. }))
    });
    match finished(&events) {
        JobEvent::Finished { status, reason, .. } => {
            assert_eq!(*status, Status::Budget);
            let reason = reason.as_deref().unwrap_or_default();
            assert!(
                reason.contains("time budget") && reason.contains("0 seconds"),
                "the reason names the clock: {reason}"
            );
        }
        _ => unreachable!(),
    }
}

#[test]
fn a_job_that_fails_carries_its_code_and_its_last_line() {
    let mut supervisor = Supervisor::new();
    supervisor
        .start(
            spec("echo 'no such page' >&2; exit 3", roomy()),
            Instant::now(),
        )
        .expect("the child starts");
    let events = tick_until(&mut supervisor, Duration::from_secs(5), |events| {
        events
            .iter()
            .any(|event| matches!(event, JobEvent::Finished { .. }))
    });
    match finished(&events) {
        JobEvent::Finished {
            status,
            code,
            reason,
            ..
        } => {
            assert_eq!(*status, Status::Failed);
            assert_eq!(*code, Some(3));
            let reason = reason.as_deref().unwrap_or_default();
            assert!(reason.contains("status 3"), "{reason}");
            assert!(
                reason.contains("no such page"),
                "the child's own line is the reason: {reason}"
            );
        }
        _ => unreachable!(),
    }
}

#[test]
fn a_program_that_cannot_start_is_an_error_not_an_id() {
    let mut supervisor = Supervisor::new();
    let missing = Spec::new(
        "probe",
        "/nonexistent/anansi-job-probe",
        Vec::new(),
        roomy(),
    );
    assert!(supervisor.start(missing, Instant::now()).is_err());
    assert!(supervisor.running().is_empty(), "no job was invented");
}
