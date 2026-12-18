// anansi-engine-chromium-cef -- the Chromium adapter (M0-06)
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Pointer and wheel arithmetic shared by CEF's callbacks.
//!
//! Kept outside the feature-gated adapter so the arithmetic can be unit-tested on a
//! machine with no CEF distribution: the conversions are where a browser's pointer
//! and scroll end up on the wrong pixel or in the wrong direction, and those are
//! bugs a compiler cannot see (ADR-092).

use anansi_view::{Cursor, PointerEvent, Rect, Scale};

/// How many device-independent pixels one wheel notch moves the page.
///
/// Chromium's own wheel notch is one hundred pixels; the host's smooth-scroll path
/// uses the same intent at a different step size, and a modified wheel handed straight
/// to the engine should feel the same.
pub(crate) const NOTCH_PIXELS: i32 = 100;

/// The view rectangle CEF's `GetViewRect` must answer: **DIPs**, not device pixels.
///
/// CEF documents the rectangle as screen DIP coordinates and scales the paint buffer
/// by `device_scale_factor` from `GetScreenInfo`.  Returning device pixels here while
/// pointer events arrive in DIPs made the page twice as large as the pointer on a 2x
/// display, so every click landed at half its position (ADR-092).
pub(crate) fn view_rect_size(rect: Rect) -> (i32, i32) {
    (
        i32::try_from(rect.width()).unwrap_or(0),
        i32::try_from(rect.height()).unwrap_or(0),
    )
}

/// The device scale factor CEF's `GetScreenInfo` must answer.
pub(crate) fn screen_scale(scale: Scale) -> f32 {
    scale.get()
}

/// CEF's wheel delta for a wheel turned `notches` times.
///
/// CEF's wheel takes pixels and its sign is the screen's, not the page's: a notch down
/// is a negative Y here, while the contract's positive Y is down (ADR-045).
pub(crate) fn wheel_pixels(notches: i32) -> i32 {
    -notches.saturating_mul(NOTCH_PIXELS)
}

/// CEF's wheel delta for a gesture `points` long.
///
/// A gesture is already in logical points and CEF's wheel takes pixels, so only the
/// sign differs, for the same reason as [`wheel_pixels`].
pub(crate) fn gesture_pixels(points: f64) -> i32 {
    let rounded = points.round();
    if rounded > f64::from(i32::MAX) {
        i32::MAX
    } else if rounded < f64::from(i32::MIN) {
        i32::MIN
    } else {
        #[allow(clippy::cast_possible_truncation)]
        {
            -rounded as i32
        }
    }
}

/// The click count CEF's `SendMouseClickEvent` takes for `event`.
pub(crate) fn click_count(event: &PointerEvent) -> i32 {
    i32::from(event.click_count.max(1))
}

/// Our cursor for CEF's `cef_cursor_type_t` ordinal.
///
/// The numbers are CEF's own enum order (`CT_POINTER` is 0 and `CT_CUSTOM` is 45);
/// an unknown or custom cursor is the default arrow.
pub(crate) fn cursor_from_cef(code: u32) -> Cursor {
    match code {
        0 => Cursor::Default,
        1 => Cursor::Crosshair,
        2 => Cursor::Pointer,
        3 => Cursor::Text,
        4 => Cursor::Wait,
        5 => Cursor::Help,
        6 => Cursor::EastResize,
        7 => Cursor::NorthResize,
        8 => Cursor::NorthEastResize,
        9 => Cursor::NorthWestResize,
        10 => Cursor::SouthResize,
        11 => Cursor::SouthEastResize,
        12 => Cursor::SouthWestResize,
        13 => Cursor::WestResize,
        14 => Cursor::NorthSouthResize,
        15 => Cursor::EastWestResize,
        16 => Cursor::NorthEastSouthWestResize,
        17 => Cursor::NorthWestSouthEastResize,
        18 => Cursor::ColumnResize,
        19 => Cursor::RowResize,
        29 => Cursor::Move,
        30 => Cursor::VerticalText,
        31 => Cursor::Cell,
        32 => Cursor::ContextMenu,
        33 => Cursor::Alias,
        34 => Cursor::Progress,
        35 => Cursor::NoDrop,
        36 => Cursor::Copy,
        38 => Cursor::NotAllowed,
        39 => Cursor::ZoomIn,
        40 => Cursor::ZoomOut,
        41 => Cursor::Grab,
        42 => Cursor::Grabbing,
        _ => Cursor::Default,
    }
}

#[cfg(test)]
mod tests {
    use anansi_view::{Point, PointerButton, PointerEvent, Rect, Scale, Size};

    use super::{
        click_count, cursor_from_cef, gesture_pixels, screen_scale, view_rect_size, wheel_pixels,
    };
    use anansi_view::Cursor;

    #[test]
    fn the_view_rect_is_logical_dips_not_device_pixels() {
        let rect = Rect::new(0, 0, Size::new(800, 600));
        assert_eq!(view_rect_size(rect), (800, 600));
        assert!(
            (screen_scale(Scale::new(1.5).expect("1.5 is a scale")) - 1.5).abs() < f32::EPSILON,
            "the scale is reported beside the logical rectangle, not multiplied into it"
        );
    }

    #[test]
    fn a_wheel_notch_is_a_hundred_pixels_with_the_screens_sign() {
        assert_eq!(wheel_pixels(1), -100, "a notch down is negative Y in CEF");
        assert_eq!(wheel_pixels(-2), 200);
        assert_eq!(gesture_pixels(12.4), -12);
        assert_eq!(gesture_pixels(-12.6), 13);
    }

    #[test]
    fn a_click_count_is_at_least_one() {
        let pressed = PointerEvent::pressed(Point::new(0, 0), PointerButton::Primary);
        assert_eq!(click_count(&pressed), 1);
        assert_eq!(click_count(&pressed.with_click_count(2)), 2);
    }

    #[test]
    fn cef_cursors_map_to_the_contracts_names() {
        assert_eq!(cursor_from_cef(0), Cursor::Default);
        assert_eq!(cursor_from_cef(2), Cursor::Pointer);
        assert_eq!(cursor_from_cef(3), Cursor::Text);
        assert_eq!(cursor_from_cef(18), Cursor::ColumnResize);
        assert_eq!(
            cursor_from_cef(45),
            Cursor::Default,
            "a custom cursor is the arrow"
        );
    }
}
