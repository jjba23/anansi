// anansi-view-texture -- the composited backend's frame path, on its own.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! What the composited backend does with the frames and rectangles it is given, asserted
//! against the scripted double rather than against a browser (README.md, the testing and CI chapter:
//! engine tests assert semantics, not pixels).
//!
//! `view-native/tests/harness.rs` proves the pair; these are the claims that hold only on
//! this path -- it honours damage rectangles, it keeps a separate rectangle and scale per
//! view, and two views in one backend do not share either.

use std::cell::RefCell;
use std::rc::Rc;

use anansi_engine_mock::{MockEngine, Page, Script};
use anansi_view::{Damage, Engine, RecordingSurface, Rect, Scale, Size, ViewBackend, ViewId};
use anansi_view_texture::TextureBackend;

/// The scenario: one page that loads.
fn scripted() -> Script {
    Script::new().with_page(Page::new("https://example.org/", "Example Domain"))
}

/// A backend, plus the handle on the surface it presents into.
fn backend() -> (
    TextureBackend<Rc<RefCell<RecordingSurface>>>,
    Rc<RefCell<RecordingSurface>>,
) {
    let surface = RecordingSurface::shared();
    (TextureBackend::new(surface.clone()), surface)
}

#[test]
fn a_composited_view_honours_the_damage_rectangles_it_is_given() {
    let (mut backend, surface) = backend();
    let view = ViewId::new(1);
    let rect = Rect::from_size(Size::new(640, 360));
    let mut engine = MockEngine::new(scripted());
    backend
        .attach(view, Box::new(engine.clone()), rect, Scale::ONE)
        .expect("the scripted engine attaches");

    let frame = engine
        .take_frame(view)
        .expect("taking a frame succeeds")
        .expect("an attached view has a frame");
    let damage = Damage::rects([
        Rect::new(0, 0, Size::new(64, 36)),
        Rect::new(64, 36, Size::new(64, 36)),
    ]);
    let presented = backend
        .present(frame, rect, Scale::ONE, damage.clone())
        .expect("a composited backend presents damage rectangles");

    assert_eq!(
        presented.damage, damage,
        "the backend must present the damage it was given, not the whole rectangle"
    );
    assert_eq!(
        surface
            .borrow()
            .last()
            .map(|recorded| recorded.damage.clone()),
        Some(damage),
        "the surface records what was presented, so a test can see the rectangles"
    );
}

#[test]
fn a_per_view_scale_reaches_the_engine_and_scales_the_next_frame() {
    let (mut backend, surface) = backend();
    let view = ViewId::new(1);
    let rect = Rect::from_size(Size::new(640, 360));
    let mut engine = MockEngine::new(scripted());
    backend
        .attach(view, Box::new(engine.clone()), rect, Scale::ONE)
        .expect("the scripted engine attaches");
    let _ = engine
        .take_frame(view)
        .expect("taking a frame succeeds")
        .expect("an attached view has a frame");

    let doubled = Scale::new(2.0).expect("2.0 is a scale");
    backend
        .scale(view, doubled)
        .expect("this backend can scale one view on its own");
    engine
        .navigate(view, "https://example.org/")
        .expect("a scripted URL loads");
    let frame = engine
        .take_frame(view)
        .expect("taking a frame succeeds")
        .expect("the load queued a frame");

    assert_eq!(
        frame.size(),
        Size::new(1280, 720),
        "the engine now renders the view at the scale it was told"
    );
    let presented = backend
        .present(frame, rect, doubled, Damage::Full)
        .expect("the frame presents at the new scale");
    assert_eq!(presented.scale, doubled);
    assert_eq!(presented.size, Size::new(1280, 720));
    assert_eq!(
        surface.borrow().presentations().len(),
        1,
        "the attach frame was taken, not presented, so there is one present"
    );
}

#[test]
fn two_views_in_one_backend_keep_their_own_rectangles() {
    let (mut backend, surface) = backend();
    let left = ViewId::new(1);
    let right = ViewId::new(2);
    let left_rect = Rect::new(0, 0, Size::new(320, 180));
    let right_rect = Rect::new(320, 0, Size::new(320, 180));
    let mut left_engine = MockEngine::new(scripted());
    let mut right_engine = MockEngine::new(scripted());

    backend
        .attach(left, Box::new(left_engine.clone()), left_rect, Scale::ONE)
        .expect("the first view attaches");
    backend
        .attach(
            right,
            Box::new(right_engine.clone()),
            right_rect,
            Scale::ONE,
        )
        .expect("a second view may share the backend: a split is two views in one window");

    let left_frame = left_engine
        .take_frame(left)
        .expect("taking a frame succeeds")
        .expect("an attached view has a frame");
    let right_frame = right_engine
        .take_frame(right)
        .expect("taking a frame succeeds")
        .expect("an attached view has a frame");
    backend
        .present(left_frame, left_rect, Scale::ONE, Damage::Full)
        .expect("the left view presents");
    backend
        .present(right_frame, right_rect, Scale::ONE, Damage::Full)
        .expect("the right view presents");

    let recorded = surface.borrow();
    assert_eq!(recorded.for_view(left).count(), 1);
    assert_eq!(recorded.for_view(right).count(), 1);
    assert_eq!(
        recorded
            .for_view(left)
            .next()
            .map(|presented| presented.rect),
        Some(left_rect)
    );
    assert_eq!(
        recorded
            .for_view(right)
            .next()
            .map(|presented| presented.rect),
        Some(right_rect)
    );
    assert_eq!(
        backend.views().len(),
        2,
        "the backend's own bookkeeping knows both views"
    );
}
