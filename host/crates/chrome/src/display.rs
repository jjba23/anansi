// anansi-chrome -- the declarative chrome state and the backends that draw it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The display the window is on: its monitors, and the scale the window draws at.
//!
//! Until M7-04 a windowed session presented its pages at scale one (`window_scale()` in
//! the host was the literal `1.0`), so a HiDPI or fractional display stretched the
//! engine's bitmap and blurred the page.  A window is the only process that knows what
//! scale its surface is drawn at (`gdk_surface_get_scale` — a fractional number on
//! Wayland) and which monitors the display has; this module is that answer as a value,
//! reported to the host on the window's own pipe so the host can attach and present each
//! view at the scale the person actually sees.
//!
//! The value is a model and not a toolkit type: [`Monitor`] and [`DisplayInfo`] are plain
//! data that serde carries, unit tests can build a two-monitor layout without a display,
//! and the one GTK-facing function ([`collect`]) is the only place a `GdkMonitor` is
//! read (the same split [`crate::window`] keeps for every other toolkit value).

use gtk::prelude::*;
use gtk4 as gtk;
use serde::{Deserialize, Serialize};

use anansi_view::Rect;

/// One monitor a display reports.
///
/// The geometry is in the display's logical points with the origin at the top-left of
/// the monitor layout, `scale` is device pixels per logical point (fractional on a
/// Wayland output that asks for it), and `primary` marks the monitor that contains the
/// layout's origin — the one a compositor gives a window that asks for no particular
/// output.  A backend that lays a window out across two monitors uses the list, not a
/// single scale.
#[derive(Clone, Debug, Default, Deserialize, PartialEq, Serialize)]
pub struct Monitor {
    /// The output's connector name, when the display has one (`eDP-1`, `HDMI-A-1`).
    #[serde(default)]
    pub connector: String,
    /// The monitor's model name, when the display reports one.
    #[serde(default)]
    pub model: String,
    /// The left edge of the monitor, in logical points.
    pub x: i32,
    /// The top edge of the monitor, in logical points.
    pub y: i32,
    /// The monitor's width, in logical points.
    pub width: i32,
    /// The monitor's height, in logical points.
    pub height: i32,
    /// Device pixels per logical point on this monitor.
    pub scale: f32,
    /// Whether this monitor contains the layout's origin.
    #[serde(default)]
    pub primary: bool,
}

impl Monitor {
    /// The monitor's scale, or one when a peer sent a factor that is not a display.
    #[must_use]
    pub fn effective_scale(&self) -> f32 {
        if self.scale.is_finite() && self.scale > 0.0 {
            self.scale
        } else {
            1.0
        }
    }

    /// Whether `(x, y)` in logical points is inside the monitor.
    #[must_use]
    pub fn contains(&self, x: i32, y: i32) -> bool {
        x >= self.x && y >= self.y && x < self.x + self.width && y < self.y + self.height
    }

    /// How many square points of `rect` lie on this monitor.
    ///
    /// A window straddling two monitors overlaps both; the one with the larger overlap is
    /// the monitor it is mostly on, which is the one whose scale the window reports.
    #[must_use]
    pub fn overlap(&self, rect: Rect) -> i64 {
        let left = i64::from(rect.x.max(self.x));
        let top = i64::from(rect.y.max(self.y));
        let right = i64::from((rect.x + rect.width() as i32).min(self.x + self.width));
        let bottom = i64::from((rect.y + rect.height() as i32).min(self.y + self.height));
        if right <= left || bottom <= top {
            0
        } else {
            (right - left) * (bottom - top)
        }
    }
}

/// What the window's display looks like: its monitors and the window's own scale.
///
/// `scale` is the scale of the surface the window draws into, which is the number the
/// host's views must be attached and presented at: one on an unscaled X11 display, two
/// with `GDK_SCALE=2`, 1.5 on a Wayland output that asks for fractional scaling.  The
/// monitors are the layout the window saw at the same moment, so the host can tell which
/// monitor a pane's rectangle is on when a session spans more than one.
#[derive(Clone, Debug, Deserialize, PartialEq, Serialize)]
pub struct DisplayInfo {
    /// Device pixels per logical point for the window's own surface.
    #[serde(default)]
    pub scale: f32,
    /// The monitors the display reported, in the display's order.
    #[serde(default)]
    pub monitors: Vec<Monitor>,
}

impl Default for DisplayInfo {
    fn default() -> Self {
        Self {
            scale: 1.0,
            monitors: Vec::new(),
        }
    }
}

impl DisplayInfo {
    /// The display `scale` at, with `monitors`.
    #[must_use]
    pub fn new(scale: f32, monitors: Vec<Monitor>) -> Self {
        Self { scale, monitors }
    }

    /// The window's scale, or one when the value names no usable factor.
    #[must_use]
    pub fn effective_scale(&self) -> f32 {
        if self.scale.is_finite() && self.scale > 0.0 {
            self.scale
        } else {
            1.0
        }
    }

    /// The monitors, in the display's order.
    #[must_use]
    pub fn monitors(&self) -> &[Monitor] {
        &self.monitors
    }

    /// The primary monitor: the one containing the layout's origin, or the first one a
    /// display reported without naming one.
    #[must_use]
    pub fn primary(&self) -> Option<&Monitor> {
        self.monitors
            .iter()
            .find(|monitor| monitor.primary)
            .or_else(|| self.monitors.first())
    }

    /// The monitor `rect` is mostly on.
    ///
    /// The largest overlap wins; a rectangle outside every monitor (a window clamped to
    /// a layout that shrank) answers the primary monitor, and a display that reported no
    /// monitors answers `None`.
    #[must_use]
    pub fn monitor_at(&self, rect: Rect) -> Option<&Monitor> {
        self.monitors
            .iter()
            .filter(|monitor| monitor.overlap(rect) > 0)
            .max_by_key(|monitor| monitor.overlap(rect))
            .or_else(|| self.primary())
    }

    /// The scale of the monitor `rect` is mostly on, falling back to the window's own.
    ///
    /// A pane on a second monitor with a different scale is the multi-monitor case the
    /// model exists for: the host asks this for the view's rectangle rather than for the
    /// window, so a view placed on the 1x monitor renders at 1x beside one on the 2x
    /// monitor.
    #[must_use]
    pub fn scale_for(&self, rect: Rect) -> f32 {
        self.monitor_at(rect)
            .map(Monitor::effective_scale)
            .unwrap_or_else(|| self.effective_scale())
    }
}

/// Read the window's display: its monitors and the scale of the window's surface.
///
/// The surface scale is the authority for the window (GTK scales the drawing area's
/// context by it); the monitors are the same display's list, filtered to the ones that
/// have a real geometry.  The primary monitor is the one containing the layout's origin,
/// and when no monitor contains it the first monitor takes the mark.  A window that has
/// not been realised yet still reports the display's monitors, with the monitor's own
/// scale as the window's.
pub(crate) fn collect(area: &impl IsA<gtk::Widget>) -> DisplayInfo {
    let widget = area.as_ref();
    let display = widget.display();
    let model = display.monitors();
    let mut monitors: Vec<Monitor> = Vec::new();
    for index in 0..model.n_items() {
        let Some(object) = model.item(index) else {
            continue;
        };
        let Ok(monitor) = object.downcast::<gtk::gdk::Monitor>() else {
            continue;
        };
        if !monitor.is_valid() {
            continue;
        }
        let rectangle = monitor.geometry();
        if rectangle.width() <= 0 || rectangle.height() <= 0 {
            continue;
        }
        let scale = monitor.scale();
        let scale = if scale.is_finite() && scale > 0.0 {
            scale as f32
        } else {
            monitor.scale_factor() as f32
        };
        monitors.push(Monitor {
            connector: monitor
                .connector()
                .map(|name| name.to_string())
                .unwrap_or_default(),
            model: monitor
                .model()
                .map(|name| name.to_string())
                .unwrap_or_default(),
            x: rectangle.x(),
            y: rectangle.y(),
            width: rectangle.width(),
            height: rectangle.height(),
            scale,
            primary: false,
        });
    }
    if let Some(primary) = monitors.iter_mut().find(|monitor| monitor.contains(0, 0)) {
        primary.primary = true;
    } else if let Some(first) = monitors.first_mut() {
        first.primary = true;
    }
    let surface_scale = widget
        .native()
        .and_then(|native| native.surface())
        .map(|surface| surface.scale());
    let scale = match surface_scale {
        Some(scale) if scale.is_finite() && scale > 0.0 => scale as f32,
        _ => monitors
            .first()
            .map(Monitor::effective_scale)
            .unwrap_or(1.0),
    };
    DisplayInfo { scale, monitors }
}

#[cfg(test)]
mod tests {
    //! The monitor model without a display: a two-monitor layout, the scale a rectangle
    //! lands on, and the fallbacks for a display that reported nothing.

    use anansi_view::{Rect, Size};

    use super::{DisplayInfo, Monitor};

    fn monitor(x: i32, y: i32, width: i32, height: i32, scale: f32) -> Monitor {
        Monitor {
            connector: format!("DP-{x}"),
            model: String::new(),
            x,
            y,
            width,
            height,
            scale,
            primary: false,
        }
    }

    #[test]
    fn a_rectangle_is_mostly_on_the_monitor_it_overlaps_most() {
        let mut left = monitor(0, 0, 1920, 1080, 1.0);
        left.primary = true;
        let right = monitor(1920, 0, 2560, 1440, 1.5);
        let display = DisplayInfo::new(1.0, vec![left, right]);

        let on_left = Rect::new(100, 100, Size::new(800, 600));
        let on_right = Rect::new(2000, 100, Size::new(800, 600));
        let straddling = Rect::new(1600, 100, Size::new(800, 600));
        assert_eq!(
            display.monitor_at(on_left).map(|m| m.scale),
            Some(1.0),
            "a rectangle on the first monitor takes its 1x scale"
        );
        assert_eq!(
            display.monitor_at(on_right).map(|m| m.scale),
            Some(1.5),
            "a rectangle on the second monitor takes its fractional scale"
        );
        assert_eq!(
            display.scale_for(straddling),
            1.5,
            "a rectangle with more of its area on the 1.5x monitor renders at 1.5x"
        );
        assert_eq!(
            display.scale_for(Rect::new(-4000, -4000, Size::new(10, 10))),
            1.0,
            "a rectangle outside every monitor falls back to the primary monitor"
        );
        assert_eq!(display.primary().map(|m| m.x), Some(0));
    }

    #[test]
    fn a_display_with_no_monitors_keeps_the_windows_own_scale() {
        let display = DisplayInfo::new(1.25, Vec::new());
        assert_eq!(display.monitors().len(), 0);
        assert_eq!(display.primary(), None);
        assert_eq!(
            display.scale_for(Rect::new(0, 0, Size::new(10, 10))),
            1.25,
            "with no monitor to ask, the window's own scale is the answer"
        );
        assert_eq!(
            DisplayInfo::new(0.0, Vec::new()).effective_scale(),
            1.0,
            "a scale that is not a display is one, never zero"
        );
    }

    #[test]
    fn a_monitor_that_reports_no_usable_scale_is_one() {
        let broken = monitor(0, 0, 800, 600, f32::NAN);
        assert_eq!(broken.effective_scale(), 1.0);
        assert!(broken.contains(0, 0));
        assert!(broken.contains(799, 599));
        assert!(
            !broken.contains(800, 0),
            "the right edge is the next monitor's"
        );
    }
}
