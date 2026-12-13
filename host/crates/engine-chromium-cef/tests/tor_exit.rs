// anansi-engine-chromium-cef -- the Tor exit check (M5-04's Chromium context).
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! A view's Tor context is asked for its exit: the page is
//! `https://check.torproject.org/api/ip`, reached through the SOCKS5 listener at
//! `127.0.0.1:9050`, and the answer must say `"IsTor":true`.  The check needs a
//! Tor daemon and the network; when the listener is absent it prints a named
//! skip, so a machine without Tor says so instead of pretending.
//!
//! `maak tor-exit` runs it with the distribution and the display wrapper.  It is
//! not part of `maak conformance-chromium`: the conformance job must stay
//! independent of a Tor daemon and the public network.

use std::net::{TcpStream, ToSocketAddrs};
use std::thread;
use std::time::{Duration, Instant};

use anansi_engine_chromium_cef::{ChromiumEngine, bootstrap};
use anansi_view::{Engine, LoadState, ProxyConfig, Rect, Scale, Size, ViewEvent, ViewId};

/// The endpoint a Tor daemon's SOCKS5 listener uses by default.
const TOR: &str = "127.0.0.1:9050";

/// The page that answers whether the caller is Tor.
const CHECK: &str = "https://check.torproject.org/api/ip";

const DEADLINE: Duration = Duration::from_secs(60);

/// Whether a SOCKS listener accepts, and the socket's own sentence when it does not.
///
/// The skip names the connection error rather than claiming the daemon is absent:
/// a refused connection, a timeout and a permission error all mean the check could
/// not run, and they are different facts a person can act on.
fn tor_listening() -> Result<(), String> {
    let address = TOR
        .to_socket_addrs()
        .map_err(|error| format!("cannot resolve {TOR}: {error}"))?
        .next()
        .ok_or_else(|| format!("{TOR} resolved to no address"))?;
    TcpStream::connect_timeout(&address, Duration::from_secs(2))
        .map(|_| ())
        .map_err(|error| format!("cannot connect to {TOR}: {error}"))
}

fn main() {
    if std::env::var_os("ANANSI_CEF").is_none() {
        println!(
            "skipped: ANANSI_CEF is not set, so this machine has no pinned CEF distribution to drive (ADR-041)"
        );
        return;
    }
    // CEF initialises before the listener is probed.  Its sandbox is set up as the
    // library loads, and before `bootstrap` the process cannot reach the host's
    // loopback: a probe here answered "Network is unreachable" while the daemon was
    // listening, and the skip then ended in a zygote that had never been initialised.
    // After bootstrap the host network is available, which is also the state the
    // real Tor request runs in.
    match bootstrap() {
        Ok(Some(exit)) => std::process::exit(exit),
        Ok(None) => {}
        Err(reason) => {
            eprintln!("FAIL: CEF did not start -- {reason}");
            std::process::exit(1);
        }
    }
    if let Err(reason) = tor_listening() {
        println!("skipped: {reason}, so the Tor exit check cannot run");
        return;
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
    println!("the Chromium Tor context reported a Tor exit");
}

fn check(engine: &mut ChromiumEngine) -> Result<(), String> {
    let view = ViewId::new(1);
    engine
        .attach(view, Rect::from_size(Size::new(320, 240)), Scale::ONE)
        .map_err(|error| format!("attaching {view} failed: {error}"))?;
    engine
        .set_proxy(
            view,
            &ProxyConfig::Socks5 {
                host: "127.0.0.1".to_owned(),
                port: 9050,
            },
        )
        .map_err(|error| format!("setting the Tor proxy failed: {error}"))?;
    engine
        .navigate(view, CHECK)
        .map_err(|error| format!("navigating to {CHECK} failed: {error}"))?;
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
                    url,
                    ..
                } if *reported == view && url == CHECK
            )
        });
        if ended || Instant::now() >= deadline {
            break;
        }
        thread::sleep(Duration::from_millis(20));
    }
    let failed = events.iter().any(|event| {
        matches!(
            event,
            ViewEvent::LoadChanged {
                state: LoadState::Failed,
                url,
                ..
            } if url == CHECK
        )
    });
    if failed {
        return Err(format!("{CHECK} did not load through Tor"));
    }
    let body = engine
        .evaluate(view, "document.body.innerText")
        .map_err(|error| format!("reading the exit answer failed: {error}"))?;
    engine
        .destroy(view)
        .map_err(|error| format!("destroying {view} failed: {error}"))?;
    if !body.replace(' ', "").contains("\"IsTor\":true") {
        return Err(format!("the exit did not call itself Tor: {body:?}"));
    }
    Ok(())
}
