//! Boxes behind stretches of a window's text (the `romacs-block`
//! property). The room they keep free (`rooms.rs`) is all that a row knows
//! of them.
use crate::{BoxRoom, FaceHandle};
use std::ops::Range;

/// How wide a block's box is.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, romacs_snapshot::Snapshot)]
pub enum Extent {
    /// From its left to the text area's right edge less its right inset.
    #[default]
    Full,
    /// As wide as its widest shown row.
    Fit,
    /// A box a row, over the row's part of the text.
    Inline,
}

/// One box behind the text of BYTES, display bytes of the window's text. A
/// window lists its outer blocks before the ones nested in them, whose
/// ranges need no other order.
#[derive(Clone, Debug, PartialEq, romacs_snapshot::Snapshot)]
pub struct Block {
    pub bytes: Range<usize>,
    /// How many blocks it nests in.
    pub depth: u8,
    /// Its background fills the box; its foreground draws the `edge`.
    pub face: Option<FaceHandle>,
    pub edge: bool,
    /// Its foreground colours the bar down the box's left edge.
    pub rail: Option<FaceHandle>,
    pub extent: Extent,
    /// Pixels, as everything below: the corners' radius, the box's left
    /// from the text area's (or its first glyph's), and its right inset.
    pub radius: f32,
    pub left: f32,
    pub inset_right: f32,
    /// How far the box grows past its rows: on each side, then up and
    /// down, over a blank row shown. Negative, how far it stands inside
    /// them.
    pub bleed: (f32, [f32; 2]),
    /// What it keeps free inside its box and around it.
    pub room: BoxRoom,
    /// Where hairlines in the edge's colour go down the whole box, over the
    /// boxes nested in it: from where `left` is measured.
    pub columns: Vec<f32>,
    /// Whose foreground is the hairline along its last row, across the box
    /// it is in; none for none.
    pub rule: Option<FaceHandle>,
    /// The block goes on above the first byte of the window's text, and
    /// below the last.
    pub open: [bool; 2],
    /// Which row or tile it marks as selected (`TextBlock::selected`).
    pub selected: Option<u64>,
}

/// Whether every block of BLOCKS lies on TEXT and names faces a table of
/// FACES has.
#[must_use]
pub fn blocks_fit(blocks: &[Block], text: &str, faces: usize) -> bool {
    blocks.iter().all(|block| {
        let sizes = [block.radius, block.left, block.inset_right, block.bleed.0, block.bleed.1[0], block.bleed.1[1]];
        block.bytes.start < block.bytes.end
            && text.is_char_boundary(block.bytes.start)
            && text.is_char_boundary(block.bytes.end)
            && block.face.into_iter().chain(block.rail).chain(block.rule).all(|face| (face.0 as usize) < faces)
            && sizes.iter().chain(&block.columns).all(|size| size.is_finite())
    })
}
