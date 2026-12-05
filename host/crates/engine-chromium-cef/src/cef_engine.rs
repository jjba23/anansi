// navigisto-engine-chromium-cef -- the CEF half (compiled with `cef-runtime`).
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! One windowless browser per view, pumped on the thread that called [`bootstrap`].
//!
//! CEF's own message loop is not run (`external_message_pump`): a host that is a
//! server cannot hand its main loop away, so [`pump_until`] turns the loop while a
//! caller waits for a load, an evaluation or a frame, and returns when the engine
//! has answered or the deadline has passed (invariant 5).

use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use cef::args::Args;
use cef::*;

use navigisto_view::{
    Engine, EngineCapabilities, EngineCapability, EngineError, Frame, FrameSerial, ImeEvent,
    KeyEvent as ViewKeyEvent, KeyState, LoadState, Modifiers, PointerAction, PointerButton,
    PointerEvent, Rect, Scale, ScrollEvent, Size, Support, ViewEvent, ViewId, WheelEvent,
    device_size,
};

use crate::Bitmap;

/// The engine's name, as [`Engine::name`], `--doctor` and the protocol spell it.
pub const NAME: &str = "chromium";

/// The CEF API version this adapter was built against.
///
/// CEF 158 refuses every app struct until the client declares it, and answers
/// `cef_api_version()` with `-1` until then (ADR-041).
const CEF_API_VERSION: i32 = 15800;

/// How long a call that has to wait for the engine waits before it gives up.
const DEADLINE: Duration = Duration::from_secs(20);

thread_local! {
    /// The command line and application CEF was started with, leaked so that CEF's
    /// pointers into them stay valid for the life of the process.
    static RUNTIME: std::cell::Cell<*mut (Args, App)> = const { std::cell::Cell::new(std::ptr::null_mut()) };
}

/// Whether [`bootstrap`] has run on this thread.
static BOOTSTRAPPED: AtomicBool = AtomicBool::new(false);

/// Whether CEF has been initialised in this process.
static INITIALIZED: AtomicBool = AtomicBool::new(false);

wrap_app! {
    struct NavigatorApp {}

    impl App {}
}

/// One view's engine-side state.
struct View {
    browser: Browser,
    /// The client CEF calls back through.  It is kept because the browser holds a
    /// pointer to it: a client dropped at the end of `attach` would leave CEF
    /// calling into freed handlers.
    _client: Client,
    rect: Rc<Cell<Rect>>,
    scale: Rc<Cell<Scale>>,
    /// The last paint CEF delivered, waiting for the frame path to mint it a serial.
    painted: Option<Paint>,
    serial: FrameSerial,
    url: String,
    /// The pixels of the last frame `take_frame` handed out, until its caller asks
    /// for them.  CEF's own buffer dies with the paint callback, so this copy is the
    /// frame's only life after it (ADR-044).
    bitmap: Option<(FrameSerial, Bitmap)>,
}

/// One paint, as CEF handed it over: the size it was painted at and its pixels.
///
/// It is separate from [`Bitmap`] because a serial is minted by the frame path, not
/// by the paint callback: the paint has no identity until `take_frame` gives it one.
struct Paint {
    size: Size,
    bytes: Vec<u8>,
}

/// What the handlers and the engine share.
#[derive(Default)]
struct State {
    views: HashMap<ViewId, View>,
    events: Vec<ViewEvent>,
    answers: Vec<(String, String)>,
}

thread_local! {
    static STATE: Rc<RefCell<State>> = Rc::new(RefCell::new(State::default()));
}

fn state() -> Rc<RefCell<State>> {
    STATE.with(Rc::clone)
}

wrap_render_handler! {
    struct NavigatorRender {
        view: ViewId,
        rect: Rc<Cell<Rect>>,
        scale: Rc<Cell<Scale>>,
    }

    impl RenderHandler {
        fn view_rect(&self, _browser: Option<&mut Browser>, rect: Option<&mut cef::Rect>) {
            let (geometry, scale) = (self.rect.get(), self.scale.get());
            let Some(rect) = rect else { return };
            // CEF asks in device pixels; the contract holds the rectangle in
            // logical points at a scale, and `device_size` is the one conversion.
            let device = device_size(geometry, scale);
            rect.x = 0;
            rect.y = 0;
            rect.width = i32::try_from(device.width).unwrap_or(0);
            rect.height = i32::try_from(device.height).unwrap_or(0);
        }

        fn on_paint(
            &self,
            _browser: Option<&mut Browser>,
            type_: PaintElementType,
            _dirty: Option<&[cef::Rect]>,
            buffer: *const u8,
            width: i32,
            height: i32,
        ) {
            // OSR paints two surfaces: the view itself, and a popup drawn over it.
            // A popup is a surface of its own and compositing it belongs to the
            // prompt list (M2); this frame is the view's page, so a popup paint is
            // not it -- taking one would make the page shrink to a menu's rectangle.
            if type_ != PaintElementType::VIEW {
                return;
            }
            let (Ok(width), Ok(height)) = (u32::try_from(width), u32::try_from(height)) else {
                return;
            };
            let size = Size::new(width, height);
            if size.is_empty() || buffer.is_null() {
                return;
            }
            // CEF's OSR buffer is `width * height` premultiplied BGRA pixels with no
            // padding: four bytes per pixel, which is also the row's stride.
            let Some(stride) = width.checked_mul(4) else {
                return;
            };
            let Some(length) = (stride as usize).checked_mul(height as usize) else {
                return;
            };
            // SAFETY: CEF's `OnPaint` documents `buffer` as `width * height` BGRA
            // pixels -- `length` bytes -- and guarantees it is valid for the length of
            // this call.  The copy is made before returning, because nothing may keep
            // CEF's buffer: it belongs to the renderer and is reused by the next paint.
            let bytes = unsafe { std::slice::from_raw_parts(buffer, length) }.to_vec();
            let view = self.view;
            STATE.with(|state| {
                if let Some(known) = state.borrow_mut().views.get_mut(&view) {
                    known.painted = Some(Paint { size, bytes });
                }
            });
        }
    }
}

wrap_display_handler! {
    struct NavigatorDisplay {
        view: ViewId,
    }

    impl DisplayHandler {
        fn on_address_change(
            &self,
            browser: Option<&mut Browser>,
            _frame: Option<&mut cef::Frame>,
            url: Option<&CefString>,
        ) {
            let view = self.view;
            let Some(url) = url else { return };
            let url = url.to_string();
            STATE.with(|state| {
                let mut state = state.borrow_mut();
                if let Some(known) = state.views.get_mut(&view) {
                    known.url.clone_from(&url);
                }
                state.events.push(ViewEvent::UrlChanged { view, url });
            });
        }

        fn on_title_change(&self, _browser: Option<&mut Browser>, title: Option<&CefString>) {
            let view = self.view;
            let title = title.map(ToString::to_string).unwrap_or_default();
            STATE.with(|state| {
                state
                    .borrow_mut()
                    .events
                    .push(ViewEvent::TitleChanged { view, title });
            });
        }

        fn on_console_message(
            &self,
            _browser: Option<&mut Browser>,
            _level: LogSeverity,
            message: Option<&CefString>,
            _source: Option<&CefString>,
            _line: i32,
        ) -> i32 {
            let Some(message) = message else { return 0 };
            // `execute_java_script` returns nothing, so an evaluated value comes
            // back through the console with the marker the call minted.
            if let Some((marker, value)) = message
                .to_string()
                .strip_prefix("navigisto-answer:")
                .and_then(|rest| rest.split_once(':'))
            {
                let (marker, value) = (marker.to_owned(), value.to_owned());
                STATE.with(|state| state.borrow_mut().answers.push((marker, value)));
            }
            0
        }
    }
}

wrap_load_handler! {
    struct NavigatorLoad {
        view: ViewId,
    }

    impl LoadHandler {
        fn on_loading_state_change(
            &self,
            browser: Option<&mut Browser>,
            is_loading: i32,
            _can_go_back: i32,
            _can_go_forward: i32,
        ) {
            let view = self.view;
            STATE.with(|state| {
                let mut state = state.borrow_mut();
                let url = state
                    .views
                    .get(&view)
                    .map(|known| known.url.clone())
                    .unwrap_or_default();
                state.events.push(ViewEvent::LoadChanged {
                    view,
                    state: if is_loading == 1 {
                        LoadState::Started
                    } else {
                        LoadState::Finished
                    },
                    url,
                    error: None,
                });
            });
        }

        fn on_load_error(
            &self,
            browser: Option<&mut Browser>,
            _frame: Option<&mut cef::Frame>,
            error_code: Errorcode,
            error_text: Option<&CefString>,
            failed_url: Option<&CefString>,
        ) {
            let view = self.view;
            let reason = error_text
                .map(ToString::to_string)
                .filter(|text| !text.is_empty())
                .unwrap_or_else(|| format!("error {}", error_code.get_raw()));
            let url = failed_url.map(ToString::to_string).unwrap_or_default();
            STATE.with(|state| {
                state.borrow_mut().events.push(ViewEvent::LoadChanged {
                    view,
                    state: LoadState::Failed,
                    url,
                    error: Some(reason),
                });
            });
        }
    }
}

wrap_life_span_handler! {
    struct NavigatorLife {}

    impl LifeSpanHandler {}
}

wrap_client! {
    struct NavigatorClient {
        render: RenderHandler,
        display: DisplayHandler,
        load: LoadHandler,
        life: LifeSpanHandler,
    }

    impl Client {
        fn render_handler(&self) -> Option<RenderHandler> {
            Some(self.render.clone())
        }

        fn display_handler(&self) -> Option<DisplayHandler> {
            Some(self.display.clone())
        }

        fn load_handler(&self) -> Option<LoadHandler> {
            Some(self.load.clone())
        }

        fn life_span_handler(&self) -> Option<LifeSpanHandler> {
            Some(self.life.clone())
        }
    }
}

/// Call this first, on the thread that will run CEF, and answer this process's
/// exit code when it is a child process.
///
/// It declares the API version, runs `cef_execute_process` -- which turns the
/// processes CEF spawns, by re-executing this binary with `--type=...`, into their
/// own role -- and then initialises CEF for the browser process.  Everything CEF
/// keeps a pointer into (the command line, the application) is leaked on purpose:
/// CEF uses both again when it spawns a child, and a value dropped at the end of
/// this call would be a dangling pointer.
///
/// # Errors
///
/// The sentence CEF's own initialisation gives when it declines to start.  The
/// sandbox is never disabled to make it start (README.org, invariant 7).
pub fn bootstrap() -> Result<Option<i32>, &'static str> {
    // CEF 158: the version must be declared before anything else (ADR-041).
    unsafe {
        let _ = cef::sys::cef_api_hash(CEF_API_VERSION, 0);
    }
    let args = Args::new();
    let mut app = NavigatorApp::new();
    let exit = cef::execute_process(
        Some(args.as_main_args()),
        Some(&mut app),
        std::ptr::null_mut(),
    );
    if exit >= 0 {
        return Ok(Some(exit));
    }

    let cache = std::env::var_os("NAVIGISTO_CACHE_DIR")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| std::env::temp_dir().join("navigisto-cef"))
        .join("chromium");
    let _ = std::fs::create_dir_all(&cache);
    let mut settings = Settings::default();
    settings.windowless_rendering_enabled = 1;
    settings.external_message_pump = 1;
    settings.log_severity = LogSeverity::INFO;
    // The profile belongs to this browser and lives where the host's data
    // directory is, never in CEF's own `$HOME/.config/cef_user_data`.
    settings.root_cache_path = CefString::from(cache.to_string_lossy().as_ref());
    let initialised = cef::initialize(
        Some(args.as_main_args()),
        Some(&settings),
        Some(&mut app),
        std::ptr::null_mut(),
    );
    if initialised != 1 {
        return Err("CEF refused to initialise on this thread");
    }
    // Kept for the life of the process: CEF holds pointers into both.
    let runtime: &'static mut (Args, App) = Box::leak(Box::new((args, app)));
    RUNTIME.with(|slot| slot.set(runtime as *mut (Args, App)));
    BOOTSTRAPPED.store(true, Ordering::SeqCst);
    INITIALIZED.store(true, Ordering::SeqCst);
    Ok(None)
}

/// Chromium, as one engine behind the view contract.
///
/// It is a handle: cloning gives a second handle to the same process-wide CEF
/// instance, which is what a host needs when one goes into a display backend and
/// one stays on the control plane.
#[derive(Clone)]
pub struct ChromiumEngine {
    state: Rc<RefCell<State>>,
}

impl std::fmt::Debug for ChromiumEngine {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("ChromiumEngine")
            .field("views", &self.state.borrow().views.len())
            .finish_non_exhaustive()
    }
}

impl ChromiumEngine {
    /// The engine handle for a process [`bootstrap`] has already initialised.
    ///
    /// # Errors
    ///
    /// The sentence that says CEF was never initialised on this thread.
    pub fn new() -> Result<Self, &'static str> {
        if !BOOTSTRAPPED.load(Ordering::SeqCst) || !INITIALIZED.load(Ordering::SeqCst) {
            return Err(
                "CEF runs on the thread that bootstrapped it, and `bootstrap` has not returned \
                 successfully on this one: call it first, from the process's main thread (ADR-041)",
            );
        }
        Ok(Self { state: state() })
    }

    /// Whether this build can drive Chromium.
    #[must_use]
    pub const fn available() -> bool {
        true
    }

    fn view(&self, view: ViewId) -> Result<Browser, EngineError> {
        self.state
            .borrow()
            .views
            .get(&view)
            .map(|known| known.browser.clone())
            .ok_or(EngineError::NoView { view })
    }

    fn host(&self, view: ViewId) -> Result<BrowserHost, EngineError> {
        self.view(view)?.host().ok_or(EngineError::NoView { view })
    }

    /// The pixels of frame `serial` of `view`, when this engine still holds them.
    ///
    /// This is the engine's own interface and not [`navigisto_view::Engine`]'s: a
    /// frame in the display contract is a size and a serial and no pixels (README.org,
    /// invariant 1, and `navigisto_view::Frame` says why), while the pixels are CEF's
    /// output in CEF's layout.  The adapter copies each paint into a [`Bitmap`] and
    /// keeps it beside the serial `take_frame` minted, so a caller asks for the frame
    /// it was told about: a stale serial answers `None` rather than another frame's
    /// picture.
    ///
    /// The host is the only caller, and it is the one that puts the pixels where the
    /// window can read them (ADR-044).
    pub fn take_bitmap(&mut self, view: ViewId, serial: FrameSerial) -> Option<Bitmap> {
        let mut state = self.state.borrow_mut();
        let known = state.views.get_mut(&view)?;
        match known.bitmap.take() {
            Some((minted, bitmap)) if minted == serial => Some(bitmap),
            // The request was for a frame this engine no longer holds; put the newer
            // one back, so asking twice for a stale serial does not destroy the frame
            // that is actually current.
            other => {
                known.bitmap = other;
                None
            }
        }
    }
}

/// Pump CEF's message loop until `done` answers true or the deadline passes.
fn pump_until(done: impl Fn() -> bool) -> bool {
    let deadline = Instant::now() + DEADLINE;
    while Instant::now() < deadline {
        cef::do_message_loop_work();
        if done() {
            return true;
        }
        std::thread::sleep(Duration::from_millis(1));
    }
    done()
}

impl Engine for ChromiumEngine {
    fn name(&self) -> &'static str {
        NAME
    }

    fn capabilities(&self) -> EngineCapabilities {
        EngineCapabilities::declare(|capability| match capability {
            EngineCapability::Navigate
            | EngineCapability::Evaluate
            | EngineCapability::ForwardedInput
            | EngineCapability::Frames => Support::Yes,
            EngineCapability::Video => Support::Negotiated {
                reason: "OSR playback exists, but the codecs are the pinned distribution's and \
                         the pacing is the host's compositor",
            },
            EngineCapability::AccessibilityTree => Support::No {
                reason: "this adapter does not export the page's accessibility tree yet",
            },
        })
    }

    fn attach(&mut self, view: ViewId, rect: Rect, scale: Scale) -> Result<(), EngineError> {
        if self.state.borrow().views.contains_key(&view) {
            return Err(EngineError::AlreadyAttached { view });
        }
        let known_rect = Rc::new(Cell::new(rect));
        let known_scale = Rc::new(Cell::new(scale));
        let mut client = NavigatorClient::new(
            NavigatorRender::new(view, Rc::clone(&known_rect), Rc::clone(&known_scale)),
            NavigatorDisplay::new(view),
            NavigatorLoad::new(view),
            NavigatorLife::new(),
        );
        let window_info = WindowInfo::default().set_as_windowless(0);
        let mut browser_settings = BrowserSettings::default();
        browser_settings.windowless_frame_rate = 30;
        let blank = CefString::from("about:blank");
        let browser = browser_host_create_browser_sync(
            Some(&window_info),
            Some(&mut client),
            Some(&blank),
            Some(&browser_settings),
            None,
            None,
        );
        let browser = browser.ok_or_else(|| EngineError::Refused {
            reason: "CEF refused to create a windowless browser for this view".to_owned(),
        })?;
        {
            let mut state = self.state.borrow_mut();
            state.views.insert(
                view,
                View {
                    browser,
                    _client: client,
                    rect: known_rect,
                    scale: known_scale,
                    painted: None,
                    serial: FrameSerial::new(0),
                    url: String::new(),
                    bitmap: None,
                },
            );
        }
        // An off-screen browser is created *hidden*, and a hidden browser is a browser
        // CEF paints nothing for: `was_resized` and `invalidate` are requests a hidden
        // view never answers, which is a window with a page area and no page in it.
        // Showing it is what starts the frames (ADR-041's spike and ADR-044); the size
        // and the invalidation are the rest of the sequence OSR needs, asked here so a
        // view that is attached and never resized still paints once.
        let host = self.host(view)?;
        host.was_hidden(0);
        host.was_resized();
        host.invalidate(PaintElementType::VIEW);
        Ok(())
    }

    fn destroy(&mut self, view: ViewId) -> Result<(), EngineError> {
        let known = {
            let mut state = self.state.borrow_mut();
            let known = state
                .views
                .remove(&view)
                .ok_or(EngineError::NoView { view })?;
            known
        };
        if let Some(host) = known.browser.host() {
            host.close_browser(1);
        }
        // CEF tears the browser down on this thread's loop; a few pumped turns
        // deliver the close, and the handle is released either way.
        for _ in 0..8 {
            cef::do_message_loop_work();
        }
        Ok(())
    }

    fn focus(&mut self, view: ViewId, focused: bool) -> Result<(), EngineError> {
        self.host(view)?.set_focus(i32::from(focused));
        Ok(())
    }

    fn set_view_rect(&mut self, view: ViewId, rect: Rect, scale: Scale) -> Result<(), EngineError> {
        let host = self.host(view)?;
        {
            let mut state = self.state.borrow_mut();
            let known = state
                .views
                .get_mut(&view)
                .ok_or(EngineError::NoView { view })?;
            known.rect.set(rect);
            known.scale.set(scale);
        }
        // OSR does not paint until CEF is told the view was resized and asked for
        // an invalidation (ADR-041's spike recorded exactly that).
        host.was_resized();
        host.invalidate(PaintElementType::VIEW);
        Ok(())
    }

    fn navigate(&mut self, view: ViewId, url: &str) -> Result<(), EngineError> {
        let frame = self.view(view)?.main_frame().ok_or(EngineError::Refused {
            reason: "the browser has no main frame yet, so there is nothing to load in".to_owned(),
        })?;
        {
            let mut state = self.state.borrow_mut();
            if let Some(known) = state.views.get_mut(&view) {
                known.url = url.to_owned();
            }
            state.events.push(ViewEvent::LoadChanged {
                view,
                state: LoadState::Started,
                url: url.to_owned(),
                error: None,
            });
        }
        frame.load_url(Some(&CefString::from(url)));
        Ok(())
    }

    fn evaluate(&mut self, view: ViewId, script: &str) -> Result<String, EngineError> {
        let frame = self.view(view)?.main_frame().ok_or(EngineError::Refused {
            reason: "the browser has no main frame yet, so there is nothing to evaluate in"
                .to_owned(),
        })?;
        let marker = format!("{}", self.state.borrow().answers.len());
        let wrapped = format!(
            "console.log('navigisto-answer:{marker}:' + String((function(){{ return ({script}); }})()))"
        );
        frame.execute_java_script(
            Some(&CefString::from(wrapped.as_str())),
            Some(&CefString::from("navigisto:evaluate")),
            0,
        );
        let answered = pump_until(|| {
            self.state
                .borrow()
                .answers
                .iter()
                .any(|(answer, _)| answer == &marker)
        });
        if !answered {
            return Err(EngineError::Refused {
                reason: format!(
                    "the page did not answer {script:?} within {} seconds",
                    DEADLINE.as_secs()
                ),
            });
        }
        let mut state = self.state.borrow_mut();
        let index = state
            .answers
            .iter()
            .position(|(answer, _)| answer == &marker)
            .ok_or(EngineError::Refused {
                reason: "the answer disappeared before it could be read".to_owned(),
            })?;
        Ok(state.answers.remove(index).1)
    }

    fn take_frame(&mut self, view: ViewId) -> Result<Option<Frame>, EngineError> {
        // A frame arrives on the message loop, so asking for one is also a turn of
        // it: an engine that waited for a paint nobody pumped would never paint.
        for _ in 0..4 {
            cef::do_message_loop_work();
        }
        let mut state = self.state.borrow_mut();
        let known = state
            .views
            .get_mut(&view)
            .ok_or(EngineError::NoView { view })?;
        let Some(paint) = known.painted.take() else {
            return Ok(None);
        };
        known.serial = known.serial.next();
        let serial = known.serial;
        let Paint { size, bytes } = paint;
        // The copy is exactly what CEF painted, at the size it painted it, so the
        // constructor cannot refuse it; the `else` keeps a hypothetical refusal from
        // turning into a frame with somebody else's pixels beside it.
        known.bitmap = Bitmap::new(size, bytes).ok().map(|bitmap| (serial, bitmap));
        Ok(Some(Frame::new(view, serial, size)))
    }

    fn pointer(&mut self, view: ViewId, event: &PointerEvent) -> Result<(), EngineError> {
        let host = self.host(view)?;
        let mut mouse = MouseEvent::default();
        mouse.x = event.position.x;
        mouse.y = event.position.y;
        match event.action {
            PointerAction::Left => host.send_mouse_move_event(Some(&mouse), 1),
            PointerAction::Moved | PointerAction::Entered => {
                host.send_mouse_move_event(Some(&mouse), 0);
            }
            PointerAction::Pressed | PointerAction::Released => {
                let button = match event.button.unwrap_or(PointerButton::Primary) {
                    PointerButton::Middle => MouseButtonType::MIDDLE,
                    PointerButton::Secondary => MouseButtonType::RIGHT,
                    PointerButton::Primary | PointerButton::Back | PointerButton::Forward => {
                        MouseButtonType::LEFT
                    }
                };
                host.send_mouse_click_event(
                    Some(&mouse),
                    button,
                    i32::from(event.action == PointerAction::Released),
                    1,
                );
            }
        }
        Ok(())
    }

    fn wheel(&mut self, view: ViewId, event: &WheelEvent) -> Result<(), EngineError> {
        let mut mouse = MouseEvent::default();
        mouse.x = 0;
        mouse.y = 0;
        self.host(view)?
            .send_mouse_wheel_event(Some(&mouse), event.delta_x, event.delta_y);
        Ok(())
    }

    fn key(&mut self, view: ViewId, event: &ViewKeyEvent) -> Result<(), EngineError> {
        let host = self.host(view)?;
        let Some((code, character)) = key_code(&event.key) else {
            return Ok(());
        };
        let modifiers = modifiers(event.modifiers);
        if event.state == KeyState::Pressed {
            let mut down = cef::KeyEvent::default();
            down.type_ = KeyEventType::RAWKEYDOWN;
            down.modifiers = modifiers;
            down.windows_key_code = code;
            down.native_key_code = code;
            host.send_key_event(Some(&down));
            if let Some(character) = character {
                let mut typed = cef::KeyEvent::default();
                typed.type_ = KeyEventType::CHAR;
                typed.modifiers = modifiers;
                typed.windows_key_code = code;
                typed.native_key_code = code;
                typed.character = character;
                typed.unmodified_character = character;
                host.send_key_event(Some(&typed));
            }
        } else {
            let mut up = cef::KeyEvent::default();
            up.type_ = KeyEventType::KEYUP;
            up.modifiers = modifiers;
            up.windows_key_code = code;
            up.native_key_code = code;
            host.send_key_event(Some(&up));
        }
        Ok(())
    }

    fn text(&mut self, view: ViewId, text: &str) -> Result<(), EngineError> {
        let host = self.host(view)?;
        for character in text.encode_utf16() {
            // A typed character is a keystroke and not just a code point: the page
            // sees the key go down, the text, and the key come up, in that order.
            let code = i32::from(u8::try_from(character).unwrap_or(0).to_ascii_uppercase());
            let mut down = cef::KeyEvent::default();
            down.type_ = KeyEventType::RAWKEYDOWN;
            down.windows_key_code = code;
            down.native_key_code = code;
            host.send_key_event(Some(&down));
            let mut typed = cef::KeyEvent::default();
            typed.type_ = KeyEventType::CHAR;
            typed.windows_key_code = code;
            typed.native_key_code = code;
            typed.character = character;
            typed.unmodified_character = character;
            host.send_key_event(Some(&typed));
            let mut up = cef::KeyEvent::default();
            up.type_ = KeyEventType::KEYUP;
            up.windows_key_code = code;
            up.native_key_code = code;
            host.send_key_event(Some(&up));
        }
        // The events are queued on the message loop; two turns of it are what a
        // caller of `text` needs to see the text in the field it typed into.
        for _ in 0..2 {
            cef::do_message_loop_work();
        }
        Ok(())
    }

    fn ime(&mut self, view: ViewId, event: &ImeEvent) -> Result<(), EngineError> {
        let host = self.host(view)?;
        match event {
            ImeEvent::Commit { text } => {
                host.ime_commit_text(Some(&CefString::from(text.as_str())), None, 0);
            }
            ImeEvent::Preedit { text, .. } => {
                host.ime_set_composition(Some(&CefString::from(text.as_str())), None, None, None);
            }
            ImeEvent::Cancelled => host.ime_cancel_composition(),
        }
        Ok(())
    }

    fn scroll(&mut self, view: ViewId, event: &ScrollEvent) -> Result<(), EngineError> {
        let mut mouse = MouseEvent::default();
        mouse.x = 0;
        mouse.y = 0;
        // A gesture is in logical points and CEF's wheel is in notches of 40.
        let notches = |delta: f64| (delta / 40.0).round() as i32;
        self.host(view)?.send_mouse_wheel_event(
            Some(&mouse),
            notches(event.delta_x),
            notches(event.delta_y),
        );
        Ok(())
    }

    fn drain_events(&mut self, out: &mut Vec<ViewEvent>) -> usize {
        // Draining is where the host polls, and polling is the only thing that
        // turns this thread's CEF loop: an engine that answered from a queue
        // nobody pumped would never load a page at all.
        for _ in 0..4 {
            cef::do_message_loop_work();
        }
        let mut state = self.state.borrow_mut();
        let drained = std::mem::take(&mut state.events);
        let count = drained.len();
        out.extend(drained);
        count
    }
}

impl Drop for ChromiumEngine {
    fn drop(&mut self) {
        // The last handle owns the process-wide CEF instance: views are closed
        // first, so CEF is never shut down with a browser still attached.
        if Rc::strong_count(&self.state) > 1 {
            return;
        }
        let browsers: Vec<Browser> = self
            .state
            .borrow_mut()
            .views
            .drain()
            .map(|(_, known)| known.browser)
            .collect();
        for browser in browsers {
            if let Some(host) = browser.host() {
                host.close_browser(1);
            }
        }
        for _ in 0..8 {
            cef::do_message_loop_work();
        }
        if INITIALIZED.swap(false, Ordering::SeqCst) {
            cef::shutdown();
        }
    }
}

/// The Windows virtual key code for a platform key name, and the character it
/// types when it types one.
fn key_code(key: &str) -> Option<(i32, Option<u16>)> {
    let single = {
        let mut characters = key.chars();
        match (characters.next(), characters.next()) {
            (Some(character), None) => Some(character),
            _ => None,
        }
    };
    if let Some(character) = single {
        let upper = character.to_ascii_uppercase();
        if upper.is_ascii_alphanumeric() {
            return Some((i32::from(upper as u8), Some(character as u16)));
        }
        let code = match character {
            ' ' => 32,
            '\t' => 9,
            '\r' | '\n' => 13,
            _ => return None,
        };
        return Some((code, Some(character as u16)));
    }
    let code = match key {
        "Return" | "Enter" => 13,
        "Tab" => 9,
        "Backspace" => 8,
        "Escape" => 27,
        "Delete" => 46,
        "Left" => 37,
        "Up" => 38,
        "Right" => 39,
        "Down" => 40,
        "Home" => 36,
        "End" => 35,
        "PageUp" => 33,
        "PageDown" => 34,
        "Shift" => 16,
        "Control" => 17,
        "Alt" => 18,
        _ => return None,
    };
    Some((code, None))
}

/// CEF's modifier mask from the contract's four flags.
fn modifiers(modifiers: Modifiers) -> u32 {
    let mut mask = 0;
    if modifiers.shift {
        mask |= 1 << 1;
    }
    if modifiers.control {
        mask |= 1 << 2;
    }
    if modifiers.alt {
        mask |= 1 << 3;
    }
    if modifiers.logo {
        mask |= 1 << 4;
    }
    mask
}
