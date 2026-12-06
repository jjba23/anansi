// navigisto-engine-chromium-cef -- the CEF stop proof (M1-04).
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Hold a local page open and prove stopping its load ends it.
//!
//! This is part of `cef-probe`: CEF must own the thread that initialised it, so
//! the fixture and the assertion live beside the probe's other checks, not in a
//! libtest worker.  `cef-stop-probe` runs just this module through
//! `cef-probe --stop-only`.

use std::io::{ErrorKind, Read as _, Write as _};
use std::net::TcpListener;
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender, channel};
use std::time::{Duration, Instant};

use navigisto_engine_chromium_cef::ChromiumEngine;
use navigisto_view::{Engine, ViewEvent, ViewId};

use super::{Report, drain_events, terminal_load, wait_for_load};

/// Prove a load that is already in progress ends when it is stopped.
///
/// A local server sends the headers and then holds the body, so the page is
/// genuinely still loading when `stop` arrives.  The probe waits for the
/// request itself, not for a timer, before stopping.  Every wait after a
/// failed setup is skipped and the server is released, so a broken fixture
/// reports a failure instead of hanging.
pub(super) fn check(report: &mut Report, engine: &mut ChromiumEngine, view: ViewId) {
    let slow = match slow_page() {
        Ok(slow) => slow,
        Err(reason) => {
            report.check("a slow page can be served locally", Err(reason));
            return;
        }
    };
    // The starting page can leave its tail in the queue.  Start the stop check
    // from an empty one so a terminal event below can only belong to this slow
    // load.
    let _ = drain_events(engine);
    let navigated = report.check(
        "a page that stays loading is asked for",
        engine
            .navigate(view, &slow.url)
            .map_err(|error| error.to_string()),
    );
    if !navigated {
        release_page(slow);
        return;
    }
    let requested = match wait_for_request(engine, &slow.requested, Duration::from_secs(10)) {
        Ok(events) => {
            report.check("the browser requests the slow page", Ok(()));
            events
        }
        Err(reason) => {
            report.check(
                "the browser requests the slow page",
                Err(format!(
                    "the browser never requested {}: {reason}",
                    slow.url
                )),
            );
            release_page(slow);
            return;
        }
    };
    let mut before_stop = requested;
    engine.drain_events(&mut before_stop);
    let loading = report.check(
        "the slow page is still loading when stopped",
        (!before_stop
            .iter()
            .any(|event| terminal_load(event).is_some()))
        .then_some(())
        .ok_or_else(|| format!("the slow page ended before stop: {before_stop:?}")),
    );
    if !loading {
        release_page(slow);
        return;
    }
    let stopped = report.check(
        "a load in progress can be stopped",
        engine.stop(view).map_err(|error| error.to_string()),
    );
    if !stopped {
        release_page(slow);
        return;
    }
    let after_stop = wait_for_load(engine);
    report.check(
        "the stopped load ends",
        after_stop
            .iter()
            .find_map(terminal_load)
            .map(|state| println!("pass: the stopped load reported {state}"))
            .ok_or_else(|| format!("no terminal load event after stop: {after_stop:?}")),
    );
    release_page(slow);
}

fn release_page(slow: SlowPage) {
    let _ = slow.release.send(());
    let _ = slow.server.join();
}

/// A local page whose headers arrive but whose body never finishes.
///
/// It is the load a stop probe needs: a `data:` URL finishes before a stop can
/// reach it, and a public URL would make the probe depend on the network.  The
/// request channel is how the probe knows the browser really started fetching it.
struct SlowPage {
    url: String,
    requested: Receiver<()>,
    release: Sender<()>,
    server: std::thread::JoinHandle<()>,
}

fn slow_page() -> Result<SlowPage, String> {
    let listener = TcpListener::bind(("127.0.0.1", 0))
        .map_err(|error| format!("the slow page's server could not bind: {error}"))?;
    let address = listener
        .local_addr()
        .map_err(|error| format!("the slow page's address is unknown: {error}"))?;
    let (requested, request_seen) = channel();
    let (release, released) = channel();
    let server = std::thread::spawn(move || {
        // A blocking `accept` would keep the thread alive after a failed
        // navigation, so the probe could not join it and report.  Poll instead,
        // and let the release message stop the wait early.
        if listener.set_nonblocking(true).is_err() {
            return;
        }
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            if released.try_recv().is_ok() || Instant::now() >= deadline {
                return;
            }
            let (mut socket, _) = match listener.accept() {
                Ok(accepted) => accepted,
                Err(error) if error.kind() == ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(5));
                    continue;
                }
                Err(_) => return,
            };
            let _ = socket.set_read_timeout(Some(Duration::from_millis(200)));
            let mut request = Vec::new();
            let mut buffer = [0_u8; 1024];
            let mut complete = false;
            while !complete {
                if released.try_recv().is_ok() || Instant::now() >= deadline {
                    return;
                }
                match socket.read(&mut buffer) {
                    Ok(0) => break,
                    Ok(read) => {
                        request.extend_from_slice(&buffer[..read]);
                        complete = request.windows(4).any(|window| window == b"\r\n\r\n");
                    }
                    Err(error)
                        if matches!(error.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => {}
                    Err(_) => break,
                }
            }
            // Prove this is the slow page, not a preconnect or a favicon.  Any
            // other request is closed and the loop waits for the real one.
            let first_line = request.split(|byte| *byte == b'\n').next().unwrap_or(&[]);
            if !complete || !first_line.starts_with(b"GET /slow ") {
                continue;
            }
            // A body larger than what is sent: CEF keeps the load open waiting.
            let _ = socket.write_all(
                b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 1048576\r\n\r\n<!doctype html><title>navigisto stop probe</title><p>",
            );
            let _ = socket.flush();
            if requested.send(()).is_err() {
                return;
            }
            let _ = released.recv_timeout(Duration::from_secs(10));
            return;
        }
    });
    Ok(SlowPage {
        url: format!("http://{address}/slow"),
        requested: request_seen,
        release,
        server,
    })
}

/// Wait for the slow page's request while pumping the engine.
///
/// CEF delivers work through `drain_events`; blocking on the channel alone
/// would leave the request unstarted.  The returned events include those pumped
/// while waiting, so the caller can still check the load has not ended.
fn wait_for_request(
    engine: &mut ChromiumEngine,
    requested: &Receiver<()>,
    timeout: Duration,
) -> Result<Vec<ViewEvent>, String> {
    let deadline = Instant::now() + timeout;
    let mut events = Vec::new();
    loop {
        match requested.recv_timeout(Duration::from_millis(5)) {
            Ok(()) => {
                engine.drain_events(&mut events);
                return Ok(events);
            }
            Err(RecvTimeoutError::Timeout) => {
                engine.drain_events(&mut events);
                if Instant::now() >= deadline {
                    return Err("timed out waiting on channel".to_owned());
                }
            }
            Err(RecvTimeoutError::Disconnected) => {
                return Err("the slow page's server stopped".to_owned());
            }
        }
    }
}
