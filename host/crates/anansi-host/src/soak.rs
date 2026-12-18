// anansi-host -- the soak's arithmetic (M7-02).
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! What a memory soak's samples mean: the baseline, the growth, the threshold
//! and the sentence that fails a run.
//!
//! The harness (`examples/soak.rs`) performs the navigations and reads the
//! resident set of the host's whole process tree from `/proc`; this module is the
//! part of M7-02 that can be tested without a browser.  It is deliberately the
//! only place the rule lives: a number a person compares two artifacts with and a
//! gate that fails a run must not compute growth two ways.
//!
//! # What the baseline is
//!
//! The first sample, taken after the views are open and warmed up.  Chromium
//! allocates its browser and renderer processes lazily, so a sample at
//! navigation zero is smaller than the steady state and would turn every warm-up
//! allocation into "leak".  The soak takes sample zero after its first batch of
//! navigations; the growth it reports is the drift from there, which is what a
//! leak looks like on top of a session that has already started.
//!
//! # The threshold
//!
//! 15% of the baseline's resident set, agreed for M7-02 and recorded in
//! `docs/quality.md` the performance chapter.  It is a percentage rather than a fixed size
//! because Chromium's baseline is the machine's and the build's; a run that
//! stays inside 15% is not growing without bound, and a run over it names the
//! growth instead of rounding it away.
//!
//! # Comparing two artifacts
//!
//! Both artifacts carry `samples` (at, rss_mib, processes) and the `verdict`
//! (`baseline`, `last`, `growth_mib`, `growth_percent`, `process_growth`,
//! `threshold_percent`, `within_budget`).  A regression is a `within_budget`
//! that flipped, or a growth that moved by more than a point; the per-sample
//! list is there so a person can see where it moved rather than only that it
//! did.

use std::fmt;

use serde::Serialize;

/// The growth a soak may show and still pass, in percent of its baseline.
///
/// Agreed for M7-02: fifteen percent of the baseline resident set across a
/// thousand navigations.  A run over it fails and names the growth.
pub const THRESHOLD_PERCENT: f64 = 15.0;

/// How much resident set a suspend round has to release, in MiB.
///
/// It is M1-10's rule for the 20-tab benchmark, reused here: a suspend that
/// releases less than this is not evidence that suspending a tab frees memory,
/// and the soak records the numbers either way.
pub const SUSPEND_RELEASE_MIB: f64 = 1.0;

/// One process-tree sample, taken after `at` navigations.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Sample {
    /// How many navigations had been performed when the sample was taken.
    pub at: usize,
    /// Resident set of the host's whole process tree, in MiB.
    pub rss_mib: f64,
    /// How many processes were in the tree.
    pub processes: usize,
}

/// One suspend-and-resume round: the tree before, while suspended, and after.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct SuspendResume {
    /// Which round this was, counting from one.
    pub round: usize,
    /// The tree before the background view was suspended.
    pub before: Sample,
    /// The tree while it was suspended.
    pub suspended: Sample,
    /// The tree after it was resumed and navigated again.
    pub resumed: Sample,
    /// What the suspend released, in MiB (before minus suspended).
    pub released_mib: f64,
}

impl SuspendResume {
    /// Build one round from its three samples.
    #[must_use]
    pub fn new(round: usize, before: Sample, suspended: Sample, resumed: Sample) -> Self {
        let released_mib = before.rss_mib - suspended.rss_mib;
        Self {
            round,
            before,
            suspended,
            resumed,
            released_mib,
        }
    }

    /// Whether the suspend released at least [`SUSPEND_RELEASE_MIB`].
    #[must_use]
    pub fn released_enough(&self) -> bool {
        self.released_mib >= SUSPEND_RELEASE_MIB
    }
}

/// What the samples say: the growth and whether it is inside the threshold.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Verdict {
    /// The first sample, which the growth is measured from.
    pub baseline: Sample,
    /// The last sample, which the growth is measured to.
    pub last: Sample,
    /// `last.rss_mib - baseline.rss_mib`, in MiB (negative when memory fell).
    pub growth_mib: f64,
    /// The growth as a percent of the baseline's resident set.
    pub growth_percent: f64,
    /// `last.processes - baseline.processes`.
    pub process_growth: i64,
    /// The threshold the growth was compared with.
    pub threshold_percent: f64,
    /// Whether `growth_percent` is inside the threshold.
    pub within_budget: bool,
}

impl Verdict {
    /// One line a person reads, naming the growth either way.
    ///
    /// It always says the baseline, the last sample, the growth in MiB and in
    /// percent, the process growth and the threshold: a failing run that said
    /// only "over budget" would leave a person unable to tell a leak from a
    /// machine that had less free memory.
    #[must_use]
    pub fn sentence(&self) -> String {
        self.sentence_over("navigations")
    }

    /// The same line, naming what the samples counted.
    ///
    /// The navigation soak counts navigations and the attach/destroy churn soak
    /// (M9-10) counts cycles; the numbers and the verdict are the same shape, and
    /// only the word a person reads changes.
    #[must_use]
    pub fn sentence_over(&self, unit: &str) -> String {
        let direction = if self.growth_mib >= 0.0 {
            "grew"
        } else {
            "fell"
        };
        let amount = self.growth_mib.abs();
        let processes = match self.process_growth {
            n if n > 0 => format!("+{n}"),
            n => n.to_string(),
        };
        let verdict = if self.within_budget {
            format!("within the {:.0}% threshold", self.threshold_percent)
        } else {
            format!("OVER the {:.0}% threshold", self.threshold_percent)
        };
        format!(
            "memory {direction} {amount:.1} MiB ({:.1}%) from {:.1} MiB to {:.1} MiB over {} {unit}, {} processes ({processes}), {verdict}",
            self.growth_percent.abs(),
            self.baseline.rss_mib,
            self.last.rss_mib,
            self.last.at,
            self.last.processes,
        )
    }
}

impl fmt::Display for Verdict {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(&self.sentence())
    }
}

/// Resident set size of one process, in KiB, from `/proc/<pid>/status`.
///
/// `None` when the process is gone or this platform has no `/proc`; a sample
/// built from that is a process that was not counted, not a zero-sized one.
#[must_use]
pub fn resident_kib(pid: u32) -> Option<u64> {
    let status = std::fs::read_to_string(format!("/proc/{pid}/status")).ok()?;
    status.lines().find_map(|line| {
        let rest = line.strip_prefix("VmRSS:")?;
        rest.split_whitespace().next()?.parse().ok()
    })
}

/// The direct children of one process, from `/proc/<pid>/task/<pid>/children`.
///
/// An empty list when the process is gone or the kernel does not publish that
/// file; a parent with no readable children is a tree that stops here.
#[must_use]
pub fn children_of(pid: u32) -> Vec<u32> {
    std::fs::read_to_string(format!("/proc/{pid}/task/{pid}/children"))
        .ok()
        .map(|text| {
            text.split_whitespace()
                .filter_map(|child| child.parse().ok())
                .collect()
        })
        .unwrap_or_default()
}

/// Add `pid` and every descendant's resident set and process count to `sample`.
fn accumulate_tree(pid: u32, sample: &mut Sample) {
    if let Some(kib) = resident_kib(pid) {
        sample.rss_mib += kib as f64 / 1024.0;
        sample.processes += 1;
    }
    for child in children_of(pid) {
        accumulate_tree(child, sample);
    }
}

/// A fresh sample of `pid`'s whole process tree, taken after `at` navigations.
///
/// This is the one place a memory soak reads `/proc`: the Chromium soak
/// (`examples/soak.rs`) and the WebKit budget harness (`examples/webkit_bench.rs`)
/// both sample the tree of the process that owns the engine, so the two artifacts
/// count the same thing and are compared with the same [`evaluate`].  An engine
/// that renders in child processes -- both do -- has its memory in the tree and
/// not only in its own resident set.
#[must_use]
pub fn sample_tree(pid: u32, at: usize) -> Sample {
    let mut sample = Sample {
        at,
        rss_mib: 0.0,
        processes: 0,
    };
    accumulate_tree(pid, &mut sample);
    sample
}

/// Measure the growth from the first sample to the last and compare it with
/// `threshold_percent`.
///
/// # Errors
///
/// A refusal when there are no samples, when a sample's resident set is not a
/// finite number, or when the threshold is negative: a verdict computed from a
/// broken sample would be a number nobody measured.
pub fn evaluate(samples: &[Sample], threshold_percent: f64) -> Result<Verdict, String> {
    let baseline = samples
        .first()
        .ok_or_else(|| "a soak needs at least one sample to judge".to_owned())?;
    let last = samples
        .last()
        .ok_or_else(|| "a soak needs at least one sample to judge".to_owned())?;
    for sample in samples {
        if !sample.rss_mib.is_finite() || sample.rss_mib < 0.0 {
            return Err(format!(
                "the sample at navigation {} is not a resident set: {} MiB",
                sample.at, sample.rss_mib
            ));
        }
    }
    if !threshold_percent.is_finite() || threshold_percent < 0.0 {
        return Err(format!(
            "the threshold is a non-negative percent, not {threshold_percent}"
        ));
    }
    let growth_mib = last.rss_mib - baseline.rss_mib;
    let growth_percent = if baseline.rss_mib > 0.0 {
        growth_mib / baseline.rss_mib * 100.0
    } else {
        0.0
    };
    Ok(Verdict {
        baseline: baseline.clone(),
        last: last.clone(),
        growth_mib,
        growth_percent,
        process_growth: last.processes as i64 - baseline.processes as i64,
        threshold_percent,
        within_budget: growth_percent <= threshold_percent,
    })
}

#[cfg(test)]
mod tests {
    use super::{
        SUSPEND_RELEASE_MIB, Sample, SuspendResume, THRESHOLD_PERCENT, evaluate, sample_tree,
    };

    fn at(navigation: usize, rss_mib: f64, processes: usize) -> Sample {
        Sample {
            at: navigation,
            rss_mib,
            processes,
        }
    }

    #[test]
    fn a_flat_run_is_a_pass_and_says_zero_growth() {
        let samples = [at(50, 400.0, 12), at(500, 400.0, 12), at(1000, 400.0, 12)];
        let verdict = evaluate(&samples, THRESHOLD_PERCENT).expect("a verdict");
        assert!(verdict.within_budget, "{}", verdict.sentence());
        assert!((verdict.growth_mib).abs() < f64::EPSILON);
        assert!((verdict.growth_percent).abs() < f64::EPSILON);
        assert_eq!(verdict.process_growth, 0);
        let sentence = verdict.sentence();
        assert!(sentence.contains("grew 0.0 MiB"), "{sentence}");
        assert!(sentence.contains("within the 15% threshold"), "{sentence}");
    }

    #[test]
    fn a_ten_percent_growth_is_inside_the_threshold() {
        let samples = [at(50, 400.0, 12), at(1000, 440.0, 13)];
        let verdict = evaluate(&samples, THRESHOLD_PERCENT).expect("a verdict");
        assert!(verdict.within_budget, "{}", verdict.sentence());
        assert!((verdict.growth_mib - 40.0).abs() < 1e-9);
        assert!((verdict.growth_percent - 10.0).abs() < 1e-9);
        assert_eq!(verdict.process_growth, 1);
        assert!(verdict.sentence().contains("+1"), "{}", verdict.sentence());
    }

    #[test]
    fn a_twenty_percent_growth_fails_and_names_the_numbers() {
        let samples = [at(50, 400.0, 12), at(1000, 480.0, 15)];
        let verdict = evaluate(&samples, THRESHOLD_PERCENT).expect("a verdict");
        assert!(!verdict.within_budget, "{}", verdict.sentence());
        let sentence = verdict.sentence();
        assert!(sentence.contains("grew 80.0 MiB"), "{sentence}");
        assert!(sentence.contains("(20.0%)"), "{sentence}");
        assert!(
            sentence.contains("from 400.0 MiB to 480.0 MiB"),
            "{sentence}"
        );
        assert!(
            sentence.contains("over 1000 navigations, 15 processes (+3)"),
            "{sentence}"
        );
        assert!(sentence.contains("OVER the 15% threshold"), "{sentence}");
    }

    #[test]
    fn a_release_is_a_pass_and_is_worded_as_falling() {
        let samples = [at(50, 500.0, 12), at(1000, 450.0, 11)];
        let verdict = evaluate(&samples, THRESHOLD_PERCENT).expect("a verdict");
        assert!(verdict.within_budget, "{}", verdict.sentence());
        assert!(verdict.growth_mib < 0.0);
        assert!(
            verdict.sentence().contains("fell 50.0 MiB"),
            "{}",
            verdict.sentence()
        );
        assert_eq!(verdict.process_growth, -1);
    }

    #[test]
    fn the_baseline_is_the_first_sample_and_the_last_is_the_judged_one() {
        let samples = [at(25, 300.0, 10), at(500, 420.0, 11), at(1000, 460.0, 11)];
        let verdict = evaluate(&samples, THRESHOLD_PERCENT).expect("a verdict");
        assert_eq!(verdict.baseline, samples[0]);
        assert_eq!(verdict.last, samples[2]);
        assert!(
            !verdict.within_budget,
            "300 -> 460 is over 15%: {}",
            verdict.sentence()
        );
        assert!((verdict.growth_mib - 160.0).abs() < 1e-9);
    }

    #[test]
    fn a_run_with_no_samples_or_a_broken_one_has_no_verdict() {
        assert!(evaluate(&[], THRESHOLD_PERCENT).is_err());
        let broken = [at(0, f64::NAN, 1)];
        assert!(evaluate(&broken, THRESHOLD_PERCENT).is_err());
        let negative = [at(0, -1.0, 1)];
        assert!(evaluate(&negative, THRESHOLD_PERCENT).is_err());
        let good = [at(0, 100.0, 1)];
        assert!(evaluate(&good, -1.0).is_err());
    }

    #[test]
    fn a_process_tree_sample_counts_the_process_it_starts_from() {
        let at = 50;
        let sample = sample_tree(std::process::id(), at);
        if sample.processes == 0 {
            // No `/proc`: the sample is empty by platform, not by arithmetic.
            eprintln!("soak: skip -- no readable /proc on this platform");
            return;
        }
        assert_eq!(sample.at, at);
        assert!(sample.processes >= 1, "the process itself is counted");
        assert!(
            sample.rss_mib > 0.0,
            "a running process has a resident set: {sample:?}"
        );
        assert!(
            sample_tree(u32::MAX, at).processes == 0,
            "a process that does not exist is not counted"
        );
    }

    #[test]
    fn a_suspend_round_reports_what_it_released_and_whether_that_is_enough() {
        let released = SuspendResume::new(1, at(0, 500.0, 12), at(0, 480.0, 10), at(0, 501.0, 12));
        assert!((released.released_mib - 20.0).abs() < 1e-9);
        assert!(released.released_enough());

        let nothing = SuspendResume::new(2, at(0, 500.0, 12), at(0, 499.5, 12), at(0, 500.0, 12));
        assert!(nothing.released_mib < SUSPEND_RELEASE_MIB);
        assert!(!nothing.released_enough());
    }
}
