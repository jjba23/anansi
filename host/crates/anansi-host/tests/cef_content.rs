// anansi-host -- the packaged find content script in a real CEF page.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M6-01's smallest content-script slice: the find script is a file packaged
//! with the host (`find.js`), and a real Chromium page runs it.  The page is a
//! `data:` URL, so the check needs no server; the script's own count is the
//! answer, and a second run advances the match instead of starting again.  The
//! same real engine answers the context menu's target probe: a link under the
//! point and the page's selected text arrive as the two rows the core can build.
//!
//! A `harness = false` binary because CEF owns the thread that bootstrapped it.
//! Run directly without `ANANSI_CEF`, this binary prints the named skip and
//! exits successfully; `maak conformance-chromium` runs it only when a
//! distribution is named.

use std::io::{Read, Write};
use std::net::TcpListener;
use std::process::Command;
use std::thread;
use std::time::{Duration, Instant};

use anansi_engine_chromium_cef::{ChromiumEngine, bootstrap};
use anansi_host::browser::{
    CONTENT_CLEANUP, content_script, context_target_script, parse_context_target,
};
use anansi_host::find::{content_script as find_script, parse_answer};
use anansi_host::policy::Bundle;
use anansi_view::{Engine, LoadState, Point, Rect, Scale, Size, ViewEvent, ViewId};
use serde_json::{Value, json};

/// The page: two rendered matches of `needle`, no title match, and a strict style
/// policy -- the content path must work when a site refuses inline styles.
const PAGE: &str = "data:text/html,<meta http-equiv='Content-Security-Policy' content=\"style-src 'none'\"><title>content</title><p>needle and needle</p>";

/// A page whose link and paragraph sit at points the test can name.  The body has
/// no margin, so the link's rectangle starts at (10, 10) and the paragraph at
/// (10, 100), and both are in the first viewport.
const CONTEXT_PAGE: &str = "data:text/html,<style>body{margin:0;font:16px sans-serif}a{position:absolute;left:10px;top:10px;width:220px;height:40px}p{position:absolute;left:10px;top:100px}</style><a href='https://example.org/a-link'>target link</a><p id='sel'>selected words</p>";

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
    println!(
        "the find script, the host content path, reader mode and the context target ran in a real Chromium page"
    );
}

/// Load PAGE into VIEW and wait for its finished event.
fn load_page(engine: &mut ChromiumEngine, view: ViewId, page: &str) -> Result<(), String> {
    engine
        .navigate(view, page)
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
                } if *reported == view && url == page
            )
        });
        if finished {
            return Ok(());
        }
        if Instant::now() >= deadline {
            return Err(format!("the page {page} did not finish loading"));
        }
        thread::sleep(Duration::from_millis(10));
    }
}

fn check(engine: &mut ChromiumEngine) -> Result<(), String> {
    let view = ViewId::new(1);
    engine
        .attach(view, Rect::from_size(Size::new(320, 240)), Scale::ONE)
        .map_err(|error| format!("attaching {view} failed: {error}"))?;
    load_page(engine, view, PAGE)?;

    let script = find_script("needle", true, true, false);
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
    check_injected_content(engine, view)?;
    check_scoped_content(engine, view)?;
    check_reader(engine, view)?;
    check_context_target(engine, view)?;
    engine
        .destroy(view)
        .map_err(|error| format!("destroying {view} failed: {error}"))?;
    Ok(())
}

/// The context menu's target on a real page: the same `elementFromPoint` and
/// `getSelection` probe the host runs after a secondary click finds the link and
/// the selected text, and no link where the page has only text.
fn check_context_target(engine: &mut ChromiumEngine, view: ViewId) -> Result<(), String> {
    load_page(engine, view, CONTEXT_PAGE)?;
    let link_answer = engine
        .evaluate(view, &context_target_script(Point::new(40, 30)))
        .map_err(|error| format!("the link probe did not run: {error}"))?;
    let link_target = parse_context_target(&link_answer)
        .ok_or_else(|| format!("the link probe answered {link_answer:?}, not JSON"))?;
    if link_target.link.as_deref() != Some("https://example.org/a-link") {
        return Err(format!(
            "the page's link target was {:?}, not https://example.org/a-link",
            link_target.link
        ));
    }

    engine
        .evaluate(
            view,
            "(function(){const range=document.createRange();\
             range.selectNodeContents(document.getElementById('sel'));\
             const selection=window.getSelection();selection.removeAllRanges();\
             selection.addRange(range);return 'selected';})()",
        )
        .map_err(|error| format!("the page could not select its paragraph: {error}"))?;
    let selection_answer = engine
        .evaluate(view, &context_target_script(Point::new(40, 120)))
        .map_err(|error| format!("the selection probe did not run: {error}"))?;
    let selection_target = parse_context_target(&selection_answer)
        .ok_or_else(|| format!("the selection probe answered {selection_answer:?}, not JSON"))?;
    if selection_target.selection.as_deref() != Some("selected words") {
        return Err(format!(
            "the page's selected text was {:?}, not selected words",
            selection_target.selection
        ));
    }
    if selection_target.link.is_some() {
        return Err(format!(
            "the selection point reported the link {:?} as well",
            selection_target.link
        ));
    }
    Ok(())
}

/// The M6-05 path: the host's own scripts apply a sheet and a script to a real page
/// under a strict style policy, and the cleanup removes the adopted sheet.
fn check_injected_content(engine: &mut ChromiumEngine, view: ViewId) -> Result<(), String> {
    // First prove the page really enforces the policy: the old `<style>` insertion
    // must be blocked here, or the adopted-sheet check below proves nothing.
    engine
        .evaluate(
            view,
            "(function(){const s=document.createElement('style');\
             s.textContent='body { background-color: rgb(9, 9, 9) !important; }';\
             document.head.appendChild(s);return 'ok';})()",
        )
        .map_err(|error| format!("the CSP probe did not run: {error}"))?;
    let inline = engine
        .evaluate(view, "getComputedStyle(document.body).backgroundColor")
        .map_err(|error| format!("the page did not answer the CSP probe: {error}"))?;
    if inline == "rgb(9, 9, 9)" {
        return Err("the page did not enforce style-src 'none', so the sheet test is not under a strict policy".to_owned());
    }
    let mut bundle: Value =
        serde_json::from_str(include_str!("../../../../protocol/fixtures/policy.json"))
            .map_err(|error| format!("the policy fixture is not JSON: {error}"))?;
    bundle["content"] = json!([
        {
            "kind": "css",
            "mode": "m6-05",
            "text": "body { background-color: rgb(1, 2, 3) !important; }"
        },
        {
            "kind": "script",
            "mode": "m6-05",
            "text": "document.body.dataset.anansiReader='on';"
        }
    ]);
    let bundle = Bundle::decode(&bundle.to_string())
        .map_err(|error| format!("the content bundle does not decode: {error}"))?;
    let rules = bundle.content();
    let css = rules
        .first()
        .and_then(|rule| rule.text())
        .ok_or_else(|| "the bundle lost its sheet".to_owned())?;
    let answered = engine
        .evaluate(view, &content_script(&rules[0], 0, css))
        .map_err(|error| format!("the sheet did not run: {error}"))?;
    if answered != "ok" {
        return Err(format!("the sheet answered {answered:?}, not ok"));
    }
    let colour = engine
        .evaluate(view, "getComputedStyle(document.body).backgroundColor")
        .map_err(|error| format!("the page did not answer with its colour: {error}"))?;
    if colour != "rgb(1, 2, 3)" {
        return Err(format!(
            "the injected sheet made the body {colour:?}, not rgb(1, 2, 3); a strict \
             style policy must not disable content sheets"
        ));
    }
    let text = rules
        .get(1)
        .and_then(|rule| rule.text())
        .ok_or_else(|| "the bundle lost its script".to_owned())?;
    engine
        .evaluate(view, &content_script(&rules[1], 1, text))
        .map_err(|error| format!("the content script did not run: {error}"))?;
    let marked = engine
        .evaluate(view, "document.body.dataset.anansiReader")
        .map_err(|error| format!("the page did not answer with its marker: {error}"))?;
    if marked != "on" {
        return Err(format!(
            "the content script left the marker {marked:?}, not on"
        ));
    }
    engine
        .evaluate(view, CONTENT_CLEANUP)
        .map_err(|error| format!("the cleanup did not run: {error}"))?;
    let left = engine
        .evaluate(view, "document.adoptedStyleSheets.length")
        .map_err(|error| format!("the page did not answer after cleanup: {error}"))?;
    if left != "0" {
        return Err(format!("the cleanup left {left} sheets behind"));
    }
    Ok(())
}

/// A page served from a local listener so the host guard sees `localhost`.
fn scoped_content_page() -> Result<String, String> {
    let listener = TcpListener::bind("127.0.0.1:0")
        .map_err(|error| format!("binding the scoped page failed: {error}"))?;
    let port = listener
        .local_addr()
        .map_err(|error| format!("reading the scoped page's port failed: {error}"))?
        .port();
    thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut request = [0u8; 1024];
            let _ = stream.read(&mut request);
            let body = "<!doctype html><title>scoped</title><p id='included'>included</p><p id='excluded'>excluded</p><p id='other'>other</p><p id='generic'>generic</p>";
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            let _ = stream.write_all(response.as_bytes());
        }
    });
    Ok(format!("http://localhost:{port}/"))
}

/// A scoped sheet hides on its included host, stays absent on an excluded or
/// unrelated host, and a generic sheet needs no host guard.
fn check_scoped_content(engine: &mut ChromiumEngine, view: ViewId) -> Result<(), String> {
    let page = scoped_content_page()?;
    let mut bundle: Value =
        serde_json::from_str(include_str!("../../../../protocol/fixtures/policy.json"))
            .map_err(|error| format!("the policy fixture is not JSON: {error}"))?;
    bundle["content"] = json!([
        {
            "kind": "css",
            "mode": "adblock",
            "text": "#included { display: none !important; }",
            "sites": ["LocalHost"]
        },
        {
            "kind": "css",
            "mode": "adblock",
            "text": "#excluded { display: none !important; }",
            "sites": ["localhost"],
            "exclude-sites": ["localhost"]
        },
        {
            "kind": "css",
            "mode": "adblock",
            "text": "#other { display: none !important; }",
            "sites": ["example.com"]
        },
        {
            "kind": "css",
            "mode": "adblock",
            "text": "#generic { display: none !important; }"
        }
    ]);
    let bundle = Bundle::decode(&bundle.to_string())
        .map_err(|error| format!("the scoped content bundle does not decode: {error}"))?;
    let rules = bundle.content();
    load_page(engine, view, &page)?;
    let cases = [
        (0, "included", "ok", "none"),
        (1, "excluded", "skipped", "block"),
        (2, "other", "skipped", "block"),
        (3, "generic", "ok", "none"),
    ];
    for (index, element, expected_answer, expected_display) in cases {
        let text = rules
            .get(index)
            .and_then(|rule| rule.text())
            .ok_or_else(|| format!("the scoped bundle lost rule {index}"))?;
        let answered = engine
            .evaluate(view, &content_script(&rules[index], index, text))
            .map_err(|error| format!("the scoped sheet {index} did not run: {error}"))?;
        if answered != expected_answer {
            return Err(format!(
                "scoped sheet {index} answered {answered:?}, not {expected_answer:?}"
            ));
        }
        let script = format!("getComputedStyle(document.getElementById('{element}')).display");
        let display = engine
            .evaluate(view, &script)
            .map_err(|error| format!("the page did not answer for #{element}: {error}"))?;
        if display != expected_display {
            return Err(format!(
                "scoped sheet {index} left #{element} {display:?}, not {expected_display:?}"
            ));
        }
    }
    Ok(())
}

/// A page with more than 400 characters in its article and chrome around it.
const ARTICLE_PAGE: &str = concat!(
    "data:text/html,<meta http-equiv='Content-Security-Policy' content=\"style-src 'none'\">",
    "<header>menu</header><article><h1>A story</h1><p>",
    "This is a long paragraph with enough words to look like an article.  A reader ",
    "mode needs a real measure of text before it takes over a page.  This paragraph ",
    "repeats itself so the count passes the minimum; the content is not the point.  ",
    "A page can be long and still be unreadable, but this one carries a story in an ",
    "article element, which is the shape the reader mode looks for.  The navigation ",
    "and the footer around it are what the sheet hides.  The words keep coming so ",
    "the text passes four hundred characters without a synthetic filler block.  ",
    "This is another sentence, and another one after it, until the article is long ",
    "enough to be worth reading in a quiet column of its own.  The end.",
    "</p></article><footer>end</footer>"
);

/// A page with no article at all: the reader must refuse it by name.
const REFUSAL_PAGE: &str = "data:text/html,<meta http-equiv='Content-Security-Policy' content=\"style-src 'none'\"><main><p>short</p></main>";

/// The reader's real rules, read from the Scheme file with the core's own interpreter.
///
/// The test does not copy the sheet or the script: a regression in `reader.scm` must
/// fail here, or the check would only prove that a copy agrees with itself.
fn reader_rules() -> Result<(String, String), String> {
    let guile = std::env::var("ANANSI_GUILE").unwrap_or_else(|_| "guile".to_owned());
    let expression = "(use-modules (anansi modes reader) (json))\
         (display (scm->json-string (list->vector\
           (map (lambda (rule) (assoc-ref rule \"text\"))\
             (reader-rules #f #f #f)))))";
    let output = Command::new(&guile)
        .current_dir(env!("CARGO_MANIFEST_DIR"))
        .args(["-L", "../../..", "-L", "../../../core", "-c", expression])
        .output()
        .map_err(|error| format!("the reader rules need {guile}: {error}"))?;
    if !output.status.success() {
        return Err(format!(
            "the reader rules did not load: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    let rules: Vec<String> = serde_json::from_slice(&output.stdout)
        .map_err(|error| format!("the reader rules are not two strings: {error}"))?;
    match rules.as_slice() {
        [css, script] => Ok((css.clone(), script.clone())),
        other => Err(format!(
            "reader mode compiles {} rules, not two",
            other.len()
        )),
    }
}

/// The real reader mode on a real page: `on` for an article, `refused` without one,
/// and no blank page in either case.
fn check_reader(engine: &mut ChromiumEngine, view: ViewId) -> Result<(), String> {
    let (css, script) = reader_rules()?;
    let mut bundle: Value =
        serde_json::from_str(include_str!("../../../../protocol/fixtures/policy.json"))
            .map_err(|error| format!("the policy fixture is not JSON: {error}"))?;
    bundle["content"] = json!([
        { "kind": "css", "mode": "reader", "text": css },
        { "kind": "script", "mode": "reader", "text": script }
    ]);
    let bundle = Bundle::decode(&bundle.to_string())
        .map_err(|error| format!("the reader bundle does not decode: {error}"))?;
    let rules = bundle.content();

    load_page(engine, view, ARTICLE_PAGE)?;
    engine
        .evaluate(view, &content_script(&rules[0], 0, &css))
        .map_err(|error| format!("the reader sheet did not run: {error}"))?;
    engine
        .evaluate(view, &content_script(&rules[1], 1, &script))
        .map_err(|error| format!("the reader script did not run: {error}"))?;
    let state = engine
        .evaluate(view, "document.documentElement.dataset.anansiReader")
        .map_err(|error| format!("the reader page did not report its state: {error}"))?;
    if state != "on" {
        return Err(format!(
            "reader mode marked an article page {state:?}, not on"
        ));
    }
    let measure = engine
        .evaluate(view, "getComputedStyle(document.body).maxWidth")
        .map_err(|error| format!("the reader page did not report its measure: {error}"))?;
    if measure != "672px" {
        return Err(format!(
            "reader mode measured the body {measure:?}, not 672px"
        ));
    }
    let chrome = engine
        .evaluate(
            view,
            "getComputedStyle(document.querySelector('header')).display",
        )
        .map_err(|error| format!("the reader page did not report its chrome: {error}"))?;
    if chrome != "none" {
        return Err(format!("reader mode left the header {chrome:?}, not none"));
    }

    load_page(engine, view, REFUSAL_PAGE)?;
    engine
        .evaluate(view, &content_script(&rules[0], 0, &css))
        .map_err(|error| format!("the refusal sheet did not run: {error}"))?;
    engine
        .evaluate(view, &content_script(&rules[1], 1, &script))
        .map_err(|error| format!("the refusal script did not run: {error}"))?;
    let state = engine
        .evaluate(view, "document.documentElement.dataset.anansiReader")
        .map_err(|error| format!("the refusal page did not report its state: {error}"))?;
    if state != "refused" {
        return Err(format!(
            "reader mode marked a page without an article {state:?}, not refused"
        ));
    }
    let refusal = engine
        .evaluate(
            view,
            "getComputedStyle(document.documentElement, '::after').content",
        )
        .map_err(|error| format!("the refusal page did not report its sentence: {error}"))?;
    if !refusal.contains("Reader mode") {
        return Err(format!(
            "a refused page showed {refusal:?}, not the reader's sentence"
        ));
    }
    engine
        .evaluate(view, CONTENT_CLEANUP)
        .map_err(|error| format!("the reader cleanup did not run: {error}"))?;
    Ok(())
}
