// anansi-engine-webkit -- the page-owned input method context (M7-04).
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! A `WebKitInputMethodContext` the engine drives from outside, so a pre-edit is drawn
//! in the page and a commit lands in the focused field.
//!
//! WebKitGTK 6.0 has no call that draws an uncommitted composition from outside the
//! widget: ADR-075 measured that and named the gap.  It does have the *extension point*
//! the embedder's own input method uses: `WebKitWebView::input-method-context`
//! ([`webkit_web_view_set_input_method_context`]) takes a [`WebKitInputMethodContext`]
//! whose `get_preedit` virtual function returns the text being composed and whose
//! `committed` signal WebKit inserts.  We implement that context in Rust over WebKit's
//! own GObject class (the `webkit6` crate exposes the type but no subclassing helper,
//! so this module registers a plain GObject subtype with `g_type_register_static_simple`)
//! and drive it from the engine contract's [`ImeEvent`](anansi_view::ImeEvent):
//!
//! - `ImeEvent::Preedit { text, cursor }` sets the context's pre-edit and emits
//!   `preedit-started` (once) and `preedit-changed`; WebKit draws the pre-edit in the
//!   focused editable element, with the cursor at `cursor`;
//! - `ImeEvent::Commit { text }` ends any pre-edit and emits `committed`, which WebKit
//!   inserts into the focused element;
//! - `ImeEvent::Cancelled` clears the pre-edit and emits `preedit-finished`.
//!
//! `set_enable_preedit` is WebKit's own answer about whether an editable element with
//! a pre-edit is focused: a pre-edit asked for while it is false is remembered but not
//! shown, and a commit falls back to WebKit's `InsertText` editing command so a
//! caller that commits without a focused field keeps the behaviour the probe proved
//! before this context existed (ADR-075).

use std::ffi::{CString, c_char, c_void};
use std::ptr;
use std::sync::OnceLock;

use gtk4::glib::{self, gobject_ffi, translate::from_glib_full};
use webkit6::ffi;
use webkit6::prelude::WebViewExt as _;

/// The qdata key under which one context's [`ImeData`] lives.
const DATA_KEY: &std::ffi::CStr = c"anansi-ime-data";

/// One context's pre-edit state, owned by the GObject through its qdata.
#[derive(Default)]
struct ImeData {
    /// The pre-edit text as UTF-8, or `None` when there is none.
    preedit: Option<CString>,
    /// The cursor's offset inside the pre-edit, in characters.
    cursor: u32,
    /// Whether WebKit says a pre-edit can be shown (an editable element is focused).
    enabled: bool,
    /// Whether a pre-edit has been announced with `preedit-started`.
    active: bool,
}

/// The data of the context at `context`, if it is one of ours.
///
/// # Safety
///
/// `context` must be a live `WebKitInputMethodContext` this module created; every
/// caller is a virtual function or method of such an object on the GTK main thread.
unsafe fn data(context: *mut ffi::WebKitInputMethodContext) -> Option<&'static mut ImeData> {
    let pointer = unsafe { gobject_ffi::g_object_get_data(context.cast(), DATA_KEY.as_ptr()) };
    if pointer.is_null() {
        None
    } else {
        Some(unsafe { &mut *pointer.cast::<ImeData>() })
    }
}

/// `get_preedit`: the text and cursor WebKit draws in the page.
unsafe extern "C" fn get_preedit(
    context: *mut ffi::WebKitInputMethodContext,
    text: *mut *mut c_char,
    underlines: *mut *mut glib::ffi::GList,
    cursor: *mut u32,
) {
    let Some(data) = (unsafe { data(context) }) else {
        return;
    };
    if !text.is_null() {
        let pointer = data
            .preedit
            .as_ref()
            .map_or(c"".as_ptr(), |preedit| preedit.as_ptr());
        unsafe {
            *text = glib::ffi::g_strdup(pointer);
        }
    }
    if !underlines.is_null() {
        unsafe {
            *underlines = ptr::null_mut();
        }
    }
    if !cursor.is_null() {
        unsafe {
            *cursor = data.cursor;
        }
    }
}

/// `set_enable_preedit`: WebKit says whether an editable element can show a pre-edit.
///
/// A pre-edit that arrived before the element was focused is shown as soon as it is
/// allowed, so a caller whose focus and composition arrive together does not lose the
/// first frame of the composition to the order of the two calls.
unsafe extern "C" fn set_enable_preedit(context: *mut ffi::WebKitInputMethodContext, enabled: i32) {
    let Some(data) = (unsafe { data(context) }) else {
        return;
    };
    data.enabled = enabled != 0;
    if data.enabled && !data.active && data.preedit.is_some() {
        data.active = true;
        unsafe {
            emit(context, "preedit-started", &[]);
            emit(context, "preedit-changed", &[]);
        }
    }
}

/// Emit one signal of the context at `context` (a `WebKitInputMethodContext`).
///
/// # Safety
///
/// `context` must be a live context this module created, called on the GTK main thread.
unsafe fn emit(
    context: *mut ffi::WebKitInputMethodContext,
    signal: &str,
    args: &[&dyn glib::prelude::ToValue],
) {
    use glib::prelude::ObjectExt as _;
    use glib::translate::from_glib_none;
    let object: glib::Object =
        unsafe { from_glib_none(context.cast::<glib::gobject_ffi::GObject>()) };
    let _: () = object.emit_by_name(signal, args);
}

/// `filter_key_event`: the page's keys travel ADR-045's wire, not this context, so the
/// context never consumes a toolkit key event.
unsafe extern "C" fn filter_key_event(
    _context: *mut ffi::WebKitInputMethodContext,
    _event: *mut gtk4::gdk::ffi::GdkEvent,
) -> i32 {
    0
}

/// `notify_focus_in`: no state to keep; WebKit already reports focus through
/// `set_enable_preedit`.
unsafe extern "C" fn notify_focus_in(_context: *mut ffi::WebKitInputMethodContext) {}

/// `notify_focus_out`: as [`notify_focus_in`].
unsafe extern "C" fn notify_focus_out(_context: *mut ffi::WebKitInputMethodContext) {}

/// `notify_cursor_area`: the pre-edit is drawn by WebKit at the field's own caret, so
/// the area it reports is not needed here.
unsafe extern "C" fn notify_cursor_area(
    _context: *mut ffi::WebKitInputMethodContext,
    _x: i32,
    _y: i32,
    _width: i32,
    _height: i32,
) {
}

/// `notify_surrounding`: the context composes from the engine's `ImeEvent`s and does
/// not ask the page for surrounding text.
unsafe extern "C" fn notify_surrounding(
    _context: *mut ffi::WebKitInputMethodContext,
    _text: *const c_char,
    _length: u32,
    _cursor_index: u32,
    _selection_index: u32,
) {
}

/// `reset`: WebKit dropped the composition; forget the pre-edit without inventing a
/// commit.
unsafe extern "C" fn reset(context: *mut ffi::WebKitInputMethodContext) {
    if let Some(data) = unsafe { data(context) } {
        data.preedit = None;
        data.cursor = 0;
        data.active = false;
    }
}

/// Install the virtual functions on the class WebKit inherited from.
unsafe extern "C" fn class_init(class: glib::ffi::gpointer, _data: glib::ffi::gpointer) {
    // SAFETY: `class` points at a `WebKitInputMethodContextClass` GObject allocates for
    // this type, whose parent class is WebKit's own; writing the virtual function slots
    // is what registering a subtype means.
    let klass = unsafe { &mut *class.cast::<ffi::WebKitInputMethodContextClass>() };
    klass.set_enable_preedit = Some(set_enable_preedit);
    klass.get_preedit = Some(get_preedit);
    klass.filter_key_event = Some(filter_key_event);
    klass.notify_focus_in = Some(notify_focus_in);
    klass.notify_focus_out = Some(notify_focus_out);
    klass.notify_cursor_area = Some(notify_cursor_area);
    klass.notify_surrounding = Some(notify_surrounding);
    klass.reset = Some(reset);
}

/// The registered subtype of WebKit's input method context, registered once.
fn context_type() -> glib::ffi::GType {
    static TYPE: OnceLock<glib::ffi::GType> = OnceLock::new();
    *TYPE.get_or_init(|| {
        // SAFETY: both calls are GLib's documented type registration pair; the parent
        // type is WebKit's and the class and instance sizes come from its own query, so
        // the subclass adds no fields and merely fills the virtual slots in `class_init`.
        unsafe {
            let parent = ffi::webkit_input_method_context_get_type();
            let mut query = std::mem::zeroed::<gobject_ffi::GTypeQuery>();
            gobject_ffi::g_type_query(parent, &mut query);
            gobject_ffi::g_type_register_static_simple(
                parent,
                c"AnansiInputMethodContext".as_ptr(),
                query.class_size,
                Some(class_init),
                query.instance_size,
                None,
                0,
            )
        }
    })
}

/// Free one context's [`ImeData`] when its GObject is finalised.
unsafe extern "C" fn drop_data(pointer: glib::ffi::gpointer) {
    if !pointer.is_null() {
        // SAFETY: the pointer is the `Box::into_raw` one `PreeditContext::new` attached
        // with `g_object_set_data_full`, freed exactly once by GObject.
        unsafe {
            drop(Box::from_raw(pointer.cast::<ImeData>()));
        }
    }
}

/// One view's input method context, installed on its `WebKitWebView`.
///
/// WebKit holds a reference while the web view lives; this wrapper holds another so the
/// engine can set the pre-edit and emit the commit from its `Engine::ime` call, and so
/// the context cannot be finalised underneath a signal emission.
pub(crate) struct PreeditContext {
    /// The context as the binding's type, kept alive for the engine's own calls.
    context: webkit6::InputMethodContext,
    /// The same object as its WebKit C type, for the virtual function calls.
    raw: *mut ffi::WebKitInputMethodContext,
}

impl PreeditContext {
    /// A fresh context ready to be installed on a web view.
    pub(crate) fn new() -> Self {
        // SAFETY: `g_object_new_with_properties` with no properties builds the instance
        // of our registered subtype; the returned reference is owned here and turned
        // into a `glib` wrapper with `from_glib_full`.  The `ImeData` box is attached
        // with a destroy notify so GObject frees it with the instance.
        unsafe {
            let object = gobject_ffi::g_object_new_with_properties(
                context_type(),
                0,
                ptr::null_mut(),
                ptr::null(),
            );
            let raw = object.cast::<ffi::WebKitInputMethodContext>();
            let data = Box::into_raw(Box::new(ImeData::default()));
            gobject_ffi::g_object_set_data_full(
                object,
                DATA_KEY.as_ptr(),
                data.cast::<c_void>(),
                Some(drop_data),
            );
            let context: webkit6::InputMethodContext = from_glib_full(raw);
            Self { context, raw }
        }
    }

    /// Install this context on `web_view`, replacing WebKit's default one.
    pub(crate) fn attach(&self, web_view: &webkit6::WebView) {
        web_view.set_input_method_context(Some(&self.context));
    }

    /// Emit one signal of the context with no arguments.
    fn emit(&self, signal: &str) {
        use glib::prelude::ObjectExt as _;
        let _: () = self.context.emit_by_name(signal, &[]);
    }

    /// Show `text` as the page's pre-edit, with the cursor at `cursor` characters in.
    ///
    /// WebKit draws the pre-edit if an editable element is focused and ignores the
    /// signal otherwise; `set_enable_preedit` is not a gate here because WebKitGTK
    /// 2.50 calls it only for some input widgets and the C probe measured pre-edits
    /// drawing without it (ADR-083).
    pub(crate) fn preedit(&self, text: &str, cursor: Option<u32>) {
        // SAFETY: `self.raw` is this wrapper's live context and `data` is its qdata.
        let Some(data) = (unsafe { data(self.raw) }) else {
            return;
        };
        data.preedit = CString::new(text).ok();
        data.cursor = cursor.unwrap_or_else(|| text.chars().count() as u32);
        if !data.active {
            data.active = true;
            self.emit("preedit-started");
        }
        self.emit("preedit-changed");
    }

    /// Commit `text` into the focused field and end any pre-edit.
    ///
    /// The context's `committed` signal is WebKit's input-method path: WebKit inserts
    /// the text into the focused editable element, or ignores it when no element has
    /// the focus.  It answers whether WebKit had an editable element enabled, which
    /// the caller can use as its fallback hint; the commit itself goes through the
    /// signal either way so one path inserts the text (ADR-083).
    #[must_use]
    pub(crate) fn commit(&self, text: &str) -> bool {
        // SAFETY: as in `preedit`; the pointer is this wrapper's live context data.
        let Some(data) = (unsafe { data(self.raw) }) else {
            return false;
        };
        let enabled = data.enabled;
        let was_active = data.active;
        data.preedit = None;
        data.cursor = 0;
        data.active = false;
        if was_active {
            // `get_preedit` is empty now: changing the pre-edit first tells WebKit the
            // composed text is gone before `preedit-finished` confirms the composition.
            self.emit("preedit-changed");
            self.emit("preedit-finished");
        }
        use glib::prelude::ObjectExt as _;
        let _: () = self.context.emit_by_name("committed", &[&text]);
        enabled
    }

    /// Drop a pre-edit without committing it.
    ///
    /// The empty `preedit-changed` is what takes the composed text out of the focused
    /// element: emitting only `preedit-finished` confirms whatever pre-edit WebKit last
    /// saw, which turns a cancellation into a commit.
    pub(crate) fn cancel(&self) {
        // SAFETY: as in `preedit`.
        let Some(data) = (unsafe { data(self.raw) }) else {
            return;
        };
        let was_active = data.active;
        data.preedit = None;
        data.cursor = 0;
        data.active = false;
        if was_active {
            self.emit("preedit-changed");
            self.emit("preedit-finished");
        }
    }
}
