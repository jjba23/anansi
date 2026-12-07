// navigisto-chrome -- the native backend, in a process of its own.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M0-08's native backend claim, proved without a display: GTK cannot initialise here, and
//! that is reported as a named error rather than a panic.  The GTK backend still has to
//! *compile* and be *reachable*, which is what importing and calling it proves.
//!
//! This is a binary with its own `main` rather than tests under libtest, for the reason
//! `platform-linux`'s path test owns its process: GTK may only be initialised on the
//! process's main thread, and libtest runs each test on a thread it spawns.  A test in a
//! spawned thread would either fail for the wrong reason or panic inside the toolkit,
//! which is the one outcome this test exists to rule out.
//!
//! The test is guarded so that it passes on a machine *with* a display: there the
//! constructor succeeds and the missing-display path is simply not exercised, which the
//! run says out loud instead of pretending.  What cannot be verified anywhere in this
//! environment is drawing itself -- a window needs a display and an event loop -- and the
//! milestone's evidence for drawing is the repaint counter in `tests/repaint.rs`.
//!
//! Run it with `cargo test -p navigisto-chrome --test native --locked -- --nocapture` (or
//! `cargo run`-style through the harness) to read the sentences it prints.

use navigisto_chrome::{
    ChromeBackend, ChromeCapabilities, ChromeCapability, ChromeError, ChromeState, NativeChrome,
    Prompt, PromptRow, native,
};
use navigisto_view::{LoadState, Support};

/// The failure the run reports, in one sentence, or `None` when every claim held.
fn check() -> Option<String> {
    // The capability set needs no display, so it is asserted before anything asks GTK for
    // a window: a chrome that could not say what it can do would be a backend that lies
    // about itself on the machines that cannot run it.
    let capabilities: ChromeCapabilities = native::capabilities();
    for capability in ChromeCapability::ALL {
        if capabilities.support(capability) != Support::Yes {
            return Some(format!(
                "the native backend must claim {capability}: a GTK 4 label does it, and the \
                 report is where a caller reads that"
            ));
        }
        if capabilities.missing(capability).is_some() {
            return Some(format!("a yes for {capability} must carry no reason"));
        }
    }
    if capabilities.absent().count() != 0 {
        return Some(format!(
            "the native backend claims nothing absent, got {}",
            capabilities
        ));
    }
    println!("native capabilities: {capabilities}");
    println!("native, in full:\n{}", capabilities.report());

    // Now the constructor.  Both outcomes are correct and neither is a panic; which one is
    // correct depends on whether this machine has a display.
    match NativeChrome::new() {
        Ok(mut chrome) => {
            println!(
                "GTK initialised on this machine (a display is present), so the \
                 missing-display path is not exercised by this run; the {} window exists",
                ChromeBackend::name(&chrome)
            );
            // Where a display exists, the drawing calls run for real: two states through
            // the GTK backend, so a panic in a label, a CSS class or a present would be a
            // failure here instead of a report that says "it compiles".  What is still not
            // asserted is the *picture*: that needs a screenshot and the golden-image test
            // of README.org, Section 9's chrome row.
            for load in [LoadState::Started, LoadState::Finished] {
                let state = ChromeState::mode_line("https://example.org/", "Example", load)
                    .with_error("the native backend drew this");
                if let Err(error) = chrome.render(&state).and_then(|()| chrome.present()) {
                    return Some(format!("the native backend must draw: {error}"));
                }
            }
            // The prompt area is a second kind of state, not another mode line:
            // render rows, a selected row and a preview, then hide the area again.
            let prompt = Prompt::new(
                "Open URL",
                "code",
                1,
                vec![
                    PromptRow::new("bookmark", "Codeberg").with_detail("a forge"),
                    PromptRow::new("history", "Docs").with_marked(true),
                ],
            )
            .with_preview("https://codeberg.org/");
            for state in [
                ChromeState::mode_line("https://example.org/", "Example", LoadState::Finished)
                    .with_prompt(Some(prompt)),
                ChromeState::mode_line("https://example.org/", "Example", LoadState::Finished),
            ] {
                if let Err(error) = chrome.render(&state).and_then(|()| chrome.present()) {
                    return Some(format!("the native prompt area must draw: {error}"));
                }
            }
            println!("the native backend rendered and presented four states");
            None
        }
        Err(error) => {
            let sentence = error.to_string();
            println!("the native backend could not be constructed: {sentence}");
            match &error {
                ChromeError::ToolkitUnavailable { reason } => {
                    if reason.is_empty() {
                        return Some(
                            "the toolkit's reason is empty, so a caller cannot report why the \
                             chrome is missing"
                                .to_owned(),
                        );
                    }
                    if !sentence.contains("chrome toolkit could not be initialised") {
                        return Some(format!(
                            "the error's sentence must name what failed, got {sentence:?}"
                        ));
                    }
                    if !sentence.contains(reason.as_str()) {
                        return Some(format!(
                            "the error's sentence must carry the toolkit's own words \
                             ({reason:?}), got {sentence:?}"
                        ));
                    }
                    None
                }
                other => Some(format!(
                    "a machine with no display must report a missing toolkit, got {other:?}"
                )),
            }
        }
    }
}

// The harness is off, so the binary owns its process and its exit status.
fn main() {
    println!("== navigisto-chrome: the native backend, where GTK may have no display ==");
    match check() {
        None => println!("native backend: ok"),
        Some(failure) => {
            eprintln!("native backend: {failure}");
            std::process::exit(1);
        }
    }
}
