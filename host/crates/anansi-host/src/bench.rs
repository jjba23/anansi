// anansi-host -- the histogram two benchmark artifacts are read from (M0-10, M9-09).
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The shape a benchmark's latency numbers have, and the percentile rule the
//! budget gate compares.
//!
//! `maak bench` (the walking-skeleton artifact, M0-10) and `maak bench-webkit`
//! (the WebKit budget artifact, M9-09) both write histograms and both are read by
//! `scripts/budget-gate.scm`, so the percentile arithmetic lives in one place:
//! two harnesses that computed p95 two ways would be two numbers with one name.
//!
//! # The percentile is nearest-rank
//!
//! With 300 samples, p95 is the 285th, which is the value a budget is about.
//! Interpolating between two samples would produce a number nobody measured.

use std::time::Duration;

use serde::Serialize;

/// A histogram: the values, and the three numbers a budget is written against.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Histogram {
    /// How many samples the histogram was built from.
    pub count: usize,
    /// The median, in milliseconds.
    pub p50_ms: f64,
    /// The 95th percentile, in milliseconds: the number a budget is about.
    pub p95_ms: f64,
    /// The 99th percentile, in milliseconds.
    pub p99_ms: f64,
    /// The largest sample, in milliseconds.
    pub max_ms: f64,
}

impl Histogram {
    /// Build the histogram from raw samples, in milliseconds.
    ///
    /// # Panics
    ///
    /// A histogram needs at least one sample, and every sample has to be a finite
    /// number: a percentile of nothing is not a measurement.
    #[must_use]
    pub fn of(mut samples: Vec<f64>) -> Self {
        assert!(!samples.is_empty(), "a histogram needs at least one sample");
        for sample in &samples {
            assert!(sample.is_finite(), "a histogram sample is finite");
        }
        samples.sort_by(|left, right| left.partial_cmp(right).expect("finite samples"));
        let at = |percentile: f64| {
            let rank = ((percentile / 100.0) * samples.len() as f64).ceil() as usize;
            samples[rank.clamp(1, samples.len()) - 1]
        };
        Self {
            count: samples.len(),
            p50_ms: at(50.0),
            p95_ms: at(95.0),
            p99_ms: at(99.0),
            max_ms: *samples.last().expect("not empty"),
        }
    }
}

/// Milliseconds, as a float, from a [`Duration`].
#[must_use]
pub fn elapsed_ms(duration: Duration) -> f64 {
    duration.as_secs_f64() * 1000.0
}

#[cfg(test)]
mod tests {
    use super::{Histogram, elapsed_ms};
    use std::time::Duration;

    #[test]
    fn the_percentiles_are_the_nearest_rank_values() {
        let samples: Vec<f64> = (1..=100).map(f64::from).collect();
        let histogram = Histogram::of(samples);
        assert_eq!(histogram.count, 100);
        assert!((histogram.p50_ms - 50.0).abs() < f64::EPSILON);
        assert!((histogram.p95_ms - 95.0).abs() < f64::EPSILON);
        assert!((histogram.p99_ms - 99.0).abs() < f64::EPSILON);
        assert!((histogram.max_ms - 100.0).abs() < f64::EPSILON);
    }

    #[test]
    fn an_unsorted_histogram_is_sorted_before_it_is_read() {
        let histogram = Histogram::of(vec![30.0, 10.0, 20.0]);
        assert!((histogram.p50_ms - 20.0).abs() < f64::EPSILON);
        assert!((histogram.max_ms - 30.0).abs() < f64::EPSILON);
        assert!((histogram.count as f64 - 3.0).abs() < f64::EPSILON);
    }

    #[test]
    fn a_duration_reads_as_milliseconds() {
        assert!((elapsed_ms(Duration::from_millis(25)) - 25.0).abs() < f64::EPSILON);
        assert!((elapsed_ms(Duration::from_micros(500)) - 0.5).abs() < f64::EPSILON);
    }
}
