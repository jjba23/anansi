// anansi-view-native -- the M0-05 harness: every backend through one trait object.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The milestone's proof (README.md, the roadmap, M0-05): *"Done when a fake engine can be
//! presented by both and the harness reports their capability sets."*
//!
//! Everything here goes through `Box<dyn ViewBackend>`, not through `NativeBackend`,
//! `TextureBackend` or `FrameBackend` by name, because that is the claim being tested: the
//! host holds the trait object and a capability set and nothing else (README.md, the display backends).  A test that called a backend's inherent methods would prove one backend; this one
//! drives the set and asserts what they agree about and what they differ about.
//!
//! The five things asserted, in the order the milestone asks for them:
//!
//! 1. a scripted engine attaches to every backend, and its frames are presented with the
//!    rectangle, scale and damage each backend claims;
//! 2. pointer, wheel, key, text, IME (pre-edit, commit *and* cancellation) and scroll input
//!    reaches the **engine** -- the mock's own record shows it, in order, and nothing else
//!    recorded anything;
//! 3. the capability sets differ in exactly the documented ways;
//! 4. a capability that is absent is reported by name, with a sentence;
//! 5. a backend asked for something it cannot do fails with a named error rather than
//!    silently doing nothing -- and so does a backend asked about a view it does not have,
//!    and a backend whose engine cannot do what was asked.
//!
//! Run with `--nocapture` to see the capability sets printed: the harness *reporting* them
//! is part of what the milestone asks for, not a debugging aid.
//!
//! The harness lives in `view-native` because it has to name every backend and this is the
//! default one (README.md, the display backends); `view-texture` and `view-frame` depend on nothing
//! of this crate's (each depends on `anansi-view` alone), so the set does not cycle.

use std::cell::RefCell;
use std::rc::Rc;

use anansi_engine_mock::{Input, MockEngine, Page, Received, Script, without};
use anansi_view::{
    BackendCapabilities, BackendError, Capability, Damage, Engine, EngineCapability, Frame,
    FrameSerial, ImeEvent, KeyEvent, LoadState, Point, PointerButton, PointerEvent,
    RecordingSurface, Rect, Scale, ScrollEvent, Size, ViewBackend, ViewEvent, ViewId, WheelEvent,
};
use anansi_view_frame::FrameBackend;
use anansi_view_native::NativeBackend;
use anansi_view_texture::TextureBackend;

/// The view every test drives.
fn view() -> ViewId {
    ViewId::new(1)
}

/// The rectangle the harness presents into: 640 by 360 logical points.
fn rect() -> Rect {
    Rect::from_size(Size::new(640, 360))
}

/// A display scale of two, so that points and device pixels are visibly different.
fn scale() -> Scale {
    Scale::new(2.0).expect("2.0 is a scale")
}

/// The scenario: one page that loads, one that fails, one answer.
fn scripted() -> Script {
    Script::new()
        .with_page(Page::new("https://example.org/", "Example Domain"))
        .with_page(Page::failing(
            "https://example.org/gone",
            "the fixture says this host does not resolve",
        ))
        .with_answer("document.title", "Example Domain")
}

/// One backend under the harness's hand: a trait object and the recording surface it
/// presents into.
struct Harness {
    name: &'static str,
    backend: Box<dyn ViewBackend>,
    surface: Rc<RefCell<RecordingSurface>>,
}

impl Harness {
    /// The backend called `name`, presenting into a fresh recorder.
    ///
    /// The match is the harness's whole knowledge of which backends exist, which is why it
    /// is a `panic` with a sentence rather than a silently empty list: a typo in a test's
    /// backend name would otherwise look like a test that passed.
    fn new(name: &'static str) -> Self {
        let surface = RecordingSurface::shared();
        let backend: Box<dyn ViewBackend> = match name {
            "native" => Box::new(NativeBackend::new(surface.clone())),
            "texture" => Box::new(TextureBackend::new(surface.clone())),
            "frame" => Box::new(FrameBackend::new(surface.clone())),
            other => panic!("this tree has no backend named {other}"),
        };
        Self {
            name,
            backend,
            surface,
        }
    }

    /// Every backend, each with its own recorder.
    ///
    /// The list is the tree's display paths (README.md, the display backends): a child view, a
    /// composited texture and a serialised screen.  A backend added to the tree belongs
    /// here, and a test that looped over this list would then cover it too.
    fn all() -> Vec<Self> {
        vec![
            Self::new("native"),
            Self::new("texture"),
            Self::new("frame"),
        ]
    }

    /// Attach `engine` to [`view`] and hand back the control-plane handle.
    ///
    /// The handle is the mock's second handle on the same engine: the backend owns the
    /// engine, and navigating is the control plane's job (README.md, the three planes), so the
    /// test navigates through its own handle and the engine answers inside the backend.
    fn attach(&mut self, engine: MockEngine) -> MockEngine {
        let control = engine.clone();
        self.backend
            .attach(view(), Box::new(engine), rect(), scale())
            .unwrap_or_else(|error| {
                panic!(
                    "the {} backend must attach a scripted engine: {error}",
                    self.name
                )
            });
        control
    }
}

/// The damage a caller may hand each backend, as its own capability set says.
///
/// A composited backend and a serialised screen claim damage rectangles, so they are
/// presented two of them; a child view claims none, so it is presented the whole
/// rectangle.  The harness asks instead of assuming, which is the whole of invariant 6 in
/// one function.
fn damage_for(subject: &Harness) -> Damage {
    if subject
        .backend
        .capabilities()
        .supports(Capability::DamageRects)
    {
        Damage::rects([
            Rect::new(0, 0, Size::new(64, 36)),
            Rect::new(64, 36, Size::new(64, 36)),
        ])
    } else {
        Damage::Full
    }
}

/// Send one of each forwarded input through `subject`'s trait object.
///
/// The IME is three messages and not one, because a composition is three phases: a
/// pre-edit is text the user is still building, a commit is text that is now real, and a
/// cancellation takes the pre-edit away.  A backend that forwarded only the commit would
/// make CJK typing look like a paste, so every backend has to carry all three.
fn send_every_input(subject: &mut Harness) {
    let pointer = PointerEvent::pressed(Point::new(12, 34), PointerButton::Primary);
    let wheel = WheelEvent::new(0, -1);
    let key = KeyEvent::pressed("a");
    subject
        .backend
        .pointer(view(), &pointer)
        .expect("a pointer event is accepted");
    subject
        .backend
        .wheel(view(), &wheel)
        .expect("a wheel event is accepted");
    subject
        .backend
        .key(view(), &key)
        .expect("a key event is accepted");
    subject
        .backend
        .text(view(), "Ex")
        .expect("text is accepted");
    subject
        .backend
        .ime(view(), &ImeEvent::preedit_at("ど", 1))
        .expect("an IME pre-edit is accepted");
    subject
        .backend
        .ime(view(), &ImeEvent::commit("域"))
        .expect("an IME commit is accepted");
    subject
        .backend
        .ime(view(), &ImeEvent::Cancelled)
        .expect("an IME cancellation is accepted");
    subject
        .backend
        .scroll(view(), &ScrollEvent::changed(0.0, 12.5))
        .expect("a scroll gesture is accepted");
}

#[test]
fn every_backend_presents_the_fake_engines_frames() {
    for mut subject in Harness::all() {
        let mut engine = subject.attach(MockEngine::new(scripted()));

        // The engine produced a frame for the view it was attached to, and the backend
        // presented it into the rectangle and scale the harness asked for.
        let first = engine
            .take_frame(view())
            .expect("taking a frame succeeds")
            .expect("an attached view has a frame");
        let damage = damage_for(&subject);
        let presented = subject
            .backend
            .present(first, rect(), scale(), damage.clone())
            .unwrap_or_else(|error| {
                panic!("the {} backend must present a frame: {error}", subject.name)
            });

        assert_eq!(
            Some(&presented),
            subject.surface.borrow().last(),
            "the {} backend must return the record it gave the surface",
            subject.name
        );
        assert_eq!(presented.view, view());
        assert_eq!(presented.serial, first.serial());
        assert_eq!(
            presented.size,
            Size::new(1280, 720),
            "the {} backend presents a frame of the view's rectangle in device pixels",
            subject.name
        );
        assert_eq!(presented.rect, rect());
        assert_eq!(presented.scale, scale());
        assert_eq!(
            presented.damage, damage,
            "the {} backend must present the damage it was given",
            subject.name
        );

        // The present told the engine where the view is, which is what a real backend's
        // frame path has to do before the engine's next frame composes.
        let told = engine
            .record()
            .entries()
            .iter()
            .rev()
            .find_map(|entry| match entry {
                Received::RectChanged { rect, scale, .. } => Some((*rect, *scale)),
                _ => None,
            });
        assert_eq!(
            told,
            Some((rect(), scale())),
            "the {} backend must tell the engine the rectangle it presented into",
            subject.name
        );

        // A second frame, from a navigation, is recorded after the first.
        engine
            .navigate(view(), "https://example.org/")
            .expect("a scripted URL loads");
        let second = engine
            .take_frame(view())
            .expect("taking a frame succeeds")
            .expect("a finished load has a frame");
        subject
            .backend
            .present(second, rect(), scale(), damage.clone())
            .expect("the second frame presents too");
        let presentations = subject.surface.borrow();
        assert_eq!(
            presentations.len(),
            2,
            "the {} backend recorded both presents",
            subject.name
        );
        assert!(
            presentations.presentations()[1].serial > presentations.presentations()[0].serial,
            "the {} backend records presents in the order they happened",
            subject.name
        );
    }
}

#[test]
fn every_input_reaches_the_engine_with_nothing_in_between() {
    for mut subject in Harness::all() {
        let engine = subject.attach(MockEngine::new(scripted()));
        let before = engine.record().len();
        send_every_input(&mut subject);

        let record = engine.record();
        let inputs: Vec<&Input> = record.inputs().collect();
        assert_eq!(
            inputs.iter().map(|input| input.name()).collect::<Vec<_>>(),
            vec![
                "pointer", "wheel", "key", "text", "ime", "ime", "ime", "scroll"
            ],
            "the {} backend must forward every input, in order, to the engine",
            subject.name
        );
        assert_eq!(
            inputs[0],
            &Input::Pointer(PointerEvent::pressed(
                Point::new(12, 34),
                PointerButton::Primary
            )),
            "the {} backend forwards the pointer event unchanged",
            subject.name
        );
        assert_eq!(
            inputs[2],
            &Input::Key(KeyEvent::pressed("a")),
            "the {} backend forwards the key event unchanged",
            subject.name
        );
        assert_eq!(
            inputs[3],
            &Input::Text("Ex".to_owned()),
            "the {} backend forwards committed text unchanged",
            subject.name
        );
        assert_eq!(
            inputs[4],
            &Input::Ime(ImeEvent::preedit_at("ど", 1)),
            "the {} backend forwards an IME pre-edit as a pre-edit, not as committed text",
            subject.name
        );
        assert_eq!(
            inputs[5],
            &Input::Ime(ImeEvent::commit("域")),
            "the {} backend forwards the commit unchanged",
            subject.name
        );
        assert_eq!(
            inputs[6],
            &Input::Ime(ImeEvent::Cancelled),
            "the {} backend forwards a cancelled composition as a cancellation",
            subject.name
        );
        assert_eq!(
            record.len(),
            before + 8,
            "the {} backend must make no other call on the engine's behalf: the eight inputs and nothing else",
            subject.name
        );
    }
}

#[test]
fn the_capability_sets_differ_in_exactly_the_documented_ways() {
    let native = Harness::new("native");
    let texture = Harness::new("texture");
    let frame = Harness::new("frame");
    let native_caps = native.backend.capabilities();
    let texture_caps = texture.backend.capabilities();
    let frame_caps = frame.backend.capabilities();

    // The report the milestone asks the harness to produce.
    println!("== the harness reports every capability set (README.md, M0-05) ==");
    println!("native  (child view)  : {native_caps}");
    println!("texture (composited)  : {texture_caps}");
    println!("frame   (serialised)  : {frame_caps}");
    println!("native, in full:\n{}", native_caps.report());
    println!("texture, in full:\n{}", texture_caps.report());
    println!("frame, in full:\n{}", frame_caps.report());

    let documented: [(Capability, &str, &str, &str); 8] = [
        (Capability::GpuImport, "no", "yes", "no"),
        (Capability::Overlays, "no", "negotiated", "no"),
        (Capability::Video, "yes", "yes", "no"),
        (Capability::Hdr, "no", "negotiated", "no"),
        (Capability::Accessibility, "negotiated", "no", "no"),
        (Capability::DamageRects, "no", "yes", "yes"),
        (Capability::PerViewScale, "negotiated", "yes", "yes"),
        (Capability::InputProtocol, "no", "no", "yes"),
    ];
    for (capability, child_view, composited, serialised) in documented {
        assert_eq!(
            native_caps.support(capability).state(),
            child_view,
            "the child-view backend's answer for {} must be {child_view}",
            capability.name()
        );
        assert_eq!(
            texture_caps.support(capability).state(),
            composited,
            "the composited backend's answer for {} must be {composited}",
            capability.name()
        );
        assert_eq!(
            frame_caps.support(capability).state(),
            serialised,
            "the serialised-screen backend's answer for {} must be {serialised}",
            capability.name()
        );
    }

    // Each pair differs on the capabilities the specification says it does, and each pair
    // agrees on the rest: a backend that agreed about everything would make the set
    // decoration, and one that disagreed about something undocumented would make the
    // documentation wrong.
    let differing = |left: BackendCapabilities, right: BackendCapabilities| -> Vec<&'static str> {
        Capability::ALL
            .iter()
            .filter(|capability| {
                left.support(**capability).state() != right.support(**capability).state()
            })
            .map(|capability| capability.name())
            .collect()
    };
    assert_eq!(
        differing(native_caps, texture_caps),
        vec![
            "gpu-import",
            "overlays",
            "hdr",
            "accessibility",
            "damage-rects",
            "per-view-scale"
        ],
        "the child view and the composited backend must differ in exactly the documented \
         capabilities"
    );
    assert_eq!(
        differing(native_caps, frame_caps),
        vec![
            "video",
            "accessibility",
            "damage-rects",
            "per-view-scale",
            "input-protocol"
        ],
        "the child view and the serialised screen must differ in exactly the documented \
         capabilities: a screen with no window loses video and gains a damage report, a \
         per-view scale and the serialised input protocol"
    );
    assert_eq!(
        differing(texture_caps, frame_caps),
        vec!["gpu-import", "overlays", "video", "hdr", "input-protocol"],
        "the composited backend and the serialised screen must differ in exactly the \
         documented capabilities: the texture path keeps the GPU and video, and the screen \
         keeps the input protocol"
    );
    assert_ne!(
        native_caps, texture_caps,
        "two backends that agreed about everything would make the capability set decoration"
    );
    assert_ne!(texture_caps, frame_caps);
    assert_ne!(native_caps, frame_caps);
}

#[test]
fn a_capability_that_is_absent_is_reported_by_name_and_with_a_reason() {
    let native = Harness::new("native");
    let texture = Harness::new("texture");
    let native_caps = native.backend.capabilities();
    let texture_caps = texture.backend.capabilities();

    let child_view_reason = native_caps
        .missing(Capability::DamageRects)
        .expect("a child view has no damage rectangles, so the reason must be there");
    assert!(
        child_view_reason.contains("damage"),
        "the reason must name what is missing, got {child_view_reason:?}"
    );
    assert!(
        !native_caps.supports(Capability::DamageRects),
        "a caller must not be able to rely on a capability that is absent"
    );

    let composited_reason = texture_caps.missing(Capability::Accessibility).expect(
        "the composited backend cannot walk an accessibility tree, so the reason must be there",
    );
    assert!(
        composited_reason.contains("accessib"),
        "the reason must name what is missing, got {composited_reason:?}"
    );

    let native_absent: Vec<&'static str> = native_caps
        .absent()
        .map(|(capability, _)| capability.name())
        .collect();
    assert!(
        native_absent.contains(&"damage-rects") && native_absent.contains(&"gpu-import"),
        "the absent list must name every capability that is not a yes, got {native_absent:?}"
    );
    let texture_absent: Vec<&'static str> = texture_caps
        .absent()
        .map(|(capability, _)| capability.name())
        .collect();
    assert!(
        texture_absent.contains(&"accessibility"),
        "the absent list must name every capability that is not a yes, got {texture_absent:?}"
    );

    // The serialised-screen backend has the most absences of the three, and each one is a
    // sentence rather than a flag: a backend with no window says what that costs it.
    let serialised_caps = Harness::new("frame").backend.capabilities();
    let serialised_absent: Vec<&'static str> = serialised_caps
        .absent()
        .map(|(capability, _)| capability.name())
        .collect();
    assert_eq!(
        serialised_absent,
        vec!["gpu-import", "overlays", "video", "hdr", "accessibility"],
        "a screen with no window lacks exactly these and keeps the rest"
    );
    for (capability, reason) in serialised_caps.absent() {
        assert!(
            reason.len() > 40,
            "{} must come with a sentence that says what is missing, got {reason:?}",
            capability.name()
        );
    }
    for (capability, reason) in native_caps.absent() {
        assert!(
            reason.len() > 40,
            "{} must come with a sentence that says what is missing, got {reason:?}",
            capability.name()
        );
    }

    assert!(
        native_caps.to_string().contains("damage-rects=no"),
        "the one-line report must name the absent capability, got {native_caps}"
    );
    assert!(
        native_caps.report().contains("damage-rects: no -- "),
        "the full report must give the state and the reason, got:\n{}",
        native_caps.report()
    );
    assert!(
        texture_caps.report().contains("accessibility: no -- "),
        "the full report must give the state and the reason, got:\n{}",
        texture_caps.report()
    );
}

#[test]
fn a_backend_asked_for_something_it_cannot_do_fails_by_name() {
    let mut subject = Harness::new("native");
    let mut engine = subject.attach(MockEngine::new(scripted()));
    let frame = engine
        .take_frame(view())
        .expect("taking a frame succeeds")
        .expect("an attached view has a frame");

    let error = subject
        .backend
        .present(
            frame,
            rect(),
            scale(),
            Damage::rects([Rect::new(8, 8, Size::new(16, 16))]),
        )
        .expect_err("a child view has no damage contract, so rectangles must be refused");

    match &error {
        BackendError::Unsupported { capability, reason } => {
            assert_eq!(*capability, Capability::DamageRects);
            assert_eq!(
                Some(*reason),
                subject
                    .backend
                    .capabilities()
                    .missing(Capability::DamageRects),
                "the error and the capability report must be the same sentence"
            );
        }
        other => panic!("expected the damage capability to be named, got {other:?}"),
    }
    assert_eq!(error.missing_capability(), Some("damage-rects"));
    assert!(
        subject.surface.borrow().is_empty(),
        "a refused present must present nothing"
    );
    assert!(
        !engine
            .record()
            .entries()
            .iter()
            .any(|entry| matches!(entry, Received::RectChanged { .. })),
        "a refused present must not tell the engine anything either"
    );
}

#[test]
fn a_backend_with_no_engine_attached_says_so() {
    for mut subject in Harness::all() {
        let unattached = ViewId::new(99);
        assert!(!subject.backend.is_attached(unattached));

        let error = subject
            .backend
            .key(unattached, &KeyEvent::pressed("a"))
            .expect_err("there is no engine to forward a key to");
        assert_eq!(error, BackendError::NoEngine { view: unattached });
        assert!(
            error.to_string().contains("no engine attached to view 99"),
            "the {} backend's error must name the view, got {error}",
            subject.name
        );
        assert_eq!(
            error.missing_capability(),
            None,
            "a missing view is not a missing capability"
        );

        let frame = Frame::new(unattached, FrameSerial::new(1), Size::new(10, 10));
        assert_eq!(
            subject
                .backend
                .present(frame, rect(), scale(), Damage::Full)
                .expect_err("there is no engine to present for"),
            BackendError::NoEngine { view: unattached }
        );

        subject
            .backend
            .attach(
                view(),
                Box::new(MockEngine::new(scripted())),
                rect(),
                scale(),
            )
            .expect("a scripted engine attaches");
        subject
            .backend
            .destroy(view())
            .expect("destroying an attached view works");
        assert!(!subject.backend.is_attached(view()));
        assert_eq!(
            subject
                .backend
                .destroy(view())
                .expect_err("destroying it twice is not a success"),
            BackendError::NoEngine { view: view() }
        );
        assert!(
            subject.surface.borrow().is_empty(),
            "the {} backend presented nothing, because nothing was presented",
            subject.name
        );
    }
}

#[test]
fn an_engine_that_cannot_take_input_is_named_rather_than_ignored() {
    for mut subject in Harness::all() {
        let engine = subject.attach(MockEngine::with_capabilities(
            scripted(),
            without(EngineCapability::ForwardedInput),
        ));
        let error = subject
            .backend
            .key(view(), &KeyEvent::pressed("a"))
            .expect_err("the engine said it cannot take input, so the backend must refuse");

        match &error {
            BackendError::EngineCannot {
                engine: named,
                capability,
                reason,
            } => {
                assert_eq!(*named, "mock", "the error must name the engine");
                assert_eq!(*capability, EngineCapability::ForwardedInput);
                assert!(!reason.is_empty(), "the refusal must carry a reason");
            }
            other => panic!(
                "expected the {} backend to name the engine's missing capability, got {other:?}",
                subject.name
            ),
        }
        assert_eq!(error.missing_capability(), Some("forwarded-input"));
        assert_eq!(
            engine.record().inputs().count(),
            0,
            "the {} backend must not forward a key to an engine that cannot take one",
            subject.name
        );
    }
}

#[test]
fn an_engine_that_produces_no_frames_cannot_be_attached() {
    for mut subject in Harness::all() {
        let error = subject
            .backend
            .attach(
                view(),
                Box::new(MockEngine::with_capabilities(
                    scripted(),
                    without(EngineCapability::Frames),
                )),
                rect(),
                scale(),
            )
            .expect_err("a backend exists to present frames, so it refuses an engine without any");
        assert_eq!(error.missing_capability(), Some("frames"));
        assert!(
            !subject.backend.is_attached(view()),
            "a refused attach must leave the {} backend without the view",
            subject.name
        );
    }
}

#[test]
fn the_scripted_url_title_and_load_events_come_out_of_the_view_layer() {
    let url = "https://example.org/".to_owned();
    for mut subject in Harness::all() {
        let mut engine = subject.attach(MockEngine::new(scripted()));
        engine
            .navigate(view(), "https://example.org/")
            .expect("a scripted URL loads");

        let mut events = Vec::new();
        assert_eq!(
            subject.backend.poll_events(&mut events),
            4,
            "the {} backend must hand out every event the engine queued",
            subject.name
        );
        assert_eq!(
            events,
            vec![
                ViewEvent::LoadChanged {
                    view: view(),
                    state: LoadState::Started,
                    url: url.clone(),
                    error: None,
                },
                ViewEvent::UrlChanged {
                    view: view(),
                    url: url.clone(),
                },
                ViewEvent::TitleChanged {
                    view: view(),
                    title: "Example Domain".to_owned(),
                },
                ViewEvent::LoadChanged {
                    view: view(),
                    state: LoadState::Finished,
                    url: url.clone(),
                    error: None,
                },
            ],
            "the {} backend must pass the engine's events with their fields intact",
            subject.name
        );
        assert_eq!(
            events
                .iter()
                .map(ViewEvent::name)
                .collect::<Vec<&'static str>>(),
            vec![
                "view.load-changed",
                "view.url-changed",
                "view.title-changed",
                "view.load-changed"
            ],
            "the names are the protocol's, which is what the host puts in a message"
        );
        assert_eq!(
            subject.backend.poll_events(&mut events),
            0,
            "the {} backend delivers an event once",
            subject.name
        );
    }
}

#[test]
fn a_failed_load_carries_the_engines_reason_through_the_view_layer() {
    for mut subject in Harness::all() {
        let mut engine = subject.attach(MockEngine::new(scripted()));
        engine
            .navigate(view(), "https://example.org/gone")
            .expect("a scripted failure is a scripted navigation");

        let mut events = Vec::new();
        subject.backend.poll_events(&mut events);
        let last = events
            .last()
            .expect("a navigation reports at least one event");
        match last {
            ViewEvent::LoadChanged {
                view: event_view,
                state,
                url,
                error,
            } => {
                assert_eq!(*event_view, view());
                assert_eq!(*state, LoadState::Failed);
                assert_eq!(url, "https://example.org/gone");
                assert_eq!(
                    error.as_deref(),
                    Some("the fixture says this host does not resolve"),
                    "the {} backend must carry the engine's own reason, not invent one",
                    subject.name
                );
            }
            other => panic!("expected a failed load, got {other:?}"),
        }
        assert_eq!(last.name(), "view.load-changed");
    }
}

#[test]
fn resize_scale_and_focus_reach_the_engine_and_destroy_releases_it() {
    let smaller = Rect::from_size(Size::new(320, 180));
    for mut subject in Harness::all() {
        let engine = subject.attach(MockEngine::new(scripted()));

        subject
            .backend
            .resize(view(), smaller)
            .expect("a resize reaches the engine");
        subject
            .backend
            .scale(view(), Scale::ONE)
            .expect("a scale change reaches the engine");
        subject
            .backend
            .focus(view(), true)
            .expect("focus reaches the engine");

        let record = engine.record();
        let commands: Vec<&str> = record
            .entries()
            .iter()
            .filter_map(|entry| match entry {
                Received::RectChanged { .. } => Some("rect"),
                Received::Focused { .. } => Some("focused"),
                _ => None,
            })
            .collect();
        assert_eq!(
            commands,
            vec!["rect", "rect", "focused"],
            "the {} backend must tell the engine its rectangle and its focus",
            subject.name
        );
        assert_eq!(
            record.entries().iter().rev().find_map(|entry| match entry {
                Received::RectChanged { rect, scale, .. } => Some((*rect, *scale)),
                _ => None,
            }),
            Some((smaller, Scale::ONE)),
            "a scale change keeps the rectangle and a resize keeps the scale"
        );

        subject
            .backend
            .destroy(view())
            .expect("destroy releases the view");
        assert!(
            engine
                .record()
                .entries()
                .iter()
                .any(|entry| matches!(entry, Received::Detached { .. })),
            "the {} backend must tell the engine the view is gone",
            subject.name
        );
    }
}
