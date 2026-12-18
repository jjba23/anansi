// anansi-view-frame -- the frame backend's own path, with no display server.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! What the `frame` backend does when there is no display server (README.md, the display backends; task M6-04's first slice, issue #4).
//!
//! `view-native/tests/harness.rs` proves the three backends through one trait object;
//! these are the claims that hold only on this path -- it attaches and presents with no
//! window at all, it keeps a per-view rectangle and scale, it forwards every one of the
//! serialised input protocol's six events (with all three IME phases) in order, and its
//! serialised screen is a file whose lines name the view, the frame serial and the
//! rectangle.  Nothing here opens a display, a toolkit or a socket: the crate has none to
//! open, which is the whole point of the backend.

use std::cell::RefCell;
use std::fs;
use std::path::{Path, PathBuf};
use std::rc::Rc;

use anansi_engine_mock::{Input, MockEngine, Page, Received, Script};
use anansi_view::{
    Capability, Damage, Engine, ImeEvent, KeyEvent, Point, PointerButton, PointerEvent,
    RecordingSurface, Rect, Scale, ScrollEvent, Size, ViewBackend, ViewId, WheelEvent,
};
use anansi_view_frame::{FrameBackend, INPUT_PROTOCOL, NAME, Screencast, capabilities, capability};

/// The view every test drives.
fn view() -> ViewId {
    ViewId::new(1)
}

/// The rectangle the tests present into: 640 by 360 logical points.
fn rect() -> Rect {
    Rect::from_size(Size::new(640, 360))
}

/// The scenario: one page that loads.
fn scripted() -> Script {
    Script::new().with_page(Page::new("https://example.org/", "Example Domain"))
}

/// A backend, plus the handle on the recorder it presents into.
fn backend() -> (
    FrameBackend<Rc<RefCell<RecordingSurface>>>,
    Rc<RefCell<RecordingSurface>>,
) {
    let surface = RecordingSurface::shared();
    (FrameBackend::new(surface.clone()), surface)
}

/// What this backend claims, as README.md, the display backends document the `frame` path.
///
/// Five capabilities are absent or negotiated, all of them for the reason that this
/// backend has no window: it is the serialised-screen path, and the table says so instead
/// of leaving a caller to discover it (invariant 6).
const DOCUMENTED: [(Capability, &str); 8] = [
    (Capability::GpuImport, "no"),
    (Capability::Overlays, "no"),
    (Capability::Video, "no"),
    (Capability::Hdr, "no"),
    (Capability::Accessibility, "no"),
    (Capability::DamageRects, "yes"),
    (Capability::PerViewScale, "yes"),
    (Capability::InputProtocol, "yes"),
];

/// The shortest reason that could name a missing piece, as the other backends' tests ask.
const SHORTEST_USEFUL_REASON: usize = 40;

#[test]
fn a_view_attaches_and_presents_its_engines_frame_with_no_display() {
    let (mut backend, surface) = backend();
    assert_eq!(backend.name(), NAME, "the backend is called `frame`");

    let mut engine = MockEngine::new(scripted());
    backend
        .attach(view(), Box::new(engine.clone()), rect(), Scale::ONE)
        .expect("a scripted engine attaches to a backend with no window");

    // The engine has a frame for the view it was attached to, and presenting it records
    // the whole presentation -- which is the only thing "present" can be proved to do
    // when there is no display to look at.
    let frame = engine
        .take_frame(view())
        .expect("taking a frame succeeds")
        .expect("an attached view has a frame");
    assert_eq!(frame.serial().to_string(), "frame 1");
    let damage = Damage::rects([
        Rect::new(0, 0, Size::new(64, 36)),
        Rect::new(64, 36, Size::new(64, 36)),
    ]);
    let presented = backend
        .present(frame, rect(), Scale::ONE, damage.clone())
        .expect("a backend with no window still presents");

    assert_eq!(
        Some(&presented),
        surface.borrow().last(),
        "the surface records exactly the presentation the caller was handed"
    );
    assert_eq!(presented.view, view());
    assert_eq!(presented.serial, frame.serial());
    assert_eq!(presented.size, Size::new(640, 360));
    assert_eq!(presented.rect, rect());
    assert_eq!(presented.scale, Scale::ONE);
    assert_eq!(
        presented.damage, damage,
        "a serialised screen carries the rectangles it was given, not a whole repaint"
    );

    // The present told the engine where the view is, which is what a real frame path has
    // to do before the engine's next frame composes against it.
    let told = engine
        .record()
        .entries()
        .iter()
        .rev()
        .find_map(|entry| match entry {
            Received::RectChanged { rect, scale, .. } => Some((*rect, *scale)),
            _ => None,
        });
    assert_eq!(told, Some((rect(), Scale::ONE)));
}

#[test]
fn a_resize_and_a_per_view_scale_reach_the_engine_and_size_the_next_frame() {
    let (mut backend, surface) = backend();
    let mut engine = MockEngine::new(scripted());
    backend
        .attach(view(), Box::new(engine.clone()), rect(), Scale::ONE)
        .expect("the scripted engine attaches");
    let _ = engine
        .take_frame(view())
        .expect("taking a frame succeeds")
        .expect("an attached view has a frame");

    let half = Rect::new(0, 0, Size::new(320, 180));
    backend
        .resize(view(), half)
        .expect("a resize reaches the engine on this path too");
    backend
        .scale(view(), Scale::new(2.0).expect("2.0 is a scale"))
        .expect("this backend scales one view on its own");

    let commands: Vec<&str> = engine
        .record()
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
        vec!["rect", "rect"],
        "the resize and the scale each tell the engine where the view is"
    );
    assert_eq!(
        engine
            .record()
            .entries()
            .iter()
            .rev()
            .find_map(|entry| match entry {
                Received::RectChanged { rect, scale, .. } => Some((*rect, *scale)),
                _ => None,
            }),
        Some((half, Scale::new(2.0).expect("2.0 is a scale"))),
        "a resize keeps the scale and a scale change keeps the rectangle"
    );

    // The engine now renders the smaller view at twice the density, and the presentation
    // records the rectangle in points beside the frame's size in device pixels.
    engine
        .navigate(view(), "https://example.org/")
        .expect("a scripted URL loads");
    let frame = engine
        .take_frame(view())
        .expect("taking a frame succeeds")
        .expect("the load queued a frame");
    assert_eq!(
        frame.size(),
        Size::new(640, 360),
        "the engine renders the view at the scale it was told"
    );
    let presented = backend
        .present(
            frame,
            half,
            Scale::new(2.0).expect("2.0 is a scale"),
            Damage::Full,
        )
        .expect("the frame presents at the new scale");
    assert_eq!(presented.rect, half);
    assert_eq!(presented.size, Size::new(640, 360));
    assert_eq!(
        surface.borrow().presentations().len(),
        1,
        "the attach frame was taken, not presented, so there is one present"
    );
}

#[test]
fn every_serialised_input_event_reaches_the_engine_in_order() {
    let (mut backend, _surface) = backend();
    let engine = MockEngine::new(scripted());
    backend
        .attach(view(), Box::new(engine.clone()), rect(), Scale::ONE)
        .expect("the scripted engine attaches");
    let before = engine.record().len();

    // The serialised input protocol, one message of each kind: this backend has no window
    // to take a native event from, so these messages *are* its input path.
    let pointer = PointerEvent::pressed(Point::new(12, 34), PointerButton::Primary);
    let wheel = WheelEvent::new(0, -1);
    let key = KeyEvent::pressed("a");
    let preedit = ImeEvent::preedit_at("ど", 1);
    let commit = ImeEvent::commit("域");
    let scroll = ScrollEvent::changed(0.0, 12.5);

    backend
        .pointer(view(), &pointer)
        .expect("a pointer event is accepted");
    backend
        .wheel(view(), &wheel)
        .expect("a wheel event is accepted");
    backend.key(view(), &key).expect("a key event is accepted");
    backend.text(view(), "Ex").expect("text is accepted");
    backend
        .ime(view(), &preedit)
        .expect("an IME pre-edit is accepted");
    backend
        .ime(view(), &commit)
        .expect("an IME commit is accepted");
    backend
        .ime(view(), &ImeEvent::Cancelled)
        .expect("an IME cancellation is accepted");
    backend
        .scroll(view(), &scroll)
        .expect("a scroll gesture is accepted");

    let record = engine.record();
    let inputs: Vec<&Input> = record.inputs().collect();
    assert_eq!(
        inputs.iter().map(|input| input.name()).collect::<Vec<_>>(),
        vec![
            "pointer", "wheel", "key", "text", "ime", "ime", "ime", "scroll"
        ],
        "every input reaches the engine, in the order it was sent"
    );
    assert_eq!(
        inputs[0],
        &Input::Pointer(pointer),
        "the pointer event is forwarded unchanged"
    );
    assert_eq!(inputs[1], &Input::Wheel(wheel));
    assert_eq!(inputs[2], &Input::Key(key));
    assert_eq!(
        inputs[3],
        &Input::Text("Ex".to_owned()),
        "committed text is forwarded unchanged"
    );
    assert_eq!(
        inputs[4],
        &Input::Ime(preedit),
        "the pre-edit reaches the engine as a pre-edit, not as committed text"
    );
    assert_eq!(inputs[5], &Input::Ime(commit));
    assert_eq!(
        inputs[6],
        &Input::Ime(ImeEvent::Cancelled),
        "a cancelled composition is forwarded as a cancellation, so the engine can clear it"
    );
    assert_eq!(inputs[7], &Input::Scroll(scroll));
    assert_eq!(
        record.len(),
        before + 8,
        "the backend makes no other call on the engine's behalf: the eight events and nothing else"
    );
}

#[test]
fn a_screencast_writes_one_line_per_present_naming_the_view_the_frame_and_the_rectangle() {
    let directory = TemporaryDirectory::new("screencast");
    let path = directory.path().join("screen.log");
    let mut backend = FrameBackend::new(Screencast::create(&path).expect("the screencast opens"));
    let mut engine = MockEngine::new(scripted());
    backend
        .attach(view(), Box::new(engine.clone()), rect(), Scale::ONE)
        .expect("the scripted engine attaches");

    let first = engine
        .take_frame(view())
        .expect("taking a frame succeeds")
        .expect("an attached view has a frame");
    backend
        .present(first, rect(), Scale::ONE, Damage::Full)
        .expect("the first frame presents");
    engine
        .navigate(view(), "https://example.org/")
        .expect("a scripted URL loads");
    let second = engine
        .take_frame(view())
        .expect("taking a frame succeeds")
        .expect("the load queued a frame");
    backend
        .present(second, rect(), Scale::ONE, Damage::Full)
        .expect("the second frame presents");

    backend
        .surface_mut()
        .flush()
        .expect("the screencast flushes what it was given");
    assert_eq!(backend.surface().written(), 2);
    assert!(
        backend.surface().failure().is_none(),
        "no line failed to be written"
    );

    let written = fs::read_to_string(&path).expect("the screencast is readable");
    assert_eq!(
        written,
        "view 1 frame 1 640x360 at 0,0 640x360 1x\nview 1 frame 2 640x360 at 0,0 640x360 1x\n",
        "a line is the presentation: the view, the frame serial, the frame's size, the \
         rectangle in points and the scale"
    );
    for line in written.lines() {
        assert!(
            line.starts_with("view 1 frame "),
            "the view and serial: {line}"
        );
        assert!(line.contains("at 0,0 640x360"), "the rectangle: {line}");
    }
}

#[test]
fn the_frame_capability_table_is_the_documented_one() {
    let set = capabilities();
    for (capability, answer) in DOCUMENTED {
        assert_eq!(
            set.support(capability).state(),
            answer,
            "the frame backend's answer for {} must be {answer}",
            capability.name()
        );
    }

    // The backend reports the crate's table, and the crate's table answers every
    // capability: a capability added to the contract is a compile error here until it is
    // answered, which is what keeps a table from being a set of flags.
    let backend = FrameBackend::new(RecordingSurface::new());
    for each in Capability::ALL {
        assert_eq!(backend.capabilities().support(each), capability(each));
    }

    let absent: Vec<(Capability, &'static str)> = set.absent().collect();
    assert_eq!(
        absent.len(),
        5,
        "five answers are no, so five capabilities come with a sentence: {absent:?}"
    );
    for (capability, reason) in absent {
        assert!(
            reason.len() > SHORTEST_USEFUL_REASON,
            "{} must say what is missing and why, got {reason:?}",
            capability.name()
        );
    }
    assert!(
        set.missing(Capability::Accessibility)
            .is_some_and(|reason| reason.contains("accessib")),
        "the accessibility answer must name what is missing"
    );
    assert!(
        set.missing(Capability::GpuImport)
            .is_some_and(|reason| reason.contains("texture")),
        "a backend without a surface must say where the texture path is instead"
    );
    assert!(
        set.report().contains("input-protocol: yes"),
        "the serialised input protocol is this backend's way in, and the report says so"
    );
    assert!(
        INPUT_PROTOCOL.contains("serialised input protocol")
            && INPUT_PROTOCOL.contains("this backend's way in"),
        "the sentence behind that yes must say why it is this backend's and not the other \
         two's, got {INPUT_PROTOCOL:?}"
    );
    assert!(
        set.missing(Capability::DamageRects).is_none()
            && set.missing(Capability::PerViewScale).is_none()
            && set.missing(Capability::InputProtocol).is_none(),
        "damage rectangles, per-view scale and the input protocol are this backend's three \
         yeses, and every other capability is a named absence"
    );
}

/// A directory removed when the test ends, however it ends.
struct TemporaryDirectory(PathBuf);

impl TemporaryDirectory {
    /// A fresh directory under the system's temporary root.
    fn new(name: &str) -> Self {
        let path = std::env::temp_dir().join(format!(
            "anansi-view-frame-{name}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .expect("the clock is after 1970")
                .subsec_nanos()
        ));
        fs::create_dir_all(&path).expect("a temporary directory");
        Self(path)
    }

    /// The directory's path.
    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TemporaryDirectory {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
