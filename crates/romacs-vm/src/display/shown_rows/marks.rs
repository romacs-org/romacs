//! Run-compressed display element marks and O(log N) lookup indices.
//!
//! Contiguous `OWN | REPLACES` ASCII runs from `ShownKind::Run` share a single
//! `Mark` (`len` elements where `display + k <-> charpos + k`), while
//! `newlines` keeps the sorted display byte offsets of all newline elements.
use crate::coordinates::text_count;

/// The buffer's own character, which shows as itself.
pub(super) const OWN: u8 = 1;
/// It replaces the buffer's text there: point can show on it.
pub(super) const REPLACES: u8 = 2;
/// A string asking for point there (its `cursor` property).
pub(super) const CURSOR: u8 = 4;

/// One display element, or a contiguous `OWN | REPLACES` ASCII run of `len`
/// elements where element `k` is at `(display + k, charpos + k)`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, romacs_snapshot::Snapshot)]
pub(super) struct Mark {
    pub(super) display: usize,
    pub(super) charpos: i64,
    pub(super) len: u32,
    pub(super) flags: u8,
}

impl Mark {
    #[inline]
    fn display_end(self) -> usize {
        self.display + self.len as usize
    }

    #[inline]
    fn last_charpos(self) -> i64 {
        self.charpos + i64::from(self.len) - 1
    }

    /// This mark trimmed to display bytes `from..end`, keeping walk coordinates.
    #[inline]
    fn trim(self, from: usize, end: usize) -> Self {
        if self.len == 1 {
            return self;
        }
        let lo = self.display.max(from);
        let hi = self.display_end().min(end);
        let skip = lo - self.display;
        Self {
            display: lo,
            charpos: self.charpos + text_count(skip),
            len: u32::try_from(hi.saturating_sub(lo)).unwrap_or(u32::MAX),
            flags: self.flags,
        }
    }
}

/// Which marks of a walk a question's text is the elements of: their index
/// range in `Marks::runs` and the display byte range `from..end` (which may
/// trim the first and/or last compressed run).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(in crate::display) struct Published {
    pub(super) first: usize,
    pub(super) last: usize,
    pub(super) from: usize,
    pub(super) end: usize,
}

/// Run-compressed element marks of a `Walk`, plus sorted display offsets of
/// all newline elements for O(log N) newline counting.
#[derive(Default, romacs_snapshot::Snapshot)]
pub(super) struct Marks {
    runs: Vec<Mark>,
    newlines: Vec<usize>,
    /// Absolute buffer ranges, including skips that produced no glyph.
    pub(super) skipped_conditions: Vec<std::ops::Range<usize>>,
}

impl Marks {
    /// Record one element at `display` / `charpos`.
    pub(super) fn push_element(&mut self, display: usize, charpos: i64, flags: u8, newline: bool) {
        if newline {
            self.newlines.push(display);
        }
        self.runs.push(Mark { display, charpos, len: 1, flags });
    }

    /// Record a contiguous `OWN | REPLACES` ASCII run of `len` bytes.
    pub(super) fn push_run(&mut self, mut display: usize, mut charpos: i64, mut len: usize) {
        let flags = OWN | REPLACES;
        if len == 0 {
            return;
        }
        if let Some(last) = self.runs.last_mut()
            && last.flags == flags
            && last.display_end() == display
            && last.charpos + i64::from(last.len) == charpos
        {
            let room = (u32::MAX - last.len) as usize;
            let take = len.min(room);
            last.len += u32::try_from(take).unwrap_or(0);
            display += take;
            charpos += text_count(take);
            len -= take;
        }
        while len > 0 {
            let take = len.min(u32::MAX as usize);
            self.runs.push(Mark {
                display,
                charpos,
                len: u32::try_from(take).unwrap_or(u32::MAX),
                flags,
            });
            display += take;
            charpos += text_count(take);
            len -= take;
        }
    }

    /// Record a newline element at display byte `display` (in increasing order).
    pub(super) fn push_newline(&mut self, display: usize) {
        self.newlines.push(display);
    }

    /// Append `more` shifted forward by `shift` display bytes.
    pub(super) fn extend(&mut self, more: Self, shift: usize) {
        self.skipped_conditions.extend(more.skipped_conditions);
        self.newlines.extend(more.newlines.into_iter().map(|d| d + shift));
        let mut iter = more.runs.into_iter().map(|m| Mark { display: m.display + shift, ..m });
        if let Some(first) = iter.next() {
            if first.len > 1 && first.flags == (OWN | REPLACES) {
                self.push_run(first.display, first.charpos, first.len as usize);
            } else {
                self.runs.push(first);
            }
        }
        self.runs.extend(iter);
    }

    /// The marks and display byte range `from..end` of a question starting at
    /// display byte `from` and ending before the first element at or past `to`
    /// (unless `zv`, where the walk ends too).
    pub(super) fn span(&self, from: usize, to: i64, zv: bool, utf8_len: usize) -> Published {
        let first = self.runs.partition_point(|m| m.display_end() <= from);
        if zv || first == self.runs.len() {
            return Published { first, last: self.runs.len(), from, end: utf8_len };
        }
        let idx = first + self.runs[first..].partition_point(|m| m.last_charpos() < to);
        let Some(&m) = self.runs.get(idx) else {
            return Published { first, last: self.runs.len(), from, end: utf8_len };
        };
        let lo = m.display.max(from);
        let charpos = m.charpos + text_count(lo - m.display);
        if charpos >= to {
            Published { first, last: idx, from, end: lo }
        } else {
            let take = usize::try_from(to - charpos).unwrap_or(0);
            Published { first, last: idx + 1, from, end: lo + take }
        }
    }

    /// Materialize the published slice shifted to display offset `0`.
    pub(super) fn elements_of(&self, published: Published) -> Elements {
        let marks = self.runs[published.first..published.last]
            .iter()
            .map(|&m| {
                let t = m.trim(published.from, published.end);
                Mark { display: t.display - published.from, ..t }
            })
            .collect();
        Elements { marks }
    }

    /// How many newline elements lie in display bytes `from..end`.
    pub(super) fn newlines_in(&self, from: usize, end: usize) -> usize {
        let lo = self.newlines.partition_point(|&d| d < from);
        let hi = self.newlines.partition_point(|&d| d < end);
        hi.saturating_sub(lo)
    }

    /// Display byte (relative to `published.from`) of the first element with
    /// `charpos >= start`, or `published.end - published.from` if none.
    pub(super) fn start_byte(&self, published: Published, start: i64) -> usize {
        let slice = &self.runs[published.first..published.last];
        let idx = slice.partition_point(|&m| m.trim(published.from, published.end).last_charpos() < start);
        let Some(&raw) = slice.get(idx) else {
            return published.end - published.from;
        };
        let m = raw.trim(published.from, published.end);
        let offset = if start > m.charpos { usize::try_from(start - m.charpos).unwrap_or(0) } else { 0 };
        (m.display + offset) - published.from
    }

    /// Display byte (relative to `published.from`) where point shows, or
    /// `published.end - published.from` if none.
    pub(super) fn point_byte(&self, published: Published, point: i64) -> usize {
        point_mark(&self.runs[published.first..published.last], published.from, published.end, point)
            .map_or(published.end - published.from, |(display, _)| display - published.from)
    }

    #[cfg(test)]
    pub(super) fn run_count(&self) -> usize {
        self.runs.len()
    }
}

/// The marks of the elements a window last published, at display offsets
/// from its text's start: where point shows on them.
#[derive(romacs_snapshot::Snapshot)]
pub(in crate::display) struct Elements {
    marks: Vec<Mark>,
}

impl Elements {
    /// The display byte an element at POINT itself shows at, as
    /// `shown_from` places point, END past them all; None where only a later
    /// one shows it.
    pub(in crate::display) fn at_point(&self, point: i64, end: Option<usize>) -> Option<usize> {
        point_mark(&self.marks, 0, usize::MAX, point)
            .map_or(end, |(display, charpos)| (charpos == point).then_some(display))
    }
}

/// The `(display, charpos)` of the element in `marks` (trimmed to `from..end`)
/// the cursor is on with point at `point`: a string there asking for it
/// (`CURSOR`), else the first at or after `point` that shows the buffer's text
/// (`REPLACES`).
fn point_mark(marks: &[Mark], from: usize, end: usize, point: i64) -> Option<(usize, i64)> {
    let start = marks.partition_point(|&m| m.trim(from, end).last_charpos() < point);
    let mut replaces = None;
    let mut i = start;
    while let Some(&raw) = marks.get(i) {
        let m = raw.trim(from, end);
        if m.charpos > point {
            break;
        }
        if m.flags & CURSOR != 0 && m.charpos == point {
            return Some((m.display, m.charpos));
        }
        if replaces.is_none() && m.flags & REPLACES != 0 {
            let offset = if point > m.charpos {
                usize::try_from(point - m.charpos).unwrap_or(0)
            } else {
                0
            };
            replaces = Some((m.display + offset, m.charpos + text_count(offset)));
        }
        i += 1;
    }
    replaces.or_else(|| {
        marks[i..].iter().find_map(|&raw| {
            let m = raw.trim(from, end);
            (m.flags & REPLACES != 0).then_some((m.display, m.charpos))
        })
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Uncompressed reference model for exhaustive parity verification.
    struct RefMarks {
        items: Vec<(usize, i64, u8, bool)>,
        utf8_len: usize,
    }

    impl RefMarks {
        fn span(&self, from: usize, to: i64, zv: bool) -> (usize, usize, usize, usize) {
            let first = self.items.partition_point(|&(d, ..)| d < from);
            let last = if zv {
                self.items.len()
            } else {
                self.items[first..].iter().position(|&(_, c, ..)| c >= to).map_or(self.items.len(), |i| first + i)
            };
            let end = self.items.get(last).map_or(self.utf8_len, |&(d, ..)| d);
            (first, last, from, end)
        }

        fn point_mark(slice: &[(usize, i64, u8, bool)], point: i64) -> Option<(usize, i64)> {
            slice.iter().find(|&&(_, c, f, _)| c == point && f & CURSOR != 0)
                .or_else(|| slice.iter().find(|&&(_, c, f, _)| c >= point && f & REPLACES != 0))
                .map(|&(d, c, ..)| (d, c))
        }
    }

    /// Build paired compressed and uncompressed marks with mixed runs,
    /// overlays, display strings, multibyte elements and newlines.
    fn mixed_fixture() -> (Marks, RefMarks, Vec<usize>) {
        let (mut marks, mut items, mut row_starts) = (Marks::default(), vec![], vec![0]);
        let (mut d, mut c) = (0usize, 1i64);
        let push_run = |marks: &mut Marks, items: &mut Vec<_>, rows: &mut Vec<usize>, d: &mut usize, c: &mut i64, s: &str| {
            marks.push_run(*d, *c, s.len());
            for (i, b) in s.bytes().enumerate() {
                let nl = b == b'\n';
                if nl { marks.push_newline(*d + i); rows.push(*d + i + 1); }
                items.push((*d + i, *c + i64::try_from(i).unwrap(), OWN | REPLACES, nl));
            }
            *d += s.len();
            *c += i64::try_from(s.len()).unwrap();
        };
        push_run(&mut marks, &mut items, &mut row_starts, &mut d, &mut c, "abc\ndef\nghi\n");
        for flags in [0, CURSOR, REPLACES] {
            marks.push_element(d, c, flags, false);
            items.push((d, c, flags, false));
            d += 1;
        }
        // Multibyte buffer element (3 bytes) + string newline + trailing run.
        marks.push_element(d, c, OWN | REPLACES, false);
        items.push((d, c, OWN | REPLACES, false));
        d += 3;
        c += 1;
        marks.push_element(d, c, REPLACES, true);
        items.push((d, c, REPLACES, true));
        d += 1;
        c += 1;
        push_run(&mut marks, &mut items, &mut row_starts, &mut d, &mut c, "jkl\nmno");
        (marks, RefMarks { items, utf8_len: d }, row_starts)
    }

    #[test]
    fn mid_run_slicing_matches_uncompressed_reference() {
        let (marks, reference, row_starts) = mixed_fixture();
        assert!(marks.run_count() < 10, "runs stayed compressed: {}", marks.run_count());
        for &from in &row_starts {
            for to in 0..=26 {
                for zv in [false, true] {
                    let pub_span = marks.span(from, to, zv, reference.utf8_len);
                    let (rf, rl, rfrom, rend) = reference.span(from, to, zv);
                    assert_eq!((pub_span.from, pub_span.end), (rfrom, rend), "span ({from}, {to}, {zv})");
                    let rslice = &reference.items[rf..rl];
                    let ref_nls = rslice.iter().filter(|&&(_, _, _, nl)| nl).count();
                    assert_eq!(marks.newlines_in(pub_span.from, pub_span.end), ref_nls);
                    let elems = marks.elements_of(pub_span);
                    let len = rend - rfrom;
                    for q in 0..=26 {
                        let ref_start = rslice.iter().find(|&&(_, c, ..)| c >= q).map_or(len, |&(d, ..)| d - rfrom);
                        assert_eq!(marks.start_byte(pub_span, q), ref_start, "start {q} on ({from}, {to}, {zv})");
                        let ref_pt = RefMarks::point_mark(rslice, q);
                        assert_eq!(marks.point_byte(pub_span, q), ref_pt.map_or(len, |(d, _)| d - rfrom));
                        assert_eq!(elems.at_point(q, Some(len)), ref_pt.map_or(Some(len), |(d, c)| (c == q).then_some(d - rfrom)));
                    }
                }
            }
        }
    }

    #[test]
    fn cursor_precedence_over_replaces_at_shared_charpos() {
        let mut marks = Marks::default();
        marks.push_run(0, 1, 5);
        // At charpos 6: display replacement first, then cursor-asking overlay string, then buffer run.
        marks.push_element(5, 6, REPLACES, false);
        marks.push_element(6, 6, 0, false);
        marks.push_element(7, 6, CURSOR, false);
        marks.push_element(8, 6, CURSOR, false);
        marks.push_run(9, 6, 4);
        // At charpos 10: non-replacing overlay string before next replacing run at 11.
        marks.push_element(13, 10, 0, false);
        marks.push_run(14, 11, 3);
        let pub_span = marks.span(0, 100, true, 17);
        let elems = marks.elements_of(pub_span);
        // First CURSOR at charpos 6 wins over earlier REPLACES at 6 and later CURSOR at 6.
        assert_eq!(marks.point_byte(pub_span, 6), 7);
        assert_eq!(elems.at_point(6, Some(17)), Some(7));
        // Inside compressed runs before and after.
        assert_eq!(elems.at_point(3, Some(17)), Some(2));
        assert_eq!(elems.at_point(8, Some(17)), Some(11));
        // Charpos 10 has no CURSOR or REPLACES; point falls forward to 11 (None in at_point).
        assert_eq!(marks.point_byte(pub_span, 10), 14);
        assert_eq!(elems.at_point(10, Some(17)), None);
        assert_eq!(elems.at_point(99, Some(17)), Some(17));
    }

    #[test]
    fn extend_coalesces_runs_and_preserves_newlines() {
        let (mut a, mut b) = (Marks::default(), Marks::default());
        a.push_run(0, 1, 6);
        a.push_newline(5);
        b.push_run(0, 7, 6);
        b.push_newline(2);
        b.push_newline(5);
        a.extend(b, 6);
        assert_eq!(a.run_count(), 1);
        assert_eq!(a.newlines_in(0, 12), 3);
        assert_eq!(a.newlines_in(6, 12), 2);
        assert_eq!(a.newlines_in(6, 9), 1);
        let pub_span = a.span(6, 10, false, 12);
        assert_eq!((pub_span.from, pub_span.end), (6, 9));
        assert_eq!(a.elements_of(pub_span).at_point(8, Some(3)), Some(1));
    }

    #[test]
    fn compressed_run_scales_and_searches_logarithmically() {
        const N: usize = 200_000;
        let mut marks = Marks::default();
        marks.push_run(0, 1, N);
        for line in (79..N).step_by(80) {
            marks.push_newline(line);
        }
        // 200k ASCII bytes collapse into 1 Mark (24 bytes vs 4.8 MB).
        assert_eq!(marks.run_count(), 1);
        assert_eq!(std::mem::size_of::<Mark>(), 24);
        let pub_span = marks.span(80 * 500, 1 + 80 * 1500, false, N);
        assert_eq!((pub_span.from, pub_span.end), (40_000, 120_000));
        assert_eq!(marks.newlines_in(pub_span.from, pub_span.end), 1000);
        let elems = marks.elements_of(pub_span);
        let t0 = std::time::Instant::now();
        let mut acc = 0usize;
        for step in 0..10_000 {
            let pos = 1 + 40_000 + i64::try_from((step * 7) % 80_000).unwrap();
            acc += marks.point_byte(pub_span, pos);
            acc += elems.at_point(pos, None).unwrap();
            acc += marks.newlines_in(pub_span.from, pub_span.from + ((step * 13) % 80_000));
        }
        assert!(acc > 0);
        assert!(t0.elapsed() < std::time::Duration::from_secs(2), "10k lookups took {:?}", t0.elapsed());
    }

    #[test]
    fn binary_search_scales_over_many_distinct_marks() {
        const COUNT: usize = 50_000;
        let mut marks = Marks::default();
        for i in 0..COUNT {
            let nl = i % 50 == 49;
            marks.push_element(i * 2, 1 + i64::try_from(i).unwrap(), OWN | REPLACES, nl);
        }
        assert_eq!(marks.run_count(), COUNT);
        let pub_span = marks.span(20_000, 40_001, false, COUNT * 2);
        assert_eq!((pub_span.from, pub_span.end), (20_000, 80_000));
        assert_eq!(marks.newlines_in(pub_span.from, pub_span.end), 600);
        let elems = marks.elements_of(pub_span);
        let t0 = std::time::Instant::now();
        for step in 0_i64..10_000 {
            let pos = 10_001 + (step * 3) % 30_000;
            let expected = usize::try_from(pos - 10_001).unwrap() * 2;
            assert_eq!(marks.point_byte(pub_span, pos), expected);
            assert_eq!(marks.start_byte(pub_span, pos), expected);
            assert_eq!(elems.at_point(pos, None), Some(expected));
        }
        assert!(t0.elapsed() < std::time::Duration::from_secs(2), "10k searches over 50k marks took {:?}", t0.elapsed());
    }
}
