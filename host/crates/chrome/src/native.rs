// anansi-chrome -- the declarative chrome state and the backends that draw it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The native chrome backend: GTK 4 drawing the state (README.md, the chrome state and the modules;
//! task M0-08).
//!
//! The chrome state puts the native backend in one row -- *"GTK 4 in the host window (Linux,
//! M1) | best IME/a11y, works with no engine loaded"* -- and there are two reasons the
//! chrome is native at all when a page can be drawn by an engine: a browser window must
//! appear and be usable before any engine has loaded anything (a session, concretely), and the
//! platform's text stack is what gives a mode line real IME and accessibility without
//! this tree writing either.  This module is that backend, and it is the *only*
//! platform-facing code in this crate: everything above it deals in [`ChromeState`] and
//! in this trait, and no other module imports a toolkit.
//!
//! # What it draws
//!
//! A header-less window holding a vertical box: a horizontal row of labels for the tab
//! strip (one label per `TabRow`, the active and pinned ones styled), a prompt area (a
//! title, input, one label per row and a preview), a horizontal row of labels for the
//! mode line (one label per [`Span`], styled by its [`SpanRole`]), and the echo area
//! (styled by its [`EchoKind`]: two labels, a `Status` for a message and an `Alert` for
//! an error, because GTK fixes a widget's accessible role once it is realised).  The
//! labels are reused between renders, so a repaint sets text instead of building
//! widgets.  Text that the page controls -- a title, a URL -- is ellipsized and its
//! natural width capped, so it cannot set the window's minimum size.
//!
//! It draws *only* the state it is given.  There is no page content here (README.md,
//! The modules: the chrome modules must never draw page content), no hint badge, and
//! nothing in this module decides which tab, buffer or URL is current: the state arrives
//! complete and this backend's whole job is to show it.  A prompt is a title, its input,
//! one row per candidate and an optional preview; the selected and marked rows are drawn
//! without a stylesheet so a monochrome theme still reads them.
//!
//! The echo line is one label, so its spans are concatenated in order with nothing
//! inserted between them -- inserting a separator would be the renderer deciding layout
//! the state did not ask for.
//!
//! # `present` and the toolkit's own clock
//!
//! GTK 4 paints on the frame clock of the surface it is drawing; there is no synchronous
//! "flush now" to call.  [`NativeChrome::present`](crate::ChromeBackend::present) is
//! therefore the closest honest thing: it asks the window for a redraw and, the first
//! time only, shows the window.  Showing it on every present would raise a window the
//! user has deliberately put behind another one, once per state change.
//!
//! # No display, no panic
//!
//! This environment -- and any CI runner -- has no display, so GTK cannot initialise.
//! [`NativeChrome::new`] returns [`ChromeError::ToolkitUnavailable`] with the toolkit's
//! own sentence instead of panicking, which is the same discipline `platform-linux`
//! applies to every service it does not have (README.md, the platform model and tiers: *"a missing
//! service is a runtime error with a reason"*).  A caller therefore has two outcomes to
//! handle and neither is a crash, and `tests/native.rs` asserts exactly that: it accepts
//! "constructed" on a machine with a display and the named error on one without.
//!
//! What could **not** be verified here is drawing itself: with no display there is no
//! frame, no shaping and no window to look at.  M0-08's screenshot-diff golden images
//! (README.md, the testing and CI chapter's chrome row) need a display and arrive with the machine that
//! has one; the milestone's own evidence is the repaint counter, which needs no display
//! at all.
//!
//! # The one platform-facing module, and still no OS conditional
//!
//! Portability is structural (invariant 12) and `chrome-*` is not on the portability
//! lint's allow-list, so this module contains no `cfg` attribute of any kind.  It does not
//! need one: GTK 4 is the chrome on every tier that has it, and where a platform has no
//! GTK the chrome is the `page` backend (README.md, the chrome state, M10-03 and M11-03),
//! which is a different backend in a different crate -- not a branch in this one.

use std::cell::{Cell, RefCell};
use std::rc::Rc;

use gtk::prelude::*;
use gtk4 as gtk;

use anansi_view::Support;

use crate::window::TabPlacement;

use crate::backend::{ChromeBackend, ChromeError};
use crate::capabilities::{ChromeCapabilities, ChromeCapability};
use crate::state::{
    ChromeLayout, ChromeState, Echo, EchoKind, Faces, NavButtonPlacement, Prompt, PromptAnchor,
    PromptRow, Span, SpanRole, StripPosition, TabKind, TabLifecycle, TabRow, TabStrip, Theme,
    WhichKey,
};

/// The backend's name, as [`ChromeBackend::name`] and a report spell it.
pub const NAME: &str = "native";

/// The window's title, which is the chrome's own title rather than a page's.
///
/// M0 has one window and one buffer, so a constant is honest; naming the current page
/// here would be the chrome deciding what is current, which is the core's (invariant 4).
const WINDOW_TITLE: &str = "anansi";

/// The CSS class a mode-line label carries for its role.
///
/// The class is a *style hook*, not a colour: the theme decides what `anansi-url`
/// looks like, and this crate keeps no palette, so a stylesheet can restyle the chrome
/// without a rebuild.
const fn mode_class(role: SpanRole) -> &'static str {
    match role {
        SpanRole::Mode => "anansi-mode",
        SpanRole::Url => "anansi-url",
        SpanRole::Title => "anansi-title",
        SpanRole::Load => "anansi-load",
        SpanRole::Zoom => "anansi-zoom",
        SpanRole::Find => "anansi-find",
        // An `Echo`-role span in the mode line is a message, not the echo *area*:
        // the area's own class is painted by `show_echo` on the echo labels.
        SpanRole::Echo => "anansi-message",
    }
}

/// The CSS class the window itself carries, so the core's `default` face can
/// paint the page's background behind every widget.
const WINDOW: &str = "anansi-window";

/// The CSS class the tab strip's box carries.
const TAB_STRIP: &str = "anansi-tab-strip";

/// The CSS class every tab row carries.
const TAB: &str = "anansi-tab";

/// The CSS class the active tab row carries.
const TAB_ACTIVE: &str = "anansi-tab-active";

/// The CSS class a group-header row carries.
const TAB_GROUP: &str = "anansi-tab-group";

/// The CSS class a collapsed row carries.
const TAB_COLLAPSED: &str = "anansi-tab-collapsed";

/// The group colour names the core can state, each with its CSS class.
const TAB_COLORS: [&str; 8] = [
    "blue", "green", "purple", "orange", "red", "teal", "yellow", "pink",
];

/// The CSS class a pinned tab row carries.
const TAB_PINNED: &str = "anansi-tab-pinned";

/// The CSS class an unloaded tab row carries.
const TAB_UNLOADED: &str = "anansi-tab-unloaded";

/// The CSS class a crashed tab row carries.
const TAB_CRASHED: &str = "anansi-tab-crashed";

/// The CSS class the close mark on a tab carries.
///
/// It is its own class and not `anansi-tab`: a row is one tab, the mark beside its
/// title is a button, and a stylesheet that styled a title and its close mark the
/// same would be telling a person the two are one thing.
const TAB_CLOSE: &str = "anansi-tab-close";

/// The CSS class the new-tab button carries at the end of the strip.
///
/// It is a button rather than a tab: it opens a new tab and never selects one, and
/// a stylesheet that styled it as a tab would say it is one of the rows it adds.
const TAB_NEW: &str = "anansi-tab-new";

/// The CSS class the clickable back and forward history buttons carry.
const NAV_BUTTON: &str = "anansi-nav-button";

/// What the close mark says when the core's layout has not named one.
///
/// A multiplication sign and not a letter: it is the mark every tab strip on the
/// desktop uses, and its accessible name is the thing a reader hears ("Close
/// Documentation"), so the glyph is decoration and the sentence is the meaning.
/// The core's `chrome.layout` carries the glyph a mode or a theme chose
/// (ADR-098); this is only the fallback for a state from before that field.
const DEFAULT_TAB_CLOSE_GLYPH: &str = "\u{00D7}";

/// The CSS class the prompt panel carries.
///
/// The panel is the solid surface behind the title, input, rows and preview,
/// distinct from each row's own `anansi-prompt-row` class: the row styles text
/// and hover, the panel styles the card they sit on, so a page behind the
/// overlay cannot show through the list.
const PROMPT: &str = "anansi-prompt";

/// The CSS class every prompt row carries.
const PROMPT_ROW: &str = "anansi-prompt-row";

/// The CSS class the selected prompt row carries.
const PROMPT_SELECTED: &str = "anansi-prompt-selected";

/// The CSS class a traditional context menu carries while it floats over the page.
const CONTEXT_MENU: &str = "anansi-context-menu";

/// The space between a context menu and the page area's edges, in points.
const CONTEXT_MENU_INSET: i32 = 8;

/// The space between the ordinary prompt and the page area's edges, in points.
///
/// The prompt floats over the page (v1.1.25), and a card inset from the edges
/// is what the theme's `border-radius` and `box-shadow` describe: a full-bleed
/// strip would be glued to the window and show only its square corners.  The
/// inset is the host's layout, like the menu's anchor margins and the
/// which-key panel's [`WHICH_KEY_INSET`]; the look of the card stays the
/// `prompt` face's (ADR-095).
const PROMPT_INSET: i32 = 12;

/// Clear the placement margins of the prompt box.
///
/// A menu is positioned with margins, and a prompt returned to the bottom bar
/// must not keep them.  GTK's measurement includes margins, so a menu also
/// clears them before it measures itself for a new anchor or a republish.
fn reset_prompt_margins(prompt: &gtk::Box) {
    prompt.set_margin_start(0);
    prompt.set_margin_top(0);
    prompt.set_margin_end(0);
    prompt.set_margin_bottom(0);
}

/// The inset the ordinary prompt keeps from the page area's edges, or zero.
///
/// Only a prompt drawn over the page is a card: a prompt in a standalone bar
/// (`tests/native.rs` builds one) keeps its margins clear.
fn prompt_inset(over_the_page: bool) -> i32 {
    if over_the_page { PROMPT_INSET } else { 0 }
}

/// Give the ordinary prompt its inset margins over the page, or clear them.
///
/// A menu placed at a pointer keeps its own anchor margins
/// ([`context_menu_margins`]), so this is only for the bottom prompt.
fn inset_prompt_margins(prompt: &gtk::Box, over_the_page: bool) {
    let inset = prompt_inset(over_the_page);
    prompt.set_margin_start(inset);
    prompt.set_margin_top(0);
    prompt.set_margin_end(inset);
    prompt.set_margin_bottom(inset);
}

/// The CSS class a prompt row's annotation carries.  The annotation is its own
/// label, aligned to the row's end, so a long title cannot push Marginalia's
/// margin out of place.
const PROMPT_ANNOTATION: &str = "anansi-prompt-annotation";

/// The CSS class an ordinary echoed message carries.
const ECHO_MESSAGE: &str = "anansi-message";

/// The CSS class an echoed error carries.
const ECHO_ERROR: &str = "anansi-error";

/// The CSS class the which-key panel carries.
const WHICH_KEY: &str = "anansi-which-key";

/// The space between the which-key panel and the focused pane's edge, in points.
///
/// The window's placement arithmetic uses the same inset, so the panel sits at
/// the pane's bottom-left in a window of any size.
pub(crate) const WHICH_KEY_INSET: i32 = 12;

/// The most characters a mode-line span asks the layout for.
///
/// A span is one URL, one title or a state word, and a URL can be thousands of
/// characters long.  A label with no ellipsis and no natural-width cap makes the
/// whole window's minimum width grow with the text: a tiling compositor then
/// gives the window that width, the page area is allocated tens of thousands of
/// pixels, and GSK's cairo upload refuses an image larger than the GPU's maximum
/// texture size (`gsk_gpu_upload_cairo_op: assertion failed: (image != NULL)`).
/// Capping the natural width and ellipsizing what does not fit keeps the window
/// -- and the page area -- the size of the window.  The full text is still the
/// accessible name (`describe_mode_line`), so a reader hears the whole URL.
const MODE_SPAN_MAX_CHARS: i32 = 120;

/// The most characters a tab's label asks the strip for when the core's layout
/// has not named a width.
///
/// A page title is arbitrary text from the page; the strip must not let one
/// grow the window (see [`MODE_SPAN_MAX_CHARS`]).  The core's `chrome.layout`
/// carries the width a mode or a theme chose (ADR-098); this is only the
/// fallback for a state from before that field.  The full title remains the
/// tab's accessible name.
const DEFAULT_TAB_TITLE_MAX_CHARS: i32 = 32;

/// The CSS class the mode line's box carries.
const MODE_LINE: &str = "anansi-mode-line";

/// The CSS class the echo area's label carries.
const ECHO_AREA: &str = "anansi-echo";

/// The CSS class the prompt's question carries.
const PROMPT_TITLE: &str = "anansi-prompt-title";

/// The CSS class the prompt's typed input carries.
const PROMPT_INPUT: &str = "anansi-prompt-input";

/// The CSS class the prompt's preview carries.
const PROMPT_PREVIEW: &str = "anansi-prompt-preview";

/// Report a click on a chrome widget that is not a prompt row as `Outside`.
///
/// The widgets are siblings of the row list, not its ancestors, so a row click never
/// bubbles through these and never sends both a row and a dismissal.
fn connect_outside_click(widget: &impl IsA<gtk::Widget>, clicked: &PromptClick) {
    let clicked = Rc::clone(clicked);
    let click = gtk::GestureClick::new();
    click.set_button(gtk::gdk::BUTTON_PRIMARY);
    click.connect_released(move |_gesture, _presses, _x, _y| {
        if let Some(callback) = clicked.borrow().as_ref() {
            callback(PromptChoice::Outside);
        }
    });
    widget.add_controller(click);
}

/// The text the which-key panel draws: the prefix, one line per choice, and a
/// footer when the choice list is longer than the panel may grow.
///
/// It is a function rather than a few lines inside the render so the row cap and
/// the group marker can be asserted without a display.  The wrap itself is the
/// label's, and needs the toolkit to allocate a width.
fn which_key_text(which: &WhichKey) -> String {
    let mut text = which.prefix().to_owned();
    let limit = usize::try_from(which.max_rows()).unwrap_or(usize::MAX);
    let shown = which.rows().len().min(limit);
    for row in &which.rows()[..shown] {
        text.push('\n');
        text.push_str("  ");
        text.push_str(row.key());
        text.push_str("  ");
        text.push_str(if row.group() { "+ more" } else { row.command() });
    }
    let hidden = which.rows().len() - shown;
    if hidden > 0 {
        text.push_str(&format!("\n  … {hidden} more"));
    }
    text
}

/// Whether tab rows stretch to fill the strip's width.
///
/// A vertical strip's rows fill its column so every close mark lines up at the
/// right edge; a horizontal strip's tabs keep their natural width, so a title
/// sits beside its own close mark instead of every tab taking an equal share
/// of the window.  The strip itself still fills the window's width in a
/// horizontal layout (`apply_layout`), so its background covers the row.
fn tab_rows_fill(position: StripPosition) -> bool {
    matches!(position, StripPosition::Left | StripPosition::Right)
}

/// The text a tab row draws: indentation, pin, active marker, then the title.
///
/// It is a function rather than a few lines inside the widget loop so the order
/// and the active marker can be asserted without a display.  The core states
/// depth, pin and activity; this only spells them.
fn tab_row_text(row: &TabRow) -> String {
    let mut text = "  ".repeat(row.depth() as usize);
    if row.has_children() {
        text.push_str(if row.collapsed() { "▸ " } else { "▾ " });
    }
    if row.pinned() {
        text.push_str("[p] ");
    }
    match row.lifecycle() {
        TabLifecycle::Live => {}
        TabLifecycle::Unloaded => text.push_str("[unloaded] "),
        TabLifecycle::Crashed => text.push_str("[crashed] "),
    }
    // The active row is marked in the text, not only by a CSS class: the chrome
    // crate ships no stylesheet, so a class alone would be an invisible decision
    // in the default theme.  `*` is also what a terminal strip uses, so it reads
    // without colour.  A group header names its kind instead of carrying the
    // active marker, because a group is not a tab the core made current.
    if row.kind() == TabKind::Group {
        text.push_str("[group] ");
    } else {
        text.push_str(if row.active() { "* " } else { "  " });
    }
    text.push_str(row.title());
    text
}

/// The text one prompt row draws.
///
/// `>` marks the selected row and `[x]` a marked one, in text rather than only
/// a stylesheet class, because this crate ships no theme and a class alone would
/// be invisible.  The detail follows the title after an em dash.  The annotation
/// is not part of this string: it has its own label at the row's end, and a
/// text-only reader asks [`crate::state::PromptRow::annotation`] for it.
fn prompt_row_text(row: &PromptRow, selected: bool) -> String {
    let mut text = String::new();
    text.push_str(if selected { "> " } else { "  " });
    text.push_str(if row.marked() { "[x] " } else { "    " });
    text.push_str(row.title());
    if !row.detail().is_empty() {
        text.push_str(" — ");
        text.push_str(row.detail());
    }
    text
}

/// The text one row of a traditional context menu draws.
///
/// A menu is not the keyboard list: the pointer selects a row, so there is no
/// selection column to reserve and no multi-selection checkbox.  The title and
/// its detail are the whole label; the selected row is shown by the theme's
/// selected class, which works whether or not the theme colours it.
fn context_menu_row_text(row: &PromptRow) -> String {
    let mut text = row.title().to_owned();
    if !row.detail().is_empty() {
        text.push_str(" — ");
        text.push_str(row.detail());
    }
    text
}

/// Give the tab strip its accessible role and name, once, when the bar is built.
///
/// The strip is a tab list (M7-03): a screen reader reaches it as a list of tabs
/// rather than a row of anonymous labels, and each tab row says which one is
/// selected, whether its subtree is expanded and where it sits in the strip.
///
/// *The role is set once, before the widget is in a realised tree.*  GTK refuses
/// to change a widget's accessible role after its accessible context is realised
/// and logs a `Gtk-CRITICAL` on every attempt (`gtk_widget_set_accessible_role`),
/// so every role in this file is set at construction and the render functions
/// only update the properties, states and relations that do change.  That is also
/// why the echo area is two labels: a message is a `Status` and an error is an
/// `Alert`, and a single label cannot change between them once it is on screen.
fn name_tab_strip(tabs: &gtk::Box) {
    tabs.set_accessible_role(gtk::AccessibleRole::TabList);
    tabs.update_property(&[
        gtk::accessible::Property::Label("Tabs"),
        gtk::accessible::Property::Orientation(gtk::Orientation::Horizontal),
    ]);
}

/// Describe one tab row to a screen reader.
///
/// The label a person sees carries text markers (`*`, `[p]`, indentation); the
/// accessible name is the tab's own title and the description is the facts, so a
/// reader says "Documentation, tab: active" instead of spelling out markers.  The
/// active tab is `Selected`; a tab with children in the strip is `Expanded`; a tab
/// without is neither (the state is removed rather than set to false, because a
/// leaf that claims to be expandable is a lie a reader acts on).  The `Tab` role
/// itself is set when the label is created, before it joins the strip.
fn describe_tab(label: &gtk::Label, row: &TabRow, index: usize, total: usize) {
    let mut facts: Vec<String> = Vec::new();
    if row.kind() == TabKind::Group {
        facts.push("group".to_owned());
    }
    if row.active() {
        facts.push("active".to_owned());
    }
    if row.pinned() {
        facts.push("pinned".to_owned());
    }
    if row.collapsed() {
        facts.push("collapsed".to_owned());
    }
    if !row.group_name().is_empty() && row.kind() != TabKind::Group {
        facts.push(format!("in group {}", row.group_name()));
    }
    if !row.color().is_empty() {
        facts.push(format!("colour {}", row.color()));
    }
    match row.lifecycle() {
        TabLifecycle::Live => {}
        TabLifecycle::Unloaded => facts.push("unloaded".to_owned()),
        TabLifecycle::Crashed => facts.push("crashed".to_owned()),
    }
    let kind = if row.kind() == TabKind::Group {
        "group"
    } else {
        "tab"
    };
    let description = if facts.is_empty() {
        kind.to_owned()
    } else {
        format!("{kind}: {}", facts.join(", "))
    };
    label.update_property(&[
        gtk::accessible::Property::Label(row.title()),
        gtk::accessible::Property::Description(&description),
    ]);
    label.update_state(&[
        gtk::accessible::State::Selected(if row.active() { Some(true) } else { None }),
        gtk::accessible::State::Expanded(if row.has_children() {
            Some(!row.collapsed())
        } else {
            None
        }),
    ]);
    label.update_relation(&[
        gtk::accessible::Relation::PosInSet((index + 1) as i32),
        gtk::accessible::Relation::SetSize(total as i32),
    ]);
}

/// Describe one prompt row to a screen reader.
///
/// Rows are list items (`ListItem`) of the prompt's list, named by their title and
/// described by their detail and annotation -- the two things the visual row puts
/// beside and after the title.  The selected row is `Selected`; the rest have no
/// selected state at all, which is what makes the difference readable.
fn describe_prompt_row(
    text: &gtk::Label,
    row: &PromptRow,
    index: usize,
    total: usize,
    selected: bool,
) {
    let mut description = row.detail().to_owned();
    if !row.annotation().is_empty() {
        if !description.is_empty() {
            description.push_str(" — ");
        }
        description.push_str(row.annotation());
    }
    text.update_property(&[
        gtk::accessible::Property::Label(row.title()),
        gtk::accessible::Property::Description(&description),
    ]);
    text.update_state(&[gtk::accessible::State::Selected(if selected {
        Some(true)
    } else {
        None
    })]);
    text.update_relation(&[
        gtk::accessible::Relation::PosInSet((index + 1) as i32),
        gtk::accessible::Relation::SetSize(total as i32),
    ]);
}

/// Describe the mode line as its spans' text.
///
/// The mode line is the chrome's status bar: its `Status` role is set once when
/// the bar is built, and this updates the accessible label joining the spans in
/// the order they are drawn.  The individual span labels keep their own text, so
/// a reader walking children still hears each part.
fn describe_mode_line(container: &gtk::Box, spans: &[Span]) {
    let joined: Vec<&str> = spans.iter().map(Span::text).collect();
    container.update_property(&[gtk::accessible::Property::Label(&joined.join(" "))]);
}

/// Name the echo label that is being shown.
///
/// The echo area is two labels with fixed roles -- `Status` for a message and
/// `Alert` for an error -- because a widget's accessible role cannot change once
/// it is realised; this only sets the accessible label on the one `show_echo`
/// made visible.
fn describe_echo(echo: &gtk::Label, text: &str) {
    echo.update_property(&[gtk::accessible::Property::Label(text)]);
}

/// The prompt's title, with Vertico's count when the core sent a total.
///
/// The count is the selected row's position in the whole match list over every
/// match, so it keeps climbing when the window scrolls.  A core that sends no
/// total keeps its plain title, which is how an older snapshot stays drawable.
fn prompt_title_text(prompt: &Prompt) -> String {
    if prompt.total() == 0 {
        return prompt.title().to_string();
    }
    let position = if prompt.rows().is_empty() {
        0
    } else {
        (prompt.offset() + prompt.selected() + 1).min(prompt.total())
    };
    format!("{} — {position}/{}", prompt.title(), prompt.total())
}

/// The widgets one prompt row owns: a title label that grows and an annotation
/// label that stays at the end.
#[derive(Clone)]
struct PromptRowWidgets {
    container: gtk::Box,
    text: gtk::Label,
    annotation: gtk::Label,
    /// The core's id for the row currently drawn in this position.  The row widgets
    /// are reused when a prompt refreshes, so a gesture reads the current id instead
    /// of the one that was there when the widget was built.
    id: Rc<RefCell<String>>,
}

/// What a click in the prompt area chose.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PromptChoice {
    /// The row with this id, as the core stated it.  An id survives a refresh that
    /// moves the row, and a row that is gone is not run.
    Row(String),
    /// The pointer moved over the row with this id.  A menu asks the core to
    /// select it, so the keyboard and the pointer share one selection.
    Hover(String),
    /// A chrome area outside every row: the title, the input, the preview, the tab
    /// strip, the mode line, the echo area -- or the page, which the host handles as
    /// page input.
    Outside,
}

/// The callback a prompt area's gestures run, shared with rows built later.
///
/// The outer `Rc` is the bar's one cell; the inner `Rc` is the callback itself, so a
/// gesture can clone the cell and a later `connect_prompt_click` replaces what every
/// existing widget calls.
type PromptClick = Rc<RefCell<Option<Rc<dyn Fn(PromptChoice)>>>>;

/// What a click on the tab strip chose.
///
/// The window hit-tests the tab labels, so the choice names the core's tab id and what
/// the click asked for: a primary click activates the tab, a middle click closes it.
/// The host validates the id against the strip it last drew and asks the core, which
/// owns tab order and which tab is active.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TabChoice {
    /// A primary click: make this tab active, or toggle a group's collapse.
    Activate(u64),
    /// A middle click or close mark: close this row's whole branch.
    Close(u64),
    /// Click the collapse marker: toggle this row's collapsed state.
    Collapse(u64),
    /// Drag this branch onto a target row with a placement.
    Move {
        /// The dragged row's id.
        id: u64,
        /// The row it landed on; `None` is the top-level end.
        target: Option<u64>,
        /// Where it landed relative to the target.
        placement: TabPlacement,
    },
    /// A primary click on the + button: open a new tab on the start page.
    New,
}

/// What a click on a history button asked for (ADR-113).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NavChoice {
    /// The back button: run the core's `back` command.
    Back,
    /// The forward button: run the core's `forward` command.
    Forward,
}

/// The callback the history buttons' gestures run.
type NavClick = Rc<RefCell<Option<Rc<dyn Fn(NavChoice)>>>>;

/// The callback a tab label's gesture runs, shared with labels built later.
type TabClick = Rc<RefCell<Option<Rc<dyn Fn(TabChoice)>>>>;

/// Build one clickable history button: its glyph, name, class and gesture.
fn make_nav_button(
    glyph: &str,
    name: &str,
    choice: NavChoice,
    callback: &NavClick,
) -> gtk::Label {
    let button = gtk::Label::new(Some(glyph));
    button.set_xalign(0.5);
    button.add_css_class(NAV_BUTTON);
    button.set_cursor_from_name(Some("pointer"));
    button.set_tooltip_text(Some(name));
    button.set_accessible_role(gtk::AccessibleRole::Button);
    button.update_property(&[gtk::accessible::Property::Label(name)]);
    button.set_visible(false);
    let clicked = Rc::clone(callback);
    let gesture = gtk::GestureClick::new();
    gesture.set_button(gtk::gdk::BUTTON_PRIMARY);
    gesture.connect_released(move |_gesture, _presses, _x, _y| {
        if let Some(callback) = clicked.borrow().as_ref() {
            callback(choice);
        }
    });
    button.add_controller(gesture);
    button
}

/// Whether `placement` puts a button in the tab strip.
const fn nav_in_strip(placement: NavButtonPlacement) -> bool {
    matches!(
        placement,
        NavButtonPlacement::StripStart | NavButtonPlacement::StripEnd
    )
}

/// Whether `placement` puts a button in the echo area.
const fn nav_in_echo(placement: NavButtonPlacement) -> bool {
    matches!(
        placement,
        NavButtonPlacement::EchoStart | NavButtonPlacement::EchoEnd
    )
}

/// Reparent `button` to the place `placement` names, or hide it when off.
fn place_nav_button(
    button: &gtk::Label,
    placement: NavButtonPlacement,
    tabs: &gtk::Box,
    mode_line: &gtk::Box,
    echo: &gtk::Box,
) {
    if button.parent().is_some() {
        button.unparent();
    }
    button.set_visible(!placement.is_off());
    match placement {
        NavButtonPlacement::Off => {}
        NavButtonPlacement::StripStart => tabs.prepend(button),
        NavButtonPlacement::StripEnd => tabs.append(button),
        NavButtonPlacement::ModeLineStart => mode_line.prepend(button),
        NavButtonPlacement::ModeLineEnd => mode_line.append(button),
        NavButtonPlacement::EchoStart => echo.prepend(button),
        NavButtonPlacement::EchoEnd => echo.append(button),
    }
}

/// The widgets one tab row owns: its label and the core's id for the tab it draws.
///
/// The label is reused across renders, so the id lives in a cell the gesture reads on
/// release rather than the one that was there when the widget was built.
#[derive(Clone)]
struct TabWidget {
    /// The row's box: the title label and the close mark side by side.
    row: gtk::Box,
    /// The title: the tab's accessible name, with the markers a person sees.
    label: gtk::Label,
    /// The close mark: a button of its own, so closing a tab is one click and not
    /// only a middle click.
    close: gtk::Label,
    /// The core's id for the tab this row draws now, shared with both gestures.
    id: Rc<Cell<u64>>,
    /// The row's current depth, so a click near the left can hit its collapse marker.
    depth: Rc<Cell<u32>>,
    /// Whether the row has children, so only a parent row has a collapse hit area.
    has_children: Rc<Cell<bool>>,
}

/// A chrome backend that draws with GTK 4.
///
/// [`NativeChrome::new`] builds a window that holds nothing but the chrome; that is
/// M0-08's backend and the window `tests/native.rs` constructs.  [`NativeChrome::bar`]
/// builds the same widgets without a window, which is what a browser window needs: the
/// strip above the page, the mode line and echo below it, one top-level window (see
/// [`crate::window`]).  Nothing here is `Send`: GTK widgets belong to the thread that
/// initialised GTK, which is why the trait this implements has no `Send` bound on it
/// either.
pub struct NativeChrome {
    window: Option<gtk::Window>,
    /// The window the caller owns this bar sits in, when the caller kept it.
    ///
    /// `page_window` hands the window back to the browser window, so the bare's
    /// own `window` is `None` there; this is the handle the bar still needs for
    /// the one thing it does to that window -- applying the title the core named
    /// (ADR-095).
    host_window: Option<gtk::Window>,
    column: gtk::Box,
    tabs: gtk::Box,
    /// The + button at the end of the strip: a pointer target that asks the core
    /// for a fresh tab.  It lives in the strip so it moves with a vertical strip.
    new_tab: gtk::Label,
    /// The clickable back history button, placed by the core's layout row.
    back_button: gtk::Label,
    /// The clickable forward history button, placed by the core's layout row.
    forward_button: gtk::Label,
    prompt: gtk::Box,
    which_key: gtk::Label,
    prompt_title: gtk::Label,
    prompt_input: gtk::Label,
    prompt_list: gtk::Box,
    prompt_preview: gtk::Label,
    mode_line: gtk::Box,
    /// The echo area: two labels, one `Status` for a message and one `Alert` for
    /// an error, so a role never has to change once the widget is on screen.
    echo: gtk::Box,
    echo_message: gtk::Label,
    echo_error: gtk::Label,
    tab_labels: Vec<TabWidget>,
    prompt_rows: Vec<PromptRowWidgets>,
    /// The callback a prompt-row click runs, installed by the window process after
    /// the widgets exist.  Every row's gesture holds this cell, so a row created by a
    /// later render sees a callback installed before it too.
    prompt_click: PromptClick,
    /// Whether the prompt currently shown is a traditional menu.  A row's hover
    /// controller checks it before writing `prompt.hover`, so an ordinary bottom
    /// prompt sends no hover lines at all.
    prompt_is_menu: Rc<Cell<bool>>,
    /// The callback a tab-label click runs, installed the same way and for the same
    /// reason: a label built by a later render shares this cell.
    tab_click: TabClick,
    /// The callback the history buttons' gestures run.
    nav_click: NavClick,
    mode_labels: Vec<gtk::Label>,
    presented: bool,
    /// The provider installed for the core's stylesheet (M3-06), kept so a
    /// repaint with the same sheet does not rebuild CSS and a new one can
    /// remove the old.
    provider: Option<gtk::CssProvider>,
    /// The CSS text and dark choice the installed provider was built from, so a
    /// restyled face with the same theme still reinstalls the sheet.
    installed: Option<(String, bool)>,
    /// The chrome's layout: the interface and where the strip is drawn.
    layout: ChromeLayout,
    /// Whether `apply_layout` has already assembled the widgets for `layout`.
    layout_applied: bool,
    /// The browser window's outer box (the strip beside the page for a vertical
    /// strip), or `None` for a standalone bar.
    window_root: Option<gtk::Box>,
    /// The browser window's main column, or `None` for a standalone bar.
    main_column: Option<gtk::Box>,
    /// The page area's overlay in a browser window, or `None` for a standalone bar.
    page_layer: Option<gtk::Overlay>,
}

impl NativeChrome {
    /// A window with a vertical box holding the strip, then the mode-line labels and
    /// the echo label.
    ///
    /// # Errors
    ///
    /// [`ChromeError::ToolkitUnavailable`] when GTK cannot initialise, which on a machine
    /// with no display is the normal outcome rather than an exceptional one.  GTK's own
    /// message is carried verbatim, because it is the only sentence that says what the
    /// toolkit needed.
    ///
    /// # Panics
    ///
    /// It does not panic on a missing display: GTK's initialisation check is the
    /// non-fatal one, so this function's failure path is a [`Result`].  (The `gtk4`
    /// crate's widget constructors assert that GTK was initialised *on this thread*, and
    /// this crate only calls them after a successful init.)
    pub fn new() -> Result<Self, ChromeError> {
        let mut chrome = Self::bar()?;

        let window = gtk::Window::new();
        window.set_title(Some(WINDOW_TITLE));
        window.add_css_class(WINDOW);
        // Header-less: the chrome draws no title bar of its own.  README.md, the chrome state
        // makes the chrome a *row of state*, and a decoration of our own would be a second
        // drawing of the same window's identity.
        window.set_decorated(false);
        window.set_default_size(800, 56);
        // The standalone chrome has no page area, so it stacks the strip over the
        // mode line and echo area itself.  A browser window places the same two
        // pieces around its page instead (see `crate::window`).
        let column = gtk::Box::new(gtk::Orientation::Vertical, 0);
        column.append(&chrome.tabs);
        column.append(&chrome.column);
        window.set_child(Some(&column));
        chrome.window = Some(window);
        Ok(chrome)
    }

    /// The bar alone: the strip, mode-line and echo widgets, with no window of
    /// their own.  The strip is a separate box so a browser window can place it
    /// above the page while the mode line and echo stay below.
    ///
    /// # Errors
    ///
    /// [`ChromeError::ToolkitUnavailable`] when GTK cannot initialise on this thread.
    /// GTK may be initialised more than once on one thread, so a caller that already has
    /// a window (a browser window, or a test of its own) does not have to sequence this
    /// call behind anything.
    pub(crate) fn bar() -> Result<Self, ChromeError> {
        gtk::init().map_err(|error| ChromeError::toolkit_unavailable(error.to_string()))?;

        let column = gtk::Box::new(gtk::Orientation::Vertical, 0);
        let tabs = gtk::Box::new(gtk::Orientation::Horizontal, 4);
        // The strip spans its window even when its tabs keep their natural
        // width, so the strip's background covers the whole row.
        tabs.set_hexpand(true);
        let prompt = gtk::Box::new(gtk::Orientation::Vertical, 0);
        let which_key = gtk::Label::new(None);
        which_key.set_xalign(0.0);
        which_key.set_wrap(true);
        which_key.set_wrap_mode(gtk::pango::WrapMode::WordChar);
        which_key.set_visible(false);
        let prompt_title = gtk::Label::new(None);
        let prompt_input = gtk::Label::new(None);
        let prompt_list = gtk::Box::new(gtk::Orientation::Vertical, 0);
        let prompt_preview = gtk::Label::new(None);
        // A description can be many lines (C-h k on a prefix lists its whole
        // subtree), and a label that grows to fit it would push the page off the
        // window.  Wrap it, cap it at six lines and ellipsize the rest; the full
        // text is still in the echo area and the prompt state.
        prompt_preview.set_wrap(true);
        prompt_preview.set_wrap_mode(gtk::pango::WrapMode::WordChar);
        prompt_preview.set_lines(6);
        prompt_preview.set_ellipsize(gtk::pango::EllipsizeMode::End);
        let mode_line = gtk::Box::new(gtk::Orientation::Horizontal, 12);
        // The core may send several rows (`chrome.rows`), and a label with no
        // wrapping would widen the window until a long report moved the page.
        // Wrapping keeps the text inside the strip; a message of one row draws
        // exactly as it did before rows could be several.
        //
        // Two labels rather than one: a message is a `Status` and an error is an
        // `Alert`, and GTK fixes a widget's accessible role when the widget is
        // realised.  The render shows one and hides the other.
        let echo = gtk::Box::new(gtk::Orientation::Vertical, 0);
        let echo_message = gtk::Label::new(None);
        let echo_error = gtk::Label::new(None);
        for label in [&echo_message, &echo_error] {
            label.set_xalign(0.0);
            label.set_wrap(true);
            label.set_wrap_mode(gtk::pango::WrapMode::WordChar);
            label.add_css_class(ECHO_AREA);
            // Nothing is echoed until a state says something is.
            label.set_visible(false);
        }
        echo_message.set_accessible_role(gtk::AccessibleRole::Status);
        echo_error.set_accessible_role(gtk::AccessibleRole::Alert);
        echo.append(&echo_message);
        echo.append(&echo_error);
        echo.set_visible(false);
        // A session before its core sends a strip has no row to draw.
        tabs.set_visible(false);
        // A closed prompt draws no area at all.
        prompt.set_visible(false);
        for label in [&prompt_title, &prompt_input, &prompt_preview] {
            label.set_xalign(0.0);
        }
        // A prompt's title and input are one line: a long value is cut with an
        // ellipsis rather than widening the window (the mode line's URL does the
        // same -- see `show_mode_line`).
        for label in [&prompt_title, &prompt_input] {
            label.set_ellipsize(gtk::pango::EllipsizeMode::End);
        }
        let prompt_click: PromptClick = Rc::new(RefCell::new(None));
        let tab_click: TabClick = Rc::new(RefCell::new(None));
        let nav_click: NavClick = Rc::new(RefCell::new(None));
        let back_button = make_nav_button("←", "Back", NavChoice::Back, &nav_click);
        let forward_button = make_nav_button("→", "Forward", NavChoice::Forward, &nav_click);
        // The new-tab button: a button a person clicks, with the same pointer
        // cursor and accessible name a tab's close mark has.  Its gesture runs
        // the shared tab-click cell so a bar without a callback ignores it.
        let new_tab = gtk::Label::new(Some("+"));
        new_tab.set_xalign(0.5);
        new_tab.add_css_class(TAB_NEW);
        new_tab.set_cursor_from_name(Some("pointer"));
        new_tab.set_tooltip_text(Some("New tab"));
        new_tab.set_accessible_role(gtk::AccessibleRole::Button);
        new_tab.update_property(&[gtk::accessible::Property::Label("New tab")]);
        let new_tab_click = Rc::clone(&tab_click);
        let new_tab_gesture = gtk::GestureClick::new();
        new_tab_gesture.set_button(gtk::gdk::BUTTON_PRIMARY);
        new_tab_gesture.connect_released(move |_gesture, _presses, _x, _y| {
            if let Some(callback) = new_tab_click.borrow().as_ref() {
                callback(TabChoice::New);
            }
        });
        new_tab.add_controller(new_tab_gesture);
        connect_outside_click(&tabs, &prompt_click);
        connect_outside_click(&prompt_title, &prompt_click);
        connect_outside_click(&prompt_input, &prompt_click);
        connect_outside_click(&prompt_preview, &prompt_click);
        connect_outside_click(&mode_line, &prompt_click);
        connect_outside_click(&echo, &prompt_click);
        connect_outside_click(&echo_message, &prompt_click);
        connect_outside_click(&echo_error, &prompt_click);
        prompt_title.add_css_class(PROMPT_ROW);
        prompt_title.add_css_class(PROMPT_TITLE);
        prompt_input.add_css_class(PROMPT_ROW);
        prompt_input.add_css_class(PROMPT_INPUT);
        prompt_preview.add_css_class(PROMPT_ROW);
        prompt_preview.add_css_class(PROMPT_PREVIEW);
        prompt.add_css_class(PROMPT);
        which_key.add_css_class(WHICH_KEY);
        tabs.add_css_class(TAB_STRIP);
        mode_line.add_css_class(MODE_LINE);
        // The accessibility tree (M7-03): the strip is a tab list, the mode line
        // and the echo labels are status/alert regions, and the prompt is a named
        // group holding a list of rows.  Every role here is set once, before the
        // widgets are realised: GTK refuses to change a role afterwards, so the
        // per-row roles are set when each row's label is created and only states,
        // properties and relations are updated as the state changes.
        name_tab_strip(&tabs);
        mode_line.set_accessible_role(gtk::AccessibleRole::Status);
        prompt.set_accessible_role(gtk::AccessibleRole::Group);
        prompt_list.set_accessible_role(gtk::AccessibleRole::List);
        prompt_list.update_property(&[gtk::accessible::Property::Label("Prompt rows")]);
        prompt.append(&prompt_title);
        prompt.append(&prompt_input);
        prompt.append(&prompt_list);
        prompt.append(&prompt_preview);

        column.append(&prompt);
        column.append(&which_key);
        column.append(&mode_line);
        column.append(&echo);

        Ok(Self {
            window: None,
            host_window: None,
            column,
            tabs,
            new_tab,
            back_button,
            forward_button,
            prompt,
            which_key,
            prompt_title,
            prompt_input,
            prompt_list,
            prompt_preview,
            mode_line,
            echo,
            echo_message,
            echo_error,
            tab_labels: Vec::new(),
            prompt_rows: Vec::new(),
            prompt_click,
            prompt_is_menu: Rc::new(Cell::new(false)),
            tab_click,
            nav_click,
            mode_labels: Vec::new(),
            presented: false,
            provider: None,
            installed: None,
            layout: ChromeLayout::default(),
            layout_applied: false,
            window_root: None,
            main_column: None,
            page_layer: None,
        })
    }

    /// The overlay the page is drawn in.
    ///
    /// The which-key panel is its first overlay child; the window that hosts an engine
    /// adds the engine's pane area and a ring layer under the panel, so the page a person
    /// sees is the engine's own widget (ADR-080).
    #[must_use]
    pub(crate) fn page_layer(&self) -> Option<gtk::Overlay> {
        self.page_layer.clone()
    }

    /// A browser window with `page` between this bar's strip and bottom bar.
    ///
    /// It is the one window assembly the real browser window uses, so the strip is
    /// above the page and the mode line and echo are below it in one place.  The
    /// caller keeps the returned bar to feed it [`ChromeState`]s; the page widget
    /// belongs to the window once this returns.
    ///
    /// The which-key panel floats over the page's bottom-left corner instead of
    /// taking a row in the bottom bar.  A bar row grew the window when a prefix
    /// paused and left a blank strip when the panel hid; the overlay keeps the page
    /// at the size the core laid out and the window at the size the person gave it.
    /// It accepts no pointer events, so a click on the panel is a click on the page.
    ///
    /// # The window is resizable, and that is a decision about the compositor
    ///
    /// A window that refuses to be resized is a window with a fixed size hint -- the
    /// toolkit publishes a minimum and a maximum of the same numbers -- and a scrolling
    /// tiling compositor opens those *floating*, by rule: niri floats a window whose size
    /// is fixed, so a browser that asked for one would be the single window on a niri
    /// desktop that never tiles beside anything.  So the window is resizable, and the
    /// page area is what the core's frame is drawn into: `crate::window` draws the frame
    /// one point per point, centred when the window has room around it and clipped when
    /// it has less (the page area's `Placement`).  A compositor that gives the window
    /// another size therefore moves the frame in the window and never invents a layout:
    /// the rectangles are still the core's, and a frame that followed the window is the
    /// core's resize path, which is where it belongs.
    ///
    /// # Errors
    ///
    /// [`ChromeError::ToolkitUnavailable`] when GTK cannot initialise on this thread.
    pub fn page_window(page: &impl IsA<gtk::Widget>) -> Result<(Self, gtk::Window), ChromeError> {
        let mut bar = Self::bar()?;
        let window = gtk::Window::new();
        window.set_title(Some(WINDOW_TITLE));
        window.add_css_class(WINDOW);
        let root = gtk::Box::new(gtk::Orientation::Horizontal, 0);
        let main = gtk::Box::new(gtk::Orientation::Vertical, 0);
        let page_layer = gtk::Overlay::new();
        page_layer.set_child(Some(page));
        // The panel was built inside the bottom bar; the browser window puts the
        // same label over the page instead, so it cannot resize the window.  The
        // core's panel carries its character and line caps (`show_which_key`
        // applies them); the label starts hidden and has none until one arrives.
        bar.which_key.unparent();
        bar.which_key.set_ellipsize(gtk::pango::EllipsizeMode::End);
        bar.which_key.set_halign(gtk::Align::Start);
        bar.which_key.set_valign(gtk::Align::End);
        bar.which_key.set_margin_start(WHICH_KEY_INSET);
        bar.which_key.set_margin_bottom(WHICH_KEY_INSET);
        bar.which_key.set_can_target(false);
        page_layer.add_overlay(&bar.which_key);
        // The prompt is an overlay at the bottom of the page rather than a bar row:
        // a ten-row palette that took a row grew the window and centred a smaller
        // frame in the leftover room, and a smaller prompt left that room behind.
        // Over the page it takes no layout height, so a prompt neither resizes the
        // window nor moves the panes.
        bar.prompt.unparent();
        bar.prompt.set_halign(gtk::Align::Fill);
        bar.prompt.set_valign(gtk::Align::End);
        bar.prompt.set_hexpand(true);
        bar.prompt.set_vexpand(false);
        page_layer.add_overlay(&bar.prompt);
        // The layout decides whether the strip is above the page, beside it or
        // absent, so the pieces are kept apart and `apply_layout` places them.
        root.append(&main);
        main.append(&page_layer);
        main.append(&bar.column);
        window.set_child(Some(&root));
        bar.host_window = Some(window.clone());
        bar.window_root = Some(root);
        bar.main_column = Some(main);
        bar.page_layer = Some(page_layer);
        let layout = bar.layout.clone();
        bar.apply_layout(layout);
        Ok((bar, window))
    }

    /// Put the strip, the page and the bottom bar where `layout` says.
    ///
    /// A horizontal strip is a row above the page; a vertical one is a column
    /// beside the page with the configured width; `off` leaves the strip out of
    /// the window altogether.  The widgets are reparented rather than rebuilt, so
    /// every tab label, prompt row and mode-line label is the same one across a
    /// layout change.
    fn apply_layout(&mut self, layout: ChromeLayout) {
        if self.layout_applied && self.layout == layout {
            return;
        }
        self.layout = layout.clone();
        let vertical = matches!(
            layout.strip_position(),
            StripPosition::Left | StripPosition::Right
        );
        self.tabs.set_orientation(if vertical {
            gtk::Orientation::Vertical
        } else {
            gtk::Orientation::Horizontal
        });
        if vertical {
            // Columns to points: a monospace column is about eight points wide,
            // clamped to the config table's range so a malformed peer cannot ask
            // for a strip wider than the window.
            let width = i32::try_from(layout.strip_width().saturating_mul(8))
                .unwrap_or(160)
                .clamp(80, 480);
            self.tabs.set_size_request(width, -1);
            self.tabs.set_valign(gtk::Align::Start);
            self.tabs.set_hexpand(false);
        } else {
            self.tabs.set_size_request(-1, -1);
            self.tabs.set_valign(gtk::Align::Fill);
            // A horizontal strip spans the window; its tabs do not stretch
            // (`show_tabs` keeps them at their natural width).
            self.tabs.set_hexpand(true);
        }
        if let (Some(root), Some(main), Some(page_layer)) =
            (&self.window_root, &self.main_column, &self.page_layer)
        {
            // Detach the pieces from wherever the previous layout put them, then
            // append them in this layout's order.
            main.unparent();
            self.tabs.unparent();
            page_layer.unparent();
            self.column.unparent();
            match layout.strip_position() {
                StripPosition::Horizontal => {
                    main.append(&self.tabs);
                    main.append(page_layer);
                    main.append(&self.column);
                    root.append(main);
                }
                StripPosition::Off => {
                    main.append(page_layer);
                    main.append(&self.column);
                    root.append(main);
                }
                StripPosition::Left => {
                    main.append(page_layer);
                    main.append(&self.column);
                    root.append(&self.tabs);
                    root.append(main);
                }
                StripPosition::Right => {
                    main.append(page_layer);
                    main.append(&self.column);
                    root.append(main);
                    root.append(&self.tabs);
                }
            }
        }
        self.layout_applied = true;
    }

    /// The window this backend draws into, for a host that embeds or positions it.
    ///
    /// [`None`] for a bar built without a window: that bar lives in whatever window
    /// its owner puts it in.
    #[must_use]
    pub fn window(&self) -> Option<&gtk::Window> {
        self.window.as_ref()
    }

    /// The which-key label, for the window's placement arithmetic.
    ///
    /// The label is an overlay child whose margins put it at the focused pane's
    /// bottom-left.  The window owns that arithmetic because it owns
    /// [`crate::window::Placement`]; this accessor is the one hand-off, and it
    /// hands out the toolkit's own reference-counted handle.
    #[must_use]
    pub(crate) fn which_key_label(&self) -> gtk::Label {
        self.which_key.clone()
    }

    /// The prompt box, for the window that raises it above the engine's pane area.
    #[must_use]
    pub(crate) fn prompt_box(&self) -> gtk::Box {
        self.prompt.clone()
    }

    /// Show `strip` in the tab row, reusing the labels that are already there.
    ///
    /// The row draws the core's order, activity, pin and depth and decides none of
    /// them: depth is indentation, a pin is a leading `[p]`, and the active row is a
    /// CSS class plus a leading `*` so it is visible without a stylesheet.  A strip
    /// with no row hides the whole row rather than leaving an empty bar line.
    fn show_tabs(&mut self, strip: &TabStrip) {
        let drawn = self.layout.strip_position() != StripPosition::Off;
        let has_nav = nav_in_strip(self.layout.back_button())
            || nav_in_strip(self.layout.forward_button());
        self.tabs.set_visible((!strip.is_empty() || has_nav) && drawn);
        let fill = tab_rows_fill(self.layout.strip_position());
        let title_max_chars = i32::try_from(self.layout.strip_title_max_chars())
            .unwrap_or(DEFAULT_TAB_TITLE_MAX_CHARS)
            .clamp(8, 200);
        let close_glyph = self.layout.strip_close_glyph().to_owned();
        let close_glyph = if close_glyph.is_empty() {
            DEFAULT_TAB_CLOSE_GLYPH.to_owned()
        } else {
            close_glyph
        };
        let mut added_row = false;
        for (index, row) in strip.rows().iter().enumerate() {
            let existing = self.tab_labels.get(index).cloned();
            let widget = match existing {
                Some(widget) => widget,
                None => {
                    let label = gtk::Label::new(None);
                    label.set_xalign(0.0);
                    // A vertical strip's rows fill its width; a horizontal
                    // strip's label keeps its natural width (tab_rows_fill).
                    label.set_hexpand(fill);
                    label.add_css_class(TAB);
                    // A tab is a target: the pointer says so.
                    label.set_cursor_from_name(Some("pointer"));
                    // A long page title is cut with an ellipsis rather than
                    // widening the strip (and with it the window): the tab's
                    // full title is still its accessible name.  The cap comes
                    // from the core's layout in the loop below.
                    label.set_ellipsize(gtk::pango::EllipsizeMode::End);
                    // The role is set before the label is added to the strip,
                    // while its accessible context is not yet realised.
                    label.set_accessible_role(gtk::AccessibleRole::Tab);
                    // The row's own id, depth and child fact, so a gesture reads
                    // the row it is drawing now rather than the one it was built for.
                    let id: Rc<Cell<u64>> = Rc::new(Cell::new(0));
                    let depth: Rc<Cell<u32>> = Rc::new(Cell::new(0));
                    let has_children: Rc<Cell<bool>> = Rc::new(Cell::new(false));
                    let clicked = Rc::clone(&self.tab_click);
                    let clicked_id = Rc::clone(&id);
                    let clicked_depth = Rc::clone(&depth);
                    let clicked_children = Rc::clone(&has_children);
                    let click = gtk::GestureClick::new();
                    // `set_button(0)` receives every button, and the released signal
                    // names which one it was: a primary click on the collapse marker
                    // toggles collapse, a primary click elsewhere selects the tab (or
                    // toggles a group), a middle click closes the branch, and any
                    // other button is not a row action.  An id of 0 means no row has
                    // been drawn in this slot.
                    click.set_button(0);
                    click.connect_released(move |gesture, _presses, x, _y| {
                        let id = clicked_id.get();
                        if id == 0 {
                            return;
                        }
                        let marker_end = 18.0 + f64::from(clicked_depth.get()) * 16.0;
                        let choice = match gesture.current_button() {
                            1 if clicked_children.get() && x < marker_end => {
                                TabChoice::Collapse(id)
                            }
                            1 => TabChoice::Activate(id),
                            2 => TabChoice::Close(id),
                            _ => return,
                        };
                        if let Some(callback) = clicked.borrow().as_ref() {
                            callback(choice);
                        }
                    });
                    label.add_controller(click);
                    // Drag the row onto another row: the drag carries the row's id
                    // as a string, and a row's drop target reads it and asks the
                    // core to move the branch before, after or into the target.
                    let drag_id = Rc::clone(&id);
                    let drag = gtk::DragSource::new();
                    drag.set_actions(gtk::gdk::DragAction::MOVE);
                    drag.connect_prepare(move |_drag, _x, _y| {
                        let id = drag_id.get();
                        if id == 0 {
                            None
                        } else {
                            Some(gtk::gdk::ContentProvider::for_value(
                                &id.to_string().to_value(),
                            ))
                        }
                    });
                    label.add_controller(drag);
                    // The close mark: its own button, with its own gesture, so a
                    // primary click on the mark closes the tab while a primary click
                    // on the title still selects it.  The role is set here, before
                    // the label is in a realised tree, for the reason every role in
                    // this file is (`gtk_widget_set_accessible_role` refuses a
                    // change once a context exists).
                    let close = gtk::Label::new(None);
                    close.set_xalign(1.0);
                    close.add_css_class(TAB_CLOSE);
                    close.set_cursor_from_name(Some("pointer"));
                    close.set_accessible_role(gtk::AccessibleRole::Button);
                    let close_id = Rc::clone(&id);
                    let close_click = Rc::clone(&self.tab_click);
                    let close_gesture = gtk::GestureClick::new();
                    close_gesture.set_button(gtk::gdk::BUTTON_PRIMARY);
                    close_gesture.connect_released(move |_gesture, _presses, _x, _y| {
                        let id = close_id.get();
                        if id == 0 {
                            return;
                        }
                        if let Some(callback) = close_click.borrow().as_ref() {
                            callback(TabChoice::Close(id));
                        }
                    });
                    close.add_controller(close_gesture);
                    let row_box = gtk::Box::new(gtk::Orientation::Horizontal, 0);
                    // A vertical strip's rows fill its width; a horizontal strip's
                    // row keeps its natural width (tab_rows_fill).
                    row_box.set_hexpand(fill);
                    row_box.append(&label);
                    row_box.append(&close);
                    // Drop target: a branch dropped on this row lands before, after
                    // or into it depending on which third of the row the pointer is
                    // in along the strip's direction.
                    let drop =
                        gtk::DropTarget::new(gtk::glib::Type::STRING, gtk::gdk::DragAction::MOVE);
                    let drop_target_id = Rc::clone(&id);
                    let drop_click = Rc::clone(&self.tab_click);
                    let drop_widget = row_box.clone();
                    drop.connect_drop(move |_drop, value, x, y| {
                        let Ok(source) = value
                            .get::<String>()
                            .ok()
                            .and_then(|text| text.parse::<u64>().ok())
                            .ok_or(())
                        else {
                            return false;
                        };
                        let target = drop_target_id.get();
                        if target == 0 {
                            return false;
                        }
                        let width = f64::from(drop_widget.width().max(1));
                        let height = f64::from(drop_widget.height().max(1));
                        let fraction = if width >= height {
                            x / width
                        } else {
                            y / height
                        };
                        let placement = if fraction < 0.34 {
                            TabPlacement::Before
                        } else if fraction > 0.67 {
                            TabPlacement::After
                        } else {
                            TabPlacement::Into
                        };
                        if let Some(callback) = drop_click.borrow().as_ref() {
                            callback(TabChoice::Move {
                                id: source,
                                target: Some(target),
                                placement,
                            });
                        }
                        true
                    });
                    row_box.add_controller(drop);
                    self.tabs.append(&row_box);
                    added_row = true;
                    let widget = TabWidget {
                        row: row_box,
                        label,
                        close,
                        id,
                        depth,
                        has_children,
                    };
                    self.tab_labels.push(widget.clone());
                    widget
                }
            };
            widget.id.set(row.id());
            widget.depth.set(row.depth());
            widget.has_children.set(row.has_children());
            widget.row.set_visible(true);
            widget.close.set_visible(true);
            // A layout change reparents the same rows; the strip's direction
            // decides whether they stretch across it or sit at their width.
            widget.label.set_hexpand(fill);
            widget.row.set_hexpand(fill);
            widget.label.set_max_width_chars(title_max_chars);
            widget.close.set_text(&close_glyph);
            // The mark is decoration; a reader hears which tab it closes.
            widget
                .close
                .update_property(&[gtk::accessible::Property::Label(&format!(
                    "Close {}",
                    row.title()
                ))]);
            let label = &widget.label;
            label.set_text(&tab_row_text(row));
            label.set_visible(true);
            if row.active() {
                label.add_css_class(TAB_ACTIVE);
            } else {
                label.remove_css_class(TAB_ACTIVE);
            }
            if row.pinned() {
                label.add_css_class(TAB_PINNED);
            } else {
                label.remove_css_class(TAB_PINNED);
            }
            if matches!(row.lifecycle(), TabLifecycle::Unloaded) {
                label.add_css_class(TAB_UNLOADED);
            } else {
                label.remove_css_class(TAB_UNLOADED);
            }
            if matches!(row.lifecycle(), TabLifecycle::Crashed) {
                label.add_css_class(TAB_CRASHED);
            } else {
                label.remove_css_class(TAB_CRASHED);
            }
            if row.kind() == TabKind::Group {
                label.add_css_class(TAB_GROUP);
            } else {
                label.remove_css_class(TAB_GROUP);
            }
            if row.collapsed() {
                label.add_css_class(TAB_COLLAPSED);
            } else {
                label.remove_css_class(TAB_COLLAPSED);
            }
            for color in TAB_COLORS {
                let class = format!("anansi-tab-color-{color}");
                label.remove_css_class(&class);
            }
            if TAB_COLORS.contains(&row.color()) {
                label.add_css_class(&format!("anansi-tab-color-{}", row.color()));
            }
            describe_tab(label, row, index, strip.rows().len());
        }
        for widget in self.tab_labels.iter().skip(strip.rows().len()) {
            widget.row.set_visible(false);
            widget.label.set_visible(false);
            widget.close.set_visible(false);
        }
        // The + button is always the last strip child, after every tab row.  It
        // is appended once and moved only when a new row was just added.
        if added_row || self.new_tab.parent().is_none() {
            if self.new_tab.parent().is_some() {
                self.tabs.remove(&self.new_tab);
            }
            self.tabs.append(&self.new_tab);
        }
    }

    /// Run `callback` for a click in the prompt area: the row it chose, or outside.
    ///
    /// The row widgets do the hit test, so no window coordinates and no prompt
    /// geometry cross the process boundary.  The chrome's non-row widgets report
    /// `Outside`, and so does a row when the click is not on it.  This method is for
    /// the window process: it writes the choice to its host, and a bar without a
    /// callback simply ignores clicks.  Every gesture reads the shared cell, so a row
    /// built after this call works the same as one built before it.
    pub fn connect_prompt_click(&mut self, callback: impl Fn(PromptChoice) + 'static) {
        *self.prompt_click.borrow_mut() = Some(Rc::new(callback));
    }

    /// Run `callback` for a gesture on a tab row: which row, and whether it was asked
    /// to activate, close, collapse or move.
    ///
    /// The tab rows hit-test themselves, so no window coordinates and no strip
    /// geometry cross the process boundary; the callback carries the core's node id,
    /// and a move carries the target id and placement.
    /// Every gesture reads the shared cell, so a label built after this call works the
    /// same as one built before it, and a bar without a callback simply ignores clicks.
    pub fn connect_tab_click(&mut self, callback: impl Fn(TabChoice) + 'static) {
        *self.tab_click.borrow_mut() = Some(Rc::new(callback));
    }

    /// Run `callback` for a click on the back or forward history button.
    ///
    /// The buttons are chrome input like the + button: the widget knows which
    /// command it asks for, and the window sends it to the host, which hands the
    /// core the same `back` or `forward` command a key binding runs (ADR-113).
    pub fn connect_nav_click(&mut self, callback: impl Fn(NavChoice) + 'static) {
        *self.nav_click.borrow_mut() = Some(Rc::new(callback));
    }

    /// Put the back and forward buttons where the core's layout names them.
    fn apply_nav_buttons(&mut self, layout: &ChromeLayout) {
        let tabs = self.tabs.clone();
        let mode_line = self.mode_line.clone();
        let echo = self.echo.clone();
        place_nav_button(
            &self.back_button,
            layout.back_button(),
            &tabs,
            &mode_line,
            &echo,
        );
        place_nav_button(
            &self.forward_button,
            layout.forward_button(),
            &tabs,
            &mode_line,
            &echo,
        );
    }

    /// Show `prompt` above the mode line, or hide the whole area when there is none.
    ///
    /// Every row gets a title label and an annotation label, reused across
    /// renders.  The annotation is aligned to the row's end, so a long title cannot
    /// push it away.  The selected row and every marked row carry text markers as
    /// well as classes, because a theme is not guaranteed; the preview is hidden
    /// when the core has none.  A row's container is also the click target: the
    /// gesture names the row it was built for, and the shared callback carries that
    /// index to the window process.
    fn show_prompt(&mut self, prompt: Option<&Prompt>) {
        let menu = matches!(
            prompt,
            Some(prompt) if prompt.is_menu() && prompt.anchor().is_some() && self.page_layer.is_some()
        );
        self.prompt_is_menu.set(menu);
        self.present_prompt(menu);
        let Some(prompt) = prompt else {
            self.prompt.set_visible(false);
            return;
        };
        self.prompt.set_visible(true);
        let title = prompt_title_text(prompt);
        self.prompt
            .update_property(&[gtk::accessible::Property::Label(&title)]);
        self.prompt_title.set_text(&title);
        self.prompt_title.set_visible(!menu);
        self.prompt_input.set_text(&format!("> {}", prompt.input()));
        self.prompt_input.set_visible(!menu);
        for (index, row) in prompt.rows().iter().enumerate() {
            let widgets = match self.prompt_rows.get(index).cloned() {
                Some(widgets) => widgets,
                None => {
                    // Marginalia's margin: the title takes the space and the
                    // annotation keeps its own label at the row's end.
                    let container = gtk::Box::new(gtk::Orientation::Horizontal, 12);
                    // A row is a target: the pointer says so.
                    container.set_cursor_from_name(Some("pointer"));
                    let text = gtk::Label::new(None);
                    text.set_xalign(0.0);
                    text.set_hexpand(true);
                    text.set_ellipsize(gtk::pango::EllipsizeMode::End);
                    text.set_max_width_chars(72);
                    text.add_css_class(PROMPT_ROW);
                    // The row's role is set before the label joins the realised
                    // container; the render only updates its states and relations.
                    text.set_accessible_role(gtk::AccessibleRole::ListItem);
                    let annotation = gtk::Label::new(None);
                    annotation.set_xalign(1.0);
                    annotation.set_halign(gtk::Align::End);
                    annotation.set_ellipsize(gtk::pango::EllipsizeMode::End);
                    annotation.set_max_width_chars(24);
                    annotation.add_css_class(PROMPT_ROW);
                    annotation.add_css_class(PROMPT_ANNOTATION);
                    container.append(&text);
                    container.append(&annotation);
                    let clicked = Rc::clone(&self.prompt_click);
                    let id: Rc<RefCell<String>> = Rc::new(RefCell::new(String::new()));
                    let clicked_id = Rc::clone(&id);
                    let click = gtk::GestureClick::new();
                    // A primary click runs a row; a right or middle click on the
                    // menu is not a menu action.
                    click.set_button(gtk::gdk::BUTTON_PRIMARY);
                    click.connect_released(move |_gesture, _presses, _x, _y| {
                        if let Some(callback) = clicked.borrow().as_ref() {
                            let id = clicked_id.borrow().clone();
                            if !id.is_empty() {
                                callback(PromptChoice::Row(id));
                            }
                        }
                    });
                    container.add_controller(click);
                    // A menu follows the mouse: entering a row names it so the
                    // core moves the selection there.  The host ignores a hover
                    // when the prompt is not a menu, so the bottom prompt keeps
                    // its keyboard selection.
                    let hovered = Rc::clone(&self.prompt_click);
                    let hovered_id = Rc::clone(&id);
                    let hovered_is_menu = Rc::clone(&self.prompt_is_menu);
                    let motion = gtk::EventControllerMotion::new();
                    motion.connect_enter(move |_controller, _x, _y| {
                        if !hovered_is_menu.get() {
                            return;
                        }
                        if let Some(callback) = hovered.borrow().as_ref() {
                            let id = hovered_id.borrow().clone();
                            if !id.is_empty() {
                                callback(PromptChoice::Hover(id));
                            }
                        }
                    });
                    container.add_controller(motion);
                    self.prompt_list.append(&container);
                    let widgets = PromptRowWidgets {
                        container,
                        text,
                        annotation,
                        id,
                    };
                    self.prompt_rows.push(widgets.clone());
                    widgets
                }
            };
            widgets.id.replace(row.id().to_string());
            let selected = index == prompt.selected();
            widgets.text.set_text(&if menu {
                context_menu_row_text(row)
            } else {
                prompt_row_text(row, selected)
            });
            widgets.annotation.set_text(row.annotation());
            widgets.annotation.set_visible(!row.annotation().is_empty());
            widgets.container.set_visible(true);
            describe_prompt_row(&widgets.text, row, index, prompt.rows().len(), selected);
            for label in [&widgets.text, &widgets.annotation] {
                if selected {
                    label.add_css_class(PROMPT_SELECTED);
                } else {
                    label.remove_css_class(PROMPT_SELECTED);
                }
            }
        }
        for widgets in self.prompt_rows.iter().skip(prompt.rows().len()) {
            widgets.container.set_visible(false);
        }
        if menu {
            self.prompt_preview.set_visible(false);
            self.place_context_menu(prompt);
        } else {
            // Over the page the prompt is a card inset from the edges; a prompt
            // in a standalone bar keeps its margins clear.
            inset_prompt_margins(&self.prompt, self.page_layer.is_some());
            match prompt.preview() {
                Some(preview) if !preview.is_empty() => {
                    self.prompt_preview.set_text(preview);
                    self.prompt_preview.set_visible(true);
                }
                _ => self.prompt_preview.set_visible(false),
            }
        }
    }

    /// Put the prompt in the bottom bar or over the page as a traditional menu.
    ///
    /// The prompt box is one widget either way, so every row label, click
    /// gesture and hover gesture survives a change between the two presentations.
    /// The overlay child is added last, so the menu is above the page, its focus
    /// rings and the which-key panel.
    fn present_prompt(&mut self, menu: bool) {
        if self.page_layer.is_some() {
            if menu {
                self.prompt.add_css_class(CONTEXT_MENU);
                self.prompt.set_halign(gtk::Align::Start);
                self.prompt.set_valign(gtk::Align::Start);
                self.prompt.set_hexpand(false);
                self.prompt.set_vexpand(false);
            } else {
                self.prompt.remove_css_class(CONTEXT_MENU);
                self.prompt.set_halign(gtk::Align::Fill);
                self.prompt.set_valign(gtk::Align::End);
                self.prompt.set_hexpand(true);
                self.prompt.set_vexpand(false);
                inset_prompt_margins(&self.prompt, true);
            }
        } else {
            self.prompt.remove_css_class(CONTEXT_MENU);
            self.prompt.set_halign(gtk::Align::Fill);
            self.prompt.set_valign(gtk::Align::Fill);
            self.prompt.set_hexpand(false);
            self.prompt.set_vexpand(false);
            reset_prompt_margins(&self.prompt);
        }
    }

    /// Place the menu near its anchor, kept inside the page area.
    ///
    /// The anchor is in the frame's points; the page area may centre the frame
    /// or clip it, so [`crate::window::Placement`] gives the frame's origin in
    /// the overlay's coordinates.  A menu that would run past the right or
    /// bottom edge moves left or up just enough to stay inside, which is the
    /// clamping every desktop menu does.
    fn place_context_menu(&mut self, prompt: &Prompt) {
        let Some(anchor) = prompt.anchor() else {
            return;
        };
        let Some(layer) = self.page_layer.as_ref() else {
            return;
        };
        let (area_width, area_height) = (layer.width(), layer.height());
        if area_width <= 0 || area_height <= 0 {
            return;
        }
        // GTK includes a widget's own margins in its measurement.  Reset them
        // before measuring: a republished menu (a hover selecting another row)
        // still carries the old placement margins, and measuring with them
        // included would inflate the menu and clamp it away from the pointer.
        reset_prompt_margins(&self.prompt);
        let (_, natural_width, _, _) = self.prompt.measure(gtk::Orientation::Horizontal, -1);
        let (_, natural_height, _, _) = self
            .prompt
            .measure(gtk::Orientation::Vertical, natural_width);
        let (x, y) = context_menu_margins(
            area_width,
            area_height,
            anchor,
            natural_width,
            natural_height,
        );
        self.prompt.set_margin_start(x);
        self.prompt.set_margin_top(y);
        self.prompt.set_margin_end(0);
        self.prompt.set_margin_bottom(0);
    }

    /// Show the keys under a half-typed prefix, or hide the panel when no prefix
    /// is waiting.
    ///
    /// The panel is one wrapped label: the prefix, then one line per next chord.
    /// A group says `+ more` because the next chord opens another prefix, which is
    /// the whole point of showing the hint before the person presses it.
    fn show_which_key(&mut self, which: Option<&WhichKey>) {
        let Some(which) = which else {
            self.which_key.set_visible(false);
            return;
        };
        self.which_key
            .set_max_width_chars(i32::try_from(which.max_chars()).unwrap_or(72).clamp(8, 200));
        self.which_key
            .set_lines(i32::try_from(which.max_lines()).unwrap_or(14).clamp(1, 64));
        self.which_key.set_text(&which_key_text(which));
        self.which_key.set_visible(true);
    }

    /// Show `spans` in the mode-line row, reusing the labels that are already there.
    ///
    /// A label that no span uses any more is hidden rather than destroyed: a later state
    /// may use it again, and hiding is one call instead of a widget teardown per
    /// repaint.
    fn show_mode_line(&mut self, spans: &[Span]) {
        for (index, span) in spans.iter().enumerate() {
            let existing = self.mode_labels.get(index).cloned();
            let label = match existing {
                Some(label) => label,
                None => {
                    let label = gtk::Label::new(None);
                    label.set_xalign(0.0);
                    // One span is usually the page's URL, which can be thousands of
                    // characters: a label with no ellipsis makes the window's
                    // minimum width follow the URL, and a window wider than the
                    // GPU's maximum texture size crashes GSK when it uploads the
                    // page area.  Ellipsize it and cap the width it asks for.
                    label.set_ellipsize(gtk::pango::EllipsizeMode::End);
                    label.set_max_width_chars(MODE_SPAN_MAX_CHARS);
                    self.mode_line.append(&label);
                    self.mode_labels.push(label.clone());
                    label
                }
            };
            label.set_text(span.text());
            label.set_visible(true);
            // The role may change for a given position (a span added or removed ahead of
            // it), so every known class is cleared before this span's one is applied.
            for role in SpanRole::ALL {
                label.remove_css_class(mode_class(role));
            }
            label.add_css_class(mode_class(span.role()));
        }
        for label in self.mode_labels.iter().skip(spans.len()) {
            label.set_visible(false);
        }
        describe_mode_line(&self.mode_line, spans);
    }

    /// Show `echo` in the echo area: its text, its style, and the label whose
    /// accessible role is the one for its kind.
    ///
    /// A message is a `Status` and an error is an `Alert`, and GTK fixes a
    /// widget's accessible role once it is realised: the bar therefore holds two
    /// labels, one of each role, and this makes one visible and hides the other.
    /// The hidden label is also emptied so a reader walking the tree does not
    /// find the previous message beside the new one.
    fn show_echo(&mut self, echo: &Echo) {
        let (shown, hidden, shown_class, hidden_class) = match echo.kind() {
            EchoKind::None => {
                for label in [&self.echo_message, &self.echo_error] {
                    label.set_text("");
                    label.set_visible(false);
                }
                let has_nav = nav_in_echo(self.layout.back_button())
                    || nav_in_echo(self.layout.forward_button());
                self.echo.set_visible(has_nav);
                return;
            }
            EchoKind::Message => (
                &self.echo_message,
                &self.echo_error,
                ECHO_MESSAGE,
                ECHO_ERROR,
            ),
            EchoKind::Error => (
                &self.echo_error,
                &self.echo_message,
                ECHO_ERROR,
                ECHO_MESSAGE,
            ),
        };
        hidden.set_text("");
        hidden.remove_css_class(hidden_class);
        hidden.set_visible(false);
        shown.set_text(&echo.text());
        shown.remove_css_class(hidden_class);
        shown.add_css_class(shown_class);
        shown.set_visible(true);
        self.echo.set_visible(true);
        describe_echo(shown, &echo.text());
    }

    /// Install the core's stylesheet, when it changed or when the platform's dark
    /// preference flipped under it (M3-06).
    ///
    /// The core owns the palette and sends both themes; the only decision left here
    /// is which sheet `theme: system` means, and that is answered by GTK's own
    /// settings because only the toolkit can see the platform's preference.  An
    /// empty sheet is the state before `faces.changed` arrives: nothing is
    /// installed, so the backend draws exactly as it did before faces existed.
    /// Apply the window's title the core named, or the window's own name.
    ///
    /// The title is the core's text (ADR-095): the focused page's title and the
    /// browser's own, so a window says what it is showing without the window
    /// deciding what a title is.  A state that names none -- a peer before the
    /// field, or a host that has not heard from its core -- keeps the name the
    /// window was built with.
    fn show_window_title(&mut self, title: Option<&str>) {
        let window = self.window.as_ref().or(self.host_window.as_ref());
        if let Some(window) = window {
            let next = title.unwrap_or(WINDOW_TITLE);
            if window.title().as_deref() != Some(next) {
                window.set_title(Some(next));
            }
        }
    }

    fn install_faces(&mut self, faces: &Faces) {
        // Before faces there is nothing to style, so do not ask GTK for the
        // platform's preference on every render of that state.
        if faces.is_empty() {
            return;
        }
        let dark = match faces.theme() {
            Theme::Dark => true,
            Theme::Light => false,
            Theme::System => platform_prefers_dark(),
        };
        // The decision is a value (`Faces::to_install`), so the cache rule is
        // tested without a display; this method only carries it out.
        let installed = self
            .installed
            .as_ref()
            .map(|(css, dark)| (css.as_str(), *dark));
        let Some((dark, css)) = faces.to_install(installed, dark) else {
            return;
        };
        // No display means no window is being drawn (a bar built on a display-less
        // thread fails earlier, in `gtk::init`), so there is nothing to style.
        let Some(display) = gtk::gdk::Display::default() else {
            return;
        };
        if let Some(old) = self.provider.take() {
            gtk::style_context_remove_provider_for_display(&display, &old);
        }
        let provider = gtk::CssProvider::new();
        provider.load_from_string(css);
        gtk::style_context_add_provider_for_display(
            &display,
            &provider,
            gtk::STYLE_PROVIDER_PRIORITY_APPLICATION,
        );
        self.provider = Some(provider);
        self.installed = Some((css.to_owned(), dark));
    }
}

/// Whether the platform's settings ask for dark chrome.
///
/// GTK exposes the preference as a setting, and a machine with no settings daemon
/// answers `false`, which is the light sheet: a chrome that guessed dark on a
/// settings-less machine would be dark for no reason.
fn platform_prefers_dark() -> bool {
    gtk::Settings::default().is_some_and(|settings| settings.is_gtk_application_prefer_dark_theme())
}

impl ChromeBackend for NativeChrome {
    fn name(&self) -> &'static str {
        NAME
    }

    fn capabilities(&self) -> ChromeCapabilities {
        capabilities()
    }

    fn render(&mut self, state: &ChromeState) -> Result<(), ChromeError> {
        // The whole state, and nothing but the state: the stylesheet the core
        // published (M3-06), then the strip, the mode line's spans and the echo
        // area.  There is no page content in reach (README.md, the modules).
        self.install_faces(state.faces());
        self.apply_layout(state.layout());
        self.show_tabs(state.tabs());
        self.show_prompt(state.prompt());
        self.show_which_key(state.which_key());
        self.show_mode_line(state.mode_line_spans());
        self.show_echo(state.echo());
        let layout = state.layout();
        self.apply_nav_buttons(&layout);
        self.show_window_title(state.window_title());
        Ok(())
    }

    fn present(&mut self) -> Result<(), ChromeError> {
        match &self.window {
            Some(window) => {
                window.queue_draw();
                if !self.presented {
                    // The first present is the one that puts the window on screen; later
                    // ones only ask for a redraw, so that a state change never raises a
                    // window the user has put behind another.
                    window.present();
                    self.presented = true;
                }
            }
            // A bar has no window to raise: its owner presented that once.  A
            // repaint queues the strip and the bottom bar; the which-key label is
            // an overlay child in a browser window and invalidates itself when its
            // text or visibility changes.
            None => {
                self.tabs.queue_draw();
                self.column.queue_draw();
            }
        }
        Ok(())
    }
}

/// The native backend's capability set: everything a GTK 4 text widget has.
///
/// All three are yeses, and they are the yeses the chrome state names as the native backend's
/// whole reason ("best IME/a11y"): GTK shapes text with Pango, receives input methods
/// through the platform's IM context, and exports every widget to the platform's
/// accessibility tree as a `GtkLabel` and not as a canvas.
#[must_use]
pub fn capabilities() -> ChromeCapabilities {
    ChromeCapabilities::declare(capability)
}

/// One native capability answer.
///
/// The `match` has no wildcard arm on purpose: a capability added to [`ChromeCapability`]
/// is a compile error here until this backend answers it.
#[must_use]
pub fn capability(capability: ChromeCapability) -> Support {
    match capability {
        // Every capability of a GTK 4 label, claimed because it is the widget doing it
        // and not this crate: the reason these can be yeses is that the chrome draws
        // text with the platform's own text widget.
        ChromeCapability::TextShaping | ChromeCapability::Ime | ChromeCapability::Accessibility => {
            Support::Yes
        }
    }
}

/// The margins that place a context menu at its frame anchor, kept inside
/// the page area.
///
/// ANCHOR is in the frame's points and the page area may centre or clip the
/// frame, so the placement adds [`crate::window::Placement`]'s origin.  When
/// the menu would run past the right or bottom edge, it moves left or up just
/// enough to stay inside with a small inset.  The natural menu size is passed
/// in so the arithmetic is pure and can be tested without GTK.
fn context_menu_margins(
    area_width: i32,
    area_height: i32,
    anchor: PromptAnchor,
    menu_width: i32,
    menu_height: i32,
) -> (i32, i32) {
    let (origin_x, origin_y) = crate::window::Placement::new(area_width, area_height).origin();
    let max_x = (area_width - menu_width - CONTEXT_MENU_INSET).max(CONTEXT_MENU_INSET);
    let max_y = (area_height - menu_height - CONTEXT_MENU_INSET).max(CONTEXT_MENU_INSET);
    let x = (origin_x.round() as i32)
        .saturating_add(anchor.x())
        .clamp(CONTEXT_MENU_INSET, max_x);
    let y = (origin_y.round() as i32)
        .saturating_add(anchor.y())
        .clamp(CONTEXT_MENU_INSET, max_y);
    (x, y)
}

#[cfg(test)]
mod tests {
    //! The row text, without a display: the active marker, the pin and the depth
    //! indentation are the only parts of the strip a person sees, and they are
    //! decided by the core's row.  The widget layout itself is checked where GTK
    //! and a display exist (`tests/native.rs`).

    use super::{
        context_menu_margins, context_menu_row_text, nav_in_echo, nav_in_strip, prompt_inset,
        prompt_row_text, prompt_title_text, tab_row_text, tab_rows_fill, which_key_text,
    };
    use crate::state::{
        NavButtonPlacement, Prompt, PromptAnchor, PromptRow, StripPosition, TabKind, TabLifecycle,
        TabRow, WhichKey, WhichKeyRow,
    };

    #[test]
    fn nav_placements_name_the_region_they_are_drawn_in() {
        for placement in [
            NavButtonPlacement::StripStart,
            NavButtonPlacement::StripEnd,
        ] {
            assert!(nav_in_strip(placement));
            assert!(!nav_in_echo(placement));
        }
        for placement in [
            NavButtonPlacement::EchoStart,
            NavButtonPlacement::EchoEnd,
        ] {
            assert!(nav_in_echo(placement));
            assert!(!nav_in_strip(placement));
        }
        for placement in [
            NavButtonPlacement::Off,
            NavButtonPlacement::ModeLineStart,
            NavButtonPlacement::ModeLineEnd,
        ] {
            assert!(!nav_in_strip(placement));
            assert!(!nav_in_echo(placement));
        }
    }

    #[test]
    fn only_a_vertical_strip_stretches_its_rows() {
        assert!(
            tab_rows_fill(StripPosition::Left),
            "a left strip's rows fill its column"
        );
        assert!(
            tab_rows_fill(StripPosition::Right),
            "and a right strip's do too"
        );
        assert!(
            !tab_rows_fill(StripPosition::Horizontal),
            "a horizontal strip's tabs keep their natural width"
        );
        assert!(
            !tab_rows_fill(StripPosition::Off),
            "no strip draws no stretched rows"
        );
    }

    #[test]
    fn the_prompt_inset_is_only_for_the_prompt_over_the_page() {
        assert_eq!(prompt_inset(true), 12, "a bottom prompt floats as a card");
        assert_eq!(
            prompt_inset(false),
            0,
            "a prompt in a standalone bar keeps its margins clear"
        );
    }

    #[test]
    fn a_menu_opens_at_its_anchor_and_clamps_inside_the_page_area() {
        assert_eq!(
            context_menu_margins(1280, 1034, PromptAnchor::new(430, 287), 427, 244),
            (430, 404),
            "an interior click opens at the pointer, after the frame's vertical placement"
        );
        assert_eq!(
            context_menu_margins(1280, 1034, PromptAnchor::new(1200, 900), 427, 244),
            (845, 782),
            "a menu at the right or bottom edge moves left or up just enough"
        );
        assert_eq!(
            context_menu_margins(400, 300, PromptAnchor::new(390, 290), 500, 500),
            (8, 8),
            "a menu larger than the page area stays at the inset instead of panicking"
        );
        assert_eq!(
            context_menu_margins(1280, 1034, PromptAnchor::new(i32::MAX, -200), 427, 244),
            (845, 8),
            "an extreme anchor saturates and clamps instead of overflowing"
        );
    }

    #[test]
    fn the_active_row_starts_with_a_star() {
        let row = TabRow::new(7, "Example", true, false, 0);
        assert_eq!(tab_row_text(&row), "* Example");
    }

    #[test]
    fn a_pinned_inactive_row_keeps_its_pin_and_indentation() {
        let row = TabRow::new(3, "Docs", false, true, 2);
        assert_eq!(tab_row_text(&row), "    [p]   Docs");
    }

    #[test]
    fn an_ordinary_row_leaves_room_for_the_active_marker() {
        let row = TabRow::new(1, "Home", false, false, 0);
        assert_eq!(tab_row_text(&row), "  Home");
    }

    #[test]
    fn a_parent_row_draws_its_collapse_marker() {
        let open = TabRow::new(1, "Parent", false, false, 0).with_collapse(false, true);
        assert_eq!(tab_row_text(&open), "▾   Parent");
        let closed = open.with_collapse(true, true);
        assert_eq!(tab_row_text(&closed), "▸   Parent");
        let child = TabRow::new(2, "Child", false, false, 1).with_group(3, "Work", "blue");
        assert_eq!(child.group_id(), Some(3));
        assert_eq!(child.group_name(), "Work");
        assert_eq!(child.color(), "blue");
        assert_eq!(tab_row_text(&child), "    Child");
    }

    #[test]
    fn a_group_row_draws_its_kind_and_markers() {
        let group = TabRow::group(3, "Work", 0, true, true, "blue");
        assert_eq!(group.kind(), TabKind::Group);
        assert_eq!(group.group_id(), Some(3));
        assert_eq!(group.color(), "blue");
        assert_eq!(tab_row_text(&group), "▸ [group] Work");
    }

    #[test]
    fn prompt_rows_mark_the_selection_and_multi_selection_in_text() {
        let row = PromptRow::new("1", "Codeberg").with_detail("a forge");
        assert_eq!(prompt_row_text(&row, true), ">     Codeberg — a forge");
        assert_eq!(
            prompt_row_text(&row.clone().with_marked(true), false),
            "  [x] Codeberg — a forge"
        );
    }

    #[test]
    fn a_context_menu_row_has_no_selection_column() {
        let row = PromptRow::new("1", "Reload").with_detail("load this page again");
        assert_eq!(context_menu_row_text(&row), "Reload — load this page again");
        assert_eq!(context_menu_row_text(&PromptRow::new("2", "Back")), "Back");
    }

    #[test]
    fn a_prompt_row_keeps_its_annotation_out_of_the_title_text() {
        let row = PromptRow::new("1", "Open URL")
            .with_annotation("C-x C-f")
            .with_detail("a command");
        assert_eq!(prompt_row_text(&row, false), "      Open URL — a command");
        assert_eq!(row.annotation(), "C-x C-f");
    }

    #[test]
    fn the_prompt_title_shows_the_selected_position_over_the_total() {
        let rows = vec![
            PromptRow::new("1", "One"),
            PromptRow::new("2", "Two"),
            PromptRow::new("3", "Three"),
        ];
        let prompt = Prompt::new("Open URL", "x", 2, rows).with_total(17);
        assert_eq!(prompt_title_text(&prompt), "Open URL — 3/17");

        // A scrolled window: the count names the selected row's place in the
        // whole list, not its place in the ten rows the window holds.
        let scrolled = Prompt::new("Open URL", "x", 1, vec![PromptRow::new("11", "Eleven")])
            .with_total(57)
            .with_offset(10);
        assert_eq!(prompt_title_text(&scrolled), "Open URL — 12/57");
    }

    #[test]
    fn an_older_prompt_without_a_total_keeps_its_plain_title() {
        let prompt = Prompt::new("Open URL", "", 0, vec![]);
        assert_eq!(prompt_title_text(&prompt), "Open URL");
    }

    #[test]
    fn which_key_rows_mark_a_group_and_draw_the_prefix_once() {
        let panel = WhichKey::new(
            "C-x",
            vec![
                WhichKeyRow::new("C-f", "open", false),
                WhichKeyRow::new("t", "", true),
            ],
        );
        assert_eq!(which_key_text(&panel), "C-x\n  C-f  open\n  t  + more");
    }

    #[test]
    fn a_long_which_key_list_is_capped_and_says_how_many_it_left_out() {
        let rows = (0..20)
            .map(|index| WhichKeyRow::new(format!("k{index}"), format!("command-{index}"), false))
            .collect();
        let panel = WhichKey::new("C-x", rows);
        let text = which_key_text(&panel);
        assert_eq!(
            text.lines().count(),
            14,
            "the prefix, 12 rows and the footer"
        );
        assert!(
            text.contains("  k11  command-11"),
            "the last drawn row is k11"
        );
        assert!(
            !text.contains("command-12"),
            "a row past the cap is not drawn"
        );
        assert!(
            text.ends_with("  … 8 more"),
            "the footer counts the rest: {text}"
        );

        let capped = WhichKey::new(
            "C-x",
            (0..5)
                .map(|index| WhichKeyRow::new(format!("k{index}"), format!("c{index}"), false))
                .collect(),
        )
        .with_limits(60, 2, 4);
        let capped_text = which_key_text(&capped);
        assert_eq!(
            capped_text.lines().count(),
            4,
            "the core's row cap, the prefix and the footer"
        );
        assert!(capped_text.ends_with("  … 3 more"));
    }

    #[test]
    fn unloaded_and_crashed_rows_say_so_without_a_stylesheet() {
        let unloaded = TabRow::with_lifecycle(2, "Kept", false, false, 1, TabLifecycle::Unloaded);
        let crashed = TabRow::with_lifecycle(3, "Dead", false, false, 0, TabLifecycle::Crashed);
        assert_eq!(tab_row_text(&unloaded), "  [unloaded]   Kept");
        assert_eq!(tab_row_text(&crashed), "[crashed]   Dead");
    }
}
