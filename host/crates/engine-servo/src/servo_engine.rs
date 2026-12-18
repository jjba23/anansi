// anansi-engine-servo -- the libservo half (compiled with `servo-runtime`).
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! One windowless `libservo` WebView per view, on a software rendering surface and
//! pumped on the thread that created it (M12, ADR-082).

use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::path::Path;
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use dpi::PhysicalSize;
use euclid::Scale as EuclidScale;
use servo::{
    Code, CompositionEvent, CompositionState, Cursor as ServoCursor, DeviceIntPoint, DeviceIntRect,
    DevicePoint, EventLoopWaker, InputEvent, JSValue, Key, KeyState as ServoKeyState,
    KeyboardEvent as ServoKeyboardEvent, LoadStatus, Location, Modifiers as ServoModifiers,
    MouseButton as ServoMouseButton, MouseButtonAction, MouseButtonEvent, MouseLeftViewportEvent,
    MouseMoveEvent, RenderingContext, Servo, ServoBuilder, SoftwareRenderingContext, WebView,
    WebViewBuilder, WebViewDelegate, WebViewPoint, WheelDelta, WheelEvent, WheelMode,
};
use url::Url;

use anansi_view::{
    Bitmap, Cursor, Engine, EngineCapabilities, EngineError, FindRequest, Frame, FrameSerial,
    ImeEvent, KeyEvent as ViewKeyEvent, KeyState, LoadState, Modifiers, PointerAction,
    PointerButton, PointerEvent, ProxyConfig, Rect, Scale, ScrollEvent, Size, StorageReport,
    ViewEvent, ViewId, WheelEvent as ViewWheelEvent, device_size,
};

use crate::input::{device_point, scroll_delta, wheel_delta};
use crate::{NAME, capabilities};

/// How long a call that waits for the page waits before it gives up.
const DEADLINE: Duration = Duration::from_secs(20);

/// Whether [`bootstrap`] has run in this process.
static BOOTSTRAPPED: AtomicBool = AtomicBool::new(false);

thread_local! {
    /// The state every handle to this process's engine shares.  `libservo` is
    /// `Rc`-based, so the state lives on the thread that bootstrapped it.
    static STATE: Rc<RefCell<State>> = Rc::new(RefCell::new(State::default()));
}

fn state() -> Rc<RefCell<State>> {
    STATE.with(Rc::clone)
}

/// The waker `libservo` calls when it has work for the embedder.
///
/// The host pumps `spin_event_loop` from its own frame clock and from every
/// engine call that waits, so a wake is a no-op: there is no toolkit loop here to
/// wake, and the host is already the loop.
struct ServoWaker;

impl EventLoopWaker for ServoWaker {
    fn clone_box(&self) -> Box<dyn EventLoopWaker> {
        Box::new(Self)
    }

    fn wake(&self) {}
}

/// One view's engine-side state.
struct View {
    webview: WebView,
    context: Rc<SoftwareRenderingContext>,
    rect: Rect,
    scale: Scale,
    /// The URL the view was last told to load, and the one its events name.
    url: Rc<RefCell<String>>,
    /// Whether the page has painted since the last frame was taken.
    frame_dirty: Rc<Cell<bool>>,
    /// The last load state the delegate reported: 0 none, 1 started, 2 finished.
    /// A load reports `Started` and `HeadParsed` on its way to `Complete`, and the
    /// protocol wants one started report; this is what keeps them from doubling.
    phase: Rc<Cell<u8>>,
    /// The pixels of the last frame `take_frame` handed out, until its caller
    /// asks for them.
    bitmap: Option<(FrameSerial, Bitmap)>,
    serial: FrameSerial,
    /// Where the pointer last was, in Servo's device pixels.  A wheel event
    /// carries no position of its own and scrolls the scroller under the pointer.
    pointer: DevicePoint,
}

/// What the handlers and the engine share.
#[derive(Default)]
struct State {
    servo: Option<Servo>,
    views: HashMap<ViewId, View>,
    events: Rc<RefCell<Vec<ViewEvent>>>,
}

/// The delegate `libservo` reports a view's facts to.
struct ServoViewDelegate {
    view: ViewId,
    events: Rc<RefCell<Vec<ViewEvent>>>,
    url: Rc<RefCell<String>>,
    frame_dirty: Rc<Cell<bool>>,
    phase: Rc<Cell<u8>>,
    /// `false` while the WebView's own initial `about:blank` load settles: its
    /// events are libservo's startup, not the core's page.
    ready: Rc<Cell<bool>>,
    /// Set when the initial `about:blank` load completes, so `attach` can wait for
    /// it before it lets a navigation in.
    settled: Rc<Cell<bool>>,
}

impl ServoViewDelegate {
    /// Push a load-state event when it is a change the core has not been told yet.
    fn report_load(&self, state: LoadState) {
        let phase = match state {
            LoadState::Started => 1,
            LoadState::Finished | LoadState::Failed => 2,
        };
        if self.phase.get() == phase {
            return;
        }
        self.phase.set(phase);
        let url = self.url.borrow().clone();
        if url.is_empty() {
            return;
        }
        self.events.borrow_mut().push(ViewEvent::LoadChanged {
            view: self.view,
            state,
            url,
            error: None,
        });
    }
}

impl WebViewDelegate for ServoViewDelegate {
    /// The page's URL changed: report it to the core.
    fn notify_url_changed(&self, _webview: WebView, url: Url) {
        if !self.ready.get() {
            return;
        }
        let text = url.to_string();
        *self.url.borrow_mut() = text.clone();
        self.events.borrow_mut().push(ViewEvent::UrlChanged {
            view: self.view,
            url: text,
        });
    }

    /// The page's title changed: report it, empty title included.
    fn notify_page_title_changed(&self, _webview: WebView, title: Option<String>) {
        if !self.ready.get() {
            return;
        }
        self.events.borrow_mut().push(ViewEvent::TitleChanged {
            view: self.view,
            title: title.unwrap_or_default(),
        });
    }

    /// The load's state changed: `Complete` is the finished report, `Stopped`
    /// is a load the page itself stopped, and `Started`/`HeadParsed` are the
    /// started report.
    fn notify_load_status_changed(&self, _webview: WebView, status: LoadStatus) {
        if !self.ready.get() {
            if status == LoadStatus::Complete {
                self.settled.set(true);
            }
            return;
        }
        match status {
            LoadStatus::Started | LoadStatus::HeadParsed => {
                self.report_load(LoadState::Started);
            }
            LoadStatus::Complete | LoadStatus::Stopped => {
                self.report_load(LoadState::Finished);
            }
        }
    }

    /// A new frame is ready to be painted and read back.
    fn notify_new_frame_ready(&self, _webview: WebView) {
        if self.ready.get() {
            self.frame_dirty.set(true);
        }
    }

    /// The page's pipeline panicked: the page is gone, and the crash is the
    /// terminal report until the view is asked for another document.
    fn notify_crashed(&self, _webview: WebView, reason: String, _backtrace: Option<String>) {
        if !self.ready.get() {
            return;
        }
        self.frame_dirty.set(false);
        self.events.borrow_mut().push(ViewEvent::Crashed {
            view: self.view,
            reason: Some(reason),
        });
    }
}

/// Call this first, on the thread that will run Servo.
///
/// It installs the process's `rustls` crypto provider -- `libservo`'s network
/// stack asks for one when it loads an `https:` page -- and records that this
/// thread may now create the engine.  The call is idempotent.
///
/// # Errors
///
/// The sentence `ServoEngine::new` gives when it is asked to run before this
/// call has succeeded on the thread.
pub fn bootstrap() -> Result<(), String> {
    let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
    BOOTSTRAPPED.store(true, Ordering::SeqCst);
    Ok(())
}

/// Servo, as one engine behind the view contract.
///
/// It is a handle to the thread's one `libservo` instance, so cloning gives a
/// second handle to the same process-wide engine, which is what the host wants
/// when one handle goes into a display backend and one stays on the control plane.
#[derive(Clone)]
pub struct ServoEngine {
    state: Rc<RefCell<State>>,
}

impl std::fmt::Debug for ServoEngine {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("ServoEngine")
            .field("views", &self.state.borrow().views.len())
            .finish_non_exhaustive()
    }
}

impl ServoEngine {
    /// The engine handle for a process [`bootstrap`] has set up.
    ///
    /// # Errors
    ///
    /// The sentence that says Servo was not bootstrapped on this thread.
    pub fn new() -> Result<Self, &'static str> {
        if !BOOTSTRAPPED.load(Ordering::SeqCst) {
            return Err(
                "Servo is driven from the thread that called `bootstrap`, and it has not run on \
                 this thread: call `anansi_engine_servo::bootstrap()` first (ADR-082)",
            );
        }
        Ok(Self { state: state() })
    }

    /// Whether this build can drive Servo.
    #[must_use]
    pub const fn available() -> bool {
        true
    }

    fn known(&self, view: ViewId) -> Result<(), EngineError> {
        if self.state.borrow().views.contains_key(&view) {
            Ok(())
        } else {
            Err(EngineError::NoView { view })
        }
    }

    /// The view's webview and the shared "paint is stale" flag, cloned so that
    /// no state borrow is held while libservo is called.
    fn view_handles(&self, view: ViewId) -> Result<(WebView, Rc<Cell<bool>>), EngineError> {
        let state = self.state.borrow();
        let known = state.views.get(&view).ok_or(EngineError::NoView { view })?;
        Ok((known.webview.clone(), Rc::clone(&known.frame_dirty)))
    }

    /// Turn Servo's event loop a few turns.
    ///
    /// `libservo` hands the embedder a message pump this way; the host calls the
    /// adapter from its frame clock and from the calls that wait, so turning the
    /// loop here is the same shape Chromium's `do_message_loop_work` has
    /// (ADR-042).
    fn spin(&self) {
        let servo = self.state.borrow().servo.clone();
        if let Some(servo) = servo {
            servo.spin_event_loop();
        }
    }

    /// Paint `view` and read the software surface back as a bitmap.
    ///
    /// The frame is the page's own pixels from `SoftwareRenderingContext`,
    /// converted to the contract's premultiplied BGRA (ADR-044).  A surface that
    /// could not be read answers `None`, and the caller reports no frame rather
    /// than an empty one.
    fn paint_bitmap(&self, view: ViewId) -> Result<Option<Bitmap>, EngineError> {
        let (webview, context, rect, scale) = {
            let state = self.state.borrow();
            let known = state.views.get(&view).ok_or(EngineError::NoView { view })?;
            (
                known.webview.clone(),
                Rc::clone(&known.context),
                known.rect,
                known.scale,
            )
        };
        let device = device_size(rect, scale);
        let width = device.width.max(1);
        let height = device.height.max(1);
        webview.paint();
        let region = DeviceIntRect::new(
            DeviceIntPoint::zero(),
            DeviceIntPoint::new(
                i32::try_from(width).unwrap_or(i32::MAX),
                i32::try_from(height).unwrap_or(i32::MAX),
            ),
        );
        let Some(image) = context.read_to_image(region) else {
            return Ok(None);
        };
        let size = Size::new(image.width(), image.height());
        let bytes = premultiplied_bgra(image.as_raw());
        Ok(Bitmap::new(size, bytes).ok())
    }

    /// The pixels of frame `serial` of `view`, when this engine still holds them.
    ///
    /// This is the engine's own interface and not [`anansi_view::Engine`]'s: a
    /// frame in the display contract is a size and a serial and no pixels.
    #[must_use]
    pub fn take_bitmap(&mut self, view: ViewId, serial: FrameSerial) -> Option<Bitmap> {
        let state = self.state.borrow();
        let known = state.views.get(&view)?;
        match known.bitmap.as_ref() {
            Some((saved, bitmap)) if *saved == serial => Some(bitmap.clone()),
            _ => None,
        }
    }

    /// Write the view's current page as a 24-bit BMP screenshot.
    ///
    /// # Errors
    ///
    /// A sentence naming the view that does not exist, a frame that could not be
    /// read off the software surface, or the file that could not be written.
    pub fn save_screenshot(&mut self, view: ViewId, path: &Path) -> Result<(), EngineError> {
        self.known(view)?;
        self.spin();
        let bitmap = self
            .paint_bitmap(view)?
            .ok_or_else(|| EngineError::Refused {
                reason: format!("Servo produced no frame for {view} to save as a BMP"),
            })?;
        write_bmp(path, &bitmap).map_err(|reason| EngineError::Refused { reason })
    }
}

impl Engine for ServoEngine {
    fn name(&self) -> &'static str {
        NAME
    }

    fn capabilities(&self) -> EngineCapabilities {
        capabilities::engine_capabilities()
    }

    fn attach(&mut self, view: ViewId, rect: Rect, scale: Scale) -> Result<(), EngineError> {
        let mut state = self.state.borrow_mut();
        if state.views.contains_key(&view) {
            return Err(EngineError::AlreadyAttached { view });
        }
        if state.servo.is_none() {
            // One `Servo` per process: `Servo::new` sets the process's options and
            // preferences, so a second one would silently reconfigure the first.
            let servo = ServoBuilder::default()
                .event_loop_waker(Box::new(ServoWaker))
                .build();
            state.servo = Some(servo);
        }
        let servo = state.servo.clone().ok_or(EngineError::Refused {
            reason: "Servo did not initialise in this process".to_owned(),
        })?;
        let device = device_size(rect, scale);
        let size = PhysicalSize::new(device.width.max(1), device.height.max(1));
        let context =
            SoftwareRenderingContext::new(size).map_err(|error| EngineError::Refused {
                reason: format!(
                    "Servo could not create a software rendering surface for {view}: {error:?}"
                ),
            })?;
        context
            .make_current()
            .map_err(|error| EngineError::Refused {
                reason: format!(
                    "Servo could not make its software surface current for {view}: {error:?}"
                ),
            })?;
        let context = Rc::new(context);
        let url = Rc::new(RefCell::new(String::new()));
        let frame_dirty = Rc::new(Cell::new(false));
        let phase = Rc::new(Cell::new(0));
        let ready = Rc::new(Cell::new(false));
        let settled = Rc::new(Cell::new(false));
        let events = Rc::clone(&state.events);
        let delegate = Rc::new(ServoViewDelegate {
            view,
            events,
            url: Rc::clone(&url),
            frame_dirty: Rc::clone(&frame_dirty),
            phase: Rc::clone(&phase),
            ready: Rc::clone(&ready),
            settled: Rc::clone(&settled),
        });
        // `WebViewBuilder` always starts a new WebView on `about:blank`.  That
        // first load is libservo's own; a `load` queued while it is still in
        // flight can be lost, so the adapter lets the blank settle with its
        // events suppressed before it takes the core's first navigation.
        let webview = WebViewBuilder::new(&servo, context.clone())
            .hidpi_scale_factor(EuclidScale::new(scale.get()))
            .delegate(delegate)
            .build();
        let blank_deadline = Instant::now() + Duration::from_secs(5);
        while !settled.get() && Instant::now() < blank_deadline {
            servo.spin_event_loop();
            std::thread::sleep(Duration::from_millis(2));
        }
        ready.set(true);
        phase.set(0);
        frame_dirty.set(true);
        state.views.insert(
            view,
            View {
                webview,
                context,
                rect,
                scale,
                url,
                frame_dirty,
                phase,
                bitmap: None,
                serial: FrameSerial::new(0),
                pointer: DevicePoint::new(0.0, 0.0),
            },
        );
        Ok(())
    }

    fn destroy(&mut self, view: ViewId) -> Result<(), EngineError> {
        let removed = self.state.borrow_mut().views.remove(&view);
        if removed.is_none() {
            return Err(EngineError::NoView { view });
        }
        self.spin();
        Ok(())
    }

    fn focus(&mut self, view: ViewId, focused: bool) -> Result<(), EngineError> {
        let (webview, _) = self.view_handles(view)?;
        webview.set_focused(focused);
        Ok(())
    }

    fn set_view_rect(&mut self, view: ViewId, rect: Rect, scale: Scale) -> Result<(), EngineError> {
        let (webview, context, frame_dirty) = {
            let mut state = self.state.borrow_mut();
            let known = state
                .views
                .get_mut(&view)
                .ok_or(EngineError::NoView { view })?;
            known.rect = rect;
            known.scale = scale;
            (
                known.webview.clone(),
                Rc::clone(&known.context),
                Rc::clone(&known.frame_dirty),
            )
        };
        let device = device_size(rect, scale);
        let size = PhysicalSize::new(device.width.max(1), device.height.max(1));
        context.resize(size);
        webview.resize(size);
        webview.set_hidpi_scale_factor(EuclidScale::new(scale.get()));
        frame_dirty.set(true);
        Ok(())
    }

    fn navigate(&mut self, view: ViewId, url: &str) -> Result<(), EngineError> {
        let parsed = Url::parse(url).map_err(|error| EngineError::Refused {
            reason: format!("{url:?} is not a URL Servo can load: {error}"),
        })?;
        let (webview, url_slot, phase) = {
            let state = self.state.borrow();
            let known = state.views.get(&view).ok_or(EngineError::NoView { view })?;
            (
                known.webview.clone(),
                Rc::clone(&known.url),
                Rc::clone(&known.phase),
            )
        };
        *url_slot.borrow_mut() = url.to_owned();
        if phase.replace(1) != 1 {
            self.state
                .borrow()
                .events
                .borrow_mut()
                .push(ViewEvent::LoadChanged {
                    view,
                    state: LoadState::Started,
                    url: url.to_owned(),
                    error: None,
                });
        }
        webview.load(parsed);
        Ok(())
    }

    fn reload(&mut self, view: ViewId) -> Result<(), EngineError> {
        let (webview, url_slot, phase) = {
            let state = self.state.borrow();
            let known = state.views.get(&view).ok_or(EngineError::NoView { view })?;
            (
                known.webview.clone(),
                Rc::clone(&known.url),
                Rc::clone(&known.phase),
            )
        };
        let url = url_slot.borrow().clone();
        if !url.is_empty() && phase.replace(1) != 1 {
            self.state
                .borrow()
                .events
                .borrow_mut()
                .push(ViewEvent::LoadChanged {
                    view,
                    state: LoadState::Started,
                    url,
                    error: None,
                });
        }
        webview.reload();
        Ok(())
    }

    fn stop(&mut self, view: ViewId) -> Result<(), EngineError> {
        self.known(view)?;
        Err(EngineError::Unsupported {
            capability: anansi_view::EngineCapability::Stop,
            reason: "libservo 0.9's WebView exposes no stop-loading call, so a load in progress \
                     ends on its own",
        })
    }

    fn set_zoom(&mut self, view: ViewId, factor: f64) -> Result<(), EngineError> {
        if !factor.is_finite() || factor <= 0.0 {
            return Err(EngineError::Refused {
                reason: format!("a page zoom must be a finite positive factor, not {factor}"),
            });
        }
        let (webview, _) = self.view_handles(view)?;
        #[allow(clippy::cast_possible_truncation)]
        webview.set_page_zoom(factor as f32);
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
        let (webview, servo) = {
            let state = self.state.borrow();
            let known = state.views.get(&view).ok_or(EngineError::NoView { view })?;
            let servo = state.servo.clone().ok_or(EngineError::Refused {
                reason: "Servo has not been initialised for this view".to_owned(),
            })?;
            (known.webview.clone(), servo)
        };
        let slot: Rc<RefCell<Option<Result<JSValue, String>>>> = Rc::new(RefCell::new(None));
        let target = Rc::clone(&slot);
        webview.evaluate_javascript(script, move |result| {
            *target.borrow_mut() = Some(result.map_err(|error| format!("{error:?}")));
        });
        let limit = within.min(DEADLINE);
        let deadline = Instant::now() + limit;
        while slot.borrow().is_none() && Instant::now() < deadline {
            servo.spin_event_loop();
            std::thread::sleep(Duration::from_millis(2));
        }
        let answer = slot.borrow_mut().take();
        match answer {
            Some(Ok(value)) => Ok(js_value_text(value)),
            Some(Err(reason)) => Err(EngineError::Refused { reason }),
            None => Err(EngineError::Refused {
                reason: format!("the page did not answer within {limit:?}"),
            }),
        }
    }

    fn find(&mut self, view: ViewId, _request: &FindRequest) -> Result<(), EngineError> {
        self.known(view)?;
        Err(EngineError::Unsupported {
            capability: anansi_view::EngineCapability::Find,
            reason: "libservo 0.9's WebView has no native find call; the host's content-script \
                     find counts matches through the engine's evaluate capability instead",
        })
    }

    fn set_proxy(&mut self, view: ViewId, _proxy: &ProxyConfig) -> Result<(), EngineError> {
        self.known(view)?;
        Err(EngineError::Unsupported {
            capability: anansi_view::EngineCapability::Proxy,
            reason: "this experimental Servo adapter configures no per-view proxy",
        })
    }

    fn clear_storage(&mut self, view: ViewId, _origin: &str) -> Result<StorageReport, EngineError> {
        self.known(view)?;
        Err(EngineError::Unsupported {
            capability: anansi_view::EngineCapability::Storage,
            reason: "this experimental Servo adapter keeps no per-view cookie store and clears \
                     no site data",
        })
    }

    fn take_frame(&mut self, view: ViewId) -> Result<Option<Frame>, EngineError> {
        self.spin();
        let dirty = {
            let state = self.state.borrow();
            let known = state.views.get(&view).ok_or(EngineError::NoView { view })?;
            Rc::clone(&known.frame_dirty)
        };
        if !dirty.replace(false) {
            return Ok(None);
        }
        let Some(bitmap) = self.paint_bitmap(view)? else {
            return Ok(None);
        };
        let mut state = self.state.borrow_mut();
        let known = state
            .views
            .get_mut(&view)
            .ok_or(EngineError::NoView { view })?;
        let serial = known.serial.next();
        known.serial = serial;
        let size = bitmap.size();
        known.bitmap = Some((serial, bitmap));
        Ok(Some(Frame::new(view, serial, size)))
    }

    fn pointer(&mut self, view: ViewId, event: &PointerEvent) -> Result<(), EngineError> {
        let (webview, frame_dirty, pointer) = {
            let mut state = self.state.borrow_mut();
            let known = state
                .views
                .get_mut(&view)
                .ok_or(EngineError::NoView { view })?;
            if event.action != PointerAction::Left {
                let (x, y) = device_point(event.position, known.scale);
                known.pointer = DevicePoint::new(x, y);
            }
            (
                known.webview.clone(),
                Rc::clone(&known.frame_dirty),
                known.pointer,
            )
        };
        let point: WebViewPoint = pointer.into();
        let input = match event.action {
            PointerAction::Entered | PointerAction::Moved => {
                InputEvent::MouseMove(MouseMoveEvent::new(point))
            }
            PointerAction::Left => InputEvent::MouseLeftViewport(MouseLeftViewportEvent::default()),
            PointerAction::Pressed => InputEvent::MouseButton(MouseButtonEvent::new(
                MouseButtonAction::Down,
                mouse_button(event.button),
                point,
            )),
            PointerAction::Released => InputEvent::MouseButton(MouseButtonEvent::new(
                MouseButtonAction::Up,
                mouse_button(event.button),
                point,
            )),
        };
        webview.notify_input_event(input);
        frame_dirty.set(true);
        Ok(())
    }

    fn wheel(&mut self, view: ViewId, event: &ViewWheelEvent) -> Result<(), EngineError> {
        let (webview, frame_dirty, scale, pointer) = {
            let state = self.state.borrow();
            let known = state.views.get(&view).ok_or(EngineError::NoView { view })?;
            (
                known.webview.clone(),
                Rc::clone(&known.frame_dirty),
                known.scale,
                known.pointer,
            )
        };
        let (x, y) = wheel_delta(event.delta_x, event.delta_y, scale);
        let delta = WheelDelta {
            x,
            y,
            z: 0.0,
            mode: WheelMode::DeltaPixel,
        };
        webview.notify_input_event(InputEvent::Wheel(WheelEvent::new(
            delta,
            pointer.into(),
            servo_modifiers(event.modifiers),
        )));
        frame_dirty.set(true);
        Ok(())
    }

    fn key(&mut self, view: ViewId, event: &ViewKeyEvent) -> Result<(), EngineError> {
        let (webview, frame_dirty) = self.view_handles(view)?;
        let key = match event.key.as_str() {
            "Return" => Key::Named(servo::NamedKey::Enter),
            "Left" => Key::Named(servo::NamedKey::ArrowLeft),
            "Right" => Key::Named(servo::NamedKey::ArrowRight),
            "Up" => Key::Named(servo::NamedKey::ArrowUp),
            "Down" => Key::Named(servo::NamedKey::ArrowDown),
            _ => event
                .key
                .parse::<Key>()
                .unwrap_or_else(|_| Key::Character(event.key.clone())),
        };
        let state = match event.state {
            KeyState::Pressed => ServoKeyState::Down,
            KeyState::Released => ServoKeyState::Up,
        };
        let keyboard_event = ServoKeyboardEvent::new_without_event(
            state,
            key,
            Code::Unidentified,
            Location::Standard,
            servo_modifiers(event.modifiers),
            event.repeat,
            false,
        );
        webview.notify_input_event(InputEvent::Keyboard(keyboard_event));
        frame_dirty.set(true);
        Ok(())
    }

    fn text(&mut self, view: ViewId, text: &str) -> Result<(), EngineError> {
        let (webview, frame_dirty) = self.view_handles(view)?;
        // Committed text reaches the page as an input-method commit: libservo's
        // `EditingAction` event carries only the clipboard operations, and a
        // commit without an active composition inserts into the focused field.
        webview.notify_input_event(InputEvent::Ime(servo::ImeEvent::Commit(text.to_owned())));
        frame_dirty.set(true);
        Ok(())
    }

    fn ime(&mut self, view: ViewId, event: &ImeEvent) -> Result<(), EngineError> {
        let (webview, frame_dirty) = self.view_handles(view)?;
        let input = match event {
            ImeEvent::Commit { text } => InputEvent::Ime(servo::ImeEvent::Commit(text.clone())),
            ImeEvent::Preedit { text, .. } => {
                InputEvent::Ime(servo::ImeEvent::Composition(CompositionEvent {
                    state: CompositionState::Update,
                    data: text.clone(),
                }))
            }
            ImeEvent::Cancelled => InputEvent::Ime(servo::ImeEvent::Dismissed),
        };
        webview.notify_input_event(input);
        frame_dirty.set(true);
        Ok(())
    }

    fn scroll(&mut self, view: ViewId, event: &ScrollEvent) -> Result<(), EngineError> {
        let (webview, frame_dirty, scale, pointer) = {
            let state = self.state.borrow();
            let known = state.views.get(&view).ok_or(EngineError::NoView { view })?;
            (
                known.webview.clone(),
                Rc::clone(&known.frame_dirty),
                known.scale,
                known.pointer,
            )
        };
        let (x, y) = scroll_delta(event.delta_x, event.delta_y, scale);
        let delta = WheelDelta {
            x,
            y,
            z: 0.0,
            mode: WheelMode::DeltaPixel,
        };
        webview.notify_input_event(InputEvent::Wheel(WheelEvent::new(
            delta,
            pointer.into(),
            ServoModifiers::empty(),
        )));
        frame_dirty.set(true);
        Ok(())
    }

    fn cursor(&mut self, view: ViewId) -> Option<Cursor> {
        let webview = self.state.borrow().views.get(&view)?.webview.clone();
        Some(cursor_from_servo(webview.cursor()))
    }

    fn drain_events(&mut self, out: &mut Vec<ViewEvent>) -> usize {
        self.spin();
        let events = Rc::clone(&self.state.borrow().events);
        let mut pending = events.borrow_mut();
        let count = pending.len();
        out.append(&mut pending);
        count
    }
}

/// Our pointer button as Servo's.
fn mouse_button(button: Option<PointerButton>) -> ServoMouseButton {
    match button {
        Some(PointerButton::Primary) => ServoMouseButton::Primary,
        Some(PointerButton::Secondary) => ServoMouseButton::Secondary,
        Some(PointerButton::Middle) => ServoMouseButton::Auxiliary,
        Some(PointerButton::Back) => ServoMouseButton::Back,
        Some(PointerButton::Forward) => ServoMouseButton::Forward,
        None => ServoMouseButton::None,
    }
}

/// Our pointer shape for the shape `libservo` reports.
fn cursor_from_servo(cursor: ServoCursor) -> Cursor {
    match cursor {
        ServoCursor::None | ServoCursor::Default => Cursor::Default,
        ServoCursor::Pointer => Cursor::Pointer,
        ServoCursor::ContextMenu => Cursor::ContextMenu,
        ServoCursor::Help => Cursor::Help,
        ServoCursor::Progress => Cursor::Progress,
        ServoCursor::Wait => Cursor::Wait,
        ServoCursor::Cell => Cursor::Cell,
        ServoCursor::Crosshair => Cursor::Crosshair,
        ServoCursor::Text => Cursor::Text,
        ServoCursor::VerticalText => Cursor::VerticalText,
        ServoCursor::Alias => Cursor::Alias,
        ServoCursor::Copy => Cursor::Copy,
        ServoCursor::Move => Cursor::Move,
        ServoCursor::NoDrop => Cursor::NoDrop,
        ServoCursor::NotAllowed => Cursor::NotAllowed,
        ServoCursor::Grab => Cursor::Grab,
        ServoCursor::Grabbing => Cursor::Grabbing,
        ServoCursor::EResize => Cursor::EastResize,
        ServoCursor::NResize => Cursor::NorthResize,
        ServoCursor::NeResize => Cursor::NorthEastResize,
        ServoCursor::NwResize => Cursor::NorthWestResize,
        ServoCursor::SResize => Cursor::SouthResize,
        ServoCursor::SeResize => Cursor::SouthEastResize,
        ServoCursor::SwResize => Cursor::SouthWestResize,
        ServoCursor::WResize => Cursor::WestResize,
        ServoCursor::EwResize => Cursor::EastWestResize,
        ServoCursor::NsResize => Cursor::NorthSouthResize,
        ServoCursor::NeswResize => Cursor::NorthEastSouthWestResize,
        ServoCursor::NwseResize => Cursor::NorthWestSouthEastResize,
        ServoCursor::ColResize => Cursor::ColumnResize,
        ServoCursor::RowResize => Cursor::RowResize,
        ServoCursor::AllScroll => Cursor::AllScroll,
        ServoCursor::ZoomIn => Cursor::ZoomIn,
        ServoCursor::ZoomOut => Cursor::ZoomOut,
    }
}

/// Our modifiers as `keyboard_types`'.
fn servo_modifiers(modifiers: Modifiers) -> ServoModifiers {
    let mut flags = ServoModifiers::empty();
    if modifiers.shift {
        flags |= ServoModifiers::SHIFT;
    }
    if modifiers.control {
        flags |= ServoModifiers::CONTROL;
    }
    if modifiers.alt {
        flags |= ServoModifiers::ALT;
    }
    if modifiers.logo {
        flags |= ServoModifiers::META;
    }
    flags
}

/// A JavaScript value as the text [`Engine::evaluate`] answers.
///
/// Strings are themselves; numbers are their decimal spelling (a whole number
/// without a trailing `.0`, as Chromium and WebKit spell it); booleans and null
/// are their JavaScript words; undefined is the empty string; an array or object
/// is its JSON text so a caller can read it.
fn js_value_text(value: JSValue) -> String {
    match value {
        JSValue::Undefined => String::new(),
        JSValue::Null => "null".to_owned(),
        JSValue::Boolean(flag) => flag.to_string(),
        JSValue::Number(number) => {
            if number.fract() == 0.0 && number.abs() < 9_007_199_254_740_992.0 {
                format!("{}", number as i64)
            } else {
                number.to_string()
            }
        }
        JSValue::String(text)
        | JSValue::Element(text)
        | JSValue::ShadowRoot(text)
        | JSValue::Frame(text)
        | JSValue::Window(text) => text,
        other => serde_json::to_string(&other).unwrap_or_default(),
    }
}

/// Straight RGBA from the software surface as the contract's premultiplied BGRA.
fn premultiplied_bgra(rgba: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(rgba.len());
    for pixel in rgba.as_chunks::<4>().0 {
        let (red, green, blue, alpha) = (
            u32::from(pixel[0]),
            u32::from(pixel[1]),
            u32::from(pixel[2]),
            u32::from(pixel[3]),
        );
        let premultiply = |channel: u32| ((channel * alpha + 127) / 255) as u8;
        out.extend_from_slice(&[
            premultiply(blue),
            premultiply(green),
            premultiply(red),
            pixel[3],
        ]);
    }
    out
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

#[cfg(test)]
mod tests {
    use super::{js_value_text, premultiplied_bgra};
    use servo::JSValue;

    #[test]
    fn a_whole_number_is_spelled_without_a_trailing_zero() {
        assert_eq!(js_value_text(JSValue::Number(2.0)), "2");
        assert_eq!(js_value_text(JSValue::Number(1.5)), "1.5");
        assert_eq!(
            js_value_text(JSValue::String("anansi".to_owned())),
            "anansi"
        );
        assert_eq!(js_value_text(JSValue::Boolean(true)), "true");
        assert_eq!(js_value_text(JSValue::Undefined), "");
    }

    #[test]
    fn an_opaque_pixel_becomes_bgra_and_a_half_alpha_is_premultiplied() {
        assert_eq!(
            premultiplied_bgra(&[10, 20, 30, 255]),
            vec![30, 20, 10, 255]
        );
        // Half alpha: (10 * 128 + 127) / 255 = 5; (20 * 128 + 127) / 255 = 10;
        // (30 * 128 + 127) / 255 = 15, with the alpha byte kept.
        assert_eq!(premultiplied_bgra(&[10, 20, 30, 128]), vec![15, 10, 5, 128]);
    }
}
