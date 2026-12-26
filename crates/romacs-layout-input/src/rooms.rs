//! The room boxes keep free around their text (`:pad` and `:gap` of the
//! `romacs-block` property), as the lines of a text have it.
use crate::{Block, Extent, Spacing};

/// Pixels at the four sides of a box or a line.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, romacs_snapshot::Snapshot)]
pub struct Sides {
    pub left: u16,
    pub top: u16,
    pub right: u16,
    pub bottom: u16,
}

impl Sides {
    #[must_use]
    #[inline]
    pub const fn is_none(self) -> bool { self.left | self.top | self.right | self.bottom == 0 }

    /// What a row of a line with these sides has over its glyphs and under
    /// them: the line's FIRST has the top, and its LAST the bottom.
    #[must_use]
    pub fn ends(self, first: bool, last: bool) -> (f32, f32) {
        (if first { f32::from(self.top) } else { 0.0 }, if last { f32::from(self.bottom) } else { 0.0 })
    }

    /// These sides in a row FREE pixels wide but for a cell of its text, so
    /// that the cell is left: the left side has its part first. Every line laid
    /// out asks, and most have none.
    #[must_use]
    #[inline]
    pub fn within(self, free: f32) -> Self {
        if self.left | self.right == 0 { self } else { self.cut(free) }
    }

    #[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "a float is cut to a side's range, as a side is to what is free")]
    fn cut(self, free: f32) -> Self {
        let left = self.left.min(free as u16);
        Self { left, right: self.right.min((free - f32::from(left)) as u16), ..self }
    }

    fn with(self, other: Self, join: impl Fn(u16, u16) -> u16) -> Self {
        Self {
            left: join(self.left, other.left), top: join(self.top, other.top),
            right: join(self.right, other.right), bottom: join(self.bottom, other.bottom),
        }
    }

    fn and(self, other: Self) -> Self { self.with(other, u16::saturating_add) }
}

/// The room a box has: PAD inside its edge, GAP outside it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, romacs_snapshot::Snapshot)]
pub struct BoxRoom { pub pad: Sides, pub gap: Sides }

/// The room of a line: what each of its glyphs has, and what the line has
/// beside its rows, over its first and under its last.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Room { pub spacing: Spacing, pub sides: Sides }

/// The room a text's lines have for the boxes on them. Boxes nested in one
/// another add theirs up; of two that meet, the larger gap counts.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Rooms {
    /// Lines by their first bytes, each with the sides it and the lines up to
    /// the next have.
    lines: Vec<(usize, Sides)>,
    /// How far each block's box stands inside its rows.
    outside: Vec<Sides>,
}

/// No line has room.
pub static NO_ROOMS: Rooms = Rooms { lines: vec![], outside: vec![] };

/// A block of whole lines: its number, and the first bytes of its first line,
/// of the one after that, of its last line, and of the one after that.
struct Lined<'a> { at: usize, block: &'a Block, first: usize, second: usize, last: usize, after: usize }

impl Lined<'_> {
    fn opens(&self, line: usize) -> bool { self.first == line && !self.block.open[0] }
    fn closes(&self, line: usize) -> bool { self.last == line && !self.block.open[1] }

    /// The room it adds to LINE, one of its own.
    fn adds(&self, line: usize) -> Sides {
        let both = self.block.room.pad.and(self.block.room.gap);
        self.at_line(line, both)
    }

    /// SIDES, less the top and the bottom that LINE does not have.
    fn at_line(&self, line: usize, sides: Sides) -> Sides {
        Sides { top: if self.opens(line) { sides.top } else { 0 }, bottom: if self.closes(line) { sides.bottom } else { 0 }, ..sides }
    }
}

impl Rooms {
    /// The room BLOCKS keep in the lines of TEXT.
    #[must_use]
    pub fn of(blocks: &[Block], text: &str) -> Self {
        let has_room = |block: &Block| block.extent != Extent::Inline && block.room != BoxRoom::default();
        if !blocks.iter().any(has_room) { return Self::default(); }
        let mut lined: Vec<_> = blocks.iter().enumerate().filter(|(_, block)| block.extent != Extent::Inline)
            .map(|(at, block)| lined(at, block, text)).collect();
        lined.sort_by_key(|block| block.first);
        let mut starts: Vec<_> = lined.iter().flat_map(|block| [block.first, block.second, block.last, block.after]).collect();
        starts.sort_unstable();
        starts.dedup();
        let mut rooms = Self { lines: Vec::with_capacity(starts.len()), outside: vec![Sides::default(); blocks.len()] };
        let (mut to_come, mut on) = (lined.iter().peekable(), Vec::<&Lined>::new());
        for line in starts {
            let (ended, mut here): (Vec<_>, Vec<_>) = on.drain(..).partition(|block| block.after <= line);
            while let Some(block) = to_come.next_if(|block| block.first <= line) { here.push(block); }
            let shared = shared_gap(&ended, &here, line);
            let less = |mut sides: Sides| { sides.top = sides.top.saturating_sub(shared); sides };
            rooms.lines.push((line, less(added(&here, line, u8::MAX))));
            for block in here.iter().filter(|block| block.first == line || block.last == line) {
                let outside = less(added(&here, line, block.block.depth).and(block.at_line(line, block.block.room.gap)));
                let kept = &mut rooms.outside[block.at];
                // A block has its sides on any of its lines, its top on the first alone.
                *kept = kept.with(outside, u16::max);
            }
            on = here;
        }
        rooms
    }

    /// The room beside, over and under the line that holds BYTE.
    #[must_use]
    #[inline]
    pub fn at(&self, byte: usize) -> Sides { if self.is_empty() { Sides::default() } else { self.found(byte) } }

    fn found(&self, byte: usize) -> Sides {
        let at = self.lines.partition_point(|&(line, _)| line <= byte);
        at.checked_sub(1).map_or_else(Sides::default, |at| self.lines[at].1)
    }

    /// How far block AT's box stands inside its rows, for the gaps around it
    /// and the room of the boxes it is in.
    #[must_use]
    pub fn outside(&self, at: usize) -> Sides { self.outside.get(at).copied().unwrap_or_default() }

    #[must_use]
    #[inline]
    pub fn is_empty(&self) -> bool { self.lines.is_empty() }
}

fn lined<'a>(at: usize, block: &'a Block, text: &str) -> Lined<'a> {
    let bytes = text.as_bytes();
    let line_start = |at: usize| memchr::memrchr(b'\n', &bytes[..at]).map_or(0, |newline| newline + 1);
    let next_line = |at: usize| memchr::memchr(b'\n', &bytes[at..]).map_or(bytes.len() + 1, |newline| at + newline + 1);
    let end = block.bytes.end - 1;
    Lined { at, block, first: line_start(block.bytes.start), second: next_line(block.bytes.start), last: line_start(end), after: next_line(end) }
}

/// The room those of BLOCKS that nest less than DEPTH add to LINE: the most
/// of any at each depth, as two may share a line.
fn added(blocks: &[&Lined], line: usize, depth: u8) -> Sides {
    let mut nested: Vec<(u8, Sides)> = vec![];
    for block in blocks.iter().filter(|block| block.block.depth < depth) {
        let adds = block.adds(line);
        match nested.iter_mut().find(|(depth, _)| *depth == block.block.depth) {
            Some((_, most)) => *most = most.with(adds, u16::max),
            None => nested.push((block.block.depth, adds)),
        }
    }
    nested.into_iter().fold(Sides::default(), |all, (_, sides)| all.and(sides))
}

/// What the gap under the ENDED blocks and the one over those of HERE that
/// open at LINE have in common, side by side in one block or in none.
fn shared_gap(ended: &[&Lined], here: &[&Lined], line: usize) -> u16 {
    let outermost = |blocks: &mut dyn Iterator<Item = (u8, u16)>| blocks.min_by_key(|&(depth, gap)| (depth, std::cmp::Reverse(gap)));
    let under = outermost(&mut ended.iter().filter(|block| !block.block.open[1]).map(|block| (block.block.depth, block.block.room.gap.bottom)));
    let over = outermost(&mut here.iter().filter(|block| block.opens(line)).map(|block| (block.block.depth, block.block.room.gap.top)));
    match (under, over) {
        (Some((a, under)), Some((b, over))) if a == b => under.min(over),
        _ => 0,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn block(bytes: std::ops::Range<usize>, depth: u8, room: BoxRoom) -> Block {
        Block { bytes, depth, room, face: None, edge: false, rail: None, extent: Extent::Full, radius: 0.0, left: 0.0, inset_right: 0.0,
            bleed: (0.0, [0.0; 2]), columns: vec![], rule: None, open: [false; 2], selected: None }
    }

    fn pad(side: u16) -> BoxRoom { BoxRoom { pad: Sides { left: side, top: side, right: side, bottom: side }, ..BoxRoom::default() } }

    #[test]
    fn a_line_has_the_room_of_every_box_on_it() {
        let text = "a\nbb\nbb\nbb\nc\nd";
        // Lines b in one box, the middle of them in one inside it.
        let blocks = [block(2..11, 0, pad(8)), block(5..8, 1, pad(3))];
        let rooms = Rooms::of(&blocks, text);
        let sides = |left, top, right, bottom| Sides { left, top, right, bottom };
        let expected = [(0, sides(0, 0, 0, 0)), (2, sides(8, 8, 8, 0)), (5, sides(11, 3, 11, 3)), (8, sides(8, 0, 8, 8)), (11, sides(0, 0, 0, 0)), (13, sides(0, 0, 0, 0))];
        for (line, sides) in expected { assert_eq!((rooms.at(line), rooms.at(line + 1)), (sides, sides), "line at {line}"); }
        assert_eq!((rooms.outside(0), rooms.outside(1)), (sides(0, 0, 0, 0), sides(8, 0, 8, 0)));
    }

    #[test]
    fn a_box_cut_by_the_window_has_no_room_where_it_goes_on() {
        let blocks = [Block { open: [true, false], ..block(0..4, 0, pad(8)) }];
        assert_eq!(Rooms::of(&blocks, "a\nb\n").at(0), Sides { left: 8, top: 0, right: 8, bottom: 0 });
        assert_eq!(Rooms::of(&blocks, "a\nb\n").at(2), Sides { left: 8, top: 0, right: 8, bottom: 8 });
        assert_eq!(Rooms::of(&blocks, "a\nb\n").at(4), Sides::default());
    }
}
