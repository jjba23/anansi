// anansi-host -- the proxy context through the public API.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M5-04 at the host's door: `view.command proxy` reaches the engine that claims the
//! capability, and an engine that does not claim it is refused by name.
//!
//! The host here is driven by the scripted double, named explicitly
//! ([`Browser::with_engine`]) rather than read from `ANANSI_ENGINE`: a shared test process
//! may not set the variable, and naming the engine is what lets these tests read the
//! engine's own record of what it was asked.  No test opens a socket or looks for a Tor
//! exit; that check needs a real adapter and a network, and this slice does not claim it.

use anansi_engine_mock::{MockEngine, Page, Received, Script, without};
use anansi_host::browser::{Browser, Engines};
use anansi_ipc::{ErrorBody, ErrorKind};
use anansi_view::{EngineCapability, ProxyConfig};
use serde_json::{Value, json};

/// The URL the double's one page answers for.
const URL: &str = "https://example.org/";

/// The double's scripted page and no answers.
fn scripted() -> Script {
    Script::new().with_page(Page::new(URL, "Example Domain"))
}

/// A host driving `engine`, with one view created.
fn hosting(engine: MockEngine) -> (Browser, MockEngine) {
    let mut browser = Browser::with_engine(Engines::Mock(engine.clone()));
    assert_eq!(
        browser
            .create_for(Some("mock"))
            .expect("the mock host can attach a mock view"),
        json!({ "view": "v1" })
    );
    (browser, engine)
}

/// One `view.command proxy` on the host's one view.
fn proxy(browser: &mut Browser, arguments: Value) -> Result<Value, ErrorBody> {
    browser.command(
        &json!({ "view": "v1", "command": "proxy", "arguments": arguments }),
        &mut Vec::new(),
    )
}

/// Every proxy route the double was told, in order.
fn routes(engine: &MockEngine) -> Vec<ProxyConfig> {
    engine
        .record()
        .entries()
        .iter()
        .filter_map(|entry| match entry {
            Received::Proxied { proxy, .. } => Some(proxy.clone()),
            _ => None,
        })
        .collect()
}

#[test]
fn a_socks5_context_reaches_the_engine_and_direct_clears_it() {
    let (mut browser, engine) = hosting(MockEngine::new(scripted()));

    proxy(
        &mut browser,
        json!({ "kind": "socks5", "host": "127.0.0.1", "port": 9050 }),
    )
    .expect("a view on an engine with the proxy capability takes a SOCKS5 context");
    proxy(&mut browser, json!({ "kind": "direct" }))
        .expect("clearing the context is the direct route");

    assert_eq!(
        routes(&engine),
        vec![
            ProxyConfig::Socks5 {
                host: "127.0.0.1".to_owned(),
                port: 9050,
            },
            ProxyConfig::direct(),
        ],
        "the engine was told the endpoint the core asked for, and then to clear it"
    );
}

#[test]
fn an_engine_without_the_proxy_capability_is_refused_by_name() {
    let (mut browser, engine) = hosting(MockEngine::with_capabilities(
        scripted(),
        without(EngineCapability::Proxy),
    ));

    let refusal = proxy(
        &mut browser,
        json!({ "kind": "socks5", "host": "127.0.0.1", "port": 9050 }),
    )
    .expect_err("an engine without a proxy context cannot be given one");

    assert_eq!(
        refusal.kind,
        ErrorKind::CapabilityMissing,
        "got {refusal:?}"
    );
    assert!(
        refusal.message.contains("does not support proxy"),
        "the sentence names the missing capability, got {:?}",
        refusal.message
    );
    assert_eq!(
        refusal.reason.as_deref(),
        Some("proxy"),
        "the reason is the capability's own name, which is what the core acts on"
    );
    assert!(
        routes(&engine).is_empty(),
        "a refusal reaches no engine call at all, so no page went out by a route nobody named"
    );
}

#[test]
fn a_malformed_proxy_endpoint_is_refused_by_the_field_it_wronged() {
    let (mut browser, _engine) = hosting(MockEngine::new(scripted()));

    let host = proxy(
        &mut browser,
        json!({ "kind": "socks5", "host": "127.0.0.1:9050", "port": 9050 }),
    )
    .expect_err("a host with a port in it is not a bare host");
    assert_eq!(host.kind, ErrorKind::Malformed);
    assert_eq!(host.reason.as_deref(), Some("host"));

    let port = proxy(
        &mut browser,
        json!({ "kind": "socks5", "host": "127.0.0.1", "port": 70000 }),
    )
    .expect_err("a port above 65535 is not a TCP port");
    assert_eq!(port.kind, ErrorKind::Malformed);
    assert_eq!(port.reason.as_deref(), Some("port"));

    let kind = proxy(&mut browser, json!({ "kind": "ftp" }))
        .expect_err("ftp is not a scheme this command declares");
    assert_eq!(kind.kind, ErrorKind::Malformed);
    assert_eq!(kind.reason.as_deref(), Some("kind"));
}
