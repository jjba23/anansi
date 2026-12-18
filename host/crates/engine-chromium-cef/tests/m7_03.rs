// anansi-engine-chromium-cef -- the M7-03 accessibility check, against real Chromium.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The engine capability matrix's accessibility row, proven by a real browser (M7-03, #10).
//!
//! Chromium's windowless renderer publishes its page's accessibility tree to
//! CEF's accessibility handler, and the adapter applies the `AXTreeUpdate`s to
//! the view's tree.  This binary loads a page with a heading, a link and a
//! button and requires `Engine::accessibility_tree` to carry each of them by
//! role and name, with the export naming its source and engine and not
//! claiming to be truncated.  It also requires a second page to replace the
//! first rather than accumulate both.
//!
//! A `harness = false` binary because CEF owns the thread that called
//! [`bootstrap`] and libtest runs its cases on threads it spawns.
//!
//! Run directly without `ANANSI_CEF`, this binary prints the named skip and
//! exits successfully, as README.md, the testing and CI chapter asks.  `maak conformance-chromium`
//! runs it only when a distribution is named.

use std::thread;
use std::time::{Duration, Instant};

use anansi_engine_chromium_cef::{ChromiumEngine, bootstrap};
use anansi_view::{Engine, EngineCapability, Rect, Scale, Size, ViewId};
use serde_json::Value as Json;

/// How long the page's tree has to arrive after the load ends.
const DEADLINE: Duration = Duration::from_secs(20);

/// The point the view is presented at.
const RECT: Rect = Rect::from_size(Size::new(320, 240));

/// A page with a heading, a link and a button, and the title that tells it apart.
const PAGE: &str = "data:text/html,<title>anansi accessibility</title>\
                    <h1>Hello heading</h1>\
                    <p><a href=\"https://example.org/\">A link</a></p>\
                    <button>Press me</button>";

/// Another page, so a second tree has to replace the first rather than join it.
const SECOND_PAGE: &str = "data:text/html,<title>anansi again</title>\
                           <h2>A different heading</h2><p>only this page</p>";

/// Whether `tree` has a node with this role and this name, anywhere under it.
fn tree_has(tree: &Json, role: &str, name: &str) -> bool {
    let node_role = tree.get("role").and_then(Json::as_str).unwrap_or_default();
    let node_name = tree.get("name").and_then(Json::as_str).unwrap_or_default();
    if node_role == role && node_name == name {
        return true;
    }
    tree.get("children")
        .and_then(Json::as_array)
        .is_some_and(|children| children.iter().any(|child| tree_has(child, role, name)))
}

/// Ask `engine` for the view's tree until it carries the three nodes, or say
/// what the last answer was.
fn wait_for_tree(engine: &mut ChromiumEngine, view: ViewId) -> Result<Json, String> {
    let deadline = Instant::now() + DEADLINE;
    let mut last = String::from("no export was asked for");
    while Instant::now() < deadline {
        match engine.accessibility_tree(view) {
            Ok(text) => match serde_json::from_str::<Json>(&text) {
                Ok(parsed) => {
                    if tree_has(&parsed, "heading", "Hello heading")
                        && tree_has(&parsed, "link", "A link")
                        && tree_has(&parsed, "button", "Press me")
                    {
                        return Ok(parsed);
                    }
                    last = format!("the export has no heading, link and button yet: {text}");
                }
                Err(error) => last = format!("the export is not JSON: {error}"),
            },
            Err(error) => last = format!("accessibility_tree failed: {error}"),
        }
        thread::sleep(Duration::from_millis(50));
    }
    Err(last)
}

/// M7-03: the page's accessibility tree is Chromium's own, with the export's
/// source, engine and truncation facts.
fn accessibility_check(engine: &mut ChromiumEngine) -> Result<(), String> {
    let view = ViewId::new(11);
    engine
        .attach(view, RECT, Scale::ONE)
        .map_err(|error| format!("attaching {view} failed: {error}"))?;
    engine
        .navigate(view, PAGE)
        .map_err(|error| format!("navigating {view} failed: {error}"))?;
    let tree = wait_for_tree(engine, view).map_err(|reason| {
        format!("the page's accessibility tree never carried its nodes: {reason}")
    })?;
    if tree.get("source").and_then(Json::as_str) != Some("cef-ax") {
        return Err(format!(
            "the export does not say where it came from: {tree}"
        ));
    }
    if tree.get("engine").and_then(Json::as_str) != Some("chromium") {
        return Err(format!("the export does not name the engine: {tree}"));
    }
    if tree.get("truncated").and_then(Json::as_bool) != Some(false) {
        return Err(format!(
            "a three-element page should not be truncated: {tree}"
        ));
    }

    // A second navigation replaces the first page's tree instead of adding to it.
    engine
        .navigate(view, SECOND_PAGE)
        .map_err(|error| format!("navigating {view} to the second page failed: {error}"))?;
    let deadline = Instant::now() + DEADLINE;
    let mut last = String::from("the second export was never asked for");
    let mut replaced = false;
    while Instant::now() < deadline {
        match engine.accessibility_tree(view) {
            Ok(text) => match serde_json::from_str::<Json>(&text) {
                Ok(parsed) => {
                    let has_second = tree_has(&parsed, "heading", "A different heading");
                    let has_first = tree_has(&parsed, "heading", "Hello heading");
                    if has_second && !has_first {
                        replaced = true;
                        break;
                    }
                    last = format!(
                        "the second export carries the new heading: {has_second}, the old: {has_first}"
                    );
                }
                Err(error) => last = format!("the second export is not JSON: {error}"),
            },
            Err(error) => last = format!("the second accessibility_tree failed: {error}"),
        }
        thread::sleep(Duration::from_millis(50));
    }
    if !replaced {
        let _ = engine.destroy(view);
        return Err(format!(
            "the second page's tree did not replace the first's: {last}"
        ));
    }
    engine
        .destroy(view)
        .map_err(|error| format!("destroying {view} failed: {error}"))?;
    println!(
        "a real page's accessibility tree carried its heading, link and button, named its source and engine, and the next page replaced it"
    );
    Ok(())
}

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
    if !engine
        .capabilities()
        .supports(EngineCapability::AccessibilityTree)
    {
        eprintln!("FAIL: the Chromium engine does not claim the accessibility-tree capability");
        std::process::exit(1);
    }
    if let Err(reason) = accessibility_check(&mut engine) {
        eprintln!("FAIL: {reason}");
        std::process::exit(1);
    }
}
