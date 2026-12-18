// anansi-engine-servo -- Servo behind the engine contract, experimental (M12).
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The pointer and wheel arithmetic this adapter hands `libservo`.
//!
//! Servo's input points are device pixels relative to the view, while the engine
//! contract's are logical points at the view's scale; its wheel deltas are positive
//! for scrolling up or left, opposite the contract's.  Both conversions used to be
//! missing or one-sided -- logical points reached Servo unscaled and every wheel
//! event landed at the view's top-left corner -- so they live here, outside the
//! feature-gated adapter, where a machine with no `libservo` can still test them
//! (ADR-092).

use anansi_view::{Point, Scale};

/// How many device-independent pixels one wheel notch scrolls.
pub(crate) const NOTCH_POINTS: f64 = 100.0;

/// The contract's logical point in Servo's device-pixel space at `scale`.
///
/// A view's physical widget is `rect * scale` device pixels, and Servo's
/// `MouseMoveEvent`/`MouseButtonEvent` take `WebViewPoint::Device`, which is that
/// same space.  Passing the logical point unscaled put every click at half the
/// pointer on a 2x display (ADR-092).
pub(crate) fn device_point(point: Point, scale: Scale) -> (f32, f32) {
    let scale = scale.get();
    #[allow(clippy::cast_precision_loss)]
    let x = point.x as f32 * scale;
    #[allow(clippy::cast_precision_loss)]
    let y = point.y as f32 * scale;
    (x.max(0.0), y.max(0.0))
}

/// Servo's wheel delta for `notches` of wheel at `scale`.
///
/// Servo's `WheelDelta` is positive for scrolling up or left, opposite the
/// contract's positive-down/right; the value is in device pixels, so the logical
/// notch size is multiplied by the view's scale.
pub(crate) fn wheel_delta(delta_x: i32, delta_y: i32, scale: Scale) -> (f64, f64) {
    let scale = f64::from(scale.get());
    (
        -f64::from(delta_x) * NOTCH_POINTS * scale,
        -f64::from(delta_y) * NOTCH_POINTS * scale,
    )
}

/// Servo's wheel delta for a gesture's logical points at `scale`.
///
/// The host's eased wheel notches and a trackpad's fractional points both arrive
/// as logical points; Servo takes device pixels with the opposite sign.
pub(crate) fn scroll_delta(points_x: f64, points_y: f64, scale: Scale) -> (f64, f64) {
    let scale = f64::from(scale.get());
    (-points_x * scale, -points_y * scale)
}

#[cfg(test)]
mod tests {
    use anansi_view::{Point, Scale};

    use super::{NOTCH_POINTS, device_point, scroll_delta, wheel_delta};

    fn scale(factor: f32) -> Scale {
        Scale::new(factor).expect("a test scale is finite and positive")
    }

    #[test]
    fn a_logical_point_becomes_device_pixels_at_the_views_scale() {
        assert_eq!(device_point(Point::new(100, 40), scale(1.0)), (100.0, 40.0));
        assert_eq!(
            device_point(Point::new(100, 40), scale(2.0)),
            (200.0, 80.0),
            "a 2x view's pointer is twice the logical point"
        );
        assert_eq!(device_point(Point::new(100, 40), scale(1.5)), (150.0, 60.0));
        assert_eq!(
            device_point(Point::new(-5, -5), scale(2.0)),
            (0.0, 0.0),
            "a clamped release stays inside the view"
        );
    }

    #[test]
    fn wheel_and_scroll_deltas_are_servos_sign_and_device_pixels() {
        assert_eq!(wheel_delta(0, 1, scale(1.0)), (0.0, -NOTCH_POINTS));
        assert_eq!(wheel_delta(0, 1, scale(2.0)), (0.0, -2.0 * NOTCH_POINTS));
        assert_eq!(wheel_delta(-1, 0, scale(1.0)), (NOTCH_POINTS, 0.0));
        assert_eq!(scroll_delta(0.0, 12.5, scale(1.5)), (0.0, -18.75));
    }
}
