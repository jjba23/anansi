// anansi-engine-webkit -- the WebKitGTK half (compiled with `webkit-runtime`).
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! One WebKitWebView per view, pumped on the thread that called [`bootstrap`].
//!
//! GTK 4 and WebKitGTK require the default GLib main context on the thread that
//! initialised them, so the host runs a current-thread runtime and every call here
//! pumps the context rather than handing the loop to a toolkit (ADR-064).
//!
//! # The surface exists off-screen
//!
//! Each view is a `WebKitWebView` inside a fixed-size, undecorated, minimised
//! `GtkWindow`; the window gives WebKit the GTK surface it renders into and the
//! snapshot is what leaves this process, through the host's page surface (ADR-044).
//! The sandbox is never disabled: nothing here sets `WEBKIT_DISABLE_SANDBOX`.

use std::cell::RefCell;
use std::collections::HashMap;
use std::fmt;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::mpsc;
use std::time::{Duration, Instant};

use serde_json::json;

use anansi_view::{
    Bitmap, Cursor, DownloadStatus, DownloadUpdate, Engine, EngineCapabilities, EngineError,
    FindRequest, Frame, FrameSerial, ImeEvent, KeyEvent as ViewKeyEvent, KeyState, LoadState,
    Modifiers, Point, PointerAction, PointerButton, PointerEvent, ProxyConfig, Rect, RequestAction,
    RequestParty, RequestResource, RequestRule, Scale, ScrollEvent, Size, StorageReport,
    TabDisposition, ViewEvent, ViewId, WheelEvent, device_size, download_directory, safe_file_name,
    unique_download_path,
};

use crate::input::{
    PointerOp, button_mask, css_point, cursor_from_keyword, pointer_script, scroll_script,
};

use gtk4 as gtk;
use gtk4::prelude::*;
use webkit6::gdk;
use webkit6::gio;
use webkit6::glib;
use webkit6::glib::translate::ToGlibPtr;
use webkit6::prelude::*;

/// The engine's name, as [`Engine::name`], `--doctor` and the protocol spell it.
pub const NAME: &str = "webkit";

/// One async answer an engine call waits for on the main thread.
type Answer<T> = Rc<RefCell<Option<Result<T, String>>>>;

/// How long a call that has to wait for the engine waits before it gives up.
const DEADLINE: Duration = Duration::from_secs(20);

/// The maximum match count a find asks WebKit for; zero means "unlimited" to WebKit
/// and comes back as `G_MAXUINT`, so a real ceiling is passed (ADR-064).
const FIND_MAX_MATCHES: u32 = u32::MAX;

thread_local! {
    /// Whether this thread has initialised GTK, per process; `gtk::init` is idempotent
    /// but recording the decision lets `bootstrap` and `new` agree.
    static GTK_READY: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// Initialise GTK 4 on this thread, or refuse with the toolkit's own sentence.
///
/// The host calls this on its main thread before it builds the runtime, so that every
/// WebKit call and every GLib context pump lands on the thread that owns them.
///
/// # Errors
///
/// GTK's own message when the display cannot be opened.
pub fn bootstrap() -> Result<(), String> {
    if GTK_READY.with(std::cell::Cell::get) || gtk::is_initialized() {
        GTK_READY.with(|ready| ready.set(true));
        return Ok(());
    }
    gtk::init().map_err(|error| {
        format!(
            "GTK 4 could not be initialised for the WebKit adapter: {error}; \
             the adapter renders through a GTK surface, so it needs a display (DISPLAY or \
             WAYLAND_DISPLAY, or `xvfb-run -a` for a virtual one)"
        )
    })?;
    GTK_READY.with(|ready| ready.set(true));
    Ok(())
}

/// Pump the default GLib main context until nothing is pending.
///
/// Non-blocking: WebKit's events and async answers are delivered here, and the host's
/// frame clock calls this on every tick so a page's title and pixels keep moving.
fn pump_pending() {
    let context = glib::MainContext::default();
    while context.pending() {
        let _ = context.iteration(false);
    }
}

/// Pump the context until `done` answers true or `limit` passes.
fn pump_until(mut done: impl FnMut() -> bool, limit: Duration) -> bool {
    let deadline = Instant::now() + limit;
    loop {
        pump_pending();
        if done() {
            return true;
        }
        if Instant::now() >= deadline {
            return false;
        }
        std::thread::sleep(Duration::from_millis(2));
    }
}

/// The origin of a URL: scheme, host and optional port, with no path or query.
fn origin_of(url: &str) -> String {
    let Some((scheme, rest)) = url.split_once("://") else {
        return String::new();
    };
    let end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    format!("{scheme}://{}", &rest[..end])
}

/// Whether two origins name the same site, ignoring a trailing slash.
fn same_origin(left: &str, right: &str) -> bool {
    !left.is_empty() && left.trim_end_matches('/') == right.trim_end_matches('/')
}

/// Whether a website-data entry's name belongs to `origin`.
///
/// WebKit 6.0 names a data entry by its host (`127.0.0.1`) while an older shape and
/// some entries carry the full origin (`http://127.0.0.1:8080`), so both spellings
/// match: the same origin, the scheme-less authority, or the bare host.
fn data_name_matches_origin(name: &str, origin: &str) -> bool {
    if same_origin(name, origin) {
        return true;
    }
    let authority = origin.split_once("://").map_or(origin, |(_, rest)| rest);
    let authority = authority.trim_end_matches('/');
    let host = authority.split(':').next().unwrap_or(authority);
    let name = name.trim_end_matches('/');
    !name.is_empty() && (name == authority || name == host)
}

/// Escape a string for a single-quoted JavaScript literal.
fn js_escape(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for character in text.chars() {
        match character {
            '\\' => out.push_str("\\\\"),
            '\'' => out.push_str("\\'"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\u{2028}' => out.push_str("\\u2028"),
            '\u{2029}' => out.push_str("\\u2029"),
            other if other.is_control() => {
                out.push_str(&format!("\\u{:04x}", other as u32));
            }
            other => out.push(other),
        }
    }
    out
}

/// Replace red and blue in a premultiplied RGBA buffer, in place.
fn swap_red_blue(bytes: &mut [u8]) {
    for pixel in bytes.as_chunks_mut::<4>().0 {
        pixel.swap(0, 2);
    }
}

/// Resample a premultiplied BGRA buffer to `target` by bilinear interpolation.
fn resample(source: &[u8], width: u32, height: u32, target: Size) -> Option<Vec<u8>> {
    let (sw, sh) = (width as usize, height as usize);
    let (dw, dh) = (target.width as usize, target.height as usize);
    if dw == 0 || dh == 0 || sw == 0 || sh == 0 {
        return None;
    }
    if sw == dw && sh == dh {
        return Some(source.to_vec());
    }
    let mut out = vec![0_u8; dw.checked_mul(dh)?.checked_mul(4)?];
    let scale_x = if dw > 1 {
        (sw.saturating_sub(1) as f64) / ((dw - 1) as f64)
    } else {
        0.0
    };
    let scale_y = if dh > 1 {
        (sh.saturating_sub(1) as f64) / ((dh - 1) as f64)
    } else {
        0.0
    };
    for y in 0..dh {
        let fy = y as f64 * scale_y;
        let y0 = (fy.floor() as usize).min(sh - 1);
        let y1 = (y0 + 1).min(sh - 1);
        let wy = fy - fy.floor();
        for x in 0..dw {
            let fx = x as f64 * scale_x;
            let x0 = (fx.floor() as usize).min(sw - 1);
            let x1 = (x0 + 1).min(sw - 1);
            let wx = fx - fx.floor();
            let dst = (y * dw + x) * 4;
            for channel in 0..4 {
                let p00 = source[(y0 * sw + x0) * 4 + channel] as f64;
                let p10 = source[(y0 * sw + x1) * 4 + channel] as f64;
                let p01 = source[(y1 * sw + x0) * 4 + channel] as f64;
                let p11 = source[(y1 * sw + x1) * 4 + channel] as f64;
                let top = p00 * (1.0 - wx) + p10 * wx;
                let bottom = p01 * (1.0 - wx) + p11 * wx;
                let value = top * (1.0 - wy) + bottom * wy;
                out[dst + channel] = value.round().clamp(0.0, 255.0) as u8;
            }
        }
    }
    Some(out)
}

/// Download a snapshot texture to premultiplied BGRA and resize it to `target`.
fn texture_to_bitmap(texture: &gdk::Texture, target: Size) -> Option<Bitmap> {
    let width = texture.width();
    let height = texture.height();
    if width <= 0 || height <= 0 {
        return None;
    }
    let (width, height) = (width as u32, height as u32);
    let mut bytes = vec![
        0_u8;
        (width as usize)
            .checked_mul(height as usize)?
            .checked_mul(4)?
    ];
    let stride = width as usize * 4;
    // SAFETY: `gdk_texture_download` writes `width * height * 4` bytes into `bytes`,
    // whose length is exactly that; the texture is valid for this call and the data
    // lives on this thread's stack for the call's duration.
    unsafe {
        gdk::ffi::gdk_texture_download(texture.to_glib_none().0, bytes.as_mut_ptr(), stride);
    }
    match texture.format() {
        gdk::MemoryFormat::R8g8b8a8 | gdk::MemoryFormat::R8g8b8a8Premultiplied => {
            swap_red_blue(&mut bytes);
        }
        _ => {}
    }
    let size = if target.is_empty() {
        Size::new(width, height)
    } else {
        target
    };
    let bytes = if size == Size::new(width, height) {
        bytes
    } else {
        resample(&bytes, width, height, size)?
    };
    Bitmap::new(size, bytes).ok()
}

/// Write `bitmap` to `path` as a 24-bit BMP.
fn write_bmp(path: &Path, bitmap: &Bitmap) -> Result<(), String> {
    let size = bitmap.size();
    let width = usize::try_from(size.width)
        .map_err(|_| format!("the frame's width {} does not fit this machine", size.width))?;
    let height = usize::try_from(size.height).map_err(|_| {
        format!(
            "the frame's height {} does not fit this machine",
            size.height
        )
    })?;
    let row = width
        .checked_mul(3)
        .ok_or_else(|| format!("a {size} frame's row is too long"))?;
    let stride = row
        .checked_add(3)
        .map(|padded| padded & !3)
        .ok_or_else(|| format!("a {size} frame's row is too long"))?;
    let image_size = stride
        .checked_mul(height)
        .ok_or_else(|| format!("a {size} frame's pixels are too many"))?;
    let file_size = image_size
        .checked_add(54)
        .ok_or_else(|| format!("a {size} frame's file is too large"))?;
    let file_size = u32::try_from(file_size)
        .map_err(|_| format!("a {size} frame's file is larger than a BMP can name"))?;
    let width_i32 = i32::try_from(width)
        .map_err(|_| format!("the frame's width {width} is too wide for a BMP"))?;
    let height_i32 = i32::try_from(height)
        .map_err(|_| format!("the frame's height {height} is too tall for a BMP"))?;
    let image_size = u32::try_from(image_size)
        .map_err(|_| format!("a {size} frame's pixels are larger than a BMP can name"))?;

    let mut bytes = Vec::with_capacity(usize::try_from(file_size).unwrap_or(0));
    bytes.extend_from_slice(b"BM");
    bytes.extend_from_slice(&file_size.to_le_bytes());
    bytes.extend_from_slice(&0u32.to_le_bytes());
    bytes.extend_from_slice(&54u32.to_le_bytes());
    bytes.extend_from_slice(&40u32.to_le_bytes());
    bytes.extend_from_slice(&width_i32.to_le_bytes());
    bytes.extend_from_slice(&height_i32.to_le_bytes());
    bytes.extend_from_slice(&1u16.to_le_bytes());
    bytes.extend_from_slice(&24u16.to_le_bytes());
    bytes.extend_from_slice(&0u32.to_le_bytes());
    bytes.extend_from_slice(&image_size.to_le_bytes());
    bytes.extend_from_slice(&2_835u32.to_le_bytes());
    bytes.extend_from_slice(&2_835u32.to_le_bytes());
    bytes.extend_from_slice(&0u32.to_le_bytes());
    bytes.extend_from_slice(&0u32.to_le_bytes());

    let pixels = bitmap.bytes();
    let padding = stride - row;
    for y in (0..height).rev() {
        let start = y * width * 4;
        for x in 0..width {
            let pixel = start + x * 4;
            let alpha = pixels[pixel + 3];
            let over_white = |channel: u8| channel.saturating_add(255u8.saturating_sub(alpha));
            bytes.extend_from_slice(&[
                over_white(pixels[pixel]),
                over_white(pixels[pixel + 1]),
                over_white(pixels[pixel + 2]),
            ]);
        }
        bytes.resize(bytes.len() + padding, 0);
    }
    std::fs::write(path, bytes)
        .map_err(|error| format!("writing {} failed: {error}", path.display()))
}

/// One view's current find, as the adapter remembers it.
#[derive(Clone, Debug)]
struct FindState {
    query: String,
    match_case: bool,
    matches: u32,
    active: u32,
}

/// One permission request WebKit is waiting for the core to decide.
struct PendingPermission {
    origin: String,
    kind: String,
    request: webkit6::PermissionRequest,
}

/// One download WebKit is writing for this adapter.
struct DownloadState {
    download: webkit6::Download,
    name: String,
    path: PathBuf,
    url: Option<String>,
    received: u64,
    terminal: bool,
}

/// Where the views' widgets are hosted when the chrome window owns them.
///
/// Off-screen, every view is its own minimised GTK window (ADR-064); in a windowed
/// session the window hands the adapter the `gtk::Fixed` its page area lays out and a
/// view's widget is a child of that instead, at the pane's rectangle plus `origin`
/// -- the place the frame sits inside the page area (ADR-080).
#[derive(Clone)]
struct PaneArea {
    /// The area the views' widgets are children of, inside the chrome window.
    area: gtk::Fixed,
    /// Where the frame's origin sits in the area's points.
    origin: (i32, i32),
}

/// One view's WebKit side: the widget, the surface it renders into and what the
/// adapter remembers about it.
struct OpenView {
    web_view: webkit6::WebView,
    /// The view's own off-screen window, or `None` when the view is hosted in the
    /// chrome window's pane area (`PaneArea`).
    window: Option<gtk::Window>,
    /// The fixed that holds the WebView: the off-screen window's child, or the labelled
    /// pane wrapper in the chrome window's page area (`PaneArea`).
    fixed: gtk::Fixed,
    /// The view's own network session: ephemeral unless a profile is set, and the
    /// owner of this view's cookies, storage, proxy and tracking prevention (ADR-069).
    session: webkit6::NetworkSession,
    user_content: webkit6::UserContentManager,
    find_controller: webkit6::FindController,
    rect: Rect,
    scale: Scale,
    /// The user's page zoom, before the off-screen device scale is applied.
    zoom: f64,
    /// The scale the page is zoomed by to render into an off-screen device-pixel
    /// widget: the view's scale off-screen, and one in a pane host where GTK scales the
    /// widget itself (M7-04, ADR-083).
    device_scale: f64,
    /// The page-owned input method context installed on the web view: pre-edits drawn
    /// in the page and commits inserted through WebKit's own input method interface.
    ime: Rc<crate::ime::PreeditContext>,
    focused: bool,
    url: String,
    reported_url: String,
    title: String,
    awaiting_start: bool,
    loading: bool,
    stopping: bool,
    suppress_finished: bool,
    pending_title: Option<String>,
    frame_dirty: bool,
    snapshot_pending: bool,
    snapshot_result: Option<Bitmap>,
    serial: FrameSerial,
    bitmap: Option<(FrameSerial, Bitmap)>,
    find: Option<FindState>,
    /// Where the pointer last was, in the view's logical points.  A wheel or gesture
    /// carries no position of its own and scrolls the scroller under the pointer.
    pointer: Point,
    /// The button that is down, when one is: a move while it is held is a drag, and a
    /// DOM event's `buttons` mask says which button that is.
    pressed: Option<PointerButton>,
    /// The pointer shape the page's CSS last asked for.
    cursor: Cursor,
    pending_permissions: Vec<PendingPermission>,
}

/// Everything the engine holds, shared by every handle and every GTK signal handler.
#[derive(Default)]
struct State {
    views: HashMap<ViewId, OpenView>,
    /// The chrome window's pane area, when this engine was asked to host its views
    /// there rather than in windows of their own (ADR-080).
    panes: Option<PaneArea>,
    events: Vec<ViewEvent>,
    decisions: HashMap<(ViewId, String, String), bool>,
    downloads: HashMap<String, DownloadState>,
    download_reports: Vec<DownloadUpdate>,
    next_download: u64,
    /// The content filter built from the request rules in force: WebKit's content
    /// blocker is the one interface that sees every request before it leaves, so
    /// `block`, `upgrade` and `headers` rules all reach the engine through it
    /// (ADR-068).
    rule_filter: Option<webkit6::UserContentFilter>,
    /// The identifier the filter above was loaded or saved under.  It is a hash of the
    /// filter's own source, so it names both the saved file and the rule set in force
    /// (ADR-069).
    rule_filter_identifier: Option<String>,
    /// The store the filter above was saved into, kept so the saved file's handle is
    /// not dropped while a view still holds the filter.
    filter_store: Option<webkit6::UserContentFilterStore>,
}

/// WebKit, behind the engine contract.
///
/// A handle: cloning shares the one GTK world and every view in it, so the host's
/// view backend and its control plane reach the same browser (ADR-045).
#[derive(Clone)]
pub struct WebKitEngine {
    state: Rc<RefCell<State>>,
}

impl fmt::Debug for WebKitEngine {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        let views = self.state.borrow().views.len();
        formatter
            .debug_struct("WebKitEngine")
            .field("name", &NAME)
            .field("views", &views)
            .finish()
    }
}

impl Drop for WebKitEngine {
    fn drop(&mut self) {
        if Rc::strong_count(&self.state) == 1 {
            let views = {
                let mut state = self.state.borrow_mut();
                std::mem::take(&mut state.views)
            };
            for (_, view) in views {
                if let Some(window) = view.window {
                    window.close();
                }
            }
            // Let GTK tear the windows down; an unpumped context leaves WebKit's
            // helper processes complaining at exit.
            let deadline = Instant::now() + Duration::from_millis(200);
            while Instant::now() < deadline {
                pump_pending();
                std::thread::sleep(Duration::from_millis(5));
            }
        }
    }
}

impl WebKitEngine {
    /// A WebKit engine on this thread, or the sentence why there is none.
    ///
    /// # Errors
    ///
    /// [`crate::UNAVAILABLE_REASON`] is handled by the crate's no-feature half; here a
    /// missing display or a GTK that refuses to initialise is the reason.
    pub fn new() -> Result<Self, &'static str> {
        bootstrap().map_err(|_| {
            "the WebKit adapter needs a display GTK 4 can open, and this one could not be opened \
             (set DISPLAY or WAYLAND_DISPLAY; `xvfb-run -a` gives a virtual one)"
        })?;
        Ok(Self {
            state: Rc::new(RefCell::new(State::default())),
        })
    }

    /// Whether this build can drive WebKit.
    #[must_use]
    pub const fn available() -> bool {
        true
    }

    /// Host every view's widget in `area` instead of in an off-screen window of its own.
    ///
    /// The chrome window is a process of its own (ADR-043) and the WebKit adapter is a
    /// GTK 4 adapter, so the one place a native `WebKitWebView` can be the pane a person
    /// looks at is the window's own process (ADR-080).  An engine told to host its views
    /// in `area` therefore never creates a window: `attach` puts the view's widget in
    /// `area` at the pane's rectangle plus the origin, `set_view_rect` moves it,
    /// `destroy` removes it, and `take_frame` produces no snapshot because the widget
    /// paints itself.  The off-screen shape is unchanged for a session with no window
    /// (`maak webkit`, `maak conformance-webkit`, the probe, the budget bench and the
    /// headless `frame` backend).
    ///
    /// Views already attached keep the shape they were attached with: this is called
    /// before the first view exists, which is what the window does.
    pub fn host_in_panes(&mut self, area: &gtk::Fixed) {
        self.state.borrow_mut().panes = Some(PaneArea {
            area: area.clone(),
            origin: (0, 0),
        });
    }

    /// Whether this engine hosts its views in a pane area rather than off-screen.
    #[must_use]
    pub fn hosts_panes(&self) -> bool {
        self.state.borrow().panes.is_some()
    }

    /// Where the frame's origin sits inside the pane area, in the area's points.
    ///
    /// The frame is the core's, laid out at its own size, and the page area draws it
    /// centred when it has room around it (`Placement`, ADR-050); a view's widget has
    /// to land where the frame's pane is, so the origin is the window's answer and this
    /// is where the adapter hears it.  Every view already in the area moves.
    pub fn set_pane_origin(&mut self, x: i32, y: i32) {
        let mut state = self.state.borrow_mut();
        let Some(panes) = state.panes.clone() else {
            return;
        };
        if panes.origin == (x, y) {
            return;
        }
        let rects: Vec<(ViewId, Rect)> = state
            .views
            .iter()
            .map(|(view, known)| (*view, known.rect))
            .collect();
        if let Some(panes) = state.panes.as_mut() {
            panes.origin = (x, y);
        }
        for (view, rect) in rects {
            if let Some(known) = state.views.get(&view) {
                panes
                    .area
                    .move_(&known.fixed, f64::from(x + rect.x), f64::from(y + rect.y));
            }
        }
    }

    /// Show the pane-hosted views in `views` and hide every other one.
    ///
    /// A pane host is one page area holding every view's widget, so which of them a
    /// person can see is the host's answer (`view.show` and `view.hide` in the core's
    /// frame) and not the widget's: a tab the core hid must not keep painting over the
    /// one it shows.  Off-screen every view has a window of its own and this changes
    /// nothing.
    pub fn show_only(&mut self, views: &[ViewId]) {
        let state = self.state.borrow();
        if state.panes.is_none() {
            return;
        }
        for (view, known) in &state.views {
            known.fixed.set_visible(views.contains(view));
        }
    }

    /// Every event the adapter has queued, oldest first, without pumping the context.
    ///
    /// [`Engine::drain_events`] pumps the default context first, because off-screen the
    /// host's frame clock is the only thing that turns it.  In a window the GTK main
    /// loop is already running and a nested iteration from inside one of its callbacks
    /// is not the loop's job, so the window takes the events as they are (ADR-080).
    pub fn take_events(&mut self, out: &mut Vec<ViewEvent>) -> usize {
        let mut state = self.state.borrow_mut();
        let mut events = std::mem::take(&mut state.events);
        let count = events.len();
        out.append(&mut events);
        count
    }

    /// Whether `view`'s network session has Intelligent Tracking Prevention on.
    ///
    /// The policy is the adapter's and not the core's, so it is not in the `Engine`
    /// contract's vocabulary -- but a policy nobody can check is a claim, so this asks
    /// the session itself rather than restating what `attach` set (ADR-069).
    ///
    /// # Errors
    ///
    /// [`EngineError::NoView`] when this engine has no view with that id.
    pub fn tracking_prevention_enabled(&self, view: ViewId) -> Result<bool, EngineError> {
        let state = self.state.borrow();
        let known = state.views.get(&view).ok_or(EngineError::NoView { view })?;
        Ok(known.session.is_itp_enabled())
    }

    /// The pixels of frame `serial`, when this adapter still holds them.
    ///
    /// The shared contract's frame is a size and a serial with no pixels
    /// (README.md, invariant 1); the host asks the adapter for the engine's own
    /// output beside it, exactly as it asks Chromium's.
    pub fn take_bitmap(&mut self, view: ViewId, serial: FrameSerial) -> Option<Bitmap> {
        let mut state = self.state.borrow_mut();
        let known = state.views.get_mut(&view)?;
        match known.bitmap.take() {
            Some((minted, bitmap)) if minted == serial => Some(bitmap),
            Some(other) => {
                known.bitmap = Some(other);
                None
            }
            None => None,
        }
    }

    /// Every download report this engine has queued, oldest first.
    pub fn take_downloads(&mut self) -> Vec<DownloadUpdate> {
        std::mem::take(&mut self.state.borrow_mut().download_reports)
    }

    /// Ask WebKit to cancel download `id`.
    ///
    /// # Errors
    ///
    /// [`EngineError::Refused`] when no running download has that id.
    pub fn cancel_download(&mut self, id: &str) -> Result<(), EngineError> {
        let mut state = self.state.borrow_mut();
        let Some(download) = state.downloads.get_mut(id) else {
            return Err(EngineError::Refused {
                reason: format!("there is no download called {id}"),
            });
        };
        if download.terminal {
            return Err(EngineError::Refused {
                reason: format!("download {id} has already ended"),
            });
        }
        download.terminal = true;
        download.download.cancel();
        let mut update =
            DownloadUpdate::new(id.to_owned(), download.name.clone(), download.path.clone())
                .with_received(download.received)
                .with_status(DownloadStatus::Cancelled);
        if let Some(url) = download.url.clone() {
            update = update.with_url(url);
        }
        state.download_reports.push(update);
        Ok(())
    }

    /// Write the view's current page as a 24-bit BMP screenshot.
    ///
    /// # Errors
    ///
    /// [`EngineError::NoView`] for a view this engine does not have, or
    /// [`EngineError::Refused`] when the snapshot or the file write fails.
    pub fn save_screenshot(&mut self, view: ViewId, path: &Path) -> Result<(), EngineError> {
        let bitmap = self.snapshot_now(view)?;
        write_bmp(path, &bitmap).map_err(|reason| EngineError::Refused { reason })
    }

    /// Write the view's page as a PDF, headlessly.
    ///
    /// WebKitGTK prints through `WebKitPrintOperation`, which wraps a
    /// `GtkPrintOperation`.  `print()` runs that operation without a dialog, so this
    /// adapter drives it to GTK's "Print to File" backend: the settings name the
    /// printer, ask for the `pdf` output format and point a `file://` output URI at
    /// `path`.  The operation's `finished` and `failed` signals say how it ended, and
    /// the GLib context is pumped until one arrives.
    ///
    /// # Errors
    ///
    /// [`EngineError::NoView`] for a view this engine does not have, or
    /// [`EngineError::Refused`] when WebKit's print operation fails, writes no file,
    /// or the file it writes is not a PDF.
    pub fn print_pdf(&mut self, view: ViewId, path: &Path) -> Result<(), EngineError> {
        let web_view = {
            let state = self.state.borrow();
            let known = state.views.get(&view).ok_or(EngineError::NoView { view })?;
            known.web_view.clone()
        };
        pump_pending();

        let operation = webkit6::PrintOperation::new(&web_view);
        let settings = gtk::PrintSettings::new();
        settings.set_printer("Print to File");
        settings.set(gtk::PRINT_SETTINGS_OUTPUT_FILE_FORMAT.as_str(), Some("pdf"));
        let uri = gio::File::for_path(path).uri();
        settings.set(gtk::PRINT_SETTINGS_OUTPUT_URI.as_str(), Some(&uri));
        operation.set_print_settings(&settings);

        // The signals and the pump say how the headless operation ended.  `print()`
        // may run the operation to completion inside its own loop, so the outcome can
        // already be present when it returns; the pump also catches a later one.
        let outcome: Answer<()> = Rc::new(RefCell::new(None));
        let on_finished = outcome.clone();
        operation.connect_finished(move |_| {
            *on_finished.borrow_mut() = Some(Ok(()));
        });
        let on_failed = outcome.clone();
        operation.connect_failed(move |_, error| {
            *on_failed.borrow_mut() = Some(Err(error.to_string()));
        });

        operation.print();
        pump_until(|| outcome.borrow().is_some(), DEADLINE);

        let answer = outcome.borrow_mut().take();
        let Some(answer) = answer else {
            return Err(EngineError::Refused {
                reason: format!(
                    "WebKitGTK's print operation for {view} neither finished nor failed \
                     within {DEADLINE:?}"
                ),
            });
        };
        answer.map_err(|reason| EngineError::Refused {
            reason: format!("WebKitGTK's print operation failed: {reason}"),
        })?;

        // A finished print operation that wrote no PDF is a refusal, not a success:
        // the check every caller of save-page relies on is that the file is a PDF.
        let bytes = std::fs::read(path).map_err(|error| EngineError::Refused {
            reason: format!("reading the printed PDF {} failed: {error}", path.display()),
        })?;
        if !bytes.starts_with(b"%PDF-") {
            return Err(EngineError::Refused {
                reason: format!(
                    "WebKitGTK's print operation wrote {}, which is not a PDF",
                    path.display()
                ),
            });
        }
        Ok(())
    }

    /// Take one snapshot of `view`'s current page now, for a save-page call.
    fn snapshot_now(&mut self, view: ViewId) -> Result<Bitmap, EngineError> {
        let (web_view, target) = {
            let state = self.state.borrow();
            let known = state.views.get(&view).ok_or(EngineError::NoView { view })?;
            (known.web_view.clone(), device_size(known.rect, known.scale))
        };
        pump_pending();
        if web_view.width() <= 0 || web_view.height() <= 0 {
            return Err(EngineError::Refused {
                reason: format!(
                    "{view} has not been laid out yet, so there is nothing to snapshot"
                ),
            });
        }
        let slot: Rc<RefCell<Option<Bitmap>>> = Rc::new(RefCell::new(None));
        let target_slot = slot.clone();
        web_view.snapshot(
            webkit6::SnapshotRegion::Visible,
            webkit6::SnapshotOptions::NONE,
            None::<&gio::Cancellable>,
            move |result| {
                if let Ok(texture) = result {
                    *target_slot.borrow_mut() = texture_to_bitmap(&texture, target);
                }
            },
        );
        pump_until(|| slot.borrow().is_some(), DEADLINE);
        let bitmap = slot.borrow_mut().take();
        bitmap.ok_or_else(|| EngineError::Refused {
            reason: format!("the snapshot of {view} produced no pixels within {DEADLINE:?}"),
        })
    }

    /// Start one snapshot for `view` at the size the contract expects.
    fn start_snapshot(&self, view: ViewId, target: Size) {
        let (web_view, weak) = {
            let mut state = self.state.borrow_mut();
            let Some(known) = state.views.get_mut(&view) else {
                return;
            };
            if known.snapshot_pending {
                return;
            }
            known.snapshot_pending = true;
            (known.web_view.clone(), Rc::downgrade(&self.state))
        };
        web_view.snapshot(
            webkit6::SnapshotRegion::Visible,
            webkit6::SnapshotOptions::NONE,
            None::<&gio::Cancellable>,
            move |result| {
                let Some(state) = weak.upgrade() else {
                    return;
                };
                let bitmap = result
                    .ok()
                    .and_then(|texture| texture_to_bitmap(&texture, target));
                let mut state = state.borrow_mut();
                if let Some(known) = state.views.get_mut(&view) {
                    known.snapshot_pending = false;
                    if bitmap.is_some() {
                        known.snapshot_result = bitmap;
                    }
                }
            },
        );
    }

    /// Run a script in the page and record the pointer shape it answers.
    ///
    /// The pointer and scroll scripts end with the computed `cursor` under the
    /// point, so one evaluation per input event updates both the page and the
    /// shape the window draws, with no second round trip.
    fn eval_with_cursor(state: &Rc<RefCell<State>>, view: ViewId, script: String) {
        let Some(web_view) = state
            .borrow()
            .views
            .get(&view)
            .map(|known| known.web_view.clone())
        else {
            return;
        };
        let weak = Rc::downgrade(state);
        web_view.evaluate_javascript(
            &script,
            None,
            None,
            None::<&gio::Cancellable>,
            move |result| {
                let Ok(value) = result else {
                    return;
                };
                let text = value.to_str();
                let cursor = cursor_from_keyword(&text);
                if let Some(state) = weak.upgrade()
                    && let Some(known) = state.borrow_mut().views.get_mut(&view)
                {
                    known.cursor = cursor;
                }
            },
        );
    }

    /// Run a script in the page without waiting for its answer.
    fn eval_forget(state: &Rc<RefCell<State>>, view: ViewId, script: String) {
        let Some(web_view) = state
            .borrow()
            .views
            .get(&view)
            .map(|known| known.web_view.clone())
        else {
            return;
        };
        web_view.evaluate_javascript(&script, None, None, None::<&gio::Cancellable>, |_| {});
    }
}

/// The kind of a permission request, in the core's vocabulary where it has a word.
fn permission_kind(request: &webkit6::PermissionRequest) -> String {
    if request
        .downcast_ref::<webkit6::GeolocationPermissionRequest>()
        .is_some()
    {
        "geolocation".to_owned()
    } else if request
        .downcast_ref::<webkit6::NotificationPermissionRequest>()
        .is_some()
    {
        "notifications".to_owned()
    } else if let Some(media) = request.downcast_ref::<webkit6::UserMediaPermissionRequest>() {
        if media.is_for_video_device() {
            "camera".to_owned()
        } else if media.is_for_audio_device() {
            "microphone".to_owned()
        } else {
            "media".to_owned()
        }
    } else if request
        .downcast_ref::<webkit6::ClipboardPermissionRequest>()
        .is_some()
    {
        "clipboard-read".to_owned()
    } else if request
        .downcast_ref::<webkit6::PointerLockPermissionRequest>()
        .is_some()
    {
        "fullscreen".to_owned()
    } else if request
        .downcast_ref::<webkit6::DeviceInfoPermissionRequest>()
        .is_some()
    {
        "device-info".to_owned()
    } else {
        "unknown".to_owned()
    }
}

impl Engine for WebKitEngine {
    fn name(&self) -> &'static str {
        NAME
    }

    fn capabilities(&self) -> EngineCapabilities {
        crate::capabilities::engine_capabilities()
    }

    fn attach(&mut self, view: ViewId, rect: Rect, scale: Scale) -> Result<(), EngineError> {
        if self.state.borrow().views.contains_key(&view) {
            return Err(EngineError::AlreadyAttached { view });
        }
        bootstrap().map_err(|reason| EngineError::Refused { reason })?;

        let session = match std::env::var("ANANSI_CACHE_DIR") {
            Ok(directory) if !directory.is_empty() => {
                let base = Path::new(&directory)
                    .join("webkit")
                    .join(format!("v{}", view.get()));
                let data = base.join("data");
                let cache = base.join("cache");
                let _ = std::fs::create_dir_all(&data);
                let _ = std::fs::create_dir_all(&cache);
                webkit6::NetworkSession::new(
                    Some(&data.to_string_lossy()),
                    Some(&cache.to_string_lossy()),
                )
            }
            _ => webkit6::NetworkSession::new_ephemeral(),
        };
        // Intelligent Tracking Prevention is on for every view, ephemeral or not: it is
        // WebKit's own cross-site tracking prevention, it needs no policy bundle to work,
        // and this tree's posture is that a person should not have to ask for it
        // (ADR-069).  WebKitGTK's default is off, so it is set here rather than assumed.
        session.set_itp_enabled(true);
        let user_content = webkit6::UserContentManager::new();
        let settings = webkit6::Settings::new();
        // The Web Inspector is behind this setting; without it `inspector.show()` is a
        // no-op and the devtools command would claim a capability it cannot honour.
        settings.set_enable_developer_extras(true);
        // Media capture is off by default; the permission path needs a request to ask
        // about, and the probe uses getUserMedia as that request.
        settings.set_enable_media_stream(true);
        let mut builder = webkit6::WebView::builder();
        builder = builder
            .network_session(&session)
            .user_content_manager(&user_content)
            .settings(&settings);
        let web_view = builder.build();

        // Off-screen, each view is its own fixed-size undecorated window whose surface
        // exists only so the snapshot has something mapped to render into (ADR-064).  In
        // a pane host the widget goes straight into the chrome window's page area instead,
        // and the page area is the surface that gets mapped (ADR-080).
        //
        // The widget's size and the page's zoom carry the display scale (M7-04, ADR-083):
        // off-screen, the page is laid out at the logical rectangle and rendered into the
        // device-pixel widget by zooming the page by the scale, so WebKit itself draws
        // every glyph and border at device resolution instead of the snapshot resampling
        // a logical-size bitmap up.  In a pane host GTK owns the widget's scale, so the
        // widget stays in logical points and the page zooms only by the user's zoom.
        let panes = self.state.borrow().panes.clone();
        let device = device_size(rect, scale);
        let (width, height) = match panes {
            Some(_) => (rect.width().max(1), rect.height().max(1)),
            None => (device.width.max(1), device.height.max(1)),
        };
        let device_scale = if panes.is_some() {
            1.0
        } else {
            f64::from(scale.get())
        };
        web_view.set_size_request(width as i32, height as i32);
        if (device_scale - 1.0).abs() > f64::EPSILON {
            web_view.set_zoom_level(device_scale);
        }
        let ime = Rc::new(crate::ime::PreeditContext::new());
        ime.attach(&web_view);
        let label = crate::a11y::window_title(view.get());
        let fixed = gtk::Fixed::new();
        fixed.set_size_request(width as i32, height as i32);
        fixed.put(&web_view, 0.0, 0.0);
        let (window, fixed) = match &panes {
            Some(host) => {
                // The pane's input stays on ADR-045's wire (window -> host -> engine, the
                // adapter's own pointer/key/text calls), so the widget and its wrapper
                // are neither pointer targets nor focus widgets: they render the page
                // and nothing else, and a click on the pane reaches the page area's
                // controllers that report it (ADR-092).
                web_view.set_can_target(false);
                web_view.set_can_focus(false);
                fixed.set_can_target(false);
                // A pane-hosted view has no window of its own, so its wrapper carries the
                // per-view accessible name instead: a screen reader announces it, and
                // `accessibility_tree` matches on it to find this view's page on the
                // AT-SPI bus even in a split (ADR-080).
                fixed.set_accessible_role(gtk::AccessibleRole::Group);
                fixed.update_property(&[gtk::accessible::Property::Label(&label)]);
                host.area.put(
                    &fixed,
                    f64::from(host.origin.0 + rect.x),
                    f64::from(host.origin.1 + rect.y),
                );
                (None, fixed)
            }
            None => {
                let window = gtk::Window::new();
                window.set_decorated(false);
                window.set_resizable(false);
                // The title is the view's name in the accessibility tree: a screen reader
                // announces it, and `accessibility_tree` matches on it to find this view's
                // window on the AT-SPI bus (ADR-067).
                window.set_title(Some(&label));
                window.set_child(Some(&fixed));
                window.set_default_size(width as i32, height as i32);
                (Some(window), fixed)
            }
        };

        let find_controller = web_view
            .find_controller()
            .ok_or_else(|| EngineError::Refused {
                reason: format!("{view} has no WebKitFindController, so find is unavailable"),
            })?;

        let weak = Rc::downgrade(&self.state);

        // --- load and navigation events ---
        {
            let weak = weak.clone();
            web_view.connect_load_changed(move |web_view, event| {
                let Some(state) = weak.upgrade() else {
                    return;
                };
                let mut state = state.borrow_mut();
                let reported = web_view
                    .uri()
                    .map(|uri| uri.to_string())
                    .unwrap_or_default();
                if !state.views.contains_key(&view) {
                    return;
                }
                let mut events = Vec::new();
                if let Some(known) = state.views.get_mut(&view) {
                    match event {
                        webkit6::LoadEvent::Started => {
                            let url = if reported.is_empty() {
                                known.url.clone()
                            } else {
                                reported.clone()
                            };
                            if known.awaiting_start || !known.loading {
                                known.awaiting_start = false;
                                known.stopping = false;
                                known.suppress_finished = false;
                                if !url.is_empty() {
                                    // The contract's first report of a load is `started`;
                                    // the URL follows it rather than preceding it.
                                    events.push(ViewEvent::LoadChanged {
                                        view,
                                        state: LoadState::Started,
                                        url: url.clone(),
                                        error: None,
                                    });
                                    known.loading = true;
                                    if known.reported_url != url {
                                        known.reported_url = url.clone();
                                        known.url = url.clone();
                                        events.push(ViewEvent::UrlChanged {
                                            view,
                                            url: url.clone(),
                                        });
                                    }
                                }
                                if let Some(title) = known.pending_title.take() {
                                    known.title = title.clone();
                                    events.push(ViewEvent::TitleChanged { view, title });
                                }
                            }
                        }
                        webkit6::LoadEvent::Redirected | webkit6::LoadEvent::Committed => {
                            if !reported.is_empty() && known.reported_url != reported {
                                known.reported_url = reported.clone();
                                known.url = reported.clone();
                                events.push(ViewEvent::UrlChanged {
                                    view,
                                    url: reported,
                                });
                            }
                        }
                        webkit6::LoadEvent::Finished => {
                            known.loading = false;
                            known.awaiting_start = false;
                            if known.suppress_finished {
                                known.suppress_finished = false;
                                known.stopping = false;
                            } else {
                                let url = if reported.is_empty() {
                                    known.url.clone()
                                } else {
                                    reported
                                };
                                if !url.is_empty() {
                                    if known.reported_url != url {
                                        known.reported_url = url.clone();
                                        known.url = url.clone();
                                        events.push(ViewEvent::UrlChanged {
                                            view,
                                            url: url.clone(),
                                        });
                                    }
                                    known.url = url.clone();
                                    events.push(ViewEvent::LoadChanged {
                                        view,
                                        state: LoadState::Finished,
                                        url,
                                        error: None,
                                    });
                                }
                            }
                        }
                        _ => {}
                    }
                    known.frame_dirty = true;
                }
                state.events.extend(events);
            });
        }

        // --- a failed load, by name ---
        {
            let weak = weak.clone();
            web_view.connect_load_failed(move |_web_view, _event, failing_uri, error| {
                let Some(state) = weak.upgrade() else {
                    return true;
                };
                let mut state = state.borrow_mut();
                let mut events = Vec::new();
                if let Some(known) = state.views.get_mut(&view) {
                    let is_main = known.url.is_empty()
                        || failing_uri == known.url
                        || failing_uri == known.reported_url;
                    if is_main {
                        let url = if failing_uri.is_empty() {
                            known.url.clone()
                        } else {
                            failing_uri.to_owned()
                        };
                        known.loading = false;
                        known.awaiting_start = false;
                        known.stopping = false;
                        known.suppress_finished = true;
                        known.frame_dirty = true;
                        events.push(ViewEvent::LoadChanged {
                            view,
                            state: LoadState::Failed,
                            url,
                            error: Some(error.message().to_string()),
                        });
                    }
                }
                state.events.extend(events);
                // Handled: WebKit will not show its own error page and retry the URL; the
                // adapter's Failed report is the terminal state the contract asks for.
                true
            });
        }

        // --- URL and title changes ---
        {
            let weak = weak.clone();
            web_view.connect_uri_notify(move |web_view| {
                let Some(state) = weak.upgrade() else {
                    return;
                };
                let uri = web_view
                    .uri()
                    .map(|uri| uri.to_string())
                    .unwrap_or_default();
                if uri.is_empty() {
                    return;
                }
                let mut state = state.borrow_mut();
                let mut events = Vec::new();
                if let Some(known) = state.views.get_mut(&view) {
                    if known.awaiting_start {
                        return;
                    }
                    if known.reported_url != uri {
                        known.reported_url = uri.clone();
                        known.url = uri.clone();
                        known.frame_dirty = true;
                        events.push(ViewEvent::UrlChanged { view, url: uri });
                    }
                }
                state.events.extend(events);
            });
        }
        {
            let weak = weak.clone();
            web_view.connect_title_notify(move |web_view| {
                let Some(state) = weak.upgrade() else {
                    return;
                };
                let title = web_view
                    .title()
                    .map(|title| title.to_string())
                    .unwrap_or_default();
                let mut state = state.borrow_mut();
                let mut events = Vec::new();
                if let Some(known) = state.views.get_mut(&view) {
                    if known.awaiting_start {
                        known.pending_title = Some(title);
                        return;
                    }
                    if known.title != title {
                        known.title = title.clone();
                        known.frame_dirty = true;
                        events.push(ViewEvent::TitleChanged { view, title });
                    }
                }
                state.events.extend(events);
            });
        }

        // --- a new tab request (target=_blank, window.open) ---
        {
            let weak = weak.clone();
            web_view.connect_create(move |_web_view, action| {
                let state = weak.upgrade()?;
                let url = action
                    .request()
                    .and_then(|request| request.uri().map(|uri| uri.to_string()))
                    .unwrap_or_default();
                if !url.is_empty() {
                    state.borrow_mut().events.push(ViewEvent::NewTabRequest {
                        view,
                        url,
                        disposition: TabDisposition::Foreground,
                    });
                }
                None
            });
        }

        // --- a renderer (web process) end is the view's crash ---
        {
            let weak = weak.clone();
            web_view.connect_web_process_terminated(move |_web_view, reason| {
                let Some(state) = weak.upgrade() else {
                    return;
                };
                let sentence = match reason {
                    webkit6::WebProcessTerminationReason::Crashed => {
                        "the WebKit web process crashed"
                    }
                    webkit6::WebProcessTerminationReason::ExceededMemoryLimit => {
                        "the WebKit web process exceeded its memory limit"
                    }
                    webkit6::WebProcessTerminationReason::TerminatedByApi => {
                        "the WebKit web process was terminated by an API call"
                    }
                    _ => "the WebKit web process ended",
                };
                let mut state = state.borrow_mut();
                if let Some(known) = state.views.get_mut(&view) {
                    known.loading = false;
                    known.frame_dirty = true;
                }
                state.events.push(ViewEvent::Crashed {
                    view,
                    reason: Some(sentence.to_owned()),
                });
            });
        }

        // --- permission requests are queued for the core's decision ---
        {
            let weak = weak.clone();
            web_view.connect_permission_request(move |web_view, request| {
                let Some(state) = weak.upgrade() else {
                    return false;
                };
                let kind = permission_kind(request);
                let origin = web_view
                    .uri()
                    .map(|uri| origin_of(&uri))
                    .unwrap_or_default();
                let mut state = state.borrow_mut();
                if let Some(allow) = state.decisions.get(&(view, origin.clone(), kind.clone())) {
                    if *allow {
                        request.allow();
                    } else {
                        request.deny();
                    }
                    return true;
                }
                if let Some(known) = state.views.get_mut(&view) {
                    known.pending_permissions.push(PendingPermission {
                        origin,
                        kind,
                        request: request.clone(),
                    });
                }
                // Handled but undecided: WebKit waits for apply_permission.
                true
            });
        }

        // --- find counts ---
        {
            let weak = weak.clone();
            find_controller.connect_found_text(move |_controller, matches| {
                let Some(state) = weak.upgrade() else {
                    return;
                };
                let mut state = state.borrow_mut();
                let mut event = None;
                if let Some(known) = state.views.get_mut(&view)
                    && let Some(find) = known.find.as_mut()
                {
                    find.matches = matches;
                    if find.active == 0 && matches > 0 {
                        find.active = 1;
                    }
                    if find.active > matches {
                        find.active = matches;
                    }
                    event = Some(ViewEvent::FindChanged {
                        view,
                        query: find.query.clone(),
                        matches,
                        active: find.active,
                        final_update: true,
                    });
                }
                if let Some(event) = event {
                    state.events.push(event);
                }
            });
        }
        {
            let weak = weak.clone();
            find_controller.connect_failed_to_find_text(move |_controller| {
                let Some(state) = weak.upgrade() else {
                    return;
                };
                let mut state = state.borrow_mut();
                let mut event = None;
                if let Some(known) = state.views.get_mut(&view)
                    && let Some(find) = known.find.as_mut()
                {
                    find.matches = 0;
                    find.active = 0;
                    event = Some(ViewEvent::FindChanged {
                        view,
                        query: find.query.clone(),
                        matches: 0,
                        active: 0,
                        final_update: true,
                    });
                }
                if let Some(event) = event {
                    state.events.push(event);
                }
            });
        }

        // --- downloads, per view's own session ---
        {
            let weak = weak.clone();
            session.connect_download_started(move |_session, download| {
                let Some(state) = weak.upgrade() else {
                    return;
                };
                let id = {
                    let mut state = state.borrow_mut();
                    state.next_download += 1;
                    format!("d{}", state.next_download)
                };
                let url = download
                    .request()
                    .and_then(|request| request.uri().map(|uri| uri.to_string()));
                state.borrow_mut().downloads.insert(
                    id.clone(),
                    DownloadState {
                        download: download.clone(),
                        name: String::new(),
                        path: PathBuf::new(),
                        url: url.clone(),
                        received: 0,
                        terminal: false,
                    },
                );

                {
                    let weak = weak.clone();
                    let id = id.clone();
                    download.connect_decide_destination(move |download, suggested| {
                        let Some(state) = weak.upgrade() else {
                            return false;
                        };
                        let name = safe_file_name(suggested);
                        let directory = download_directory();
                        let _ = std::fs::create_dir_all(&directory);
                        let path = unique_download_path(&directory, &name);
                        download.set_allow_overwrite(false);
                        download.set_destination(&path.to_string_lossy());
                        let mut state = state.borrow_mut();
                        let mut update = None;
                        if let Some(known) = state.downloads.get_mut(&id) {
                            known.name = name.clone();
                            known.path = path.clone();
                            let mut row = DownloadUpdate::new(id.clone(), name, path)
                                .with_received(known.received)
                                .with_status(DownloadStatus::InProgress);
                            if let Some(url) = known.url.clone() {
                                row = row.with_url(url);
                            }
                            update = Some(row);
                        }
                        if let Some(update) = update {
                            state.download_reports.push(update);
                        }
                        true
                    });
                }
                {
                    let weak = weak.clone();
                    let id = id.clone();
                    download.connect_received_data(move |_download, received| {
                        let Some(state) = weak.upgrade() else {
                            return;
                        };
                        let mut state = state.borrow_mut();
                        let mut update = None;
                        if let Some(known) = state.downloads.get_mut(&id) {
                            if known.terminal {
                                return;
                            }
                            known.received = received;
                            let mut row = DownloadUpdate::new(
                                id.clone(),
                                known.name.clone(),
                                known.path.clone(),
                            )
                            .with_received(received)
                            .with_status(DownloadStatus::InProgress);
                            if let Some(url) = known.url.clone() {
                                row = row.with_url(url);
                            }
                            update = Some(row);
                        }
                        if let Some(update) = update {
                            state.download_reports.push(update);
                        }
                    });
                }
                {
                    let weak = weak.clone();
                    let id = id.clone();
                    download.connect_finished(move |_download| {
                        let Some(state) = weak.upgrade() else {
                            return;
                        };
                        let mut state = state.borrow_mut();
                        let mut update = None;
                        if let Some(known) = state.downloads.get_mut(&id) {
                            if known.terminal {
                                return;
                            }
                            known.terminal = true;
                            let mut row = DownloadUpdate::new(
                                id.clone(),
                                known.name.clone(),
                                known.path.clone(),
                            )
                            .with_received(known.received)
                            .with_total(known.received)
                            .with_status(DownloadStatus::Completed);
                            if let Some(url) = known.url.clone() {
                                row = row.with_url(url);
                            }
                            update = Some(row);
                        }
                        if let Some(update) = update {
                            state.download_reports.push(update);
                        }
                    });
                }
                {
                    let weak = weak.clone();
                    download.connect_failed(move |_download, error| {
                        let Some(state) = weak.upgrade() else {
                            return;
                        };
                        let mut state = state.borrow_mut();
                        let mut update = None;
                        if let Some(known) = state.downloads.get_mut(&id) {
                            if known.terminal {
                                return;
                            }
                            known.terminal = true;
                            let mut row = DownloadUpdate::new(
                                id.clone(),
                                known.name.clone(),
                                known.path.clone(),
                            )
                            .with_received(known.received)
                            .with_status(DownloadStatus::Failed)
                            .with_reason(error.message().to_string());
                            if let Some(url) = known.url.clone() {
                                row = row.with_url(url);
                            }
                            update = Some(row);
                        }
                        if let Some(update) = update {
                            state.download_reports.push(update);
                        }
                    });
                }
            });
        }

        // A request-rule filter that was installed before this view existed applies to it
        // too.
        if let Some(filter) = self.state.borrow().rule_filter.clone() {
            user_content.add_filter(&filter);
        }

        self.state.borrow_mut().views.insert(
            view,
            OpenView {
                web_view: web_view.clone(),
                window: window.clone(),
                fixed,
                session,
                user_content,
                find_controller,
                rect,
                scale,
                zoom: 1.0,
                device_scale,
                ime,
                focused: false,
                url: String::new(),
                reported_url: String::new(),
                title: String::new(),
                awaiting_start: false,
                loading: false,
                stopping: false,
                suppress_finished: false,
                pending_title: None,
                frame_dirty: true,
                snapshot_pending: false,
                snapshot_result: None,
                serial: FrameSerial::new(0),
                bitmap: None,
                find: None,
                pointer: Point::ORIGIN,
                pressed: None,
                cursor: Cursor::Default,
                pending_permissions: Vec::new(),
            },
        );

        // The surface has to be mapped for WebKit to render into it; minimising it
        // immediately keeps it out of the user's way while the snapshot still works.  A
        // view in a pane host needs none of this: the chrome window's page area is
        // already mapped and is where the person looks.
        if let Some(window) = &window {
            window.present();
            window.minimize();
        }
        pump_pending();
        Ok(())
    }

    fn destroy(&mut self, view: ViewId) -> Result<(), EngineError> {
        let (removed, panes) = {
            let mut state = self.state.borrow_mut();
            let removed = state.views.remove(&view);
            (removed, state.panes.clone())
        };
        let Some(known) = removed else {
            return Err(EngineError::NoView { view });
        };
        if let Some(window) = &known.window {
            window.close();
        }
        if let Some(host) = &panes {
            host.area.remove(&known.fixed);
        }
        drop(known);
        pump_pending();
        Ok(())
    }

    fn focus(&mut self, view: ViewId, focused: bool) -> Result<(), EngineError> {
        let (web_view, previous) = {
            let mut state = self.state.borrow_mut();
            let known = state
                .views
                .get_mut(&view)
                .ok_or(EngineError::NoView { view })?;
            let previous = known.focused;
            known.focused = focused;
            (known.web_view.clone(), previous)
        };
        if focused && !previous {
            web_view.grab_focus();
        }
        Ok(())
    }

    fn set_view_rect(&mut self, view: ViewId, rect: Rect, scale: Scale) -> Result<(), EngineError> {
        {
            let mut state = self.state.borrow_mut();
            let panes = state.panes.clone();
            let known = state
                .views
                .get_mut(&view)
                .ok_or(EngineError::NoView { view })?;
            known.rect = rect;
            known.scale = scale;
            known.frame_dirty = true;
            // Off-screen the widget is the device-pixel rectangle and the page zooms by
            // the scale; in a pane host GTK scales the widget, so it stays in logical
            // points and only the user's zoom applies (M7-04, ADR-083).
            let (width, height) = match panes {
                Some(_) => (rect.width().max(1) as i32, rect.height().max(1) as i32),
                None => {
                    let device = device_size(rect, scale);
                    (device.width.max(1) as i32, device.height.max(1) as i32)
                }
            };
            known.device_scale = if panes.is_some() {
                1.0
            } else {
                f64::from(scale.get())
            };
            known
                .web_view
                .set_zoom_level(known.zoom * known.device_scale);
            known.web_view.set_size_request(width, height);
            known.fixed.set_size_request(width, height);
            match (&known.window, &panes) {
                (Some(window), _) => {
                    window.set_default_size(width, height);
                }
                (None, Some(host)) => {
                    // The pane moved, so the wrapper (and its WebView) moves with it: a
                    // split or a window resize places the same page somewhere else
                    // (ADR-080).
                    host.area.move_(
                        &known.fixed,
                        f64::from(host.origin.0 + rect.x),
                        f64::from(host.origin.1 + rect.y),
                    );
                }
                (None, None) => {}
            }
        }
        pump_pending();
        Ok(())
    }

    fn navigate(&mut self, view: ViewId, url: &str) -> Result<(), EngineError> {
        let web_view = {
            let mut state = self.state.borrow_mut();
            let known = state
                .views
                .get_mut(&view)
                .ok_or(EngineError::NoView { view })?;
            known.url = url.to_owned();
            known.awaiting_start = true;
            known.loading = false;
            known.stopping = false;
            known.suppress_finished = false;
            known.pending_title = None;
            known.find = None;
            known.pointer = Point::ORIGIN;
            known.pressed = None;
            known.cursor = Cursor::Default;
            known.frame_dirty = true;
            known.web_view.clone()
        };
        web_view.load_uri(url);
        Ok(())
    }

    fn reload(&mut self, view: ViewId) -> Result<(), EngineError> {
        let web_view = {
            let mut state = self.state.borrow_mut();
            let known = state
                .views
                .get_mut(&view)
                .ok_or(EngineError::NoView { view })?;
            known.awaiting_start = true;
            known.stopping = false;
            known.suppress_finished = false;
            known.pending_title = None;
            known.pointer = Point::ORIGIN;
            known.pressed = None;
            known.cursor = Cursor::Default;
            known.frame_dirty = true;
            known.web_view.clone()
        };
        web_view.reload();
        Ok(())
    }

    fn stop(&mut self, view: ViewId) -> Result<(), EngineError> {
        let (web_view, emitted) = {
            let mut state = self.state.borrow_mut();
            let known = state
                .views
                .get_mut(&view)
                .ok_or(EngineError::NoView { view })?;
            let web_view = known.web_view.clone();
            let was_loading = known.loading || known.awaiting_start || web_view.is_loading();
            if was_loading {
                let url = if known.url.is_empty() {
                    known.reported_url.clone()
                } else {
                    known.url.clone()
                };
                known.loading = false;
                known.awaiting_start = false;
                known.stopping = true;
                known.suppress_finished = true;
                known.frame_dirty = true;
                state.events.push(ViewEvent::LoadChanged {
                    view,
                    state: LoadState::Finished,
                    url,
                    error: None,
                });
            }
            (web_view, was_loading)
        };
        if emitted {
            web_view.stop_loading();
        }
        Ok(())
    }

    fn set_zoom(&mut self, view: ViewId, factor: f64) -> Result<(), EngineError> {
        if !factor.is_finite() || factor <= 0.0 {
            return Err(EngineError::Refused {
                reason: format!("a page zoom must be a finite positive factor, not {factor}"),
            });
        }
        let mut state = self.state.borrow_mut();
        let known = state
            .views
            .get_mut(&view)
            .ok_or(EngineError::NoView { view })?;
        // The user's zoom is multiplied by the off-screen device scale: both are ratios
        // of CSS pixels to device pixels, and WebKit has one zoom level.
        known.zoom = factor;
        known
            .web_view
            .set_zoom_level(known.zoom * known.device_scale);
        Ok(())
    }

    fn evaluate(&mut self, view: ViewId, script: &str) -> Result<String, EngineError> {
        self.evaluate_within(view, script, DEADLINE)
    }

    fn evaluate_within(
        &mut self,
        view: ViewId,
        script: &str,
        within: Duration,
    ) -> Result<String, EngineError> {
        let web_view = self
            .state
            .borrow()
            .views
            .get(&view)
            .map(|known| known.web_view.clone())
            .ok_or(EngineError::NoView { view })?;
        pump_pending();
        let slot: Rc<RefCell<Option<Result<String, String>>>> = Rc::new(RefCell::new(None));
        let target = slot.clone();
        web_view.evaluate_javascript(
            script,
            None,
            None,
            None::<&gio::Cancellable>,
            move |result| {
                let value = match result {
                    Ok(value) => Ok(value.to_str().to_string()),
                    Err(error) => Err(error.message().to_string()),
                };
                *target.borrow_mut() = Some(value);
            },
        );
        let limit = within.min(DEADLINE);
        pump_until(|| slot.borrow().is_some(), limit);
        let answer = slot.borrow_mut().take();
        match answer {
            Some(Ok(value)) => Ok(value),
            Some(Err(reason)) => Err(EngineError::Refused { reason }),
            None => Err(EngineError::Refused {
                reason: format!("the page did not answer within {limit:?}"),
            }),
        }
    }

    fn find(&mut self, view: ViewId, request: &FindRequest) -> Result<(), EngineError> {
        let (find_controller, action) = {
            let mut state = self.state.borrow_mut();
            let known = state
                .views
                .get_mut(&view)
                .ok_or(EngineError::NoView { view })?;
            let find_controller = known.find_controller.clone();
            if request.is_clear() {
                known.find = None;
                state.events.push(ViewEvent::FindChanged {
                    view,
                    query: String::new(),
                    matches: 0,
                    active: 0,
                    final_update: true,
                });
                (find_controller, FindAction::Clear)
            } else {
                let same = known.find.as_ref().is_some_and(|find| {
                    find.query == request.query() && find.match_case == request.is_match_case()
                });
                if same {
                    let mut direction = if request.is_forward() { 1_i64 } else { -1_i64 };
                    if let Some(find) = known.find.as_mut() {
                        let matches = i64::from(find.matches);
                        let active = i64::from(find.active);
                        if matches > 0 {
                            let mut next = active + direction;
                            if next > matches {
                                next = 1;
                            }
                            if next < 1 {
                                next = matches;
                            }
                            find.active = next as u32;
                        } else {
                            direction = 0;
                        }
                    }
                    let action = if direction >= 0 {
                        FindAction::Next
                    } else {
                        FindAction::Previous
                    };
                    (find_controller, action)
                } else {
                    known.find = Some(FindState {
                        query: request.query().to_owned(),
                        match_case: request.is_match_case(),
                        matches: 0,
                        active: 0,
                    });
                    (find_controller, FindAction::Search)
                }
            }
        };
        match action {
            FindAction::Clear => find_controller.search_finish(),
            FindAction::Next => find_controller.search_next(),
            FindAction::Previous => find_controller.search_previous(),
            FindAction::Search => {
                let mut options = webkit6::FindOptions::WRAP_AROUND;
                if !request.is_match_case() {
                    options |= webkit6::FindOptions::CASE_INSENSITIVE;
                }
                if !request.is_forward() {
                    options |= webkit6::FindOptions::BACKWARDS;
                }
                find_controller.search(request.query(), options.bits(), FIND_MAX_MATCHES);
            }
        }
        Ok(())
    }

    fn set_proxy(&mut self, view: ViewId, proxy: &ProxyConfig) -> Result<(), EngineError> {
        let session = self
            .state
            .borrow()
            .views
            .get(&view)
            .map(|known| known.session.clone())
            .ok_or(EngineError::NoView { view })?;
        match proxy {
            ProxyConfig::Direct => {
                session.set_proxy_settings(webkit6::NetworkProxyMode::NoProxy, None);
            }
            other => {
                let host = other.host().unwrap_or_default();
                let port = other.port().unwrap_or(0);
                let scheme = match other {
                    ProxyConfig::Http { .. } => "http",
                    ProxyConfig::Https { .. } => "https",
                    ProxyConfig::Socks5 { .. } => "socks5",
                    ProxyConfig::Direct => unreachable!("the direct arm returned above"),
                };
                let uri = format!("{scheme}://{host}:{port}");
                let settings = webkit6::NetworkProxySettings::new(Some(&uri), &[]);
                session.set_proxy_settings(webkit6::NetworkProxyMode::Custom, Some(&settings));
            }
        }
        Ok(())
    }

    fn clear_storage(&mut self, view: ViewId, origin: &str) -> Result<StorageReport, EngineError> {
        let (session, view_url) = {
            let state = self.state.borrow();
            let known = state.views.get(&view).ok_or(EngineError::NoView { view })?;
            (known.session.clone(), known.url.clone())
        };
        pump_pending();

        // Cookies: the cookie manager answers the list for this origin, so the count
        // is the engine's own number of cookies rather than a guess; the list is also
        // what the clear deletes, one cookie at a time.
        let cookie_manager = session.cookie_manager();
        let cookie_list: Vec<webkit6::soup::Cookie> = match &cookie_manager {
            Some(manager) => {
                let slot: Answer<Vec<webkit6::soup::Cookie>> = Rc::new(RefCell::new(None));
                let target = slot.clone();
                manager.cookies(origin, None::<&gio::Cancellable>, move |result| {
                    *target.borrow_mut() = Some(match result {
                        Ok(cookies) => Ok(cookies),
                        Err(error) => Err(error.message().to_string()),
                    });
                });
                pump_until(|| slot.borrow().is_some(), DEADLINE);
                match slot.borrow_mut().take() {
                    Some(Ok(cookies)) => cookies,
                    _ => Vec::new(),
                }
            }
            None => Vec::new(),
        };
        let cookies = cookie_list.len() as u64;

        // The website data manager's fetch is the engine's list of origins and the
        // kinds of data each holds.
        let manager = session
            .website_data_manager()
            .ok_or(EngineError::Unsupported {
                capability: anansi_view::EngineCapability::Storage,
                reason: "this view's WebKitNetworkSession has no website data manager",
            })?;
        let slot: Answer<Vec<webkit6::WebsiteData>> = Rc::new(RefCell::new(None));
        let target = slot.clone();
        manager.fetch(
            webkit6::WebsiteDataTypes::ALL,
            None::<&gio::Cancellable>,
            move |result| {
                *target.borrow_mut() = Some(match result {
                    Ok(data) => Ok(data),
                    Err(error) => Err(error.message().to_string()),
                });
            },
        );
        pump_until(|| slot.borrow().is_some(), DEADLINE);
        let data = match slot.borrow_mut().take() {
            Some(Ok(data)) => data,
            Some(Err(reason)) => return Err(EngineError::Refused { reason }),
            None => {
                return Err(EngineError::Refused {
                    reason: format!("WebKit did not list site data within {DEADLINE:?}"),
                });
            }
        };
        let matching: Vec<webkit6::WebsiteData> = data
            .into_iter()
            .filter(|entry| {
                entry
                    .name()
                    .is_some_and(|name| data_name_matches_origin(&name, origin))
            })
            .collect();
        let all_types = matching
            .iter()
            .fold(webkit6::WebsiteDataTypes::empty(), |acc, entry| {
                acc | entry.types()
            });
        let cache_types = webkit6::WebsiteDataTypes::MEMORY_CACHE
            | webkit6::WebsiteDataTypes::DISK_CACHE
            | webkit6::WebsiteDataTypes::OFFLINE_APPLICATION_CACHE;
        let cache = u64::from(all_types.intersects(cache_types));
        let service_workers =
            u64::from(all_types.contains(webkit6::WebsiteDataTypes::SERVICE_WORKER_REGISTRATIONS));
        let local_storage = if same_origin(&origin_of(&view_url), origin) {
            let count = match self.evaluate(
                view,
                "(() => { try { return String(Object.keys(localStorage).length); } catch (e) { return '0'; } })()",
            ) {
                Ok(answer) => answer.trim().parse::<u64>().unwrap_or(0),
                Err(_) => 0,
            };
            // The page's own origin can clear its local storage synchronously; the
            // website data manager's remove covers the rest of the stores.
            let _ = self.evaluate(
                view,
                "(() => { try { localStorage.clear(); } catch (e) {} })()",
            );
            count
        } else {
            u64::from(all_types.contains(webkit6::WebsiteDataTypes::LOCAL_STORAGE))
        };

        if !matching.is_empty() {
            let references: Vec<&webkit6::WebsiteData> = matching.iter().collect();
            let (sender, receiver) = mpsc::channel::<Result<(), String>>();
            manager.remove(
                webkit6::WebsiteDataTypes::ALL,
                &references,
                None::<&gio::Cancellable>,
                move |result| {
                    let _ = sender.send(match result {
                        Ok(()) => Ok(()),
                        Err(error) => Err(error.message().to_string()),
                    });
                },
            );
            let deadline = Instant::now() + DEADLINE;
            let mut outcome = None;
            while Instant::now() < deadline {
                pump_pending();
                match receiver.try_recv() {
                    Ok(result) => {
                        outcome = Some(result);
                        break;
                    }
                    Err(mpsc::TryRecvError::Empty) => {
                        std::thread::sleep(Duration::from_millis(2));
                    }
                    Err(mpsc::TryRecvError::Disconnected) => break,
                }
            }
            match outcome {
                Some(Ok(())) => {}
                Some(Err(reason)) => return Err(EngineError::Refused { reason }),
                None => {
                    return Err(EngineError::Refused {
                        reason: format!(
                            "WebKit did not finish clearing {origin} within {DEADLINE:?}"
                        ),
                    });
                }
            }
        }
        if let Some(manager) = &cookie_manager
            && !cookie_list.is_empty()
        {
            let remaining = Rc::new(std::cell::Cell::new(cookie_list.len()));
            for cookie in &cookie_list {
                let counter = remaining.clone();
                manager.delete_cookie(cookie, None::<&gio::Cancellable>, move |_result| {
                    counter.set(counter.get().saturating_sub(1));
                });
            }
            pump_until(|| remaining.get() == 0, DEADLINE);
        }

        Ok(StorageReport::new(
            cookies,
            local_storage,
            cache,
            service_workers,
        ))
    }

    fn take_frame(&mut self, view: ViewId) -> Result<Option<Frame>, EngineError> {
        // A pane-hosted view is drawn by its own widget in the chrome window, so there
        // is no snapshot to take and no frame to carry: the pixels never cross a file
        // (ADR-080).  The view still has to exist, because the contract's answer is
        // `NoView` for one that does not.
        if self.state.borrow().panes.is_some() {
            if !self.state.borrow().views.contains_key(&view) {
                return Err(EngineError::NoView { view });
            }
            return Ok(None);
        }
        pump_pending();
        let (target, should_start) = {
            let mut state = self.state.borrow_mut();
            let known = state
                .views
                .get_mut(&view)
                .ok_or(EngineError::NoView { view })?;
            let target = device_size(known.rect, known.scale);
            if let Some(bitmap) = known.snapshot_result.take() {
                let serial = known.serial.next();
                known.serial = serial;
                known.frame_dirty = false;
                known.bitmap = Some((serial, bitmap.clone()));
                return Ok(Some(Frame::new(view, serial, bitmap.size())));
            }
            // The widget is the device-pixel rectangle off-screen (M7-04, ADR-083):
            // the snapshot's target size is what the widget has to have been laid out
            // at, not the logical rectangle.
            let laid_out = known.web_view.width() > 0
                && known.web_view.height() > 0
                && known.web_view.width() as u32 == target.width
                && known.web_view.height() as u32 == target.height;
            let should_start = !known.snapshot_pending
                && laid_out
                && (known.frame_dirty || known.bitmap.is_none())
                && !target.is_empty();
            (target, should_start)
        };
        if should_start {
            self.start_snapshot(view, target);
        }
        Ok(None)
    }

    fn set_intercept_rules(&mut self, rules: &[RequestRule]) -> Result<(), EngineError> {
        if rules.is_empty() {
            let mut state = self.state.borrow_mut();
            // Clearing is not only "no filter in this view": the saved filter goes too, so
            // a cleared bundle leaves nothing behind in the profile (ADR-069).
            if let Some(identifier) = state.rule_filter_identifier.take() {
                let store = webkit6::UserContentFilterStore::new(
                    &filter_store_directory().to_string_lossy(),
                );
                remove_saved_filter(&store, &identifier);
            }
            state.rule_filter = None;
            for known in state.views.values() {
                known.user_content.remove_all_filters();
            }
            return Ok(());
        }
        // WebKit's content blocker is the one interface this adapter has that sees every
        // request a view makes before it leaves.  Of the five actions this contract names
        // it applies `block` and `allow`, the latter as `ignore-previous-rules` after every
        // block; `upgrade`, `redirect` and `headers` are refused here, each for its own
        // measured reason, and a set that holds one is refused whole rather than
        // half-applied -- a person who upgraded or redirected a host has no way to learn
        // that some of the requests went the way they did not ask.
        if let Some(refused) = rules
            .iter()
            .find(|rule| !matches!(rule.action(), RequestAction::Block | RequestAction::Allow))
        {
            return Err(EngineError::Refused {
                reason: format!(
                    "the WebKit adapter applies block and allow rules through \
                     WebKitUserContentFilter and cannot apply a {} rule: {}",
                    refused.action().name(),
                    refusal_of(refused.action())
                ),
            });
        }
        let mut filter_rules = Vec::new();
        for wanted in [RequestAction::Block, RequestAction::Allow] {
            for rule in rules.iter().filter(|rule| rule.action() == wanted) {
                if rule.pattern().trim().is_empty() {
                    continue;
                }
                let trigger = webkit_trigger(rule).map_err(|reason| EngineError::Refused {
                    reason: format!(
                        "the WebKit adapter cannot apply a {} rule for {}: {reason}",
                        rule.action().name(),
                        rule.pattern()
                    ),
                })?;
                let action_type = if wanted == RequestAction::Block {
                    "block"
                } else {
                    "ignore-previous-rules"
                };
                filter_rules.push(json!({
                    "trigger": trigger,
                    "action": { "type": action_type }
                }));
            }
        }
        if filter_rules.is_empty() {
            return self.set_intercept_rules(&[]);
        }
        let source =
            serde_json::to_string(&filter_rules).map_err(|error| EngineError::Refused {
                reason: format!("the WebKit request-rule filter could not be encoded: {error}"),
            })?;

        let directory = filter_store_directory();
        let _ = std::fs::create_dir_all(&directory);
        // The identifier is a hash of the filter's own source, so a filter saved under it
        // *is* these rules: the same rules again are already in force, and rules a
        // previous run saved can be loaded instead of compiled (ADR-069).
        let identifier = format!("anansi-rules-{}", fnv1a(&source));
        if self.state.borrow().rule_filter_identifier.as_deref() == Some(identifier.as_str()) {
            return Ok(());
        }
        let store = webkit6::UserContentFilterStore::new(&directory.to_string_lossy());

        let filter = match load_content_filter(&store, &identifier) {
            Some(filter) => filter,
            None => save_content_filter(&store, &identifier, &source)?,
        };
        // A rule set that replaced another takes the saved filter it replaced with it, so
        // the store holds the rules in force and not a history of every bundle the core
        // has ever sent.
        let replaced = self.state.borrow_mut().rule_filter_identifier.take();
        if let Some(replaced) = replaced
            && replaced != identifier
        {
            remove_saved_filter(&store, &replaced);
        }
        let mut state = self.state.borrow_mut();
        state.rule_filter = Some(filter.clone());
        state.rule_filter_identifier = Some(identifier);
        state.filter_store = Some(store);
        for known in state.views.values() {
            known.user_content.remove_all_filters();
            known.user_content.add_filter(&filter);
        }
        Ok(())
    }

    fn set_preload_scripts(&mut self, view: ViewId, scripts: &[String]) -> Result<(), EngineError> {
        let user_content = self
            .state
            .borrow()
            .views
            .get(&view)
            .map(|known| known.user_content.clone())
            .ok_or(EngineError::NoView { view })?;
        // Replacing the set is remove-then-add: the user content manager holds the
        // scripts of the policy that is in force, so a rule a new bundle dropped runs
        // no document again.
        user_content.remove_all_scripts();
        for source in scripts {
            let script = webkit6::UserScript::new(
                source,
                webkit6::UserContentInjectedFrames::AllFrames,
                webkit6::UserScriptInjectionTime::Start,
                &[],
                &[],
            );
            user_content.add_script(&script);
        }
        Ok(())
    }

    fn open_devtools(&mut self, view: ViewId) -> Result<(), EngineError> {
        let web_view = self
            .state
            .borrow()
            .views
            .get(&view)
            .map(|known| known.web_view.clone())
            .ok_or(EngineError::NoView { view })?;
        let inspector = web_view.inspector().ok_or(EngineError::Unsupported {
            capability: anansi_view::EngineCapability::Devtools,
            reason: "this WebKitWebView has no WebInspector",
        })?;
        inspector.show();
        pump_pending();
        let mut opened = inspector.web_view();
        if opened.is_none() {
            // The front end is created asynchronously when the inspector is shown; give
            // WebKit a moment before refusing, because a slow start is not an absence.
            pump_until(
                || {
                    opened = inspector.web_view();
                    opened.is_some()
                },
                Duration::from_secs(5),
            );
        }
        if opened.is_some() {
            Ok(())
        } else {
            Err(EngineError::Refused {
                reason: "WebKit did not create an inspector view when asked to show it".to_owned(),
            })
        }
    }

    fn accessibility_tree(&mut self, view: ViewId) -> Result<String, EngineError> {
        if !self.state.borrow().views.contains_key(&view) {
            return Err(EngineError::NoView { view });
        }
        pump_pending();
        let title = crate::a11y::window_title(view.get());
        // The walk cannot run on this thread.  The window's own accessible objects are
        // served by this process's GLib main context, so a synchronous D-Bus call made
        // here would wait for a reply only this thread could send -- the call times out
        // with nothing answered.  The reader therefore runs on a thread of its own and
        // this thread pumps until it answers, which is the shape every other wait in
        // this adapter has.
        let (sender, receiver) = mpsc::channel();
        std::thread::spawn(move || {
            let _ = sender.send(crate::a11y::accessibility_tree(&title));
        });
        let mut answer = None;
        pump_until(
            || {
                if answer.is_none() {
                    answer = receiver.try_recv().ok();
                }
                answer.is_some()
            },
            DEADLINE,
        );
        match answer {
            Some(Ok(tree)) => Ok(tree),
            Some(Err(reason)) => Err(EngineError::Refused { reason }),
            None => Err(EngineError::Refused {
                reason: "the accessibility bus did not answer the walk before the deadline"
                    .to_owned(),
            }),
        }
    }

    fn apply_permission(
        &mut self,
        view: ViewId,
        origin: &str,
        kind: &str,
        allow: bool,
    ) -> Result<(), EngineError> {
        let mut state = self.state.borrow_mut();
        {
            let known = state
                .views
                .get_mut(&view)
                .ok_or(EngineError::NoView { view })?;
            // Resolve any request WebKit is holding for this view and kind.
            let mut remaining = Vec::new();
            for pending in known.pending_permissions.drain(..) {
                let matches_kind = pending.kind == kind
                    || (kind == "camera" || kind == "microphone") && pending.kind == "media";
                let matches_origin =
                    pending.origin.is_empty() || same_origin(&pending.origin, origin);
                if matches_kind && matches_origin {
                    if allow {
                        pending.request.allow();
                    } else {
                        pending.request.deny();
                    }
                } else {
                    remaining.push(pending);
                }
            }
            known.pending_permissions = remaining;
        }
        state
            .decisions
            .insert((view, origin.to_owned(), kind.to_owned()), allow);
        Ok(())
    }

    fn pointer(&mut self, view: ViewId, event: &PointerEvent) -> Result<(), EngineError> {
        let (zoom, pointer, pressed) = {
            let mut state = self.state.borrow_mut();
            let known = state
                .views
                .get_mut(&view)
                .ok_or(EngineError::NoView { view })?;
            if event.action != PointerAction::Left {
                known.pointer = event.position;
            }
            match event.action {
                PointerAction::Pressed => known.pressed = event.button,
                PointerAction::Released => {
                    if known.pressed == event.button {
                        known.pressed = None;
                    }
                }
                PointerAction::Left => known.pressed = None,
                PointerAction::Entered | PointerAction::Moved => {}
            }
            (known.zoom, known.pointer, known.pressed)
        };
        let op = match event.action {
            PointerAction::Entered => PointerOp::Enter,
            PointerAction::Moved => PointerOp::Move,
            PointerAction::Left => PointerOp::Leave,
            PointerAction::Pressed => PointerOp::Press,
            PointerAction::Released => PointerOp::Release,
        };
        let (x, y) = css_point(pointer, zoom);
        let buttons = button_mask(pressed);
        let script = pointer_script(
            op,
            x,
            y,
            event.button,
            buttons,
            event.click_count.max(1),
            event.modifiers,
        );
        Self::eval_with_cursor(&self.state, view, script);
        if let Some(known) = self.state.borrow_mut().views.get_mut(&view) {
            known.frame_dirty = true;
        }
        Ok(())
    }

    fn wheel(&mut self, view: ViewId, event: &WheelEvent) -> Result<(), EngineError> {
        if event.modifiers.control {
            // Ctrl+wheel is page zoom, as Chromium's own wheel path makes it.  The
            // engine's own zoom level is the only one this adapter holds; the core's
            // zoom command still wins when it runs next.
            let mut state = self.state.borrow_mut();
            let known = state
                .views
                .get_mut(&view)
                .ok_or(EngineError::NoView { view })?;
            let steps = f64::from(event.delta_y.abs()).max(1.0);
            let step: f64 = if event.delta_y < 0 { 1.1 } else { 1.0 / 1.1 };
            known.zoom = (known.zoom * step.powf(steps)).clamp(0.25, 5.0);
            known
                .web_view
                .set_zoom_level(known.zoom * known.device_scale);
            known.frame_dirty = true;
            return Ok(());
        }
        let (zoom, pointer) = {
            let state = self.state.borrow();
            let known = state.views.get(&view).ok_or(EngineError::NoView { view })?;
            (known.zoom, known.pointer)
        };
        let mut delta_x = f64::from(event.delta_x) * crate::input::NOTCH_POINTS;
        let mut delta_y = f64::from(event.delta_y) * crate::input::NOTCH_POINTS;
        if event.modifiers.shift && delta_x == 0.0 {
            std::mem::swap(&mut delta_x, &mut delta_y);
        }
        let (x, y) = css_point(pointer, zoom);
        let script = scroll_script(x, y, delta_x, delta_y, event.modifiers);
        Self::eval_with_cursor(&self.state, view, script);
        if let Some(known) = self.state.borrow_mut().views.get_mut(&view) {
            known.frame_dirty = true;
        }
        Ok(())
    }

    fn key(&mut self, view: ViewId, event: &ViewKeyEvent) -> Result<(), EngineError> {
        let (web_view, script) = {
            let state = self.state.borrow();
            let known = state.views.get(&view).ok_or(EngineError::NoView { view })?;
            let kind = if event.state == KeyState::Pressed {
                "keydown"
            } else {
                "keyup"
            };
            let script = format!(
                "(function(){{var t=document.activeElement||document.body||document.documentElement;t.dispatchEvent(new KeyboardEvent('{kind}',{{key:'{key}',bubbles:true,cancelable:true,shiftKey:{shift},ctrlKey:{control},altKey:{alt},metaKey:{logo},repeat:{repeat}}}));}})();",
                key = js_escape(&event.key),
                shift = event.modifiers.shift,
                control = event.modifiers.control,
                alt = event.modifiers.alt,
                logo = event.modifiers.logo,
                repeat = event.repeat,
            );
            (known.web_view.clone(), script)
        };
        Self::eval_forget(&self.state, view, script);
        if event.state == KeyState::Pressed {
            let command = match event.key.as_str() {
                "Enter" | "Return" => Some("InsertNewline"),
                "Backspace" => Some("DeleteBackward"),
                "Delete" => Some("DeleteForward"),
                "Tab" => Some("InsertTab"),
                "ArrowLeft" | "Left" => Some("MoveLeft"),
                "ArrowRight" | "Right" => Some("MoveRight"),
                "ArrowUp" | "Up" => Some("MoveUp"),
                "ArrowDown" | "Down" => Some("MoveDown"),
                "Home" => Some("MoveToBeginningOfLine"),
                "End" => Some("MoveToEndOfLine"),
                _ => None,
            };
            if let Some(command) = command {
                web_view.execute_editing_command(command);
            }
        }
        Ok(())
    }

    fn text(&mut self, view: ViewId, text: &str) -> Result<(), EngineError> {
        let web_view = {
            let mut state = self.state.borrow_mut();
            let known = state
                .views
                .get_mut(&view)
                .ok_or(EngineError::NoView { view })?;
            known.frame_dirty = true;
            known.web_view.clone()
        };
        web_view.execute_editing_command_with_argument("InsertText", text);
        Ok(())
    }

    fn ime(&mut self, view: ViewId, event: &ImeEvent) -> Result<(), EngineError> {
        let context = {
            let mut state = self.state.borrow_mut();
            let known = state
                .views
                .get_mut(&view)
                .ok_or(EngineError::NoView { view })?;
            known.frame_dirty = true;
            Rc::clone(&known.ime)
        };
        match event {
            // A pre-edit is drawn by WebKit through the page's own input method context
            // (ADR-083): the context's `get_preedit` returns this text and WebKit draws
            // it in the focused editable element.
            ImeEvent::Preedit { text, cursor } => context.preedit(text, *cursor),
            // A commit goes through the context's `committed` signal, which WebKit
            // inserts like an input method's commit; WebKit ignores it when no
            // editable element has the focus (ADR-083).
            ImeEvent::Commit { text } => {
                let _ = context.commit(text);
            }
            ImeEvent::Cancelled => context.cancel(),
        }
        Ok(())
    }

    fn scroll(&mut self, view: ViewId, event: &ScrollEvent) -> Result<(), EngineError> {
        let (zoom, pointer) = {
            let state = self.state.borrow();
            let known = state.views.get(&view).ok_or(EngineError::NoView { view })?;
            (known.zoom, known.pointer)
        };
        let (x, y) = css_point(pointer, zoom);
        let script = scroll_script(x, y, event.delta_x, event.delta_y, Modifiers::NONE);
        Self::eval_with_cursor(&self.state, view, script);
        if let Some(known) = self.state.borrow_mut().views.get_mut(&view) {
            known.frame_dirty = true;
        }
        Ok(())
    }

    fn cursor(&mut self, view: ViewId) -> Option<Cursor> {
        self.state
            .borrow()
            .views
            .get(&view)
            .map(|known| known.cursor)
    }

    fn drain_events(&mut self, out: &mut Vec<ViewEvent>) -> usize {
        pump_pending();
        let mut state = self.state.borrow_mut();
        let mut events = std::mem::take(&mut state.events);
        let count = events.len();
        out.append(&mut events);
        count
    }
}

/// What one find call does next.
enum FindAction {
    Clear,
    Search,
    Next,
    Previous,
}

/// The `url-filter` a rule about one host needs.
///
/// A rule's `pattern` is a host, so the trigger has to say "this request's authority is
/// that host or a subdomain of it".  The content-blocker format's `if-domain` is *not*
/// that: it is about the top-level document's domain, so `if-domain: "ads.example"`
/// means "while you are on ads.example", not "requests to ads.example".  Measured on
/// WebKitGTK 2.50.3: a block rule built with `if-domain` left a subresource to that host
/// untouched and blocked the navigation to it only because that page's own domain was
/// the host (ADR-068).
fn host_url_filter(pattern: &str) -> String {
    let host = regex_escape(pattern.trim().trim_start_matches("*."));
    // No alternation: WebKit's URL-filter parser answers "Disjunctions are not supported
    // yet" to a `|`, so the end of the authority is one character class and the URL is
    // the normalised one the network layer sees, where an authority always ends in `/`,
    // `?` or `#`.
    format!("^[a-zA-Z][a-zA-Z0-9+.-]*://([^/?#]*\\.)?{host}[:/?#]")
}

/// The `url-filter` for a rule that also names a literal path prefix.
fn host_path_url_filter(pattern: &str, path: &str) -> String {
    let host = regex_escape(pattern.trim().trim_start_matches("*."));
    format!(
        "^[a-zA-Z][a-zA-Z0-9+.-]*://([^/?#]*\\.)?{host}(:[0-9]+)?{}",
        regex_escape(path)
    )
}

/// The content-blocker trigger for one request rule: the host and path in the
/// `url-filter`, the page domain in `if-domain` or `unless-domain`, the party in
/// `load-type`, and the resource kinds in `resource-type`.
///
/// WebKit's parser allows only one condition per trigger, so a rule that names
/// both included and excluded page domains is refused by name instead of being
/// widened.  The compiler never emits one.
fn webkit_trigger(rule: &RequestRule) -> Result<serde_json::Value, String> {
    let pattern = rule.pattern().trim();
    let url_filter = match rule.path() {
        None => host_url_filter(pattern),
        Some(path) => host_path_url_filter(pattern, path),
    };
    let mut trigger = serde_json::Map::new();
    trigger.insert("url-filter".to_owned(), json!(url_filter));
    if !rule.domains().is_empty() && !rule.exclude_domains().is_empty() {
        return Err(
            "the content-blocker format allows one top-document condition per rule, \
             so included and excluded page domains cannot be combined"
                .to_owned(),
        );
    }
    if !rule.domains().is_empty() {
        let domains: Vec<String> = rule
            .domains()
            .iter()
            .map(|domain| format!("*{}", domain.trim().to_ascii_lowercase()))
            .collect();
        trigger.insert("if-domain".to_owned(), json!(domains));
    } else if !rule.exclude_domains().is_empty() {
        let domains: Vec<String> = rule
            .exclude_domains()
            .iter()
            .map(|domain| format!("*{}", domain.trim().to_ascii_lowercase()))
            .collect();
        trigger.insert("unless-domain".to_owned(), json!(domains));
    }
    if let Some(party) = rule.party() {
        let load_type = match party {
            RequestParty::FirstParty => "first-party",
            RequestParty::ThirdParty => "third-party",
        };
        trigger.insert("load-type".to_owned(), json!([load_type]));
    }
    if !rule.types().is_empty() {
        let types: Vec<&str> = rule
            .types()
            .iter()
            .map(|kind| match kind {
                RequestResource::Script => "script",
                RequestResource::Image => "image",
                RequestResource::Stylesheet => "style-sheet",
                RequestResource::Font => "font",
                RequestResource::Media => "media",
                RequestResource::Subdocument => "child-document",
                RequestResource::XmlHttpRequest => "fetch",
                RequestResource::Ping => "ping",
            })
            .collect();
        trigger.insert("resource-type".to_owned(), json!(types));
    }
    Ok(serde_json::Value::Object(trigger))
}

/// Escape a host pattern so it is a literal inside a regular expression.
fn regex_escape(pattern: &str) -> String {
    let mut out = String::with_capacity(pattern.len());
    for character in pattern.chars() {
        if matches!(
            character,
            '.' | '+' | '*' | '?' | '[' | ']' | '(' | ')' | '{' | '}' | '|' | '^' | '$' | '\\'
        ) {
            out.push('\\');
        }
        out.push(character);
    }
    out
}

/// Why WebKitGTK 6.0 cannot apply one of the actions this adapter refuses.
///
/// Each sentence is a measurement, not a guess (ADR-068).  `upgrade` and `headers` are
/// the interesting ones: WebKit's content blocker *parses* `make-https` and
/// `modify-headers` — the rule list saves without complaint — and WebKitGTK 2.50.3 then
/// does not apply either of them: an `http://` load matching an upgrade rule still went
/// out as `http://`, and a request matching a `modify-headers` rule arrived with no
/// rewritten header, for a navigation and for a subresource alike.
const fn refusal_of(action: RequestAction) -> &'static str {
    match action {
        RequestAction::Block => "a block rule is what this adapter applies",
        RequestAction::Allow => "an allow rule is what this adapter applies",
        RequestAction::Upgrade => {
            "WebKit's content blocker has a make-https action and WebKitGTK 2.50.3 parses \
             it and does not apply it: a load matching an upgrade rule went out as http"
        }
        RequestAction::Headers => {
            "WebKit's content blocker has a modify-headers action and WebKitGTK 2.50.3 \
             parses it and does not apply it: a request matching the rule arrived with no \
             rewritten header"
        }
        RequestAction::Redirect => {
            "the content blocker has no redirect action, WebKitPolicyDecision has no \
             redirect decision, and the request a navigation action hands out is \
             documented as a copy whose modifications the network layer ignores"
        }
    }
}

/// Where the adapter keeps its saved content filters.
///
/// Under the profile's cache (`ANANSI_CACHE_DIR/webkit/filters`) so a filter one run
/// saved is there for the next, and in the temporary directory when no profile is set.
/// The probe reads this directory to check that an unchanged rule set does not rewrite
/// its filter (ADR-069).
#[must_use]
pub fn filter_store_directory() -> PathBuf {
    match std::env::var("ANANSI_CACHE_DIR") {
        Ok(value) if !value.is_empty() => Path::new(&value).join("webkit").join("filters"),
        _ => std::env::temp_dir().join("anansi-webkit-filters"),
    }
}

/// The saved filter `identifier` names, when the store already holds one.
///
/// A `None` here is the ordinary first-install case and not an error: the caller saves
/// the filter it compiled.
fn load_content_filter(
    store: &webkit6::UserContentFilterStore,
    identifier: &str,
) -> Option<webkit6::UserContentFilter> {
    let slot: Rc<RefCell<Option<Result<webkit6::UserContentFilter, String>>>> =
        Rc::new(RefCell::new(None));
    let target = slot.clone();
    store.load(identifier, None::<&gio::Cancellable>, move |result| {
        *target.borrow_mut() = Some(result.map_err(|error| error.message().to_string()));
    });
    pump_until(|| slot.borrow().is_some(), DEADLINE);
    slot.borrow_mut().take().and_then(Result::ok)
}

/// Delete the saved filter `identifier` names, when the store has one.
///
/// A remove that finds nothing is not an error: the store is a cache, and a filter that
/// is not there is already what the caller asked for.
fn remove_saved_filter(store: &webkit6::UserContentFilterStore, identifier: &str) {
    let done: Rc<RefCell<bool>> = Rc::new(RefCell::new(false));
    let target = done.clone();
    store.remove(identifier, None::<&gio::Cancellable>, move |_| {
        *target.borrow_mut() = true;
    });
    pump_until(|| *done.borrow(), DEADLINE);
}

/// Compile `source` and save it under `identifier`.
fn save_content_filter(
    store: &webkit6::UserContentFilterStore,
    identifier: &str,
    source: &str,
) -> Result<webkit6::UserContentFilter, EngineError> {
    let slot: Rc<RefCell<Option<Result<webkit6::UserContentFilter, String>>>> =
        Rc::new(RefCell::new(None));
    let target = slot.clone();
    let bytes = glib::Bytes::from_owned(source.to_owned());
    store.save(
        identifier,
        &bytes,
        None::<&gio::Cancellable>,
        move |result| {
            *target.borrow_mut() = Some(result.map_err(|error| error.message().to_string()));
        },
    );
    pump_until(|| slot.borrow().is_some(), DEADLINE);
    match slot.borrow_mut().take() {
        Some(Ok(filter)) => Ok(filter),
        Some(Err(reason)) => Err(EngineError::Refused {
            reason: format!("WebKit refused the request-rule filter ({source}): {reason}"),
        }),
        None => Err(EngineError::Refused {
            reason: format!("WebKit did not save the request-rule filter within {DEADLINE:?}"),
        }),
    }
}

/// A small FNV-1a hash, for naming a saved filter after its rules.
fn fnv1a(text: &str) -> u64 {
    let mut hash = 0xcbf2_9ce4_8422_2325_u64;
    for byte in text.as_bytes() {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    hash
}
