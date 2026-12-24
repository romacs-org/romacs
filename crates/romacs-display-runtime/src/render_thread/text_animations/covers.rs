//! The text a covering overlay takes out of the frame it is drawn over.
//!
//! What is left is told by the frame's layout, its background and the
//! block covered, none of which moves with the overlay: the last pass's
//! are kept, each under a layout identity of its own, so a mark that goes
//! on turning over an unchanged frame clears nothing again and the frame
//! it is drawn over replays.
use romacs_display_protocol::display_rows::{FrameRow, FrameRows};
use romacs_display_protocol::face::FaceAttributes;
use romacs_display_protocol::types::Color;
use romacs_display_protocol::{FaceId, FrameGlyph, FrameGlyphBuffer, Rect};
use rustc_hash::FxHashSet;
use std::sync::atomic::{AtomicU64, Ordering};

/// A frame with one block of text taken out.
struct Cover {
    /// The layout it was taken out of, itself another's when blocks went
    /// before; its background, which a child's identity does not tell and
    /// which decides what cells go; the window and the block in it.
    of: (u64, Color, u64, Rect),
    rows: FrameRows,
    /// The layout identity of what is left.
    identity: u64,
    /// Whether this pass drew it.
    drawn: bool,
}

/// The covers of the last pass over a window's root and child frames.
#[derive(Default)]
pub(super) struct Covers(Vec<Cover>);

impl Covers {
    /// Begin a pass: a cover the last one did not draw goes.
    pub(super) fn begin_pass(&mut self) {
        self.0.retain_mut(|cover| std::mem::take(&mut cover.drawn));
    }

    /// Take WINDOW's text inside RECT out of FRAME, as last time where that
    /// was from the same frame. One of no known identity stays so.
    pub(super) fn take_out(&mut self, frame: &mut FrameGlyphBuffer, window: u64, rect: Rect) {
        if frame.layout_identity == 0 {
            clear_within_pruned(frame, window, rect);
            return;
        }
        let of = (frame.layout_identity, frame.background, window, rect);
        let at = self.0.iter().position(|cover| cover.of == of).unwrap_or_else(|| {
            clear_within_pruned(frame, window, rect);
            self.0.push(Cover { of, rows: frame.rows.clone(), identity: next_identity(), drawn: true });
            self.0.len() - 1
        });
        let cover = &mut self.0[at];
        cover.drawn = true;
        frame.rows = cover.rows.clone();
        frame.layout_identity = cover.identity;
    }
}

/// An identity no other frame has: layout counts its own up from one, and
/// these are the upper half.
fn next_identity() -> u64 {
    static NEXT: AtomicU64 = AtomicU64::new(1 << 63);
    NEXT.fetch_add(1, Ordering::Relaxed)
}

/// Take WINDOW's text cells inside RECT out of FRAME, pruning to rows whose
/// window and Y-extent intersect RECT without unpacking non-overlapping rows.
pub(super) fn clear_within_pruned(frame: &mut FrameGlyphBuffer, window: u64, rect: Rect) {
    let touched = |row: &FrameRow| row.may_show_text(window, (rect.y, rect.bottom()));
    if !frame.rows.rows().any(touched) {
        return;
    }
    let decorated = FaceAttributes::UNDERLINE | FaceAttributes::OVERLINE | FaceAttributes::STRIKE_THROUGH
        | FaceAttributes::INVERSE | FaceAttributes::BOX;
    let background = frame.background;
    let plain: FxHashSet<FaceId> = frame.faces.iter()
        .filter(|(_, face)| face.background == background && !face.attributes.intersects(decorated))
        .map(|(id, _)| *id)
        .collect();
    let inside = |glyph: &FrameGlyph| match glyph {
        FrameGlyph::Char { slot_id, row_role, x, y, width, height, .. } => {
            row_role.is_text_row() && slot_id.window_id.get().cast_unsigned() == window
                && x + width / 2.0 > rect.x && x + width / 2.0 < rect.right()
                && y + height / 2.0 > rect.y && y + height / 2.0 < rect.bottom()
        }
        _ => false,
    };
    frame.rows.retain_rows(
        touched,
        |glyph| !(inside(glyph) && matches!(glyph, FrameGlyph::Char { face_id, .. } if plain.contains(face_id))),
    );
    frame.rows.update_rows(
        touched,
        |_, glyph| if inside(glyph) && let FrameGlyph::Char { char, .. } = glyph { *char = ' '; },
    );
}
