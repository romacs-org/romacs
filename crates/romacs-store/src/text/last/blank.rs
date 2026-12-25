//! The last blank line, one that starts a paragraph by default. It may be
//! cut by any number of chunks, so what a chunk keeps says what its first
//! and last lines are to those beside it.
use super::{Chunk, Text};
use crate::tree::{Branch, Cover, Summary as _};
use std::ops::Range;

/// What `bidi-paragraph-start-re` makes of a line, or of a part of one: it
/// matches all but `Other`, two form feeds or one beside a space.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Line { Empty, Spaces, Feed, Other }

impl Line {
    const ALL: [Self; 4] = [Self::Empty, Self::Spaces, Self::Feed, Self::Other];

    fn of(bytes: &[u8]) -> Self {
        match bytes {
            [] => Self::Empty,
            [0x0c] => Self::Feed,
            _ if bytes.iter().all(|b| matches!(b, b' ' | b'\t')) => Self::Spaces,
            _ => Self::Other,
        }
    }

    fn then(self, next: Self) -> Self {
        match (self, next) {
            (Self::Empty, line) | (line, Self::Empty) => line,
            (Self::Spaces, Self::Spaces) => Self::Spaces,
            _ => Self::Other,
        }
    }
}

/// The lines of a stretch of text.
#[derive(Clone, Copy)]
enum Lines {
    /// Part of one, without a newline.
    Part(Line),
    /// What is before the first newline and after the last one, and whether
    /// a line between two is blank.
    Whole { head: Line, tail: Line, inside: bool },
}

impl Lines {
    const NONE: Self = Self::Part(Line::Empty);

    /// Those of BYTES, whose chunk HAS a blank one inside or not.
    fn of(bytes: &[u8], has: bool) -> Self {
        let (Some(first), Some(last)) = (memchr::memchr(b'\n', bytes), memchr::memrchr(b'\n', bytes)) else {
            return Self::Part(Line::of(bytes));
        };
        Self::Whole { head: Line::of(&bytes[..first]), tail: Line::of(&bytes[last + 1..]), inside: has && last_inside(bytes).is_some() }
    }

    fn inside(self) -> bool { matches!(self, Self::Whole { inside: true, .. }) }

    /// Whether a blank line runs from here into NEXT and ends there.
    fn ends(self, next: Self) -> bool {
        matches!((self, next), (Self::Whole { tail, .. }, Self::Whole { head, .. }) if tail.then(head) != Line::Other)
    }

    fn then(self, next: Self) -> Self {
        match (self, next) {
            (Self::Part(line), Self::Part(more)) => Self::Part(line.then(more)),
            (Self::Part(line), Self::Whole { head, tail, inside }) => Self::Whole { head: line.then(head), tail, inside },
            (Self::Whole { head, tail, inside }, Self::Part(line)) => Self::Whole { head, tail: tail.then(line), inside },
            (Self::Whole { head, inside, .. }, Self::Whole { tail, .. }) =>
                Self::Whole { head, tail, inside: inside || next.inside() || self.ends(next) },
        }
    }

    /// Never zero.
    fn pack(self) -> u8 {
        match self {
            Self::Part(line) => 0x40 | line as u8,
            Self::Whole { head, tail, inside } => 0x80 | u8::from(inside) << 4 | (head as u8) << 2 | tail as u8,
        }
    }

    fn unpack(kept: u8) -> Self {
        let line = |shift: u8| Line::ALL[usize::from(kept >> shift & 3)];
        if kept & 0x80 == 0 { Self::Part(line(0)) } else { Self::Whole { head: line(2), tail: line(0), inside: kept & 0x10 != 0 } }
    }
}

/// The newline that ends the last blank line after another newline.
fn last_inside(bytes: &[u8]) -> Option<usize> {
    let mut newlines = memchr::memrchr_iter(b'\n', bytes);
    let mut end = newlines.next()?;
    for start in newlines {
        if Line::of(&bytes[start + 1..end]) != Line::Other { return Some(end); }
        end = start;
    }
    None
}

fn chunk_lines(chunk: &Chunk, before_scan: &impl Fn(usize) -> bool) -> Option<Lines> {
    chunk.kept.lines.get(|| before_scan(chunk.raw_len()).then(|| Lines::of(chunk.raw_slice(), true).pack())).map(Lines::unpack)
}

fn subtree_lines(node: &Branch<'_, Chunk>, before_scan: &impl Fn(usize) -> bool) -> Option<Lines> {
    node.summary().kept.lines.get(|| {
        let side = |side: &Option<Branch<'_, Chunk>>| side.as_ref().map_or(Some(Lines::NONE), |node| subtree_lines(node, before_scan));
        let [left, right] = node.sides();
        Some(side(&left)?.then(chunk_lines(node.item(), before_scan)?).then(side(&right)?).pack())
    }).map(Lines::unpack)
}

/// A search back over parts of the text. AFTER is what it has passed: no
/// blank line with a newline on both sides.
struct Back<S> { after: Lines, before_scan: S }

impl<S: Fn(usize) -> bool> Back<S> {
    /// Whether a blank line crosses the end of the part before, or is inside
    /// it: `inside` finds that one.
    fn part(&mut self, lines: Lines, len: usize, inside: impl FnOnce(&mut Self) -> Option<usize>) -> Option<usize> {
        if lines.ends(self.after) { return Some(len); }
        if lines.inside() { return inside(self); }
        self.after = lines.then(self.after);
        Some(0)
    }

    fn chunk(&mut self, chunk: &Chunk, part: Range<usize>) -> Option<usize> {
        let (low, high) = chunk.raw_range_of_gnu(part.clone());
        let bytes = &chunk.raw_slice()[low..high];
        let mut lines = chunk_lines(chunk, &self.before_scan)?;
        if part.len() < chunk.gnu_len() {
            lines = (self.before_scan)(bytes.len()).then(|| Lines::of(bytes, lines.inside()))?;
        }
        self.part(lines, part.len(), |_| last_inside(bytes).map(|at| chunk.gnu_offset(low + at) - part.start))
    }

    fn subtree(&mut self, node: &Branch<'_, Chunk>) -> Option<usize> {
        let lines = subtree_lines(node, &self.before_scan)?;
        self.part(lines, node.summary().len(), |back| {
            let ([left, right], chunk) = (node.sides(), node.item());
            let before = left.as_ref().map_or(0, |left| left.summary().len());
            let after = before + chunk.gnu_len();
            if let Some(right) = right {
                let at = back.subtree(&right)?;
                if at > 0 { return Some(after + at); }
            }
            match back.chunk(chunk, 0..chunk.gnu_len())? {
                0 => left.map_or(Some(0), |left| back.subtree(&left)),
                at => Some(before + at),
            }
        })
    }
}

impl Text {
    /// A place in the last blank line of RANGE, else RANGE's start. A blank
    /// one has a newline of RANGE on both sides and between them only spaces
    /// and tabs, one form feed or nothing.
    /// None is no answer, `before_scan` as in [`Self::free_of_rtl`].
    #[must_use]
    pub fn last_blank(&self, range: Range<usize>, before_scan: impl Fn(usize) -> bool) -> Option<usize> {
        let start = range.start;
        let mut back = Back { after: Lines::NONE, before_scan };
        for (at, part) in self.parts(range)?.into_iter().rev() {
            let found = match part {
                Cover::Whole(node) => back.subtree(&node)?,
                Cover::Item(node, local) => back.chunk(node.item(), local)?,
            };
            if found > 0 { return Some(at + found); }
        }
        Some(start)
    }
}
