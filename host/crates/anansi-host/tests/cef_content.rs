// anansi-host -- the packaged find content script in a real CEF page.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M6-01's smallest content-script slice: the find script is a file packaged
//! with the host (`find.js`), and a real Chromium page runs it.  The page is a
//! `data:` URL, so the check needs no server; the script's own count is the
//! answer, and a second run advances the match instead of starting again.
//!
//! A `harness = false` binary because CEF owns the thread that bootstrapped it.
//! Run directly without `ANANSI_CEF`, this binary prints the named skip and
//! exits successfully; `maak conformance-chromium` runs it only when a
//! distribution is named.

use std::thread;
use std::time::{Duration, Instant};

use anansi_engine_chromium_cef::{ChromiumEngine, bootstrap};
use anansi_host::find::{content_script, parse_answer};
use anansi_view::{Engine, LoadState, Rect, Scale, Size, ViewEvent, ViewId};

/// The page: two rendered matches of `needle`, and no title match.
const PAGE: &str = "data:text/html,<title>content</title><p>needle and needle</p>";

/// How long the page gets to finish loading.
const DEADLINE: Duration = Duration::from_secs(30);

fn main() {
    if std::env::var_os("ANANSI_CEF").is_none() {
        println!(
            "skipped: ANANSI_CEF is not set, so this machine has no pinned CEF distribution to drive (ADR-041)"
        );
        return;
    }
    match bootstrap() {
        Ok(Some(exit)) => std::process::exit(exit),
        Ok(None) => {}
        Err(reason) => {
            eprintln!("FAIL: CEF did not start -- {reason}");
            std::process::exit(1);
        }
    }
    let mut engine = match ChromiumEngine::new() {
        Ok(engine) => engine,
        Err(reason) => {
            eprintln!("FAIL: the Chromium engine did not start -- {reason}");
            std::process::exit(1);
        }
    };
    if let Err(reason) = check(&mut engine) {
        eprintln!("FAIL: {reason}");
        std::process::exit(1);
    }
    println!("the packaged find content script ran in a real Chromium page");
}

fn check(engine: &mut ChromiumEngine) -> Result<(), String> {
    let view = ViewId::new(1);
    engine
        .attach(view, Rect::from_size(Size::new(320, 240)), Scale::ONE)
        .map_err(|error| format!("attaching {view} failed: {error}"))?;
    engine
        .navigate(view, PAGE)
        .map_err(|error| format!("navigating {view} failed: {error}"))?;
    let deadline = Instant::now() + DEADLINE;
    let mut events = Vec::new();
    loop {
        engine.drain_events(&mut events);
        let finished = events.iter().any(|event| {
            matches!(
                event,
                ViewEvent::LoadChanged {
                    view: reported,
                    state: LoadState::Finished,
                    url,
                    ..
                } if *reported == view && url == PAGE
            )
        });
        if finished || Instant::now() >= deadline {
            break;
        }
        thread::sleep(Duration::from_millis(10));
    }

    let script = content_script("needle", true, true, false);
    let first = engine
        .evaluate(view, &script)
        .map_err(|error| format!("the packaged script did not run: {error}"))?;
    let (matches, active) =
        parse_answer(&first).map_err(|error| format!("the page answered {first:?}: {error}"))?;
    if (matches, active) != (2, 1) {
        return Err(format!(
            "the packaged find script counted {matches} matches with {active} active, not 2 and 1"
        ));
    }
    let second = engine
        .evaluate(view, &script)
        .map_err(|error| format!("the second run failed: {error}"))?;
    let (matches, active) =
        parse_answer(&second).map_err(|error| format!("the page answered {second:?}: {error}"))?;
    if (matches, active) != (2, 2) {
        return Err(format!(
            "a repeated find moved to {active} of {matches}, not 2 of 2"
        ));
    }
    engine
        .destroy(view)
        .map_err(|error| format!("destroying {view} failed: {error}"))?;
    Ok(())
}
