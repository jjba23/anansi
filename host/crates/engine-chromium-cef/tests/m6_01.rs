// anansi-engine-chromium-cef -- the M6-01 capability checks, against real Chromium.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Two rows of Section 3.6, proven by a real browser:
//!
//! - a view's own proxy context reaches the network through the proxy, not
//!   around it: the SOCKS5 server in this test is the only server the page can
//!   reach, and it answers with a page no other route could produce;
//! - a block rule stops a request before it leaves the view: the subresource
//!   the page asks for is counted by a real listener, and after the rule is
//!   installed the count does not move.
//!
//! A `harness = false` binary because CEF owns the thread that called
//! [`bootstrap`] and libtest runs its cases on threads it spawns.
//!
//! Run directly without `ANANSI_CEF`, this binary prints the named skip and
//! exits successfully, as README.org, Section 9 asks.  `maak conformance-chromium`
//! runs it only when a distribution is named.

use std::io::{self, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::thread;
use std::time::{Duration, Instant};

use anansi_engine_chromium_cef::{ChromiumEngine, bootstrap};
use anansi_view::{
    Engine, EngineCapability, LoadState, ProxyConfig, Rect, RequestAction, RequestRule, Scale,
    Size, ViewEvent, ViewId,
};

/// How long a load or a proxied page gets to answer.
const DEADLINE: Duration = Duration::from_secs(30);

/// The point the view is presented at.
const RECT: Rect = Rect::from_size(Size::new(320, 240));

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
    if !engine.capabilities().supports(EngineCapability::Proxy) {
        eprintln!("FAIL: the Chromium engine does not claim the proxy capability");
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
    if failed > 0 {
        eprintln!("{failed} M6-01 check(s) did not pass");
        std::process::exit(1);
    }
    println!("the Chromium M6-01 proxy and blocklist checks passed");
}
