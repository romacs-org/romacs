//! Where a stretch of text last holds something: a blank line, a letter, a
//! character that runs right to left.
//!
//! Each chunk and subtree keeps, once asked, whether it holds one. A search
//! passes by those that do not, and an edit forgets one chunk's answers and
//! those above it.
mod blank;

use super::{Chunk, Text};
use crate::chunk::{BLOCK_BYTES, Kept, Proof};
use crate::tree::{Branch, Cover, Item as _, Summary as _};
use std::ops::Range;
use unicode_bidi::{BidiClass, bidi_class};

/// A search for a kind of character. `before_scan` hears the size of each
/// piece before it is read, and its false ends the search with no answer.
struct Search<S> {
    /// Keeps that a chunk or a subtree has none.
    none: fn(&Kept) -> &Proof,
    /// The end of the last one in some text, 0 for none.
    last: fn(&str) -> usize,
    before_scan: S,
}

/// The end of the last character that gives a paragraph its direction.
fn letter(text: &str) -> usize {
    let strong = |c| matches!(bidi_class(c), BidiClass::L | BidiClass::R | BidiClass::AL);
    text.char_indices().rev().find(|&(_, c)| strong(c)).map_or(0, |(at, c)| at + c.len_utf8())
}

/// The end of the last letter or form feed: a line of those and spaces ends a
/// paragraph.
fn mark(text: &str) -> usize { letter(text).max(text.rfind('\u{c}').map_or(0, |at| at + 1)) }

/// The end of the last right-to-left letter, or mark, embedding, override or
/// isolate that makes text run that way. Only a few first bytes can begin
/// one, so most blocks are passed without decoding.
fn right_to_left(text: &str) -> usize {
    let begins = |b: u8| matches!(b, 0xd6..=0xe0 | 0xe2 | 0xef | 0xf0);
    let runs = |c: &char| matches!(bidi_class(*c),
        BidiClass::R | BidiClass::AL | BidiClass::RLE | BidiClass::RLO | BidiClass::RLI);
    text.as_bytes().chunks(BLOCK_BYTES).enumerate().rev().find_map(|(n, block)| {
        if !block.iter().fold(false, |any, &b| any | begins(b)) { return None; }
        block.iter().enumerate().rev().filter(|&(_, &b)| begins(b)).map(|(at, _)| n * BLOCK_BYTES + at)
            .find_map(|at| text[at..].chars().next().filter(runs).map(|c| at + c.len_utf8()))
    }).unwrap_or(0)
}

impl<S: Fn(usize) -> bool> Search<S> {
    /// Bytes that are no characters may be any.
    fn scan(&self, chunk: &Chunk, part: Range<usize>) -> Option<usize> {
        if !(self.before_scan)(part.len()) { return None; }
        let bytes = &chunk.raw_slice()[part];
        let text = if chunk.summary().has_raw() { None } else { simdutf8::basic::from_utf8(bytes).ok() };
        Some(text.map_or(bytes.len(), self.last))
    }

    fn none_in_chunk(&self, chunk: &Chunk) -> Option<bool> {
        (self.none)(&chunk.kept).check(|| Some(self.scan(chunk, 0..chunk.raw_len())? == 0))
    }

    fn none_in(&self, node: &Branch<'_, Chunk>) -> Option<bool> {
        (self.none)(&node.summary().kept).check(|| {
            if !self.none_in_chunk(node.item())? { return Some(false); }
            for side in node.children() {
                if !self.none_in(&side)? { return Some(false); }
            }
            Some(true)
        })
    }

    /// In PART of CHUNK, from its start.
    fn in_chunk(&self, chunk: &Chunk, part: Range<usize>) -> Option<usize> {
        if self.none_in_chunk(chunk)? { return Some(0); }
        let (low, high) = chunk.raw_range_of_gnu(part.clone());
        Some(match self.scan(chunk, low..high)? {
            0 => 0,
            end => chunk.gnu_offset(low + end) - part.start,
        })
    }

    fn in_subtree(&self, node: &Branch<'_, Chunk>) -> Option<usize> {
        if self.none_in(node)? { return Some(0); }
        let ([left, right], chunk) = (node.sides(), node.item());
        let before = left.as_ref().map_or(0, |left| left.summary().len());
        if let Some(right) = right {
            let end = self.in_subtree(&right)?;
            if end > 0 { return Some(before + chunk.gnu_len() + end); }
        }
        match self.in_chunk(chunk, 0..chunk.gnu_len())? {
            0 => left.map_or(Some(0), |left| self.in_subtree(&left)),
            end => Some(before + end),
        }
    }
}

/// The parts of a range, each with where it starts.
type Parts<'a> = Vec<(usize, Cover<'a, Chunk>)>;

impl Text {
    /// Whether RANGE holds nothing that runs right to left. Call `before_scan`
    /// before reading each chunk not read before; its false ends the search
    /// with no answer, which is false.
    #[must_use]
    pub fn free_of_rtl(&self, range: Range<usize>, before_scan: impl Fn(usize) -> bool) -> bool {
        let start = range.start;
        self.last(range, &Search { none: |kept| &kept.no_rtl, last: right_to_left, before_scan }) == Some(start)
    }

    /// The end of the last character in RANGE that may be a strong one, else its
    /// start. None is no answer, `before_scan` as in [`Self::free_of_rtl`].
    #[must_use]
    pub fn last_letter(&self, range: Range<usize>, before_scan: impl Fn(usize) -> bool) -> Option<usize> {
        self.last(range, &Search { none: |kept| &kept.no_letter, last: letter, before_scan })
    }

    /// Where some text from RANGE's start on ends that holds no letter and no
    /// form feed. The rest may still begin with a little more of it.
    /// `before_scan` as in [`Self::last_letter`].
    #[must_use]
    pub fn letterless(&self, Range { start: mut low, end: mut high }: Range<usize>, before_scan: impl Fn(usize) -> bool) -> Option<usize> {
        let search = Search { none: |kept| &kept.no_mark, last: mark, before_scan };
        while high - low > BLOCK_BYTES {
            let half = low.midpoint(high);
            let middle = (low..half).rev().find(|&at| self.is_boundary(at))?;
            if self.last(low..middle, &search)? == low { low = middle } else { high = middle }
        }
        Some(low)
    }

    fn last(&self, range: Range<usize>, search: &Search<impl Fn(usize) -> bool>) -> Option<usize> {
        let start = range.start;
        for (at, part) in self.parts(range)?.into_iter().rev() {
            let end = match part {
                Cover::Whole(node) => search.in_subtree(&node)?,
                Cover::Item(node, local) => search.in_chunk(node.item(), local)?,
            };
            if end > 0 { return Some(at + end); }
        }
        Some(start)
    }

    fn parts(&self, range: Range<usize>) -> Option<Parts<'_>> {
        if !self.multibyte || self.check_range(&range).is_err() { return None; }
        let (mut parts, mut at) = (Vec::new(), range.start);
        if range.is_empty() { return Some(parts); }
        self.tree.cover(range, |part| {
            let len = match &part {
                Cover::Whole(node) => node.summary().len(),
                Cover::Item(_, local) => local.len(),
            };
            parts.push((at, part));
            at += len;
            Some(())
        })?;
        Some(parts)
    }
}

#[cfg(test)]
mod tests;
