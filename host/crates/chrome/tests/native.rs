// anansi-chrome -- the native backend, in a process of its own.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M0-08's native backend claim, proved without a display: GTK cannot initialise here, and
//! that is reported as a named error rather than a panic.  The GTK backend still has to
//! *compile* and be *reachable*, which is what importing and calling it proves.
//!
//! This is a binary with its own `main` rather than tests under libtest, for the reason
//! `platform-linux`'s path test owns its process: GTK may only be initialised on the
//! process's main thread, and libtest runs each test on a thread it spawns.  A test in a
//! spawned thread would either fail for the wrong reason or panic inside the toolkit,
//! which is the one outcome this test exists to rule out.
//!
//! The test is guarded so that it passes on a machine *with* a display: there the
//! constructor succeeds and the missing-display path is simply not exercised, which the
//! run says out loud instead of pretending.  What cannot be verified anywhere in this
//! environment is drawing itself -- a window needs a display and an event loop -- and the
//! milestone's evidence for drawing is the repaint counter in `tests/repaint.rs`.
//!
//! Run it with `cargo test -p anansi-chrome --test native --locked -- --nocapture` (or
//! `cargo run`-style through the harness) to read the sentences it prints.

use std::env;
use std::process::{Command, ExitCode, Stdio};
use std::sync::{Arc, Mutex};
use std::thread::sleep;
use std::time::{Duration, Instant};

use anansi_chrome::{
    ChromeBackend, ChromeCapabilities, ChromeCapability, ChromeError, ChromeState, NativeChrome,
    Prompt, PromptRow, TabRow, TabStrip, native,
};
use anansi_view::{LoadState, Support};

use gtk::glib::translate::{IntoGlib, ToGlibPtr};
use gtk::prelude::*;
use gtk4 as gtk;

/// One widget's accessible handle, for GTK's test helpers (M7-03).
fn accessible(widget: &gtk::Widget) -> *mut gtk::ffi::GtkAccessible {
    let accessible: &gtk::Accessible = widget.upcast_ref();
    accessible.to_glib_none().0
}

fn has_role(widget: &gtk::Widget, role: gtk::AccessibleRole) -> bool {
    // SAFETY: the widget is alive for the call and its accessible pointer is
    // owned by the widget; GTK's test helper only reads it.
    unsafe { gtk::ffi::gtk_test_accessible_has_role(accessible(widget), role.into_glib()) != 0 }
}

/// Whether `state` is set to `value` on `widget`, using GTK's value check.
///
/// `has_state` answers only whether the state is present; a boolean state's value
/// needs the check helper, whose `...` argument is the `gboolean`/enum value.  An
/// index or a gboolean are both 32-bit here, so the call is the same either way.
fn state_is(widget: &gtk::Widget, state: gtk::ffi::GtkAccessibleState, value: i32) -> bool {
    // SAFETY: as above; the returned message is owned by GTK and freed here.
    unsafe {
        let message = gtk::ffi::gtk_test_accessible_check_state(accessible(widget), state, value);
        if message.is_null() {
            true
        } else {
            gtk::glib::ffi::g_free(message.cast());
            false
        }
    }
}

fn has_property(widget: &gtk::Widget, property: gtk::ffi::GtkAccessibleProperty) -> bool {
    // SAFETY: as above.
    unsafe { gtk::ffi::gtk_test_accessible_has_property(accessible(widget), property) != 0 }
}

/// The accessible label of `widget`, read through GTK's own test helper.
///
/// `gtk_test_accessible_check_property` compares a property with a value and
/// answers the difference or null, so the label is checked by naming what it has
/// to be.  The variadic call is declared here because gtk-rs wraps the boolean
/// helpers and not this one.
fn has_property_value(widget: &gtk::Widget, value: &str) -> bool {
    unsafe extern "C" {
        fn gtk_test_accessible_check_property(
            accessible: *mut gtk::ffi::GtkAccessible,
            property: gtk::ffi::GtkAccessibleProperty,
            ...
        ) -> *mut std::ffi::c_char;
    }
    let Some(text) = std::ffi::CString::new(value).ok() else {
        return false;
    };
    // SAFETY: the widget is alive for the call, its accessible pointer is owned by
    // it, the property is a string one, and the returned message is freed here.
    unsafe {
        let message = gtk_test_accessible_check_property(
            accessible(widget),
            gtk::ffi::GTK_ACCESSIBLE_PROPERTY_LABEL,
            text.as_ptr(),
        );
        if message.is_null() {
            true
        } else {
            gtk::glib::ffi::g_free(message.cast());
            false
        }
    }
}

/// What a close button's accessible label says, for a failure message.
fn accessible_label(widget: &gtk::Widget) -> String {
    widget
        .downcast_ref::<gtk::Label>()
        .map(|label| label.text().to_string())
        .unwrap_or_default()
}

fn has_relation(widget: &gtk::Widget, relation: gtk::ffi::GtkAccessibleRelation) -> bool {
    // SAFETY: as above.
    unsafe { gtk::ffi::gtk_test_accessible_has_relation(accessible(widget), relation) != 0 }
}

/// Every widget at or below `root`, the root included.
fn widgets_under(root: &gtk::Widget) -> Vec<gtk::Widget> {
    let mut found = Vec::new();
    let mut stack = vec![root.clone()];
    while let Some(widget) = stack.pop() {
        found.push(widget.clone());
        let mut child = widget.first_child();
        while let Some(current) = child {
            stack.push(current.clone());
            child = current.next_sibling();
        }
    }
    found
}

/// The label text of a widget, for telling the tabs apart by what they draw.
fn label_text(widget: &gtk::Widget) -> String {
    widget
        .downcast_ref::<gtk::Label>()
        .map(|label| label.text().to_string())
        .unwrap_or_default()
}

/// Assert the accessible tree M7-03 asks for: a tab list whose tabs report
/// selected and expanded state, a status mode line, an alert echo, and a prompt
/// whose rows are list items with a selected one.
fn check_accessibility(chrome: &NativeChrome) -> Option<String> {
    let window = chrome.window()?;
    let widgets = widgets_under(window.upcast_ref::<gtk::Widget>());

    // The tab strip: a tab list with a name, two tabs, the active one selected
    // and the parent one expanded, each with a label and a position.
    let tab_lists: Vec<&gtk::Widget> = widgets
        .iter()
        .filter(|widget| has_role(widget, gtk::AccessibleRole::TabList))
        .collect();
    if tab_lists.len() != 1 {
        return Some(format!("expected one tab list, found {}", tab_lists.len()));
    }
    if !has_property(tab_lists[0], gtk::ffi::GTK_ACCESSIBLE_PROPERTY_LABEL) {
        return Some("the tab list must carry an accessible label".to_owned());
    }
    let tabs: Vec<&gtk::Widget> = widgets
        .iter()
        .filter(|widget| has_role(widget, gtk::AccessibleRole::Tab))
        .collect();
    if tabs.len() != 2 {
        return Some(format!("expected two tabs, found {}", tabs.len()));
    }
    let selected: Vec<&gtk::Widget> = tabs
        .iter()
        .copied()
        .filter(|widget| state_is(widget, gtk::ffi::GTK_ACCESSIBLE_STATE_SELECTED, 1))
        .collect();
    if selected.len() != 1 {
        return Some(format!(
            "exactly one tab must be selected, found {}",
            selected.len()
        ));
    }
    if !label_text(selected[0]).contains("Docs") {
        return Some(format!(
            "the selected tab is {:?}, not the active Docs tab",
            label_text(selected[0])
        ));
    }
    let expanded: Vec<&gtk::Widget> = tabs
        .iter()
        .copied()
        .filter(|widget| state_is(widget, gtk::ffi::GTK_ACCESSIBLE_STATE_EXPANDED, 1))
        .collect();
    if expanded.len() != 1 || !label_text(expanded[0]).contains("Docs") {
        return Some(format!(
            "the tab with a child must be the only expanded one, found {}",
            expanded.len()
        ));
    }
    if !tabs
        .iter()
        .all(|widget| has_property(widget, gtk::ffi::GTK_ACCESSIBLE_PROPERTY_LABEL))
    {
        return Some("every tab must carry its title as its accessible label".to_owned());
    }
    if !tabs.iter().all(|widget| {
        has_relation(widget, gtk::ffi::GTK_ACCESSIBLE_RELATION_POS_IN_SET)
            && has_relation(widget, gtk::ffi::GTK_ACCESSIBLE_RELATION_SET_SIZE)
    }) {
        return Some("every tab must carry its position and the strip's size".to_owned());
    }

    // The close mark on each tab: a button with a name, one per tab, so a reader
    // can close a tab without knowing the middle click.  The accessible name is the
    // sentence a reader hears, and the glyph it draws is `×`, so the name is what
    // this checks: GTK's own helper compares a property value and hands back the
    // difference, which is the same shape the state check above uses.
    let buttons: Vec<&gtk::Widget> = widgets
        .iter()
        .filter(|widget| has_role(widget, gtk::AccessibleRole::Button))
        .collect();
    let close_buttons: Vec<&gtk::Widget> = buttons
        .iter()
        .copied()
        .filter(|button| label_text(button).starts_with('\u{00D7}'))
        .collect();
    if close_buttons.len() != tabs.len() {
        return Some(format!(
            "expected one close button per tab ({}), found {}",
            tabs.len(),
            close_buttons.len()
        ));
    }
    for button in &close_buttons {
        let named = ["Close Docs", "Close Sub"]
            .iter()
            .any(|name| has_property_value(button, name));
        if !named {
            return Some(format!(
                "a tab's close button is not named after the tab it closes: {:?}",
                accessible_label(button)
            ));
        }
    }
    // The new-tab button at the end of the strip: a `+` a pointer can click,
    // named for a reader separately from the close marks.
    let new_tab_buttons: Vec<&gtk::Widget> = buttons
        .iter()
        .copied()
        .filter(|button| has_property_value(button, "New tab"))
        .collect();
    if new_tab_buttons.len() != 1 || label_text(new_tab_buttons[0]) != "+" {
        return Some(format!(
            "expected one new-tab button named New tab drawing +, found {} ({:?})",
            new_tab_buttons.len(),
            new_tab_buttons.first().map(|button| label_text(button))
        ));
    }

    // The mode line: a status region with an accessible label.
    let statuses: Vec<&gtk::Widget> = widgets
        .iter()
        .filter(|widget| has_role(widget, gtk::AccessibleRole::Status))
        .collect();
    if !statuses
        .iter()
        .any(|widget| has_property(widget, gtk::ffi::GTK_ACCESSIBLE_PROPERTY_LABEL))
    {
        return Some("the mode line must be a status region with a label".to_owned());
    }

    // The echo area: the error drawn in this state is an alert with a label.
    let alerts: Vec<&gtk::Widget> = widgets
        .iter()
        .filter(|widget| has_role(widget, gtk::AccessibleRole::Alert))
        .collect();
    if alerts.is_empty()
        || !alerts
            .iter()
            .any(|widget| has_property(widget, gtk::ffi::GTK_ACCESSIBLE_PROPERTY_LABEL))
    {
        return Some("an echoed error must be an alert with an accessible label".to_owned());
    }

    // The prompt: a named group holding a list whose rows are list items, one of
    // them selected, each with a label and a position.
    let lists: Vec<&gtk::Widget> = widgets
        .iter()
        .filter(|widget| has_role(widget, gtk::AccessibleRole::List))
        .collect();
    if lists.len() != 1 || !has_property(lists[0], gtk::ffi::GTK_ACCESSIBLE_PROPERTY_LABEL) {
        return Some("the prompt rows must be one named list".to_owned());
    }
    let items: Vec<&gtk::Widget> = widgets
        .iter()
        .filter(|widget| has_role(widget, gtk::AccessibleRole::ListItem))
        .collect();
    if items.len() != 2 {
        return Some(format!("expected two prompt rows, found {}", items.len()));
    }
    let selected_items = items
        .iter()
        .filter(|widget| state_is(widget, gtk::ffi::GTK_ACCESSIBLE_STATE_SELECTED, 1))
        .count();
    if selected_items != 1 {
        return Some(format!(
            "exactly one prompt row must be selected, found {selected_items}"
        ));
    }
    if !items.iter().all(|widget| {
        has_property(widget, gtk::ffi::GTK_ACCESSIBLE_PROPERTY_LABEL)
            && has_relation(widget, gtk::ffi::GTK_ACCESSIBLE_RELATION_POS_IN_SET)
    }) {
        return Some("every prompt row must carry its title and position".to_owned());
    }
    println!("the accessible tree names the tab strip, mode line, echo and prompt");
    None
}

/// The result of the screen-reader run over the accessibility bus (M7-03).
///
/// A session with no D-Bus session bus or no accessibility bus service is a
/// *named skip*: the smoke test did not run and says so.  A bus that exists and
/// cannot reach the chrome is a failure.
enum ScreenReader {
    Passed(String),
    Skipped(String),
    Failed(String),
}

/// One node on the accessibility bus: the connection that serves it and its path.
#[derive(Clone, Debug)]
struct BusNode {
    bus_name: String,
    path: String,
}

/// What one node on the bus says about itself, as a screen reader reads it.
#[derive(Clone, Debug)]
struct BusNodeFacts {
    role: String,
    name: String,
    states: (u32, u32),
}

/// The AT-SPI state and role names this check reads.
mod atspi {
    /// `ATSPI_STATE_EXPANDED` and `ATSPI_STATE_SELECTED` in the AT-SPI state list.
    pub const EXPANDED: u32 = 10;
    pub const SELECTED: u32 = 23;
    /// The interface every node on the bus answers.
    pub const ACCESSIBLE: &str = "org.a11y.atspi.Accessible";
    /// The standard properties interface, which holds a node's name.
    pub const PROPERTIES: &str = "org.freedesktop.DBus.Properties";
    /// The accessibility bus's registry, which lists the applications.
    pub const REGISTRY: &str = "org.a11y.atspi.Registry";
    pub const REGISTRY_ROOT: &str = "/org/a11y/atspi/accessible/root";
    /// The session bus's own name, which answers a connection's process id.
    pub const DBUS: &str = "org.freedesktop.DBus";
    pub const DBUS_PATH: &str = "/org/freedesktop/DBus";
    /// How long one D-Bus call may take.
    pub const TIMEOUT_MS: i32 = 3_000;
    /// How many nodes the walk may describe and how deep it may go.
    pub const MAX_NODES: usize = 400;
    pub const MAX_DEPTH: usize = 16;
}

/// Call `interface.method` on `node` and return a reply that must answer `reply`.
fn bus_call(
    bus: &gtk::gio::DBusConnection,
    interface: &str,
    node: &BusNode,
    method: &str,
    parameters: Option<&gtk::glib::Variant>,
    reply: &str,
) -> Result<gtk::glib::Variant, String> {
    use gtk::gio;
    let reply_type = gtk::glib::VariantTy::new(reply)
        .map_err(|error| format!("{reply} is not a D-Bus type: {error}"))?;
    bus.call_sync(
        Some(&node.bus_name),
        &node.path,
        interface,
        method,
        parameters,
        Some(reply_type),
        gio::DBusCallFlags::NONE,
        atspi::TIMEOUT_MS,
        gio::Cancellable::NONE,
    )
    .map_err(|error| format!("{method} on {} failed: {error}", node.path))
}

/// One node's children, each with the connection that serves it.
fn bus_children(bus: &gtk::gio::DBusConnection, node: &BusNode) -> Vec<BusNode> {
    bus_call(bus, atspi::ACCESSIBLE, node, "GetChildren", None, "(a(so))")
        .ok()
        .and_then(|answer| answer.get::<(Vec<(String, String)>,)>())
        .map(|(references,)| {
            references
                .into_iter()
                .map(|(bus_name, path)| BusNode { bus_name, path })
                .collect()
        })
        .unwrap_or_default()
}

/// One node's role name, as the toolkit spells it.
fn bus_role(bus: &gtk::gio::DBusConnection, node: &BusNode) -> String {
    for method in ["GetRoleName", "GetLocalizedRoleName"] {
        let Ok(answer) = bus_call(bus, atspi::ACCESSIBLE, node, method, None, "(s)") else {
            continue;
        };
        if let Some((role,)) = answer.get::<(String,)>()
            && !role.is_empty()
        {
            return role;
        }
    }
    "unknown".to_owned()
}

/// One node's accessible name: the text a screen reader announces.
fn bus_name(bus: &gtk::gio::DBusConnection, node: &BusNode) -> String {
    use gtk::glib::prelude::ToVariant;
    let Ok(answer) = bus_call(
        bus,
        atspi::PROPERTIES,
        node,
        "Get",
        Some(&(atspi::ACCESSIBLE, "Name").to_variant()),
        "(v)",
    ) else {
        return String::new();
    };
    answer
        .get::<(gtk::glib::Variant,)>()
        .and_then(|(value,)| value.get::<String>())
        .unwrap_or_default()
}

/// One node's AT-SPI state bits, as two 32-bit words.
fn bus_states(bus: &gtk::gio::DBusConnection, node: &BusNode) -> (u32, u32) {
    let Ok(answer) = bus_call(bus, atspi::ACCESSIBLE, node, "GetState", None, "(au)") else {
        return (0, 0);
    };
    answer
        .get::<(Vec<u32>,)>()
        .map(|(bits,)| {
            (
                bits.first().copied().unwrap_or(0),
                bits.get(1).copied().unwrap_or(0),
            )
        })
        .unwrap_or((0, 0))
}

/// Whether `states` has the AT-SPI state bit `number` set.
fn has_state(states: (u32, u32), number: u32) -> bool {
    if number < 32 {
        states.0 & (1 << number) != 0
    } else {
        states.1 & (1 << (number - 32)) != 0
    }
}

/// Walk the accessibility bus from the registry to the chrome's nodes, the way an
/// assistive technology does, and assert what a screen reader would read (M7-03).
///
/// Returns the named skip when this session has no session bus or no
/// accessibility bus service at all, which is a runner without an accessibility
/// stack and not a failure of the chrome.
fn walk_screen_reader() -> ScreenReader {
    use gtk::gio;
    use gtk::glib::prelude::ToVariant;
    let session = match gio::bus_get_sync(gio::BusType::Session, gio::Cancellable::NONE) {
        Ok(session) => session,
        Err(error) => {
            return ScreenReader::Skipped(format!(
                "this session has no D-Bus session bus, so the screen-reader run cannot reach \
                 the accessibility bus: {error}"
            ));
        }
    };
    // org.a11y.Bus answers the accessibility bus's address; only a missing
    // service is a skip, so a broken bus is not mistaken for an absent one.
    let reply_type = gtk::glib::VariantTy::new("(s)").expect("(s) is a D-Bus type");
    let address = match session.call_sync(
        Some("org.a11y.Bus"),
        "/org/a11y/bus",
        "org.a11y.Bus",
        "GetAddress",
        None,
        Some(reply_type),
        gio::DBusCallFlags::NONE,
        atspi::TIMEOUT_MS,
        gio::Cancellable::NONE,
    ) {
        Ok(reply) => match reply.get::<(String,)>() {
            Some((address,)) => address.trim().to_owned(),
            None => {
                return ScreenReader::Failed(
                    "org.a11y.Bus.GetAddress did not answer an address".to_owned(),
                );
            }
        },
        Err(error) => {
            let remote = gio::DBusError::remote_error(&error);
            let missing_service = remote.as_ref().is_some_and(|name| {
                let name = name.as_str();
                name == "org.freedesktop.DBus.Error.ServiceUnknown"
                    || name == "org.freedesktop.DBus.Error.NameHasNoOwner"
                    || name.starts_with("org.freedesktop.DBus.Error.Spawn.")
            });
            if missing_service {
                return ScreenReader::Skipped(format!(
                    "this session has no accessibility bus service (org.a11y.Bus), so no \
                     screen reader could reach the chrome: {error}"
                ));
            }
            return ScreenReader::Failed(format!(
                "org.a11y.Bus.GetAddress on /org/a11y/bus failed: {error}"
            ));
        }
    };
    let bus = match gio::DBusConnection::for_address_sync(
        &address,
        gio::DBusConnectionFlags::AUTHENTICATION_CLIENT
            | gio::DBusConnectionFlags::MESSAGE_BUS_CONNECTION,
        None,
        gio::Cancellable::NONE,
    ) {
        Ok(bus) => bus,
        Err(error) => {
            return ScreenReader::Skipped(format!(
                "the advertised accessibility bus at {address} could not be reached, so no \
                 screen reader could read the chrome: {error}"
            ));
        }
    };

    // The registry's children are the applications; the one whose connection
    // belongs to this process is the chrome the screen reader would read.
    let registry = BusNode {
        bus_name: atspi::REGISTRY.to_owned(),
        path: atspi::REGISTRY_ROOT.to_owned(),
    };
    let pid = std::process::id();
    // The registry lists applications as the bridge registers them; a fresh process
    // can still be registering when the walk starts, so ask for a little while.
    let lookup_deadline = Instant::now() + Duration::from_secs(5);
    let mut application = None;
    while application.is_none() && Instant::now() < lookup_deadline {
        let registry_children = bus_children(&bus, &registry);
        for node in registry_children {
            let owner = bus_call(
                &bus,
                atspi::DBUS,
                &BusNode {
                    bus_name: atspi::DBUS.to_owned(),
                    path: atspi::DBUS_PATH.to_owned(),
                },
                "GetConnectionUnixProcessID",
                Some(&(node.bus_name.as_str(),).to_variant()),
                "(u)",
            )
            .ok()
            .and_then(|answer| answer.get::<(u32,)>().map(|(owner,)| owner));
            if owner == Some(pid) {
                application = Some(node);
                break;
            }
        }
        if application.is_none() {
            sleep(Duration::from_millis(50));
        }
    }
    let Some(application) = application else {
        return ScreenReader::Failed(format!(
            "this process (pid {pid}) has no application on the accessibility bus: the GTK \
             accessibility bridge is not registered"
        ));
    };

    // Walk the application's tree, breadth first, and keep each node's facts.
    let mut facts: Vec<BusNodeFacts> = Vec::new();
    let mut queue = vec![(application, 0usize)];
    while let Some((node, depth)) = queue.pop() {
        if facts.len() >= atspi::MAX_NODES || depth > atspi::MAX_DEPTH {
            break;
        }
        facts.push(BusNodeFacts {
            role: bus_role(&bus, &node),
            name: bus_name(&bus, &node),
            states: bus_states(&bus, &node),
        });
        if depth < atspi::MAX_DEPTH {
            for child in bus_children(&bus, &node) {
                queue.push((child, depth + 1));
            }
        }
    }
    let find = |role: &str, wanted: Option<&str>| -> Option<&BusNodeFacts> {
        facts.iter().find(|fact| {
            fact.role == role
                && wanted.is_none_or(|wanted| fact.name == wanted || fact.name.contains(wanted))
        })
    };

    // The tab strip is a tab list named Tabs, with the two tabs selected and
    // expanded as the state says.
    if find("tab list", Some("Tabs")).is_none() {
        let roles: Vec<&str> = facts.iter().map(|fact| fact.role.as_str()).collect();
        return ScreenReader::Failed(format!(
            "no screen reader node is the tab strip (a tab list named Tabs); roles \
             reached: {roles:?}"
        ));
    }
    let tabs: Vec<&BusNodeFacts> = facts.iter().filter(|fact| fact.role == "tab").collect();
    if tabs.len() != 2 {
        return ScreenReader::Failed(format!(
            "expected two tabs on the accessibility bus, found {}",
            tabs.len()
        ));
    }
    let selected: Vec<&BusNodeFacts> = tabs
        .iter()
        .copied()
        .filter(|fact| has_state(fact.states, atspi::SELECTED))
        .collect();
    if selected.len() != 1 || !selected[0].name.contains("Docs") {
        return ScreenReader::Failed(format!(
            "exactly the Docs tab must be Selected on the bus, found {:?}",
            selected.iter().map(|fact| &fact.name).collect::<Vec<_>>()
        ));
    }
    let expanded: Vec<&BusNodeFacts> = tabs
        .iter()
        .copied()
        .filter(|fact| has_state(fact.states, atspi::EXPANDED))
        .collect();
    if expanded.len() != 1 || !expanded[0].name.contains("Docs") {
        return ScreenReader::Failed(format!(
            "the tab with a child must be Expanded on the bus, found {:?}",
            expanded.iter().map(|fact| &fact.name).collect::<Vec<_>>()
        ));
    }

    // The mode line, the echoed error and the prompt rows.
    if find("status", None).is_none() {
        let roles: Vec<&str> = facts.iter().map(|fact| fact.role.as_str()).collect();
        return ScreenReader::Failed(format!(
            "no screen reader node is a status (the mode line); roles reached: {roles:?}"
        ));
    }
    if find("alert", Some("an echoed error")).is_none() {
        return ScreenReader::Failed(
            "no screen reader node is the alert carrying the echoed error".to_owned(),
        );
    }
    if find("list", Some("Prompt rows")).is_none() {
        let roles: Vec<&str> = facts.iter().map(|fact| fact.role.as_str()).collect();
        return ScreenReader::Failed(format!(
            "no screen reader node is the named prompt list; roles reached: {roles:?}"
        ));
    }
    let items: Vec<&BusNodeFacts> = facts
        .iter()
        .filter(|fact| fact.role == "list item")
        .collect();
    if items.len() != 2 {
        return ScreenReader::Failed(format!(
            "expected two prompt rows on the accessibility bus, found {}",
            items.len()
        ));
    }
    let selected_items = items
        .iter()
        .filter(|fact| has_state(fact.states, atspi::SELECTED))
        .count();
    if selected_items != 1 {
        return ScreenReader::Failed(format!(
            "exactly one prompt row must be Selected on the bus, found {selected_items}"
        ));
    }
    ScreenReader::Passed(format!(
        "a screen reader read {} nodes from the accessibility bus: the tab strip, the mode \
         line, the echoed error and the prompt rows, with selected and expanded state",
        facts.len()
    ))
}

/// Run the screen-reader walk on a thread of its own while this thread pumps the
/// GLib main context, which is what answers the process's own accessibility
/// objects: a synchronous D-Bus call on the main thread would wait for a reply
/// only this thread could send.
fn check_screen_reader() -> ScreenReader {
    let context = gtk::glib::MainContext::default();
    // GTK registers its accessibility root from an idle callback on this thread,
    // and the root's D-Bus connection is serviced by this thread's main context:
    // pump it before the walk so the registration and its first objects are in
    // place, and keep pumping while the walk runs.
    let warmup = Instant::now() + Duration::from_millis(500);
    while Instant::now() < warmup {
        while context.iteration(false) {}
        sleep(Duration::from_millis(2));
    }
    let worker = std::thread::spawn(walk_screen_reader);
    let deadline = Instant::now() + Duration::from_secs(15);
    while !worker.is_finished() && Instant::now() < deadline {
        while context.iteration(false) {}
        sleep(Duration::from_millis(1));
    }
    if !worker.is_finished() {
        return ScreenReader::Failed(
            "the accessibility walk did not answer before the deadline".to_owned(),
        );
    }
    match worker.join() {
        Ok(outcome) => outcome,
        Err(_) => ScreenReader::Failed("the accessibility walk panicked".to_owned()),
    }
}

/// The outcome of the run: every claim held, a toolkit this machine cannot start, or
/// the sentence of the first claim that did not hold.
fn check() -> Ending {
    // The capability set needs no display, so it is asserted before anything asks GTK for
    // a window: a chrome that could not say what it can do would be a backend that lies
    // about itself on the machines that cannot run it.
    let capabilities: ChromeCapabilities = native::capabilities();
    for capability in ChromeCapability::ALL {
        if capabilities.support(capability) != Support::Yes {
            return Ending::Failed(format!(
                "the native backend must claim {capability}: a GTK 4 label does it, and the \
                 report is where a caller reads that"
            ));
        }
        if capabilities.missing(capability).is_some() {
            return Ending::Failed(format!("a yes for {capability} must carry no reason"));
        }
    }
    if capabilities.absent().count() != 0 {
        return Ending::Failed(format!(
            "the native backend claims nothing absent, got {}",
            capabilities
        ));
    }
    println!("native capabilities: {capabilities}");
    println!("native, in full:\n{}", capabilities.report());

    // Now the constructor.  Both outcomes are correct and neither is a panic; which one is
    // correct depends on whether this machine has a display.
    match NativeChrome::new() {
        Ok(mut chrome) => {
            println!(
                "GTK initialised on this machine (a display is present), so the \
                 missing-display path is not exercised by this run; the {} window exists",
                ChromeBackend::name(&chrome)
            );
            // Where a display exists, the drawing calls run for real: two states through
            // the GTK backend, so a panic in a label, a CSS class or a present would be a
            // failure here instead of a report that says "it compiles".  What is still not
            // asserted is the *picture*: that needs a screenshot and the golden-image test
            // of README.md, the testing and CI chapter's chrome row.
            for load in [LoadState::Started, LoadState::Finished] {
                let state = ChromeState::mode_line("https://example.org/", "Example", load)
                    .with_error("the native backend drew this");
                if let Err(error) = chrome.render(&state).and_then(|()| chrome.present()) {
                    return Ending::Failed(format!("the native backend must draw: {error}"));
                }
            }
            // The prompt area is a second kind of state, not another mode line:
            // render rows, a selected row and a preview, then hide the area again.
            let prompt = Prompt::new(
                "Open URL",
                "code",
                1,
                vec![
                    PromptRow::new("bookmark", "Codeberg").with_detail("a forge"),
                    PromptRow::new("history", "Docs").with_marked(true),
                ],
            )
            .with_preview("https://codeberg.org/");
            for state in [
                ChromeState::mode_line("https://example.org/", "Example", LoadState::Finished)
                    .with_prompt(Some(prompt)),
                ChromeState::mode_line("https://example.org/", "Example", LoadState::Finished),
            ] {
                if let Err(error) = chrome.render(&state).and_then(|()| chrome.present()) {
                    return Ending::Failed(format!("the native prompt area must draw: {error}"));
                }
            }
            println!("the native backend rendered and presented four states");

            // M7-03: the accessible tree.  One state draws a two-row tab strip (one
            // tab under the other, so one is expanded), a mode line, an error echo
            // and an open prompt with two rows.
            let strip = TabStrip::new(
                1,
                vec![
                    TabRow::new(1, "Docs", true, false, 0).with_collapse(false, true),
                    TabRow::new(2, "Sub", false, true, 1),
                ],
            );
            let prompt = Prompt::new(
                "Execute command",
                "do",
                1,
                vec![
                    PromptRow::new("r1", "reload")
                        .with_detail("load the page again")
                        .with_annotation("F5"),
                    PromptRow::new("r2", "quit").with_detail("leave the browser"),
                ],
            );
            let accessible_state =
                ChromeState::mode_line("https://example.org/docs", "Docs", LoadState::Finished)
                    .with_tabs(strip)
                    .with_prompt(Some(prompt))
                    .with_error("an echoed error");
            if let Err(error) = chrome
                .render(&accessible_state)
                .and_then(|()| chrome.present())
            {
                return Ending::Failed(format!("the accessible state must draw: {error}"));
            }
            if let Some(failure) = check_accessibility(&chrome) {
                return Ending::Failed(failure);
            }
            // M7-03: a screen reader run over the accessibility bus, the path a real
            // assistive technology takes.  A session with no session bus or no
            // accessibility bus prints the named skip and the run continues.
            match check_screen_reader() {
                ScreenReader::Passed(sentence) => println!("{sentence}"),
                ScreenReader::Skipped(sentence) => println!("skipped: {sentence}"),
                ScreenReader::Failed(sentence) => return Ending::Failed(sentence),
            }

            // A page's URL and title are arbitrary text: the Google search URL is
            // thousands of characters, and a mode line that let it size the window
            // made the page area wider than the GPU's largest texture, which GSK
            // reports as `gsk_gpu_upload_cairo_op: assertion failed: (image != NULL)`.
            // A long URL and a long tab title must not move the window's minimum
            // width past a window's worth of pixels.
            let long_url = format!("https://example.org/?q={}", "u".repeat(20_000));
            let long_title = "T".repeat(2_000);
            let wide =
                ChromeState::mode_line(&long_url, &long_title, LoadState::Finished).with_tabs(
                    TabStrip::new(1, vec![TabRow::new(1, long_title, true, false, 0)]),
                );
            if let Err(error) = chrome.render(&wide).and_then(|()| chrome.present()) {
                return Ending::Failed(format!("the long-URL state must draw: {error}"));
            }
            let Some(window) = chrome.window() else {
                return Ending::Failed("the native chrome has no window to measure".to_owned());
            };
            let (minimum, _natural, _, _) = window.measure(gtk::Orientation::Horizontal, -1);
            if minimum > 4096 {
                return Ending::Failed(format!(
                    "a long URL and title must not widen the window's minimum \
                     (measured {minimum} px); the page area would be allocated that \
                     wide and GSK could not upload it"
                ));
            }
            println!(
                "a 20,000-character URL and a 2,000-character tab title leave the \
                 window's minimum width at {minimum} px"
            );
            Ending::Ok
        }
        Err(error) => {
            let sentence = error.to_string();
            println!("the native backend could not be constructed: {sentence}");
            match &error {
                ChromeError::ToolkitUnavailable { reason } => {
                    if reason.is_empty() {
                        return Ending::Failed(
                            "the toolkit's reason is empty, so a caller cannot report why the \
                             chrome is missing"
                                .to_owned(),
                        );
                    }
                    if !sentence.contains("chrome toolkit could not be initialised") {
                        return Ending::Failed(format!(
                            "the error's sentence must name what failed, got {sentence:?}"
                        ));
                    }
                    if !sentence.contains(reason.as_str()) {
                        return Ending::Failed(format!(
                            "the error's sentence must carry the toolkit's own words \
                             ({reason:?}), got {sentence:?}"
                        ));
                    }
                    Ending::NoToolkit(reason.clone())
                }
                other => Ending::Failed(format!(
                    "a machine with no display must report a missing toolkit, got {other:?}"
                )),
            }
        }
    }
}

// The harness is off, so the binary owns its process and its exit status.
fn main() -> ExitCode {
    println!("== anansi-chrome: the native backend, where GTK may have no display ==");
    // Every role is set once, before a widget is realised: GTK refuses to change a
    // widget's accessible role afterwards and logs a Gtk-CRITICAL instead, so a
    // second render must not produce one.  The handler counts exactly that message
    // and the run fails if it saw one.
    let role_criticals: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
    let sink = Arc::clone(&role_criticals);
    let handler = gtk::glib::log_set_handler(
        Some("Gtk"),
        gtk::glib::LogLevels::LEVEL_CRITICAL | gtk::glib::LogLevels::LEVEL_WARNING,
        false,
        false,
        move |_domain, _level, message| {
            if message.contains("already has an accessible role")
                && let Ok(mut seen) = sink.lock()
            {
                seen.push(message.to_owned());
            }
        },
    );
    let ending = check();
    gtk::glib::log_remove_handler(Some("Gtk"), handler);
    let repeated_roles = role_criticals
        .lock()
        .map(|seen| seen.clone())
        .unwrap_or_default();
    if let Some(first) = repeated_roles.first() {
        eprintln!(
            "native backend: GTK was asked {} time(s) to set an accessible role twice, \
             which it refuses: {first}",
            repeated_roles.len()
        );
        return ExitCode::FAILURE;
    }
    match ending {
        Ending::Ok => {
            println!("native backend: ok");
            ExitCode::SUCCESS
        }
        // A machine with no display is not a failed check: it is a check the gate
        // could not run yet.  `xvfb-run` is how this tree gives a headless runner a
        // private display (the tab strip check already does), so the accessible
        // tree is asserted there rather than silently skipped.
        Ending::NoToolkit(reason) if env::var_os(XVFB_MARKER).is_none() => {
            if xvfb_run_is_available() {
                println!(
                    "the toolkit did not initialise on the named display ({reason}); \
                     retrying under `xvfb-run`"
                );
                under_xvfb()
            } else {
                println!(
                    "skipped: no usable display is available ({reason}) and `xvfb-run` is not \
                     on PATH, so the native accessible tree (M7-03) was not asserted"
                );
                ExitCode::SUCCESS
            }
        }
        Ending::NoToolkit(reason) => {
            eprintln!(
                "native backend: GTK could not initialise even on the private display: {reason}"
            );
            ExitCode::FAILURE
        }
        Ending::Failed(failure) => {
            eprintln!("native backend: {failure}");
            ExitCode::FAILURE
        }
    }
}

/// How the check ended: green, a toolkit this machine cannot start, or a claim that
/// did not hold.
enum Ending {
    Ok,
    NoToolkit(String),
    Failed(String),
}

/// Set in the child so a failed Xvfb attempt is a failure and not another retry.
const XVFB_MARKER: &str = "ANANSI_NATIVE_TEST_XVFB";

/// How long `xvfb-run` may take before the parent calls it wedged.
const XVFB_PATIENCE: Duration = Duration::from_secs(60);

/// Re-run this binary on a private Xvfb, so the accessible-tree assertions run on a
/// runner with no display of its own.
fn under_xvfb() -> ExitCode {
    let Ok(current) = env::current_exe() else {
        println!(
            "skipped: no display is available and this binary cannot find itself to re-run \
             under `xvfb-run`, so the native accessible tree (M7-03) was not asserted"
        );
        return ExitCode::SUCCESS;
    };
    // Xvfb is X11, so the child must not be lured back to a Wayland compositor that
    // happened to be named in the parent's environment.
    let mut child = match Command::new("xvfb-run")
        .args(["-a"])
        .arg(current)
        .env(XVFB_MARKER, "1")
        .env("GDK_BACKEND", "x11")
        .env_remove("WAYLAND_DISPLAY")
        .stdin(Stdio::null())
        .spawn()
    {
        Ok(child) => child,
        Err(error) => {
            println!(
                "skipped: no display is available and `xvfb-run` could not be started: {error}"
            );
            return ExitCode::SUCCESS;
        }
    };
    let deadline = Instant::now() + XVFB_PATIENCE;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return ExitCode::from(status.code().unwrap_or(1) as u8),
            Ok(None) if Instant::now() < deadline => sleep(Duration::from_millis(20)),
            Ok(None) => {
                let _ = child.kill();
                let _ = child.wait();
                eprintln!("native backend: xvfb-run did not finish within {XVFB_PATIENCE:?}");
                return ExitCode::FAILURE;
            }
            Err(error) => {
                let _ = child.kill();
                let _ = child.wait();
                eprintln!("native backend: xvfb-run could not be waited for: {error}");
                return ExitCode::FAILURE;
            }
        }
    }
}

/// Whether both halves of `xvfb-run` are runnable, not merely named on `PATH`.
fn xvfb_run_is_available() -> bool {
    let runner = Command::new("xvfb-run")
        .arg("--help")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|status| status.success());
    let server = Command::new("Xvfb")
        .arg("-help")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|status| status.success());
    runner && server
}
