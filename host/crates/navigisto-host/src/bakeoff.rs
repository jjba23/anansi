// navigisto-host -- the backend bake-off M0-11 asks for.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The `native` vs `texture` bake-off (README.org, Section 11, M0-11).
//!
//! M0-11 asks for the same workload through both display backends and for the
//! numbers and the chosen default to be written into ADR-034.  This module is
//! the measurement half: it drives both backends through [`ViewBackend`] with
//! the scripted engine, records the cost of the seam each one owns (attach,
//! present, and the two input fast paths), reports both capability sets side by
//! side, and counts the tree's own size.
//!
//! # What this measures, and what it does not
//!
//! The backends of M0-05 are seams over a recording surface: `native` will own a
//! child surface and `texture` a composited texture, and neither body exists yet
//! (M0-05's documentation marks where each goes).  So what this measures is the
//! *contract's* cost -- the bookkeeping a real body adds to, not the renderer's
//! -- and the artifact says so, because a number that is not a renderer's must
//! not be read as one.  The engine-side numbers (first paint, key-to-page,
//! video pacing) come from the real Chromium probe (`maak cef`), because they
//! belong to the engine and are shared by both display arms.
//!
//! The capability matrix is the part of this report that *is* a verdict rather
//! than a cost: the two backends answer the eight capabilities of README.org,
//! Section 3.3 differently, and the differences (damage rectangles, GPU import,
//! per-view scale) are what ADR-034's default is decided on.
//!
//! # What is never here
//!
//! No policy and no engine choice: the script is the double's, the backend is
//! handed in, and the measurement stops.  No Guile, no HTML, no pixels, no OS
//! conditional (invariant 12), and no file written outside the report
//! directory that `run` is given.

use std::path::{Path, PathBuf};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use serde::Serialize;

use navigisto_engine_mock::{MockEngine, Page, Script};
use navigisto_view::{
    BackendCapabilities, Capability, Damage, Frame, FrameSerial, KeyEvent, Rect, Scale, Size,
    ViewBackend, ViewId, WheelEvent,
};

/// How many frames each backend presents.
const FRAMES: usize = 300;

/// How many key events each backend forwards.
const KEYS: usize = 300;

/// How many wheel events each backend forwards.
const WHEELS: usize = 300;

/// A histogram: the samples reduced to the numbers a budget is written against.
#[derive(Clone, Debug, Serialize)]
pub struct Histogram {
    /// How many samples the percentiles were taken from.
    pub count: usize,
    /// Median, in milliseconds.
    pub p50_ms: f64,
    /// 95th percentile, in milliseconds.
    pub p95_ms: f64,
    /// 99th percentile, in milliseconds.
    pub p99_ms: f64,
    /// The slowest sample, in milliseconds.
    pub max_ms: f64,
}

impl Histogram {
    /// Reduce raw millisecond samples, using the nearest-rank percentile.
    ///
    /// Nearest-rank is the honest one for a budget: with 300 samples p95 is the
    /// 285th, a value that was actually measured, never an interpolation
    /// between two values that were.
    ///
    /// # Panics
    ///
    /// Panics on an empty sample set: a histogram of nothing is a measurement
    /// that did not happen, and reporting one as zero would be a fiction.
    #[must_use]
    pub fn of(mut samples: Vec<f64>) -> Self {
        assert!(!samples.is_empty(), "a histogram needs a sample");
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
            max_ms: *samples.last().expect("checked above"),
        }
    }
}

/// One backend's seam costs.
#[derive(Clone, Debug, Serialize)]
pub struct Seam {
    /// Which backend this is: `native` or `texture`.
    pub backend: String,
    /// How long `attach` took, in milliseconds.
    pub attach_ms: f64,
    /// Per-present cost.
    pub present: Histogram,
    /// Per-key-event forwarding cost, which is the input fast path.
    pub key: Histogram,
    /// Per-wheel-event forwarding cost.
    pub wheel: Histogram,
}

/// One capability, both backends' answers to it, and each one's reason.
#[derive(Clone, Debug, Serialize)]
pub struct CapabilityRow {
    /// The capability's report name (`damage-rects`, `gpu-import`, ...).
    pub capability: &'static str,
    /// `native`'s one-word answer.
    pub native: &'static str,
    /// `native`'s sentence, when the answer is not `yes`.
    pub native_reason: Option<&'static str>,
    /// `texture`'s one-word answer.
    pub texture: &'static str,
    /// `texture`'s sentence, when the answer is not `yes`.
    pub texture_reason: Option<&'static str>,
}

impl CapabilityRow {
    /// Both answers agree that the capability is there.
    #[must_use]
    pub fn both_yes(&self) -> bool {
        self.native == "yes" && self.texture == "yes"
    }
}

/// The tree's own size, the last two columns of M0-11's list.
#[derive(Clone, Debug, Serialize)]
pub struct Facts {
    /// Lines of Rust under `host/crates/`.
    pub host_loc: usize,
    /// Lines of Scheme under `core/` (the policy side, for scale).
    pub core_loc: usize,
    /// Lines of Rust in the two view backend crates together.
    pub backends_loc: usize,
    /// The built host binary's size in bytes, when it is there.
    pub host_binary_bytes: Option<u64>,
}

/// The whole bake-off artifact.
#[derive(Clone, Debug, Serialize)]
pub struct Artifact {
    /// When the measurement was taken.
    pub generated_at_unix: u64,
    /// Which host produced it.
    pub host: String,
    /// One entry per backend, in `native`, `texture` order.
    pub backends: Vec<Seam>,
    /// The capability matrix, in [`Capability::ALL`]'s order.
    pub capabilities: Vec<CapabilityRow>,
    /// Size facts.
    pub facts: Facts,
    /// What this run did not measure, and what would measure it.
    pub gaps: Vec<String>,
}

/// Milliseconds from a [`Duration`](std::time::Duration), as a float.
fn ms(duration: std::time::Duration) -> f64 {
    duration.as_secs_f64() * 1000.0
}

/// The script both backends are measured against: one page, no network.
fn script() -> Script {
    Script::new().with_page(Page::new("https://example.org/", "Example Domain"))
}

/// Measure one backend's seam: attach, present, key and wheel.
///
/// The same function over both backends is the point: the workload is identical
/// and the only variable is which [`ViewBackend`] implementation is behind the
/// trait, so a difference in the numbers is a difference in the backend.
///
/// # Panics
///
/// Panics when a backend refuses a call it advertises: this is a measurement of
/// the seam, and a refusal is not a slow number, it is a broken one.
#[must_use]
pub fn seam<B: ViewBackend>(backend: &mut B, name: &str) -> Seam {
    let rect = Rect::from_size(Size::new(1280, 720));
    let scale = Scale::new(1.0).expect("1.0 is a scale");
    let view = ViewId::new(1);

    let started = Instant::now();
    backend
        .attach(view, Box::new(MockEngine::new(script())), rect, scale)
        .unwrap_or_else(|error| panic!("{name} cannot attach a view: {error}"));
    let attach_ms = ms(started.elapsed());

    let mut presents = Vec::with_capacity(FRAMES);
    for serial in 0..FRAMES {
        let frame = Frame::new(view, FrameSerial::new(serial as u64), rect.size);
        let started = Instant::now();
        backend
            .present(frame, rect, scale, Damage::Full)
            .unwrap_or_else(|error| panic!("{name} cannot present: {error}"));
        presents.push(ms(started.elapsed()));
    }

    let mut keys = Vec::with_capacity(KEYS);
    for _ in 0..KEYS {
        let started = Instant::now();
        backend
            .key(view, &KeyEvent::pressed("a"))
            .unwrap_or_else(|error| panic!("{name} cannot forward a key: {error}"));
        keys.push(ms(started.elapsed()));
    }

    let mut wheels = Vec::with_capacity(WHEELS);
    for _ in 0..WHEELS {
        let started = Instant::now();
        backend
            .wheel(view, &WheelEvent::new(0, 1))
            .unwrap_or_else(|error| panic!("{name} cannot forward a wheel event: {error}"));
        wheels.push(ms(started.elapsed()));
    }

    Seam {
        backend: name.to_owned(),
        attach_ms,
        present: Histogram::of(presents),
        key: Histogram::of(keys),
        wheel: Histogram::of(wheels),
    }
}

/// The two backends' capability answers side by side.
///
/// This is the verdict half of the report: a default is chosen for what a
/// backend can do, and the sentences are carried so the artifact says *why* the
/// missing ones are missing.
#[must_use]
pub fn capability_matrix(
    native: BackendCapabilities,
    texture: BackendCapabilities,
) -> Vec<CapabilityRow> {
    Capability::ALL
        .into_iter()
        .map(|capability| {
            let left = native.support(capability);
            let right = texture.support(capability);
            CapabilityRow {
                capability: capability.name(),
                native: left.state(),
                native_reason: left.reason(),
                texture: right.state(),
                texture_reason: right.reason(),
            }
        })
        .collect()
}

/// The repository root, from this crate's manifest directory.
fn repo_root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .expect("the crate lives three directories under the root")
        .to_path_buf()
}

/// Count the non-blank, non-comment-free lines of every `.rs` file under `path`.
///
/// "Lines" are physical lines, not statements: M0-11 compares the host's size
/// with the other arm's packaging size, and a physical count is the number a
/// reader can reproduce with `wc -l`.  Blank lines are not counted, because they
/// say nothing about size in the two senses the bake-off cares about (source a
/// maintainer reads, and bytes a package ships).
#[must_use]
pub fn lines_under(path: &Path, extension: &str) -> usize {
    let mut total = 0;
    let Ok(entries) = std::fs::read_dir(path) else {
        return 0;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            total += lines_under(&path, extension);
        } else if path.extension().is_some_and(|suffix| suffix == extension)
            && let Ok(source) = std::fs::read_to_string(&path)
        {
            total += source
                .lines()
                .filter(|line| !line.trim().is_empty())
                .count();
        }
    }
    total
}

/// The size facts the artifact carries.
///
/// The binary is looked for beside the running example (two directories up from
/// `target/<profile>/examples`); when it has not been built the fact is `None`
/// rather than a zero a reader could mistake for a measurement.
#[must_use]
pub fn facts() -> Facts {
    let root = repo_root();
    let crates = root.join("host/crates");
    let binaries = std::env::current_exe()
        .ok()
        .and_then(|exe| exe.parent()?.parent().map(Path::to_path_buf));
    let host_binary_bytes = binaries
        .and_then(|directory| std::fs::metadata(directory.join("navigisto")).ok())
        .map(|metadata| metadata.len());
    Facts {
        host_loc: lines_under(&crates, "rs"),
        core_loc: lines_under(&root.join("core"), "scm"),
        backends_loc: lines_under(&crates.join("view-native/src"), "rs")
            + lines_under(&crates.join("view-texture/src"), "rs"),
        host_binary_bytes,
    }
}

/// What the run did not measure, and what would.
#[must_use]
pub fn gaps() -> Vec<String> {
    vec![
        "first paint, key-to-page latency and video pacing belong to the engine, so they are \
         measured by the real Chromium probe (`maak cef`) and are the same for both display \
         arms until a real compositing body exists (M0-11's remaining clause)"
            .to_owned(),
        "CJK IME through each backend needs a platform input method and a window; the seam \
         forwards the event and the adapter delivers it, and the end-to-end matrix is M7-04"
            .to_owned(),
        "the child-view body and the texture body are not built: both backends record the \
         frame, so these are contract costs, not renderer costs (M0-05's TODO(M0-06))"
            .to_owned(),
    ]
}

/// Run the bake-off and return the artifact, without writing it.
///
/// Both backends are measured with a fresh recording surface, so neither can see
/// the other's views and neither number depends on the other.
#[must_use]
pub fn measure() -> Artifact {
    let mut native =
        navigisto_view_native::NativeBackend::new(navigisto_view::RecordingSurface::new());
    let mut texture =
        navigisto_view_texture::TextureBackend::new(navigisto_view::RecordingSurface::new());

    let native_seam = seam(&mut native, navigisto_view_native::NAME);
    let texture_seam = seam(&mut texture, navigisto_view_texture::NAME);

    Artifact {
        generated_at_unix: SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|since| since.as_secs())
            .unwrap_or(0),
        host: format!("{} {}", crate::NAME, crate::version()),
        backends: vec![native_seam, texture_seam],
        capabilities: capability_matrix(
            navigisto_view_native::capabilities(),
            navigisto_view_texture::capabilities(),
        ),
        facts: facts(),
        gaps: gaps(),
    }
}

/// The artifact as pretty JSON, with a trailing newline.
///
/// # Errors
///
/// The error [`serde_json`] gives when the artifact cannot be rendered, which is
/// a programming error rather than a measurement failure and is reported as one.
pub fn to_json(artifact: &Artifact) -> Result<String, serde_json::Error> {
    serde_json::to_string_pretty(artifact).map(|json| format!("{json}\n"))
}

/// The path `maak bakeoff` writes: `reports/bakeoff/bakeoff.json`.
#[must_use]
pub fn artifact_path() -> PathBuf {
    PathBuf::from("reports/bakeoff/bakeoff.json")
}

/// Whether two backends differ on a capability, which is what ADR-034 reads.
#[must_use]
pub fn differs(row: &CapabilityRow) -> bool {
    row.native != row.texture
}

/// A capability answered `yes` by one backend and not by the other.
#[must_use]
pub fn only_one(row: &CapabilityRow) -> Option<&'static str> {
    match (row.native == "yes", row.texture == "yes") {
        (true, false) => Some("native"),
        (false, true) => Some("texture"),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_histogram_is_the_nearest_measured_rank() {
        let histogram = Histogram::of((1..=100).map(f64::from).collect());
        assert_eq!(histogram.count, 100);
        assert!((histogram.p50_ms - 50.0).abs() < f64::EPSILON);
        assert!((histogram.p95_ms - 95.0).abs() < f64::EPSILON);
        assert!((histogram.p99_ms - 99.0).abs() < f64::EPSILON);
        assert!((histogram.max_ms - 100.0).abs() < f64::EPSILON);
    }

    #[test]
    fn a_single_sample_is_every_percentile() {
        let histogram = Histogram::of(vec![0.25]);
        assert_eq!(histogram.count, 1);
        assert!((histogram.p50_ms - 0.25).abs() < f64::EPSILON);
        assert!((histogram.max_ms - 0.25).abs() < f64::EPSILON);
    }

    #[test]
    fn the_capability_matrix_answers_every_capability() {
        let rows = capability_matrix(
            navigisto_view_native::capabilities(),
            navigisto_view_texture::capabilities(),
        );
        assert_eq!(rows.len(), Capability::ALL.len());
        for (row, capability) in rows.iter().zip(Capability::ALL) {
            assert_eq!(row.capability, capability.name());
            assert!(["yes", "negotiated", "no"].contains(&row.native));
            assert!(["yes", "negotiated", "no"].contains(&row.texture));
            // A "no" without a reason is the assumption invariant 6 forbids.
            if row.native == "yes" {
                assert!(row.native_reason.is_none());
            } else {
                assert!(row.native_reason.is_some());
            }
            if row.texture == "yes" {
                assert!(row.texture_reason.is_none());
            } else {
                assert!(row.texture_reason.is_some());
            }
        }
    }

    #[test]
    fn the_two_backends_differ_where_the_spec_says_they_do() {
        let rows = capability_matrix(
            navigisto_view_native::capabilities(),
            navigisto_view_texture::capabilities(),
        );
        let row = |capability: Capability| {
            rows.iter()
                .find(|row| row.capability == capability.name())
                .expect("every capability has a row")
        };
        // The child view never sees a texture and never gets damage rectangles;
        // the composited backend has both.  These are the differences ADR-034
        // turns on, so they are asserted rather than read off the artifact.
        assert!(differs(row(Capability::GpuImport)));
        assert_eq!(only_one(row(Capability::GpuImport)), Some("texture"));
        assert!(differs(row(Capability::DamageRects)));
        assert_eq!(only_one(row(Capability::DamageRects)), Some("texture"));
        assert!(differs(row(Capability::PerViewScale)));
        // Both can present video: neither backend loses it in this build.
        assert!(row(Capability::Video).both_yes());
    }

    #[test]
    fn the_lines_below_the_root_are_counted() {
        let lines = lines_under(&repo_root().join("host/crates/view-texture/src"), "rs");
        assert!(lines > 100, "the texture backend has {lines} lines");
        assert_eq!(lines_under(&repo_root().join("no/such/path"), "rs"), 0);
    }

    #[test]
    fn both_backends_are_measured_under_the_same_workload() {
        let artifact = measure();
        assert_eq!(artifact.backends.len(), 2);
        assert_eq!(artifact.backends[0].backend, navigisto_view_native::NAME);
        assert_eq!(artifact.backends[1].backend, navigisto_view_texture::NAME);
        for seam in &artifact.backends {
            assert_eq!(seam.present.count, FRAMES);
            assert_eq!(seam.key.count, KEYS);
            assert_eq!(seam.wheel.count, WHEELS);
            assert!(seam.attach_ms >= 0.0);
        }
        assert!(artifact.gaps.len() >= 3);
    }

    #[test]
    fn the_artifact_renders_as_json() {
        let json = to_json(&measure()).expect("the artifact renders");
        assert!(json.trim_end().ends_with('}'));
        assert!(json.contains("\"backends\""));
        assert!(json.contains("\"capabilities\""));
    }
}
