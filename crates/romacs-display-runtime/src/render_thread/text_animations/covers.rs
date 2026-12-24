//! The text covering overlays take out of the frame they are drawn over.
//!
//! What is left is told by the frame's layout, its background and what
//! places each block, none of which moves with the overlays: the last
//! pass's is kept, one a frame, under a layout identity of its own, so
//! marks that go on turning over an unchanged frame read and clear nothing
//! again and the frame they are drawn over replays.
use romacs_display_protocol::display_rows::{FrameRow, FrameRows};
use romacs_display_protocol::face::FaceAttributes;
use romacs_display_protocol::text_animation::{Block, TextAnimation};
use romacs_display_protocol::types::{Color, DisplayFrameId};
use romacs_display_protocol::{FaceId, FrameGlyph, FrameGlyphBuffer, Rect};
use rustc_hash::FxHashSet;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

/// What decides where a frame lays an animation's block
/// (`TextAnimation::anchored_block`), and whether the text there goes.
#[derive(PartialEq)]
struct Ask {
    window: u64,
    rise: Option<(f32, f32)>,
    row_byte: Option<u32>,
    size: (u32, u32),
    covers: bool,
}

impl Ask {
    fn of(animation: &TextAnimation) -> Self {
        let &TextAnimation { window, rise, row_byte, cols, rows, ref kind, .. } = animation;
        Self { window, rise, row_byte, size: (cols, rows), covers: kind.covers() }
    }
}

/// A frame under its overlays.
pub(super) struct Under {
    /// Each overlay's block, None where the frame does not show it.
    pub(super) blocks: Vec<Option<Block>>,
    /// The frame's rows without the text covered and their layout identity,
    /// 0 where the frame had none; None where none was covered.
    pub(super) left: Option<(FrameRows, u64)>,
}

/// What the last pass drew over one frame.
struct Kept {
    frame: DisplayFrameId,
    /// The frame's layout, and its background, which a child's identity
    /// does not tell and which decides what cells go.
    source: (u64, Color),
    asks: Vec<Ask>,
    under: Arc<Under>,
    /// Whether this pass drew it.
    drawn: bool,
}

impl Kept {
    /// The blocks taken out, in order.
    fn covered(&self) -> impl Iterator<Item = (u64, Rect)> {
        covered(&self.asks, &self.under.blocks)
    }
}

/// The covers of the last pass over a window's root and child frames.
#[derive(Default)]
pub(super) struct Covers(Vec<Kept>);

impl Covers {
    /// Begin a pass: a frame the last one did not draw goes.
    pub(super) fn begin_pass(&mut self) {
        self.0.retain_mut(|kept| std::mem::take(&mut kept.drawn));
    }

    /// FRAME under OVERLAID, each placed over what those before it left: as
    /// last time where FRAME and what places them are the same. Nothing is
    /// kept of a frame of no known identity.
    pub(super) fn under(&mut self, frame: &FrameGlyphBuffer, overlaid: &[&TextAnimation]) -> Arc<Under> {
        if frame.layout_identity == 0 {
            return Arc::new(take_out(frame, overlaid));
        }
        let (id, source) = (frame.frame_placement.frame(), (frame.layout_identity, frame.background));
        let last = self.0.iter().position(|kept| kept.frame == id).map(|at| self.0.swap_remove(at))
            .filter(|kept| kept.source == source);
        let mut kept = match last {
            Some(kept) if kept.asks.len() == overlaid.len() && kept.asks.iter().zip(overlaid).all(|(ask, now)| *ask == Ask::of(now)) => kept,
            last => fresh(frame, overlaid, last.as_ref()),
        };
        kept.drawn = true;
        let under = kept.under.clone();
        self.0.push(kept);
        under
    }
}

/// FRAME under OVERLAID, computed. What is left keeps LAST's identity where
/// the same blocks went from the same frame: a flash over them came or went.
fn fresh(frame: &FrameGlyphBuffer, overlaid: &[&TextAnimation], last: Option<&Kept>) -> Kept {
    let asks: Vec<Ask> = overlaid.iter().map(|animation| Ask::of(animation)).collect();
    let mut under = take_out(frame, overlaid);
    if let Some((_, identity)) = &mut under.left {
        *identity = last.filter(|last| last.covered().eq(covered(&asks, &under.blocks)))
            .and_then(|last| last.under.left.as_ref())
            .map_or_else(next_identity, |(_, identity)| *identity);
    }
    Kept {
        frame: frame.frame_placement.frame(),
        source: (frame.layout_identity, frame.background),
        asks,
        under: Arc::new(under),
        drawn: true,
    }
}

/// The window and block of each of ASKS that covers its text.
fn covered(asks: &[Ask], blocks: &[Option<Block>]) -> impl Iterator<Item = (u64, Rect)> {
    asks.iter().zip(blocks).filter(|(ask, _)| ask.covers)
        .filter_map(|(ask, block)| block.map(|(rect, ..)| (ask.window, rect)))
}

/// Place OVERLAID over FRAME one after the other, taking out the text each
/// covers: one whose anchor went under another is not shown.
fn take_out(frame: &FrameGlyphBuffer, overlaid: &[&TextAnimation]) -> Under {
    let mut left: Option<FrameGlyphBuffer> = None;
    let blocks = overlaid.iter().map(|animation| {
        let block = animation.anchored_block(left.as_ref().unwrap_or(frame))?;
        if animation.kind.covers() {
            clear_within_pruned(left.get_or_insert_with(|| frame.clone()), animation.window, block.0);
        }
        Some(block)
    }).collect();
    Under { blocks, left: left.map(|frame| (frame.rows, 0)) }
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
