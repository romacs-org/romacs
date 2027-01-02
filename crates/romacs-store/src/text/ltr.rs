//! Memoize a conservative subset of layout's simple LTR text on demand.
//! Ingestion and ordinary editing never need to classify Unicode.
use super::{Chunk, Text};
use crate::tree::{Branch, Cover};
use std::ops::Range;

// Layout exhaustively tests this sufficient condition against bidi::plain.
// Leave other scripts, controls and compositions to the full Unicode tables.
fn simple(bytes: &[u8]) -> bool {
    simdutf8::basic::from_utf8(bytes).is_ok_and(|s| {
        s.chars().all(|ch| {
            matches!(ch,
                '\0'..='\x7f' | '\u{c0}'..='\u{23f}' | '\u{386}' | '\u{388}'..='\u{38a}'
                | '\u{38c}' | '\u{38e}'..='\u{3a1}' | '\u{3a3}'..='\u{3ce}'
                | '\u{400}'..='\u{47f}' | '\u{4e00}'..='\u{9fff}'
            )
        })
    })
}

impl Text {
    /// Certify an accessible line under an LTR base. Call `before_scan` before
    /// reading each uncached chunk so a cold traversal can be interrupted.
    /// Returning false from the callback declines the proof.
    #[must_use]
    pub fn basic_ltr(&self, range: Range<usize>, before_scan: impl Fn(usize) -> bool) -> bool {
        if !self.multibyte || self.has_raw() || self.check_range(&range).is_err() {
            return false;
        }
        if range.is_empty() { return true; }
        self.tree.cover(range, |part| {
            let yes = match part {
                Cover::Whole(node) => subtree(&node, &before_scan),
                Cover::Item(node, local) => certify(node.item(), local, &before_scan),
            };
            yes?.then_some(())
        }).is_some()
    }

    /// Whether every byte in `range` is ASCII. Visits only O(log N) subtree
    /// summaries and at most two partial boundary chunks.
    ///
    /// # Errors
    /// `Error::Range` when `range` is out of bounds, reversed, or off a character boundary.
    pub fn is_ascii_range(&self, range: Range<usize>) -> Result<bool, crate::Error> {
        self.check_ascii_range(range, |_| {})
    }

    fn check_ascii_range(
        &self,
        range: Range<usize>,
        mut on_item: impl FnMut(usize),
    ) -> Result<bool, crate::Error> {
        self.check_range(&range)?;
        if self.is_ascii() || range.is_empty() {
            return Ok(true);
        }
        Ok(self
            .tree
            .cover(range, |part| {
                let ascii = match part {
                    Cover::Whole(node) => !node.summary().non_ascii(),
                    Cover::Item(node, local) => {
                        let chunk = node.item();
                        if chunk.is_ascii() {
                            true
                        } else if local.len() == chunk.gnu_len() {
                            false
                        } else {
                            let bytes = chunk.slice_gnu(local).as_bytes();
                            on_item(bytes.len());
                            bytes.is_ascii()
                        }
                    }
                };
                ascii.then_some(())
            })
            .is_some())
    }
}

fn subtree(node: &Branch<'_, Chunk>, scan: &impl Fn(usize) -> bool) -> Option<bool> {
    let summary = node.summary();
    if !summary.non_ascii() { return Some(true); }
    summary.kept.ltr.check(|| {
        let chunk = node.item();
        if !certify(chunk, 0..chunk.raw_len(), scan)? { return Some(false); }
        for child in node.children() {
            if !subtree(&child, scan)? { return Some(false); }
        }
        Some(true)
    })
}

fn certify(chunk: &Chunk, part: Range<usize>, scan: &impl Fn(usize) -> bool) -> Option<bool> {
    if chunk.is_ascii() { return Some(true); }
    let bytes = chunk.raw_slice();
    let whole = chunk.kept.ltr.check(|| scan(bytes.len()).then(|| simple(bytes)))?;
    if whole || part.len() == bytes.len() { return Some(whole); }
    // A neighbouring line can be the reason this chunk failed.
    scan(part.len()).then(|| simple(&bytes[part]))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{BytePiece, CHUNK_BYTES, TextPiece};
    use std::cell::Cell;

    #[test]
    fn warm_edits_do_not_rescan_the_tail() {
        for n in [4, 128] {
            let mut text = Text::new(&TextPiece::plain(&"λ".repeat(n * CHUNK_BYTES / 2)));
            let reads = Cell::new(0);
            let count = |n| {
                reads.set(reads.get() + n);
                true
            };
            assert!(!text.basic_ltr(0..text.len_bytes(), |_| false));
            assert!(text.basic_ltr(0..text.len_bytes(), count));
            assert_eq!(reads.replace(0), text.len_bytes());
            let snapshot = text.clone();
            for _ in 0..20 {
                text.insert(54, &TextPiece::plain("x"));
                assert!(text.basic_ltr(0..text.len_bytes(), count));
                assert!(reads.replace(0) <= CHUNK_BYTES);
            }
            assert!(snapshot.basic_ltr(0..snapshot.len_bytes(), |_| false));
            text.insert(text.len_bytes() - 2, &TextPiece::plain("א"));
            assert!(!text.basic_ltr(0..text.len_bytes(), count));
        }
    }

    #[test]
    fn warm_queries_rescan_at_most_the_two_uncertain_edges() {
        for n in [4, 128] {
            let body = "λ\t界".repeat(n * CHUNK_BYTES / 6);
            let text = Text::new(&TextPiece::plain(&format!("א{body}क")));
            let range = "א".len().."א".len() + body.len();
            assert!(text.basic_ltr(range.clone(), |_| true));
            assert!(!text.basic_ltr(0..range.end, |_| true));
            assert!(!text.basic_ltr(range.start..text.len_bytes(), |_| true));
            assert!(!text.basic_ltr(range.start + 1..range.end, |_| true));
            assert!(!text.basic_ltr(range.start..range.end - 1, |_| true));
            let reads = Cell::new(0);
            assert!(text.basic_ltr(range, |n| {
                reads.set(reads.get() + n);
                true
            }));
            // Only the in-range slices of the two mixed chunks need another scan.
            assert!((1..=2 * CHUNK_BYTES).contains(&reads.get()));
        }
    }

    #[test]
    fn both_split_directions_and_inline_growth_preserve_the_proof() {
        for n in [3, CHUNK_BYTES] {
            let mut text = Text::new(&TextPiece::plain(&"λ".repeat(n)));
            for cut in [2, text.len_bytes() - 2] {
                for bad in [
                    "א", "س", "١", "\u{200e}", "\u{202e}", "\u{2067}", "\u{301}", "\u{200d}", "क",
                ] {
                    assert!(text.basic_ltr(0..text.len_bytes(), |_| true));
                    text.insert(cut, &TextPiece::plain(bad));
                    let old = text.clone();
                    assert!(text.basic_ltr(0..cut, |_| true));
                    assert!(text.basic_ltr(cut + bad.len()..text.len_bytes(), |_| true));
                    text.remove(cut..cut + bad.len(), false);
                    assert!(text.basic_ltr(0..text.len_bytes(), |_| true));
                    assert!(!old.basic_ltr(0..old.len_bytes(), |_| true), "{bad:?}");
                }
            }
        }
    }

    #[test]
    fn raw_bytes_never_certify() {
        let mut text = Text::new(&TextPiece::plain(&"א".repeat(65536)));
        text.insert(0, &TextPiece::plain("λ"));
        assert!(!text.basic_ltr(0..text.len_bytes(), |_| true));
        text.remove(2..text.len_bytes(), false);
        assert!(text.basic_ltr(0..2, |_| true));
        for raw in [
            BytePiece::octets("λ".as_bytes()).into_raw_text(),
            TextPiece::internal(b"\xed\xa0\x80").unwrap(),
        ] {
            text.insert(2, &raw);
            assert!(!text.basic_ltr(0..text.len_bytes(), |_| true));
            text.remove(2..text.len_bytes(), false);
            assert!(text.basic_ltr(0..2, |_| true));
        }
        let bytes = Text::unibyte(&BytePiece::octets("λ".as_bytes()));
        assert!(!bytes.basic_ltr(0..bytes.len_bytes(), |_| true));
    }

    #[test]
    fn is_ascii_range_uses_subtree_summaries_on_sparse_non_ascii() {
        let prefix = 128 * CHUNK_BYTES;
        let mut raw = vec![b'a'; prefix];
        raw.push(0xff);
        raw.resize(prefix + 1 + CHUNK_BYTES, b'b');
        for (text, hi_start, hi_end) in [
            (Text::unibyte(&BytePiece::octets(&raw)), prefix, prefix + 1),
            (
                Text::new(&BytePiece::octets(&raw).into_raw_text()),
                prefix,
                prefix + 2,
            ),
        ] {
            let mut scans = 0usize;
            assert_eq!(
                text.check_ascii_range(0..text.len_bytes(), |_| scans += 1),
                Ok(false)
            );
            assert!(scans <= 2, "scanned {scans} chunks");
            scans = 0;
            assert_eq!(text.check_ascii_range(0..hi_start, |_| scans += 1), Ok(true));
            assert!(scans <= 2, "prefix scanned {scans} chunks");
            assert_eq!(text.is_ascii_range(hi_end..text.len_bytes()), Ok(true));
            assert_eq!(text.is_ascii_range(hi_start..hi_end), Ok(false));
            assert_eq!(text.is_ascii_range(hi_start..hi_start), Ok(true));
            assert_eq!(
                text.is_ascii_range(hi_end..hi_start),
                Err(crate::Error::Range(hi_end..hi_start))
            );
            assert_eq!(
                text.is_ascii_range(0..text.len_bytes() + 1),
                Err(crate::Error::Range(0..text.len_bytes() + 1))
            );
            if hi_end - hi_start == 2 {
                assert_eq!(
                    text.is_ascii_range(hi_start + 1..hi_end),
                    Err(crate::Error::Range(hi_start + 1..hi_end))
                );
            }
        }
    }
}
