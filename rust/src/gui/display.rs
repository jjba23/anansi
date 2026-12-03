// navigisto -- an Emacs-like browser whose engine is a choice, not a fact
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The display list: what a frame is made of, and how it is painted.
//!
//! The vocabulary is deliberately small -- runs of text, a filled rectangle,
//! a caret, a scrollbar -- because it is the whole of what the browser can
//! ask for.  A page's meaning lives one side of this file and a toolkit's
//! glyphs live the other side of it: nothing here knows that a run of blue
//! underlined text is a link, which is what keeps the reading in Scheme.
//!
//! Geometry is in character cells.  The browser's reader wraps a page at a
//! column and counts a character's place in a line, so one monospace face
//! makes a column a rectangle that a cell width multiplies: the layout the
//! browser computed is the layout that is drawn, to the pixel.

use gtk::cairo;
use gtk::pango;

use crate::json::Json;

/// The space between the page and the window's edge, in pixels.
pub const MARGIN: f64 = 10.0;
/// The width of the scrollbar, in pixels.
pub const BAR: f64 = 6.0;

/// The colours of a frame the browser did not name any for: a soft white on
/// a very dark grey, which is a page a person can read at night.
pub const DEFAULT_BACKGROUND: Color = Color {
    red: 0.106,
    green: 0.125,
    blue: 0.137,
};
pub const DEFAULT_FOREGROUND: Color = Color {
    red: 0.847,
    green: 0.871,
    blue: 0.914,
};

// ---------------------------------------------------------------------------
// Colours
// ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug)]
pub struct Color {
    pub red: f64,
    pub green: f64,
    pub blue: f64,
}

impl Color {
    /// Return the colour `#rrggbb` names, or `None` when the text is not one.
    pub fn parse(text: &str) -> Option<Color> {
        let hex = text.trim().strip_prefix('#')?;
        if hex.len() != 6 {
            return None;
        }
        let byte = |at: usize| u8::from_str_radix(&hex[at..at + 2], 16).ok();
        Some(Color {
            red: byte(0)? as f64 / 255.0,
            green: byte(2)? as f64 / 255.0,
            blue: byte(4)? as f64 / 255.0,
        })
    }

    fn set(&self, cr: &cairo::Context) {
        cr.set_source_rgb(self.red, self.green, self.blue);
    }
}

// ---------------------------------------------------------------------------
// The face a page is drawn in
// ---------------------------------------------------------------------------

/// How big a cell is, and how many of them fit in a window.
///
/// The window measures once and both sides multiply afterwards: a page
/// wrapped at a width the window does not have would be a page with a line
/// hanging off its edge.
#[derive(Clone)]
pub struct Style {
    pub font: pango::FontDescription,
    pub cell_width: f64,
    pub cell_height: f64,
}

impl Style {
    /// Measure FONT in CONTEXT, or answer `None` when it has no width.
    pub fn measure(context: &pango::Context, font: &pango::FontDescription) -> Option<Style> {
        let metrics = context.metrics(Some(font), None);
        let scale = pango::SCALE as f64;
        let cell_width = metrics.approximate_char_width() as f64 / scale;
        let cell_height = metrics.height() as f64 / scale;
        if cell_width <= 0.0 || cell_height <= 0.0 {
            return None;
        }
        Some(Style {
            font: font.clone(),
            cell_width,
            cell_height,
        })
    }

    /// Return how many columns and rows fit in WIDTH and HEIGHT pixels.
    pub fn size_in_cells(&self, width: f64, height: f64) -> (i32, i32) {
        let cols = ((width - 2.0 * MARGIN - BAR) / self.cell_width).floor();
        let rows = ((height - 2.0 * MARGIN) / self.cell_height).floor();
        (cols.max(1.0) as i32, rows.max(1.0) as i32)
    }

    /// Return the size in pixels a window of COLS by ROWS cells asks for.
    pub fn size_in_pixels(&self, cols: f64, rows: f64) -> (i32, i32) {
        (
            (cols * self.cell_width + 2.0 * MARGIN + BAR).round() as i32,
            (rows * self.cell_height + 2.0 * MARGIN).round() as i32,
        )
    }
}

// ---------------------------------------------------------------------------
// The display list
// ---------------------------------------------------------------------------

/// A stretch of a line drawn in one face.
pub struct Run {
    text: String,
    foreground: Color,
    background: Option<Color>,
    bold: bool,
    italic: bool,
    underline: bool,
    strike: bool,
}

/// One thing to paint.  The variants are the whole vocabulary of a frame.
pub enum Op {
    Text {
        col: f64,
        row: f64,
        runs: Vec<Run>,
    },
    Fill {
        col: f64,
        row: f64,
        cols: f64,
        rows: f64,
        color: Color,
    },
    Caret {
        col: f64,
        row: f64,
        color: Color,
    },
    Scrollbar {
        col: f64,
        rows: f64,
        total: f64,
        start: f64,
        visible: f64,
        color: Color,
        track: Color,
    },
}

/// Return the operations PARAMS holds, and the reason when one is not one.
pub fn ops_from(params: &Json, foreground: Color) -> Result<Vec<Op>, String> {
    let items = params.get("ops").and_then(Json::as_arr).unwrap_or(&[]);
    let mut ops = Vec::with_capacity(items.len());
    for item in items {
        let op = match text(item, "kind", "").as_str() {
            "text" => Op::Text {
                col: number(item, "col", 0.0),
                row: number(item, "row", 0.0),
                runs: item
                    .get("runs")
                    .and_then(Json::as_arr)
                    .unwrap_or(&[])
                    .iter()
                    .map(|run| Run {
                        text: text(run, "text", ""),
                        foreground: color(run, "foreground").unwrap_or(foreground),
                        background: color(run, "background"),
                        bold: flag(run, "bold"),
                        italic: flag(run, "italic"),
                        underline: flag(run, "underline"),
                        strike: flag(run, "strike"),
                    })
                    .collect(),
            },
            "fill" => Op::Fill {
                col: number(item, "col", 0.0),
                row: number(item, "row", 0.0),
                cols: number(item, "cols", 1.0),
                rows: number(item, "rows", 1.0),
                color: color(item, "color").unwrap_or(foreground),
            },
            "caret" => Op::Caret {
                col: number(item, "col", 0.0),
                row: number(item, "row", 0.0),
                color: color(item, "color").unwrap_or(foreground),
            },
            "scrollbar" => Op::Scrollbar {
                col: number(item, "col", 0.0),
                rows: number(item, "rows", 1.0),
                total: number(item, "total", 0.0),
                start: number(item, "start", 0.0),
                visible: number(item, "visible", 0.0),
                color: color(item, "color").unwrap_or(foreground),
                track: color(item, "track").unwrap_or(DEFAULT_BACKGROUND),
            },
            other => return Err(format!("no operation named {}", other)),
        };
        ops.push(op);
    }
    Ok(ops)
}

pub fn number(value: &Json, key: &str, default: f64) -> f64 {
    value.get(key).and_then(Json::as_f64).unwrap_or(default)
}

pub fn text(value: &Json, key: &str, default: &str) -> String {
    value
        .get(key)
        .and_then(Json::as_str)
        .unwrap_or(default)
        .to_string()
}

fn flag(value: &Json, key: &str) -> bool {
    matches!(value.get(key), Some(Json::Bool(true)))
}

fn color(value: &Json, key: &str) -> Option<Color> {
    value.get(key).and_then(Json::as_str).and_then(Color::parse)
}

/// Return the colour KEY names in VALUE, or DEFAULT when it names none.
pub fn color_or(value: &Json, key: &str, default: Color) -> Color {
    color(value, key).unwrap_or(default)
}

/// Return the cell a position in a drawing area is in: a click at 26 pixels
/// over and 42 down is the cell two columns in and two rows down, when a cell
/// is 8 by 16 with a margin of 10.
pub fn cell_in(style: &Style, x: f64, y: f64) -> (f64, f64) {
    (
        ((x - MARGIN) / style.cell_width).floor(),
        ((y - MARGIN) / style.cell_height).floor(),
    )
}

// ---------------------------------------------------------------------------
// Painting
// ---------------------------------------------------------------------------

/// Paint OPS on CR, which is WIDTH by HEIGHT pixels, in STYLE.
///
/// The page is clipped to the cells the browser counted, so a run that is
/// one character too wide is cut at the window's edge rather than drawn over
/// the scrollbar: the browser's own wrapping should have prevented it, and a
/// clip is cheaper than trusting it.
pub fn paint(
    cr: &cairo::Context,
    width: f64,
    height: f64,
    style: &Style,
    context: &pango::Context,
    background: Color,
    ops: &[Op],
) {
    background.set(cr);
    cr.rectangle(0.0, 0.0, width, height);
    let _ = cr.fill();

    let (cols, rows) = style.size_in_cells(width, height);
    let layout = pango::Layout::new(context);

    let _ = cr.save();
    cr.rectangle(
        MARGIN,
        MARGIN,
        cols as f64 * style.cell_width,
        rows as f64 * style.cell_height,
    );
    cr.clip();

    for op in ops {
        match op {
            Op::Text { col, row, runs } => {
                let mut x = MARGIN + col * style.cell_width;
                let y = MARGIN + row * style.cell_height;
                for run in runs {
                    let mut description = style.font.clone();
                    if run.bold {
                        description.set_weight(pango::Weight::Bold);
                    }
                    if run.italic {
                        description.set_style(pango::Style::Italic);
                    }
                    layout.set_font_description(Some(&description));
                    layout.set_text(&run.text);
                    // A monospace face makes the advance of a run the count
                    // of its characters: the cell the browser counted in is
                    // the cell that is drawn.
                    let advance = run.text.chars().count() as f64 * style.cell_width;
                    if let Some(background) = run.background {
                        background.set(cr);
                        cr.rectangle(x, y, advance, style.cell_height);
                        let _ = cr.fill();
                    }
                    run.foreground.set(cr);
                    cr.move_to(x, y);
                    pangocairo::functions::show_layout(cr, &layout);
                    if run.underline {
                        rule(cr, x, y + style.cell_height - 1.5, advance);
                    }
                    if run.strike {
                        rule(cr, x, y + style.cell_height * 0.6, advance);
                    }
                    x += advance;
                }
            }
            Op::Fill {
                col,
                row,
                cols,
                rows,
                color,
            } => {
                color.set(cr);
                cr.rectangle(
                    MARGIN + col * style.cell_width,
                    MARGIN + row * style.cell_height,
                    cols * style.cell_width,
                    rows * style.cell_height,
                );
                let _ = cr.fill();
            }
            Op::Caret { col, row, color } => {
                color.set(cr);
                cr.rectangle(
                    MARGIN + col * style.cell_width,
                    MARGIN + row * style.cell_height,
                    2.0,
                    style.cell_height,
                );
                let _ = cr.fill();
            }
            Op::Scrollbar {
                col,
                rows,
                total,
                start,
                visible,
                color,
                track,
            } => {
                let x = MARGIN + col * style.cell_width;
                let y = MARGIN;
                let height = rows * style.cell_height;
                track.set(cr);
                cr.rectangle(x, y, BAR, height);
                let _ = cr.fill();
                // The thumb is the visible part of the page, and it is never
                // shorter than a cell: a scrollbar whose thumb vanished on a
                // long page would be one a person could not find.
                let fraction = if *total > 0.0 {
                    (height * (visible / total)).clamp(style.cell_height, height)
                } else {
                    height
                };
                let travel = (height - fraction).max(0.0);
                let offset = if *total > *visible {
                    travel * (start / (total - visible)).clamp(0.0, 1.0)
                } else {
                    0.0
                };
                color.set(cr);
                cr.rectangle(x, y + offset, BAR, fraction);
                let _ = cr.fill();
            }
        }
    }
    let _ = cr.restore();
}

/// Draw a one-pixel line, in whatever colour is set.
fn rule(cr: &cairo::Context, x: f64, y: f64, width: f64) {
    cr.set_line_width(1.0);
    cr.move_to(x, y);
    cr.line_to(x + width, y);
    let _ = cr.stroke();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_colour_is_its_three_bytes() {
        let color = Color::parse("#ff8000").expect("a colour");
        assert!((color.red - 1.0).abs() < 0.001);
        assert!((color.green - 0.502).abs() < 0.01);
        assert!((color.blue - 0.0).abs() < 0.001);
        assert!(Color::parse("blue").is_none());
        assert!(Color::parse("#ff80").is_none());
    }

    #[test]
    fn a_display_list_is_read_as_runs() {
        let params = crate::json::parse(
            "{\"ops\":[{\"kind\":\"text\",\"col\":2,\"row\":1,\"runs\":[\
             {\"text\":\"hi\",\"foreground\":\"#ffffff\",\"underline\":true}]}]}",
        )
        .expect("a display list");
        let ops = ops_from(&params, DEFAULT_FOREGROUND).expect("ops");
        match &ops[0] {
            Op::Text { col, row, runs } => {
                assert_eq!(*col, 2.0);
                assert_eq!(*row, 1.0);
                assert_eq!(runs[0].text, "hi");
                assert!(runs[0].underline);
                assert!(!runs[0].bold);
            }
            _ => panic!("the operation is a line of text"),
        }
    }

    #[test]
    fn an_operation_this_window_does_not_know_is_a_reason() {
        let params = crate::json::parse("{\"ops\":[{\"kind\":\"glow\"}]}").expect("a display list");
        assert!(ops_from(&params, DEFAULT_FOREGROUND).is_err());
    }

    #[test]
    fn a_position_is_a_cell_of_the_window_it_is_over() {
        let style = Style {
            font: pango::FontDescription::from_string("Monospace 13"),
            cell_width: 8.0,
            cell_height: 16.0,
        };
        assert_eq!(cell_in(&style, 26.0, 42.0), (2.0, 2.0));
        assert_eq!(cell_in(&style, 0.0, 0.0), (-2.0, -1.0));
    }

    #[test]
    fn a_cell_is_a_width_and_a_height_the_window_fits() {
        let style = Style {
            font: pango::FontDescription::from_string("Monospace 13"),
            cell_width: 8.0,
            cell_height: 16.0,
        };
        assert_eq!(style.size_in_cells(826.0, 500.0), (100, 30));
        assert_eq!(style.size_in_pixels(80.0, 24.0), (666, 404));
    }
}
