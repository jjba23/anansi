// anansi-view-frame -- the serialised-screen display backend.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The `frame` display backend: anansi where there is no display server (README.md,
//! The display backends; task M6-04, issue #4).
//!
//! README.md, the display backends give the third display path one row -- *"headless engine, CDP
//! screencast or screenshots"* -- one performance word -- *"functional only"* -- and one
//! purpose: CI, SSH and the fallback.  It is the backend that runs where there is no
//! compositor to own a window and no GPU surface to import: a build machine, a remote
//! shell, a server that has to answer "what does the page look like?" without a display.
//! The engine still renders, and nothing here changes that (invariant 1: the engine
//! renders).  What changes is where the *presentation* goes: not into a child widget and
//! not into a texture, but into a serialised screen.
//!
//! # What this crate does today, and what it is not
//!
//! [`FrameBackend`] implements the whole of [`ViewBackend`] over [`Attachments`], exactly
//! as `view-native` and `view-texture` do: attach, destroy, present, resize, scale,
//! focus, the six input paths, event polling, and a capability table with an answer and a
//! sentence for every capability.  [`Screencast`] is its surface: one line per
//! [`Presented`], written through that value's [`std::fmt::Display`] implementation into a
//! buffered file.  The file is the serialised screen -- what a CI job keeps beside a failed
//! run, what an SSH client can read over a slow link -- and it is a real surface and not a
//! stub: it is the only surface in this tree a person can open with an editor afterwards.
//!
//! It is not a CDP client, and it does not speak CDP.  The honest name for what this crate
//! is today is *the seam plus a real surface*: a scripted (or, later, a real) engine can be
//! attached, presented, resized, scaled, focused and driven through this backend by the
//! same code that will drive it when the CDP body exists, and everything that only a real
//! engine can prove is a capability with a sentence rather than an assumption.
//!
//! # TODO(M6-04): where the real body goes
//!
//! Three methods, and the contract does not change when they grow bodies:
//!
//! - *attach*: ask the engine for a screencast session (`Page.startScreencast`, or a
//!   screenshot poll on an engine that has no screencast) and keep the session beside the
//!   view.  That is the step that can fail to acquire a stream, so it is the step that
//!   reports it, by name.
//! - *present*: acknowledge the frame the engine sent and write the presentation into the
//!   surface.  A screencast is back-pressured by acknowledgements -- an engine that is
//!   never acked stops painting -- so the ack belongs here, next to the record of what was
//!   presented, and never in a second path.
//! - *input*: send each event through the engine's serialised input protocol (`Input.
//!   dispatchMouseEvent` and its siblings).  There is no platform event loop here to take
//!   a native event from, which is why this backend is the one the display backends and ADR-034 name
//!   as the backend that speaks the protocol.  The event still goes to the engine and
//!   nowhere else, so invariant 3 (input has a fast path) holds on this path too.
//!
//! The screenshot half of M6-04 -- writing a PNG or a BMP for `view.command save-page` --
//! already lives in the host's CEF adapter and is not this crate's: a screenshot is a
//! *product* the engine makes on request, a screencast is a *stream* a backend consumes.
//!
//! # The capability table, and why each answer is the honest one
//!
//! Invariant 6 says capabilities, not assumptions, so every answer below is written down
//! with its sentence in the constants at the foot of this file, and [`capability`] is a
//! `match` with no wildcard arm.
//!
//! - **frames, damage rectangles, per-view scale**: yes.  Presenting frames is what a
//!   backend is for -- `Attachments::attach` refuses an engine without that capability --
//!   and a `Presented` carries the rectangle, the scale and the damage, so the stream can
//!   name exactly what changed and two views can be scaled differently.  Nothing about the
//!   serialised screen forces the whole rectangle, and pretending otherwise would cost the
//!   caller a repaint it did not need.
//! - **input protocol**: yes, and it is this backend's defining capability.  With no window
//!   there is no native event to forward: input arrives as the serialised protocol and is
//!   handed to the engine unchanged.
//! - **GPU import**: no.  There is no window and no GPU surface; the stream is lines, not
//!   textures, and invariant 1 forbids this crate from copying pixels around to fake one.
//! - **overlays**: no.  An overlay is something drawn above the page *in the same window*,
//!   and this backend has no window to draw in.
//! - **video**: no.  A serialised screen is one line per presentation: it can prove a view
//!   changed, and it cannot show a moving picture, because no pixel ever reaches this crate.
//! - **HDR**: no.  There is no surface to present into and therefore no colour space to
//!   present in; the stream is text.
//! - **accessibility**: no, and the reason says why rather than leaving it implied.  A
//!   capability is what *this backend* presents, and this backend presents lines in a file;
//!   the page's tree is the engine's export and reaches a client through `view.command
//!   accessibility-tree`, which the host forwards (`anansi-host`'s `browser` module) and
//!   which ADR-021 and M7-03 own.  Marking it yes here would make `--doctor` claim that a
//!   CI stream is screen-reader accessible, which is precisely the invisible degradation
//!   invariant 6 exists to prevent.
//!
//! # The surface is a file, so a failure is named
//!
//! [`Presented`] is a value and a file is not: opening one can fail, and writing into one
//! can fail later.  So [`Screencast::create`] answers a `std::io::Result` whose error names
//! the path it could not open -- "the missing frame backend is a named refusal, not a
//! crash" -- and a write that fails mid-stream is kept, reported once by
//! [`Screencast::flush`], and never raised into the frame loop (the same rule
//! `anansi-view`'s [`Surface`] documents: a surface is acquired before it is presented
//! into, so the frame loop has no error path).
//!
//! # What is never in this crate
//!
//! No browser policy and no knowledge of modes (the modules: `view-frame` "must never be
//! the normal path", and it knows nothing to be normal about), so no buffer, tab, mode,
//! command or current-view notion; no HTML, CSS or pixel handling (invariant 1); no
//! screenshot encoding, which the engine does; no display server, toolkit or engine
//! binding; no OS conditional (invariant 12 -- there is nothing here for one to select);
//! no `unsafe`; no thread; no environment variable and no configuration.  The one path this
//! crate touches is the one its caller hands to [`Screencast::create`].

#![deny(missing_docs)]
#![forbid(unsafe_code)]

pub mod screencast;

pub use screencast::Screencast;

use anansi_view::{
    Attachments, BackendCapabilities, BackendError, Capability, Damage, Engine, EngineCapability,
    Frame, ImeEvent, KeyEvent, PointerEvent, Presented, Rect, Scale, ScrollEvent, Support, Surface,
    ViewBackend, ViewEvent, ViewId, WheelEvent,
};

/// The backend's name, as [`ViewBackend::name`] and a report spell it.
pub const NAME: &str = "frame";

/// A display backend for machines with no display server.
///
/// The surface is a type parameter for the same reason it is in the other two backends:
/// the [`Screencast`] this crate ships, a recorder a test reads and a future surface that
/// writes a real screencast are all surfaces, and the backend code between them does not
/// change.
pub struct FrameBackend<S: Surface> {
    surface: S,
    views: Attachments,
    capabilities: BackendCapabilities,
}

impl<S: Surface> FrameBackend<S> {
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

    /// The surface, mutably, because a caller has to be able to *finish* it.
    ///
    /// [`Screencast`] is a buffered file: the lines exist when they are flushed and not
    /// before, and the backend owns the only handle.  Handing a second handle out instead
    /// (a shared cell, a channel) would mean the surface had two writers for one file,
    /// which is worse than one more accessor.
    pub fn surface_mut(&mut self) -> &mut S {
        &mut self.surface
    }

    /// The views attached here, for the host's own bookkeeping.
    #[must_use]
    pub fn views(&self) -> &Attachments {
        &self.views
    }
}

impl<S: Surface> ViewBackend for FrameBackend<S> {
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
        // A serialised screen carries the damage it was given, so a partial damage is
        // honoured (see `capability`); the check is the same one every backend makes.
        self.capabilities.check_damage(&damage)?;
        // The engine is told where the view is before the frame is recorded, so that its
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
        // The serialised input protocol's first message: it reaches the engine and
        // nothing else (invariant 3).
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

/// The frame backend's capability set, as README.md, the display backends define it.
#[must_use]
pub fn capabilities() -> BackendCapabilities {
    BackendCapabilities::declare(capability)
}

/// One frame-backend capability answer.
///
/// The `match` has no wildcard arm on purpose, exactly as in `view-native` and
/// `view-texture`: a capability added to [`Capability`] is a compile error here until this
/// backend answers it.  The answers differ from the other two backends in the documented
/// ways and they are deliberate -- a serialised screen honours a rectangle, a scale and a
/// damage report, and pays for that by having no window, no texture, no video and no place
/// for an accessibility client to attach.
#[must_use]
pub fn capability(capability: Capability) -> Support {
    match capability {
        Capability::GpuImport => Support::No { reason: GPU_IMPORT },
        Capability::Overlays => Support::No { reason: OVERLAYS },
        Capability::Video => Support::No { reason: VIDEO },
        Capability::Hdr => Support::No { reason: HDR },
        Capability::Accessibility => Support::No {
            reason: ACCESSIBILITY,
        },
        Capability::DamageRects => Support::Yes,
        Capability::PerViewScale => Support::Yes,
        Capability::InputProtocol => Support::Yes,
    }
}

/// Why a serialised screen has no GPU import.
const GPU_IMPORT: &str = concat!(
    "there is no window and no GPU surface on this path: the stream is a line per ",
    "presented frame, not a texture, and invariant 1 keeps this crate out of the pixel ",
    "business; importing a texture is what `texture` exists for"
);

/// Why a serialised screen cannot have overlays.
const OVERLAYS: &str = concat!(
    "an overlay is something drawn above the page in the same window, and this backend ",
    "has no window: its whole surface is a stream of presentation lines, so an overlay ",
    "would need a second stream and a second meaning for the same frame -- the overlay ",
    "path belongs to the backends that own a window (README.md, the display backends)"
);

/// Why a serialised screen cannot present video.
const VIDEO: &str = concat!(
    "video needs the engine's own painted surface at the engine's own rate, and no pixel ",
    "ever reaches this crate: one line per presentation can prove that a view changed, and ",
    "it cannot show a moving picture, so a caller is told rather than shown a black pane"
);

/// Why a serialised screen cannot present HDR.
const HDR: &str = concat!(
    "there is no surface to present into and so no colour space to present in: the ",
    "serialised screen is text (a view, a frame, a size, a rectangle, a scale), and a ",
    "high-dynamic-range presentation needs a compositor's surface, which is the `texture` ",
    "path's negotiated capability and neither of this backend's"
);

/// Why accessibility is absent rather than claimed.
const ACCESSIBILITY: &str = concat!(
    "a capability is what this backend presents, and this backend presents lines in a file: ",
    "there is no window for an accessibility client to attach to.  The page's tree is the ",
    "engine's own export and reaches a client through `view.command accessibility-tree`, ",
    "which the host forwards and which ADR-021 and M7-03 own -- so claiming it here would ",
    "tell `--doctor` that a CI stream is screen-reader accessible, which is the invisible ",
    "degradation invariant 6 forbids"
);

/// Why this backend speaks the serialised input protocol, and it is the only one that does.
///
/// A `yes` has no room for a reason in a [`BackendCapabilities`] table -- only absence
/// carries a sentence -- so the sentence that answers *why* this backend is the one that
/// speaks the protocol is a public constant here instead: the crate's contract, readable by
/// a caller (and asserted by this crate's tests) rather than a comment nobody can quote.
pub const INPUT_PROTOCOL: &str = concat!(
    "with no window there is no native event to forward, so input arrives as the ",
    "serialised input protocol -- a pointer, wheel, key, text, IME or scroll message from ",
    "the client on the other end of the stream -- and this backend's six input methods are ",
    "that protocol, handed to the engine unchanged so that the engine's hit testing stays ",
    "authoritative (invariant 3).  It is the answer README.md, the display backends and ADR-034 ",
    "give: the serialised input protocol is this backend's way in, and the CDP `Input.*` ",
    "transport of the real body is M6-04's"
);
