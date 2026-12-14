// anansi-engine-chromium-cef -- the shared engine bitmap, re-exported.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Chromium's frame pixels are the shared engine output type.
//!
//! CEF's off-screen renderer hands `OnPaint` a premultiplied BGRA buffer, the same
//! layout WebKitGTK's snapshot uses, so the type moved to `anansi_view::Bitmap` when
//! the second engine arrived: the host can take pixels from either adapter without
//! naming a CEF type.  The names stay here because the Chromium adapter's public
//! surface has spelled them this way since M0-06.

pub use anansi_view::{Bitmap, BitmapError};
