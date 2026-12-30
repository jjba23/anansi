// anansi-engine-chromium-cef -- the CEF half (compiled with `cef-runtime`).
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! One windowless browser per view, pumped on the thread that called [`bootstrap`].
//!
//! CEF's own message loop is not run (`external_message_pump`): a host that is a
//! server cannot hand its main loop away, so [`pump_until`] turns the loop while a
//! caller waits for a load, an evaluation or a frame, and returns when the engine
//! has answered or the deadline has passed (invariant 5).

// The `wrap_client!` macro generates one constructor taking every handler.
#![allow(clippy::too_many_arguments)]

use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use cef::args::Args;
use cef::*;
use serde_json::{Map as JsonMap, Value as Json, json};

use anansi_view::{
    Cursor, DownloadStatus, DownloadUpdate, Engine, EngineCapabilities, EngineError, FindRequest,
    Frame, FrameSerial, ImeEvent, KeyEvent as ViewKeyEvent, KeyState, LoadState, Modifiers,
    PointerAction, PointerButton, PointerEvent, ProxyConfig, Rect, RequestAction, RequestResource,
    RequestRule, Scale, ScrollEvent, Size, StorageReport, TabDisposition, ViewEvent, ViewId,
    WheelEvent, download_directory, safe_file_name, unique_download_path,
};

use crate::Bitmap;
use crate::pointer::{
    click_count, cursor_from_cef, gesture_pixels, screen_scale, view_rect_size, wheel_pixels,
};

/// The engine's name, as [`Engine::name`], `--doctor` and the protocol spell it.
pub const NAME: &str = "chromium";

/// The CEF API version this adapter was built against.
///
/// CEF 158 refuses every app struct until the client declares it, and answers
/// `cef_api_version()` with `-1` until then (ADR-041).
const CEF_API_VERSION: i32 = 15800;

/// How long a call that has to wait for the engine waits before it gives up.
const DEADLINE: Duration = Duration::from_secs(20);

/// Chromium's zoom factor for one CEF zoom level: a level of 1 is 1.2 times the
/// page, so a caller's factor has to be turned into a logarithm before CEF sees it.
const CEF_ZOOM_FACTOR_PER_LEVEL: f64 = 1.2;

/// The CEF zoom level for a page zoom FACTOR, where 1.0 is the page's own size.
///
/// CEF takes a logarithmic level, not a factor: 0 is 100%, 1 is 120%, and
/// `set_zoom_level(1.0)` would zoom by 20% when the caller asked for 1%.  The
/// inverse is `ln(factor) / ln(1.2)`, which is Chromium's own mapping.
fn zoom_level_for(factor: f64) -> f64 {
    factor.ln() / CEF_ZOOM_FACTOR_PER_LEVEL.ln()
}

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

    impl App {
        /// Add the one switch Chromium needs to build the page's accessibility
        /// tree (M7-03): `--force-renderer-accessibility` turns the AX tree on in
        /// the renderer even when no screen reader has announced itself, which is
        /// the case for a windowless view under a test or a headless session.
        /// Without it CEF's accessibility handler is never called and the export
        /// would answer with nothing.
        fn on_before_command_line_processing(
            &self,
            _process_type: Option<&CefString>,
            command_line: Option<&mut CommandLine>,
        ) {
            if let Some(command_line) = command_line {
                command_line.append_switch(Some(&CefString::from("force-renderer-accessibility")));
            }
        }
    }
}

/// One view's engine-side state.
struct View {
    browser: Browser,
    /// This view's own request context.  A proxy is a property of one view's
    /// network context, so each view gets one; the context is kept alive here
    /// because the browser holds a pointer to it.
    _context: RequestContext,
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
    /// Whether CEF reported a load error for this view's main-frame load.  The loading
    /// state CEF sends after it ends the failed load; it is not a page that loaded.
    failed: bool,
    /// Whether CEF ended this view's renderer.  The crash is the terminal report
    /// until the view is asked for another document: the loading state and load
    /// error that can follow say the dead process stopped, not that a page loaded.
    crashed: bool,
    /// The pixels of the last frame `take_frame` handed out, until its caller asks
    /// for them.  CEF's own buffer dies with the paint callback, so this copy is the
    /// frame's only life after it (ADR-044).
    bitmap: Option<(FrameSerial, Bitmap)>,
    /// Where the pointer last was, in the view's points.  A wheel event has no position
    /// of its own and a click is preceded by a move: both take the position the pointer
    /// reported last (ADR-045).
    pointer: anansi_view::Point,
    /// The button that is down, when one is: a drag is a move with a button flag, and
    /// CEF needs the flag on the move to know it is a drag.
    pressed: Option<PointerButton>,
    /// The pointer shape Chromium last asked for this view.
    cursor: Cursor,
    /// The page's accessibility tree, built from CEF's AX-tree updates (M7-03).
    accessibility: Accessibility,
    /// The query this view's last find asked for, echoed in every report CEF makes
    /// for it.  CEF's find reports carry no text of their own, and a report whose
    /// query a core cannot recognise is a count for text nobody is looking at, so
    /// the adapter remembers the text it sent and attaches it here (M2-04).  It is
    /// also what makes a repeat a *next*: the same text asks CEF to move to the next
    /// occurrence instead of searching from the beginning.
    find: Option<String>,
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
    errors: Vec<(String, String)>,
    /// How many evaluations this process has asked for.  It is the identity a page's
    /// report carries back, so it only ever grows: two calls cannot share one.
    markers: u64,
    /// The latest state of every download this process has started, by id (M4-09).
    /// It is what `on_download_updated` applies a report to, because CEF's callback
    /// carries byte counts and a status and not the URL, name or path the host chose.
    downloads: Vec<DownloadUpdate>,
    /// The download reports waiting for the frame path, oldest first.
    download_reports: Vec<DownloadUpdate>,
    /// The ids of downloads CEF is still writing, so a cancel of one that ended, or
    /// of one this process never started, is refused by name.
    download_running: HashSet<String>,
    /// The downloads the host asked to cancel.  The request cannot be applied where it
    /// arrives: CEF's `DownloadItemCallback`, the only object that can cancel, is valid
    /// only inside `on_download_updated`, so the flag waits for the engine's next
    /// report and the callback is used there.  A transfer that stops reporting takes
    /// its cancellation with its next report; the schema says so (M4-09).
    download_cancel: HashSet<String>,
    /// Permission prompts CEF is holding open while the core decides (M6-01c).
    permissions: Vec<PendingPermission>,
}

/// How many nodes one accessibility export may describe (M7-03).
///
/// A real page can hold thousands; an export that walked all of them would block
/// the frame's thread for seconds, so it stops, keeps what it has, and says
/// `"truncated": true` rather than pretending the page ended.
const MAX_A11Y_NODES: usize = 1_200;

/// How deep one accessibility export may go, for the same reason.
const MAX_A11Y_DEPTH: usize = 40;

/// One node of the page's Chromium accessibility tree, as an export needs it.
#[derive(Clone, Debug, Default)]
struct AxNode {
    /// Chromium's role name for the node (`heading`, `link`, `button`, ...).
    role: String,
    /// The node's accessible name, from the AX `name` string attribute.
    name: String,
    /// The node's accessible description, when it has one.
    description: String,
    /// The ids of the node's children, in the order the engine gave them.
    children: Vec<i32>,
}

/// One AX tree of a view's page: the main frame's, or an iframe's.
///
/// CEF's windowless renderer sends Chromium's tree as a stream of
/// `AXTreeUpdate`s: nodes by id, the tree's `root_id`, the ids to clear, and the
/// tree's own data.  The adapter applies each update to what it already holds, so
/// an export is the tree as it stands when asked -- the engine's own answer, not
/// a DOM walk or a snapshot (invariant 1).
#[derive(Default)]
struct AxTree {
    nodes: HashMap<i32, AxNode>,
    root: Option<i32>,
    data: Option<Json>,
}

/// The accessibility tree of one view's page (M7-03).
#[derive(Default)]
struct Accessibility {
    /// Every AX tree the page sent, by CEF's `ax_tree_id`.
    trees: HashMap<String, AxTree>,
    /// The tree that is the page's own: the main frame's, which names no parent
    /// tree.  A navigation gives the new document a tree id of its own, so the
    /// latest root tree is the page's.
    page: Option<String>,
}

impl Accessibility {
    /// Apply one CEF accessibility notification to the view's trees.
    fn apply(&mut self, value: &Json) {
        let Some(object) = value.as_object() else {
            return;
        };
        let tree_id = object
            .get("ax_tree_id")
            .and_then(Json::as_str)
            .filter(|id| !id.is_empty())
            .unwrap_or("main")
            .to_owned();
        let Some(updates) = object.get("updates").and_then(Json::as_array) else {
            return;
        };
        let tree = self.trees.entry(tree_id.clone()).or_default();
        for update in updates {
            tree.apply_update(update);
        }
        // An iframe's tree names the tree it hangs off; the page's own tree names
        // none.  A tree whose data has not arrived yet cannot displace the page's.
        match tree.is_main_frame() {
            Some(true) => self.page = Some(tree_id),
            Some(false) => {}
            None => {
                if self.page.is_none() {
                    self.page = Some(tree_id);
                }
            }
        }
    }

    /// The page's own tree: the main frame's, or the largest tree when no tree
    /// has said which frame it belongs to yet.
    fn page_tree(&self) -> Option<&AxTree> {
        let usable = |tree: &&AxTree| tree.root.is_some() && !tree.nodes.is_empty();
        if let Some(page) = self.page.as_ref().and_then(|id| self.trees.get(id))
            && usable(&page)
        {
            return Some(page);
        }
        self.trees
            .values()
            .filter(usable)
            .max_by_key(|tree| tree.nodes.len())
    }

    /// Export the page's tree as JSON, or `None` when the page has none yet.
    fn export(&self) -> Option<String> {
        let tree = self.page_tree()?;
        let root = tree.root?;
        let mut walker = AxWalker {
            tree,
            nodes: 0,
            truncated: false,
        };
        let mut exported = walker.describe(root, 0);
        if let Json::Object(ref mut object) = exported {
            object.insert("source".to_owned(), json!("cef-ax"));
            object.insert("engine".to_owned(), json!(NAME));
            object.insert("truncated".to_owned(), json!(walker.truncated));
        }
        serde_json::to_string(&exported).ok()
    }
}

impl AxTree {
    /// Whether this tree says it is the page's main frame: `Some(true)` when its
    /// `tree_data` names no `parent_tree_id`, `Some(false)` when it names one,
    /// and `None` before any tree data has arrived.
    fn is_main_frame(&self) -> Option<bool> {
        self.data.as_ref().map(|data| {
            data.get("parent_tree_id")
                .and_then(Json::as_str)
                .is_none_or(str::is_empty)
        })
    }

    /// Apply one `AXTreeUpdate` to this tree.
    fn apply_update(&mut self, update: &Json) {
        let Some(object) = update.as_object() else {
            return;
        };
        if let Some(id) = object.get("node_id_to_clear").and_then(Json::as_i64) {
            let id = i32::try_from(id).unwrap_or(i32::MAX);
            if self.root == Some(id) {
                // Clearing the root clears the tree: the next update builds it anew.
                self.nodes.clear();
                self.root = None;
            } else {
                self.remove_subtree(id);
            }
        }
        if let Some(root) = object.get("root_id").and_then(Json::as_i64)
            && let Ok(root) = i32::try_from(root)
            && root != 0
        {
            self.root = Some(root);
        }
        if let Some(data) = object.get("tree_data") {
            self.data = Some(data.clone());
        }
        if let Some(nodes) = object.get("nodes").and_then(Json::as_array) {
            for node in nodes {
                self.insert(node);
            }
        }
    }

    /// One node, as CEF serialised it, into the fields an export needs.
    fn insert(&mut self, node: &Json) {
        let Some(object) = node.as_object() else {
            return;
        };
        let Some(id) = object.get("id").and_then(Json::as_i64) else {
            return;
        };
        let Ok(id) = i32::try_from(id) else {
            return;
        };
        let attribute = |key: &str| -> String {
            object
                .get("attributes")
                .and_then(|attributes| attributes.get(key))
                .and_then(Json::as_str)
                .unwrap_or_default()
                .to_owned()
        };
        let children = object
            .get("child_ids")
            .and_then(Json::as_array)
            .map(|ids| {
                ids.iter()
                    .filter_map(Json::as_i64)
                    .filter_map(|child| i32::try_from(child).ok())
                    .collect()
            })
            .unwrap_or_default();
        self.nodes.insert(
            id,
            AxNode {
                role: object
                    .get("role")
                    .and_then(Json::as_str)
                    .filter(|role| !role.is_empty())
                    .unwrap_or("unknown")
                    .to_owned(),
                name: attribute("name"),
                description: attribute("description"),
                children,
            },
        );
    }

    /// Forget `id` and everything under it.
    fn remove_subtree(&mut self, id: i32) {
        let mut stack = vec![id];
        while let Some(id) = stack.pop() {
            if let Some(node) = self.nodes.remove(&id) {
                stack.extend(node.children);
            }
        }
    }
}

/// One export's walk of an AX tree, with the caps that keep it bounded.
struct AxWalker<'a> {
    tree: &'a AxTree,
    nodes: usize,
    truncated: bool,
}

impl AxWalker<'_> {
    /// One node as JSON: its role, its name, its description when it has one,
    /// and its children.
    fn describe(&mut self, id: i32, depth: usize) -> Json {
        self.nodes += 1;
        if self.nodes > MAX_A11Y_NODES || depth > MAX_A11Y_DEPTH {
            self.truncated = true;
            return json!({"role": "truncated", "name": "", "children": []});
        }
        let Some(node) = self.tree.nodes.get(&id) else {
            return json!({"role": "unknown", "name": "", "children": []});
        };
        let mut described = JsonMap::new();
        described.insert("role".to_owned(), json!(node.role));
        described.insert("name".to_owned(), json!(node.name));
        if !node.description.is_empty() {
            described.insert("description".to_owned(), json!(node.description));
        }
        let mut children = Vec::new();
        for child in &node.children {
            if self.nodes > MAX_A11Y_NODES {
                self.truncated = true;
                break;
            }
            children.push(self.describe(*child, depth + 1));
        }
        described.insert("children".to_owned(), Json::Array(children));
        Json::Object(described)
    }
}

/// One `CefValue` as JSON text.
///
/// CEF hands the accessibility handler a `CefValue` tree: dictionaries, lists,
/// strings, ints, doubles and bools.  The export is JSON, so this is the one
/// conversion; a value of a kind the adapter does not know becomes `null` rather
/// than a silently dropped field.
fn cef_value_to_json(value: &Value) -> Json {
    let raw = value.get_type().get_raw();
    if raw == ValueType::BOOL.get_raw() {
        return Json::Bool(value.bool() != 0);
    }
    if raw == ValueType::INT.get_raw() {
        return Json::from(value.int());
    }
    if raw == ValueType::DOUBLE.get_raw() {
        return serde_json::Number::from_f64(value.double()).map_or(Json::Null, Json::Number);
    }
    if raw == ValueType::STRING.get_raw() {
        return Json::String(CefString::from(&value.string()).to_string());
    }
    if raw == ValueType::LIST.get_raw() {
        let Some(list) = value.list() else {
            return Json::Array(Vec::new());
        };
        let mut items = Vec::new();
        for index in 0..list.size() {
            if let Some(item) = list.value(index) {
                items.push(cef_value_to_json(&item));
            }
        }
        return Json::Array(items);
    }
    if raw == ValueType::DICTIONARY.get_raw() {
        let Some(dict) = value.dictionary() else {
            return Json::Object(JsonMap::new());
        };
        let mut keys = CefStringList::new();
        dict.keys(Some(&mut keys));
        let mut object = JsonMap::new();
        for key in keys {
            if let Some(item) = dict.value(Some(&CefString::from(key.as_str()))) {
                object.insert(key, cef_value_to_json(&item));
            }
        }
        return Json::Object(object);
    }
    Json::Null
}

/// The callback a held permission request must answer when the core decides.
enum PermissionCallback {
    Prompt(PermissionPromptCallback),
    Media {
        callback: MediaAccessCallback,
        requested: u32,
    },
}

/// One permission prompt waiting for the core's decision.
///
/// CEF can ask for several kinds in one prompt (for example camera and
/// microphone together), while the protocol carries one kind per event.  The
/// entry keeps the callback until every kind has a decision; any deny makes the
/// whole request deny, so a multi-kind grant cannot partly succeed.
struct PendingPermission {
    view: ViewId,
    prompt_id: Option<u64>,
    origin: String,
    remaining: Vec<String>,
    allowed: bool,
    callback: PermissionCallback,
}

/// Deny a permission CEF is holding open, for a destroyed view or engine drop.
fn deny_pending_permission(pending: PendingPermission) {
    match pending.callback {
        PermissionCallback::Prompt(callback) => {
            callback.cont(PermissionRequestResult::DENY);
        }
        PermissionCallback::Media { callback, .. } => callback.cancel(),
    }
}

thread_local! {
    static STATE: Rc<RefCell<State>> = Rc::new(RefCell::new(State::default()));
}

/// The request rules the host installed, shared by every view and every CEF
/// thread in this process.  A resource request handler runs on CEF's IO thread,
/// not the UI thread that installs a policy, so the set cannot be thread-local:
/// the rules would be invisible exactly where they are applied.
///
/// The first rule that matches a request's host wins.  A policy change replaces
/// the set; requests already in flight keep the rules they started with.
static REQUEST_RULES: std::sync::OnceLock<std::sync::RwLock<Vec<RequestRule>>> =
    std::sync::OnceLock::new();

/// The process-wide rule set, created empty on first use.
fn request_rules() -> &'static std::sync::RwLock<Vec<RequestRule>> {
    REQUEST_RULES.get_or_init(|| std::sync::RwLock::new(Vec::new()))
}

/// The request rule that applies to one request in its page and resource
/// context.  An allow rule wins over every matching rule regardless of order;
/// otherwise the first matching rule wins.
fn matching_request_rule(
    url: &str,
    page_url: Option<&str>,
    resource: Option<RequestResource>,
) -> Option<RequestRule> {
    let rules = request_rules()
        .read()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let mut first = None;
    for rule in rules.iter() {
        if rule.matches_request(url, page_url, resource) {
            if rule.action() == RequestAction::Allow {
                return Some(rule.clone());
            }
            if first.is_none() {
                first = Some(rule.clone());
            }
        }
    }
    first
}

/// The contract's resource kind for a CEF request, or `None` for a kind no
/// matcher names.
fn request_resource(request: &Request) -> Option<RequestResource> {
    let kind = request.resource_type();
    if kind == ResourceType::STYLESHEET {
        Some(RequestResource::Stylesheet)
    } else if kind == ResourceType::SCRIPT {
        Some(RequestResource::Script)
    } else if kind == ResourceType::IMAGE {
        Some(RequestResource::Image)
    } else if kind == ResourceType::FONT_RESOURCE {
        Some(RequestResource::Font)
    } else if kind == ResourceType::MEDIA {
        Some(RequestResource::Media)
    } else if kind == ResourceType::SUB_FRAME || kind == ResourceType::NAVIGATION_PRELOAD_SUB_FRAME
    {
        Some(RequestResource::Subdocument)
    } else if kind == ResourceType::XHR {
        Some(RequestResource::XmlHttpRequest)
    } else if kind == ResourceType::PING {
        Some(RequestResource::Ping)
    } else {
        None
    }
}

/// The URL of the main frame a request belongs to, when CEF knows it.
fn page_url_of(browser: Option<&mut Browser>, frame: Option<&mut cef::Frame>) -> Option<String> {
    if let Some(browser) = browser
        && let Some(main) = browser.main_frame()
    {
        let url = CefString::from(&main.url()).to_string();
        if !url.is_empty() {
            return Some(url);
        }
    }
    let url = CefString::from(&frame?.url()).to_string();
    (!url.is_empty()).then_some(url)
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
            let geometry = self.rect.get();
            let Some(rect) = rect else { return };
            // CEF asks for screen DIPs and scales the paint buffer itself by the
            // device scale factor reported in `GetScreenInfo`; the contract's
            // logical rectangle is already DIPs (ADR-092).
            let (width, height) = view_rect_size(geometry);
            rect.x = 0;
            rect.y = 0;
            rect.width = width;
            rect.height = height;
        }

        fn screen_info(
            &self,
            _browser: Option<&mut Browser>,
            screen_info: Option<&mut ScreenInfo>,
        ) -> i32 {
            let Some(screen_info) = screen_info else {
                return 0;
            };
            let (width, height) = view_rect_size(self.rect.get());
            screen_info.device_scale_factor = screen_scale(self.scale.get());
            screen_info.depth = 32;
            screen_info.depth_per_component = 8;
            screen_info.is_monochrome = 0;
            screen_info.rect = cef::Rect {
                x: 0,
                y: 0,
                width,
                height,
            };
            screen_info.available_rect = cef::Rect {
                x: 0,
                y: 0,
                width,
                height,
            };
            1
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

        /// Chromium's windowless renderer sends its page's accessibility tree
        /// here, one `AXTreeUpdate` at a time (M7-03).  Returning a handler is
        /// what asks the renderer to build the tree: with none, the page has no
        /// accessibility for `Engine::accessibility_tree` to export.
        fn accessibility_handler(&self) -> Option<AccessibilityHandler> {
            Some(NavigatorAccessibility::new(self.view))
        }
    }
}

wrap_accessibility_handler! {
    struct NavigatorAccessibility {
        view: ViewId,
    }

    impl AccessibilityHandler {
        /// One AX-tree change for this view, applied to the view's own tree.
        fn on_accessibility_tree_change(&self, value: Option<&mut Value>) {
            let Some(value) = value else {
                return;
            };
            let change = cef_value_to_json(value);
            let view = self.view;
            STATE.with(|state| {
                if let Some(known) = state.borrow_mut().views.get_mut(&view) {
                    known.accessibility.apply(&change);
                }
            });
        }
    }
}

wrap_cookie_visitor! {
    struct OriginCookieVisitor {
        finished: Rc<Cell<bool>>,
        names: Rc<RefCell<Vec<String>>>,
    }

    impl CookieVisitor {
        /// Count the cookies the manager offers for one origin's URL, and keep
        /// their names: `DeleteCookies(url, None)` removes host cookies but not
        /// domain cookies, so the clear names each cookie it removes.
        ///
        /// CEF calls this once per cookie with a zero-based `count`; the last
        /// call has `count + 1 == total`.  A store with no cookies calls it not
        /// at all, so the caller's short wait is what turns "nothing visited"
        /// into zero.
        fn visit(
            &self,
            cookie: Option<&Cookie>,
            count: i32,
            total: i32,
            _delete_cookie: Option<&mut i32>,
        ) -> i32 {
            let total = u64::try_from(total).unwrap_or(0);
            if let Some(cookie) = cookie {
                let name = cookie.name.to_string();
                if !name.is_empty() {
                    self.names.borrow_mut().push(name);
                }
            }
            if u64::try_from(count).unwrap_or(0) + 1 >= total {
                self.finished.set(true);
            }
            1
        }
    }
}

wrap_delete_cookies_callback! {
    struct OriginCookieDelete {
        deleted: Rc<Cell<i64>>,
        pending: Rc<Cell<usize>>,
        unknown: Rc<Cell<bool>>,
    }

    impl DeleteCookiesCallback {
        /// One named delete finished; -1 means CEF cannot count it.
        fn on_complete(&self, num_deleted: i32) {
            if num_deleted < 0 {
                self.unknown.set(true);
            } else {
                self.deleted.set(self.deleted.get() + i64::from(num_deleted));
            }
            self.pending.set(self.pending.get().saturating_sub(1));
        }
    }
}

wrap_find_handler! {
    struct NavigatorFind {
        view: ViewId,
    }

    impl FindHandler {
        /// CEF finished a counting pass over the page, or moved to another match.
        ///
        /// The report carries no text: an engine counts a page, not a query, and the
        /// query is the core's.  So the adapter attaches the one it last sent this
        /// view, which is also what lets a core drop a report for text it has typed
        /// past.  `count` is how many matches the page has and
        /// `active_match_ordinal` which one the engine is on (0 for none);
        /// `final_update` says CEF has stopped counting, so a person sees one
        /// settled number instead of every partial count.
        fn on_find_result(
            &self,
            _browser: Option<&mut Browser>,
            _identifier: i32,
            count: i32,
            _selection_rect: Option<&cef::Rect>,
            active_match_ordinal: i32,
            final_update: i32,
        ) {
            let view = self.view;
            STATE.with(|state| {
                let mut state = state.borrow_mut();
                // A report for a view that is gone is not about anything: the browser
                // was destroyed between the call and this callback.
                let Some(known) = state.views.get(&view) else {
                    return;
                };
                let query = known.find.clone().unwrap_or_default();
                state.events.push(ViewEvent::FindChanged {
                    view,
                    query,
                    matches: u32::try_from(count).unwrap_or(0),
                    active: u32::try_from(active_match_ordinal).unwrap_or(0),
                    final_update: final_update != 0,
                });
            });
        }
    }
}

wrap_pdf_print_callback! {
    struct NavigatorPdfPrint {
        finished: Rc<Cell<Option<bool>>>,
    }

    impl PdfPrintCallback {
        /// CEF has written the PDF, or has failed to.
        ///
        /// The callback is the only answer a print gets: CEF writes the file on its
        /// own thread and hands back one `ok`, so the adapter keeps it and the caller
        /// waits for that one answer rather than for a file to appear.
        fn on_pdf_print_finished(&self, _path: Option<&CefString>, ok: i32) {
            self.finished.set(Some(ok != 0));
        }
    }
}

wrap_download_handler! {
    struct NavigatorDownload {}

    impl DownloadHandler {
        /// Whether this engine accepts the download CEF is offering for `url`.
        ///
        /// The answer is yes for any address CEF asked about: the engine is the one
        /// that decided the response is a file, and this adapter's job is to name the
        /// file safely, not to second-guess the page.  An address that is empty is the
        /// one case with nothing to record, so it is refused rather than written as a
        /// download with no origin.
        fn can_download(
            &self,
            _browser: Option<&mut Browser>,
            url: Option<&CefString>,
            _request_method: Option<&CefString>,
        ) -> std::os::raw::c_int {
            let Some(url) = url else { return 0 };
            if url.to_string().is_empty() { 0 } else { 1 }
        }

        /// Choose where the file goes and let CEF start writing it.
        ///
        /// The page proposes a name and the host decides everything else: the last
        /// component of the suggestion is made safe, the download directory comes from
        /// the environment, and a taken name gets a number instead of overwriting a
        /// file this browser did not create (M4-09).  The first report is queued here,
        /// so the core learns the download's name and path before its first byte
        /// arrives.
        fn on_before_download(
            &self,
            _browser: Option<&mut Browser>,
            download_item: Option<&mut DownloadItem>,
            suggested_name: Option<&CefString>,
            callback: Option<&mut BeforeDownloadCallback>,
        ) -> std::os::raw::c_int {
            let (Some(item), Some(callback)) = (download_item, callback) else {
                return 0;
            };
            let id = download_id(item.id());
            let url = {
                let userfree = item.url();
                CefString::from(&userfree).to_string()
            };
            let suggested = suggested_name.map(ToString::to_string).unwrap_or_default();
            let directory = download_directory();
            // A first download on a machine whose desktop has not made a Downloads
            // directory must not fail because of that: the browser makes the
            // directory it was told to write into.
            let _ = std::fs::create_dir_all(&directory);
            let name = safe_file_name(&suggested);
            let path = unique_download_path(&directory, &name);
            let mut update = DownloadUpdate::new(id.clone(), name, path.clone());
            if !url.is_empty() {
                update = update.with_url(url);
            }
            STATE.with(|state| {
                let mut state = state.borrow_mut();
                state.download_running.insert(id);
                state.downloads.push(update.clone());
                state.download_reports.push(update);
            });
            let path = path.to_string_lossy();
            callback.cont(Some(&CefString::from(path.as_ref())), 0);
            1
        }

        /// Report how far the download has got, and what became of it.
        ///
        /// CEF calls this as the transfer moves and once more when it ends, so it is
        /// the one place a progress event and the finished event both come from.  A
        /// host cancel is applied here rather than when it was asked for: the callback
        /// that can cancel is only valid inside this callback (M4-09).
        fn on_download_updated(
            &self,
            _browser: Option<&mut Browser>,
            download_item: Option<&mut DownloadItem>,
            callback: Option<&mut DownloadItemCallback>,
        ) {
            let (Some(item), Some(callback)) = (download_item, callback) else {
                return;
            };
            let id = download_id(item.id());
            let asked_to_cancel = STATE.with(|state| state.borrow_mut().download_cancel.remove(&id));
            if asked_to_cancel {
                callback.cancel();
            }
            let complete = item.is_complete() != 0;
            let cancelled = item.is_canceled() != 0;
            let interrupted = item.is_interrupted() != 0;
            let received = u64::try_from(item.received_bytes()).unwrap_or(0);
            let total = item.total_bytes();
            let status = if complete {
                DownloadStatus::Completed
            } else if cancelled {
                DownloadStatus::Cancelled
            } else if interrupted {
                DownloadStatus::Failed
            } else {
                DownloadStatus::InProgress
            };
            let reason = if cancelled {
                Some("the download was cancelled".to_owned())
            } else if interrupted {
                Some(format!(
                    "the download was interrupted ({:?})",
                    item.interrupt_reason()
                ))
            } else {
                None
            };
            STATE.with(|state| {
                let mut state = state.borrow_mut();
                let Some(known) = state.downloads.iter_mut().rev().find(|known| known.id() == id)
                else {
                    // A report for a download this adapter never chose a path for is not
                    // about anything it can describe: the download belongs to a browser
                    // this process closed, or CEF started one without offering it.
                    return;
                };
                let mut update = known.clone().with_received(received).with_status(status);
                if total > 0 {
                    update = update.with_total(u64::try_from(total).unwrap_or(0));
                }
                if let Some(reason) = reason {
                    update = update.with_reason(reason);
                }
                *known = update.clone();
                state.download_reports.push(update);
                if status.is_terminal() {
                    state.download_running.remove(&id);
                    state.download_cancel.remove(&id);
                }
            });
        }
    }
}

/// The CEF prompt bits this adapter understands, and the protocol kind each names.
const PROMPT_PERMISSION_BITS: &[(u32, &str)] = &[
    (1 << 15, "notifications"),
    (1 << 8, "geolocation"),
    (1 << 2, "camera"),
    (1 << 1, "camera"),
    (1 << 12, "microphone"),
    (1 << 4, "clipboard-read"),
    (1 << 17, "pointer-lock"),
    (1 << 14, "downloads"),
];

/// Map a CEF permission-prompt bitmask to the protocol's kinds.
///
/// Unknown or unsupported bits return `None` so the caller denies them: a
/// request this adapter cannot name must never fall through to CEF's own prompt
/// or answer.  Two CEF bits can name one kind (camera stream and pan-tilt-zoom),
/// so the result is de-duplicated.
fn prompt_permission_kinds(mask: u32) -> Option<Vec<&'static str>> {
    if mask == 0 {
        return None;
    }
    let mut covered = 0u32;
    let mut kinds = Vec::new();
    for &(bit, kind) in PROMPT_PERMISSION_BITS {
        if mask & bit != 0 {
            covered |= bit;
            if !kinds.contains(&kind) {
                kinds.push(kind);
            }
        }
    }
    (covered == mask).then_some(kinds)
}

/// Map a CEF media-access bitmask to the protocol's kinds.
fn media_permission_kinds(mask: u32) -> Option<Vec<&'static str>> {
    if mask == 0 {
        return None;
    }
    let mut covered = 0u32;
    let mut kinds = Vec::new();
    if mask & (1 << 0) != 0 {
        covered |= 1 << 0;
        kinds.push("microphone");
    }
    if mask & (1 << 1) != 0 {
        covered |= 1 << 1;
        kinds.push("camera");
    }
    (covered == mask).then_some(kinds)
}

/// The canonical origin of an http(s) URL, matching the core's `url-origin`.
///
/// Scheme and host are lower-cased, only http and https are origins, an explicit
/// default port is dropped, user information and path, query and fragment are
/// left out, and an IPv6 host is bracketed.
fn canonical_origin(value: &str) -> Option<String> {
    let (scheme, rest) = value.trim().split_once("://")?;
    let scheme = scheme.to_ascii_lowercase();
    if scheme != "http" && scheme != "https" {
        return None;
    }
    let authority = rest.split(['/', '?', '#']).next()?;
    let host_port = authority.rsplit('@').next()?;
    if host_port.is_empty() {
        return None;
    }
    let (host, port) = if let Some(after_bracket) = host_port.strip_prefix('[') {
        let end = after_bracket.find(']')?;
        let literal = &after_bracket[..end];
        if literal.is_empty() {
            return None;
        }
        let suffix = &after_bracket[end + 1..];
        let port = if suffix.is_empty() {
            None
        } else {
            Some(suffix.strip_prefix(':')?)
        };
        (format!("[{}]", literal.to_ascii_lowercase()), port)
    } else {
        match host_port.rsplit_once(':') {
            Some((host, port)) if !port.is_empty() && port.chars().all(|c| c.is_ascii_digit()) => {
                (host.to_ascii_lowercase(), Some(port))
            }
            Some((host, "")) => (host.to_ascii_lowercase(), None),
            Some(_) => return None,
            None => (host_port.to_ascii_lowercase(), None),
        }
    };
    if host.is_empty() {
        return None;
    }
    let default_port = if scheme == "https" { 443 } else { 80 };
    let port = match port {
        Some(port) => {
            let number = port.parse::<u16>().ok()?;
            if number == default_port {
                None
            } else {
                Some(number)
            }
        }
        None => None,
    };
    Some(match port {
        Some(port) => format!("{scheme}://{host}:{port}"),
        None => format!("{scheme}://{host}"),
    })
}

/// The Chromium content-setting type for a protocol kind, when one exists.
fn content_setting_type(kind: &str) -> Option<ContentSettingTypes> {
    Some(match kind {
        "camera" => ContentSettingTypes::MEDIASTREAM_CAMERA,
        "microphone" => ContentSettingTypes::MEDIASTREAM_MIC,
        "geolocation" => ContentSettingTypes::GEOLOCATION,
        "notifications" => ContentSettingTypes::NOTIFICATIONS,
        "clipboard-read" => ContentSettingTypes::CLIPBOARD_READ_WRITE,
        "pointer-lock" => ContentSettingTypes::POINTER_LOCK,
        "downloads" => ContentSettingTypes::AUTOMATIC_DOWNLOADS,
        "fullscreen" => ContentSettingTypes::AUTOMATIC_FULLSCREEN,
        _ => return None,
    })
}

wrap_permission_handler! {
    struct NavigatorPermission {
        view: ViewId,
    }

    impl PermissionHandler {
        /// A page asked for one or more permissions through the ordinary prompt.
        ///
        /// The adapter holds CEF's callback, sends one request per protocol kind
        /// to the core, and answers only when every kind has a decision (M6-01c).
        /// An origin it cannot canonicalise or a mask it cannot name is denied
        /// at once rather than falling through to CEF's own UI.
        fn on_show_permission_prompt(
            &self,
            _browser: Option<&mut Browser>,
            prompt_id: u64,
            requesting_origin: Option<&CefString>,
            requested_permissions: u32,
            callback: Option<&mut PermissionPromptCallback>,
        ) -> ::std::os::raw::c_int {
            let Some(callback) = callback.cloned() else {
                return 1;
            };
            let origin = requesting_origin
                .map(ToString::to_string)
                .as_deref()
                .and_then(canonical_origin);
            let kinds = prompt_permission_kinds(requested_permissions);
            let (Some(origin), Some(kinds)) = (origin, kinds) else {
                callback.cont(PermissionRequestResult::DENY);
                return 1;
            };
            let view = self.view;
            let accepted = STATE.with(|state| {
                let mut state = state.borrow_mut();
                if !state.views.contains_key(&view) {
                    return false;
                }
                for kind in &kinds {
                    state.events.push(ViewEvent::PermissionRequest {
                        view,
                        origin: origin.clone(),
                        kind: (*kind).to_owned(),
                    });
                }
                state.permissions.push(PendingPermission {
                    view,
                    prompt_id: Some(prompt_id),
                    origin,
                    remaining: kinds.iter().map(|kind| (*kind).to_owned()).collect(),
                    allowed: true,
                    callback: PermissionCallback::Prompt(callback.clone()),
                });
                true
            });
            if !accepted {
                callback.cont(PermissionRequestResult::DENY);
            }
            // Claim the prompt: this adapter answers through the held callback.
            1
        }

        /// A page asked for camera and/or microphone access.
        fn on_request_media_access_permission(
            &self,
            _browser: Option<&mut Browser>,
            _frame: Option<&mut cef::Frame>,
            requesting_origin: Option<&CefString>,
            requested_permissions: u32,
            callback: Option<&mut MediaAccessCallback>,
        ) -> ::std::os::raw::c_int {
            let Some(callback) = callback.cloned() else {
                return 1;
            };
            let origin = requesting_origin
                .map(ToString::to_string)
                .as_deref()
                .and_then(canonical_origin);
            let kinds = media_permission_kinds(requested_permissions);
            let (Some(origin), Some(kinds)) = (origin, kinds) else {
                callback.cont(0);
                return 1;
            };
            let view = self.view;
            let accepted = STATE.with(|state| {
                let mut state = state.borrow_mut();
                if !state.views.contains_key(&view) {
                    return false;
                }
                for kind in &kinds {
                    state.events.push(ViewEvent::PermissionRequest {
                        view,
                        origin: origin.clone(),
                        kind: (*kind).to_owned(),
                    });
                }
                state.permissions.push(PendingPermission {
                    view,
                    prompt_id: None,
                    origin,
                    remaining: kinds.iter().map(|kind| (*kind).to_owned()).collect(),
                    allowed: true,
                    callback: PermissionCallback::Media {
                        callback: callback.clone(),
                        requested: requested_permissions,
                    },
                });
                true
            });
            if !accepted {
                callback.cancel();
            }
            1
        }

        /// CEF dismissed a prompt itself (navigation, window close).  The held
        /// callback is no longer answerable, so the pending entry is dropped.
        fn on_dismiss_permission_prompt(
            &self,
            _browser: Option<&mut Browser>,
            prompt_id: u64,
            _result: PermissionRequestResult,
        ) {
            STATE.with(|state| {
                let mut state = state.borrow_mut();
                if let Some(index) = state
                    .permissions
                    .iter()
                    .position(|pending| pending.prompt_id == Some(prompt_id))
                {
                    state.permissions.remove(index);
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

        fn on_cursor_change(
            &self,
            _browser: Option<&mut Browser>,
            _cursor: std::os::raw::c_ulong,
            type_: CursorType,
            _custom_cursor_info: Option<&CursorInfo>,
        ) -> i32 {
            let view = self.view;
            let cursor = cursor_from_cef(type_.get_raw());
            STATE.with(|state| {
                if let Some(known) = state.borrow_mut().views.get_mut(&view) {
                    known.cursor = cursor;
                }
            });
            // The window draws the shape from the engine's cursor query; CEF has no
            // native window here to apply it to.
            1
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
            // `execute_java_script` returns nothing, so an evaluated value -- or the
            // exception the script threw -- comes back through the console under the
            // marker the call minted.
            let message = message.to_string();
            if let Some((marker, value)) = message
                .strip_prefix("anansi-answer:")
                .and_then(|rest| rest.split_once(':'))
            {
                let (marker, value) = (marker.to_owned(), value.to_owned());
                STATE.with(|state| state.borrow_mut().answers.push((marker, value)));
            } else if let Some((marker, reason)) = message
                .strip_prefix("anansi-error:")
                .and_then(|rest| rest.split_once(':'))
            {
                let (marker, reason) = (marker.to_owned(), reason.to_owned());
                STATE.with(|state| state.borrow_mut().errors.push((marker, reason)));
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
                let Some(known) = state.views.get_mut(&view) else {
                    return;
                };
                if is_loading == 0 && known.crashed {
                    // The renderer died; the end of its loading state is the dead
                    // process stopping, not a page that loaded.  The crash stays the
                    // terminal report until a navigation or reload clears it.
                    return;
                }
                if is_loading == 0 && known.failed {
                    // CEF reports the end of the loading state for a load it already
                    // failed (`on_load_error` arrived first).  The failure is the
                    // terminal state the contract promises; a `finished` after it
                    // would tell the core a page it could not load ended well.
                    known.failed = false;
                    return;
                }
                if is_loading == 1 {
                    known.failed = false;
                    known.crashed = false;
                }
                // CEF reports a loading-state change before it has a URL for a view
                // that has just been created.  The protocol's load event requires a
                // URL, and an empty one would overwrite the readable address of a page
                // the core is already showing (the start page), so it is not a report
                // worth sending.
                let url = known.url.clone();
                if url.is_empty() {
                    return;
                }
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
            frame: Option<&mut cef::Frame>,
            error_code: Errorcode,
            error_text: Option<&CefString>,
            failed_url: Option<&CefString>,
        ) {
            // A load event is about the view's page, and a page is its main frame: an
            // iframe that fails is not the page failing, and reporting it as one would
            // make the mode line say a page it is showing did not load.
            if frame.is_some_and(|frame| frame.is_main() == 0) {
                return;
            }
            let view = self.view;
            let reason = error_text
                .map(ToString::to_string)
                .filter(|text| !text.is_empty())
                .unwrap_or_else(|| format!("error {}", error_code.get_raw()));
            let known_url = STATE.with(|state| {
                let mut state = state.borrow_mut();
                let known = state.views.get_mut(&view)?;
                if known.crashed {
                    // A load error after the renderer died is the dead process
                    // stopping, not a page that failed; the crash is the report.
                    return None;
                }
                // The failure is this load's terminal state: the loading-state change
                // CEF sends afterwards is the end of the failed load, not a page that
                // loaded.
                known.failed = true;
                Some(known.url.clone())
            });
            let url = failed_url
                .map(ToString::to_string)
                .filter(|url| !url.is_empty())
                .or(known_url)
                .unwrap_or_default();
            if url.is_empty() {
                // An error with no address is not a report the protocol can carry.
                return;
            }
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

/// What this adapter does with a request to open a window.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum PopupAction {
    /// Not a tab this browser owns: leave it to CEF's own handling.
    Ignore,
    /// A tab request this adapter must claim, but whose URL the protocol cannot
    /// carry (missing or empty).  Claim it and drop it: v0 has one window, and a
    /// native popup is the one thing this adapter must never let through.
    ClaimOnly,
    /// A tab this browser can open, in the disposition the core needs.
    Open(TabDisposition),
}

/// Map CEF's window-open disposition and URL to what the adapter does with it.
///
/// Only dispositions that mean "a tab in this browser" are claimed; same-tab
/// navigation and the platform's picture-in-picture window keep CEF's handling.
/// The mapping is a function so it can be asserted without a browser process.
fn popup_action(disposition: WindowOpenDisposition, url: Option<&str>) -> PopupAction {
    let wanted = matches!(
        disposition,
        WindowOpenDisposition::NEW_FOREGROUND_TAB
            | WindowOpenDisposition::NEW_BACKGROUND_TAB
            | WindowOpenDisposition::NEW_WINDOW
            | WindowOpenDisposition::NEW_POPUP
            | WindowOpenDisposition::SINGLETON_TAB
    );
    if !wanted {
        return PopupAction::Ignore;
    }
    match url {
        None | Some("") => PopupAction::ClaimOnly,
        Some(_) if disposition == WindowOpenDisposition::NEW_BACKGROUND_TAB => {
            PopupAction::Open(TabDisposition::Background)
        }
        Some(_) => PopupAction::Open(TabDisposition::Foreground),
    }
}

wrap_life_span_handler! {
    struct NavigatorLife {
        view: ViewId,
    }

    impl LifeSpanHandler {
        /// A page asked for a new tab (`target=_blank`, `window.open`, a popup).
        ///
        /// The adapter cancels CEF's own popup window and reports the request to the
        /// core instead: the core owns tabs and decides whether the new page is a
        /// child tab, a sibling or a new window (`open-new-tab-policy`).  Only the
        /// dispositions that mean "a tab in this browser" are claimed; a same-tab
        /// navigation and the platform's picture-in-picture window keep CEF's own
        /// handling.
        fn on_before_popup(
            &self,
            _browser: Option<&mut Browser>,
            // `Frame` is also the display contract's name, and this parameter is
            // CEF's own frame; spelling it out is what keeps the two apart.
            _frame: Option<&mut cef::Frame>,
            _popup_id: ::std::os::raw::c_int,
            target_url: Option<&CefString>,
            _target_frame_name: Option<&CefString>,
            target_disposition: WindowOpenDisposition,
            _user_gesture: ::std::os::raw::c_int,
            _popup_features: Option<&PopupFeatures>,
            _window_info: Option<&mut WindowInfo>,
            _client: Option<&mut Option<Client>>,
            _settings: Option<&mut BrowserSettings>,
            _extra_info: Option<&mut Option<DictionaryValue>>,
            _no_javascript_access: Option<&mut ::std::os::raw::c_int>,
        ) -> ::std::os::raw::c_int {
            let url = target_url.map(ToString::to_string);
            match popup_action(target_disposition, url.as_deref()) {
                PopupAction::Ignore => 0,
                // A wanted request with no URL is still a window CEF must not
                // open: v0 has one window, and the protocol's URL is non-empty,
                // so the request is claimed and dropped rather than handed to
                // CEF's native popup path.  Chromium resolves a real
                // `window.open()` to about:blank; a missing URL here is a
                // request this adapter cannot name, not a reason to open a
                // second window.
                PopupAction::ClaimOnly => 1,
                PopupAction::Open(disposition) => {
                    let Some(url) = url else { return 1 };
                    let view = self.view;
                    STATE.with(|state| {
                        let mut state = state.borrow_mut();
                        if state.views.contains_key(&view) {
                            state.events.push(ViewEvent::NewTabRequest {
                                view,
                                url,
                                disposition,
                            });
                        }
                    });
                    // Claimed: CEF must not open a window of its own.
                    1
                }
            }
        }
    }
}

// The rules a request meets before it leaves the view.
wrap_resource_request_handler! {
    struct NavigatorResource {}

    impl ResourceRequestHandler {
        /// Apply the matching rule in the request's page and resource context:
        /// an allow rule wins, otherwise cancel a blocked request, rewrite an
        /// upgrade to `https`, send a redirect to the address it names, or set
        /// the headers a headers rule names.
        fn on_before_resource_load(
            &self,
            browser: Option<&mut Browser>,
            frame: Option<&mut cef::Frame>,
            request: Option<&mut Request>,
            _callback: Option<&mut Callback>,
        ) -> ReturnValue {
            let Some(request) = request else {
                return ReturnValue::CONTINUE;
            };
            let url = CefString::from(&request.url()).to_string();
            let page_url = page_url_of(browser, frame);
            let resource = request_resource(request);
            let Some(rule) =
                matching_request_rule(&url, page_url.as_deref(), resource)
            else {
                return ReturnValue::CONTINUE;
            };
            match rule.action() {
                RequestAction::Block => ReturnValue::CANCEL,
                RequestAction::Allow => ReturnValue::CONTINUE,
                RequestAction::Upgrade => {
                    if let Some(rest) = url.strip_prefix("http://") {
                        let upgraded = format!("https://{rest}");
                        request.set_url(Some(&CefString::from(upgraded.as_str())));
                    }
                    ReturnValue::CONTINUE
                }
                RequestAction::Redirect => {
                    if let Some(to) = rule.to() {
                        request.set_url(Some(&CefString::from(to)));
                    }
                    ReturnValue::CONTINUE
                }
                RequestAction::Headers => {
                    // `overwrite = 1` replaces a header of the same name the page
                    // or the engine already set, so a person who asked for one
                    // value does not get two.
                    for (name, value) in rule.headers() {
                        request.set_header_by_name(
                            Some(&CefString::from(name.as_str())),
                            Some(&CefString::from(value.as_str())),
                            1,
                        );
                    }
                    ReturnValue::CONTINUE
                }
            }
        }
    }
}

wrap_request_handler! {
    struct NavigatorRequest {
        view: ViewId,
    }

    impl RequestHandler {
        /// Every request meets the same rule set.
        fn resource_request_handler(
            &self,
            _browser: Option<&mut Browser>,
            _frame: Option<&mut cef::Frame>,
            _request: Option<&mut Request>,
            _is_navigation: ::std::os::raw::c_int,
            _is_download: ::std::os::raw::c_int,
            _request_initiator: Option<&CefString>,
            _disable_default_handling: Option<&mut ::std::os::raw::c_int>,
        ) -> Option<ResourceRequestHandler> {
            let _ = self.view;
            Some(NavigatorResource::new())
        }

        fn on_render_process_terminated(
            &self,
            _browser: Option<&mut Browser>,
            status: TerminationStatus,
            error_code: i32,
            error_string: Option<&CefString>,
        ) {
            let view = self.view;
            let how = if status == TerminationStatus::PROCESS_CRASHED {
                "crashed"
            } else if status == TerminationStatus::PROCESS_OOM {
                "ran out of memory"
            } else if status == TerminationStatus::PROCESS_WAS_KILLED {
                "was killed"
            } else if status == TerminationStatus::LAUNCH_FAILED {
                "failed to launch"
            } else {
                "ended abnormally"
            };
            let reason = error_string
                .map(ToString::to_string)
                .filter(|text| !text.is_empty())
                .map(|text| format!("the renderer process {how}: {text}"))
                .unwrap_or_else(|| format!("the renderer process {how} (error {error_code})"));
            STATE.with(|state| {
                let mut state = state.borrow_mut();
                let Some(known) = state.views.get_mut(&view) else {
                    // A view this engine already destroyed has nobody to tell.
                    return;
                };
                known.crashed = true;
                known.failed = false;
                state.events.push(ViewEvent::Crashed {
                    view,
                    reason: Some(reason),
                });
            });
        }
    }
}

wrap_client! {
    struct NavigatorClient {
        render: RenderHandler,
        display: DisplayHandler,
        load: LoadHandler,
        life: LifeSpanHandler,
        request: RequestHandler,
        find: FindHandler,
        download: DownloadHandler,
        permission: PermissionHandler,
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

        fn request_handler(&self) -> Option<RequestHandler> {
            Some(self.request.clone())
        }

        fn find_handler(&self) -> Option<FindHandler> {
            Some(self.find.clone())
        }

        fn download_handler(&self) -> Option<DownloadHandler> {
            Some(self.download.clone())
        }

        fn permission_handler(&self) -> Option<PermissionHandler> {
            Some(self.permission.clone())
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
/// sandbox is never disabled to make it start (README.md, invariant 7).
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

    let cache = std::env::var_os("ANANSI_CACHE_DIR")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| std::env::temp_dir().join("anansi-cef"))
        .join("chromium");
    let _ = std::fs::create_dir_all(&cache);
    let settings = Settings {
        windowless_rendering_enabled: 1,
        external_message_pump: 1,
        log_severity: LogSeverity::INFO,
        // The profile belongs to this browser and lives where the host's data
        // directory is, never in CEF's own `$HOME/.config/cef_user_data`.
        root_cache_path: CefString::from(cache.to_string_lossy().as_ref()),
        ..Settings::default()
    };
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

    /// Forget Chromium's own answer for a URL's origin before a new visit.
    ///
    /// A permission continuation can persist an allow or deny content setting,
    /// which would let the next navigation skip the core and ignore a changed or
    /// revoked decision.  Asking again on every visit keeps the core's store
    /// authoritative (M6-01c).  The reset happens before the load starts, never
    /// after an accept, so the request already being answered can finish.
    fn reset_permission_settings_on_visit(&self, view: ViewId, url: &str) {
        let Some(origin) = canonical_origin(url) else {
            return;
        };
        let context = self
            .state
            .borrow()
            .views
            .get(&view)
            .map(|known| known._context.clone());
        let Some(context) = context else {
            return;
        };
        let url = CefString::from(origin.as_str());
        for kind in [
            "camera",
            "microphone",
            "geolocation",
            "notifications",
            "clipboard-read",
            "pointer-lock",
            "downloads",
            "fullscreen",
        ] {
            if let Some(setting) = content_setting_type(kind) {
                context.set_content_setting(
                    Some(&url),
                    Some(&url),
                    setting,
                    ContentSettingValues::ASK,
                );
            }
        }
    }

    /// The pixels of frame `serial` of `view`, when this engine still holds them.
    ///
    /// This is the engine's own interface and not [`anansi_view::Engine`]'s: a
    /// frame in the display contract is a size and a serial and no pixels (README.md,
    /// invariant 1, and `anansi_view::Frame` says why), while the pixels are CEF's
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

    /// Every download report CEF has given this adapter since the last call, oldest
    /// first.
    ///
    /// This is the engine's own interface and not [`Engine`]'s, for the reason
    /// [`ChromiumEngine::take_bitmap`] is: a download is a control-plane report, not a
    /// view event, and the renderer seam must not grow a method that only one adapter
    /// has (README.md, the three planes; M4-09).  The host's download table turns each
    /// report into `download.progress` or `download.finished`.
    pub fn take_downloads(&mut self) -> Vec<DownloadUpdate> {
        let mut state = self.state.borrow_mut();
        std::mem::take(&mut state.download_reports)
    }

    /// Ask CEF to cancel download `id`.
    ///
    /// The request is a flag rather than a call: the only object that can cancel a
    /// download is the `DownloadItemCallback` CEF passes to `on_download_updated`, and
    /// that pointer is valid only inside that callback.  So the flag is applied on the
    /// download's next report -- a transfer still moving reports constantly, and one
    /// that has stalled takes its cancellation with its next report.  The schema states
    /// that limit rather than hiding it.
    ///
    /// # Errors
    ///
    /// [`EngineError::Refused`] when no download this adapter knows is still running
    /// under `id`.
    pub fn cancel_download(&mut self, id: &str) -> Result<(), EngineError> {
        let mut state = self.state.borrow_mut();
        if !state.download_running.contains(id) {
            return Err(EngineError::Refused {
                reason: format!("the Chromium adapter has no running download called {id}"),
            });
        }
        state.download_cancel.insert(id.to_owned());
        Ok(())
    }

    /// Whether this adapter writes downloads.  It does: CEF's own download handler is
    /// the writer, and the answer is a method rather than an [`EngineCapability`] because
    /// that list is the view contract's and a download is the control plane's (M4-09).
    #[must_use]
    pub const fn supports_downloads(&self) -> bool {
        true
    }

    /// Print `view`'s page to `path` as a PDF, and wait until CEF has written it.
    ///
    /// This is the engine's own interface and not [`Engine`]'s: a saved file is a
    /// control-plane action, not a view event, and the renderer seam must not grow a
    /// method that only one adapter has (README.md, the three planes; M6-01).  CEF writes
    /// the file on its own thread, so the wait pumps the message loop and returns only
    /// when the print callback answers.
    ///
    /// # Errors
    ///
    /// [`EngineError::NoView`] when this adapter has no `view`; [`EngineError::Refused`]
    /// when CEF reports that it did not write the file, or does not answer within the
    /// engine's deadline.
    pub fn print_pdf(&mut self, view: ViewId, path: &Path) -> Result<(), EngineError> {
        let host = self.host(view)?;
        let finished = Rc::new(Cell::new(None));
        let mut callback = NavigatorPdfPrint::new(Rc::clone(&finished));
        // CEF zeroes every setting but the struct's size; a scale of zero is not a
        // page, so the adapter names the ordinary US Letter page it prints.
        let settings = PdfPrintSettings {
            scale: 1.0,
            paper_width: 8.5,
            paper_height: 11.0,
            print_background: 1,
            margin_type: PdfPrintMarginType::DEFAULT,
            ..PdfPrintSettings::default()
        };
        host.print_to_pdf(
            Some(&CefString::from(path.to_string_lossy().as_ref())),
            Some(&settings),
            Some(&mut callback),
        );
        let deadline = Instant::now() + DEADLINE;
        while finished.get().is_none() {
            cef::do_message_loop_work();
            if Instant::now() >= deadline {
                return Err(EngineError::Refused {
                    reason: format!(
                        "printing {view} to {} did not finish within {DEADLINE:?}",
                        path.display()
                    ),
                });
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        if finished.get() != Some(true) {
            return Err(EngineError::Refused {
                reason: format!("CEF did not write the PDF for {view} to {}", path.display()),
            });
        }
        Ok(())
    }

    /// Write the next frame of `view` to `path` as a 24-bit BMP, and wait for a paint.
    ///
    /// This is the engine's own interface for the reason [`ChromiumEngine::print_pdf`]
    /// is: a saved screenshot is a control-plane file, and the pixels are CEF's output
    /// in CEF's layout (the same reason [`ChromiumEngine::take_bitmap`] exists).  The
    /// view is resized and invalidated first so a page that has already painted still
    /// produces a fresh frame to save.
    ///
    /// # Errors
    ///
    /// [`EngineError::NoView`] when this adapter has no `view`; [`EngineError::Refused`]
    /// when CEF paints no frame within the engine's deadline, or the file cannot be
    /// written.
    pub fn save_screenshot(&mut self, view: ViewId, path: &Path) -> Result<(), EngineError> {
        let host = self.host(view)?;
        // Drop a paint that was already waiting: it is the frame before this save,
        // not the one the resize below asks CEF for.  OSR paints only after a resize
        // and an invalidation, not an invalidation alone (the same rule
        // `set_view_rect` follows).
        let _ = Engine::take_frame(self, view)?;
        host.was_resized();
        host.invalidate(PaintElementType::VIEW);
        let deadline = Instant::now() + DEADLINE;
        loop {
            if let Some(frame) = Engine::take_frame(self, view)? {
                let Some(bitmap) = self.take_bitmap(view, frame.serial()) else {
                    return Err(EngineError::Refused {
                        reason: format!("CEF painted {view} without pixels to save"),
                    });
                };
                return write_bmp(path, &bitmap).map_err(|reason| EngineError::Refused { reason });
            }
            if Instant::now() >= deadline {
                return Err(EngineError::Refused {
                    reason: format!(
                        "saving {view} to {} waited for a frame for {DEADLINE:?}",
                        path.display()
                    ),
                });
            }
            std::thread::sleep(Duration::from_millis(10));
        }
    }
}

/// Write `bitmap` to `path` as a 24-bit BMP.
///
/// BMP is the one image format a frame can be written to without a new dependency: the
/// file is a small fixed header and rows of BGR bytes.  A 24-bit row has no alpha, so a
/// transparent pixel is composited over white rather than written as black.  BMP rows
/// are bottom-up and padded to four bytes, so the encoder reverses the frame and pads
/// each row rather than writing CEF's top-down stride.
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
            // A 24-bit BMP has no alpha, and CEF's pixels are premultiplied, so a
            // transparent pixel is composited over the white a page is printed on
            // rather than becoming the black that dropping the channel would give.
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

/// The id the protocol and the core know a CEF download by.
///
/// CEF numbers downloads inside the process, so the adapter's own `d` prefix makes the
/// handle read like a download rather than a byte offset, and keeps it in the same
/// shape the scripted double mints.
fn download_id(id: u32) -> String {
    format!("d{id}")
}

/// Pump CEF's message loop until `done` answers true or the deadline passes.
fn pump_until(done: impl Fn() -> bool) -> bool {
    pump_until_for(done, DEADLINE)
}

/// Pump CEF's message loop until `done` answers true or `within` passes.
fn pump_until_for(done: impl Fn() -> bool, within: Duration) -> bool {
    let deadline = Instant::now() + within;
    while Instant::now() < deadline {
        cef::do_message_loop_work();
        if done() {
            return true;
        }
        std::thread::sleep(Duration::from_millis(1));
    }
    done()
}

/// A JavaScript string literal for an origin.
///
/// Origins are canonical ASCII (`scheme://host[:port]`), but they pass through a
/// script source, so quotes and backslashes are escaped rather than trusted.
fn js_string(value: &str) -> String {
    let mut quoted = String::from("\"");
    for character in value.chars() {
        match character {
            '"' => quoted.push_str("\\\""),
            '\\' => quoted.push_str("\\\\"),
            '\n' => quoted.push_str("\\n"),
            '\r' => quoted.push_str("\\r"),
            '\u{2028}' => quoted.push_str("\\u2028"),
            '\u{2029}' => quoted.push_str("\\u2029"),
            other => quoted.push(other),
        }
    }
    quoted.push('"');
    quoted
}

/// One number a page answered, or the refusal that says what it said instead.
fn js_count(answer: &str, store: &str) -> Result<u64, EngineError> {
    answer.trim().parse().map_err(|_| EngineError::Refused {
        reason: format!("the page answered {answer:?} when asked for its {store} count"),
    })
}

/// Count and clear the origin's cookies through its view's request context.
///
/// CEF's cookie manager is per request context, and this adapter gives every view
/// its own.  `visit_url_cookies` lists the cookies the origin would send; each
/// name is then deleted with the origin's URL.  A name is required: CEF's
/// `DeleteCookies` with only a URL removes host cookies but not domain cookies,
/// and a site's domain cookie is the site's data too.  The delete callbacks'
/// numbers are authoritative when CEF states them.
fn clear_origin_cookies(
    engine: &mut ChromiumEngine,
    view: ViewId,
    origin: &str,
) -> Result<u64, EngineError> {
    let context = {
        let state = engine.state.borrow();
        state
            .views
            .get(&view)
            .map(|known| known._context.clone())
            .ok_or(EngineError::NoView { view })?
    };
    let manager = context
        .cookie_manager(None)
        .ok_or_else(|| EngineError::Refused {
            reason: format!("CEF has no cookie manager for {view}, so it cannot clear {origin}"),
        })?;
    let url = CefString::from(origin);

    let finished = Rc::new(Cell::new(false));
    let names = Rc::new(RefCell::new(Vec::new()));
    let mut visitor = OriginCookieVisitor::new(Rc::clone(&finished), Rc::clone(&names));
    if manager.visit_url_cookies(Some(&url), 1, Some(&mut visitor)) != 1 {
        return Err(EngineError::Refused {
            reason: format!("CEF refused to list the cookies for {origin}"),
        });
    }
    // A store with no cookies calls the visitor not at all; a short wait turns
    // that absence into zero instead of waiting for a callback CEF will not make.
    let visit_deadline = Instant::now() + Duration::from_secs(1);
    while !finished.get() && Instant::now() < visit_deadline {
        cef::do_message_loop_work();
        std::thread::sleep(Duration::from_millis(1));
    }

    let mut names = names.borrow().clone();
    names.sort();
    names.dedup();
    if names.is_empty() {
        return Ok(0);
    }
    let visited = u64::try_from(names.len()).unwrap_or(0);
    let deleted = Rc::new(Cell::new(0_i64));
    let pending = Rc::new(Cell::new(names.len()));
    let unknown = Rc::new(Cell::new(false));
    for name in &names {
        let mut callback = OriginCookieDelete::new(
            Rc::clone(&deleted),
            Rc::clone(&pending),
            Rc::clone(&unknown),
        );
        let name = CefString::from(name.as_str());
        if manager.delete_cookies(Some(&url), Some(&name), Some(&mut callback)) != 1 {
            return Err(EngineError::Refused {
                reason: format!("CEF refused to delete a cookie for {origin}"),
            });
        }
    }
    if !pump_until(|| pending.get() == 0) {
        return Err(EngineError::Refused {
            reason: format!("CEF did not finish deleting the cookies for {origin}"),
        });
    }
    if unknown.get() {
        // CEF can delete without being able to count; the visit is the answer then.
        Ok(visited)
    } else {
        Ok(u64::try_from(deleted.get()).unwrap_or(0))
    }
}

/// The script that counts and clears the origin's local-storage keys.
const LOCAL_STORAGE_CLEAR: &str = r#"(function(){
  if (location.origin !== @ORIGIN@) {
    throw new Error('the view is showing ' + location.origin + ', not ' + @ORIGIN@);
  }
  const count = localStorage.length;
  localStorage.clear();
  return count;
})()"#;

/// Count and clear the origin's local-storage keys in the page itself.
///
/// Local storage is per origin and has no CEF API, so the page that owns it is
/// the one that can count and clear it.  `evaluate` answers the number, which
/// means the clear finished before this function returns.
fn clear_local_storage(
    engine: &mut ChromiumEngine,
    view: ViewId,
    origin: &str,
) -> Result<u64, EngineError> {
    let script = LOCAL_STORAGE_CLEAR.replace("@ORIGIN@", &js_string(origin));
    let answer = engine.evaluate(view, &script)?;
    js_count(&answer, "local storage")
}

/// The script that clears Cache Storage and service workers and reports both.
///
/// The report's `cache` row is Cache Storage -- the per-origin cache a page can
/// count and delete -- and not the profile's HTTP cache, which CEF cannot scope to
/// one origin.  Clearing the HTTP cache here would delete another site's entries.
const PAGE_STORES_CLEAR: &str = r#"(function(){
  if (location.origin !== @ORIGIN@) {
    throw new Error('the view is showing ' + location.origin + ', not ' + @ORIGIN@);
  }
  window.__anansiStorageClear = 'pending';
  (async function(){
    try {
      let cacheEntries = 0;
      if (window.caches) {
        for (const name of await caches.keys()) {
          const cache = await caches.open(name);
          cacheEntries += (await cache.keys()).length;
          await caches.delete(name);
        }
      }
      let workers = 0;
      if (navigator.serviceWorker) {
        const registrations = await navigator.serviceWorker.getRegistrations();
        workers = registrations.length;
        for (const registration of registrations) {
          await registration.unregister();
        }
      }
      window.__anansiStorageClear = 'done:' + cacheEntries + ':' + workers;
    } catch (error) {
      window.__anansiStorageClear = 'error:' + ((error && error.message) || String(error));
    }
  })();
  return 'started';
})()"#;

/// Clear Cache Storage and service-worker registrations for the origin.
///
/// Both APIs are asynchronous, and CEF's `evaluate` answers only a synchronous
/// value.  The page therefore starts the work, writes the result on a window
/// marker, and this loop pumps the message loop and reads the marker until it
/// says done, fails, or the deadline passes.
fn clear_page_stores(
    engine: &mut ChromiumEngine,
    view: ViewId,
    origin: &str,
) -> Result<(u64, u64), EngineError> {
    let script = PAGE_STORES_CLEAR.replace("@ORIGIN@", &js_string(origin));
    let started = engine.evaluate(view, &script)?;
    if started != "started" {
        return Err(EngineError::Refused {
            reason: format!(
                "the page answered {started:?} instead of starting the cache and worker clear"
            ),
        });
    }
    let deadline = Instant::now() + DEADLINE;
    loop {
        let answer = engine.evaluate(view, "String(window.__anansiStorageClear || '')")?;
        if let Some(rest) = answer.strip_prefix("done:") {
            let mut parts = rest.split(':');
            let cache = js_count(parts.next().unwrap_or_default(), "cache")?;
            let workers = js_count(parts.next().unwrap_or_default(), "service worker")?;
            return Ok((cache, workers));
        }
        if let Some(reason) = answer.strip_prefix("error:") {
            return Err(EngineError::Refused {
                reason: format!("the page could not clear its cache and workers: {reason}"),
            });
        }
        if Instant::now() >= deadline {
            return Err(EngineError::Refused {
                reason: format!(
                    "the page did not finish clearing its cache and workers within {DEADLINE:?}"
                ),
            });
        }
        std::thread::sleep(Duration::from_millis(20));
    }
}

impl Engine for ChromiumEngine {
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
        let known_rect = Rc::new(Cell::new(rect));
        let known_scale = Rc::new(Cell::new(scale));
        let mut client = NavigatorClient::new(
            NavigatorRender::new(view, Rc::clone(&known_rect), Rc::clone(&known_scale)),
            NavigatorDisplay::new(view),
            NavigatorLoad::new(view),
            NavigatorLife::new(view),
            NavigatorRequest::new(view),
            NavigatorFind::new(view),
            NavigatorDownload::new(),
            NavigatorPermission::new(view),
        );
        let window_info = WindowInfo::default().set_as_windowless(0);
        let browser_settings = BrowserSettings {
            windowless_frame_rate: 30,
            ..BrowserSettings::default()
        };
        // One request context per view: a proxy belongs to a view's network
        // context, and CEF cannot change a browser's context after creation.
        // The cache path is per view for the same reason, so two views cannot
        // leak cookies or storage into each other through a shared profile.
        let mut settings = RequestContextSettings::default();
        let cache = std::env::var_os("ANANSI_CACHE_DIR")
            .map(std::path::PathBuf::from)
            .unwrap_or_else(|| std::env::temp_dir().join("anansi-cef"))
            .join("chromium")
            .join("views")
            .join(view.get().to_string());
        let _ = std::fs::create_dir_all(&cache);
        settings.cache_path = CefString::from(cache.to_string_lossy().as_ref());
        let mut context =
            request_context_create_context(Some(&settings), None).ok_or_else(|| {
                EngineError::Refused {
                    reason: "CEF refused to create a request context for this view".to_owned(),
                }
            })?;
        let blank = CefString::from("about:blank");
        let browser = browser_host_create_browser_sync(
            Some(&window_info),
            Some(&mut client),
            Some(&blank),
            Some(&browser_settings),
            None,
            Some(&mut context),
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
                    _context: context,
                    _client: client,
                    rect: known_rect,
                    scale: known_scale,
                    painted: None,
                    serial: FrameSerial::new(0),
                    url: String::new(),
                    failed: false,
                    crashed: false,
                    bitmap: None,
                    pointer: anansi_view::Point::ORIGIN,
                    pressed: None,
                    cursor: Cursor::Default,
                    find: None,
                    accessibility: Accessibility::default(),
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
        let (known, pending) = {
            let mut state = self.state.borrow_mut();
            if !state.views.contains_key(&view) {
                return Err(EngineError::NoView { view });
            }
            let mut pending = Vec::new();
            let mut index = 0;
            while index < state.permissions.len() {
                if state.permissions[index].view == view {
                    pending.push(state.permissions.remove(index));
                } else {
                    index += 1;
                }
            }
            let known = state
                .views
                .remove(&view)
                .ok_or(EngineError::NoView { view })?;
            (known, pending)
        };
        for pending in pending {
            deny_pending_permission(pending);
        }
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
        let rescaled = {
            let mut state = self.state.borrow_mut();
            let known = state
                .views
                .get_mut(&view)
                .ok_or(EngineError::NoView { view })?;
            let rescaled = known.scale.get() != scale;
            known.rect.set(rect);
            known.scale.set(scale);
            rescaled
        };
        if rescaled {
            // The renderer's device scale factor changed: Chromium must be told so
            // CSS pixels and the paint buffer stay on the same scale as the pointer.
            host.notify_screen_info_changed();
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
                known.failed = false;
                known.crashed = false;
            }
            state.events.push(ViewEvent::LoadChanged {
                view,
                state: LoadState::Started,
                url: url.to_owned(),
                error: None,
            });
        }
        self.reset_permission_settings_on_visit(view, url);
        frame.load_url(Some(&CefString::from(url)));
        Ok(())
    }

    fn reload(&mut self, view: ViewId) -> Result<(), EngineError> {
        let browser = self.view(view)?;
        let current = {
            let mut state = self.state.borrow_mut();
            let url = state.views.get(&view).map(|known| known.url.clone());
            if let Some(known) = state.views.get_mut(&view) {
                // A reload is how a crashed renderer is replaced, so it starts a
                // new load and clears the terminal report like a navigation does.
                known.failed = false;
                known.crashed = false;
            }
            url
        };
        if let Some(url) = current {
            self.reset_permission_settings_on_visit(view, &url);
        }
        browser.reload();
        Ok(())
    }

    fn stop(&mut self, view: ViewId) -> Result<(), EngineError> {
        self.view(view)?.stop_load();
        Ok(())
    }

    fn set_zoom(&mut self, view: ViewId, factor: f64) -> Result<(), EngineError> {
        if !factor.is_finite() || factor <= 0.0 {
            return Err(EngineError::Refused {
                reason: format!(
                    "CEF refuses the zoom factor {factor}: it must be finite and greater than zero"
                ),
            });
        }
        self.host(view)?.set_zoom_level(zoom_level_for(factor));
        Ok(())
    }

    /// Evaluate `script` in `view`'s page and answer with its value.
    ///
    /// A script that throws is the page's refusal, with the page's own sentence.  A
    /// script that cannot be parsed is not: the wrapper has to parse around it to report
    /// anything, so a syntax error is the only failure that reaches the caller as the
    /// deadline's sentence.  That is a limit of answering through the console, and the
    /// alternative -- an evaluation API that reports parse errors as values -- belongs
    /// to the engine's richer control plane, not this seam.
    fn evaluate(&mut self, view: ViewId, script: &str) -> Result<String, EngineError> {
        self.evaluate_within(view, script, DEADLINE)
    }

    fn evaluate_within(
        &mut self,
        view: ViewId,
        script: &str,
        within: Duration,
    ) -> Result<String, EngineError> {
        let frame = self.view(view)?.main_frame().ok_or(EngineError::Refused {
            reason: "the browser has no main frame yet, so there is nothing to evaluate in"
                .to_owned(),
        })?;
        // The marker is the call's identity: `execute_java_script` answers nothing, so
        // the page reports under a marker no other call can repeat, and the engine reads
        // the report that carries it.  A script that throws reports the page's own
        // sentence under a second marker, so a refusal says why instead of waiting for
        // an answer that is never coming.
        let marker = {
            let mut state = self.state.borrow_mut();
            state.markers += 1;
            state.markers.to_string()
        };
        let wrapped = format!(
            "console.log((function(){{ try {{ return 'anansi-answer:{marker}:' + String((function(){{ return ({script}); }})()); }} catch (error) {{ return 'anansi-error:{marker}:' + ((error && error.message) || String(error)); }} }})())"
        );
        frame.execute_java_script(
            Some(&CefString::from(wrapped.as_str())),
            Some(&CefString::from("anansi:evaluate")),
            0,
        );
        let answered = pump_until_for(
            || {
                let state = self.state.borrow();
                state.answers.iter().any(|(answer, _)| answer == &marker)
                    || state.errors.iter().any(|(answer, _)| answer == &marker)
            },
            within,
        );
        if !answered {
            return Err(EngineError::Refused {
                reason: format!("the page did not answer {script:?} within {within:?}"),
            });
        }
        let mut state = self.state.borrow_mut();
        if let Some(index) = state
            .answers
            .iter()
            .position(|(answer, _)| answer == &marker)
        {
            return Ok(state.answers.remove(index).1);
        }
        if let Some(index) = state
            .errors
            .iter()
            .position(|(answer, _)| answer == &marker)
        {
            let reason = state.errors.remove(index).1;
            return Err(EngineError::Refused { reason });
        }
        Err(EngineError::Refused {
            reason: "the page's report disappeared before it could be read".to_owned(),
        })
    }

    /// Search the page this view rendered, through CEF's own find.
    ///
    /// CEF counts as it searches: [`Engine::find`] returns once the search is accepted
    /// and the count arrives later through `FindHandler::on_find_result`, which this
    /// adapter turns into [`ViewEvent::FindChanged`].  That is the contract's shape and
    /// not a shortcut -- a count sent from here would be the host's guess about a page
    /// the engine has not finished counting (M2-04).
    ///
    /// A repeated search for the same text is CEF's `findNext`: the engine keeps one
    /// match state per page, so "the same query again" moves that state instead of
    /// searching from the beginning, which is exactly what next and previous are.  An
    /// empty query is the protocol's stop: CEF is told to stop finding with the
    /// selection cleared, and the adapter reports the zero-match answer itself, because
    /// `StopFinding` calls no callback.
    ///
    /// A regular expression is refused by name: CEF's find compares literal text, and a
    /// host that offers one searches with its content script instead
    /// (`anansi-host`'s `find` module).  Refusing here rather than matching the
    /// expression as literal text is what keeps the count honest.
    fn find(&mut self, view: ViewId, request: &FindRequest) -> Result<(), EngineError> {
        let host = self.host(view)?;
        if request.is_clear() {
            host.stop_finding(1);
            let mut state = self.state.borrow_mut();
            if let Some(known) = state.views.get_mut(&view) {
                known.find = None;
            }
            state.events.push(ViewEvent::FindChanged {
                view,
                query: String::new(),
                matches: 0,
                active: 0,
                final_update: true,
            });
            return Ok(());
        }
        // Whether this is a *next* is decided by the text, and the text is read and
        // written under a borrow that ends before CEF is called: `find` pumps the
        // message loop, and the find handler writes to this state.
        let repeated = {
            let mut state = self.state.borrow_mut();
            let known = state
                .views
                .get_mut(&view)
                .ok_or(EngineError::NoView { view })?;
            let repeated = known.find.as_deref() == Some(request.query());
            known.find = Some(request.query().to_owned());
            repeated
        };
        let text = CefString::from(request.query());
        host.find(
            Some(&text),
            i32::from(request.is_forward()),
            i32::from(request.is_match_case()),
            i32::from(repeated),
        );
        Ok(())
    }

    fn set_proxy(&mut self, view: ViewId, proxy: &ProxyConfig) -> Result<(), EngineError> {
        let context = {
            let state = self.state.borrow();
            state
                .views
                .get(&view)
                .ok_or(EngineError::NoView { view })?
                ._context
                .clone()
        };
        let (mode, server) = match proxy {
            ProxyConfig::Direct => ("direct", None),
            ProxyConfig::Http { host, port } => {
                ("fixed_servers", Some(format!("http://{host}:{port}")))
            }
            ProxyConfig::Https { host, port } => {
                ("fixed_servers", Some(format!("https://{host}:{port}")))
            }
            ProxyConfig::Socks5 { host, port } => {
                ("fixed_servers", Some(format!("socks5://{host}:{port}")))
            }
        };
        let mut dictionary = dictionary_value_create().ok_or_else(|| EngineError::Refused {
            reason: "CEF refused to allocate a proxy preference".to_owned(),
        })?;
        dictionary.set_string(Some(&CefString::from("mode")), Some(&CefString::from(mode)));
        if let Some(server) = server {
            dictionary.set_string(
                Some(&CefString::from("server")),
                Some(&CefString::from(server.as_str())),
            );
        }
        let mut value = value_create().ok_or_else(|| EngineError::Refused {
            reason: "CEF refused to allocate a proxy value".to_owned(),
        })?;
        value.set_dictionary(Some(&mut dictionary));
        let mut error = CefString::from("");
        let answer = context.set_preference(
            Some(&CefString::from("proxy")),
            Some(&mut value),
            Some(&mut error),
        );
        if answer != 1 {
            return Err(EngineError::Refused {
                reason: format!("CEF refused the proxy preference for {view}: {error}"),
            });
        }
        Ok(())
    }

    fn set_intercept_rules(&mut self, rules: &[RequestRule]) -> Result<(), EngineError> {
        *request_rules()
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = rules.to_vec();
        Ok(())
    }

    /// Open Chromium's DevTools window for the view (ADR-086).
    ///
    /// DevTools always opens as its own browser window, even when the inspected
    /// browser is windowless; the call succeeds only once CEF reports that the
    /// DevTools browser exists.
    fn open_devtools(&mut self, view: ViewId) -> Result<(), EngineError> {
        let host = self.host(view)?;
        // DevTools always opens as its own browser window, even when the inspected
        // browser is windowless.  Passing no WindowInfo lets CEF create its default
        // top-level window; a windowless WindowInfo would create a DevTools browser
        // nobody paints.  Calling ShowDevTools when it is already open focuses it.
        host.show_dev_tools(None, None, None, None);
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            if host.has_dev_tools() != 0 {
                return Ok(());
            }
            if Instant::now() >= deadline {
                return Err(EngineError::Refused {
                    reason: "CEF did not open a DevTools window for this view".to_owned(),
                });
            }
            // CEF uses an external message pump, so the DevTools browser is created
            // only while the embedder pumps work.
            cef::do_message_loop_work();
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    /// Export the page's accessibility tree as JSON (M7-03).
    ///
    /// The tree is Chromium's own: the windowless renderer sends its AX tree to
    /// the accessibility handler installed on the view's render handler, and this
    /// answers with the tree as the updates left it.  A page that has not
    /// published one yet is a refusal, not an empty tree -- an empty export would
    /// look like an empty page.
    fn accessibility_tree(&mut self, view: ViewId) -> Result<String, EngineError> {
        if !self.state.borrow().views.contains_key(&view) {
            return Err(EngineError::NoView { view });
        }
        // CEF delivers AX updates on this thread's own loop, so a caller that
        // asks right after a load gets what the pump has let CEF send.
        for _ in 0..8 {
            cef::do_message_loop_work();
        }
        let state = self.state.borrow();
        let known = state.views.get(&view).ok_or(EngineError::NoView { view })?;
        known
            .accessibility
            .export()
            .ok_or_else(|| EngineError::Refused {
                reason: "Chromium has not published this page's accessibility tree yet".to_owned(),
            })
    }

    fn apply_permission(
        &mut self,
        view: ViewId,
        origin: &str,
        kind: &str,
        allow: bool,
    ) -> Result<(), EngineError> {
        let resolved = {
            let mut state = self.state.borrow_mut();
            if !state.views.contains_key(&view) {
                return Err(EngineError::NoView { view });
            }
            let index = state.permissions.iter().position(|pending| {
                pending.view == view
                    && pending.origin == origin
                    && pending.remaining.iter().any(|waiting| waiting == kind)
            });
            let Some(index) = index else {
                // The core owns remembered decisions; a decision with no pending
                // prompt is an answer it may already have applied or a prompt
                // CEF dismissed.  There is nothing left to resolve here.
                return Ok(());
            };
            let pending = &mut state.permissions[index];
            pending.remaining.retain(|waiting| waiting != kind);
            pending.allowed &= allow;
            pending
                .remaining
                .is_empty()
                .then(|| state.permissions.remove(index))
        };
        let Some(pending) = resolved else {
            return Ok(());
        };
        match pending.callback {
            PermissionCallback::Prompt(callback) => {
                callback.cont(if pending.allowed {
                    PermissionRequestResult::ACCEPT
                } else {
                    PermissionRequestResult::DENY
                });
            }
            PermissionCallback::Media {
                callback,
                requested,
            } => {
                callback.cont(if pending.allowed { requested } else { 0 });
            }
        }
        // CEF's permission continuation can persist an allow/deny setting.  It is
        // reset when the view next navigates, not here: the accepted request may
        // still be reading the setting, and asking again on every visit is what
        // makes the core's store authoritative (M6-01c).
        Ok(())
    }

    fn clear_storage(&mut self, view: ViewId, origin: &str) -> Result<StorageReport, EngineError> {
        if origin.is_empty() {
            return Err(EngineError::Refused {
                reason: "a site-data clear needs an origin, and this request named none".to_owned(),
            });
        }
        let local_storage = clear_local_storage(self, view, origin)?;
        let (cache, service_workers) = clear_page_stores(self, view, origin)?;
        let cookies = clear_origin_cookies(self, view, origin)?;
        Ok(StorageReport::new(
            cookies,
            local_storage,
            cache,
            service_workers,
        ))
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
        // The position and the held button are the view's, and they are read and written
        // under one borrow that ends before CEF is called: sending an event pumps the
        // message loop, and a handler that wrote to this state would find it borrowed.
        let (position, pressed) = {
            let mut state = self.state.borrow_mut();
            let known = state
                .views
                .get_mut(&view)
                .ok_or(EngineError::NoView { view })?;
            known.pointer = event.position;
            match event.action {
                PointerAction::Pressed => known.pressed = event.button,
                PointerAction::Released => known.pressed = None,
                _ => {}
            }
            (known.pointer, known.pressed)
        };
        // The keyboard's modifiers plus the button that is down: a move while the
        // primary button is held is a drag, and CEF only knows that from the flag.
        let mouse = MouseEvent {
            x: position.x,
            y: position.y,
            modifiers: modifiers(event.modifiers) | button_flags(pressed),
        };
        match event.action {
            PointerAction::Left => host.send_mouse_move_event(None, 1),
            PointerAction::Moved | PointerAction::Entered => {
                host.send_mouse_move_event(Some(&mouse), 0);
            }
            PointerAction::Pressed | PointerAction::Released => {
                // A click is a position and a button: the move first is what makes the
                // page see the pointer arrive where the click is.
                host.send_mouse_move_event(Some(&mouse), 0);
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
                    click_count(event),
                );
            }
        }
        Ok(())
    }

    fn wheel(&mut self, view: ViewId, event: &WheelEvent) -> Result<(), EngineError> {
        let host = self.host(view)?;
        let position = self
            .state
            .borrow()
            .views
            .get(&view)
            .map(|known| known.pointer)
            .ok_or(EngineError::NoView { view })?;
        let mouse = MouseEvent {
            x: position.x,
            y: position.y,
            modifiers: modifiers(event.modifiers),
        };
        host.send_mouse_wheel_event(
            Some(&mouse),
            wheel_pixels(event.delta_x),
            wheel_pixels(event.delta_y),
        );
        Ok(())
    }

    fn key(&mut self, view: ViewId, event: &ViewKeyEvent) -> Result<(), EngineError> {
        let host = self.host(view)?;
        // The key's *key* events and nothing else: the text a key types arrives as a
        // [`Engine::text`] event of its own, so a shifted punctuation key is one
        // keydown and one character, not two of either (ADR-045).
        let Some(code) = key_code(&event.key) else {
            return Ok(());
        };
        let down = cef::KeyEvent {
            type_: if event.state == KeyState::Pressed {
                KeyEventType::RAWKEYDOWN
            } else {
                KeyEventType::KEYUP
            },
            modifiers: modifiers(event.modifiers),
            windows_key_code: code,
            native_key_code: native_key_code(event),
            ..cef::KeyEvent::default()
        };
        host.send_key_event(Some(&down));
        Ok(())
    }

    fn text(&mut self, view: ViewId, text: &str) -> Result<(), EngineError> {
        let host = self.host(view)?;
        for character in text.encode_utf16() {
            // A character event and not a keystroke: the caller has already sent the key
            // down that belongs to this text (or there is no key, as for a composed
            // character), and a second raw keydown here would be a second keystroke the
            // page never saw the user make (ADR-045).
            let typed = cef::KeyEvent {
                type_: KeyEventType::CHAR,
                character,
                unmodified_character: character,
                ..cef::KeyEvent::default()
            };
            host.send_key_event(Some(&typed));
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
        let host = self.host(view)?;
        let position = self
            .state
            .borrow()
            .views
            .get(&view)
            .map(|known| known.pointer)
            .ok_or(EngineError::NoView { view })?;
        let mouse = MouseEvent {
            x: position.x,
            y: position.y,
            modifiers: 0,
        };
        host.send_mouse_wheel_event(
            Some(&mouse),
            gesture_pixels(event.delta_x),
            gesture_pixels(event.delta_y),
        );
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
        let (browsers, pending): (Vec<Browser>, Vec<PendingPermission>) = {
            let mut state = self.state.borrow_mut();
            let browsers = state
                .views
                .drain()
                .map(|(_, known)| known.browser)
                .collect();
            let pending = std::mem::take(&mut state.permissions);
            (browsers, pending)
        };
        for pending in pending {
            deny_pending_permission(pending);
        }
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
/// CEF's key code for a key the contract named, when the name is one the page can use.
///
/// The contract's key names are the platform's (`"a"`, `"Return"`, `"F1"`), and CEF's
/// codes are the Windows virtual-key codes Chromium switches on.  A single alphanumeric
/// is its uppercase letter's code (65 for both `a` and `A`), space, tab and return are
/// themselves, and the named keys are the table.  A name with no code -- a punctuation
/// character, a character outside ASCII -- has no key event: its text still arrives as an
/// [`Engine::text`] event, which is what typing it means (ADR-045).
fn key_code(key: &str) -> Option<i32> {
    let mut characters = key.chars();
    if let (Some(character), None) = (characters.next(), characters.next()) {
        let upper = character.to_ascii_uppercase();
        if upper.is_ascii_alphanumeric() {
            return Some(i32::from(upper as u8));
        }
        return match character {
            ' ' => Some(32),
            '\t' => Some(9),
            '\r' | '\n' => Some(13),
            _ => None,
        };
    }
    let code = match key {
        "Return" | "Enter" => 13,
        "Tab" => 9,
        "Backspace" => 8,
        "Escape" => 27,
        "Delete" => 46,
        "Insert" => 45,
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
        _ => return function_key_code(key),
    };
    Some(code)
}

/// `F1` through `F24` are 112 through 135, in order.
fn function_key_code(key: &str) -> Option<i32> {
    let number: u8 = key.strip_prefix('F')?.parse().ok()?;
    (1..=24).contains(&number).then(|| 111 + i32::from(number))
}

/// CEF's modifier mask, from the contract's four flags.
///
/// The bits are CEF's `cef_event_flags_t`, not this crate's invention: shift, control and
/// alt are 1, 2 and 3, and the logo key is 7 -- 4 is the left mouse button, which is the
/// flag [`button_flags`] answers, and a logo key that set it would make every command key
/// look like a drag.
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
        mask |= 1 << 7;
    }
    mask
}

/// CEF's native key code for `event`: the toolkit's hardware code, or 0 when it has one.
///
/// On Linux CEF's native code is an X11 key code, which is what Chromium derives a
/// page's `KeyboardEvent.code` from; `windows_key_code` is the virtual key.  Sending the
/// virtual key as both made a page see `code: "F6"` for `h` and `"KeyO"` for space
/// (ADR-045).
fn native_key_code(event: &ViewKeyEvent) -> i32 {
    event
        .native_code
        .map_or(0, |code| i32::try_from(code).unwrap_or(0))
}

/// CEF's mouse-button flags for the button that is down, when one is.
fn button_flags(button: Option<PointerButton>) -> u32 {
    match button {
        Some(PointerButton::Primary | PointerButton::Back | PointerButton::Forward) => 1 << 4,
        Some(PointerButton::Middle) => 1 << 5,
        Some(PointerButton::Secondary) => 1 << 6,
        None => 0,
    }
}

#[cfg(test)]
mod tests {
    //! The input mapping, without a browser: a name is a code, a flag is CEF's bit, and a
    //! held button is the flag a drag needs.

    use anansi_view::{Modifiers, PointerButton};

    use anansi_view::KeyEvent;

    use super::{
        PopupAction, TabDisposition, WindowOpenDisposition, button_flags, canonical_origin,
        key_code, media_permission_kinds, modifiers, native_key_code, popup_action,
        prompt_permission_kinds, zoom_level_for,
    };
    use crate::pointer::{NOTCH_PIXELS, gesture_pixels, wheel_pixels};

    #[test]
    fn a_permission_mask_becomes_the_cores_kinds_and_refuses_unknown_bits() {
        assert_eq!(
            prompt_permission_kinds(1 << 15),
            Some(vec!["notifications"])
        );
        assert_eq!(prompt_permission_kinds(1 << 8), Some(vec!["geolocation"]));
        assert_eq!(
            prompt_permission_kinds((1 << 2) | (1 << 1)),
            Some(vec!["camera"]),
            "two camera bits are one kind"
        );
        assert_eq!(
            prompt_permission_kinds((1 << 2) | (1 << 12)),
            Some(vec!["camera", "microphone"])
        );
        assert_eq!(prompt_permission_kinds(0), None);
        assert_eq!(
            prompt_permission_kinds(1 << 30),
            None,
            "unknown bits are denied"
        );
        assert_eq!(media_permission_kinds(1 << 0), Some(vec!["microphone"]));
        assert_eq!(
            media_permission_kinds((1 << 0) | (1 << 1)),
            Some(vec!["microphone", "camera"])
        );
        assert_eq!(
            media_permission_kinds(1 << 4),
            None,
            "desktop capture is unsupported"
        );
    }

    #[test]
    fn an_origin_is_canonicalised_the_way_the_core_does_it() {
        assert_eq!(
            canonical_origin("HTTPS://Example.COM:443/a?q=1#frag").as_deref(),
            Some("https://example.com")
        );
        assert_eq!(
            canonical_origin("http://127.0.0.1:8080/page").as_deref(),
            Some("http://127.0.0.1:8080")
        );
        assert_eq!(
            canonical_origin("http://user:pass@Example.org:80/").as_deref(),
            Some("http://example.org")
        );
        assert_eq!(
            canonical_origin("http://[::1]:8000/x").as_deref(),
            Some("http://[::1]:8000")
        );
        assert_eq!(canonical_origin("file:///tmp/x"), None);
        assert_eq!(canonical_origin("about:blank"), None);
        assert_eq!(canonical_origin("http:///missing"), None);
    }

    #[test]
    fn a_tab_disposition_becomes_the_cores_tab_disposition() {
        assert_eq!(
            popup_action(
                WindowOpenDisposition::NEW_FOREGROUND_TAB,
                Some("https://example.org/")
            ),
            PopupAction::Open(TabDisposition::Foreground)
        );
        assert_eq!(
            popup_action(
                WindowOpenDisposition::NEW_BACKGROUND_TAB,
                Some("https://example.org/")
            ),
            PopupAction::Open(TabDisposition::Background)
        );
        assert_eq!(
            popup_action(
                WindowOpenDisposition::NEW_WINDOW,
                Some("https://example.org/")
            ),
            PopupAction::Open(TabDisposition::Foreground)
        );
    }

    #[test]
    fn a_wanted_request_without_a_usable_url_is_claimed_and_dropped() {
        // v0 must never let CEF open its own window, even when the protocol has no
        // URL to carry.  ClaimOnly is the difference between "drop" and Ignore.
        for missing in [None, Some("")] {
            assert_eq!(
                popup_action(WindowOpenDisposition::NEW_POPUP, missing),
                PopupAction::ClaimOnly
            );
            assert_eq!(
                popup_action(WindowOpenDisposition::NEW_FOREGROUND_TAB, missing),
                PopupAction::ClaimOnly
            );
        }
    }

    #[test]
    fn a_same_tab_or_picture_in_picture_request_is_ignored() {
        assert_eq!(
            popup_action(
                WindowOpenDisposition::CURRENT_TAB,
                Some("https://example.org/")
            ),
            PopupAction::Ignore
        );
        assert_eq!(
            popup_action(
                WindowOpenDisposition::NEW_PICTURE_IN_PICTURE,
                Some("https://example.org/")
            ),
            PopupAction::Ignore
        );
    }

    #[test]
    fn the_named_keys_have_the_codes_chromium_switches_on() {
        assert_eq!(key_code("Return"), Some(13));
        assert_eq!(key_code("Tab"), Some(9));
        assert_eq!(key_code("Backspace"), Some(8));
        assert_eq!(key_code("Escape"), Some(27));
        assert_eq!(key_code("Delete"), Some(46));
        assert_eq!(key_code("PageDown"), Some(34));
        assert_eq!(key_code("Shift"), Some(16));
    }

    #[test]
    fn an_alphanumeric_is_its_uppercase_letter() {
        assert_eq!(key_code("a"), Some(65));
        assert_eq!(key_code("A"), Some(65), "shift is a flag, not a code");
        assert_eq!(key_code("7"), Some(55));
        assert_eq!(key_code(" "), Some(32), "a space is a code too");
    }

    #[test]
    fn function_keys_are_numbered_from_112() {
        assert_eq!(key_code("F1"), Some(112));
        assert_eq!(key_code("F5"), Some(116));
        assert_eq!(key_code("F24"), Some(135));
        assert_eq!(key_code("F25"), None, "there is no twenty-fifth");
    }

    #[test]
    fn a_name_with_no_code_is_not_a_key_the_page_hears() {
        assert_eq!(key_code("!"), None, "punctuation is text, not a key code");
        assert_eq!(key_code("é"), None, "a non-ASCII character is text too");
        assert_eq!(key_code("VoidSymbol"), None);
    }

    #[test]
    fn the_logo_key_is_commands_bit_and_not_the_left_button() {
        assert_eq!(modifiers(Modifiers::NONE), 0);
        assert_eq!(modifiers(Modifiers::new().with_shift()), 1 << 1);
        assert_eq!(modifiers(Modifiers::new().with_control()), 1 << 2);
        assert_eq!(modifiers(Modifiers::new().with_alt()), 1 << 3);
        assert_eq!(
            modifiers(Modifiers::new().with_logo()),
            1 << 7,
            "1 << 4 is the left mouse button"
        );
    }

    #[test]
    fn the_physical_key_code_is_the_one_the_window_gave() {
        assert_eq!(
            native_key_code(&KeyEvent::pressed("h")),
            0,
            "a caller with no hardware code does not invent one"
        );
        assert_eq!(
            native_key_code(&KeyEvent::pressed("h").with_native_code(43)),
            43
        );
    }

    #[test]
    fn a_notch_is_a_hundred_pixels_and_a_downward_one_is_negative() {
        assert_eq!(wheel_pixels(1), -NOTCH_PIXELS);
        assert_eq!(wheel_pixels(-2), 2 * NOTCH_PIXELS);
        assert_eq!(wheel_pixels(0), 0);
    }

    #[test]
    fn a_gesture_is_its_points_with_the_screens_sign() {
        assert_eq!(gesture_pixels(12.4), -12);
        assert_eq!(gesture_pixels(-3.6), 4);
        assert_eq!(gesture_pixels(0.0), 0);
    }

    #[test]
    fn a_page_factor_is_a_cef_logarithmic_level() {
        assert!((zoom_level_for(1.0) - 0.0).abs() < f64::EPSILON);
        assert!(
            (zoom_level_for(1.2) - 1.0).abs() < 1e-9,
            "one level is 120%"
        );
        assert!(
            (zoom_level_for(1.44) - 2.0).abs() < 1e-9,
            "two levels are 144%"
        );
        assert!(zoom_level_for(0.5) < 0.0, "half size is a negative level");
        assert!(zoom_level_for(2.0) > 0.0, "double size is a positive level");
    }

    #[test]
    fn a_held_button_is_a_mouse_flag() {
        assert_eq!(button_flags(Some(PointerButton::Primary)), 1 << 4);
        assert_eq!(button_flags(Some(PointerButton::Middle)), 1 << 5);
        assert_eq!(button_flags(Some(PointerButton::Secondary)), 1 << 6);
        assert_eq!(button_flags(Some(PointerButton::Back)), 1 << 4);
        assert_eq!(button_flags(None), 0);
    }
}
