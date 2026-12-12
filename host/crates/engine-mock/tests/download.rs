// anansi-engine-mock -- the scripted double's own tests, for a download.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M4-09 for the double: a download it can start, move, end and cancel.
//!
//! The double has no transfer and no filesystem, so a download here is a state a test
//! scripts: `download` names it, `download_progress` moves it, and the two ends and the
//! cancellation finish it.  What these tests prove is the *report*, because the report is
//! what the host's download table turns into `download.progress` and `download.finished`;
//! the file on disk is the CEF adapter's and is proved in its own crate.

use anansi_engine_mock::{MOCK_DOWNLOAD_ROOT, MockEngine, Script};
use anansi_view::{DownloadStatus, DownloadUpdate, EngineError};

/// A double with no script: a download needs no page at all.
fn double() -> MockEngine {
    MockEngine::new(Script::new())
}

/// The reports the double has queued, drained in order.
fn drain(engine: &MockEngine) -> Vec<DownloadUpdate> {
    engine.take_downloads()
}

#[test]
fn a_download_reports_its_start_its_progress_and_its_end() {
    let engine = double();
    let id = engine.download("https://example.org/report.pdf", "report.pdf", Some(4096));
    assert_eq!(id, "d1", "the double numbers its downloads in order");

    let started = drain(&engine);
    assert_eq!(started.len(), 1, "a download reports as it starts");
    let start = &started[0];
    assert_eq!(start.id(), "d1");
    assert_eq!(start.name(), "report.pdf");
    assert_eq!(
        start.path(),
        std::path::Path::new(MOCK_DOWNLOAD_ROOT)
            .join("d1")
            .join("report.pdf")
            .as_path(),
        "the path is a predictable placeholder, because the double writes nothing"
    );
    assert_eq!(start.url(), Some("https://example.org/report.pdf"));
    assert_eq!(start.received(), 0);
    assert_eq!(start.total(), Some(4096));
    assert_eq!(start.status(), DownloadStatus::InProgress);

    engine
        .download_progress(&id, 1024)
        .expect("a running download takes progress");
    engine
        .download_progress(&id, 2048)
        .expect("and more progress");
    let moved = drain(&engine);
    assert_eq!(moved.len(), 2, "each report is its own update");
    assert_eq!(moved[1].received(), 2048);
    assert_eq!(
        moved[1].fraction(),
        Some(0.5),
        "half a file with a known total is half a bar"
    );

    engine
        .finish_download(&id)
        .expect("a running download ends");
    let ended = drain(&engine);
    assert_eq!(ended.len(), 1);
    assert_eq!(ended[0].status(), DownloadStatus::Completed);
    assert_eq!(ended[0].received(), 4096, "a completed download is whole");
    assert_eq!(ended[0].total(), Some(4096));
    assert_eq!(
        ended[0].reason(),
        None,
        "a clean end has nothing to explain"
    );
}

#[test]
fn a_scripted_name_is_made_safe_before_it_becomes_a_path() {
    let engine = double();
    engine.download("https://example.org/x", "../../etc/passwd", None);
    let start = drain(&engine).remove(0);
    assert_eq!(start.name(), "passwd", "the page cannot choose a directory");
    assert!(
        start.path().ends_with("passwd"),
        "and the path is under the double's root"
    );
    assert_eq!(
        start.total(),
        None,
        "a response with no length is a download with no total"
    );
}

#[test]
fn a_download_with_no_url_reports_none_and_one_with_a_url_keeps_it() {
    let engine = double();
    engine.download("", "a.bin", None);
    engine.download("https://example.org/b.bin", "b.bin", None);
    let reports = drain(&engine);
    assert_eq!(reports[0].url(), None);
    assert_eq!(reports[1].url(), Some("https://example.org/b.bin"));
}

#[test]
fn cancelling_a_download_reports_cancelled_and_a_second_cancel_is_a_no_op() {
    let engine = double();
    let id = engine.download("https://example.org/big.iso", "big.iso", Some(10));
    let _ = drain(&engine);

    engine
        .cancel_download(&id)
        .expect("a running download can be cancelled");
    let ended = drain(&engine);
    assert_eq!(ended.len(), 1, "cancelling is one report");
    assert_eq!(ended[0].status(), DownloadStatus::Cancelled);
    assert!(
        ended[0]
            .reason()
            .is_some_and(|reason| reason.contains("cancel")),
        "the report says who stopped it"
    );

    engine
        .cancel_download(&id)
        .expect("cancelling a download that ended is still the answer the caller wanted");
    assert!(
        drain(&engine).is_empty(),
        "and it reports nothing a second time"
    );
}

#[test]
fn a_failed_download_carries_the_engines_sentence_and_ends_there() {
    let engine = double();
    let id = engine.download("https://example.org/x.bin", "x.bin", None);
    let _ = drain(&engine);
    engine
        .fail_download(&id, "the connection closed after 12 bytes")
        .expect("a running download can fail");
    let ended = drain(&engine);
    assert_eq!(ended[0].status(), DownloadStatus::Failed);
    assert_eq!(
        ended[0].reason(),
        Some("the connection closed after 12 bytes")
    );

    // Every later report is refused: a finished download is not moved by a late one.
    assert!(matches!(
        engine.download_progress(&id, 99),
        Err(EngineError::Refused { .. })
    ));
    assert!(matches!(
        engine.finish_download(&id),
        Err(EngineError::Refused { .. })
    ));
    assert!(drain(&engine).is_empty());
}

#[test]
fn a_report_about_a_download_that_was_never_started_is_refused_by_name() {
    let engine = double();
    let error = engine
        .download_progress("d9", 1)
        .expect_err("no download d9 exists");
    assert!(
        error.to_string().contains("no download called d9"),
        "the refusal names the id: {error}"
    );
    assert!(matches!(
        engine.cancel_download("d9"),
        Err(EngineError::Refused { .. })
    ));
    assert!(matches!(
        engine.finish_download("d9"),
        Err(EngineError::Refused { .. })
    ));
}

#[test]
fn two_downloads_are_two_ids_and_two_places() {
    let engine = double();
    let first = engine.download("https://example.org/a", "a.bin", None);
    let second = engine.download("https://example.org/a", "a.bin", None);
    assert_ne!(first, second, "the same name is two downloads, not one");
    let reports = drain(&engine);
    assert_ne!(
        reports[0].path(),
        reports[1].path(),
        "and each has its own placeholder directory"
    );
    assert!(
        reports[1].path().starts_with(MOCK_DOWNLOAD_ROOT),
        "both stay under the double's root"
    );
}

#[test]
fn the_double_says_it_can_download_and_queues_nothing_until_asked() {
    let engine = double();
    assert!(engine.supports_downloads());
    assert!(
        engine.take_downloads().is_empty(),
        "a fresh double has no report to hand over"
    );
    let id = engine.download("https://example.org/x", "x", None);
    assert_eq!(drain(&engine).len(), 1);
    assert!(
        drain(&engine).is_empty(),
        "draining twice hands over nothing twice"
    );
    engine.finish_download(&id).expect("the download ends");
    assert_eq!(drain(&engine).len(), 1);
}
