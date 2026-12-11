//! A frame's glyphs cut into rows: runs of one window's characters,
//! stretches and media whose cells overlap vertically, the visual row that
//! underline, band and box runs keep to (an underline over glyphs of two
//! heights, a CJK fallback taller than its ASCII neighbours). Layout emits
//! a row's glyphs together, so a row is a run of the frame's glyphs.
//!
//! Window backgrounds, borders and fringe bitmaps are drawn apart, every
//! frame: they span rows, or read where they are (a periodic fringe tiles
//! from its absolute row).

use std::ops::Range;

use romacs_display_protocol::frame_glyphs::{FrameGlyph, Glyphs};
use romacs_display_protocol::types::{DisplayWindowId, Rect};

/// One row of a frame.
pub(super) struct Segment {
    /// The frame's glyphs it spans, `direct` ones among them aside.
    pub(super) glyphs: Range<usize>,
    pub(super) window: DisplayWindowId,
    /// The top and bottom of its glyphs' cells.
    pub(super) top: f32,
    pub(super) bottom: f32,
    /// The frame rows every clip of its glyphs lets through.
    pub(super) clip: (f32, f32),
}

impl Segment {
    /// Whether it may hold a glyph in BOUNDS of WINDOW.
    pub(super) fn meets(&self, window: DisplayWindowId, bounds: Rect) -> bool {
        self.window == window && self.top < bounds.y + bounds.height && bounds.y < self.bottom
    }
}

/// Whether GLYPH is drawn apart from the rows, every frame.
pub(super) fn direct(glyph: &FrameGlyph) -> bool {
    matches!(glyph, FrameGlyph::Background { .. } | FrameGlyph::Border { .. } | FrameGlyph::FringeBitmap { .. })
}

/// A frame's rows, and the glyphs drawn apart from them.
pub(super) struct Rows {
    pub(super) segments: Vec<Segment>,
    pub(super) direct: Vec<usize>,
}

/// GLYPHS cut into rows.
pub(super) fn rows(glyphs: &Glyphs) -> Rows {
    let mut out = Rows { segments: Vec::new(), direct: Vec::new() };
    for (at, glyph) in glyphs.iter().enumerate() {
        let Some((window, cell)) = glyph.window_id().zip(cell(glyph)).filter(|_| !direct(glyph)) else {
            out.direct.push(at);
            continue;
        };
        let (top, bottom, clip) = (cell.y, cell.y + cell.height, clip_rows(glyph));
        match out.segments.last_mut() {
            Some(row) if row.window == window && top < row.bottom && bottom >= row.top => {
                row.glyphs.end = at + 1;
                (row.top, row.bottom) = (row.top.min(top), row.bottom.max(bottom));
                row.clip = (row.clip.0.max(clip.0), row.clip.1.min(clip.1));
            }
            _ => out.segments.push(Segment { glyphs: at..at + 1, window, top, bottom, clip }),
        }
    }
    out
}

/// The rows of the frame GLYPH paints in: its box's, an image's, else its cell's.
fn cell(glyph: &FrameGlyph) -> Option<Rect> {
    glyph.box_rect()
}

/// The frame rows GLYPH's clips let it draw in.
fn clip_rows(glyph: &FrameGlyph) -> (f32, f32) {
    let rows = |clip: Option<Rect>| clip.map_or((f32::NEG_INFINITY, f32::INFINITY), |clip| (clip.y, clip.y + clip.height));
    let ink = match glyph {
        FrameGlyph::Char { ink_clip, .. } => *ink_clip,
        _ => None,
    };
    let ((a, b), (c, d)) = (rows(glyph.clip_rect()), rows(ink));
    (a.max(c), b.min(d))
}

/// GLYPH with its clips open top and bottom: drawn so, a row holds all of
/// its ink, to be cut where the row crosses its clips' rows.
pub(super) fn opened(glyph: &FrameGlyph) -> FrameGlyph {
    /// Far past any frame, and exact in f32 when a row's origin is added.
    const OPEN: f32 = 1.0e7;
    let open = |clip: &mut Option<Rect>| {
        if let Some(clip) = clip {
            (clip.y, clip.height) = (-OPEN, 2.0 * OPEN);
        }
    };
    let mut glyph = glyph.clone();
    match &mut glyph {
        FrameGlyph::Char { clip_rect, ink_clip, .. } => {
            open(clip_rect);
            open(ink_clip);
        }
        FrameGlyph::Stretch { clip_rect, .. } | FrameGlyph::Image { clip_rect, .. } | FrameGlyph::Surface { clip_rect, .. } => {
            open(clip_rect);
        }
        FrameGlyph::FringeBitmap { .. } | FrameGlyph::Background { .. } | FrameGlyph::Border { .. } => {}
    }
    glyph
}
