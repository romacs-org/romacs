//! A block with `:motion selection`: the box of a list's selected row,
//! which leaves a tail as it moves. An overlay's is read apart from the
//! text's other blocks and lies over the card of its row, where any other
//! overlay's hides that.
use super::{Members, Open, Reader, Result, ShownText, Value, Vm};
use crate::properties::Key;
use romacs_layout_input::{Block, Slide};
use std::ops::Range;

impl Vm {
    /// Whether VALUE, an overlay's, is the box of a selection.
    pub(super) fn selects(&self, value: Value) -> bool {
        let plist = self.cons_pair_if(value).filter(|(car, _)| *car == Key::ROMACS_BLOCK.symbol());
        plist.and_then(|(_, plist)| self.list_values(plist).ok()).is_some_and(|plist| self.moves(&self.block_members(&plist)))
    }

    /// Whether a block of MEMBERS moves: a word but `selection` says nothing.
    fn moves(&self, members: &Members) -> bool {
        let [.., motion] = members;
        motion.and_then(|motion| self.block_symbol(motion)) == Some("selection")
    }

    /// What the box of MEMBERS in READER's window is on, when it leaves a
    /// tail: the theme may want none, and a row with no id is not told from
    /// another.
    pub(super) fn block_slide(&mut self, reader: &Reader, members: &Members) -> Result<Option<Slide>> {
        let Some(id) = members[0].filter(|_| self.moves(members)) else { return Ok(None) };
        let root = self.top_frame(self.window(reader.window)?.frame);
        let Some(tail) = self.frame_style(root)?.selection else { return Ok(None) };
        let ids = self.assign_busy_buffer_id(reader.buffer).zip(self.public_sxhash::<false>(id));
        Ok(ids.map(|(buffer, row)| Slide { buffer, row, tail, across: false }))
    }

    /// Put the boxes of the selections on SHOWN's text among FOUND, its
    /// other blocks: each as deep as the innermost that holds its rows, over
    /// that one's fill and under its edge and rail, and under the chips in
    /// them.
    pub(super) fn selections(&mut self, reader: &mut Reader, found: &mut Vec<Open>, shown: &mut ShownText) -> Result<()> {
        let range = shown.range.clone();
        let mut asked = self.overlay_values_in(reader.buffer, range.clone(), Key::ROMACS_BLOCK.symbol(), reader.window, reader.mask)?;
        asked.retain(|(value, _)| self.selects(*value));
        for (value, span) in asked {
            let Some(mut look) = self.block_level(reader, value, shown)?.look else { continue };
            look.open = [
                span.start < range.start && self.seen_before(reader, range.start)?.is_some_and(|at| at >= span.start),
                range.end < span.end && self.seen_from(reader, range.end)?.is_some_and(|at| at < span.end),
            ];
            place(found, span.start.max(range.start)..span.end.min(range.end), look);
        }
        Ok(())
    }
}

/// Put LOOK, a selection over BYTES, into FOUND.
fn place(found: &mut Vec<Open>, bytes: Range<usize>, look: Block) {
    // A card may leave out the newline a selection takes.
    let holds = |open: &Open| open.bytes.start <= bytes.start && bytes.end <= open.bytes.end + 1;
    let (at, depth) = found.iter().rposition(holds).map_or((0, 0), |at| (at + 1, found[at].depth));
    found.insert(at, Open { depth, bytes, look });
}
