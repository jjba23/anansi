// anansi-view -- the display contract every engine view implements.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The backend contract: one trait, one error type, and the bookkeeping every
//! backend shares.
//!
//! README.md, the display backends give the contract in one paragraph: *"A `ViewBackend`
//! contract: attach/destroy a view and its engine; present a frame at a rectangle,
//! scale and damage; forward native input or, for `frame`, send it through the
//! engine's input protocol; resize and report capabilities.  The core sees a view and
//! a capability set, nothing else."*
//!
//! # Why input cannot take the long way round
//!
//! [`ViewBackend`]'s input methods take one event and return a [`Result`].  They do
//! not take a callback, a handler, a policy object or a generic action, and they have
//! no way to ask a caller what to do next.  The only method a backend can reach from
//! one of them is [`Engine`]'s, so a keystroke's path is backend, engine, page: there is
//! no second route to write by accident, and no place for a Lisp evaluation to be
//! inserted without changing this trait.  That is README.md, invariants 2 and 3 as a
//! property of the signatures.
//!
//! # Why `Attachment` and `Attachments` are here
//!
//! Two backends that agree about the contract disagree about their *surface* (a child
//! widget, a texture, a screenshot stream) and agree about everything else: which view
//! has which engine, telling the engine its rectangle, refusing a view that is not
//! attached, and draining events.  Keeping that in the contract crate instead of in
//! each backend is what makes the two backends comparable: the harness proves one
//! behaviour, not two copies of it.  What a backend owns is its surface and its
//! capability table, and that is where its real body goes.

use std::fmt;

use crate::capabilities::{BackendCapabilities, Capability, Support};
use crate::engine::{Engine, EngineCapability, EngineError, ViewEvent};
use crate::frame::{Damage, Frame, Presented};
use crate::geometry::{Rect, Scale};
use crate::ids::ViewId;
use crate::input::{ImeEvent, KeyEvent, PointerEvent, ScrollEvent, WheelEvent};

/// Why a backend refused a call.
///
/// Every variant names its subject, in the style of `platform-linux`'s services: an
/// empty refusal, or the word "unsupported", tells a user filing a report and the next
/// person implementing the backend nothing.  A caller that needs to know whether a
/// failure was a *missing capability* (because the IPC layer answers those with
/// `capability-missing`, README.md, the engine capability matrix) asks
/// [`BackendError::missing_capability`] instead of matching variants itself.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum BackendError {
    /// This backend has no engine attached for this view.
    ///
    /// It is the answer to every call about a view that was never attached, that was
    /// already destroyed, or that belongs to another backend: a view id is the host's
    /// handle and a backend only knows the ones it was given.
    NoEngine {
        /// The view the caller named.
        view: ViewId,
    },
    /// This view already has an engine attached.
    AlreadyAttached {
        /// The view that is already attached.
        view: ViewId,
    },
    /// This backend cannot do what was asked, and the reason is its own capability
    /// sentence.
    Unsupported {
        /// Which backend capability is missing.
        capability: Capability,
        /// What is missing, in one sentence -- the same sentence
        /// [`BackendCapabilities::missing`] gives for it.
        reason: &'static str,
    },
    /// The attached engine says it cannot do what was asked.
    ///
    /// The backend asks the engine's own capability set *before* forwarding, so this is
    /// a refusal the host can report as a degradation (invariant 6) rather than an
    /// engine error it has to interpret.
    EngineCannot {
        /// The engine, as [`Engine::name`] spells it.
        engine: &'static str,
        /// Which engine capability is missing.
        capability: EngineCapability,
        /// What the engine needs, in one sentence -- the same sentence the engine's own
        /// capability set gave.
        reason: &'static str,
    },
    /// The engine refused, in its own words.
    Engine(EngineError),
}

impl BackendError {
    /// The missing capability, when this failure is one.
    ///
    /// The name is kebab-case and comes from [`Capability::name`] or
    /// [`EngineCapability::name`], so the host can carry it into a
    /// `capability-missing` error without a second spelling.  `None` means the failure
    /// was not about a capability.
    #[must_use]
    pub fn missing_capability(&self) -> Option<&'static str> {
        match self {
            Self::Unsupported { capability, .. } => Some(capability.name()),
            Self::EngineCannot { capability, .. } => Some(capability.name()),
            Self::NoEngine { .. } | Self::AlreadyAttached { .. } | Self::Engine(_) => None,
        }
    }
}

impl fmt::Display for BackendError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NoEngine { view } => write!(
                formatter,
                "this backend has no engine attached to {view}, so there is nothing to present into or forward to"
            ),
            Self::AlreadyAttached { view } => write!(
                formatter,
                "{view} already has an engine attached; destroy it first, so that two engines cannot both believe they own the same surface"
            ),
            Self::Unsupported { capability, reason } => {
                write!(formatter, "this backend cannot {capability}: {reason}")
            }
            Self::EngineCannot {
                engine,
                capability,
                reason,
            } => write!(
                formatter,
                "the {engine} engine cannot {capability}: {reason}"
            ),
            Self::Engine(error) => write!(formatter, "{error}"),
        }
    }
}

impl std::error::Error for BackendError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Engine(error) => Some(error),
            Self::NoEngine { .. }
            | Self::AlreadyAttached { .. }
            | Self::Unsupported { .. }
            | Self::EngineCannot { .. } => None,
        }
    }
}

impl From<EngineError> for BackendError {
    fn from(error: EngineError) -> Self {
        Self::Engine(error)
    }
}

/// One view attached to a backend: its engine, its rectangle, its scale and its focus.
///
/// The rectangle and the scale are held here as well as in the engine because the host
/// asks the backend for them between presents (a resize that arrived before the next
/// frame) and because the backend is the side that refuses a call about a view it does
/// not have.  The engine is the authority on what it renders; this is the authority on
/// where the view is.
pub struct Attachment {
    view: ViewId,
    engine: Box<dyn Engine>,
    rect: Rect,
    scale: Scale,
    focused: bool,
}

impl Attachment {
    /// The view this attachment is for.
    #[must_use]
    pub const fn view(&self) -> ViewId {
        self.view
    }

    /// The view's rectangle, in logical points.
    #[must_use]
    pub const fn rect(&self) -> Rect {
        self.rect
    }

    /// The scale the view is presented at.
    #[must_use]
    pub const fn scale(&self) -> Scale {
        self.scale
    }

    /// Whether the view has the keyboard focus.
    #[must_use]
    pub const fn focused(&self) -> bool {
        self.focused
    }

    /// The engine, for reading its capability set or its name.
    #[must_use]
    pub fn engine(&self) -> &dyn Engine {
        self.engine.as_ref()
    }

    /// The engine, if it advertises `capability`.
    ///
    /// This is the check every forwarding method makes before it forwards: the backend
    /// asks the engine what it can do (invariant 6) and the failure names the engine and
    /// the capability instead of forwarding a call the engine would have to refuse.
    pub fn engine_for(
        &mut self,
        capability: EngineCapability,
    ) -> Result<&mut dyn Engine, BackendError> {
        match self.engine.capabilities().support(capability) {
            Support::Yes => Ok(self.engine.as_mut()),
            Support::Negotiated { reason } | Support::No { reason } => {
                Err(BackendError::EngineCannot {
                    engine: self.engine.name(),
                    capability,
                    reason,
                })
            }
        }
    }

    /// Tell the engine its rectangle and scale, and record them.
    ///
    /// `resize`, `scale` and `present` all end here, so there is one place that decides
    /// what the engine is told and one place that holds what the backend believes.  The
    /// engine is told first and the record is written after it accepts: a backend whose
    /// bookkeeping said a frame was presented into a rectangle the engine refused to
    /// hear about would be reporting something that did not happen.
    pub fn set_rect(&mut self, rect: Rect, scale: Scale) -> Result<(), BackendError> {
        let view = self.view;
        self.engine_for(EngineCapability::Frames)?
            .set_view_rect(view, rect, scale)?;
        self.rect = rect;
        self.scale = scale;
        Ok(())
    }

    /// Tell the engine whether the view has focus, and record it.
    pub fn set_focus(&mut self, focused: bool) -> Result<(), BackendError> {
        let view = self.view;
        self.engine.focus(view, focused)?;
        self.focused = focused;
        Ok(())
    }
}

impl fmt::Debug for Attachment {
    /// The view, the engine's name and where it is -- never the engine's own debug
    /// output, which a real adapter's would make enormous.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("Attachment")
            .field("view", &self.view)
            .field("engine", &self.engine.name())
            .field("rect", &self.rect)
            .field("scale", &self.scale)
            .field("focused", &self.focused)
            .finish()
    }
}

/// The views one backend holds.
///
/// A window may hold several (a split is two views in one window, README.md, the tabs), so this is a small list and not a single slot; lookups are by [`ViewId`] and a
/// view that is not here is [`BackendError::NoEngine`].  A backend owns one of these and
/// its surface; everything else about it is this type's job.
#[derive(Debug, Default)]
pub struct Attachments {
    views: Vec<Attachment>,
}

impl Attachments {
    /// No views attached, which is what a backend starts with.
    #[must_use]
    pub const fn new() -> Self {
        Self { views: Vec::new() }
    }

    /// Attach `engine` to `view`, whose rectangle is `rect` at `scale`.
    ///
    /// Three refusals, each named: a view that is already attached
    /// ([`BackendError::AlreadyAttached`]), an engine that cannot produce frames (no
    /// backend here exists for a view that renders nothing, and the engine's own
    /// sentence says so), and whatever the engine itself refuses.  The engine is only
    /// asked to attach after the first two, so a refused attach leaves no half-attached
    /// view behind.
    pub fn attach(
        &mut self,
        view: ViewId,
        mut engine: Box<dyn Engine>,
        rect: Rect,
        scale: Scale,
    ) -> Result<(), BackendError> {
        if self.is_attached(view) {
            return Err(BackendError::AlreadyAttached { view });
        }
        match engine.capabilities().support(EngineCapability::Frames) {
            Support::Yes => {}
            Support::Negotiated { reason } | Support::No { reason } => {
                return Err(BackendError::EngineCannot {
                    engine: engine.name(),
                    capability: EngineCapability::Frames,
                    reason,
                });
            }
        }
        engine.attach(view, rect, scale)?;
        self.views.push(Attachment {
            view,
            engine,
            rect,
            scale,
            focused: false,
        });
        Ok(())
    }

    /// Destroy `view`'s engine and forget the view.
    pub fn detach(&mut self, view: ViewId) -> Result<(), BackendError> {
        self.get_mut(view)?.engine.destroy(view)?;
        self.views.retain(|attachment| attachment.view != view);
        Ok(())
    }

    /// The attachment for `view`.
    pub fn get(&self, view: ViewId) -> Result<&Attachment, BackendError> {
        self.views
            .iter()
            .find(|attachment| attachment.view == view)
            .ok_or(BackendError::NoEngine { view })
    }

    /// The attachment for `view`, mutably.
    pub fn get_mut(&mut self, view: ViewId) -> Result<&mut Attachment, BackendError> {
        self.views
            .iter_mut()
            .find(|attachment| attachment.view == view)
            .ok_or(BackendError::NoEngine { view })
    }

    /// Whether `view` has an engine attached here.
    #[must_use]
    pub fn is_attached(&self, view: ViewId) -> bool {
        self.views.iter().any(|attachment| attachment.view == view)
    }

    /// How many views are attached.
    #[must_use]
    pub fn len(&self) -> usize {
        self.views.len()
    }

    /// Whether no view is attached.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.views.is_empty()
    }

    /// Move `view` to `rect`, keeping its scale.
    pub fn resize(&mut self, view: ViewId, rect: Rect) -> Result<(), BackendError> {
        let scale = self.get(view)?.scale;
        self.get_mut(view)?.set_rect(rect, scale)
    }

    /// Present `view` at `scale`, keeping its rectangle.
    pub fn set_scale(&mut self, view: ViewId, scale: Scale) -> Result<(), BackendError> {
        let rect = self.get(view)?.rect;
        self.get_mut(view)?.set_rect(rect, scale)
    }

    /// Give or take `view`'s keyboard focus.
    pub fn set_focus(&mut self, view: ViewId, focused: bool) -> Result<(), BackendError> {
        self.get_mut(view)?.set_focus(focused)
    }

    /// Tell `view`'s engine its rectangle and scale and record them, which is what a
    /// present does before it presents.
    pub fn set_rect(&mut self, view: ViewId, rect: Rect, scale: Scale) -> Result<(), BackendError> {
        self.get_mut(view)?.set_rect(rect, scale)
    }

    /// Ask every attached engine for its queued events.
    ///
    /// The order is the order the views were attached, and within a view the order the
    /// engine queued them; a caller that needs more order than that needs a sequence
    /// number, and the protocol has none.
    pub fn drain_events(&mut self, out: &mut Vec<ViewEvent>) -> usize {
        let mut drained = 0;
        for attachment in &mut self.views {
            drained += attachment.engine.drain_events(out);
        }
        drained
    }
}

/// What a display backend is.
///
/// One implementation per display path (README.md, the display backends: `native`, `texture`,
/// `frame`), and this trait is the whole of what the host may assume about one.  It is
/// object-safe so that the host holds `Box<dyn ViewBackend>` and the harness can drive
/// two backends through the same hand.
///
/// A backend must never contain browser policy (the modules: `view-native` and
/// `view-texture` "must never contain browser policy", "must never know about modes").
/// There is nothing here for it to contain: no buffers, no tabs, no current view, no
/// commands, and no way to ask the core anything.
pub trait ViewBackend {
    /// The backend's name as the user sees it: `"native"`, `"texture"`, `"frame"`.
    fn name(&self) -> &'static str;

    /// What this backend can present, and what it cannot (invariant 6).
    ///
    /// It is a plain value and not a `&self` borrow of a table, so a caller can copy it
    /// into a report or an IPC message and print it later without holding the backend.
    fn capabilities(&self) -> BackendCapabilities;

    /// Show `view`'s engine here.
    ///
    /// The engine is moved in and never returned: from this point the only ways to it
    /// are this trait's methods.  A backend may refuse before it takes ownership (an
    /// engine that cannot produce frames, a view that is already attached) and the
    /// refusals are named.
    fn attach(
        &mut self,
        view: ViewId,
        engine: Box<dyn Engine>,
        rect: Rect,
        scale: Scale,
    ) -> Result<(), BackendError>;

    /// Destroy the view and release what the backend holds for it.
    fn destroy(&mut self, view: ViewId) -> Result<(), BackendError>;

    /// Present `frame` into `rect` at `scale`, changing `damage`.
    ///
    /// The frame names its view, so the rectangle and the frame cannot disagree about
    /// which view is being presented.  The engine is told the rectangle before the
    /// frame is shown, the surface is told what was shown, and the returned value is
    /// the same record the surface kept: a caller cannot be told one thing while the
    /// surface got another.
    fn present(
        &mut self,
        frame: Frame,
        rect: Rect,
        scale: Scale,
        damage: Damage,
    ) -> Result<Presented, BackendError>;

    /// The view's rectangle changed.
    fn resize(&mut self, view: ViewId, rect: Rect) -> Result<(), BackendError>;

    /// The view's scale changed, which is what a window moving to a HiDPI display does.
    fn scale(&mut self, view: ViewId, scale: Scale) -> Result<(), BackendError>;

    /// The view gained or lost the keyboard focus.
    fn focus(&mut self, view: ViewId, focused: bool) -> Result<(), BackendError>;

    /// The pointer did something in the view: straight to the engine (invariant 3).
    fn pointer(&mut self, view: ViewId, event: &PointerEvent) -> Result<(), BackendError>;

    /// The wheel turned in the view: straight to the engine.
    fn wheel(&mut self, view: ViewId, event: &WheelEvent) -> Result<(), BackendError>;

    /// A key went down or up in the view: straight to the engine.
    ///
    /// An *unbound* key is the engine's (invariant 3).  A key the compiled keymap binds
    /// to a command is routed by the input router before it gets here, which is why this
    /// method takes a key and not a decision.
    fn key(&mut self, view: ViewId, event: &KeyEvent) -> Result<(), BackendError>;

    /// `text` was committed in the view: straight to the engine.
    fn text(&mut self, view: ViewId, text: &str) -> Result<(), BackendError>;

    /// The input method did something in the view: straight to the engine.
    fn ime(&mut self, view: ViewId, event: &ImeEvent) -> Result<(), BackendError>;

    /// The view was scrolled: straight to the engine.
    fn scroll(&mut self, view: ViewId, event: &ScrollEvent) -> Result<(), BackendError>;

    /// Append the events the attached engines queued to `out`, and answer how many.
    ///
    /// `Ok(0)` is the normal answer between two paints and when nothing is attached:
    /// "no news" is not a failure.
    fn poll_events(&mut self, out: &mut Vec<ViewEvent>) -> usize;

    /// Whether `view` has an engine attached here.
    fn is_attached(&self, view: ViewId) -> bool;
}
