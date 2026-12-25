//! Whether text can turn a paragraph right to left, kept per chunk.
//!
//! UAX#9 takes a paragraph's direction from its first strong character, so
//! only a line that opens with a right-to-left one can turn it. What a run
//! of text does to an unfinished line before it is a function of three
//! states, which composes over chunks and subtrees. An edit forgets one
//! chunk's answer and those above it. Every doubt counts as right to left.
use super::{Chunk, Text};
use crate::chunk::BLOCK_BYTES;
use crate::tree::{Branch, Cover, Item as _};
use std::ops::Range;
use unicode_bidi::{BidiClass, bidi_class};

/// What a line has shown so far.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Line {
    /// Nothing strong.
    Open = 0,
    /// A left-to-right letter: nothing after it matters.
    Settled = 1,
    /// An isolate first, whose contents do not count: no letter settles it.
    Isolated = 2,
    /// It, or a line before it, can open right to left.
    Right = 3,
}

/// The line each state becomes after some text, and whether that text holds
/// anything right to left at all.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
struct Opening {
    after: [Line; 3],
    right: bool,
}

const NOTHING: Opening = Opening { after: [Line::Open, Line::Settled, Line::Isolated], right: false };
const UNKNOWN: Opening = Opening { after: [Line::Right; 3], right: true };

impl Opening {
    fn follow(self, line: Line) -> Line {
        if line == Line::Right { line } else { self.after[line as usize] }
    }

    fn then(self, next: Self) -> Self {
        Self { after: self.after.map(|line| next.follow(line)), right: self.right || next.right }
    }

    /// Two bits a state, one for `right`, and the top one: never zero.
    fn pack(self) -> u8 {
        let [open, settled, isolated] = self.after.map(|line| line as u8);
        open | settled << 2 | isolated << 4 | u8::from(self.right) << 6 | 0x80
    }

    fn unpack(kept: u8) -> Self {
        let line = |shift: u8| [Line::Open, Line::Settled, Line::Isolated, Line::Right][usize::from(kept >> shift & 3)];
        Self { after: [line(0), line(2), line(4)], right: kept & 0x40 != 0 }
    }
}

/// A right-to-left letter, or a mark, embedding, override or isolate that
/// makes text run that way.
fn right_to_left(class: BidiClass) -> bool {
    matches!(class, BidiClass::R | BidiClass::AL | BidiClass::RLE | BidiClass::RLO | BidiClass::RLI)
}

/// Whether any character of TEXT is [`right_to_left`]. Only a few first
/// bytes can begin one, so most blocks are passed without decoding.
fn holds_right_to_left(text: &str) -> bool {
    let begins = |b: u8| matches!(b, 0xd6..=0xe0 | 0xe2 | 0xef | 0xf0);
    text.as_bytes().chunks(BLOCK_BYTES).enumerate().any(|(n, block)| {
        block.iter().fold(false, |any, &b| any | begins(b)) && block.iter().enumerate().any(|(at, &b)| {
            begins(b) && text[n * BLOCK_BYTES + at..].chars().next().is_some_and(|c| right_to_left(bidi_class(c)))
        })
    })
}

/// LINE after TEXT, which holds no newline.
fn read(line: Line, text: &str) -> Line {
    if line == Line::Isolated && holds_right_to_left(text) { return Line::Right; }
    if line != Line::Open { return line; }
    for (at, c) in text.char_indices() {
        match bidi_class(c) {
            BidiClass::L => return Line::Settled,
            BidiClass::LRI | BidiClass::FSI => return read(Line::Isolated, &text[at..]),
            class if right_to_left(class) => return Line::Right,
            _ => {}
        }
    }
    line
}

fn scan(chunk: &Chunk, part: Range<usize>) -> Opening {
    if chunk.summary().has_raw() { return UNKNOWN; }
    let Ok(text) = simdutf8::basic::from_utf8(&chunk.raw_slice()[part]) else { return UNKNOWN };
    let right = !chunk.is_ascii() && holds_right_to_left(text);
    let states = NOTHING.after;
    let Some((head, _)) = text.split_once('\n') else {
        return Opening { after: states.map(|line| read(line, text)), right };
    };
    let last = text.rfind('\n').map_or(0, |nl| nl + 1);
    let turns = right && text[head.len()..last].lines().any(|line| read(Line::Open, line) == Line::Right);
    let end = if turns { Line::Right } else { read(Line::Open, &text[last..]) };
    // Without anything right to left the first line cannot turn either.
    let after = states.map(|line| if right && read(line, head) == Line::Right { Line::Right } else { end });
    Opening { after, right }
}

fn whole(chunk: &Chunk, before_scan: &impl Fn(usize) -> bool) -> Option<Opening> {
    chunk.kept.opening
        .get(|| before_scan(chunk.raw_len()).then(|| scan(chunk, 0..chunk.raw_len()).pack()))
        .map(Opening::unpack)
}

fn subtree(node: &Branch<'_, Chunk>, before_scan: &impl Fn(usize) -> bool) -> Option<Opening> {
    node.summary().kept.opening.get(|| {
        let side = |side: &Option<Branch<'_, Chunk>>| side.as_ref().map_or(Some(NOTHING), |node| subtree(node, before_scan));
        let [left, right] = node.sides();
        Some(side(&left)?.then(whole(node.item(), before_scan)?).then(side(&right)?).pack())
    }).map(Opening::unpack)
}

impl Text {
    /// Whether RANGE holds nothing that runs right to left. Call `before_scan`
    /// before reading each chunk not read before; its false ends the search
    /// with no answer, which is false.
    #[must_use]
    pub fn free_of_rtl(&self, range: Range<usize>, before_scan: impl Fn(usize) -> bool) -> bool {
        self.opening(range, &before_scan).is_some_and(|opening| !opening.right)
    }

    /// Whether no line of LINES can open right to left, where LINES starts
    /// at one's start. `before_scan` as in [`Self::free_of_rtl`].
    #[must_use]
    pub fn opens_ltr(&self, lines: Range<usize>, before_scan: impl Fn(usize) -> bool) -> bool {
        self.opening(lines, &before_scan).is_some_and(|opening| opening.follow(Line::Open) != Line::Right)
    }

    fn opening(&self, range: Range<usize>, before_scan: &impl Fn(usize) -> bool) -> Option<Opening> {
        if !self.multibyte || self.check_range(&range).is_err() { return None; }
        let mut all = NOTHING;
        if range.is_empty() { return Some(all); }
        self.tree.cover(range, |part| {
            let next = match part {
                Cover::Whole(node) => subtree(&node, before_scan)?,
                Cover::Item(node, local) if local.len() == node.item().gnu_len() => whole(node.item(), before_scan)?,
                Cover::Item(node, local) => {
                    let chunk = node.item();
                    let (low, high) = chunk.raw_range_of_gnu(local);
                    before_scan(high - low).then(|| scan(chunk, low..high))?
                }
            };
            all = all.then(next);
            Some(())
        })?;
        Some(all)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{CHUNK_BYTES, Piece};
    use std::cell::Cell;

    #[test]
    fn no_right_to_left_character_is_passed_over() {
        for c in '\0'..=char::MAX {
            let class = bidi_class(c);
            assert_eq!(holds_right_to_left(c.encode_utf8(&mut [0; 4])), right_to_left(class), "{c:?} {class:?}");
        }
    }

    /// Against the lines of the plain text, whatever the chunks and subtrees.
    #[test]
    fn random_edits_leave_what_a_read_of_the_lines_gives() {
        // Long neutral lines, so that what decides one is often chunks away.
        const RARE: [&str; 6] = ["\n", "α", "α", "ש", "\u{2066}", "\u{202b}"];
        let mut dice = 0x9e37_79b9_7f4a_7c15_u64;
        let mut below = |n: usize| {
            dice ^= dice << 13;
            dice ^= dice >> 7;
            dice ^= dice << 17;
            usize::try_from(dice >> 33).unwrap() % n
        };
        assert_eq!(read(Line::Open, "\u{2066}α\u{2069}ש"), Line::Right, "an isolate's letter settles nothing");
        let mut answers = [0; 2];
        for round in 0..40 {
            let rare = 40 << (round % 5);
            let (mut text, mut plain) = (Text::new(&Piece::plain(""), true), String::new());
            for _ in 0..60 {
                let edge = |at: usize, plain: &str| (0..=at).rev().find(|&at| plain.is_char_boundary(at)).unwrap();
                let at = edge(below(plain.len() + 1), &plain);
                if below(5) == 0 {
                    let end = edge((at + below(300)).min(plain.len()), &plain);
                    text.remove(at..end, false);
                    plain.replace_range(at..end, "");
                } else {
                    let more: String = (0..=below(200)).map(|_| RARE.get(below(rare)).copied().unwrap_or("▾")).collect();
                    text.insert(at, &Piece::plain(&more));
                    plain.insert_str(at, &more);
                }
                let from = plain[..edge(below(plain.len() + 1), &plain)].rfind('\n').map_or(0, |nl| nl + 1);
                let to = edge(from + below(plain.len() - from + 1), &plain);
                for lines in [0..plain.len(), from..to] {
                    let part = &plain[lines.clone()];
                    let turns = part.split('\n').any(|line| read(Line::Open, line) == Line::Right);
                    assert_eq!(text.opens_ltr(lines.clone(), |_| true), !turns, "{lines:?} of {plain:?}");
                    assert_eq!(text.free_of_rtl(lines, |_| true), !holds_right_to_left(part));
                    answers[usize::from(turns)] += 1;
                }
            }
        }
        assert!(answers.iter().all(|&n| n > 500), "{answers:?}");
    }

    #[test]
    fn a_line_across_chunks_opens_as_one_and_an_edit_reads_one_chunk() {
        for n in [4, 128] {
            let mut text = Text::new(&Piece::plain(&"▾ 1".repeat(n * CHUNK_BYTES / 5)), true);
            let reads = Cell::new(0);
            let count = |n| {
                reads.set(reads.get() + n);
                true
            };
            let all = |text: &Text| 0..text.len_bytes();
            assert!(!text.free_of_rtl(all(&text), |_| false), "a stopped scan answers nothing");
            assert!(text.free_of_rtl(all(&text), count));
            reads.set(0);
            // The first edit splits a chunk, the next grow a small one.
            for most in std::iter::once(CHUNK_BYTES + 2).chain([512; 20]) {
                text.insert(54, &Piece::plain("α"));
                assert!(text.free_of_rtl(all(&text), count));
                assert!(reads.replace(0) <= most);
            }
            // A quoted word is behind the letters that open its line, chunks before.
            text.insert(text.len_bytes() - 1, &Piece::plain("א"));
            assert!(!text.free_of_rtl(all(&text), count));
            assert!(text.opens_ltr(all(&text), count));
            text.insert(text.len_bytes() - 3, &Piece::plain("\n"));
            assert!(!text.opens_ltr(all(&text), count));
            reads.set(0);
            assert!(text.opens_ltr(0..text.len_bytes() - 10, count));
            assert!(reads.get() <= CHUNK_BYTES, "only the cut chunk is read again");
        }
    }

    #[test]
    fn raw_bytes_leave_it_unanswered() {
        let mut text = Text::new(&Piece::plain("λ\n"), true);
        text.insert(3, &Piece::raw_multibyte("λ".as_bytes()));
        assert!(text.opens_ltr(0..3, |_| true));
        assert!(!text.opens_ltr(0..text.len_bytes(), |_| true) && !text.free_of_rtl(0..text.len_bytes(), |_| true));
    }
}
