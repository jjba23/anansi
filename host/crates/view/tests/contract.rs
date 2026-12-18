// anansi-view -- the contract's own tests.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The contract half of M0-05: geometry, damage, capabilities, the recording surface and
//! the attach bookkeeping, proved without a backend or a browser.
//!
//! Two things are asserted here that the harness cannot assert for itself.  First, that a
//! capability that is absent is reported with a *sentence* and not merely as a `false`:
//! README.md, the testing and CI chapter asks for "a clear error" per capability, and an error whose reason
//! is empty would pass a test that only checked the call failed.  Second, that the
//! bookkeeping refuses the three cases a backend must never be vague about -- a view that is
//! not attached, a view that is already attached, and an engine that cannot produce frames.
//!
//! The engine here is a six-line stub: this crate may not depend on the mock (the mock
//! depends on it), and the contract's tests do not need a script, only an engine that
//! answers the trait.

use anansi_view::{
    Attachments, BackendCapabilities, BackendError, Capability, Damage, Engine, EngineCapabilities,
    EngineCapability, EngineError, FindRequest, Frame, FrameSerial, ImeEvent, KeyEvent, LoadState,
    Point, PointerEvent, Presented, ProxyConfig, RecordingSurface, Rect, Scale, ScrollEvent, Size,
    StorageReport, Support, Surface, ViewEvent, ViewId, WheelEvent, device_size,
};

/// The shortest reason that could plausibly name a missing thing.
///
/// A floor and not a style rule: "unsupported" is eleven characters and says nothing, while
/// a sentence that names a missing piece and the task that brings it is comfortably longer
/// than this.
const SHORTEST_USEFUL_REASON: usize = 40;

/// An engine that answers the trait and remembers what it was told.
///
/// It is deliberately smaller than the mock: this crate's tests are about the contract, so
/// the only things it records are the rectangle it was given and whether it was told to
/// focus, which are the two facts [`Attachments`] is responsible for.
#[derive(Debug)]
struct TestEngine {
    capabilities: EngineCapabilities,
    attached: Vec<ViewId>,
    rects: Vec<(Rect, Scale)>,
    focus: Vec<bool>,
    events: Vec<ViewEvent>,
}

impl TestEngine {
    /// An engine that can do everything the trait can express.
    fn capable() -> Self {
        Self {
            capabilities: EngineCapabilities::declare(|_| Support::Yes),
            attached: Vec::new(),
            rects: Vec::new(),
            focus: Vec::new(),
            events: Vec::new(),
        }
    }

    /// The same engine with `capability` taken away, refused by name.
    fn without(capability: EngineCapability) -> Self {
        Self {
            capabilities: EngineCapabilities::declare(move |each| {
                if each == capability {
                    Support::No {
                        reason: "this test engine was built without it, on purpose",
                    }
                } else {
                    Support::Yes
                }
            }),
            ..Self::capable()
        }
    }
}

impl Engine for TestEngine {
    fn name(&self) -> &'static str {
        "test"
    }

    fn capabilities(&self) -> EngineCapabilities {
        self.capabilities
    }

    fn attach(&mut self, view: ViewId, rect: Rect, scale: Scale) -> Result<(), EngineError> {
        self.attached.push(view);
        self.rects.push((rect, scale));
        Ok(())
    }

    fn destroy(&mut self, view: ViewId) -> Result<(), EngineError> {
        self.attached.retain(|attached| *attached != view);
        Ok(())
    }

    fn focus(&mut self, _view: ViewId, focused: bool) -> Result<(), EngineError> {
        self.focus.push(focused);
        Ok(())
    }

    fn set_view_rect(
        &mut self,
        _view: ViewId,
        rect: Rect,
        scale: Scale,
    ) -> Result<(), EngineError> {
        self.rects.push((rect, scale));
        Ok(())
    }

    fn navigate(&mut self, _view: ViewId, _url: &str) -> Result<(), EngineError> {
        Ok(())
    }

    fn reload(&mut self, _view: ViewId) -> Result<(), EngineError> {
        Ok(())
    }

    fn stop(&mut self, _view: ViewId) -> Result<(), EngineError> {
        Ok(())
    }

    fn set_zoom(&mut self, _view: ViewId, _factor: f64) -> Result<(), EngineError> {
        Ok(())
    }

    fn evaluate(&mut self, _view: ViewId, _script: &str) -> Result<String, EngineError> {
        Ok(String::new())
    }

    fn find(&mut self, _view: ViewId, _request: &FindRequest) -> Result<(), EngineError> {
        Ok(())
    }

    fn set_proxy(&mut self, _view: ViewId, _proxy: &ProxyConfig) -> Result<(), EngineError> {
        Ok(())
    }

    fn clear_storage(
        &mut self,
        _view: ViewId,
        _origin: &str,
    ) -> Result<StorageReport, EngineError> {
        Ok(StorageReport::empty())
    }

    fn take_frame(&mut self, _view: ViewId) -> Result<Option<Frame>, EngineError> {
        Ok(None)
    }

    fn pointer(&mut self, _view: ViewId, _event: &PointerEvent) -> Result<(), EngineError> {
        Ok(())
    }

    fn wheel(&mut self, _view: ViewId, _event: &WheelEvent) -> Result<(), EngineError> {
        Ok(())
    }

    fn key(&mut self, _view: ViewId, _event: &KeyEvent) -> Result<(), EngineError> {
        Ok(())
    }

    fn text(&mut self, _view: ViewId, _text: &str) -> Result<(), EngineError> {
        Ok(())
    }

    fn ime(&mut self, _view: ViewId, _event: &ImeEvent) -> Result<(), EngineError> {
        Ok(())
    }

    fn scroll(&mut self, _view: ViewId, _event: &ScrollEvent) -> Result<(), EngineError> {
        Ok(())
    }

    fn drain_events(&mut self, out: &mut Vec<ViewEvent>) -> usize {
        let drained = self.events.len();
        out.append(&mut self.events);
        drained
    }
}

#[test]
fn a_storage_report_counts_what_the_clear_removed() {
    let empty = StorageReport::empty();
    assert!(empty.is_empty());
    assert_eq!(empty.total(), 0);

    let report = StorageReport::new(2, 3, 4, 5);
    assert_eq!(report.cookies(), 2);
    assert_eq!(report.local_storage(), 3);
    assert_eq!(report.cache(), 4);
    assert_eq!(report.service_workers(), 5);
    assert_eq!(report.total(), 14);
    assert!(!report.is_empty());
}

#[test]
fn a_proxy_context_names_its_scheme_and_endpoint() {
    let direct = ProxyConfig::direct();
    assert!(direct.is_direct());
    assert_eq!(direct.kind(), "direct");
    assert_eq!(direct.host(), None);
    assert_eq!(direct.port(), None);

    for (proxy, kind, host, port) in [
        (
            ProxyConfig::Http {
                host: "proxy.example".to_owned(),
                port: 8080,
            },
            "http",
            "proxy.example",
            8080,
        ),
        (
            ProxyConfig::Https {
                host: "proxy.example".to_owned(),
                port: 8443,
            },
            "https",
            "proxy.example",
            8443,
        ),
        (
            ProxyConfig::Socks5 {
                host: "127.0.0.1".to_owned(),
                port: 9050,
            },
            "socks5",
            "127.0.0.1",
            9050,
        ),
    ] {
        assert!(!proxy.is_direct());
        assert_eq!(proxy.kind(), kind);
        assert_eq!(proxy.host(), Some(host));
        assert_eq!(proxy.port(), Some(port));
    }
}

/// A view at `(0, 0)` that is 640 by 360 points.
fn rect() -> Rect {
    Rect::from_size(Size::new(640, 360))
}

/// A display scale of two, which is what a HiDPI screen reports.
fn scale() -> Scale {
    Scale::new(2.0).expect("2.0 is a scale")
}

#[test]
fn a_scale_is_validated_once_and_converts_points_to_pixels() {
    assert_eq!(Scale::ONE.pixels(100), 100);
    assert_eq!(scale().pixels(100), 200);
    let fractional = Scale::new(1.5).expect("1.5 is a scale");
    assert_eq!(
        fractional.pixels(101),
        152,
        "it rounds to the nearest pixel"
    );
    assert_eq!(format!("{fractional}"), "1.5x");

    for factor in [0.0, -1.0, f32::INFINITY, f32::NAN] {
        let error = Scale::new(factor)
            .expect_err("a scale that is zero, negative or not finite must be refused");
        assert!(
            error.to_string().contains("not usable"),
            "the refusal must say the value is unusable, got {error}"
        );
        assert!(
            error.to_string().len() > SHORTEST_USEFUL_REASON,
            "the refusal must explain itself, got {error}"
        );
    }
}

#[test]
fn a_rectangle_and_a_size_report_the_area_they_cover() {
    assert_eq!(rect().area(), 640 * 360);
    assert_eq!(rect().width(), 640);
    assert_eq!(rect().origin(), Point::ORIGIN);
    assert!(Size::ZERO.is_empty());
    assert_eq!(Size::new(1280, 720).to_string(), "1280x720");

    let frame_size = device_size(rect(), scale());
    assert_eq!(frame_size, Size::new(1280, 720));
}

#[test]
fn damage_says_whether_it_is_the_whole_rectangle_or_some_of_it() {
    let full = Damage::Full;
    assert!(full.is_full());
    assert_eq!(full.rectangles(), None);
    assert!(!full.is_empty());

    let rects = Damage::rects([Rect::new(0, 0, Size::new(10, 10))]);
    assert!(!rects.is_full());
    assert_eq!(
        rects.rectangles(),
        Some(&[Rect::new(0, 0, Size::new(10, 10))][..])
    );
    assert!(!rects.is_empty());

    let nothing = Damage::rects([Rect::new(0, 0, Size::ZERO)]);
    assert!(
        nothing.is_empty(),
        "a damage report of an empty rectangle changed nothing"
    );
}

#[test]
fn a_recording_surface_records_every_present_it_is_given() {
    let mut surface = RecordingSurface::new();
    assert!(surface.is_empty());

    let view = ViewId::new(3);
    let first = Presented::new(
        &Frame::new(view, FrameSerial::new(1), Size::new(1280, 720)),
        rect(),
        scale(),
        Damage::Full,
    );
    let second = Presented::new(
        &Frame::new(view, FrameSerial::new(2), Size::new(1280, 720)),
        Rect::new(0, 0, Size::new(10, 10)),
        scale(),
        Damage::rects([Rect::new(1, 2, Size::new(3, 4))]),
    );

    surface.present(&first);
    surface.present(&second);

    assert_eq!(surface.len(), 2);
    assert_eq!(surface.presentations(), &[first.clone(), second.clone()]);
    assert_eq!(surface.last(), Some(&second));
    assert_eq!(surface.for_view(view).count(), 2);
    assert_eq!(surface.for_view(ViewId::new(4)).count(), 0);

    surface.clear();
    assert!(surface.is_empty());
}

#[test]
fn a_shared_recording_surface_is_one_recording_behind_two_handles() {
    let shared = RecordingSurface::shared();
    let mut writer = shared.clone();
    writer.present(&Presented::new(
        &Frame::new(ViewId::new(1), FrameSerial::new(1), Size::new(4, 4)),
        rect(),
        scale(),
        Damage::Full,
    ));

    assert_eq!(
        shared.borrow().len(),
        1,
        "the handle the test kept must see what the handle the backend has presented"
    );
}

#[test]
fn a_capability_that_is_absent_is_reported_by_name_and_with_a_reason() {
    let capabilities = BackendCapabilities::declare(|capability| match capability {
        Capability::GpuImport | Capability::DamageRects => Support::No {
            reason: "the child view repaints its own surface, so there is nothing to import and no damage to honour",
        },
        Capability::Hdr => Support::Negotiated {
            reason: "whether a surface is HDR depends on the compositor and on the engine's colour space",
        },
        Capability::Overlays
        | Capability::Video
        | Capability::Accessibility
        | Capability::PerViewScale
        | Capability::InputProtocol => Support::Yes,
    });

    assert!(capabilities.supports(Capability::Video));
    assert!(!capabilities.supports(Capability::DamageRects));
    assert!(
        !capabilities.supports(Capability::Hdr),
        "a negotiated capability is not a yes: a caller may not rely on it"
    );
    assert_eq!(capabilities.missing(Capability::Video), None);

    let absent: Vec<(&'static str, &'static str)> = capabilities
        .absent()
        .map(|(capability, reason)| (capability.name(), reason))
        .collect();
    assert_eq!(
        absent.iter().map(|(name, _)| *name).collect::<Vec<_>>(),
        vec!["gpu-import", "hdr", "damage-rects"],
        "what is absent must be listable by name"
    );
    for (name, reason) in absent {
        assert!(
            reason.len() > SHORTEST_USEFUL_REASON,
            "the reason for {name} must name what is missing, got {reason:?}"
        );
    }

    let report = capabilities.report();
    assert!(report.contains("damage-rects: no -- "), "got {report}");
    assert!(
        report.contains("hdr: negotiated -- "),
        "a negotiated capability must say what it waits for, got {report}"
    );
    assert!(
        capabilities.to_string().contains("damage-rects=no"),
        "the one-line display must carry the state of every capability, got {capabilities}"
    );
}

#[test]
fn an_unsupported_damage_is_refused_by_name_instead_of_being_ignored() {
    let capabilities = BackendCapabilities::declare(|capability| match capability {
        Capability::DamageRects => Support::No {
            reason: "a child view repaints its own surface and reports nothing about which rectangles changed",
        },
        Capability::GpuImport
        | Capability::Overlays
        | Capability::Video
        | Capability::Hdr
        | Capability::Accessibility
        | Capability::PerViewScale
        | Capability::InputProtocol => Support::Yes,
    });

    capabilities
        .check_damage(&Damage::Full)
        .expect("the whole rectangle is always acceptable");

    let error = capabilities
        .check_damage(&Damage::rects([Rect::new(0, 0, Size::new(4, 4))]))
        .expect_err("a backend without damage rectangles must refuse rectangles");
    assert_eq!(
        error,
        BackendError::Unsupported {
            capability: Capability::DamageRects,
            reason: "a child view repaints its own surface and reports nothing about which rectangles changed",
        }
    );
    assert_eq!(
        error.missing_capability(),
        Some("damage-rects"),
        "the IPC layer answers a capability failure with `capability-missing` and this name"
    );
}

#[test]
fn an_attachment_tells_the_engine_where_the_view_is_and_records_it() {
    let mut views = Attachments::new();
    let view = ViewId::new(1);
    views
        .attach(view, Box::new(TestEngine::capable()), rect(), scale())
        .expect("an engine that can do everything can be attached");
    assert!(views.is_attached(view));
    assert_eq!(views.len(), 1);

    assert_eq!(views.get(view).expect("attached").rect(), rect());
    assert_eq!(views.get(view).expect("attached").scale(), scale());
    assert!(
        !views.get(view).expect("attached").focused(),
        "a view starts unfocused"
    );

    views
        .set_rect(view, Rect::new(10, 0, Size::new(100, 100)), Scale::ONE)
        .expect("the engine can be told");
    assert_eq!(
        views.get(view).expect("attached").rect(),
        Rect::new(10, 0, Size::new(100, 100))
    );

    views
        .resize(view, rect())
        .expect("a resize is a rect change");
    views
        .set_scale(view, Scale::new(1.5).expect("1.5 is a scale"))
        .expect("a scale change keeps the rectangle");
    assert_eq!(views.get(view).expect("attached").rect(), rect());
    assert_eq!(
        views.get(view).expect("attached").scale().get(),
        1.5,
        "a scale change must not throw the rectangle away"
    );

    views
        .set_focus(view, true)
        .expect("focus reaches the engine");
    assert!(views.get(view).expect("attached").focused());

    views
        .detach(view)
        .expect("detaching an attached view works");
    assert!(!views.is_attached(view));
    assert!(views.is_empty());
}

#[test]
fn a_view_that_is_not_attached_is_a_named_error() {
    let mut views = Attachments::new();
    let view = ViewId::new(7);

    let error = views
        .get(view)
        .expect_err("a view nobody attached has no engine");
    assert_eq!(error, BackendError::NoEngine { view });
    assert!(
        error.to_string().contains("no engine attached to view 7"),
        "the error must name the view, got {error}"
    );
    assert_eq!(error.missing_capability(), None);

    let error = views
        .detach(view)
        .expect_err("destroying a view nobody attached is not a success");
    assert_eq!(error, BackendError::NoEngine { view });

    let error = views
        .resize(view, rect())
        .expect_err("resizing a view nobody attached is not a success");
    assert_eq!(error, BackendError::NoEngine { view });
}

#[test]
fn attaching_a_view_twice_is_refused_rather_than_replacing_the_engine() {
    let mut views = Attachments::new();
    let view = ViewId::new(1);
    views
        .attach(view, Box::new(TestEngine::capable()), rect(), scale())
        .expect("the first attach works");
    let error = views
        .attach(view, Box::new(TestEngine::capable()), rect(), scale())
        .expect_err("the second attach must not silently replace the first engine");
    assert_eq!(error, BackendError::AlreadyAttached { view });
    assert!(
        error.to_string().contains("destroy it first"),
        "the error must say what to do, got {error}"
    );
    assert_eq!(views.len(), 1);
}

#[test]
fn an_engine_that_cannot_produce_frames_cannot_be_attached() {
    let mut views = Attachments::new();
    let error = views
        .attach(
            ViewId::new(1),
            Box::new(TestEngine::without(EngineCapability::Frames)),
            rect(),
            scale(),
        )
        .expect_err(
            "a backend exists to present frames, so an engine with none cannot be attached",
        );
    match &error {
        BackendError::EngineCannot {
            engine,
            capability,
            reason,
        } => {
            assert_eq!(*engine, "test");
            assert_eq!(*capability, EngineCapability::Frames);
            assert!(!reason.is_empty());
        }
        other => panic!("expected the engine's capability to be named, got {other:?}"),
    }
    assert_eq!(error.missing_capability(), Some("frames"));
    assert!(views.is_empty(), "a refused attach leaves nothing behind");
}

#[test]
fn forwarding_asks_the_engine_before_it_forwards() {
    let mut views = Attachments::new();
    let view = ViewId::new(1);
    views
        .attach(
            view,
            Box::new(TestEngine::without(EngineCapability::ForwardedInput)),
            rect(),
            scale(),
        )
        .expect("an engine that cannot take input can still be attached");
    let error = views
        .get_mut(view)
        .expect("attached")
        .engine_for(EngineCapability::ForwardedInput)
        .expect_err("the engine says it cannot take input");
    assert_eq!(error.missing_capability(), Some("forwarded-input"));
}

#[test]
fn events_from_every_attached_engine_are_drained_together() {
    let first = ViewId::new(1);
    let second = ViewId::new(2);
    let mut one = TestEngine::capable();
    one.events.push(ViewEvent::TitleChanged {
        view: first,
        title: "one".to_owned(),
    });
    let mut two = TestEngine::capable();
    two.events.push(ViewEvent::LoadChanged {
        view: second,
        state: LoadState::Failed,
        url: "https://example.org/".to_owned(),
        error: Some("the engine's own reason".to_owned()),
    });

    let mut views = Attachments::new();
    views
        .attach(first, Box::new(one), rect(), scale())
        .expect("attached");
    views
        .attach(second, Box::new(two), rect(), scale())
        .expect("attached");

    let mut out = Vec::new();
    assert_eq!(views.drain_events(&mut out), 2);
    assert_eq!(
        out.iter().map(ViewEvent::view).collect::<Vec<_>>(),
        vec![first, second],
        "events come out in the order the views were attached"
    );
    assert_eq!(
        views.drain_events(&mut out),
        0,
        "draining twice yields nothing"
    );
    assert_eq!(out.len(), 2);
}

#[test]
fn the_handles_read_as_the_sentences_that_use_them() {
    assert_eq!(ViewId::new(3).to_string(), "view 3");
    assert_eq!(FrameSerial::new(4).to_string(), "frame 4");
    assert_eq!(FrameSerial::new(4).next(), FrameSerial::new(5));
    assert_eq!(anansi_view::BufferId::new(2).to_string(), "buffer 2");
}
