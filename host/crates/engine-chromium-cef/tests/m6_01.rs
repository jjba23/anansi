// anansi-engine-chromium-cef -- the M6-01 capability checks, against real Chromium.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Five rows of the engine capability matrix, proven by a real browser:
//!
//! - a view's own proxy context reaches the network through the proxy, not
//!   around it: the SOCKS5 server in this test is the only server the page can
//!   reach, and it answers with a page no other route could produce;
//! - a block rule stops a request before it leaves the view: the subresource
//!   the page asks for is counted by a real listener, and after the rule is
//!   installed the count does not move; path, page-domain, party, resource-type
//!   and allow matchers each change what that listener receives;
//! - a download writes the page's bytes into the directory the browser chose,
//!   with a safe name, and a second download of the same name does not overwrite
//!   the first; a slow download is cancelled while it is still running and says
//!   so;
//! - a loaded page prints to a PDF that starts with `%PDF-`, and the painted
//!   frame saves as a 24-bit BMP with the view's size and more than one colour;
//! - a headers rule sets its pair on the navigation request, and a header the
//!   page set itself is replaced once rather than sent twice.
//!
//! A `harness = false` binary because CEF owns the thread that called
//! [`bootstrap`] and libtest runs its cases on threads it spawns.
//!
//! Run directly without `ANANSI_CEF`, this binary prints the named skip and
//! exits successfully, as README.md, the testing and CI chapter asks.  `maak conformance-chromium`
//! runs it only when a distribution is named.

use std::fs;
use std::io::{self, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::Path;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::thread;
use std::time::{Duration, Instant};

use anansi_engine_chromium_cef::{ChromiumEngine, bootstrap};
use anansi_view::{
    DownloadStatus, DownloadUpdate, Engine, EngineCapability, LoadState, ProxyConfig, Rect,
    RequestAction, RequestParty, RequestResource, RequestRule, Scale, Size, ViewEvent, ViewId,
};

/// How long a load or a proxied page gets to answer.
const DEADLINE: Duration = Duration::from_secs(30);

/// The point the view is presented at.
const RECT: Rect = Rect::from_size(Size::new(320, 240));

/// A temporary directory that removes itself when the check ends.
struct TempRoot {
    path: std::path::PathBuf,
}

impl TempRoot {
    fn new(label: &str) -> io::Result<Self> {
        let path =
            std::env::temp_dir().join(format!("anansi-m6-01-{label}-{}", std::process::id()));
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

/// Attach a view and wait for the load of `url` to end.
fn load(engine: &mut ChromiumEngine, view: ViewId, url: &str) -> Result<Vec<ViewEvent>, String> {
    engine
        .attach(view, RECT, Scale::ONE)
        .map_err(|error| format!("attaching {view} failed: {error}"))?;
    engine
        .navigate(view, url)
        .map_err(|error| format!("navigating {view} to {url} failed: {error}"))?;
    let deadline = Instant::now() + DEADLINE;
    let mut events = Vec::new();
    loop {
        engine.drain_events(&mut events);
        let ended = events.iter().any(|event| {
            matches!(
                event,
                ViewEvent::LoadChanged {
                    view: reported,
                    state: LoadState::Finished | LoadState::Failed,
                    url: reported_url,
                    ..
                } if *reported == view && reported_url == url
            )
        });
        if ended || Instant::now() >= deadline {
            break;
        }
        thread::sleep(Duration::from_millis(10));
    }
    if !ended(&events, view, url) {
        return Err(format!(
            "the load of {url} did not end within {DEADLINE:?}: {events:?}"
        ));
    }
    Ok(events)
}

/// Whether `events` hold the terminal state of `url` in `view`.
fn ended(events: &[ViewEvent], view: ViewId, url: &str) -> bool {
    events.iter().any(|event| {
        matches!(
            event,
            ViewEvent::LoadChanged {
                view: reported,
                state: LoadState::Finished | LoadState::Failed,
                url: reported_url,
                ..
            } if *reported == view && reported_url == url
        )
    })
}

/// One SOCKS5 server that answers every CONNECT with an HTTP page.
///
/// It speaks only what Chromium sends for an `http://` navigation: a
/// no-authentication greeting, an IPv4/domain CONNECT, and a success reply.
/// Nothing resolves or connects: the proxy is the origin, so a page that
/// arrives through it cannot have arrived any other way.
fn socks5_origin() -> io::Result<(u16, Arc<AtomicUsize>)> {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let port = listener.local_addr()?.port();
    let accepted = Arc::new(AtomicUsize::new(0));
    let count = Arc::clone(&accepted);
    thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            count.fetch_add(1, Ordering::SeqCst);
            let _ = serve_socks5(&mut stream);
        }
    });
    Ok((port, accepted))
}

/// Reply to a SOCKS5 greeting and CONNECT, then answer the HTTP request.
fn serve_socks5(stream: &mut TcpStream) -> io::Result<()> {
    stream.set_read_timeout(Some(Duration::from_secs(5)))?;
    let mut greeting = [0u8; 2];
    stream.read_exact(&mut greeting)?;
    let methods = usize::from(greeting[1]);
    let mut offered = vec![0u8; methods];
    stream.read_exact(&mut offered)?;
    stream.write_all(&[5, 0])?;

    let mut request = [0u8; 4];
    stream.read_exact(&mut request)?;
    match request[3] {
        1 => {
            let mut address = [0u8; 6];
            stream.read_exact(&mut address)?;
        }
        3 => {
            let mut length = [0u8; 1];
            stream.read_exact(&mut length)?;
            let mut address = vec![0u8; usize::from(length[0]) + 2];
            stream.read_exact(&mut address)?;
        }
        4 => {
            let mut address = [0u8; 18];
            stream.read_exact(&mut address)?;
        }
        _ => return Ok(()),
    }
    stream.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0])?;

    let mut request = [0u8; 1024];
    let _ = stream.read(&mut request);
    let body = "<title>via proxy</title><h1>proxy</h1>";
    let response = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    stream.write_all(response.as_bytes())?;
    stream.flush()
}

/// A listener that counts every connection it accepts and answers it.
fn counted_origin() -> io::Result<(u16, Arc<AtomicUsize>)> {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let port = listener.local_addr()?.port();
    let accepted = Arc::new(AtomicUsize::new(0));
    let count = Arc::clone(&accepted);
    thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            count.fetch_add(1, Ordering::SeqCst);
            let mut request = [0u8; 1024];
            let _ = stream.read(&mut request);
            let _ = stream.write_all(
                b"HTTP/1.1 200 OK\r\nContent-Type: image/gif\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            );
        }
    });
    Ok((port, accepted))
}

/// A page whose image asks the listener for a file.
fn image_page(port: u16, name: &str) -> String {
    format!(
        "data:text/html,<title>blocklist</title><p>page</p><img src='http://127.0.0.1:{port}/{name}'>"
    )
}

/// The proxy a view is given: the SOCKS5 server is the only route.
fn proxy_check(engine: &mut ChromiumEngine) -> Result<(), String> {
    let (port, accepted) = socks5_origin().map_err(|error| format!("SOCKS5 server: {error}"))?;
    let view = ViewId::new(1);
    engine
        .attach(view, RECT, Scale::ONE)
        .map_err(|error| format!("attaching {view} failed: {error}"))?;
    engine
        .set_proxy(
            view,
            &ProxyConfig::Socks5 {
                host: "127.0.0.1".to_owned(),
                port,
            },
        )
        .map_err(|error| format!("setting the proxy on {view} failed: {error}"))?;
    let url = "http://only-through-the-proxy.invalid/";
    engine
        .navigate(view, url)
        .map_err(|error| format!("navigating {view} failed: {error}"))?;
    let deadline = Instant::now() + DEADLINE;
    let mut events = Vec::new();
    loop {
        engine.drain_events(&mut events);
        if ended(&events, view, url) || Instant::now() >= deadline {
            break;
        }
        thread::sleep(Duration::from_millis(10));
    }
    let title = engine
        .evaluate(view, "document.title")
        .map_err(|error| format!("evaluating the proxied page failed: {error}"))?;
    engine
        .destroy(view)
        .map_err(|error| format!("destroying {view} failed: {error}"))?;
    if accepted.load(Ordering::SeqCst) == 0 {
        return Err("the proxy was never asked to reach the page".to_owned());
    }
    if title != "via proxy" {
        return Err(format!(
            "the page did not arrive through the proxy: its title is {title:?}"
        ));
    }
    println!("a view's proxy context reached the page through the SOCKS5 server");
    Ok(())
}

/// A subresource that the rule must stop before the listener sees it.
fn blocklist_check(engine: &mut ChromiumEngine) -> Result<(), String> {
    let (port, hits) = counted_origin().map_err(|error| format!("page listener: {error}"))?;
    engine
        .set_intercept_rules(&[])
        .map_err(|error| error.to_string())?;
    let control = ViewId::new(2);
    load(engine, control, &image_page(port, "control.gif"))?;
    let deadline = Instant::now() + Duration::from_secs(5);
    while hits.load(Ordering::SeqCst) == 0 && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(20));
    }
    let before = hits.load(Ordering::SeqCst);
    engine
        .destroy(control)
        .map_err(|error| format!("destroying {control} failed: {error}"))?;
    if before == 0 {
        return Err(
            "the page never asked the listener for its image, so the rule proved nothing"
                .to_owned(),
        );
    }

    engine
        .set_intercept_rules(&[RequestRule::new(RequestAction::Block, "127.0.0.1", None)])
        .map_err(|error| format!("installing the block rule failed: {error}"))?;
    let blocked = ViewId::new(3);
    load(engine, blocked, &image_page(port, "blocked.gif"))?;
    let wait = Instant::now() + Duration::from_secs(2);
    while Instant::now() < wait {
        thread::sleep(Duration::from_millis(20));
    }
    let after = hits.load(Ordering::SeqCst);
    engine
        .destroy(blocked)
        .map_err(|error| format!("destroying {blocked} failed: {error}"))?;
    engine
        .set_intercept_rules(&[])
        .map_err(|error| format!("clearing the block rule failed: {error}"))?;
    if after != before {
        return Err(format!(
            "a blocked request reached the listener: {before} hit(s) before the rule and {after} after it"
        ));
    }
    println!("a block rule stopped the image before the listener saw it");
    Ok(())
}

/// A page origin on `localhost` that embeds one image from `image_port` on
/// `127.0.0.1`.  Every page response asks for a fresh image path under `/ads`,
/// so a later phase cannot be served from a previous phase's cache.
fn matcher_page_origin(image_port: u16) -> io::Result<u16> {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let port = listener.local_addr()?.port();
    let loads = Arc::new(AtomicUsize::new(0));
    thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut request = [0u8; 1024];
            let _ = stream.read(&mut request);
            let load = loads.fetch_add(1, Ordering::SeqCst);
            let body = format!(
                "<title>matchers</title><p>page</p><img src='http://127.0.0.1:{image_port}/ads-{load}.gif'>"
            );
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            let _ = stream.write_all(response.as_bytes());
        }
    });
    Ok(port)
}

/// Path, page-domain, party, resource-type and allow matchers each change what
/// the image listener sees, against two local origins.
fn matcher_check(engine: &mut ChromiumEngine) -> Result<(), String> {
    engine
        .set_intercept_rules(&[])
        .map_err(|error| error.to_string())?;
    let (image_port, hits) =
        counted_origin().map_err(|error| format!("image listener: {error}"))?;
    let page_port =
        matcher_page_origin(image_port).map_err(|error| format!("page listener: {error}"))?;
    let page = format!("http://localhost:{page_port}/");
    let host = "127.0.0.1";
    let block = || RequestRule::new(RequestAction::Block, host, None);
    let cases: Vec<(&str, Vec<RequestRule>, bool)> = vec![
        (
            "a path rule for another path lets the image through",
            vec![block().with_path("/other")],
            false,
        ),
        (
            "a path rule for the image stops it",
            vec![block().with_path("/ads")],
            true,
        ),
        (
            "a page-domain rule for localhost stops it",
            vec![block().with_domains(["localhost".to_owned()])],
            true,
        ),
        (
            "a page-domain rule for another site lets it through",
            vec![block().with_domains(["other.example".to_owned()])],
            false,
        ),
        (
            "an excluded page domain lets the image through",
            vec![block().with_exclude_domains(["localhost".to_owned()])],
            false,
        ),
        (
            "a rule excluding another page domain still stops it",
            vec![block().with_exclude_domains(["other.example".to_owned()])],
            true,
        ),
        (
            "a third-party rule stops the cross-origin image",
            vec![block().with_party(RequestParty::ThirdParty)],
            true,
        ),
        (
            "a first-party rule lets the cross-origin image through",
            vec![block().with_party(RequestParty::FirstParty)],
            false,
        ),
        (
            "an image-type rule stops the image",
            vec![block().with_types([RequestResource::Image])],
            true,
        ),
        (
            "a script-type rule lets the image through",
            vec![block().with_types([RequestResource::Script])],
            false,
        ),
        (
            "an allow rule wins over a matching block",
            vec![
                block(),
                RequestRule::new(RequestAction::Allow, host, None).with_path("/ads"),
            ],
            false,
        ),
        (
            "an allow rule wins even when it comes before the block",
            vec![
                RequestRule::new(RequestAction::Allow, host, None).with_path("/ads"),
                block(),
            ],
            false,
        ),
    ];
    let mut view_number = 20_u64;
    for (label, rules, blocked) in cases {
        engine
            .set_intercept_rules(&rules)
            .map_err(|error| format!("{label}: installing rules failed: {error}"))?;
        hits.store(0, Ordering::SeqCst);
        let view = ViewId::new(view_number);
        view_number += 1;
        load(engine, view, &page)?;
        let deadline = Instant::now() + Duration::from_secs(2);
        while !blocked && hits.load(Ordering::SeqCst) == 0 && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(20));
        }
        if blocked {
            thread::sleep(Duration::from_millis(500));
        }
        let reached = hits.load(Ordering::SeqCst);
        engine
            .destroy(view)
            .map_err(|error| format!("{label}: destroying {view} failed: {error}"))?;
        if blocked && reached != 0 {
            return Err(format!("{label}: a blocked request reached the listener"));
        }
        if !blocked && reached == 0 {
            return Err(format!(
                "{label}: the request never reached the listener within 2s"
            ));
        }
    }
    engine
        .set_intercept_rules(&[])
        .map_err(|error| format!("clearing the matcher rules failed: {error}"))?;
    println!(
        "path, page-domain, party, resource-type and allow matchers changed what the listener saw"
    );
    Ok(())
}

/// One request the header listener saw: its path and its headers, lowercased.
type SeenRequest = (String, Vec<(String, String)>);

/// Every request a header listener has answered, oldest first.
type SeenRequests = Arc<Mutex<Vec<SeenRequest>>>;

/// A listener that answers a page whose script fetches one more request with its
/// own `X-Anansi` header, so the rule can be shown to replace a header the page
/// set rather than to add a second one.
fn header_origin() -> io::Result<(u16, SeenRequests)> {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let port = listener.local_addr()?.port();
    let seen: SeenRequests = Arc::new(Mutex::new(Vec::new()));
    let recorded = Arc::clone(&seen);
    thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut buffer = [0u8; 8192];
            let read = stream.read(&mut buffer).unwrap_or(0);
            if read == 0 {
                continue;
            }
            let request = String::from_utf8_lossy(&buffer[..read]).into_owned();
            let mut lines = request.lines();
            let path = lines
                .next()
                .and_then(|line| line.split_whitespace().nth(1))
                .unwrap_or("/")
                .to_owned();
            let headers: Vec<(String, String)> = lines
                .take_while(|line| !line.is_empty())
                .filter_map(|line| line.split_once(':'))
                .map(|(name, value)| (name.trim().to_ascii_lowercase(), value.trim().to_owned()))
                .collect();
            if let Ok(mut seen) = recorded.lock() {
                seen.push((path.clone(), headers));
            }
            if path == "/sub" {
                let _ = stream.write_all(
                    b"HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                );
                continue;
            }
            let body = "<title>headers</title><p>page</p><script>\
                        fetch('/sub', {headers: {'X-Anansi': 'page'}}).catch(() => {})\
                        </script>";
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            let _ = stream.write_all(response.as_bytes());
        }
    });
    Ok((port, seen))
}

/// The `x-anansi` values on one request.
fn header_values(request: &SeenRequest) -> Vec<String> {
    request
        .1
        .iter()
        .filter(|(name, _)| name == "x-anansi")
        .map(|(_, value)| value.clone())
        .collect()
}

/// Wait until the listener has answered a request for `path`, then answer every
/// request it has seen so far.
fn wait_for_path(seen: &SeenRequests, path: &str) -> Result<Vec<SeenRequest>, String> {
    let deadline = Instant::now() + DEADLINE;
    loop {
        {
            let seen = seen
                .lock()
                .map_err(|_| "the listener lock is poisoned".to_owned())?;
            if seen.iter().any(|(answered, _)| answered == path) {
                return Ok(seen.clone());
            }
        }
        if Instant::now() >= deadline {
            let seen = seen
                .lock()
                .map_err(|_| "the listener lock is poisoned".to_owned())?;
            return Err(format!(
                "the listener never answered a request for {path} within {DEADLINE:?}: {seen:?}"
            ));
        }
        thread::sleep(Duration::from_millis(20));
    }
}

/// The last request for `path`, when `wanted` says its headers are the right kind.
fn request_for<'a>(
    requests: &'a [SeenRequest],
    path: &str,
    wanted: impl Fn(&[(String, String)]) -> bool,
) -> Option<&'a SeenRequest> {
    requests
        .iter()
        .rev()
        .find(|(answered, headers)| answered == path && wanted(headers))
}

/// A headers rule sets its pair, and replaces the one the page set.
fn header_check(engine: &mut ChromiumEngine) -> Result<(), String> {
    engine
        .set_intercept_rules(&[])
        .map_err(|error| error.to_string())?;

    // The control: with no rule, the page's own header is what the listener sees.
    let (port, seen) = header_origin().map_err(|error| format!("header listener: {error}"))?;
    let page = format!("http://127.0.0.1:{port}/");
    let control = ViewId::new(9);
    load(engine, control, &page)?;
    let requests = wait_for_path(&seen, "/sub")?;
    let own = request_for(&requests, "/sub", |_| true)
        .map(header_values)
        .ok_or_else(|| format!("the control page never fetched /sub: {requests:?}"))?;
    if own != ["page"] {
        return Err(format!(
            "the page's own header did not arrive as written: {own:?}"
        ));
    }
    engine
        .destroy(control)
        .map_err(|error| format!("destroying {control} failed: {error}"))?;

    // The rule: a fresh listener, so the two phases cannot read each other's
    // requests, and the same page whose script sets the header itself.
    let (port, seen) = header_origin().map_err(|error| format!("header listener: {error}"))?;
    let page = format!("http://127.0.0.1:{port}/");
    engine
        .set_intercept_rules(&[RequestRule::rewriting_headers(
            "127.0.0.1",
            [("X-Anansi".to_owned(), "on".to_owned())],
        )])
        .map_err(|error| format!("installing the headers rule failed: {error}"))?;
    let ruled = ViewId::new(10);
    load(engine, ruled, &page)?;
    let requests = wait_for_path(&seen, "/sub")?;
    let navigation = request_for(&requests, "/", |headers| !headers.is_empty())
        .map(header_values)
        .ok_or_else(|| format!("the ruled page never navigated: {requests:?}"))?;
    if navigation != ["on"] {
        return Err(format!(
            "the headers rule did not reach the navigation request: {navigation:?}"
        ));
    }
    let fetched = request_for(&requests, "/sub", |_| true)
        .map(header_values)
        .ok_or_else(|| format!("the ruled page never fetched /sub: {requests:?}"))?;
    if fetched != ["on"] {
        return Err(format!(
            "the page's header was not replaced exactly once: {fetched:?}"
        ));
    }
    engine
        .destroy(ruled)
        .map_err(|error| format!("destroying {ruled} failed: {error}"))?;
    engine
        .set_intercept_rules(&[])
        .map_err(|error| format!("clearing the headers rule failed: {error}"))?;
    println!(
        "a headers rule set X-Anansi on the navigation and replaced the page's own value once"
    );
    Ok(())
}

/// A listener that serves one page with a cookie, local storage, a Cache
/// Storage entry and a service worker, so the test can clear a real origin and
/// not a model of one.
fn storage_origin() -> io::Result<u16> {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let port = listener.local_addr()?.port();
    thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut request = [0u8; 1024];
            let _ = stream.read(&mut request);
            let request = String::from_utf8_lossy(&request);
            let path = request.split_whitespace().nth(1).unwrap_or("/");
            if path.starts_with("/sw.js") {
                let worker = "self.addEventListener('install', () => self.skipWaiting());\nself.addEventListener('activate', event => event.waitUntil(self.clients.claim()));";
                let response = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/javascript\r\nService-Worker-Allowed: /\r\nCache-Control: no-store\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{worker}",
                    worker.len()
                );
                let _ = stream.write_all(response.as_bytes());
                continue;
            }
            let body = r#"<title>storage</title><p>site data</p><script>
localStorage.setItem('one', '1');
localStorage.setItem('two', '2');
if (window.caches) {
  caches.open('anansi-m6-01')
    .then(cache => cache.put('/entry', new Response('entry')))
    .then(() => { window.__anansiCacheReady = true; })
    .catch(error => { window.__anansiCacheError = String(error); });
} else {
  window.__anansiCacheReady = true;
}
if ('serviceWorker' in navigator) {
  navigator.serviceWorker.register('/sw.js')
    .then(() => navigator.serviceWorker.ready)
    .then(() => { window.__anansiWorkerReady = true; })
    .catch(error => { window.__anansiWorkerError = String(error); });
} else {
  window.__anansiWorkerError = 'no service worker support';
}
</script>"#;
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nSet-Cookie: anansi=m6-01; Path=/\r\nSet-Cookie: anansi2=m6-01; Path=/\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            let _ = stream.write_all(response.as_bytes());
        }
    });
    Ok(port)
}

/// Wait until a page expression answers `expected`, or fail with both.
fn wait_for(
    engine: &mut ChromiumEngine,
    view: ViewId,
    expression: &str,
    expected: &str,
) -> Result<(), String> {
    let deadline = Instant::now() + DEADLINE;
    loop {
        let answer = engine
            .evaluate(view, expression)
            .map_err(|error| format!("evaluating {expression} failed: {error}"))?;
        if answer == expected {
            return Ok(());
        }
        if Instant::now() >= deadline {
            return Err(format!(
                "{expression} answered {answer:?}, not {expected:?}, within {DEADLINE:?}"
            ));
        }
        thread::sleep(Duration::from_millis(20));
    }
}

/// Clear a real origin's cookies, local storage, Cache Storage and workers.
fn storage_check(engine: &mut ChromiumEngine) -> Result<(), String> {
    let port = storage_origin().map_err(|error| format!("storage listener: {error}"))?;
    let origin = format!("http://127.0.0.1:{port}");
    let view = ViewId::new(4);
    load(engine, view, &format!("{origin}/"))?;
    if let Err(reason) = wait_for(
        engine,
        view,
        "String(window.__anansiCacheReady === true)",
        "true",
    ) {
        let error = engine
            .evaluate(view, "String(window.__anansiCacheError || '')")
            .unwrap_or_default();
        return Err(format!("{reason}; the page reported {error:?}"));
    }
    if let Err(reason) = wait_for(
        engine,
        view,
        "String(window.__anansiWorkerReady === true)",
        "true",
    ) {
        let error = engine
            .evaluate(view, "String(window.__anansiWorkerError || '')")
            .unwrap_or_default();
        return Err(format!("{reason}; the worker reported {error:?}"));
    }

    let report = engine
        .clear_storage(view, &origin)
        .map_err(|error| format!("clearing {origin} failed: {error}"))?;
    if report.cookies() != 2 {
        return Err(format!(
            "the clear removed {} cookies, not 2: {report:?}",
            report.cookies()
        ));
    }
    if report.local_storage() != 2 {
        return Err(format!(
            "the clear removed {} local-storage keys, not 2: {report:?}",
            report.local_storage()
        ));
    }
    if report.cache() == 0 {
        return Err(format!(
            "the clear removed no Cache Storage entries: {report:?}"
        ));
    }
    if report.service_workers() != 1 {
        return Err(format!(
            "the clear removed {} service workers, not 1: {report:?}",
            report.service_workers()
        ));
    }
    let local = engine
        .evaluate(view, "String(localStorage.length)")
        .map_err(|error| format!("reading localStorage after the clear failed: {error}"))?;
    if local != "0" {
        return Err(format!(
            "the page still has {local} local-storage keys after the clear"
        ));
    }
    let cookies = engine
        .evaluate(view, "document.cookie")
        .map_err(|error| format!("reading document.cookie after the clear failed: {error}"))?;
    if !cookies.is_empty() {
        return Err(format!(
            "the page still sees cookies after the clear: {cookies:?}"
        ));
    }
    let again = engine
        .clear_storage(view, &origin)
        .map_err(|error| format!("the second clear of {origin} failed: {error}"))?;
    if !again.is_empty() {
        return Err(format!(
            "a second clear reported {} entries, but the first left nothing: {again:?}",
            again.total()
        ));
    }
    engine
        .destroy(view)
        .map_err(|error| format!("destroying {view} failed: {error}"))?;
    println!(
        "a storage clear removed {} cookies, {} local-storage keys, {} cache entries and {} workers",
        report.cookies(),
        report.local_storage(),
        report.cache(),
        report.service_workers()
    );
    Ok(())
}

/// The bytes the download listener writes, so the test can compare the file.
const DOWNLOAD_BODY: &[u8] = b"anansi m6-01 download\n";

/// A listener that answers every request with an attachment.
///
/// The suggested name is a path (`../../anansi m6-01.txt`) on purpose: a page
/// may propose one, and the browser must still write inside its own directory.
fn download_origin() -> io::Result<u16> {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let port = listener.local_addr()?.port();
    thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut request = [0u8; 2048];
            let _ = stream.read(&mut request);
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n\
                 Content-Disposition: attachment; filename=\"../../anansi m6-01.txt\"\r\n\
                 Content-Length: {}\r\nConnection: close\r\n\r\n",
                DOWNLOAD_BODY.len()
            );
            let _ = stream.write_all(response.as_bytes());
            let _ = stream.write_all(DOWNLOAD_BODY);
        }
    });
    Ok(port)
}

/// Start one download in `view` and wait for its terminal report.
fn download_once(
    engine: &mut ChromiumEngine,
    port: u16,
    view: ViewId,
) -> Result<DownloadUpdate, String> {
    // A late report from an earlier download must not be read as this one's.
    let _ = engine.take_downloads();
    engine
        .attach(view, RECT, Scale::ONE)
        .map_err(|error| format!("attaching {view} for a download failed: {error}"))?;
    let url = format!("http://127.0.0.1:{port}/file");
    engine
        .navigate(view, &url)
        .map_err(|error| format!("navigating {view} to {url} failed: {error}"))?;
    let deadline = Instant::now() + DEADLINE;
    let mut events = Vec::new();
    loop {
        // Draining the view events also pumps CEF's loop; `take_downloads` alone
        // does not, and a download that is never pumped never reports again.
        engine.drain_events(&mut events);
        for report in engine.take_downloads() {
            if report.status().is_terminal() {
                engine
                    .destroy(view)
                    .map_err(|error| format!("destroying {view} failed: {error}"))?;
                return Ok(report);
            }
        }
        if Instant::now() >= deadline {
            let _ = engine.destroy(view);
            return Err(format!(
                "the download of {url} did not end within {DEADLINE:?}; view events: {events:?}"
            ));
        }
        thread::sleep(Duration::from_millis(10));
    }
}

/// The file a completed download wrote, and the checks that it is the right file.
fn download_check(engine: &mut ChromiumEngine) -> Result<(), String> {
    let root = std::env::var_os("ANANSI_DOWNLOAD_DIR")
        .map(std::path::PathBuf::from)
        .ok_or_else(|| "the test did not set ANANSI_DOWNLOAD_DIR".to_owned())?;
    let port = download_origin().map_err(|error| format!("download listener: {error}"))?;

    let first = download_once(engine, port, ViewId::new(5))?;
    if first.status() != DownloadStatus::Completed {
        return Err(format!(
            "the download ended as {:?} with {:?}, not completed",
            first.status(),
            first.reason()
        ));
    }
    if first.path().parent() != Some(root.as_path()) {
        return Err(format!(
            "the download wrote {} outside the chosen directory {}",
            first.path().display(),
            root.display()
        ));
    }
    if Path::new(first.name()).components().count() != 1 {
        return Err(format!(
            "the page's path became a path in the name: {:?}",
            first.name()
        ));
    }
    if first.received() != DOWNLOAD_BODY.len() as u64 {
        return Err(format!(
            "the download wrote {} bytes, not {}",
            first.received(),
            DOWNLOAD_BODY.len()
        ));
    }
    let bytes = fs::read(first.path())
        .map_err(|error| format!("reading {} failed: {error}", first.path().display()))?;
    if bytes != DOWNLOAD_BODY {
        return Err(format!(
            "the file holds {:?}, not {:?}",
            String::from_utf8_lossy(&bytes),
            String::from_utf8_lossy(DOWNLOAD_BODY)
        ));
    }

    let second = download_once(engine, port, ViewId::new(6))?;
    if second.status() != DownloadStatus::Completed {
        return Err(format!(
            "the second download ended as {:?} with {:?}, not completed",
            second.status(),
            second.reason()
        ));
    }
    if second.path() == first.path() {
        return Err(format!(
            "the second download overwrote {}",
            first.path().display()
        ));
    }
    if second.path().parent() != Some(root.as_path()) {
        return Err(format!(
            "the second download wrote {} outside {}",
            second.path().display(),
            root.display()
        ));
    }
    let second_bytes = fs::read(second.path())
        .map_err(|error| format!("reading {} failed: {error}", second.path().display()))?;
    if second_bytes != DOWNLOAD_BODY {
        return Err(format!(
            "the second file holds {:?}, not the page's bytes",
            String::from_utf8_lossy(&second_bytes)
        ));
    }
    println!(
        "a download wrote {} and a second wrote {} without overwriting it",
        first.path().display(),
        second.path().display()
    );
    Ok(())
}

/// A listener whose download does not end on its own, so a cancel has time to land.
fn cancel_origin() -> io::Result<u16> {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let port = listener.local_addr()?.port();
    thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut request = [0u8; 2048];
            let _ = stream.read(&mut request);
            let response = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n\
                            Content-Disposition: attachment; filename=\"slow.txt\"\r\n\
                            Content-Length: 10000000\r\nConnection: close\r\n\r\n";
            if stream.write_all(response.as_bytes()).is_err() {
                continue;
            }
            // Slow enough that CEF reports progress and the test can ask to cancel,
            // and short enough that an uncancelled transfer still ends.
            for _ in 0..200 {
                if stream.write_all(&[b'x'; 1024]).is_err() {
                    break;
                }
                if stream.flush().is_err() {
                    break;
                }
                thread::sleep(Duration::from_millis(50));
            }
        }
    });
    Ok(port)
}

/// Start a slow download and cancel it while it is still running.
fn cancel_check(engine: &mut ChromiumEngine) -> Result<(), String> {
    let port = cancel_origin().map_err(|error| format!("cancel listener: {error}"))?;
    let view = ViewId::new(8);
    engine
        .attach(view, RECT, Scale::ONE)
        .map_err(|error| format!("attaching {view} for a cancel failed: {error}"))?;
    let url = format!("http://127.0.0.1:{port}/slow");
    engine
        .navigate(view, &url)
        .map_err(|error| format!("navigating {view} to {url} failed: {error}"))?;
    let deadline = Instant::now() + DEADLINE;
    let mut asked = false;
    let mut events = Vec::new();
    loop {
        engine.drain_events(&mut events);
        for report in engine.take_downloads() {
            if report.status() == DownloadStatus::InProgress && !asked {
                engine
                    .cancel_download(report.id())
                    .map_err(|error| format!("cancelling {} failed: {error}", report.id()))?;
                asked = true;
            }
            if report.status().is_terminal() {
                let _ = engine.destroy(view);
                if report.status() != DownloadStatus::Cancelled {
                    return Err(format!(
                        "the download ended as {:?} with {:?}, not cancelled",
                        report.status(),
                        report.reason()
                    ));
                }
                if !asked {
                    return Err("the download ended before the test could cancel it".to_owned());
                }
                println!(
                    "a running download was cancelled before it finished and reported {:?}",
                    report.status()
                );
                return Ok(());
            }
        }
        if Instant::now() >= deadline {
            let _ = engine.destroy(view);
            return Err(format!(
                "the download of {url} did not answer a cancel within {DEADLINE:?}; view events: {events:?}"
            ));
        }
        thread::sleep(Duration::from_millis(10));
    }
}

/// Print the loaded page and save its painted frame.
fn print_check(engine: &mut ChromiumEngine) -> Result<(), String> {
    let root = TempRoot::new("print").map_err(|error| format!("the print directory: {error}"))?;
    let view = ViewId::new(7);
    let url = "data:text/html,<style>body{background:white;color:black}</style>\
               <title>anansi print</title><h1>anansi</h1><p>M6-01</p>";
    load(engine, view, url)?;

    let pdf = root.path().join("page.pdf");
    let screenshot = root.path().join("frame.bmp");
    // The load event can arrive before the first OSR paint of the page's content.
    thread::sleep(Duration::from_millis(250));
    let saved = engine
        .print_pdf(view, &pdf)
        .and_then(|()| engine.save_screenshot(view, &screenshot));
    let _ = engine.destroy(view);
    saved.map_err(|error| format!("printing and saving {view} failed: {error}"))?;

    let pdf_bytes =
        fs::read(&pdf).map_err(|error| format!("reading {} failed: {error}", pdf.display()))?;
    if !pdf_bytes.starts_with(b"%PDF-") {
        return Err(format!(
            "the PDF starts with {:?}, not %PDF-",
            pdf_bytes.get(..8).unwrap_or(&pdf_bytes)
        ));
    }
    if pdf_bytes.len() < 500 {
        return Err(format!(
            "the PDF is {} bytes, too small to be a printed page",
            pdf_bytes.len()
        ));
    }

    let bmp = fs::read(&screenshot)
        .map_err(|error| format!("reading {} failed: {error}", screenshot.display()))?;
    if bmp.len() < 54 || !bmp.starts_with(b"BM") {
        return Err(format!(
            "the screenshot starts with {:?}, not a BMP file header",
            bmp.get(..2).unwrap_or(&bmp)
        ));
    }
    let width = i32::from_le_bytes(
        bmp[18..22]
            .try_into()
            .map_err(|_| "the BMP's width is not four bytes".to_owned())?,
    );
    let height = i32::from_le_bytes(
        bmp[22..26]
            .try_into()
            .map_err(|_| "the BMP's height is not four bytes".to_owned())?,
    );
    if width != i32::try_from(RECT.width()).unwrap_or(0)
        || height != i32::try_from(RECT.height()).unwrap_or(0)
    {
        return Err(format!(
            "the screenshot is {width} by {height}, not {} by {}",
            RECT.width(),
            RECT.height()
        ));
    }
    let stride = ((usize::try_from(width).unwrap_or(0) * 3) + 3) & !3;
    let expected = 54 + stride * usize::try_from(height).unwrap_or(0);
    if bmp.len() != expected {
        return Err(format!(
            "the screenshot is {} bytes, not the {expected} a {width} by {height} BMP needs",
            bmp.len()
        ));
    }
    let mut darkest = 255u8;
    let mut lightest = 0u8;
    for row in 0..usize::try_from(height).unwrap_or(0) {
        let start = 54 + row * stride;
        for byte in &bmp[start..start + usize::try_from(width).unwrap_or(0) * 3] {
            darkest = darkest.min(*byte);
            lightest = lightest.max(*byte);
        }
    }
    if darkest == lightest {
        return Err(format!(
            "the screenshot is one colour ({darkest}), not the painted page"
        ));
    }
    println!(
        "a page printed {} bytes of PDF and saved a {} by {} BMP",
        pdf_bytes.len(),
        width,
        height
    );
    Ok(())
}

/// A page that asks for geolocation and writes whether the browser prompt
/// allowed it into its title.  A denied prompt is error 1 (PERMISSION_DENIED);
/// an allowed request reaches the location service and ends with a position or
/// a non-permission error, which the title records as allowed.
fn permission_origin() -> io::Result<u16> {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let port = listener.local_addr()?.port();
    thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut request = [0u8; 2048];
            let read = stream.read(&mut request).unwrap_or(0);
            let first = String::from_utf8_lossy(&request[..read]);
            let path = first.split_whitespace().nth(1).unwrap_or("/").to_owned();
            let body = format!(
                "<!doctype html><title>permission {path}</title>\
                 <script>navigator.geolocation.getCurrentPosition(function(){{document.title='geo:granted';}},\
                 function(error){{document.title=error.code===1?'geo:denied':'geo:granted';}},\
                 {{timeout:2000,maximumAge:0}});</script>\
                 <p>asking {path}</p>"
            );
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            let _ = stream.write_all(response.as_bytes());
            let _ = stream.flush();
        }
    });
    Ok(port)
}

/// M6-01c: a real page is denied, then granted on a later visit to the same
/// origin, with the core's decision applied to the pending request each time.
fn permission_check(engine: &mut ChromiumEngine) -> Result<(), String> {
    let port = permission_origin().map_err(|error| format!("permission listener: {error}"))?;
    let origin = format!("http://127.0.0.1:{port}");
    let view = ViewId::new(9);
    engine
        .attach(view, RECT, Scale::ONE)
        .map_err(|error| format!("attaching {view} for permissions failed: {error}"))?;
    let mut events = Vec::new();
    for (path, allow, expected) in [
        ("deny", false, "geo:denied"),
        ("grant", true, "geo:granted"),
    ] {
        let url = format!("{origin}/{path}");
        engine
            .navigate(view, &url)
            .map_err(|error| format!("navigating {view} to {url} failed: {error}"))?;
        let deadline = Instant::now() + DEADLINE;
        let mut answered = false;
        let mut answered_once = false;
        loop {
            let start = events.len();
            engine.drain_events(&mut events);
            for event in &events[start..] {
                let ViewEvent::PermissionRequest {
                    view: reported,
                    origin: reported_origin,
                    kind,
                } = event
                else {
                    continue;
                };
                if *reported != view {
                    continue;
                }
                if reported_origin != &origin {
                    return Err(format!(
                        "the page requested permission for {reported_origin}, not {origin}"
                    ));
                }
                if kind != "geolocation" {
                    return Err(format!("the page requested {kind}, not geolocation"));
                }
                if answered_once {
                    return Err(format!("the {path} visit asked for permission twice"));
                }
                engine
                    .apply_permission(view, reported_origin, kind, allow)
                    .map_err(|error| format!("applying the {path} decision failed: {error}"))?;
                answered_once = true;
                answered = true;
            }
            if answered {
                match engine.evaluate(view, "document.title") {
                    Ok(title) if title == expected => break,
                    Ok(title) if title.starts_with("geo:") => {
                        let _ = engine.destroy(view);
                        return Err(format!(
                            "the {path} visit ended with {title:?}, not {expected:?}"
                        ));
                    }
                    _ => {}
                }
            }
            if Instant::now() >= deadline {
                let _ = engine.destroy(view);
                return Err(format!(
                    "the {path} visit did not finish its permission request within {DEADLINE:?} (events: {events:?})"
                ));
            }
            thread::sleep(Duration::from_millis(10));
        }
    }
    engine
        .destroy(view)
        .map_err(|error| format!("destroying {view} after permissions failed: {error}"))?;
    println!(
        "a real page's geolocation request was denied, then granted on the next visit to the same origin"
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
    let download_root = TempRoot::new("download").expect("the test's download directory");
    // SAFETY: no CEF thread exists yet, and no other thread is reading the
    // environment: the test is still before `bootstrap` and has not started a
    // listener. It sets the one variable the adapter's download handler reads.
    unsafe {
        std::env::set_var("ANANSI_DOWNLOAD_DIR", download_root.path());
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
    if !engine.capabilities().supports(EngineCapability::Proxy) {
        eprintln!("FAIL: the Chromium engine does not claim the proxy capability");
        std::process::exit(1);
    }
    if !engine.capabilities().supports(EngineCapability::Storage) {
        eprintln!("FAIL: the Chromium engine does not claim the storage capability");
        std::process::exit(1);
    }
    if !engine
        .capabilities()
        .supports(EngineCapability::Permissions)
    {
        eprintln!("FAIL: the Chromium engine does not claim the permissions capability");
        std::process::exit(1);
    }
    let mut failed = 0;
    if let Err(reason) = proxy_check(&mut engine) {
        eprintln!("FAIL: {reason}");
        failed += 1;
    }
    if let Err(reason) = blocklist_check(&mut engine) {
        eprintln!("FAIL: {reason}");
        failed += 1;
    }
    if let Err(reason) = matcher_check(&mut engine) {
        eprintln!("FAIL: {reason}");
        failed += 1;
    }
    if let Err(reason) = header_check(&mut engine) {
        eprintln!("FAIL: {reason}");
        failed += 1;
    }
    if let Err(reason) = storage_check(&mut engine) {
        eprintln!("FAIL: {reason}");
        failed += 1;
    }
    if let Err(reason) = download_check(&mut engine) {
        eprintln!("FAIL: {reason}");
        failed += 1;
    }
    if let Err(reason) = cancel_check(&mut engine) {
        eprintln!("FAIL: {reason}");
        failed += 1;
    }
    if let Err(reason) = print_check(&mut engine) {
        eprintln!("FAIL: {reason}");
        failed += 1;
    }
    if let Err(reason) = permission_check(&mut engine) {
        eprintln!("FAIL: {reason}");
        failed += 1;
    }
    if failed > 0 {
        eprintln!("{failed} M6-01 check(s) did not pass");
        std::process::exit(1);
    }
    println!(
        "the Chromium M6-01 proxy, blocklist, matcher, headers, storage, download, cancel, print, screenshot and permission checks passed"
    );
}
