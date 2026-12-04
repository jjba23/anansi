// navigisto-chrome -- the declarative chrome state and the backends that draw it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The native chrome backend: GTK 4 drawing the state (README.org, Sections 3.4 and 5.1;
//! task M0-08).
//!
//! Section 3.4 puts the native backend in one row -- *"GTK 4 in the host window (Linux,
//! M1) | best IME/a11y, works with no engine loaded"* -- and there are two reasons the
//! chrome is native at all when a page can be drawn by an engine: a browser window must
//! appear and be usable before any engine has loaded anything (Section 1.2), and the
//! platform's text stack is what gives a mode line real IME and accessibility without
//! this tree writing either.  This module is that backend, and it is the *only*
//! platform-facing code in this crate: everything above it deals in [`ChromeState`] and
//! in this trait, and no other module imports a toolkit.
//!
//! # What it draws
//!
//! A header-less window holding a vertical box: a horizontal row of labels for the mode
//! line (one label per [`Span`], styled by its [`SpanRole`]), and one label for the echo
//! area (styled by its [`EchoKind`]).  The labels are reused between renders, so a
//! repaint sets text instead of building widgets.
//!
//! It draws *only* the spans it is given.  There is no page content here (README.org,
//! Section 5.1: the chrome modules must never draw page content), no tab strip, no
//! prompt, no hint badge, and nothing in this module decides which tab, buffer or URL is
//! current: the state arrives complete and this backend's whole job is to show it.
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
//! applies to every service it does not have (README.org, Section 3.5: *"a missing
//! service is a runtime error with a reason"*).  A caller therefore has two outcomes to
//! handle and neither is a crash, and `tests/native.rs` asserts exactly that: it accepts
//! "constructed" on a machine with a display and the named error on one without.
//!
//! What could **not** be verified here is drawing itself: with no display there is no
//! frame, no shaping and no window to look at.  M0-08's screenshot-diff golden images
//! (README.org, Section 9's chrome row) need a display and arrive with the machine that
//! has one; the milestone's own evidence is the repaint counter, which needs no display
//! at all.
//!
//! # The one platform-facing module, and still no OS conditional
//!
//! Portability is structural (invariant 12) and `chrome-*` is not on the portability
//! lint's allow-list, so this module contains no `cfg` attribute of any kind.  It does not
//! need one: GTK 4 is the chrome on every tier that has it, and where a platform has no
//! GTK the chrome is the `page` backend (README.org, Sections 3.4, M10-03 and M11-03),
//! which is a different backend in a different crate -- not a branch in this one.

use gtk::prelude::*;
use gtk4 as gtk;

use navigisto_view::Support;

use crate::backend::{ChromeBackend, ChromeError};
use crate::capabilities::{ChromeCapabilities, ChromeCapability};
use crate::state::{ChromeState, Echo, EchoKind, Span, SpanRole};

/// The backend's name, as [`ChromeBackend::name`] and a report spell it.
pub const NAME: &str = "native";

/// The window's title, which is the chrome's own title rather than a page's.
///
/// M0 has one window and one buffer, so a constant is honest; naming the current page
/// here would be the chrome deciding what is current, which is the core's (invariant 4).
const WINDOW_TITLE: &str = "navigisto";

/// The CSS class a mode-line label carries for its role.
///
/// The class is a *style hook*, not a colour: the theme decides what `navigisto-url`
/// looks like, and this crate keeps no palette, so a stylesheet can restyle the chrome
/// without a rebuild.
const fn mode_class(role: SpanRole) -> &'static str {
    match role {
        SpanRole::Mode => "navigisto-mode",
        SpanRole::Url => "navigisto-url",
        SpanRole::Title => "navigisto-title",
        SpanRole::Load => "navigisto-load",
        SpanRole::Echo => "navigisto-echo",
    }
}

/// The CSS class an ordinary echoed message carries.
const ECHO_MESSAGE: &str = "navigisto-message";

/// The CSS class an echoed error carries.
const ECHO_ERROR: &str = "navigisto-error";

/// A chrome backend that draws with GTK 4.
///
/// [`NativeChrome::new`] builds a window that holds nothing but the bar; that is M0-08's
/// backend and the window `tests/native.rs` constructs.  [`NativeChrome::bar`] builds the
/// same bar without a window, which is what a browser window needs: a page area above the
/// mode line, one top-level window, and the chrome packed at its bottom (see
/// [`crate::window`]).  Nothing here is `Send`: GTK widgets belong to the thread that
/// initialised GTK, which is why the trait this implements has no `Send` bound on it
/// either.
pub struct NativeChrome {
    window: Option<gtk::Window>,
    column: gtk::Box,
    mode_line: gtk::Box,
    echo: gtk::Label,
    mode_labels: Vec<gtk::Label>,
    presented: bool,
}

impl NativeChrome {
    /// A window with a vertical box holding the mode-line labels and the echo label.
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
        // Header-less: the chrome draws no title bar of its own.  README.org, Section 3.4
        // makes the chrome a *row of state*, and a decoration of our own would be a second
        // drawing of the same window's identity.
        window.set_decorated(false);
        window.set_default_size(800, 56);
        window.set_child(Some(&chrome.column));
        chrome.window = Some(window);
        Ok(chrome)
    }

    /// The bar alone: the mode-line and echo widgets, with no window of their own.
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
        let mode_line = gtk::Box::new(gtk::Orientation::Horizontal, 12);
        let echo = gtk::Label::new(None);
        echo.set_xalign(0.0);
        // Nothing is echoed until a state says something is.
        echo.set_visible(false);

        column.append(&mode_line);
        column.append(&echo);

        Ok(Self {
            window: None,
            column,
            mode_line,
            echo,
            mode_labels: Vec::new(),
            presented: false,
        })
    }

    /// The box this backend draws into, for the window that holds it.
    ///
    /// It is what a browser window packs at the bottom of its column, under the page
    /// area.  The box is the bar -- mode line, then echo area -- and nothing else.
    pub(crate) fn column(&self) -> &gtk::Box {
        &self.column
    }

    /// The window this backend draws into, for a host that embeds or positions it.
    ///
    /// [`None`] for a bar built with [`NativeChrome::bar`]: that bar lives in whatever
    /// window its owner puts it in.
    #[must_use]
    pub fn window(&self) -> Option<&gtk::Window> {
        self.window.as_ref()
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
    }

    /// Show `echo` in the echo label: its text, and a style for its kind.
    fn show_echo(&mut self, echo: &Echo) {
        self.echo.set_text(&echo.text());
        self.echo.remove_css_class(ECHO_MESSAGE);
        self.echo.remove_css_class(ECHO_ERROR);
        match echo.kind() {
            EchoKind::None => self.echo.set_visible(false),
            EchoKind::Message => {
                self.echo.add_css_class(ECHO_MESSAGE);
                self.echo.set_visible(true);
            }
            EchoKind::Error => {
                self.echo.add_css_class(ECHO_ERROR);
                self.echo.set_visible(true);
            }
        }
    }
}

impl ChromeBackend for NativeChrome {
    fn name(&self) -> &'static str {
        NAME
    }

    fn capabilities(&self) -> ChromeCapabilities {
        capabilities()
    }

    fn render(&mut self, state: &ChromeState) -> Result<(), ChromeError> {
        // The whole state, and nothing but the state: the mode line's spans first, then
        // the echo area.  There is no page content in reach (README.org, Section 5.1).
        self.show_mode_line(state.mode_line_spans());
        self.show_echo(state.echo());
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
            // A bar has no window to raise: its owner presented that once, and a repaint
            // is a redraw of the bar and nothing more.
            None => self.column.queue_draw(),
        }
        Ok(())
    }
}

/// The native backend's capability set: everything a GTK 4 text widget has.
///
/// All three are yeses, and they are the yeses Section 3.4 names as the native backend's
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
