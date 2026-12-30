// anansi-view -- the display contract every engine view implements.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The display contract: what a view backend is, and what it may be asked to do
//! (README.md, the display backends; task M0-05).
//!
//! anansi puts a real engine's page inside one host window (README.md, the vision and design).
//! There are two ways to do that -- the engine owns a child view in the window's widget
//! stack (`native`), or the engine renders into a GPU texture the host composites
//! (`texture`) -- and a third for machines with no display (`frame`).  The host must not
//! know which one it has: it holds a [`ViewBackend`] and a capability set.  This crate
//! is that one contract, and the backends are its implementations.
//!
//! # What is here, and what is deliberately not
//!
//! - [`geometry`] and [`ids`]: the units and handles the contract is written in.
//! - [`frame`]: a [`Frame`], the [`Damage`] it reports, and the [`Surface`] a backend
//!   presents into -- including [`RecordingSurface`], which records every present so
//!   that a test (and the `frame` backend later) can assert what was presented.
//! - [`Capability`] and [`BackendCapabilities`]: what a backend can and cannot do, with
//!   a *name and a sentence* for everything that is absent (invariant 6, "capabilities,
//!   not assumptions").
//! - [`Engine`] and [`EngineCapabilities`]: the rendering half of a view, which a
//!   backend attaches and forwards input to.
//! - [`download`]: one download's report and the naming rule a page's suggestion
//!   goes through -- the value an engine adapter speaks and the host puts on the
//!   wire (M4-09).
//! - [`ViewBackend`]: attach, destroy, present, resize, scale, focus, forward input,
//!   report capabilities.
//!
//! Not here, on purpose: browser policy of any kind (buffers, tabs, modes, commands,
//! history, prompts -- those are the core's, invariant 4), any OS call (a `platform-*`
//! crate's), any toolkit or engine (the backends' and the adapters'), any pixel or HTML
//! handling (the engine's, invariant 1), and any runtime: this crate has no
//! dependencies at all, because the contract is types and traits and a contract that
//! needed a runtime would make every crate that speaks it carry one.
//!
//! # The two invariants the signatures enforce
//!
//! Invariant 2 ("no Lisp in the frame loop") and invariant 3 ("input has a fast path")
//! are not left to a backend's discipline.  [`ViewBackend`]'s input methods take one
//! event and return a [`Result`]; they accept no callback, no handler, no policy object,
//! and there is no method anywhere in this crate that reaches a core, an interpreter or a
//! command.  The only thing a backend can call from an input method is [`Engine`].  A
//! host that wanted Scheme on the input path would have to add a method to one of these
//! two traits, which every backend, every adapter and every test would see.
//!
//! # M0-05's seam, and the bodies that follow it
//!
//! `view-native` and `view-texture` implement [`ViewBackend`] and present into a
//! [`RecordingSurface`]; their capability sets are the ones README.md, the display backends
//! documents, and the harness in `view-native/tests/harness.rs` proves that both can be
//! attached, presented, fed input and interrogated through `Box<dyn ViewBackend>`.  The
//! CEF bodies (a child view, an imported texture), the `view-frame` backend (CDP
//! screencast) and the accessibility export are seams here and implementations there:
//! their owning tasks are named in each crate's module documentation, and no code path
//! in this crate pretends to render a page.
//!
//! # Example
//!
//! ```
//! use anansi_view::{BackendCapabilities, Capability, Damage, Support};
//!
//! // A backend answers every capability; a caller can see what is absent, by name.
//! let capabilities = BackendCapabilities::declare(|capability| match capability {
//!     Capability::DamageRects => Support::No { reason: "a child view repaints itself" },
//!     _ => Support::Yes,
//! });
//!
//! assert!(capabilities.supports(Capability::Video));
//! assert_eq!(capabilities.missing(Capability::DamageRects), Some("a child view repaints itself"));
//! assert!(capabilities.check_damage(&Damage::Full).is_ok());
//! assert!(capabilities.check_damage(&Damage::rects([])).is_err());
//! ```

#![deny(missing_docs)]
#![forbid(unsafe_code)]

pub mod backend;
pub mod bitmap;
pub mod capabilities;
pub mod download;
pub mod engine;
pub mod frame;
pub mod geometry;
pub mod ids;
pub mod input;
pub mod section36;

pub use backend::{Attachment, Attachments, BackendError, ViewBackend};
pub use bitmap::{Bitmap, BitmapError};
pub use capabilities::{BackendCapabilities, Capability, Support};
pub use download::{
    DOWNLOAD_DIR_VARIABLE, DownloadStatus, DownloadUpdate, FALLBACK_NAME, MAX_NAME_BYTES,
    download_directory, download_directory_from, safe_file_name, unique_download_path,
};
pub use engine::{
    EVENT_NAMES, Engine, EngineCapabilities, EngineCapability, EngineError, FindRequest, LoadState,
    ProxyConfig, RequestAction, RequestParty, RequestResource, RequestRule, StorageReport,
    TabDisposition, ViewEvent, device_size,
};
pub use frame::{Damage, Frame, Presented, RecordingSurface, Surface};
pub use geometry::{GeometryError, Point, Rect, Scale, Size};
pub use ids::{BufferId, FrameSerial, ViewId};
pub use input::{
    Cursor, ImeEvent, KeyEvent, KeyState, Modifiers, PointerAction, PointerButton, PointerEvent,
    ScrollEvent, ScrollPhase, WheelEvent,
};
pub use section36::Section36;
