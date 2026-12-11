//! A row's glyphs frozen once, when its line's cache keeps them
//! (`DisplayRow`), and placed in each frame that shows the row
//! (`PlacedRow`): the frame takes the row with one count, never a copy of
//! its glyphs. What depends on where the row is shown is the placement's:
//! its origin, its clips, and the face ids its line's faces have in this
//! frame's table (`Ids`).

use std::sync::Arc;

use crate::faces::Fonts;
use crate::ink;
use crate::line::LineText;
use crate::wrap::{Fill, Ink, Op};
use romacs_display_protocol::display_rows::{DisplayRow, INKS_PER_SLOT, PlacedRow, RowExtra, RowGlyph, RowKind};
use romacs_display_protocol::frame_glyphs::{FrameGlyphBuilder, GlyphRowRole};
use romacs_display_protocol::image::ImageSourceRect;
use romacs_display_protocol::{BoxVerticalEdges, Color, DisplayWindowId, FaceId, ImageId, Rect, SurfaceId};

/// The face ids a window's table takes in its frame: BASE its first, LEN
/// its length.
#[derive(Clone, Copy)]
pub(crate) struct Ids {
    pub(crate) base: u32,
    pub(crate) len: u32,
}

impl Ids {
    /// The id INK names: the face at its slot's table index (SLOTS), or
    /// that face's digit or box-line face, published above the table's
    /// band copies.
    fn of(self, ink: Ink, slots: &[u32]) -> FaceId {
        let derived = self.base + 3 * self.len;
        match ink {
            Ink::Face(slot) => FaceId::new(self.base + slots[slot as usize]),
            Ink::Digits(slot) => FaceId::new(derived + 2 * slots[slot as usize]),
            Ink::Line(slot) => FaceId::new(derived + 2 * slots[slot as usize] + 1),
        }
    }

    /// Each ink's face id for a line whose slots are at the table indexes
    /// SLOTS, in `RowGlyph::ink` order.
    fn palette(self, slots: &[u32]) -> Arc<[FaceId]> {
        (0..slots.len()).filter_map(|slot| u16::try_from(slot).ok())
            .flat_map(|slot| [Ink::Face(slot), Ink::Digits(slot), Ink::Line(slot)])
            .map(|ink| self.of(ink, slots)).collect()
    }
}

/// INK's index in its row's palette.
fn ink_index(ink: Ink) -> u16 {
    let (slot, kind) = match ink {
        Ink::Face(slot) => (slot, 0),
        Ink::Digits(slot) => (slot, 1),
        Ink::Line(slot) => (slot, 2),
    };
    slot.saturating_mul(INKS_PER_SLOT).saturating_add(kind)
}

/// A frozen glyph of no extra but KIND's.
fn frozen(kind: RowKind, (x, y, dy): (f32, f32, f32), (width, height, ascent): (f32, f32, f32), ink: Ink) -> RowGlyph {
    RowGlyph { x, y, dy, width, height, ascent, ch: 0, byte: RowGlyph::NO_BYTE, ink: ink_index(ink), kind, edges: BoxVerticalEdges::Both }
}

/// OPS, a row of LINE's glyphs, frozen: each stretch's fill as LINE's
/// faces paint it.
pub(crate) fn freeze(ops: &[Op], line: &LineText) -> DisplayRow {
    let fill = |fill: Fill| match fill {
        Fill::Background(slot) => line.faces[slot as usize].background,
        Fill::Foreground(slot) => line.faces[slot as usize].foreground,
        Fill::Pixel(pixel) => Color::from_pixel(pixel),
    };
    let mut extras = Vec::new();
    let mut extra = |extra: RowExtra| { extras.push(extra); u32::try_from(extras.len() - 1).unwrap_or(u32::MAX) };
    let glyphs = ops.iter().map(|op| match op {
        Op::Char { ch, x, y, dy, width, height, ascent, ink, edges, byte } => RowGlyph {
            ch: u32::from(*ch), byte: byte.unwrap_or(RowGlyph::NO_BYTE), edges: *edges,
            ..frozen(RowKind::Char, (*x, *y, *dy), (*width, *height, *ascent), *ink)
        },
        Op::Composed { text, ch, x, dy, width, height, ascent, slot, edges, byte } => RowGlyph {
            ch: extra(RowExtra::Composed { text: text.clone(), base: *ch }), byte: byte.unwrap_or(RowGlyph::NO_BYTE), edges: *edges,
            ..frozen(RowKind::Composed, (*x, 0.0, *dy), (*width, *height, *ascent), Ink::Face(*slot))
        },
        Op::Stretch { x, y, dy, width, height, fill: colour, ink, edges, tree, rule } => RowGlyph {
            ch: extra(RowExtra::Stretch { bg: fill(*colour), tree: tree.clone(), rule: *rule }), edges: *edges,
            ..frozen(RowKind::Stretch, (*x, *y, *dy), (*width, *height, 0.0), *ink)
        },
        Op::Image { image, x, y, dy, width, height, source, slot, face } => {
            let source = ImageSourceRect::new(source[0], source[1], source[2], source[3]).unwrap_or(ImageSourceRect::FULL);
            RowGlyph { ch: extra(RowExtra::Image { image: ImageId::new(*image), source, slot: *slot }),
                ..frozen(RowKind::Image, (*x, *y, *dy), (*width, *height, 0.0), Ink::Face(*face)) }
        }
        Op::Surface { surface, x, y, dy, width, height, face } => RowGlyph {
            ch: extra(RowExtra::Surface(SurfaceId::new(*surface))),
            ..frozen(RowKind::Surface, (*x, *y, *dy), (*width, *height, 0.0), Ink::Face(*face))
        },
    }).collect();
    DisplayRow::new(glyphs, extras)
}

/// Where a window's text rows are placed: its window, its text area and
/// the room its ink may take beside it, and its faces' ids.
pub(crate) struct Window {
    pub(crate) id: DisplayWindowId,
    pub(crate) area: Rect,
    pub(crate) room: ink::Room,
    pub(crate) ids: Ids,
}

/// Place ROW, a line's row whose slots are at the table indexes SLOTS, in
/// FRAME with its origin at ORIGIN in WINDOW's text area, its ink cut on
/// the left when SCROLLED and on the right when TRUNCATED; its composed
/// sequences' glyphs published through FONTS.
pub(crate) fn place(frame: &mut FrameGlyphBuilder<'_>, (row, slots): (&Arc<DisplayRow>, &[u32]), (origin, scrolled, truncated): ((f32, f32), bool, bool),
                    window: &Window, fonts: &mut Fonts<'_>) {
    let palette = window.ids.palette(slots);
    // Only characters ink under it: a row of none has none.
    let mut chars = row.glyphs.iter().filter(|glyph| matches!(glyph.kind, RowKind::Char | RowKind::Composed)).peekable();
    let ink_clip = chars.peek().is_some()
        .then(|| ink::widened(window.area, window.room, (scrolled, truncated), chars.map(|glyph| (origin.0 + glyph.x, glyph.width))))
        .flatten();
    let placed = PlacedRow { origin, window: window.id, role: GlyphRowRole::Text, clip: Some(window.area), ink_clip,
        cell: (frame.char_width, frame.char_height), palette, row: Arc::clone(row) };
    if row.flags.composed && let Some(resolver) = fonts.resolver() {
        for glyph in placed.row.glyphs.iter().filter(|glyph| glyph.kind == RowKind::Composed) {
            if let Some(RowExtra::Composed { text, .. }) = placed.row.extra(glyph) {
                crate::publish_selected_glyph(frame, resolver, placed.face(glyph), text);
            }
        }
    }
    frame.place_row(placed);
}
