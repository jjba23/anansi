// anansi-view-texture -- the composited display backend.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The `texture` display backend: the host owns the window and composites the engine's
//! frames (README.md, the display backends; task M0-05).
//!
//! In this backend the engine renders off-screen and hands the host a GPU texture -- CEF's
//! off-screen rendering, a Servo texture, a WebView2 visual -- and the host draws that
//! texture into its own surface at the view's rectangle.  The display backends calls it the
//! portable fallback and M0-11 is where the two backends are compared and a default is
//! chosen per platform with numbers.
//!
//! # What this crate does today, and what it is not
//!
//! It implements the whole of [`ViewBackend`] over a recording surface, with the
//! composited backend's capability set: GPU import yes (there is a texture to import),
//! damage rectangles yes (the host composites, so it can repaint a corner), per-view
//! scale yes (each view's texture can be scaled on its own), HDR *negotiated* (whether a
//! surface is HDR depends on the compositor and on the colour space the engine's frames
//! carry, and this build chooses neither), overlays negotiated for the same reason, and
//! accessibility no -- the engine's tree has to be exported through the host, because
//! there is no platform widget for an accessibility client to walk.
//!
//! `present` tells the engine its rectangle, records the frame, the rectangle, the scale
//! and the damage into the surface, and returns the same record.  The damage is honoured,
//! not accepted politely: this backend's capability set claims damage rectangles, so a
//! partial damage is recorded as the rectangles it named.
//!
//! It is not a renderer and does not pretend to be one.  There is no CEF, no GPU context
//! and no toolkit in this crate, because M0-05 owes the *seam* and its proof and the
//! engine attachment arrives in M0-06.
//!
//! # TODO(M0-06): where the real body goes
//!
//! - *attach*: acquire the surface and the texture this view will draw into (for CEF,
//!   windowless rendering with `OnPaint` and shared textures), which is the only step
//!   that can fail to acquire a GPU resource and therefore the only one that reports it;
//! - *present*: import the engine's frame into the host's surface, honouring the damage
//!   rectangles as the clip, and present the composite.  Until then the frame is recorded
//!   with the same fields the real path will use, which is why the harness can assert
//!   them;
//! - *input*: forward the platform's events into the engine's off-screen input API, in the
//!   same shape the `native` backend forwards them (invariant 3 holds in both).
//!
//! ADR-044 records where the first real composite landed, and it did not land here: the
//! window is a process of its own (ADR-043), so the host writes each engine frame into a
//! page surface and the window imports it.  This crate is still the in-process
//! `ViewBackend` seam M0-05 promised; a task that unifies the two does so behind a
//! decision, not by moving a file.
//!
//! The accessibility export is a seam of its own and not this backend's: it belongs to
//! the host's a11y module (README.md, the modules), which is why this backend reports the
//! capability as *no* with that reason rather than pretending the tree is walkable.
//! `view-native`'s documentation names the other half of M0-06's seam, and `view-frame`
//! (CDP screencast / screenshots, the backend that speaks the engine's input protocol) is
//! the third backend of the display backends and its own task.
//!
//! # What is never in this crate
//!
//! No browser policy and no knowledge of modes (the modules: `view-texture` "must never
//! know about modes"), so no buffer, tab, mode, command or current-view notion; no HTML,
//! CSS or pixel handling (invariant 1); no OS conditional (invariant 12); no `unsafe`; no
//! thread; no path or environment.

#![deny(missing_docs)]
#![forbid(unsafe_code)]

use anansi_view::{
    Attachments, BackendCapabilities, BackendError, Capability, Damage, Engine, EngineCapability,
    Frame, ImeEvent, KeyEvent, PointerEvent, Presented, Rect, Scale, ScrollEvent, Support, Surface,
    ViewBackend, ViewEvent, ViewId, WheelEvent,
};

/// The backend's name, as [`ViewBackend::name`] and a report spell it.
pub const NAME: &str = "texture";

/// A composited display backend.
///
/// The surface is a type parameter for the same reason it is in the `native` backend: the
/// recorder this milestone presents into and the GPU surface M0-06 acquires are both
/// surfaces, and the backend code between them does not change.
pub struct TextureBackend<S: Surface> {
    surface: S,
    views: Attachments,
    capabilities: BackendCapabilities,
}

impl<S: Surface> TextureBackend<S> {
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

impl<S: Surface> ViewBackend for TextureBackend<S> {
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
        // This backend composites, so it can honour the damage it is given; the check is
        // the same one every backend makes, and here it passes with rectangles.
        self.capabilities.check_damage(&damage)?;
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

/// The composited backend's capability set, as README.md, the display backends define it.
#[must_use]
pub fn capabilities() -> BackendCapabilities {
    BackendCapabilities::declare(capability)
}

/// One composited-backend capability answer.
///
/// The `match` has no wildcard arm on purpose, exactly as in `view-native`: a capability
/// added to [`Capability`] is a compile error here until this backend answers it.  The
/// differences from `view-native` are the documented ones and they are deliberate -- the
/// composited path owns the window's surface, so it can import, composite, scale and
/// repaint a corner, and it pays for that by having no platform widget for an
/// accessibility client to walk.
#[must_use]
pub fn capability(capability: Capability) -> Support {
    match capability {
        Capability::GpuImport => Support::Yes,
        Capability::Overlays => Support::Negotiated { reason: OVERLAYS },
        Capability::Video => Support::Yes,
        Capability::Hdr => Support::Negotiated { reason: HDR },
        Capability::Accessibility => Support::No {
            reason: ACCESSIBILITY,
        },
        Capability::DamageRects => Support::Yes,
        Capability::PerViewScale => Support::Yes,
        Capability::InputProtocol => Support::No {
            reason: INPUT_PROTOCOL,
        },
    }
}

/// Why overlays are negotiated.
const OVERLAYS: &str = concat!(
    "the host composites the view's texture, so it can draw above it; whether an overlay ",
    "lands above the page's own compositing depends on what the engine puts in its frames, ",
    "which the CEF adapter settles with M0-06 -- so this is negotiated and not claimed"
);

/// Why HDR is negotiated.
const HDR: &str = concat!(
    "an HDR presentation needs an HDR surface from the compositor and frames that carry ",
    "their colour space, and this build chooses neither: the capability is real on this ",
    "path and unproven until M0-06 hands a real surface over, so it is reported as ",
    "negotiated and a caller may not rely on it"
);

/// Why accessibility is absent.
const ACCESSIBILITY: &str = concat!(
    "the composited backend has no platform widget for an accessibility client to walk, ",
    "so the engine's tree has to be exported through the host; that export belongs to the ",
    "host's a11y module (README.md, the modules) and does not exist yet, and a page ",
    "nobody can read is a capability this backend does not have"
);

/// Why this backend speaks no input protocol.
const INPUT_PROTOCOL: &str = concat!(
    "input arrives as the platform's own events and goes into the engine's off-screen ",
    "input API, the same shape the native backend forwards it in (README.md, invariant ",
    "3); the serialized input protocol the display backends define is the frame backend's way in, and it ",
    "belongs to view-frame"
);
