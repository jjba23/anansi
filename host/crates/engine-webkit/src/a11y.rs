// anansi-engine-webkit -- the page's accessibility tree, read from the AT-SPI bus.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The page's accessibility tree, read the way a screen reader reads it.
//!
//! WebKitGTK 6.0 has no public accessibility API: `webkitgtk-6.0`'s headers and
//! `libwebkitgtk-6.0.so` name nothing of the sort (ADR-067).  What WebKit does have is
//! `WebCore::AccessibilityAtspi`: each `WebKitWebView`'s page is published, for screen
//! readers, as `org.a11y.atspi.Accessible` objects on the session's accessibility bus,
//! served by the web content process's own bus name.  That tree *is* the engine's
//! accessibility answer, and this module reads it over D-Bus -- no DOM query, no HTML
//! parsing, nothing synthesised (invariant 1).
//!
//! The walk is the one an assistive technology makes:
//!
//! 1. the session bus answers `org.a11y.Bus.GetAddress`, which is the accessibility bus;
//! 2. its registry root (`org.a11y.atspi.Registry`, `/org/a11y/atspi/accessible/root`)
//!    lists the applications, and `org.freedesktop.DBus.GetConnectionUnixProcessID` says
//!    which of them is this process;
//! 3. that application's nodes are searched for the one carrying [`window_title`]: off
//!    screen it is the view's own window, and in the chrome window it is the labelled
//!    pane wrapper around the view's widget (ADR-080);
//! 4. the node WebKit publishes for the view is the first descendant in WebKit's own
//!    object namespace (`/org/a11y/webkit/accessible/`), and its subtree is the page.
//!
//! Every node is described by `org.a11y.atspi.Accessible.GetRoleName` and the
//! `org.a11y.atspi.Accessible` properties, and its children by `GetChildren`; each
//! reference carries its own bus name and path, and both are honoured, because the
//! page's nodes are served by a different connection than the window's.
//!
//! Everything here goes through `gio`'s GDBus, which the adapter already links for
//! GTK: reading the tree adds no dependency and no second protocol stack.

use gtk4::glib::prelude::ToVariant;
use gtk4::{gio, glib};
use serde_json::{Map as JsonMap, Value as Json, json};

/// The AT-SPI interface every node on the bus answers.
const ACCESSIBLE: &str = "org.a11y.atspi.Accessible";
/// The standard properties interface, which is where a node's name and description are.
const PROPERTIES: &str = "org.freedesktop.DBus.Properties";
/// The accessibility bus's registry, which lists the applications.
const REGISTRY: &str = "org.a11y.atspi.Registry";
/// The registry's root node, whose children are the applications.
const REGISTRY_ROOT: &str = "/org/a11y/atspi/accessible/root";
/// The session bus's own name, which answers a connection's process id.
const DBUS: &str = "org.freedesktop.DBus";
const DBUS_PATH: &str = "/org/freedesktop/DBus";
/// The namespace WebKit serves its own accessible objects under.
const WEBKIT_NS: &str = "/org/a11y/webkit/";

/// How long one D-Bus call may take before the export gives up on it.
const TIMEOUT_MS: i32 = 5_000;

/// How many nodes one export may describe.  A page can hold thousands; an export that
/// walked all of them would block the frame's thread for seconds, so it stops, keeps
/// what it has, and says `"truncated": true` rather than pretending the page ended.
const MAX_NODES: usize = 1_200;

/// How deep one export may go, for the same reason.
const MAX_DEPTH: usize = 40;

/// How deep the lookup for a view's own accessible node may go: the chrome window's
/// widget tree is deeper than an off-screen view's window.
const MAX_VIEW_DEPTH: usize = 12;

/// How deep the lookup for the WebKit node under the view's accessible may go.
const MAX_PAGE_DEPTH: usize = 16;

/// The accessible name a view carries on the AT-SPI bus.
///
/// Off-screen it is the title of the view's own window; in the chrome window it is the
/// accessible label of the pane wrapper around the view's `WebKitWebView`.  A screen
/// reader announces it, and [`accessibility_tree`] matches on it to tell one view's
/// page from another's when the engine has several (ADR-067, ADR-080).
#[must_use]
pub fn window_title(view: u64) -> String {
    format!("anansi webkit view {view}")
}

/// Export the accessibility tree of the page in the view named `title`, as JSON.
///
/// # Errors
///
/// The sentence a person can read: no session bus, no accessibility bus, no view named
/// `title`, or no page published for it.  A tree is the page's, so an empty export is
/// never the answer -- an empty page is a tree with a document and nothing in it.
pub fn accessibility_tree(title: &str) -> Result<String, String> {
    let session =
        gio::bus_get_sync(gio::BusType::Session, gio::Cancellable::NONE).map_err(|error| {
            format!(
                "this session has no D-Bus session bus, so the accessibility bus cannot be \
             reached: {error}"
            )
        })?;
    let address = accessibility_bus_address(&session)?;
    let bus = gio::DBusConnection::for_address_sync(
        &address,
        gio::DBusConnectionFlags::AUTHENTICATION_CLIENT
            | gio::DBusConnectionFlags::MESSAGE_BUS_CONNECTION,
        None,
        gio::Cancellable::NONE,
    )
    .map_err(|error| {
        format!("the accessibility bus at {address} refused this connection: {error}")
    })?;

    let application = application_of(&bus)?;
    let view = find_view(&bus, &application, title)?;
    let page = find_page(&bus, &view)?;

    let mut walker = Walker {
        bus: &bus,
        nodes: 0,
        truncated: false,
    };
    // The page's root is the export's root: it keeps its own role, name and children,
    // and carries the three facts a reader of the export needs to place it -- where it
    // came from, which engine answered, and whether the walk reached the end of the page.
    let mut tree = walker.describe(&page, 0)?;
    if let Json::Object(ref mut object) = tree {
        object.insert("source".to_owned(), json!("at-spi"));
        object.insert("engine".to_owned(), json!(crate::NAME));
        object.insert("truncated".to_owned(), json!(walker.truncated));
    }
    serde_json::to_string(&tree)
        .map_err(|error| format!("the accessibility tree could not be written as JSON: {error}"))
}

/// One node on the bus: which connection serves it, and its object path there.
#[derive(Clone, Debug, PartialEq, Eq)]
struct Node {
    /// The bus name the reference names, which is not always this process's own.
    bus_name: String,
    /// The object path on that connection.
    path: String,
}

/// Ask the session bus's accessibility-bus service (`org.a11y.Bus`) for its address.
///
/// Only a missing service is reported as no accessibility bus; any other failure (a
/// timeout, a refused call) stays its own sentence so a broken bus is not mistaken for
/// an absent one, and the caller can tell a skip from a failure.
fn accessibility_bus_address(session: &gio::DBusConnection) -> Result<String, String> {
    let reply_type =
        glib::VariantTy::new("(s)").map_err(|error| format!("(s) is not a D-Bus type: {error}"))?;
    let reply = session
        .call_sync(
            Some("org.a11y.Bus"),
            "/org/a11y/bus",
            "org.a11y.Bus",
            "GetAddress",
            None,
            Some(reply_type),
            gio::DBusCallFlags::NONE,
            TIMEOUT_MS,
            gio::Cancellable::NONE,
        )
        .map_err(|error| {
            let remote = gio::DBusError::remote_error(&error);
            let missing_service = remote.as_ref().is_some_and(|name| {
                let name = name.as_str();
                name == "org.freedesktop.DBus.Error.ServiceUnknown"
                    || name == "org.freedesktop.DBus.Error.NameHasNoOwner"
                    || name.starts_with("org.freedesktop.DBus.Error.Spawn.")
            });
            if missing_service {
                format!("the session has no accessibility bus service (org.a11y.Bus): {error}")
            } else {
                format!("org.a11y.Bus.GetAddress on /org/a11y/bus failed: {error}")
            }
        })?;
    reply
        .get::<(String,)>()
        .map(|(address,)| address.trim().to_owned())
        .ok_or_else(|| {
            "the accessibility bus service answered something that is not an address".to_owned()
        })
}

/// This process's application root on the accessibility bus.
fn application_of(bus: &gio::DBusConnection) -> Result<Node, String> {
    let children = children_of(
        bus,
        &Node {
            bus_name: REGISTRY.to_owned(),
            path: REGISTRY_ROOT.to_owned(),
        },
    )?;
    let pid = std::process::id();
    for node in &children {
        let Some(answer) = call(
            bus,
            DBUS,
            &Node {
                bus_name: DBUS.to_owned(),
                path: DBUS_PATH.to_owned(),
            },
            "GetConnectionUnixProcessID",
            Some(&(node.bus_name.as_str(),).to_variant()),
            "(u)",
        )
        .ok() else {
            continue;
        };
        if answer.get::<(u32,)>().map(|(owner,)| owner) == Some(pid) {
            return Ok(node.clone());
        }
    }
    Err(format!(
        "this process (pid {pid}) has no application on the accessibility bus: the GTK \
         accessibility bridge is not registered yet or is not active"
    ))
}

/// The accessible node in `application` named `title`: a view's window off-screen, or
/// its labelled pane wrapper in the chrome window.
fn find_view(bus: &gio::DBusConnection, application: &Node, title: &str) -> Result<Node, String> {
    find_descendant(bus, application, MAX_VIEW_DEPTH, |node| {
        name_of(bus, node).is_some_and(|name| name == title)
    })
    .ok_or_else(|| {
        format!(
            "the accessibility bus has no view accessible named {title:?}: the view's page \
             has not been published for assistive technology yet"
        )
    })
}

/// The node WebKit publishes for the view: the first descendant in its own namespace.
fn find_page(bus: &gio::DBusConnection, view: &Node) -> Result<Node, String> {
    find_descendant(bus, view, MAX_PAGE_DEPTH, |node| {
        node.path.starts_with(WEBKIT_NS)
    })
    .ok_or_else(|| {
        "the view's accessible has no WebKit accessible object: the page has not been \
         published on the accessibility bus"
            .to_owned()
    })
}

/// The first descendant of `start`, up to `max_depth`, that `accept` selects.
fn find_descendant(
    bus: &gio::DBusConnection,
    start: &Node,
    max_depth: usize,
    accept: impl Fn(&Node) -> bool,
) -> Option<Node> {
    let mut queue = vec![(start.clone(), 0_usize)];
    let mut visited = 0_usize;
    while let Some((node, depth)) = queue.pop() {
        visited += 1;
        if visited > MAX_NODES || depth > max_depth {
            break;
        }
        if accept(&node) {
            return Some(node);
        }
        if let Ok(children) = children_of(bus, &node) {
            for child in children {
                queue.push((child, depth + 1));
            }
        }
    }
    None
}

/// One export's walk, with the caps that keep it from blocking a frame.
struct Walker<'a> {
    bus: &'a gio::DBusConnection,
    nodes: usize,
    truncated: bool,
}

impl Walker<'_> {
    /// One node as JSON: its role, its name, what it says about itself, and its children.
    fn describe(&mut self, node: &Node, depth: usize) -> Result<Json, String> {
        self.nodes += 1;
        if self.nodes > MAX_NODES || depth > MAX_DEPTH {
            self.truncated = true;
            return Ok(json!({"role": "truncated", "name": "", "children": []}));
        }
        let mut described = JsonMap::new();
        match role_of(self.bus, node) {
            Some((role, role_id)) => {
                described.insert("role".to_owned(), json!(role));
                described.insert("role_id".to_owned(), json!(role_id));
            }
            None => {
                described.insert("role".to_owned(), json!("unknown"));
                described.insert(
                    "reason".to_owned(),
                    json!("the node did not answer its role"),
                );
            }
        }
        described.insert(
            "name".to_owned(),
            json!(name_of(self.bus, node).unwrap_or_default()),
        );
        if let Some(description) = description_of(self.bus, node)
            && !description.is_empty()
        {
            described.insert("description".to_owned(), json!(description));
        }
        let mut children = Vec::new();
        match children_of(self.bus, node) {
            Ok(references) => {
                for child in references {
                    if self.nodes > MAX_NODES {
                        self.truncated = true;
                        break;
                    }
                    children.push(self.describe(&child, depth + 1)?);
                }
            }
            Err(reason) => {
                described.insert("reason".to_owned(), json!(reason));
            }
        }
        described.insert("children".to_owned(), Json::Array(children));
        Ok(Json::Object(described))
    }
}

/// A node's role: the name the engine gives it, and the number it is that name of.
///
/// `GetRoleName` is the engine's own untranslated name and is answered by the toolkit's
/// own objects; WebKit answers `GetLocalizedRoleName` for the objects its web content
/// process serves and leaves `GetRoleName` empty on most of them, so both are asked and
/// the first that answers is the role.  The number is asked too, because a role's name
/// is a table some version of the accessibility specification owns and the number is
/// what the engine actually said -- a reader that disagrees about a name can still
/// agree about the node.
fn role_of(bus: &gio::DBusConnection, node: &Node) -> Option<(String, u32)> {
    let number = call(bus, ACCESSIBLE, node, "GetRole", None, "(u)")
        .ok()?
        .get::<(u32,)>()?
        .0;
    let name = ["GetRoleName", "GetLocalizedRoleName"]
        .into_iter()
        .filter_map(|method| call(bus, ACCESSIBLE, node, method, None, "(s)").ok())
        .filter_map(|answer| answer.get::<(String,)>().map(|(name,)| name))
        .find(|name| !name.is_empty())
        .unwrap_or_else(|| format!("role-{number}"));
    Some((name, number))
}

/// A node's name: the text a screen reader announces for it.
fn name_of(bus: &gio::DBusConnection, node: &Node) -> Option<String> {
    property(bus, node, "Name")
}

/// A node's description, when it has one.
fn description_of(bus: &gio::DBusConnection, node: &Node) -> Option<String> {
    property(bus, node, "Description")
}

/// One `org.a11y.atspi.Accessible` property, as text.
fn property(bus: &gio::DBusConnection, node: &Node, name: &str) -> Option<String> {
    let answer = call(
        bus,
        PROPERTIES,
        node,
        "Get",
        Some(&(ACCESSIBLE, name).to_variant()),
        "(v)",
    )
    .ok()?;
    let (value,) = answer.get::<(glib::Variant,)>()?;
    value.get::<String>()
}

/// A node's children, each with the connection that serves it.
fn children_of(bus: &gio::DBusConnection, node: &Node) -> Result<Vec<Node>, String> {
    let answer = call(bus, ACCESSIBLE, node, "GetChildren", None, "(a(so))")?;
    let (references,) = answer.get::<(Vec<(String, String)>,)>().ok_or_else(|| {
        format!(
            "{} answered GetChildren with something unreadable",
            node.path
        )
    })?;
    Ok(references
        .into_iter()
        .map(|(bus_name, path)| Node { bus_name, path })
        .collect())
}

/// Call `interface.method` on `node` and return a reply that must answer `reply`.
///
/// `parameters` is the call's own body; a method that takes none passes `None`.
fn call(
    bus: &gio::DBusConnection,
    interface: &str,
    node: &Node,
    method: &str,
    parameters: Option<&glib::Variant>,
    reply: &str,
) -> Result<glib::Variant, String> {
    let reply_type = glib::VariantTy::new(reply)
        .map_err(|error| format!("{reply} is not a D-Bus type: {error}"))?;
    bus.call_sync(
        Some(&node.bus_name),
        &node.path,
        interface,
        method,
        parameters,
        Some(reply_type),
        gio::DBusCallFlags::NONE,
        TIMEOUT_MS,
        gio::Cancellable::NONE,
    )
    .map_err(|error| format!("{} on {} failed: {error}", method, node.path))
}
