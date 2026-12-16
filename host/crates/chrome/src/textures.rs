// anansi-chrome -- the declarative chrome state and the backends that draw it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The window's page area: the engine's frames imported into surfaces, and drawn.
//!
//! The pixels are the engine's (invariant 1: the window never parses HTML and never draws
//! a page itself) and they arrive through the *page surface* -- one file per view under a
//! directory the host names on the command line -- because the engine paints in the host's
//! process and this window is another one (ADR-043).  The host writes a frame's bytes and
//! then names its serial in the state; this module imports a serial the window has not
//! drawn yet into a cairo [`ImageSurface`] and draws it, scaled, into that view's pane
//! (ADR-044).  A pane with no frame yet is the dark rectangle an empty page is, and the
//! focus ring is drawn over the page because it is the one thing the frame says that the
//! page cannot.
//!
//! This is the texture path's first body: the host owns the window's surface and the
//! engine's picture is composited into it, which is what ADR-034 chose `texture` for.  A
//! GPU import -- dma-buf, EGLImage -- is the later half of that task; this one copies the
//! frame through the page cache, which is a bitmap import and not a rendering path.

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use gtk4::cairo::{Context, Filter, Format, ImageSurface};

use anansi_view::{FrameSerial, ViewId};

use crate::page::{self, PageFrame};
use crate::window::{Pane, Placement};

/// The page frames this window has imported, one per view.
///
/// A view's page is imported when a state names a serial this window has not drawn yet,
/// and kept until the view goes away: importing is a copy of the whole frame, so doing it
/// per state rather than per draw is what keeps a steady page from being re-read at 60 Hz.
#[derive(Debug)]
pub(crate) struct Textures {
    directory: Option<PathBuf>,
    frames: HashMap<ViewId, Imported>,
}

/// One imported page frame: the serial it is, and the surface it was imported into.
#[derive(Debug)]
struct Imported {
    serial: FrameSerial,
    surface: ImageSurface,
}

impl Textures {
    /// A window with no pages imported yet, reading from `directory` when it has one.
    pub(crate) fn new(directory: Option<PathBuf>) -> Self {
        Self {
            directory,
            frames: HashMap::new(),
        }
    }

    /// Import every pane's frame that is newer than the one already imported.
    ///
    /// It also forgets the frames of views the state no longer has: a destroyed view's
    /// page is a megabyte of pixels nothing will draw again.  A page that holds a frame
    /// other than the one the state named is skipped, not an error: a resize published it
    /// between the state and this read, the pane keeps drawing the surface it had, and
    /// the state that names the newer frame follows within a tick (ADR-046).  A real
    /// failure is answered as the one sentence to print and stops the import for this
    /// state; the pane keeps the surface it had (or none), so a broken frame is a stale
    /// page and not a closed window.
    pub(crate) fn refresh(&mut self, panes: &[Pane]) -> Option<String> {
        self.frames
            .retain(|view, _| panes.iter().any(|pane| pane.view() == *view));
        let directory = self.directory.as_deref()?;
        for pane in panes {
            let Some(frame) = pane.frame() else {
                continue;
            };
            if self
                .frames
                .get(&pane.view())
                .is_some_and(|imported| imported.serial == frame.serial())
            {
                continue;
            }
            match import(directory, pane.view(), frame) {
                Ok(Some(surface)) => {
                    self.frames.insert(
                        pane.view(),
                        Imported {
                            serial: frame.serial(),
                            surface,
                        },
                    );
                }
                Ok(None) => continue,
                Err(problem) => return Some(problem),
            }
        }
        None
    }

    /// The last surface imported for `pane`'s view, for a pane that has a frame.
    ///
    /// It is not filtered by serial: when a newer page replaced the frame the state
    /// named, the import is skipped for that state and the pane draws the picture it had
    /// scaled into its rectangle, instead of going blank until the next state (ADR-046).
    fn get(&self, pane: &Pane) -> Option<&ImageSurface> {
        pane.frame()?;
        self.frames
            .get(&pane.view())
            .map(|imported| &imported.surface)
    }
}

/// Read one frame's pixels and import them into a cairo image surface.
///
/// `Ok(None)` is the page holding a different frame than the one asked for -- a resize
/// published a newer one between the state and this read -- and the caller skips it
/// (ADR-046).  The page's layout is the one [`crate::page`] documents: premultiplied BGRA,
/// four bytes per pixel, rows at `width * 4`.  cairo's `ARGB32` is the same bytes in
/// memory on the little-endian tiers this tree targets (`B`, `G`, `R`, `A`), so an import
/// is a row copy; a big-endian port is the one that would have to swap channels here
/// (M10/M11).
fn import(
    directory: &Path,
    view: ViewId,
    frame: PageFrame,
) -> Result<Option<ImageSurface>, String> {
    let size = frame.size();
    let Some(bytes) = page::read(directory, view.get(), frame)
        .map_err(|error| format!("{view}'s page could not be read: {error}"))?
    else {
        return Ok(None);
    };
    let width = i32::try_from(size.width).map_err(|_| {
        format!(
            "{view}'s page is {} pixels wide, which is not a surface",
            size.width
        )
    })?;
    let height = i32::try_from(size.height).map_err(|_| {
        format!(
            "{view}'s page is {} pixels tall, which is not a surface",
            size.height
        )
    })?;
    let mut surface = ImageSurface::create(Format::ARgb32, width, height)
        .map_err(|error| format!("{view}'s page could not be imported: {error}"))?;
    let source_stride = size.width as usize * 4;
    let target_stride = surface.stride() as usize;
    {
        let mut pixels = surface
            .data()
            .map_err(|error| format!("{view}'s page could not be written to a surface: {error}"))?;
        for row in 0..size.height as usize {
            let from = row * source_stride;
            let to = row * target_stride;
            // Cairo pads rows to its own alignment; the frame does not.
            let length = source_stride.min(target_stride);
            pixels[to..to + length].copy_from_slice(&bytes[from..from + length]);
        }
    }
    surface.flush();
    Ok(Some(surface))
}

/// Draw the frame's panes on the page area.
///
/// Each pane is the engine's frame, when it has one, scaled into the pane's rectangle;
/// a pane without a frame is the dark surface an empty page is.  Over both goes the
/// frame's border, brighter for the one that has the keyboard.  It draws no text: a
/// pane's mode line belongs to the chrome bar, and the page area is where the engine's
/// pixels go, so anything else here would be chrome drawn twice.
///
/// The whole frame moves by [`Placement`]: a page area larger than the core's frame
/// centres it, and one that is smaller clips it, which is what a frame bigger than the
/// window looks like.  Nothing is scaled: the rectangles are the core's points and the
/// page area draws them at the same size, so what is on screen is what the engine
/// painted, and `crate::input` finds the pane under the pointer by the same origin.
pub(crate) fn draw_page(
    context: &Context,
    width: i32,
    height: i32,
    panes: &[Pane],
    textures: &Textures,
) {
    // A draw with no area is not a page.  GTK calls the draw function while a
    // window is being shrunk or closed, and a cairo node with an empty or
    // negative rectangle is a node the GPU renderer cannot upload
    // (`gsk_gpu_upload_cairo_op: assertion failed: (image != NULL)`), so there is
    // nothing to draw and nothing to ask of the renderer.
    if width <= 0 || height <= 0 {
        return;
    }
    let placement = Placement::new(width, height);
    let (width, height) = (f64::from(width), f64::from(height));
    let distinct = distinct_content(panes);
    context.set_source_rgb(0.063, 0.067, 0.078);
    context.rectangle(0.0, 0.0, width, height);
    let _ = context.fill();

    let (origin_x, origin_y) = placement.origin();
    for pane in panes {
        let (x, y) = (
            origin_x + f64::from(pane.rect().x),
            origin_y + f64::from(pane.rect().y),
        );
        let (w, h) = (
            f64::from(pane.rect().width()),
            f64::from(pane.rect().height()),
        );
        // A pane with no rectangle (a split the core has not sized yet) draws
        // nothing: scaling a surface into zero points is not a picture, and the
        // scale factor would not be finite.
        if w <= 0.0 || h <= 0.0 {
            continue;
        }
        // Pane coordinates are the core's frame coordinates, placed by the page area's
        // `Placement`; a rectangle outside the area is clipped by cairo, which is what a
        // frame larger than this window looks like.
        match textures.get(pane) {
            Some(surface) => {
                let _ = context.save();
                context.rectangle(x, y, w, h);
                context.clip();
                let source_width = f64::from(surface.width());
                let source_height = f64::from(surface.height());
                if source_width > 0.0 && source_height > 0.0 {
                    context.translate(x, y);
                    // The engine paints in device pixels and the pane is in points; at a
                    // scale of one they are the same size, and at any other this is the
                    // one place the difference is applied.
                    let scale_x = w / source_width;
                    let scale_y = h / source_height;
                    if scale_x.is_finite() && scale_y.is_finite() {
                        context.scale(scale_x, scale_y);
                        let _ = context.set_source_surface(surface, 0.0, 0.0);
                        context.source().set_filter(Filter::Good);
                        let _ = context.paint();
                    }
                }
                let _ = context.restore();
            }
            None => {
                if pane.focused() {
                    context.set_source_rgba(1.0, 1.0, 1.0, 0.055);
                    context.rectangle(x, y, w, h);
                    let _ = context.fill();
                }
            }
        }
        stroke_pane(context, x, y, w, h, pane.focused(), distinct);
    }
}

/// Whether `panes` show different content: at least two panes name a buffer and not
/// all of them name the same one.
///
/// A split whose panes show the same buffer is one page looked at twice; a split whose
/// panes name different buffers shows two pages, which is what the window marks with an
/// accent so a person can tell an independent split from a mirrored one.  A pane that
/// has not been told its buffer (a state from a host that has never heard of the field)
/// does not count, so an old state draws the neutral ring it always did.
pub(crate) fn distinct_content(panes: &[Pane]) -> bool {
    let mut buffers = panes.iter().filter_map(Pane::buffer);
    let Some(first) = buffers.next() else {
        return false;
    };
    buffers.any(|buffer| buffer != first)
}

/// Stroke one pane's border: the ring that says where the page is and which pane has the
/// keyboard, and an accent when the split's panes show different pages.
///
/// It is one function because it is drawn in two places: by [`draw_page`] over the frames
/// a snapshot produced, and by the window's ring layer over the native widgets that cover
/// the page area when the window hosts an engine (ADR-080).  Two copies of the numbers
/// would be two pictures a person could tell apart.
pub(crate) fn stroke_pane(
    context: &Context,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    focused: bool,
    distinct: bool,
) {
    // `distinct` is the independent split's accent (the demo's warm gold, #f0c674):
    // thicker and gold when the panes show different pages, the neutral white ring
    // when they share one page.  The focused pane is always the stronger of the two.
    context.set_line_width(match (distinct, focused) {
        (true, true) => 3.0,
        (true, false) => 1.5,
        (false, true) => 2.0,
        (false, false) => 1.0,
    });
    if distinct {
        context.set_source_rgba(0.941, 0.776, 0.455, if focused { 0.95 } else { 0.55 });
    } else {
        context.set_source_rgba(1.0, 1.0, 1.0, if focused { 0.32 } else { 0.12 });
    }
    context.rectangle(x + 0.5, y + 0.5, w - 1.0, h - 1.0);
    let _ = context.stroke();
}

/// Stroke every pane's border in `panes` over the page area, as [`draw_page`] does.
///
/// The ring layer the window lays over a hosted engine draws the same picture the
/// snapshot path draws over its frames: the page area is covered by the engine's widgets,
/// so the borders need a layer of their own to stay visible (ADR-080).
pub(crate) fn stroke_panes(context: &Context, width: i32, height: i32, panes: &[Pane]) {
    if width <= 0 || height <= 0 {
        return;
    }
    let (origin_x, origin_y) = Placement::new(width, height).origin();
    let distinct = distinct_content(panes);
    for pane in panes {
        let (x, y) = (
            origin_x + f64::from(pane.rect().x),
            origin_y + f64::from(pane.rect().y),
        );
        let (w, h) = (
            f64::from(pane.rect().width()),
            f64::from(pane.rect().height()),
        );
        if w <= 0.0 || h <= 0.0 {
            continue;
        }
        stroke_pane(context, x, y, w, h, pane.focused(), distinct);
    }
}

#[cfg(test)]
mod tests {
    //! The page area's values, without a display: a frame's bytes become a surface, an
    //! import is once per serial, and a resize between the state and the read leaves the
    //! pane drawing the picture it had.

    use anansi_view::{FrameSerial, Rect, Size, ViewId};
    use gtk4::cairo::ImageSurface;

    use super::{Textures, distinct_content, draw_page, import};
    use crate::page::{PageFrame, PageSurface};
    use crate::window::Pane;

    #[test]
    fn a_frames_pixels_become_the_surface_the_page_area_draws() {
        let pages = PageSurface::create().expect("a temporary directory is creatable");
        // Two pixels: opaque blue (B, G, R, A) then opaque red, which is what CEF's
        // premultiplied BGRA hands over.
        let pixels = [
            255, 0, 0, 255, 0, 0, 255, 255, // blue, red
            0, 255, 0, 255, 255, 255, 255, 255, // green, white
        ];
        let size = Size::new(2, 2);
        let painted = PageFrame::new(FrameSerial::new(3), size);
        pages
            .store(1, painted, &pixels)
            .expect("the host can write the page");

        let mut surface = import(pages.directory(), ViewId::new(1), painted)
            .expect("a complete frame imports")
            .expect("the page holds the frame that was asked for");
        assert_eq!((surface.width(), surface.height()), (2, 2));
        let data = surface.data().expect("an image surface has its pixels");
        assert_eq!(
            &data[..4],
            &pixels[..4],
            "the first pixel keeps the bytes the engine painted"
        );
        assert_eq!(&data[4..8], &pixels[4..8], "and so does the next one");
    }

    #[test]
    fn a_page_is_imported_once_per_serial_and_forgotten_with_its_view() {
        let pages = PageSurface::create().expect("a temporary directory is creatable");
        let size = Size::new(1, 1);
        let frame = PageFrame::new(FrameSerial::new(5), size);
        pages
            .store(1, frame, &[1, 2, 3, 255])
            .expect("the host can write the page");
        let mut textures = Textures::new(Some(pages.directory().to_path_buf()));
        let painted =
            Pane::new(ViewId::new(1), Rect::from_size(Size::new(1, 1)), true).showing(Some(frame));
        assert!(
            textures.refresh(std::slice::from_ref(&painted)).is_none(),
            "a frame that is there imports"
        );
        assert!(textures.get(&painted).is_some(), "the pane has its surface");

        let blank = Pane::new(ViewId::new(1), Rect::from_size(Size::new(1, 1)), true);
        assert!(
            textures.get(&blank).is_none(),
            "a pane whose frame the state does not name draws nothing"
        );
        assert!(
            textures.refresh(&[]).is_none(),
            "nothing is imported for no panes"
        );
        assert!(
            textures.frames.is_empty(),
            "a view that is gone takes its imported page with it"
        );
    }

    #[test]
    fn a_resize_between_the_state_and_the_read_keeps_the_page_it_had() {
        // The state names frame 2, and by the time the window reads, frame 3 at another
        // size is the page.  Reading it as frame 2 would draw another picture's rows;
        // the import is skipped and the pane keeps frame 1 until the state for 3 comes
        // (ADR-046).
        let pages = PageSurface::create().expect("a temporary directory is creatable");
        let first = PageFrame::new(FrameSerial::new(1), Size::new(1, 1));
        pages
            .store(1, first, &[1, 2, 3, 255])
            .expect("the first page is writable");
        let mut textures = Textures::new(Some(pages.directory().to_path_buf()));
        let before =
            Pane::new(ViewId::new(1), Rect::from_size(Size::new(1, 1)), true).showing(Some(first));
        assert!(
            textures.refresh(std::slice::from_ref(&before)).is_none(),
            "the first frame imports"
        );
        assert_eq!(
            textures.get(&before).map(ImageSurface::width),
            Some(1),
            "the pane has the first frame"
        );

        let newer = PageFrame::new(FrameSerial::new(3), Size::new(2, 2));
        pages
            .store(1, newer, &[9_u8; 16])
            .expect("the newer page is writable");
        let named = Pane::new(ViewId::new(1), Rect::from_size(Size::new(2, 2)), true)
            .showing(Some(PageFrame::new(FrameSerial::new(2), Size::new(2, 2))));
        assert!(
            textures.refresh(std::slice::from_ref(&named)).is_none(),
            "a newer page is skipped, not reported as a broken frame"
        );
        assert_eq!(
            textures.get(&named).map(ImageSurface::width),
            Some(1),
            "the pane keeps drawing the page it had, scaled into its new rectangle"
        );

        let arrived =
            Pane::new(ViewId::new(1), Rect::from_size(Size::new(2, 2)), true).showing(Some(newer));
        assert!(
            textures.refresh(std::slice::from_ref(&arrived)).is_none(),
            "the state that names the newer frame imports it"
        );
        assert_eq!(
            textures.get(&arrived).map(ImageSurface::width),
            Some(2),
            "and the pane draws the frame that was actually painted"
        );
    }

    #[test]
    fn a_draw_with_no_area_or_a_zero_pane_draws_nothing() {
        // The window's draw function runs while a window is shrunk or closed, and a
        // cairo node with an empty rectangle is one GSK cannot upload (the crash
        // that followed a very long URL: a window wider than the GPU's largest
        // texture).  A zero-size draw and a zero-size pane must leave the surface
        // as it was rather than ask the renderer for an empty image.
        use gtk4::cairo::{Context, Format, ImageSurface};

        let pages = PageSurface::create().expect("a temporary directory is creatable");
        let textures = Textures::new(Some(pages.directory().to_path_buf()));
        let surface = ImageSurface::create(Format::ARgb32, 1, 1).expect("a 1x1 surface");
        let context = Context::new(&surface).expect("a context for the surface");
        let pane = Pane::new(ViewId::new(1), Rect::from_size(Size::new(0, 0)), true);

        draw_page(&context, 0, 0, std::slice::from_ref(&pane), &textures);
        let mut data = [0_u8; 4];
        surface
            .with_data(|pixels| data.copy_from_slice(&pixels[..4]))
            .expect("the surface has pixels");
        assert_eq!(
            data, [0; 4],
            "a draw with no area paints nothing, so the surface is still what it was"
        );

        // A pane with no rectangle is skipped: the background is drawn for the one
        // pixel of area, and no border is stroked for the pane.
        draw_page(&context, 1, 1, std::slice::from_ref(&pane), &textures);
        surface
            .with_data(|pixels| data.copy_from_slice(&pixels[..4]))
            .expect("the surface has pixels");
        assert_eq!(
            data,
            [19, 17, 16, 255],
            "the page area's dark background, and nothing for a zero-size pane"
        );
    }

    #[test]
    fn a_split_shows_distinct_content_only_when_its_panes_name_different_buffers() {
        let pane = |focused: bool, buffer: Option<&str>| {
            Pane::new(ViewId::new(1), Rect::from_size(Size::new(1, 1)), focused)
                .with_buffer(buffer.map(str::to_owned))
        };
        assert!(
            !distinct_content(&[pane(true, Some("b1"))]),
            "one pane is not a split, whatever buffer it names"
        );
        assert!(
            !distinct_content(&[pane(true, Some("b1")), pane(false, Some("b1"))]),
            "two panes showing one buffer are one page looked at twice"
        );
        assert!(
            distinct_content(&[pane(true, Some("b1")), pane(false, Some("b2"))]),
            "two panes naming different buffers are an independent split"
        );
        assert!(
            !distinct_content(&[pane(true, None), pane(false, None)]),
            "a state from before the field draws the neutral ring, not an accent"
        );
        assert!(
            !distinct_content(&[pane(true, Some("b1")), pane(false, None)]),
            "a pane that has not named a buffer does not make the split distinct"
        );
    }
}
