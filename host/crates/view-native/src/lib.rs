// anansi-view-native -- the child-view display backend.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The `native` display backend: the engine owns a surface inside the host window
//! (README.md, the display backends; task M0-05).
//!
//! In this backend the engine is not given pixels to show; it is given a place to draw.
//! A CEF browser is created as a child of the host window, a WebKitGTK `WebView` is
//! packed into it, a `WKWebView` is added to its content view: the engine composes its
//! own page at its own resolution, the platform's window stack places it, and the host's
//! job is the rectangle, the scale and the input events.  The display backends call this the best
//! path and the default, and the roadmap's M0-11 bake-off is what chooses between it and
//! `texture` per platform with numbers.
//!
//! # What this crate does today, and what it is not
//!
//! It implements the whole of [`ViewBackend`] over a recording surface: attach, destroy,
//! present, resize, scale, focus, the six input paths, event polling, and a capability
//! set.  `present` tells the engine its rectangle, records the frame, the rectangle, the
//! scale and the damage into the surface, and returns the same record.  The capability
//! set is a child view's, as the display backends document it: no damage rectangles (the engine
//! repaints its own surface and tells the host nothing about which parts changed), video
//! yes, overlays no, and GPU import no because there is no texture for the host to
//! import -- the engine presents into its own surface.
//!
//! It is not a renderer and does not pretend to be one.  There is no CEF, no GTK and no
//! platform call in this crate, because M0-05 owes the *seam* and its proof and the engine
//! attachment arrives in M0-06.  What is honest today is that a scripted engine can be
//! attached, presented and driven through this backend exactly as it will be when the
//! real body exists, and that the parts that only a real engine can prove are reported as
//! capabilities rather than assumed.
//!
//! # TODO(M0-06): where the real body goes
//!
//! The engine adapter and this crate meet at three methods, and the CEF body fills them
//! in without changing the contract:
//!
//! - *attach*: create the CEF browser with a windowed parent (`CefWindowInfo::SetAsChild`
//!   on the host window's own handle) instead of only recording the rectangle, then tell
//!   the engine its rectangle and scale.  The window handle is the platform crate's to
//!   give and never appears in this crate's signatures.
//! - *present*: nothing to import.  A child view is already on screen; `present` stays
//!   the place where the engine is told its rectangle and where the host records that a
//!   frame happened, which is what the frame-pacing budget of M0-10 measures.
//! - *input*: the platform's own events arrive here and are handed to CEF's input calls
//!   (or WebKitGTK's) unchanged, because the engine's hit testing and its IME are what
//!   must see them.  That is invariant 3, and this crate is where it is structurally true.
//!
//! `view-texture`'s module documentation names the other half of the seam, and
//! `view-frame` (CDP screencast) is the third backend of the display backends and its own task.
//!
//! # What is never in this crate
//!
//! No browser policy (the modules: `view-native` "must never contain browser policy"), so
//! no buffer, tab, mode, command or current-view notion; no HTML, CSS or pixel handling
//! (invariant 1); no OS conditional (invariant 12 -- there is nothing here for one to
//! select, because the crate *is* one display path and its platform body will be the
//! platform crate's call); no `unsafe`; no thread; no path or environment.

#![deny(missing_docs)]
#![forbid(unsafe_code)]

use anansi_view::{
    Attachments, BackendCapabilities, BackendError, Capability, Damage, Engine, EngineCapability,
    Frame, ImeEvent, KeyEvent, PointerEvent, Presented, Rect, Scale, ScrollEvent, Support, Surface,
    ViewBackend, ViewEvent, ViewId, WheelEvent,
};

/// The backend's name, as [`ViewBackend::name`] and a report spell it.
pub const NAME: &str = "native";

/// A child-view display backend.
///
/// The surface is a type parameter because a real child view's surface and the recorder
/// this milestone presents into are both surfaces (see [`Surface`]): the host owns one of
/// these with its real surface, and the harness owns one with a recorder, and the backend
/// code in between is the same code.  Nothing in the trait's shape depends on which it is.
pub struct NativeBackend<S: Surface> {
    surface: S,
    views: Attachments,
    capabilities: BackendCapabilities,
}

impl<S: Surface> NativeBackend<S> {
    /// A backend that presents into `surface` and holds no views yet.
    #[must_use]
    pub fn new(surface: S) -> Self {
        Self {
            surface,
            views: Attachments::new(),
            capabilities: capabilities(),
        }
    }

    /// The surface this backend presents into.
    #[must_use]
    pub fn surface(&self) -> &S {
        &self.surface
    }

    /// The views attached here, for the host's own bookkeeping.
    #[must_use]
    pub fn views(&self) -> &Attachments {
        &self.views
    }
}

impl<S: Surface> ViewBackend for NativeBackend<S> {
    fn name(&self) -> &'static str {
        NAME
    }

    fn capabilities(&self) -> BackendCapabilities {
        self.capabilities
    }

    fn attach(
        &mut self,
        view: ViewId,
        engine: Box<dyn Engine>,
        rect: Rect,
        scale: Scale,
    ) -> Result<(), BackendError> {
        self.views.attach(view, engine, rect, scale)
    }

    fn destroy(&mut self, view: ViewId) -> Result<(), BackendError> {
        self.views.detach(view)
    }

    fn present(
        &mut self,
        frame: Frame,
        rect: Rect,
        scale: Scale,
        damage: Damage,
    ) -> Result<Presented, BackendError> {
        // A child view has no damage contract: it accepts "the whole rectangle" and
        // refuses rectangles by name (see `capability`), never quietly repainting.
        self.capabilities.check_damage(&damage)?;
        // The engine is told where it sits before the frame is recorded, so that its
        // next frame composes against the rectangle this one was presented into.
        self.views.set_rect(frame.view(), rect, scale)?;
        let presentation = Presented::new(&frame, rect, scale, damage);
        self.surface.present(&presentation);
        Ok(presentation)
    }

    fn resize(&mut self, view: ViewId, rect: Rect) -> Result<(), BackendError> {
        self.views.resize(view, rect)
    }

    fn scale(&mut self, view: ViewId, scale: Scale) -> Result<(), BackendError> {
        self.views.set_scale(view, scale)
    }

    fn focus(&mut self, view: ViewId, focused: bool) -> Result<(), BackendError> {
        self.views.set_focus(view, focused)
    }

    fn pointer(&mut self, view: ViewId, event: &PointerEvent) -> Result<(), BackendError> {
        self.views
            .get_mut(view)?
            .engine_for(EngineCapability::ForwardedInput)?
            .pointer(view, event)?;
        Ok(())
    }

    fn wheel(&mut self, view: ViewId, event: &WheelEvent) -> Result<(), BackendError> {
        self.views
            .get_mut(view)?
            .engine_for(EngineCapability::ForwardedInput)?
            .wheel(view, event)?;
        Ok(())
    }

    fn key(&mut self, view: ViewId, event: &KeyEvent) -> Result<(), BackendError> {
        // Invariant 3: the key goes to the engine, and there is nothing else in reach.
        self.views
            .get_mut(view)?
            .engine_for(EngineCapability::ForwardedInput)?
            .key(view, event)?;
        Ok(())
    }

    fn text(&mut self, view: ViewId, text: &str) -> Result<(), BackendError> {
        self.views
            .get_mut(view)?
            .engine_for(EngineCapability::ForwardedInput)?
            .text(view, text)?;
        Ok(())
    }

    fn ime(&mut self, view: ViewId, event: &ImeEvent) -> Result<(), BackendError> {
        self.views
            .get_mut(view)?
            .engine_for(EngineCapability::ForwardedInput)?
            .ime(view, event)?;
        Ok(())
    }

    fn scroll(&mut self, view: ViewId, event: &ScrollEvent) -> Result<(), BackendError> {
        self.views
            .get_mut(view)?
            .engine_for(EngineCapability::ForwardedInput)?
            .scroll(view, event)?;
        Ok(())
    }

    fn poll_events(&mut self, out: &mut Vec<ViewEvent>) -> usize {
        self.views.drain_events(out)
    }

    fn is_attached(&self, view: ViewId) -> bool {
        self.views.is_attached(view)
    }
}

/// The child-view backend's capability set, as README.md, the display backends define it.
#[must_use]
pub fn capabilities() -> BackendCapabilities {
    BackendCapabilities::declare(capability)
}

/// One child-view capability answer.
///
/// The `match` has no wildcard arm on purpose: a capability added to [`Capability`] is a
/// compile error here until this backend answers it, which is what keeps a capability
/// table from being a set of flags somebody forgot to update.  Every `No` and
/// `Negotiated` carries the sentence a report prints, so "what is absent" and "why" are
/// the same answer.
#[must_use]
pub fn capability(capability: Capability) -> Support {
    match capability {
        Capability::GpuImport => Support::No { reason: GPU_IMPORT },
        Capability::Overlays => Support::No { reason: OVERLAYS },
        Capability::Video => Support::Yes,
        Capability::Hdr => Support::No { reason: HDR },
        Capability::Accessibility => Support::Negotiated {
            reason: ACCESSIBILITY,
        },
        Capability::DamageRects => Support::No {
            reason: DAMAGE_RECTS,
        },
        Capability::PerViewScale => Support::Negotiated {
            reason: PER_VIEW_SCALE,
        },
        Capability::InputProtocol => Support::No {
            reason: INPUT_PROTOCOL,
        },
    }
}

/// Why a child view has no GPU import.
///
/// There is no texture to import: the engine composes into its own surface inside the
/// window, and the host never sees a pixel (README.md, the display backends name this backend's
/// whole advantage as "the engine owns its GPU surface").
const GPU_IMPORT: &str = concat!(
    "the engine presents into its own child surface, so the host never receives a ",
    "texture to import: being off the GPU-import path is this backend's design and its ",
    "performance advantage (README.md, the display backends)"
);

/// Why a child view cannot have overlays.
const OVERLAYS: &str = concat!(
    "a child view is a platform widget in the window's stack, so the host cannot draw ",
    "above the page without a second surface of its own; the overlay path belongs to the ",
    "composited backend, which owns the window (README.md, the display backends)"
);

/// Why a child view cannot present HDR itself.
const HDR: &str = concat!(
    "a child view's colour space belongs to the engine's own surface: the host never sees ",
    "the pixels, so it cannot present them in an HDR colour space of its own; the engine ",
    "may do so, and README.md, the engine capability matrix lists colour handling as per engine"
);

/// Why accessibility is negotiated rather than claimed.
const ACCESSIBILITY: &str = concat!(
    "the child view is the engine's own platform widget, so the page is in the platform's ",
    "accessibility tree to exactly the extent the engine exposes it (README.md, Section ",
    "3.6 lists the accessibility tree as per engine, and CEF's needs a runtime flag); the ",
    "host exports nothing of its own here, and claiming it would be a guess"
);

/// Why a child view has no damage rectangles.
const DAMAGE_RECTS: &str = concat!(
    "a child view has no damage contract with the host: the engine repaints its own ",
    "surface and reports nothing about which rectangles changed, so a caller may only ",
    "present the whole rectangle and this backend refuses a partial damage by name ",
    "instead of repainting everything that was not asked for"
);

/// Why per-view scale is negotiated.
const PER_VIEW_SCALE: &str = concat!(
    "a child view's scale follows the window's device scale, so two views in one window ",
    "cannot differ; a per-view scale means the engine's own zoom, which README.md, ",
    "the engine capability matrix lists per engine and which the CEF adapter brings with M0-06"
);

/// Why a child view speaks no input protocol.
const INPUT_PROTOCOL: &str = concat!(
    "input arrives as the platform's own events and is handed to the engine's input API ",
    "unchanged, which is faster and keeps the engine's hit testing authoritative ",
    "(README.md, invariant 3); the serialized input protocol the display backends define is the frame ",
    "backend's way in, and it belongs to view-frame"
);
