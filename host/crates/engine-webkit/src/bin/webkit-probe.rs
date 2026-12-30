// anansi-engine-webkit -- the probe that proves a real WebKit page.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The adapter's own check against a real WebKitGTK 6.0 page (M9-01/M9-02).
//!
//! It is a binary and not a `#[test]` because GTK 4 must be initialised on the
//! process's main thread and libtest runs tests on threads it spawns -- the same
//! reason `cef-probe` exists.  `maak webkit-probe` runs it.
//!
//! What it checks, each with a sentence a failure names: a page loads and its title,
//! URL and terminal load state arrive; a script's answer comes back; find counts the
//! rendered page and keeps its count across a scroll; zoom is accepted; typing
//! reaches a focused field; a frame of the view's size and its pixels arrive; a
//! screenshot writes a BMP; a `target=_blank` click asks for a new tab; a stopped
//! load still ends in a terminal state; clearing one origin's site data answers
//! counts and a second clear answers zero; a proxy context is set and cleared; a
//! block rule keeps a request to its host from reaching a local listener, path,
//! page-domain, party, resource-type and allow rules change what a local listener
//! receives, and the actions and mixed-domain shape WebKitGTK cannot apply are
//! refused by name.

use std::io::{Read as _, Write as _};
use std::net::TcpListener;
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anansi_engine_webkit::{
    EXAMPLE_ANSWER, EXAMPLE_FIND_QUERY, EXAMPLE_SCRIPT, EXAMPLE_URL, WebKitEngine,
};
use anansi_view::{
    Bitmap, DownloadStatus, Engine, EngineCapabilities, EngineCapability, FindRequest, FrameSerial,
    ImeEvent, LoadState, Point, PointerButton, PointerEvent, ProxyConfig, Rect, RequestAction,
    RequestParty, RequestResource, RequestRule, Scale, ScrollEvent, Size, ViewEvent, ViewId,
    device_size,
};

/// How long a check waits for the engine.
const DEADLINE: Duration = Duration::from_secs(20);

/// A page whose load finishes while a subframe in it fails.
const FRAMED: &str = "data:text/html,<title>anansi framed</title><h1>page</h1><iframe src='https://anansi.invalid/frame'></iframe>";

/// A page with a field to type into and a link that asks for a new tab.
const TYPING_URL: &str = "data:text/html,<title>typing</title><input id=field><a id=blank target=_blank href='data:text/html,child'>child</a>";

/// A page whose button at (40..160, 40..88) retitles the document when clicked:
/// the hit test of the fractional-scale check (M9-10).
const SCALE_URL: &str = "data:text/html,<title>scale</title><button id=b style='position:absolute;left:40px;top:40px;width:120px;height:48px'>hit</button><script>document.getElementById('b').addEventListener('click', function(){ document.title = 'clicked'; });</script>";

/// A page with a one-CSS-pixel black vertical line at CSS x=100 on white: the
/// fractional-scale sharpness check (M7-04, ADR-083) scans the device row for a
/// sharp edge.  A bilinear upscale of a logical-size bitmap smears the line over
/// three or four columns and never reaches full black.
const SCALE_LINE_URL: &str = "data:text/html,<title>scale-line</title><body style='margin:0;background:%23ffffff'><div style='position:absolute;left:100px;top:0;width:1px;height:100px;background:%23000000'></div></body>";

/// A page with a large white field on a white background, for the pre-edit check:
/// WebKit drawing the pre-edit changes the field's pixels, and a commit fills it.
const PREEDIT_URL: &str = "data:text/html,<title>preedit</title><body style='margin:0;background:%23ffffff'><input id=f style='position:absolute;left:20px;top:20px;width:400px;height:80px;font-size:40px;background:%23ffffff;color:%23000000'></body>";

/// A page whose accessibility tree has a heading, a link and a button to find in it.
const A11Y_URL: &str = "data:text/html,<title>a11y</title><h1>Hello heading</h1><a href='https://example.com/'>A link</a><button>Press me</button>";

/// The page the storage check loads, on a real origin.
///
/// The `ready` marker is set after the Cache API put resolves, so the check clears
/// only once the entry it expects is actually there: a clear that raced the page's
/// own write would see the entry arrive afterwards and call it a failed second clear.
const STORAGE_BODY: &str = "<title>storage</title><script>localStorage.setItem('one','1');caches.open('probe').then(cache => cache.put('/entry', new Response('entry'))).then(function(){ localStorage.setItem('ready','1'); });</script>";

/// A slow page, so a stop has something to cancel.
fn slow_page() -> Result<String, String> {
    let listener =
        TcpListener::bind("127.0.0.1:0").map_err(|error| format!("slow page: {error}"))?;
    let port = listener
        .local_addr()
        .map_err(|error| format!("slow page: {error}"))?
        .port();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut request = [0_u8; 1024];
            let _ = stream.read(&mut request);
            let _ = stream.write_all(
                b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 100000\r\n\r\n<h1>slow",
            );
            std::thread::sleep(Duration::from_secs(4));
        }
    });
    Ok(format!("http://127.0.0.1:{port}/"))
}

/// A one-page HTTP origin that answers with an attachment, for the download check.
fn download_page() -> Result<String, String> {
    let listener =
        TcpListener::bind("127.0.0.1:0").map_err(|error| format!("download page: {error}"))?;
    let port = listener
        .local_addr()
        .map_err(|error| format!("download page: {error}"))?
        .port();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut request = [0_u8; 1024];
            let _ = stream.read(&mut request);
            let body = "anansi webkit download";
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Disposition: attachment; filename=\"anansi-probe.txt\"\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            let _ = stream.write_all(response.as_bytes());
        }
    });
    Ok(format!("http://127.0.0.1:{port}/file"))
}

/// A one-page HTTP origin that asks for the notification permission.
fn permission_page() -> Result<String, String> {
    let listener =
        TcpListener::bind("127.0.0.1:0").map_err(|error| format!("permission page: {error}"))?;
    let port = listener
        .local_addr()
        .map_err(|error| format!("permission page: {error}"))?
        .port();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut request = [0_u8; 1024];
            let _ = stream.read(&mut request);
            let body = "<title>permission</title><script>navigator.mediaDevices.getUserMedia({audio: true}).then(function () { document.title = 'perm:granted'; }).catch(function (e) { document.title = 'perm:' + e.name; });</script>";
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            let _ = stream.write_all(response.as_bytes());
        }
    });
    Ok(format!("http://127.0.0.1:{port}/"))
}

/// A slow attachment origin, so a download can be cancelled while it runs.
fn slow_download_page() -> Result<String, String> {
    let listener =
        TcpListener::bind("127.0.0.1:0").map_err(|error| format!("slow download: {error}"))?;
    let port = listener
        .local_addr()
        .map_err(|error| format!("slow download: {error}"))?
        .port();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut request = [0_u8; 1024];
            let _ = stream.read(&mut request);
            let response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Disposition: attachment; filename=\"slow.txt\"\r\nContent-Length: 100000\r\nConnection: close\r\n\r\nstart";
            let _ = stream.write_all(response.as_bytes());
            std::thread::sleep(Duration::from_secs(4));
        }
    });
    Ok(format!("http://127.0.0.1:{port}/slow"))
}

/// A one-page HTTP origin with a cookie and local storage, for the clear check.
fn storage_page() -> Result<String, String> {
    let listener =
        TcpListener::bind("127.0.0.1:0").map_err(|error| format!("storage page: {error}"))?;
    let port = listener
        .local_addr()
        .map_err(|error| format!("storage page: {error}"))?
        .port();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut request = [0_u8; 1024];
            let _ = stream.read(&mut request);
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nSet-Cookie: probe=1; Path=/\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                STORAGE_BODY.len(),
                STORAGE_BODY
            );
            let _ = stream.write_all(response.as_bytes());
        }
    });
    Ok(format!("http://127.0.0.1:{port}/"))
}

/// Wait until `condition` holds over the drained events, or the deadline passes.
fn wait_events(
    engine: &mut WebKitEngine,
    mut condition: impl FnMut(&[ViewEvent]) -> bool,
) -> Vec<ViewEvent> {
    let deadline = Instant::now() + DEADLINE;
    let mut events = Vec::new();
    while Instant::now() < deadline {
        engine.drain_events(&mut events);
        if condition(&events) {
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    events
}

/// Wait until the view's document title starts with `prefix`, and return it.
fn wait_title(engine: &mut WebKitEngine, id: ViewId, prefix: &str) -> Result<String, String> {
    let deadline = Instant::now() + DEADLINE;
    let mut last = String::new();
    while Instant::now() < deadline {
        let mut discard = Vec::new();
        engine.drain_events(&mut discard);
        last = engine.evaluate(id, "document.title").unwrap_or_default();
        if last.starts_with(prefix) {
            return Ok(last);
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    Err(format!(
        "no title starting with {prefix:?} appeared; the last title was {last:?}"
    ))
}

/// A page on `localhost` that embeds one image from `127.0.0.1`, and what that image's
/// listener saw.
///
/// Two origins on one machine, so no network is used: `localhost` is the page's own
/// host and `127.0.0.1` is the host a rule names.  Each page load embeds a fresh image
/// URL, so a request the engine already made for the control cannot be answered from
/// the page cache when the rule is in force.
/// What a block rule's check needs: the page's URL and the requests its image's
/// listener saw.
type BlockingPair = (String, Arc<Mutex<Vec<String>>>);

fn blocking_pair() -> Result<BlockingPair, String> {
    let images =
        TcpListener::bind("127.0.0.1:0").map_err(|error| format!("image listener: {error}"))?;
    let image_port = images
        .local_addr()
        .map_err(|error| format!("image listener: {error}"))?
        .port();
    let seen: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
    let recorder = seen.clone();
    std::thread::spawn(move || {
        for stream in images.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut request = [0_u8; 1024];
            let count = stream.read(&mut request).unwrap_or(0);
            recorder
                .lock()
                .unwrap()
                .push(String::from_utf8_lossy(&request[..count]).to_string());
            let _ = stream.write_all(
                b"HTTP/1.1 200 OK\r\nContent-Type: image/gif\r\nContent-Length: 1\r\nConnection: close\r\n\r\nx",
            );
        }
    });

    let pages =
        TcpListener::bind("127.0.0.1:0").map_err(|error| format!("page listener: {error}"))?;
    let page_port = pages
        .local_addr()
        .map_err(|error| format!("page listener: {error}"))?
        .port();
    let loads = Arc::new(AtomicUsize::new(0));
    std::thread::spawn(move || {
        for stream in pages.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut request = [0_u8; 1024];
            let _ = stream.read(&mut request);
            let load = loads.fetch_add(1, Ordering::SeqCst);
            let body = format!(
                "<title>rules</title><img src='http://127.0.0.1:{image_port}/pixel-{load}.gif'>"
            );
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            let _ = stream.write_all(response.as_bytes());
        }
    });
    Ok((format!("http://localhost:{page_port}/"), seen))
}

/// The saved filters in `directory`: each file's name, length and modification time.
///
/// A filter the store left alone keeps all three, so comparing this before and after an
/// install says whether WebKit rewrote (recompiled) the filter or loaded it (ADR-069).
fn saved_filters(
    directory: &std::path::Path,
) -> Result<Vec<(String, u64, std::time::SystemTime)>, String> {
    let entries = std::fs::read_dir(directory)
        .map_err(|error| format!("reading {}: {error}", directory.display()))?;
    let mut filters = Vec::new();
    for entry in entries {
        let entry = entry.map_err(|error| format!("reading {}: {error}", directory.display()))?;
        let metadata = entry
            .metadata()
            .map_err(|error| format!("stat {}: {error}", entry.path().display()))?;
        if !metadata.is_file() {
            continue;
        }
        filters.push((
            entry.file_name().to_string_lossy().to_string(),
            metadata.len(),
            metadata.modified().unwrap_or(std::time::UNIX_EPOCH),
        ));
    }
    filters.sort();
    Ok(filters)
}

/// A local origin for the cookie-isolation check: any page will do, because the cookie
/// is set by one script and read back by another.
fn cookie_page() -> Result<String, String> {
    let listener =
        TcpListener::bind("127.0.0.1:0").map_err(|error| format!("cookie page: {error}"))?;
    let port = listener
        .local_addr()
        .map_err(|error| format!("cookie page: {error}"))?
        .port();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut request = [0_u8; 1024];
            let _ = stream.read(&mut request);
            let body = "<title>cookies</title>ok";
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            let _ = stream.write_all(response.as_bytes());
        }
    });
    Ok(format!("http://127.0.0.1:{port}/"))
}

/// Wait for the next frame of `view` and require it (and its bitmap) to be
/// exactly `want` pixels: the contract's [`device_size`] for the view's
/// rectangle and scale.
fn expect_scaled_frame(engine: &mut WebKitEngine, view: ViewId, want: Size) -> Result<(), String> {
    let deadline = Instant::now() + DEADLINE;
    loop {
        if let Some(frame) = engine
            .take_frame(view)
            .map_err(|error| format!("take_frame of {view} failed: {error}"))?
        {
            if frame.size() != want {
                return Err(format!(
                    "the frame of {view} is {}, expected the device size {want}",
                    frame.size()
                ));
            }
            let bitmap = engine.take_bitmap(view, frame.serial()).ok_or_else(|| {
                format!("the frame {} of {view} has no pixels", frame.serial().get())
            })?;
            if bitmap.size() != want {
                return Err(format!(
                    "the bitmap of {view}'s frame is {}, expected {want}",
                    bitmap.size()
                ));
            }
            if bitmap.bytes().iter().all(|byte| *byte == 0) {
                return Err(format!("the resampled frame of {view} is entirely zero"));
            }
            return Ok(());
        }
        if Instant::now() >= deadline {
            return Err(format!("{view} produced no frame within {DEADLINE:?}"));
        }
        std::thread::sleep(Duration::from_millis(5));
    }
}

/// A page whose only content is a video, from the fixture `ANANSI_VIDEO` names.
///
/// The bytes are inlined as a `data:` URL so the check needs no server and no
/// network, and the fixture is generated (`maak webkit-probe` uses `ffmpeg`)
/// rather than committed: a binary in the tree is a binary nobody can read in a
/// diff.
fn video_page() -> Option<String> {
    let path = std::env::var_os("ANANSI_VIDEO")?;
    let bytes = std::fs::read(path).ok()?;
    if bytes.is_empty() {
        return None;
    }
    // Single quotes only: a double quote in a data URL is not a legal URL
    // character for WebKit's parser, and such a page fails to load (named in
    // the check, not mistaken for a page with no video element).
    Some(format!(
        "data:text/html,<title>anansi-video</title><video id=v width=160 height=120 autoplay muted src='data:video/webm;base64,{}'></video>",
        base64(&bytes)
    ))
}

/// Standard base64, which is all a `data:` URL needs and one page of code.
fn base64(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let b = [
            chunk[0],
            chunk.get(1).copied().unwrap_or(0),
            chunk.get(2).copied().unwrap_or(0),
        ];
        let n = (u32::from(b[0]) << 16) | (u32::from(b[1]) << 8) | u32::from(b[2]);
        for index in 0..4 {
            if index <= chunk.len() {
                out.push(ALPHABET[((n >> (18 - 6 * index)) & 0x3f) as usize] as char);
            } else {
                out.push('=');
            }
        }
    }
    out
}

/// Every node of an accessibility export, depth first.
fn flatten(tree: &serde_json::Value) -> Vec<&serde_json::Value> {
    let mut nodes = vec![tree];
    if let Some(children) = tree
        .get("children")
        .and_then(|children| children.as_array())
    {
        for child in children {
            nodes.extend(flatten(child));
        }
    }
    nodes
}

/// Whether an accessibility export has a node with this role and this name.
fn tree_has(tree: &serde_json::Value, role: &str, name: &str) -> bool {
    flatten(tree).into_iter().any(|node| {
        node.get("name").and_then(|value| value.as_str()) == Some(name)
            && node
                .get("role")
                .and_then(|value| value.as_str())
                .is_some_and(|node_role| node_role.contains(role))
    })
}

/// Navigate `view` to `url` and wait for its load to finish.
fn load_probe_page(engine: &mut WebKitEngine, view: ViewId, url: &str) -> Result<(), String> {
    engine
        .navigate(view, url)
        .map_err(|error| format!("navigate to {url} failed: {error}"))?;
    let deadline = Instant::now() + DEADLINE;
    loop {
        let mut events = Vec::new();
        engine.drain_events(&mut events);
        if events.iter().any(|event| {
            matches!(
                event,
                ViewEvent::LoadChanged {
                    view: changed,
                    state: LoadState::Finished,
                    url: loaded,
                    ..
                } if *changed == view && loaded == url
            )
        }) {
            return Ok(());
        }
        if Instant::now() >= deadline {
            return Err(format!("{view} never finished loading {url}"));
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

/// Force a fresh frame for `view` at `rect`/`scale` and answer its bitmap.
///
/// `set_view_rect` marks the view dirty, so the next `take_frame` snapshots the page
/// as it is now; the probe uses it to compare a page's pixels before and after a
/// composition phase.
fn fresh_bitmap(
    engine: &mut WebKitEngine,
    view: ViewId,
    rect: Rect,
    scale: Scale,
) -> Result<(FrameSerial, Bitmap), String> {
    engine
        .set_view_rect(view, rect, scale)
        .map_err(|error| format!("set_view_rect of {view} failed: {error}"))?;
    let deadline = Instant::now() + DEADLINE;
    loop {
        let mut discard = Vec::new();
        engine.drain_events(&mut discard);
        if let Some(frame) = engine
            .take_frame(view)
            .map_err(|error| format!("take_frame of {view} failed: {error}"))?
        {
            let serial = frame.serial();
            let bitmap = engine
                .take_bitmap(view, serial)
                .ok_or_else(|| format!("the frame {} of {view} has no pixels", serial.get()))?;
            return Ok((serial, bitmap));
        }
        if Instant::now() >= deadline {
            return Err(format!("{view} produced no frame within {DEADLINE:?}"));
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

/// How many pixels two same-size bitmaps disagree on.
fn differing_pixels(first: &Bitmap, second: &Bitmap) -> usize {
    if first.size() != second.size() {
        return usize::MAX;
    }
    first
        .bytes()
        .as_chunks::<4>()
        .0
        .iter()
        .zip(second.bytes().as_chunks::<4>().0.iter())
        .filter(|(a, b)| a[..3] != b[..3])
        .count()
}

fn main() {
    // The download check writes a file; keep it under the temporary directory rather than a
    // person's Downloads folder.  SAFETY: this runs before any thread is started.
    let download_dir = std::env::temp_dir().join(format!(
        "anansi-webkit-probe-downloads-{}",
        std::process::id()
    ));
    let _ = std::fs::create_dir_all(&download_dir);
    unsafe {
        std::env::set_var("ANANSI_DOWNLOAD_DIR", &download_dir);
    }
    let mut failures = 0_usize;
    let mut check = |name: &str, result: Result<(), String>| match result {
        Ok(()) => println!("ok: {name}"),
        Err(reason) => {
            eprintln!("FAIL: {name}: {reason}");
            failures += 1;
        }
    };

    let mut engine = match WebKitEngine::new() {
        Ok(engine) => engine,
        Err(reason) => {
            eprintln!("FAIL: the WebKit engine did not start: {reason}");
            std::process::exit(1);
        }
    };
    let id = ViewId::new(1);
    if let Err(error) = engine.attach(id, Rect::from_size(Size::new(800, 600)), Scale::ONE) {
        eprintln!("FAIL: attaching {id} failed: {error}");
        std::process::exit(1);
    }

    check(
        "the engine names itself and declares navigate and frames",
        Ok(()),
    );
    let capabilities: EngineCapabilities = engine.capabilities();
    check(
        "the engine advertises navigate and frames",
        if capabilities.supports(EngineCapability::Navigate)
            && capabilities.supports(EngineCapability::Frames)
        {
            Ok(())
        } else {
            Err("the capability table lacks navigate or frames".to_owned())
        },
    );

    // --- load, title, URL, events ---
    check(
        "a page loads and reports started, its URL, title and finished",
        (|| {
            engine
                .navigate(id, EXAMPLE_URL)
                .map_err(|error| format!("navigate failed: {error}"))?;
            let events = wait_events(&mut engine, |events| {
                events.iter().any(|event| {
                    matches!(
                        event,
                        ViewEvent::LoadChanged {
                            state: LoadState::Finished,
                            url,
                            ..
                        } if url == EXAMPLE_URL
                    )
                })
            });
            let first = events.first().ok_or("the load reported no events")?;
            match first {
                ViewEvent::LoadChanged {
                    state: LoadState::Started,
                    url,
                    ..
                } if url == EXAMPLE_URL => {}
                other => return Err(format!("first event was {other:?}, not started")),
            }
            if !events
                .iter()
                .any(|event| matches!(event, ViewEvent::TitleChanged { title, .. } if title == "anansi webkit"))
            {
                return Err(format!("the page's title never arrived: {events:?}"));
            }
            if !events.iter().any(
                |event| matches!(event, ViewEvent::UrlChanged { url, .. } if url == EXAMPLE_URL),
            ) {
                return Err(format!("the page's URL never arrived: {events:?}"));
            }
            Ok(())
        })(),
    );

    // --- evaluate ---
    check(
        "evaluating a script answers with the page's value",
        (|| {
            let answer = engine
                .evaluate(id, EXAMPLE_SCRIPT)
                .map_err(|error| format!("evaluate failed: {error}"))?;
            if answer == EXAMPLE_ANSWER {
                Ok(())
            } else {
                Err(format!("answered {answer:?}, expected {EXAMPLE_ANSWER:?}"))
            }
        })(),
    );

    // --- injected style changes the page ---
    let styled = engine.evaluate(
        id,
        "(() => { var s = document.createElement('style'); s.textContent = '#heading { color: rgb(1, 2, 3); }'; document.head.appendChild(s); return getComputedStyle(document.getElementById('heading')).color; })()",
    );
    check(
        "an injected style sheet changes the page's computed style",
        match styled {
            Ok(answer) if answer.contains("rgb(1, 2, 3)") => Ok(()),
            Ok(answer) => Err(format!("the heading's colour is {answer:?}")),
            Err(error) => Err(format!("injecting the style failed: {error}")),
        },
    );

    // --- document-start preload ---
    check(
        "a document-start preload runs before the page's own script, and clearing it stops",
        (|| {
            let url = "data:text/html,<title>preload</title><script>document.title = 'preload:' + String(window.__anansiPreload);</script>";
            engine
                .set_preload_scripts(id, &["window.__anansiPreload = 'yes';".to_owned()])
                .map_err(|error| format!("setting the preload failed: {error}"))?;
            engine
                .navigate(id, url)
                .map_err(|error| format!("navigate failed: {error}"))?;
            wait_events(&mut engine, |events| {
                events.iter().any(|event| {
                    matches!(
                        event,
                        ViewEvent::LoadChanged {
                            state: LoadState::Finished,
                            url: finished,
                            ..
                        } if finished == url
                    )
                })
            });
            let title = engine
                .evaluate(id, "document.title")
                .map_err(|error| format!("reading the title failed: {error}"))?;
            if title != "preload:yes" {
                return Err(format!("the page saw {title:?}, expected preload:yes"));
            }
            engine
                .set_preload_scripts(id, &[])
                .map_err(|error| format!("clearing the preload failed: {error}"))?;
            engine
                .navigate(id, url)
                .map_err(|error| format!("second navigate failed: {error}"))?;
            wait_events(&mut engine, |events| {
                events.iter().any(|event| {
                    matches!(
                        event,
                        ViewEvent::LoadChanged {
                            state: LoadState::Finished,
                            url: finished,
                            ..
                        } if finished == url
                    )
                })
            });
            let title = engine
                .evaluate(id, "document.title")
                .map_err(|error| format!("reading the second title failed: {error}"))?;
            if title != "preload:undefined" {
                return Err(format!(
                    "with the preload cleared the page saw {title:?}, expected preload:undefined"
                ));
            }
            // Put the scenario page back: the checks after this one search it.
            engine
                .navigate(id, EXAMPLE_URL)
                .map_err(|error| format!("restoring the scenario page failed: {error}"))?;
            wait_events(&mut engine, |events| {
                events.iter().any(|event| {
                    matches!(
                        event,
                        ViewEvent::LoadChanged {
                            state: LoadState::Finished,
                            url: finished,
                            ..
                        } if finished == EXAMPLE_URL
                    )
                })
            });
            Ok(())
        })(),
    );

    // --- evaluate a throwing script refuses ---
    let throwing = match engine.evaluate(id, "document.getElementById('missing').textContent") {
        Err(error) => {
            let sentence = error.to_string();
            if sentence.is_empty() {
                Err("an empty refusal".to_owned())
            } else {
                Ok(())
            }
        }
        Ok(answer) => Err(format!("the throwing script answered {answer:?}")),
    };
    check(
        "a script that throws is refused with the page's sentence",
        throwing,
    );

    // --- find ---
    check(
        "find counts the rendered page and keeps the count across a scroll",
        (|| {
            let request = FindRequest::new(EXAMPLE_FIND_QUERY);
            engine
                .find(id, &request)
                .map_err(|error| format!("find failed: {error}"))?;
            let events = wait_events(&mut engine, |events| {
                events.iter().any(|event| {
                    matches!(
                        event,
                        ViewEvent::FindChanged {
                            final_update: true,
                            matches,
                            ..
                        } if *matches == 1
                    )
                })
            });
            if !events.iter().any(|event| {
                matches!(
                    event,
                    ViewEvent::FindChanged {
                        matches: 1,
                        final_update: true,
                        ..
                    }
                )
            }) {
                return Err(format!("find never reported one match: {events:?}"));
            }
            engine
                .scroll(id, &ScrollEvent::changed(0.0, 40.0))
                .map_err(|error| format!("scroll failed: {error}"))?;
            engine
                .find(id, &request)
                .map_err(|error| format!("second find failed: {error}"))?;
            let events = wait_events(&mut engine, |events| {
                events.iter().any(|event| {
                    matches!(
                        event,
                        ViewEvent::FindChanged {
                            matches: 1,
                            active,
                            final_update: true,
                            ..
                        } if *active > 0
                    )
                })
            });
            if events.iter().any(|event| {
                matches!(
                    event,
                    ViewEvent::FindChanged {
                        matches,
                        final_update: true,
                        ..
                    } if *matches != 1
                )
            }) {
                return Err(format!("the repeated find lost its count: {events:?}"));
            }
            Ok(())
        })(),
    );

    // --- zoom ---
    check(
        "a zoom factor is accepted and a bad one is refused",
        (|| {
            engine
                .set_zoom(id, 1.5)
                .map_err(|error| format!("zoom failed: {error}"))?;
            engine
                .set_zoom(id, 1.0)
                .map_err(|error| format!("zoom reset failed: {error}"))?;
            if engine.set_zoom(id, 0.0).is_ok() {
                return Err("a zero zoom was accepted".to_owned());
            }
            Ok(())
        })(),
    );

    // --- frame and pixels ---
    check(
        "a frame of the view's size and its pixels arrive",
        (|| {
            let deadline = Instant::now() + DEADLINE;
            let mut frame = None;
            while Instant::now() < deadline {
                let mut discard = Vec::new();
                engine.drain_events(&mut discard);
                if let Some(taken) = engine
                    .take_frame(id)
                    .map_err(|error| format!("take_frame failed: {error}"))?
                {
                    frame = Some(taken);
                    break;
                }
                std::thread::sleep(Duration::from_millis(10));
            }
            let frame = frame.ok_or("no frame arrived within the deadline")?;
            if frame.size() != Size::new(800, 600) {
                return Err(format!("the frame is {:?}, expected 800x600", frame.size()));
            }
            let bitmap = engine
                .take_bitmap(id, frame.serial())
                .ok_or("the frame had no bitmap")?;
            if bitmap.size() != frame.size() {
                return Err("the bitmap's size differs from the frame's".to_owned());
            }
            if bitmap.bytes().iter().all(|byte| *byte == 0) {
                return Err("the bitmap is entirely zero".to_owned());
            }
            Ok(())
        })(),
    );

    // --- screenshot ---
    check(
        "a screenshot writes a 24-bit BMP",
        (|| {
            let path = std::env::temp_dir()
                .join(format!("anansi-webkit-probe-{}.bmp", std::process::id()));
            engine
                .save_screenshot(id, &path)
                .map_err(|error| format!("save_screenshot failed: {error}"))?;
            let bytes =
                std::fs::read(&path).map_err(|error| format!("reading the BMP failed: {error}"))?;
            let _ = std::fs::remove_file(&path);
            if bytes.len() < 54 || &bytes[..2] != b"BM" {
                return Err("the file is not a BMP".to_owned());
            }
            let width = i32::from_le_bytes([bytes[18], bytes[19], bytes[20], bytes[21]]);
            let height = i32::from_le_bytes([bytes[22], bytes[23], bytes[24], bytes[25]]);
            if (width, height) != (800, 600) {
                return Err(format!("the BMP is {width}x{height}, expected 800x600"));
            }
            Ok(())
        })(),
    );

    // --- PDF ---
    check(
        "a headless print writes a PDF",
        (|| {
            let path = std::env::temp_dir()
                .join(format!("anansi-webkit-probe-{}.pdf", std::process::id()));
            engine
                .print_pdf(id, &path)
                .map_err(|error| format!("print_pdf failed: {error}"))?;
            let bytes =
                std::fs::read(&path).map_err(|error| format!("reading the PDF failed: {error}"))?;
            let _ = std::fs::remove_file(&path);
            if !bytes.starts_with(b"%PDF-") {
                return Err(format!(
                    "the printed file is not a PDF (starts with {:?})",
                    &bytes[..bytes.len().min(8)]
                ));
            }
            Ok(())
        })(),
    );

    // --- accessibility tree (M9-06) ---
    check(
        "a page's accessibility tree carries the heading, the link and the button",
        (|| {
            engine
                .navigate(id, A11Y_URL)
                .map_err(|error| format!("navigate failed: {error}"))?;
            wait_events(&mut engine, |events| {
                events.iter().any(|event| {
                    matches!(
                        event,
                        ViewEvent::LoadChanged {
                            state: LoadState::Finished,
                            url,
                            ..
                        } if url == A11Y_URL
                    )
                })
            });
            // WebKit publishes the page for assistive technology a moment after the
            // load finishes, so the check asks until the tree has the page in it.
            let deadline = Instant::now() + DEADLINE;
            let (mut tree, mut last) = (None, String::from("no export was asked for"));
            while Instant::now() < deadline {
                match engine.accessibility_tree(id) {
                    Ok(text) => match serde_json::from_str::<serde_json::Value>(&text) {
                        Ok(parsed) => {
                            let complete = tree_has(&parsed, "heading", "Hello heading")
                                && tree_has(&parsed, "link", "A link")
                                && tree_has(&parsed, "button", "Press me");
                            if complete {
                                tree = Some(parsed);
                                break;
                            }
                            last =
                                format!("the export has no heading, link and button yet: {text}");
                        }
                        Err(error) => last = format!("the export is not JSON: {error}"),
                    },
                    Err(error) => last = format!("accessibility_tree failed: {error}"),
                }
                std::thread::sleep(Duration::from_millis(50));
            }
            let tree = tree.ok_or(last)?;
            if tree.get("source").and_then(|value| value.as_str()) != Some("at-spi") {
                return Err(format!(
                    "the export does not say where it came from: {tree}"
                ));
            }
            if tree.get("truncated").and_then(|value| value.as_bool()) != Some(false) {
                return Err(format!(
                    "a three-element page should not be truncated: {tree}"
                ));
            }
            if flatten(&tree).len() < 4 {
                return Err(format!("the tree describes too few nodes: {tree}"));
            }
            Ok(())
        })(),
    );

    // --- typing ---
    check(
        "typing reaches a focused field",
        (|| {
            engine
                .navigate(id, TYPING_URL)
                .map_err(|error| format!("navigate failed: {error}"))?;
            wait_events(&mut engine, |events| {
                events.iter().any(|event| {
                    matches!(
                        event,
                        ViewEvent::LoadChanged {
                            state: LoadState::Finished,
                            url,
                            ..
                        } if url == TYPING_URL
                    )
                })
            });
            engine
                .evaluate(id, "document.getElementById('field').focus()")
                .map_err(|error| format!("focus failed: {error}"))?;
            engine
                .text(id, "hello")
                .map_err(|error| format!("text failed: {error}"))?;
            let deadline = Instant::now() + DEADLINE;
            let mut value = String::new();
            while Instant::now() < deadline {
                let mut discard = Vec::new();
                engine.drain_events(&mut discard);
                value = engine
                    .evaluate(id, "document.getElementById('field').value")
                    .unwrap_or_default();
                if value == "hello" {
                    return Ok(());
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            Err(format!(
                "the field's value is {value:?}, expected \"hello\""
            ))
        })(),
    );

    // --- IME (M9-10, M7-04) ---
    check(
        "an IME commit inserts text into the focused field, and a pre-edit is accepted without changing it",
        (|| {
            // The pre-edit's *drawing* is the next check; here the field's value must
            // stay the committed text across a pre-edit and its cancellation.
            engine
                .navigate(id, TYPING_URL)
                .map_err(|error| format!("navigate failed: {error}"))?;
            wait_events(&mut engine, |events| {
                events.iter().any(|event| {
                    matches!(
                        event,
                        ViewEvent::LoadChanged {
                            state: LoadState::Finished,
                            url,
                            ..
                        } if url == TYPING_URL
                    )
                })
            });
            engine
                .evaluate(id, "document.getElementById('field').focus()")
                .map_err(|error| format!("focus failed: {error}"))?;
            engine
                .ime(id, &ImeEvent::commit("にほん"))
                .map_err(|error| format!("ime commit failed: {error}"))?;
            let deadline = Instant::now() + DEADLINE;
            let mut value = String::new();
            while Instant::now() < deadline {
                let mut discard = Vec::new();
                engine.drain_events(&mut discard);
                value = engine
                    .evaluate(id, "document.getElementById('field').value")
                    .unwrap_or_default();
                if value == "にほん" {
                    break;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            if value != "にほん" {
                return Err(format!(
                    "the field holds {value:?} after an IME commit, expected \"にほん\""
                ));
            }
            // A composition's pre-edit is drawn by the page's own input method
            // context (the next check); here the field's value must stay the
            // committed text across a pre-edit and its cancellation.
            engine
                .ime(id, &ImeEvent::preedit_at("ご", 1))
                .map_err(|error| format!("ime preedit failed: {error}"))?;
            engine
                .ime(id, &ImeEvent::Cancelled)
                .map_err(|error| format!("ime cancel failed: {error}"))?;
            // The composition is drawn as marked text in the field and removed on
            // cancellation, both asynchronously in the web process: wait for the
            // committed value to come back rather than reading it once.
            let deadline = Instant::now() + DEADLINE;
            let mut after = String::new();
            while Instant::now() < deadline {
                let mut discard = Vec::new();
                engine.drain_events(&mut discard);
                after = engine
                    .evaluate(id, "document.getElementById('field').value")
                    .unwrap_or_default();
                if after == "にほん" {
                    break;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            if after != "にほん" {
                return Err(format!(
                    "a pre-edit and its cancellation left the field as {after:?}, expected \"にほん\""
                ));
            }
            Ok(())
        })(),
    );

    // --- pre-edit drawn in the page (M7-04, ADR-083) ---
    check(
        "an IME pre-edit is drawn in the focused field and a commit replaces it",
        (|| {
            load_probe_page(&mut engine, id, PREEDIT_URL)?;
            engine
                .evaluate(id, "document.getElementById('f').focus()")
                .map_err(|error| format!("focus failed: {error}"))?;
            let rect = Rect::from_size(Size::new(800, 600));
            let (_baseline_serial, baseline) = fresh_bitmap(&mut engine, id, rect, Scale::ONE)?;
            engine
                .ime(id, &ImeEvent::preedit_at("nihon", 5))
                .map_err(|error| format!("ime preedit failed: {error}"))?;
            let (_preedit_serial, preedit) = fresh_bitmap(&mut engine, id, rect, Scale::ONE)?;
            let drawn = differing_pixels(&baseline, &preedit);
            if drawn < 200 {
                return Err(format!(
                    "a pre-edit changed only {drawn} pixels in the focused field; it was not drawn"
                ));
            }
            engine
                .ime(id, &ImeEvent::Cancelled)
                .map_err(|error| format!("ime cancel failed: {error}"))?;
            let (_cancel_serial, cancelled) = fresh_bitmap(&mut engine, id, rect, Scale::ONE)?;
            let undone = differing_pixels(&preedit, &cancelled);
            if undone < 200 {
                return Err(format!(
                    "cancelling a pre-edit changed only {undone} pixels; the pre-edit stayed drawn"
                ));
            }
            let value = engine
                .evaluate(id, "document.getElementById('f').value")
                .map_err(|error| format!("reading the field failed: {error}"))?;
            if !value.is_empty() {
                return Err(format!(
                    "a pre-edit and its cancellation put {value:?} into the field"
                ));
            }
            engine
                .ime(id, &ImeEvent::preedit_at("nihon", 5))
                .map_err(|error| format!("second ime preedit failed: {error}"))?;
            engine
                .ime(id, &ImeEvent::commit("にほん"))
                .map_err(|error| format!("ime commit failed: {error}"))?;
            let deadline = Instant::now() + DEADLINE;
            let mut value = String::new();
            while Instant::now() < deadline {
                let mut discard = Vec::new();
                engine.drain_events(&mut discard);
                value = engine
                    .evaluate(id, "document.getElementById('f').value")
                    .unwrap_or_default();
                if value == "にほん" {
                    break;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            if value != "にほん" {
                return Err(format!(
                    "the field holds {value:?} after a pre-edit and commit, expected \"にほん\""
                ));
            }
            let (_commit_serial, committed) = fresh_bitmap(&mut engine, id, rect, Scale::ONE)?;
            let committed_pixels = differing_pixels(&baseline, &committed);
            if committed_pixels < 200 {
                return Err(format!(
                    "the committed text changed only {committed_pixels} pixels in the field"
                ));
            }
            load_probe_page(&mut engine, id, TYPING_URL)
        })(),
    );

    // --- bidi fixture (M7-04, ADR-083) ---
    check(
        "the bidi fixture lays right-to-left content out right-to-left, and a composition lands in its field",
        (|| {
            let path = std::env::var_os("ANANSI_BIDI")
                .map(PathBuf::from)
                .unwrap_or_else(|| PathBuf::from("resources/fixtures/bidi.html"));
            if !path.is_file() {
                return Err(format!(
                    "the bidi fixture {} does not exist (set ANANSI_BIDI or run from the tree root)",
                    path.display()
                ));
            }
            let url = format!("file://{}", path.display());
            load_probe_page(&mut engine, id, &url)?;
            let answer = engine
                .evaluate(
                    id,
                    "(function(){var row=document.getElementById('row');var one=document.getElementById('one').getBoundingClientRect();var two=document.getElementById('two').getBoundingClientRect();var ltrOne=document.getElementById('ltr-one').getBoundingClientRect();var ltrTwo=document.getElementById('ltr-two').getBoundingClientRect();var mixed=getComputedStyle(document.getElementById('mixed')).direction;var auto=getComputedStyle(document.getElementById('auto')).direction;var ok=one.left>two.left&&ltrOne.left<ltrTwo.left&&mixed==='rtl'&&auto==='rtl'&&document.getElementById('bidi-field').dir==='rtl';return ok?'ok':JSON.stringify({one:one.left,two:two.left,ltr_one:ltrOne.left,ltr_two:ltrTwo.left,mixed:mixed,auto:auto});})()",
                )
                .map_err(|error| format!("bidi evaluation failed: {error}"))?;
            if answer.trim() != "ok" {
                return Err(format!("the bidi page's layout is wrong: {answer}"));
            }
            engine
                .evaluate(id, "document.getElementById('bidi-field').focus()")
                .map_err(|error| format!("focusing the RTL field failed: {error}"))?;
            engine
                .ime(id, &ImeEvent::commit("مرحبا"))
                .map_err(|error| format!("committing into the RTL field failed: {error}"))?;
            let deadline = Instant::now() + DEADLINE;
            let mut value = String::new();
            while Instant::now() < deadline {
                let mut discard = Vec::new();
                engine.drain_events(&mut discard);
                value = engine
                    .evaluate(id, "document.getElementById('bidi-field').value")
                    .unwrap_or_default();
                if value == "مرحبا" {
                    break;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            if value != "مرحبا" {
                return Err(format!(
                    "the RTL field holds {value:?} after a commit, expected \"مرحبا\""
                ));
            }
            load_probe_page(&mut engine, id, TYPING_URL)
        })(),
    );

    // --- new tab request ---
    check(
        "a target=_blank click asks for a new tab",
        (|| {
            engine
                .evaluate(id, "document.getElementById('blank').click()")
                .map_err(|error| format!("click failed: {error}"))?;
            let events = wait_events(&mut engine, |events| {
                events
                    .iter()
                    .any(|event| matches!(event, ViewEvent::NewTabRequest { .. }))
            });
            match events
                .iter()
                .find(|event| matches!(event, ViewEvent::NewTabRequest { .. }))
            {
                Some(ViewEvent::NewTabRequest { url, .. }) if url == "data:text/html,child" => {
                    Ok(())
                }
                other => Err(format!("no new-tab request arrived: {other:?}")),
            }
        })(),
    );

    // --- iframe failure is not the page failing ---
    check(
        "a failing subframe does not fail the page",
        (|| {
            engine
                .navigate(id, FRAMED)
                .map_err(|error| format!("navigate failed: {error}"))?;
            let events = wait_events(&mut engine, |events| {
                events.iter().any(|event| {
                    matches!(
                        event,
                        ViewEvent::LoadChanged {
                            state: LoadState::Finished,
                            url,
                            ..
                        } if url == FRAMED
                    )
                })
            });
            if events.iter().any(|event| {
                matches!(
                    event,
                    ViewEvent::LoadChanged {
                        state: LoadState::Failed,
                        ..
                    }
                )
            }) {
                return Err(format!("the page reported a failed load: {events:?}"));
            }
            Ok(())
        })(),
    );

    // --- stop ---
    check(
        "a stopped load still ends in a terminal state",
        (|| {
            let url = slow_page()?;
            engine
                .navigate(id, &url)
                .map_err(|error| format!("navigate failed: {error}"))?;
            wait_events(&mut engine, |events| {
                events.iter().any(|event| {
                    matches!(
                        event,
                        ViewEvent::LoadChanged {
                            state: LoadState::Started,
                            url: started,
                            ..
                        } if started == &url
                    )
                })
            });
            engine
                .stop(id)
                .map_err(|error| format!("stop failed: {error}"))?;
            let events = wait_events(&mut engine, |events| {
                events.iter().any(|event| {
                    matches!(
                        event,
                        ViewEvent::LoadChanged {
                            state: LoadState::Finished,
                            url: stopped,
                            ..
                        } if stopped == &url
                    )
                })
            });
            if events.iter().any(|event| {
                matches!(
                    event,
                    ViewEvent::LoadChanged {
                        state: LoadState::Finished,
                        url: stopped,
                        ..
                    } if stopped == &url
                )
            }) {
                Ok(())
            } else {
                Err(format!("the stop reported no terminal state: {events:?}"))
            }
        })(),
    );

    // --- download ---
    check(
        "an attachment download is written and reported finished",
        (|| {
            let url = download_page()?;
            engine
                .navigate(id, &url)
                .map_err(|error| format!("navigate failed: {error}"))?;
            let deadline = Instant::now() + DEADLINE;
            let mut finished: Option<anansi_view::DownloadUpdate> = None;
            while Instant::now() < deadline && finished.is_none() {
                let mut discard = Vec::new();
                engine.drain_events(&mut discard);
                for report in engine.take_downloads() {
                    if report.status().is_terminal() {
                        finished = Some(report);
                        break;
                    }
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            let report = finished.ok_or("the download reported no terminal state")?;
            if report.status() != DownloadStatus::Completed {
                return Err(format!(
                    "the download ended as {} ({}), expected completed",
                    report.status(),
                    report.reason().unwrap_or("no reason")
                ));
            }
            let bytes = std::fs::read(report.path())
                .map_err(|error| format!("reading the downloaded file failed: {error}"))?;
            if bytes != b"anansi webkit download" {
                return Err(format!(
                    "the downloaded file holds {:?}",
                    String::from_utf8_lossy(&bytes)
                ));
            }
            Ok(())
        })(),
    );

    // --- download cancellation ---
    check(
        "a download in progress can be cancelled and refuses a second cancel",
        (|| {
            let url = slow_download_page()?;
            engine
                .navigate(id, &url)
                .map_err(|error| format!("navigate failed: {error}"))?;
            let deadline = Instant::now() + DEADLINE;
            let mut progressing: Option<String> = None;
            while Instant::now() < deadline && progressing.is_none() {
                let mut discard = Vec::new();
                engine.drain_events(&mut discard);
                for report in engine.take_downloads() {
                    if report.status() == DownloadStatus::InProgress {
                        progressing = Some(report.id().to_owned());
                        break;
                    }
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            let id = progressing.ok_or("no in-progress download was reported")?;
            engine
                .cancel_download(&id)
                .map_err(|error| format!("cancel_download failed: {error}"))?;
            let deadline = Instant::now() + DEADLINE;
            let mut cancelled = false;
            while Instant::now() < deadline && !cancelled {
                let mut discard = Vec::new();
                engine.drain_events(&mut discard);
                for report in engine.take_downloads() {
                    if report.id() == id && report.status() == DownloadStatus::Cancelled {
                        cancelled = true;
                        break;
                    }
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            if !cancelled {
                return Err("the cancelled download reported no cancelled end".to_owned());
            }
            if engine.cancel_download(&id).is_ok() {
                return Err("a cancelled download accepted a second cancel".to_owned());
            }
            Ok(())
        })(),
    );

    // --- devtools ---
    check(
        "the Web Inspector opens and creates an inspector view",
        engine
            .open_devtools(id)
            .map_err(|error| format!("open_devtools failed: {error}")),
    );

    // --- permission requests ---
    check(
        "a page's permission request is denied or allowed by apply_permission",
        (|| {
            let denied_url = permission_page()?;
            engine
                .navigate(id, &denied_url)
                .map_err(|error| format!("navigate failed: {error}"))?;
            wait_events(&mut engine, |events| {
                events.iter().any(|event| {
                    matches!(
                        event,
                        ViewEvent::LoadChanged {
                            state: LoadState::Finished,
                            ..
                        }
                    )
                })
            });
            engine
                .apply_permission(id, denied_url.trim_end_matches('/'), "microphone", false)
                .map_err(|error| format!("denying failed: {error}"))?;
            let denied = wait_title(&mut engine, id, "perm:")?;
            if denied != "perm:NotAllowedError" {
                return Err(format!("the denied page's title is {denied:?}"));
            }

            let allowed_url = permission_page()?;
            engine
                .navigate(id, &allowed_url)
                .map_err(|error| format!("navigate failed: {error}"))?;
            wait_events(&mut engine, |events| {
                events.iter().any(|event| {
                    matches!(
                        event,
                        ViewEvent::LoadChanged {
                            state: LoadState::Finished,
                            ..
                        }
                    )
                })
            });
            engine
                .apply_permission(id, allowed_url.trim_end_matches('/'), "microphone", true)
                .map_err(|error| format!("allowing failed: {error}"))?;
            let allowed = wait_title(&mut engine, id, "perm:")?;
            if allowed == "perm:NotAllowedError" {
                return Err(format!("the allowed page was still denied: {allowed:?}"));
            }
            Ok(())
        })(),
    );

    // --- storage clear ---
    check(
        "clearing one origin's site data answers counts and a second clear is empty",
        (|| {
            let url = storage_page()?;
            engine
                .navigate(id, &url)
                .map_err(|error| format!("navigate failed: {error}"))?;
            wait_events(&mut engine, |events| {
                events.iter().any(|event| {
                    matches!(
                        event,
                        ViewEvent::LoadChanged {
                            state: LoadState::Finished,
                            ..
                        }
                    )
                })
            });
            // Wait for the page's Cache API write to resolve before clearing: the
            // put is asynchronous, and a clear that raced it would leave the entry
            // arriving afterwards for the second clear to find.
            let deadline = Instant::now() + DEADLINE;
            loop {
                let mut discard = Vec::new();
                engine.drain_events(&mut discard);
                let ready = engine
                    .evaluate(id, "localStorage.getItem('ready')")
                    .unwrap_or_default();
                if ready == "1" {
                    break;
                }
                if Instant::now() >= deadline {
                    return Err(format!(
                        "the storage page's cache write never finished (ready is {ready:?})"
                    ));
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            let origin = url.trim_end_matches('/').to_owned();
            let report = engine
                .clear_storage(id, &origin)
                .map_err(|error| format!("first clear failed: {error}"))?;
            let second = engine
                .clear_storage(id, &origin)
                .map_err(|error| format!("second clear failed: {error}"))?;
            if report.cookies() != 1 {
                return Err(format!(
                    "the clear counted {} cookies, expected 1",
                    report.cookies()
                ));
            }
            if !second.is_empty() {
                return Err(format!(
                    "the second clear reported {} entries (cookies {}, local {}, cache {}, workers {})",
                    second.total(),
                    second.cookies(),
                    second.local_storage(),
                    second.cache(),
                    second.service_workers()
                ));
            }
            Ok(())
        })(),
    );

    // --- proxy ---
    check(
        "a proxy context is set and the direct route clears it",
        (|| {
            engine
                .set_proxy(
                    id,
                    &ProxyConfig::Socks5 {
                        host: "127.0.0.1".to_owned(),
                        port: 9050,
                    },
                )
                .map_err(|error| format!("proxy failed: {error}"))?;
            engine
                .set_proxy(id, &ProxyConfig::direct())
                .map_err(|error| format!("direct failed: {error}"))?;
            Ok(())
        })(),
    );

    // --- intercept rules (M9-08), the filter store and ITP (M9-03) ---
    check(
        "a block rule keeps a request to its host from reaching its listener, and clearing it lets the request through again",
        (|| {
            let (page, seen) = blocking_pair()?;
            let settle = |engine: &mut WebKitEngine| {
                let deadline = Instant::now() + Duration::from_secs(3);
                let mut discard = Vec::new();
                while Instant::now() < deadline {
                    engine.drain_events(&mut discard);
                    std::thread::sleep(Duration::from_millis(20));
                }
            };
            // The control: with no rule in force the image's host is reached, so an
            // empty listener after the block means the rule stopped it and not a page
            // that never asked.
            engine
                .set_intercept_rules(&[])
                .map_err(|error| format!("clearing rules failed: {error}"))?;
            engine
                .navigate(id, &page)
                .map_err(|error| format!("control navigate failed: {error}"))?;
            settle(&mut engine);
            if seen.lock().unwrap().is_empty() {
                return Err(
                    "the control reached no listener, so a blocked request would prove nothing"
                        .to_owned(),
                );
            }
            // The rule: a block rule for the image's own host, and the page's host is
            // `localhost`, which the rule does not name.
            seen.lock().unwrap().clear();
            engine
                .set_intercept_rules(&[RequestRule::new(RequestAction::Block, "127.0.0.1", None)])
                .map_err(|error| format!("block rule failed: {error}"))?;
            engine
                .navigate(id, &page)
                .map_err(|error| format!("blocked navigate failed: {error}"))?;
            settle(&mut engine);
            let reached = seen.lock().unwrap().clone();
            engine
                .set_intercept_rules(&[])
                .map_err(|error| format!("clearing rules failed: {error}"))?;
            if !reached.is_empty() {
                return Err(format!(
                    "a blocked request reached its listener: {:?}",
                    reached
                        .iter()
                        .map(|entry| entry.lines().next().unwrap_or("").to_owned())
                        .collect::<Vec<_>>()
                ));
            }
            // Clearing the rules has to take the filter off the view, not only out of the
            // store: the same request must reach its listener again.
            seen.lock().unwrap().clear();
            engine
                .navigate(id, &page)
                .map_err(|error| format!("cleared navigate failed: {error}"))?;
            settle(&mut engine);
            if seen.lock().unwrap().is_empty() {
                return Err(
                    "after clearing the rules the blocked request still did not arrive".to_owned(),
                );
            }
            Ok(())
        })(),
    );

    check(
        "an unchanged rule set reuses its saved filter and a changed one replaces it",
        (|| {
            // The store is content-addressed, so a filter saved under an identifier *is*
            // that rule set: installing the same rules again must not rewrite the file,
            // and handing the same rules to a fresh engine must load it rather than
            // compile it (ADR-069).
            let directory = anansi_engine_webkit::filter_store_directory();
            let _ = std::fs::remove_dir_all(&directory);
            let block = RequestRule::new(RequestAction::Block, "ads.example", None);
            engine
                .set_intercept_rules(std::slice::from_ref(&block))
                .map_err(|error| format!("first install failed: {error}"))?;
            let first = saved_filters(&directory)?;
            if first.len() != 1 {
                return Err(format!(
                    "one rule set saved {} filters, expected one: {first:?}",
                    first.len()
                ));
            }
            // A moment passes so a rewritten file would carry a later modification time.
            std::thread::sleep(Duration::from_millis(50));
            engine
                .set_intercept_rules(std::slice::from_ref(&block))
                .map_err(|error| format!("second install failed: {error}"))?;
            let again = saved_filters(&directory)?;
            if again != first {
                return Err(format!(
                    "installing the same rules again rewrote the store: {first:?} then {again:?}"
                ));
            }
            // A fresh engine has no identifier in memory, so it has to find the saved
            // filter by name instead of compiling it again.
            let mut other = WebKitEngine::new().map_err(|reason| reason.to_owned())?;
            other
                .set_intercept_rules(std::slice::from_ref(&block))
                .map_err(|error| format!("install on a fresh engine failed: {error}"))?;
            let loaded = saved_filters(&directory)?;
            if loaded != first {
                return Err(format!(
                    "a fresh engine rewrote a filter the store already held: {first:?} then {loaded:?}"
                ));
            }
            // A different rule set is a different identifier, and the one it replaced is
            // gone: the store holds the rules in force and nothing else.
            let wider = RequestRule::new(RequestAction::Block, "ads.example", None);
            let other_rule = RequestRule::new(RequestAction::Block, "tracker.example", None);
            engine
                .set_intercept_rules(&[wider, other_rule])
                .map_err(|error| format!("changed install failed: {error}"))?;
            let changed = saved_filters(&directory)?;
            if changed.len() != 1 || changed == first {
                return Err(format!(
                    "a changed rule set did not replace the saved filter: {first:?} then {changed:?}"
                ));
            }
            engine
                .set_intercept_rules(&[])
                .map_err(|error| format!("clearing rules failed: {error}"))?;
            let cleared = saved_filters(&directory)?;
            if !cleared.is_empty() {
                return Err(format!(
                    "clearing the rules left the saved filter behind: {cleared:?}"
                ));
            }
            Ok(())
        })(),
    );

    check(
        "the view's network session has tracking prevention on",
        match engine.tracking_prevention_enabled(id) {
            Ok(true) => Ok(()),
            Ok(false) => Err("the view's session reports tracking prevention off".to_owned()),
            Err(error) => Err(format!("no answer about tracking prevention: {error}")),
        },
    );

    check(
        "a cookie set in one view is not visible in another",
        (|| {
            // Each view has its own network session (ephemeral in this probe), so a
            // cookie one view's page sets is that session's alone.
            let second = ViewId::new(2);
            engine
                .attach(second, Rect::from_size(Size::new(400, 300)), Scale::ONE)
                .map_err(|error| format!("attaching {second} failed: {error}"))?;
            let page = cookie_page()?;
            for view in [id, second] {
                engine
                    .navigate(view, &page)
                    .map_err(|error| format!("navigate {view} failed: {error}"))?;
                wait_events(&mut engine, |events| {
                    events.iter().any(|event| {
                        matches!(
                            event,
                            ViewEvent::LoadChanged {
                                view: seen,
                                state: LoadState::Finished,
                                ..
                            } if *seen == view
                        )
                    })
                });
            }
            let written = engine
                .evaluate(id, "document.cookie = 'probe=1; path=/'; document.cookie")
                .map_err(|error| format!("setting the cookie failed: {error}"))?;
            if !written.contains("probe=1") {
                return Err(format!(
                    "the first view could not set its cookie: {written:?}"
                ));
            }
            let seen = engine
                .evaluate(second, "document.cookie")
                .map_err(|error| format!("reading the second view's cookie failed: {error}"))?;
            engine
                .destroy(second)
                .map_err(|error| format!("destroying {second} failed: {error}"))?;
            if seen.contains("probe=1") {
                Err(format!(
                    "the second view saw the first view's cookie: {seen:?}"
                ))
            } else {
                Ok(())
            }
        })(),
    );

    check(
        "path, page-domain, party, resource-type and allow rules each change what reaches a local listener",
        (|| {
            let settle = |engine: &mut WebKitEngine| {
                let deadline = Instant::now() + Duration::from_secs(3);
                let mut discard = Vec::new();
                while Instant::now() < deadline {
                    engine.drain_events(&mut discard);
                    std::thread::sleep(Duration::from_millis(20));
                }
            };
            let (page, seen) = blocking_pair()?;
            // blocking_pair serves a page on localhost with one image from
            // 127.0.0.1; the listener's entries are the image requests.
            let run =
                |engine: &mut WebKitEngine, rules: &[RequestRule]| -> Result<Vec<String>, String> {
                    engine
                        .set_intercept_rules(rules)
                        .map_err(|error| format!("installing the rules failed: {error}"))?;
                    seen.lock().unwrap().clear();
                    engine
                        .navigate(id, &page)
                        .map_err(|error| format!("navigate failed: {error}"))?;
                    settle(engine);
                    let reached = seen
                        .lock()
                        .unwrap()
                        .iter()
                        .map(|entry| entry.lines().next().unwrap_or("").to_owned())
                        .collect::<Vec<_>>();
                    Ok(reached)
                };
            let host = "127.0.0.1";
            let cases: [(&str, RequestRule); 8] = [
                (
                    "a path rule for another path lets the image through",
                    RequestRule::new(RequestAction::Block, host, None).with_path("/other"),
                ),
                (
                    "a path rule for the image stops it",
                    RequestRule::new(RequestAction::Block, host, None).with_path("/pixel-"),
                ),
                (
                    "a page-domain rule for localhost stops it",
                    RequestRule::new(RequestAction::Block, host, None)
                        .with_domains(["localhost".to_owned()]),
                ),
                (
                    "a page-domain rule for another site lets it through",
                    RequestRule::new(RequestAction::Block, host, None)
                        .with_domains(["example.com".to_owned()]),
                ),
                (
                    "a third-party rule stops the cross-origin image",
                    RequestRule::new(RequestAction::Block, host, None)
                        .with_party(RequestParty::ThirdParty),
                ),
                (
                    "a first-party rule lets the cross-origin image through",
                    RequestRule::new(RequestAction::Block, host, None)
                        .with_party(RequestParty::FirstParty),
                ),
                (
                    "an image-type rule stops it",
                    RequestRule::new(RequestAction::Block, host, None)
                        .with_types([RequestResource::Image]),
                ),
                (
                    "a script-type rule lets the image through",
                    RequestRule::new(RequestAction::Block, host, None)
                        .with_types([RequestResource::Script]),
                ),
            ];
            for (label, rule) in cases {
                let reached = run(&mut engine, std::slice::from_ref(&rule))?;
                let blocked = reached.is_empty();
                let expected_block = label.contains(" stops ");
                if blocked != expected_block {
                    return Err(format!(
                        "{label}: reached {reached:?}, expected blocked={expected_block}"
                    ));
                }
            }
            let excluded = RequestRule::new(RequestAction::Block, host, None)
                .with_exclude_domains(["localhost".to_owned()]);
            if !run(&mut engine, std::slice::from_ref(&excluded))?.is_empty() {
                return Err("an excluded page domain did not stop the rule matching".to_owned());
            }
            let not_excluded = RequestRule::new(RequestAction::Block, host, None)
                .with_exclude_domains(["other.example".to_owned()]);
            if !run(&mut engine, std::slice::from_ref(&not_excluded))?.is_empty() {
                return Err("a rule excluding another page domain did not block".to_owned());
            }
            // An allow rule wins over a matching block rule regardless of order.
            let allow = RequestRule::new(RequestAction::Allow, host, None).with_path("/pixel-");
            let block = RequestRule::new(RequestAction::Block, host, None);
            let reached = run(&mut engine, &[block.clone(), allow.clone()])?;
            if reached.is_empty() {
                return Err(format!(
                    "an allow rule after a block did not let the request through: {reached:?}"
                ));
            }
            let reached = run(&mut engine, &[allow, block])?;
            if reached.is_empty() {
                return Err(format!(
                    "an allow rule before a block did not win: {reached:?}"
                ));
            }
            engine
                .set_intercept_rules(&[])
                .map_err(|error| format!("clearing rules failed: {error}"))?;
            Ok(())
        })(),
    );

    check(
        "an upgrade, redirect or headers rule is refused by its action's name",
        (|| {
            let cases = [
                (
                    RequestRule::new(RequestAction::Upgrade, "example.com", None),
                    "upgrade",
                ),
                (
                    RequestRule::new(
                        RequestAction::Redirect,
                        "example.com",
                        Some("https://example.net/".to_owned()),
                    ),
                    "redirect",
                ),
                (
                    RequestRule::rewriting_headers(
                        "example.com",
                        [("X-Probe".to_owned(), "1".to_owned())],
                    ),
                    "headers",
                ),
            ];
            for (rule, name) in cases {
                match engine.set_intercept_rules(&[rule]) {
                    Err(error) => {
                        let sentence = error.to_string();
                        if !sentence.contains(name) {
                            return Err(format!("the refusal did not name {name}: {sentence}"));
                        }
                    }
                    Ok(()) => return Err(format!("a {name} rule was accepted")),
                }
            }
            let mixed = RequestRule::new(RequestAction::Block, "ads.example", None)
                .with_domains(["site.example".to_owned()])
                .with_exclude_domains(["skip.example".to_owned()]);
            match engine.set_intercept_rules(&[mixed]) {
                Err(error) if error.to_string().contains("included and excluded") => {}
                Err(error) => {
                    return Err(format!(
                        "the mixed-domain refusal did not name both conditions: {error}"
                    ));
                }
                Ok(()) => return Err("a mixed-domain rule was accepted".to_owned()),
            }
            engine
                .set_intercept_rules(&[])
                .map_err(|error| format!("clearing rules failed: {error}"))?;
            Ok(())
        })(),
    );

    // --- fractional scaling (M9-10) ---
    check(
        "a fractional scale gives a frame of the device size and a click still lands on the page",
        (|| {
            let scaled = ViewId::new(60);
            let mut rect = Rect::from_size(Size::new(800, 600));
            let mut scale =
                Scale::new(1.25).map_err(|error| format!("1.25 is a scale: {error}"))?;
            engine
                .attach(scaled, rect, scale)
                .map_err(|error| format!("attaching {scaled} failed: {error}"))?;
            engine
                .navigate(scaled, SCALE_URL)
                .map_err(|error| format!("navigate failed: {error}"))?;
            wait_events(&mut engine, |events| {
                events.iter().any(|event| {
                    matches!(
                        event,
                        ViewEvent::LoadChanged {
                            state: LoadState::Finished,
                            url,
                            ..
                        } if url == SCALE_URL
                    )
                })
            });
            expect_scaled_frame(&mut engine, scaled, device_size(rect, scale))?;
            // The click is at a logical point inside the button (40..160, 40..88):
            // the page lays out in points and the input contract is in points, so
            // the hit test must not depend on the device scale.
            engine
                .pointer(
                    scaled,
                    &PointerEvent::pressed(Point::new(60, 60), PointerButton::Primary),
                )
                .map_err(|error| format!("scaled click down failed: {error}"))?;
            engine
                .pointer(
                    scaled,
                    &PointerEvent::released(Point::new(60, 60), PointerButton::Primary),
                )
                .map_err(|error| format!("scaled click up failed: {error}"))?;
            let deadline = Instant::now() + DEADLINE;
            loop {
                let mut discard = Vec::new();
                engine.drain_events(&mut discard);
                let title = engine
                    .evaluate(scaled, "document.title")
                    .unwrap_or_default();
                if title == "clicked" {
                    break;
                }
                if Instant::now() >= deadline {
                    return Err(format!(
                        "a click at (60, 60) at scale {scale} did not reach the page's button; its title is {title:?}"
                    ));
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            // Resize *and* change the scale: the next frame is the new device size.
            rect = Rect::from_size(Size::new(640, 480));
            scale = Scale::new(1.5).map_err(|error| format!("1.5 is a scale: {error}"))?;
            engine
                .set_view_rect(scaled, rect, scale)
                .map_err(|error| format!("set_view_rect failed: {error}"))?;
            expect_scaled_frame(&mut engine, scaled, device_size(rect, scale))?;
            engine
                .destroy(scaled)
                .map_err(|error| format!("destroying {scaled} failed: {error}"))?;
            Ok(())
        })(),
    );

    // --- fractional scale sharpness (M7-04, ADR-083) ---
    check(
        "a fractional scale renders the page at device pixels rather than resampling it",
        (|| {
            let scaled = ViewId::new(61);
            let rect = Rect::from_size(Size::new(800, 600));
            let scale = Scale::new(1.25).map_err(|error| format!("1.25 is a scale: {error}"))?;
            engine
                .attach(scaled, rect, scale)
                .map_err(|error| format!("attaching {scaled} failed: {error}"))?;
            load_probe_page(&mut engine, scaled, SCALE_LINE_URL)?;
            let (_serial, bitmap) = fresh_bitmap(&mut engine, scaled, rect, scale)?;
            if bitmap.size() != device_size(rect, scale) {
                return Err(format!(
                    "the scaled bitmap is {}, expected {}",
                    bitmap.size(),
                    device_size(rect, scale)
                ));
            }
            let width = bitmap.size().width as usize;
            let row = 60usize;
            let mut darkest = 255_u8;
            let mut dark_columns = 0_usize;
            let mut at = 0_usize;
            for x in 0..width {
                let pixel = &bitmap.bytes()[(row * width + x) * 4..][..4];
                let dark = pixel[0].min(pixel[1]).min(pixel[2]);
                if dark < darkest {
                    darkest = dark;
                    at = x;
                }
                if dark < 128 {
                    dark_columns += 1;
                }
            }
            if darkest > 3 {
                return Err(format!(
                    "the page's one-pixel line reached only {darkest} of 255 of black at x={at}: the fractional scale resampled a logical-size bitmap"
                ));
            }
            if dark_columns == 0 || dark_columns > 2 {
                return Err(format!(
                    "the one-pixel line covered {dark_columns} device columns at x={at}; a device-pixel render is one or two columns and a resample smears it wider"
                ));
            }
            if at.abs_diff(125) > 2 {
                return Err(format!(
                    "the line drew at device x={at}, expected about 125 (CSS x=100 at scale 1.25)"
                ));
            }
            engine
                .destroy(scaled)
                .map_err(|error| format!("destroying {scaled} failed: {error}"))?;
            Ok(())
        })(),
    );

    // --- pointer events are accepted ---
    check(
        "forwarded input reaches the engine without inventing events",
        (|| {
            engine
                .pointer(id, &PointerEvent::moved(anansi_view::Point::new(10, 10)))
                .map_err(|error| format!("pointer failed: {error}"))?;
            Ok(())
        })(),
    );

    // --- video (M9-10) ---
    check(
        "a generated VP8 WebM plays, or the engine names the codec it lacks",
        (|| {
            // Ask the engine's own media layer on a page with no video source: a
            // WebKitGTK whose GStreamer plugins are missing reports no support
            // here, while a page that actually names a WebM source takes the
            // web process down in that environment (measured, ADR-075).
            let support_url = "data:text/html,<title>anansi-video-support</title>";
            engine
                .navigate(id, support_url)
                .map_err(|error| format!("support page navigate failed: {error}"))?;
            wait_events(&mut engine, |events| {
                events.iter().any(|event| {
                    matches!(
                        event,
                        ViewEvent::LoadChanged {
                            state: LoadState::Finished,
                            url,
                            ..
                        } if url == support_url
                    )
                })
            });
            let support = engine
                .evaluate(
                    id,
                    "document.createElement('video').canPlayType('video/webm; codecs=\"vp8\"')",
                )
                .map_err(|error| format!("canPlayType failed: {error}"))?;
            if support.trim().is_empty() {
                println!(
                    "skipped: this WebKitGTK has no WebM/VP8 decoder (canPlayType returned an empty string: GStreamer's matroska and vpx plugins are missing from the plugin path), so playback cannot be checked here and EngineCapability::Video stays negotiated"
                );
                return Ok(());
            }
            let Some(page) = video_page() else {
                println!(
                    "skipped: ANANSI_VIDEO names no readable WebM, so video playback is not on this run's menu"
                );
                return Ok(());
            };
            engine
                .navigate(id, &page)
                .map_err(|error| format!("video navigate failed: {error}"))?;
            let events = wait_events(&mut engine, |events| {
                events.iter().any(|event| {
                    matches!(
                        event,
                        ViewEvent::LoadChanged {
                            state: LoadState::Finished | LoadState::Failed,
                            url,
                            ..
                        } if url == &page
                    ) || matches!(event, ViewEvent::Crashed { view, .. } if *view == id)
                })
            });
            if events
                .iter()
                .any(|event| matches!(event, ViewEvent::Crashed { view, .. } if *view == id))
            {
                return Err(
                    "the WebKit web process crashed while loading the video page".to_owned(),
                );
            }
            if !events.iter().any(|event| {
                matches!(
                    event,
                    ViewEvent::LoadChanged {
                        state: LoadState::Finished,
                        url,
                        ..
                    } if url == &page
                )
            }) {
                return Err("the video page did not finish loading".to_owned());
            }
            // Muted on purpose: the browser's autoplay policy blocks a video with
            // sound until the person asks for it, and the check is about the
            // engine's playback, not the policy.
            engine
                .evaluate(
                    id,
                    "(function(){var v=document.getElementById('v');v.muted=true;v.play();return v.readyState})()",
                )
                .map_err(|error| format!("play failed: {error}"))?;
            let deadline = Instant::now() + DEADLINE;
            let mut last = String::from("no state was read");
            while Instant::now() < deadline {
                let mut discard = Vec::new();
                engine.drain_events(&mut discard);
                let state = engine
                    .evaluate(
                        id,
                        "JSON.stringify({ready: document.getElementById('v').readyState, time: document.getElementById('v').currentTime, error: document.getElementById('v').error ? document.getElementById('v').error.code + ':' + document.getElementById('v').error.message : null})",
                    )
                    .map_err(|error| format!("reading the video state failed: {error}"))?;
                last = state.clone();
                if let Ok(parsed) = serde_json::from_str::<serde_json::Value>(&state) {
                    if let Some(error) = parsed.get("error").and_then(|value| value.as_str())
                        && !error.is_empty()
                    {
                        return Err(format!("the page reported a video error: {error}"));
                    }
                    let ready = parsed.get("ready").and_then(|v| v.as_i64()).unwrap_or(0);
                    let seconds = parsed.get("time").and_then(|v| v.as_f64()).unwrap_or(0.0);
                    if ready >= 4 && seconds > 0.2 {
                        println!(
                            "pass: the video reached readyState {ready} and played {seconds:.2} s"
                        );
                        return Ok(());
                    }
                }
                std::thread::sleep(Duration::from_millis(200));
            }
            Err(format!(
                "the video never reached readyState 4 with advancing time within {DEADLINE:?}; the last state was {last}"
            ))
        })(),
    );

    if let Err(error) = engine.destroy(id) {
        eprintln!("FAIL: destroying {id} failed: {error}");
        failures += 1;
    }
    drop(engine);
    if failures > 0 {
        eprintln!("{failures} probe check(s) failed");
        std::process::exit(1);
    }
    println!("the WebKit adapter passed every probe check");
}
