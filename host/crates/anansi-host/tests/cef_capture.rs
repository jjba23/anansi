// anansi-host -- the host's save-page command, against real Chromium.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M6-01's host half: `view.command save-page` reaches the Chromium adapter's
//! PDF and screenshot writers through the same `Browser` the serving loop uses.
//! The page is a `data:` URL, so the check needs no server, and the files are
//! checked by their headers and sizes rather than by a mock's claims.
//!
//! A `harness = false` binary because CEF owns the thread that bootstrapped it.
//! Run directly without `ANANSI_CEF`, this binary prints the named skip and
//! exits successfully; `maak conformance-chromium` runs it only when a
//! distribution is named.

use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::thread;
use std::time::{Duration, Instant};

// CEF's process teardown can abort this headless harness after the files are
// checked.  `_exit` leaves without CEF's exit handlers; the test owns no state
// that needs flushing once it has printed its result.
unsafe extern "C" {
    fn _exit(status: i32) -> !;
}

use anansi_engine_chromium_cef::{ChromiumEngine, bootstrap};
use anansi_host::browser::{Browser, Engines};
use anansi_ipc::{ErrorKind, EventName};
use anansi_view::Size;

/// The page's text and its explicit white background: CEF's transparent OSR
/// pixels would otherwise composite to white only when a page paints them.
const PAGE: &str = "data:text/html,<style>body{background:white;color:black}</style><title>anansi capture</title><h1>capture</h1><p>M6-01</p>";

/// How long the page and the two files get.
const DEADLINE: Duration = Duration::from_secs(30);

/// A temporary directory that removes itself when the check ends.
struct TempRoot {
    path: PathBuf,
}

impl TempRoot {
    fn new() -> std::io::Result<Self> {
        let path = std::env::temp_dir().join(format!("anansi-cef-capture-{}", std::process::id()));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(&path)?;
        Ok(Self { path })
    }

    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TempRoot {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

/// Whether an accessibility export carries a node with this role and this name.
fn tree_has(tree: &serde_json::Value, role: &str, name: &str) -> bool {
    let node_role = tree.get("role").and_then(serde_json::Value::as_str);
    let node_name = tree.get("name").and_then(serde_json::Value::as_str);
    if node_role == Some(role) && node_name == Some(name) {
        return true;
    }
    tree.get("children")
        .and_then(serde_json::Value::as_array)
        .is_some_and(|children| children.iter().any(|child| tree_has(child, role, name)))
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
    let engine = match ChromiumEngine::new() {
        Ok(engine) => engine,
        Err(reason) => {
            eprintln!("FAIL: the Chromium engine did not start -- {reason}");
            std::process::exit(1);
        }
    };
    if let Err(reason) = check(engine) {
        eprintln!("FAIL: {reason}");
        std::process::exit(1);
    }
    println!("the host's save-page command wrote a real PDF and a real BMP through Chromium");
}

/// Wait for the view's finished load event.
fn wait_for_finished(browser: &mut Browser) -> Result<(), String> {
    let deadline = Instant::now() + DEADLINE;
    loop {
        browser.tick();
        for event in browser.take_events() {
            if event.name == EventName::ViewLoadChanged && event.payload["state"] == "finished" {
                return Ok(());
            }
        }
        if Instant::now() >= deadline {
            return Err("the page did not finish loading through the host".to_owned());
        }
        thread::sleep(Duration::from_millis(10));
    }
}

/// Run one save-page command and answer its path.
fn save(browser: &mut Browser, view: &str, kind: &str, path: &Path) -> Result<(), String> {
    let mut events = Vec::new();
    let answer = browser
        .command(
            &serde_json::json!({
                "view": view,
                "command": "save-page",
                "arguments": { "kind": kind, "path": path.to_string_lossy() }
            }),
            &mut events,
        )
        .map_err(|error| format!("save-page {kind} failed: {error:?}"))?;
    if answer != serde_json::json!({}) {
        return Err(format!(
            "save-page {kind} answered {answer}, not the schema's empty object"
        ));
    }
    if !events.is_empty() {
        return Err(format!(
            "save-page {kind} answered with events: {}",
            events.len()
        ));
    }
    Ok(())
}

fn check(engine: ChromiumEngine) -> Result<(), String> {
    let root = TempRoot::new().map_err(|error| format!("the capture directory: {error}"))?;
    let mut browser = Browser::with_engine(Engines::Chromium(engine));
    let answer = browser
        .create_for(Some("chromium"))
        .map_err(|error| format!("creating a Chromium view: {error:?}"))?;
    let view = answer
        .get("view")
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| format!("view.create answered without a handle: {answer}"))?
        .to_owned();
    let mut events = Vec::new();
    browser
        .command(
            &serde_json::json!({
                "view": view,
                "command": "navigate",
                "arguments": { "url": PAGE }
            }),
            &mut events,
        )
        .map_err(|error| format!("navigating {view}: {error:?}"))?;
    wait_for_finished(&mut browser)?;

    let pdf = root.path().join("page.pdf");
    let bmp = root.path().join("page.bmp");
    save(&mut browser, &view, "pdf", &pdf)?;
    save(&mut browser, &view, "screenshot", &bmp)?;

    let pdf_bytes =
        fs::read(&pdf).map_err(|error| format!("reading {}: {error}", pdf.display()))?;
    if !pdf_bytes.starts_with(b"%PDF-") {
        return Err(format!(
            "{} starts with {:?}, not %PDF-",
            pdf.display(),
            pdf_bytes.get(..8).unwrap_or(&pdf_bytes)
        ));
    }
    if pdf_bytes.len() < 500 {
        return Err(format!(
            "{} is {} bytes, too small to be a printed page",
            pdf.display(),
            pdf_bytes.len()
        ));
    }

    let bmp_bytes =
        fs::read(&bmp).map_err(|error| format!("reading {}: {error}", bmp.display()))?;
    if bmp_bytes.len() < 54 || !bmp_bytes.starts_with(b"BM") {
        return Err(format!(
            "{} starts with {:?}, not a BMP file header",
            bmp.display(),
            bmp_bytes.get(..2).unwrap_or(&bmp_bytes)
        ));
    }
    let width = i32::from_le_bytes(
        bmp_bytes[18..22]
            .try_into()
            .map_err(|_| "the BMP width is not four bytes".to_owned())?,
    );
    let height = i32::from_le_bytes(
        bmp_bytes[22..26]
            .try_into()
            .map_err(|_| "the BMP height is not four bytes".to_owned())?,
    );
    let expected = Size::new(1280, 800);
    if width != i32::try_from(expected.width).unwrap_or(0)
        || height != i32::try_from(expected.height).unwrap_or(0)
    {
        return Err(format!(
            "the screenshot is {width} by {height}, not {} by {}",
            expected.width, expected.height
        ));
    }
    let bits = u16::from_le_bytes(
        bmp_bytes[28..30]
            .try_into()
            .map_err(|_| "the BMP depth is not two bytes".to_owned())?,
    );
    if bits != 24 {
        return Err(format!("the screenshot is {bits} bits per pixel, not 24"));
    }
    let pixels = u32::from_le_bytes(
        bmp_bytes[10..14]
            .try_into()
            .map_err(|_| "the BMP pixel offset is not four bytes".to_owned())?,
    ) as usize;
    let data = bmp_bytes.get(pixels..).ok_or_else(|| {
        format!(
            "the BMP says its pixels start at {pixels}, past its {} bytes",
            bmp_bytes.len()
        )
    })?;
    let mut colours = HashSet::new();
    for pixel in data.as_chunks::<3>().0 {
        colours.insert(*pixel);
        if colours.len() > 1 {
            break;
        }
    }
    if colours.len() < 2 {
        return Err(format!(
            "the screenshot has {} colour(s); a painted page has more",
            colours.len()
        ));
    }

    // Section 3.6's row this build does not implement: the command exists and
    // the real engine answers capability-missing with the capability's name, so
    // the refusal is the same sentence the core shows and the report prints.
    let mut refusals = Vec::new();
    let error = browser
        .command(
            &serde_json::json!({
                "view": view,
                "command": "devtools",
                "arguments": {}
            }),
            &mut refusals,
        )
        .expect_err("this build's Chromium does not implement devtools");
    if error.kind != ErrorKind::CapabilityMissing {
        return Err(format!(
            "devtools answered {:?}, not capability-missing",
            error.kind
        ));
    }
    if error.reason.as_deref() != Some("devtools") {
        return Err(format!(
            "devtools answered with reason {:?}, not devtools",
            error.reason
        ));
    }
    if !error.message.contains("devtools") {
        return Err(format!(
            "devtools's sentence does not name devtools: {}",
            error.message
        ));
    }

    // M7-03 (#10): the page's accessibility tree reaches the core's command.
    let mut trees = Vec::new();
    let answer = browser
        .command(
            &serde_json::json!({
                "view": view,
                "command": "accessibility-tree",
                "arguments": {}
            }),
            &mut trees,
        )
        .map_err(|error| format!("accessibility-tree failed: {error:?}"))?;
    let tree_text = answer
        .get("tree")
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| format!("accessibility-tree answered without a tree: {answer}"))?;
    let tree: serde_json::Value = serde_json::from_str(tree_text)
        .map_err(|error| format!("accessibility-tree's answer is not JSON: {error}"))?;
    if !tree_has(&tree, "heading", "capture") {
        return Err(format!(
            "the accessibility export does not carry the page's heading: {tree_text}"
        ));
    }

    // M6-01c: the permission command is implemented now; a decision with no
    // pending prompt is accepted (the core owns remembered decisions).
    let mut decisions = Vec::new();
    browser
        .command(
            &serde_json::json!({
                "view": view,
                "command": "permission",
                "arguments": {
                    "origin": "https://example.org",
                    "kind": "notifications",
                    "verdict": "allow"
                }
            }),
            &mut decisions,
        )
        .map_err(|error| format!("permission command failed: {error:?}"))?;

    browser
        .destroy(&serde_json::json!({ "view": view }))
        .map_err(|error| format!("destroying {view}: {error:?}"))?;
    println!(
        "view.command save-page wrote {} bytes of PDF and a {} by {} BMP, devtools refused by name, accessibility-tree carried the page's heading, and permission was accepted",
        pdf_bytes.len(),
        width,
        height
    );
    // The files are written and checked.  CEF's process-wide shutdown can abort a
    // headless harness after that work; this test process exits at once, so the OS
    // ends the engine instead of the test driving a teardown it does not test.
    let _ = fs::remove_dir_all(root.path());
    std::mem::forget(browser);
    unsafe { _exit(0) }
}
