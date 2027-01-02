//! Resolve a complete display line once. Only after fitting a row do we
//! reset its whitespace and order its cells. Glyph mirroring belongs to
//! the shaper, and the text and all source offsets stay logical.

pub(crate) mod worker;
use std::ops::Range;
use unicode_bidi::data_source::BidiMatchedOpeningBracket;
use unicode_bidi::{BidiClass, BidiDataSource, Level, ParagraphBidiInfo, bidi_class};
use unicode_script::{Script, UnicodeScript};

/// A conservative fast path for ordinary LTR text. Even a line with no
/// RTL letters can contain direction controls, numbers of class AN, or
/// marks and scripts that need cluster shaping.
pub(crate) fn simple(text: &str) -> Result<bool, String> {
    ordinary(text, false)
}

// The scalar walker already owns Latin accents and emoji compositions.
// They require the complete cluster, so this broader proof only applies
// to whole lines without replacement boundaries, never clipped prefixes.
fn ordinary(text: &str, compositions: bool) -> Result<bool, String> {
    if text.is_ascii() {
        return Ok(true);
    }
    for (i, ch) in text.chars().enumerate() {
        crate::poll(i)?;
        if compositions && matches!(ch, '\u{300}'..='\u{36f}' | '\u{200d}' | '\u{fe0e}' | '\u{fe0f}') {
            continue;
        }
        if !plain(ch) {
            return Ok(false);
        }
    }
    Ok(true)
}

fn plain(ch: char) -> bool {
    use BidiClass::{CS, EN, ES, ET, L, ON, WS};
    use Script::{Common, Cyrillic, Greek, Han, Hiragana, Katakana, Latin};

    ch.is_ascii()
        || ch == '\u{ad}'
        // Private-use icon glyphs are strong L and have no script shaping.
        || matches!(ch, '\u{e000}'..='\u{f8ff}' | '\u{f0000}'..='\u{ffffd}' | '\u{100000}'..='\u{10fffd}')
        || (ch != '\u{200e}'
            && matches!(bidi_class(ch), L | ON | WS | EN | ES | ET | CS)
            && matches!(
                ch.script(),
                Latin | Greek | Cyrillic | Han | Hiragana | Katakana | Common
            ))
}

/// Disable paired-bracket resolution without changing punctuation classes.
struct WithoutPairs;

impl BidiDataSource for WithoutPairs {
    fn bidi_class(&self, ch: char) -> BidiClass {
        bidi_class(ch)
    }

    fn bidi_matched_opening_bracket(&self, _: char) -> Option<BidiMatchedOpeningBracket> {
        None
    }
}

#[derive(Clone, Debug)]
pub(crate) struct Levels {
    base: Level,
    classes: Box<[BidiClass]>,
    resolved: Box<[Level]>,
    objects: Box<[Object]>,
}

/// The original bytes carry the inner classes and levels for shaping.
/// For the surrounding row they stand for one neutral at OUTER.
#[derive(Clone, Debug)]
struct Object {
    bytes: Range<usize>,
    outer: Level,
    inner: Level,
}

/// Logical cluster indices in physical order, and their final L1 levels
/// indexed by logical cluster. Both derive from the same fitted row.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct RowOrder {
    pub(crate) indices: Vec<usize>,
    pub(crate) levels: Vec<Level>,
}

impl Levels {
    pub(crate) fn new(
        text: &str,
        base: Option<bool>,
        inhibit_bpa: bool,
    ) -> Result<Option<Self>, String> {
        if base != Some(true) && ordinary(text, true)? {
            return Ok(None);
        }
        if text.len() >= worker::LARGE {
            let text = text.to_owned();
            return worker::run(move || Some(Self::resolve(&text, base, inhibit_bpa)));
        }
        Ok(Some(Self::resolve(text, base, inhibit_bpa)))
    }

    fn resolve(text: &str, base: Option<bool>, inhibit_bpa: bool) -> Self {
        let info = Self::paragraph(text, base, inhibit_bpa);
        Self {
            base: info.paragraph_level,
            classes: info.original_classes.into_boxed_slice(),
            resolved: info.levels.into_boxed_slice(),
            objects: Box::default(),
        }
    }

    fn paragraph(text: &str, base: Option<bool>, inhibit_bpa: bool) -> ParagraphBidiInfo<'_> {
        let base = base.map(|rtl| if rtl { Level::rtl() } else { Level::ltr() });
        if inhibit_bpa {
            ParagraphBidiInfo::new_with_data_source(&WithoutPairs, text, base)
        } else {
            ParagraphBidiInfo::new(text, base)
        }
    }

    /// Collapse each display object only in the temporary outer string.
    /// No user-supplied PDF, PDI or embedding can cross this boundary.
    pub(crate) fn with_objects(
        text: &str,
        base: Option<bool>,
        inhibit_bpa: bool,
        ranges: &[Range<usize>],
    ) -> Result<Option<Self>, String> {
        if ranges.is_empty() {
            return Self::new(text, base, inhibit_bpa);
        }
        if base != Some(true) && simple(text)? {
            return Ok(None);
        }
        if text.len() >= worker::LARGE {
            let text = text.to_owned();
            let ranges = ranges.to_vec();
            return worker::run(move || {
                Some(Self::resolve_objects(&text, base, inhibit_bpa, &ranges))
            });
        }
        Ok(Some(Self::resolve_objects(text, base, inhibit_bpa, ranges)))
    }

    fn resolve_objects(
        text: &str,
        base: Option<bool>,
        inhibit_bpa: bool,
        ranges: &[Range<usize>],
    ) -> Self {
        let mut outer = String::with_capacity(text.len());
        let mut from = 0;
        for bytes in ranges {
            outer.push_str(&text[from..bytes.start]);
            outer.push('\u{fffc}');
            from = bytes.end;
        }
        outer.push_str(&text[from..]);
        let info = Self::paragraph(&outer, base, inhibit_bpa);
        let mut classes = Vec::with_capacity(text.len());
        let mut resolved = Vec::with_capacity(text.len());
        let mut objects = Vec::with_capacity(ranges.len());
        let mut at = 0;
        for bytes in ranges {
            let end = at + bytes.start - resolved.len();
            classes.extend_from_slice(&info.original_classes[at..end]);
            resolved.extend_from_slice(&info.levels[at..end]);
            let inner = Self::paragraph(&text[bytes.clone()], None, inhibit_bpa);
            objects.push(Object {
                bytes: bytes.clone(),
                outer: info.levels[end],
                inner: inner.paragraph_level,
            });
            classes.extend(inner.original_classes);
            resolved.extend(inner.levels);
            at = end + '\u{fffc}'.len_utf8();
        }
        classes.extend_from_slice(&info.original_classes[at..]);
        resolved.extend_from_slice(&info.levels[at..]);
        Self {
            base: info.paragraph_level,
            classes: classes.into_boxed_slice(),
            resolved: resolved.into_boxed_slice(),
            objects: objects.into_boxed_slice(),
        }
    }

    pub(crate) fn bytes(&self) -> usize {
        size_of_val(&*self.classes) + size_of_val(&*self.resolved) + size_of_val(&*self.objects)
    }

    pub(crate) fn object_ranges(&self) -> impl Iterator<Item = Range<usize>> + '_ {
        self.objects.iter().map(|object| object.bytes.clone())
    }

    fn overlapping(&self, range: &Range<usize>) -> &[Object] {
        let first = self.objects.partition_point(|o| o.bytes.end <= range.start);
        let rest = &self.objects[first..];
        &rest[..rest.partition_point(|o| o.bytes.start < range.end)]
    }

    pub(crate) fn rtl(&self) -> bool {
        self.base.is_rtl()
    }

    /// The shaping direction before the row breaks are known.
    pub(crate) fn rtl_at(&self, byte: usize) -> bool {
        self.resolved.get(byte).unwrap_or(&self.base).is_rtl()
    }

    /// UAX #9 L1. The library copies the entire levels vector even for a
    /// short row. Give it only this row's already resolved data so wrapping
    /// a long line costs work proportional to the bytes actually placed.
    pub(crate) fn row_levels(&self, text: &str, range: Range<usize>) -> Vec<Level> {
        let mut row = self.row_info(text, range.clone(), self.base);
        for object in self.overlapping(&range) {
            let start = object.bytes.start.max(range.start) - range.start;
            let end = object.bytes.end.min(range.end) - range.start;
            row.original_classes[start..end].fill(BidiClass::ON);
            row.levels[start..end].fill(object.outer);
        }
        row.reordered_levels(0..row.text.len())
    }

    fn row_info<'a>(
        &self,
        text: &'a str,
        range: Range<usize>,
        base: Level,
    ) -> ParagraphBidiInfo<'a> {
        ParagraphBidiInfo {
            text: &text[range.clone()],
            original_classes: self.classes[range.clone()].to_vec(),
            levels: self.resolved[range].to_vec(),
            paragraph_level: base,
            is_pure_ltr: false,
        }
    }

    /// The outer L2 pass treats every cluster of an object alike. Undo
    /// its internal reversal for odd outer levels and substitute the
    /// object's own L1/L2 order, even when only part of it fits.
    fn inner_order(
        &self,
        text: &str,
        range: &Range<usize>,
        starts: &[usize],
        levels: &mut [Level],
    ) -> Vec<usize> {
        let mut indices: Vec<_> = (0..starts.len()).collect();
        for object in self.overlapping(range) {
            let start = object.bytes.start.max(range.start);
            let end = object.bytes.end.min(range.end);
            let first = starts.partition_point(|&at| at < start);
            let last = starts.partition_point(|&at| at < end);
            if first == last {
                continue;
            }
            let inner = self.row_info(text, start..end, object.inner);
            let row = inner.reordered_levels(0..inner.text.len());
            let inner_levels = &mut levels[first..last];
            for (slot, &at) in inner_levels.iter_mut().zip(&starts[first..last]) {
                *slot = row[at - start];
            }
            let mut order = ParagraphBidiInfo::reorder_visual(inner_levels);
            if object.outer.is_rtl() {
                order.reverse();
            }
            for (slot, i) in indices[first..last].iter_mut().zip(order) {
                *slot = first + i;
            }
        }
        indices
    }

    fn order_row(&self, text: &str, range: Range<usize>, starts: &[usize]) -> RowOrder {
        let origin = range.start;
        let row = self.row_levels(text, range.clone());
        let mut clusters: Vec<_> = starts.iter().map(|&byte| row[byte - origin]).collect();
        let mut order = ParagraphBidiInfo::reorder_visual(&clusters);
        if !self.overlapping(&range).is_empty() {
            let inner = self.inner_order(text, &range, starts, &mut clusters);
            for index in &mut order {
                *index = inner[*index];
            }
        }
        RowOrder {
            indices: order,
            levels: clusters,
        }
    }

    /// Indices into STARTS in left-to-right visual order. A large row
    /// crosses the worker boundary with all offsets relative to that
    /// row, including the visible pieces of multi-row display objects.
    pub(crate) fn order(
        &self,
        text: &str,
        range: Range<usize>,
        starts: &[usize],
    ) -> Result<RowOrder, String> {
        if range.len() < worker::LARGE {
            return Ok(self.order_row(text, range, starts));
        }
        let origin = range.start;
        let mut objects = self.overlapping(&range).to_vec();
        for (i, object) in objects.iter_mut().enumerate() {
            crate::poll(i)?;
            object.bytes =
                object.bytes.start.max(origin) - origin..object.bytes.end.min(range.end) - origin;
        }
        let row = Self {
            base: self.base,
            classes: self.classes[range.clone()].into(),
            resolved: self.resolved[range.clone()].into(),
            objects: objects.into_boxed_slice(),
        };
        let text = text[range].to_owned();
        let mut starts = starts.to_vec();
        worker::run(move || {
            for at in &mut starts {
                *at -= origin;
            }
            row.order_row(&text, 0..text.len(), &starts)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use unicode_segmentation::UnicodeSegmentation;

    fn visual(text: &str, base: Option<bool>) -> String {
        let levels = Levels::new(text, base, false)
            .unwrap()
            .expect("complex line");
        let (starts, clusters): (Vec<_>, Vec<_>) = text.grapheme_indices(true).unzip();
        levels
            .order(text, 0..text.len(), &starts)
            .unwrap()
            .indices
            .into_iter()
            .map(|i| clusters[i])
            .collect()
    }

    #[test]
    fn replacement_overrides_and_stray_pdis_cannot_escape() {
        for object in ["\u{202e}א", "\u{2069}\u{202e}א", "\u{2066}a\u{202e}א"] {
            let text = format!("x{object}abc");
            let suffix = text.len() - 3;
            let object = 1..suffix;
            let line = Levels::with_objects(&text, None, false, std::slice::from_ref(&object))
                .unwrap()
                .expect("mixed");
            assert!(line.bytes() > 2 * text.len());
            let starts: Vec<_> = text.char_indices().map(|(i, _)| i).collect();
            let order = line.order(&text, 0..text.len(), &starts).unwrap().indices;
            let tail = &order[order.len() - 3..];
            assert_eq!(
                tail.iter().map(|&i| starts[i]).collect::<Vec<_>>(),
                [suffix, suffix + 1, suffix + 2]
            );
            assert!(!line.rtl_at(suffix));
        }
    }

    #[test]
    fn objects_are_neutral_outside_and_resolve_independently_inside() {
        let text = "אבxy12גד";
        let objects = [4..6, 6..8];
        let line = Levels::with_objects(text, None, false, &objects)
            .unwrap()
            .expect("mixed");
        assert!(line.rtl());
        // The clipped replacement remains internally LTR even when the
        // surrounding paragraph assigns it an odd outer level.
        let clipped = line.order(text, 5..10, &[5, 6, 7, 8]).unwrap();
        assert!(!clipped.levels[0].is_rtl());
        assert_eq!(
            line.order(text, 0..text.len(), &[0, 2, 4, 5, 6, 7, 8, 10])
                .unwrap()
                .indices,
            [7, 6, 4, 5, 2, 3, 1, 0]
        );
        assert_eq!(clipped.indices, [3, 1, 2, 0]);
        let text = "אבabc";
        let line = Levels::with_objects(text, None, true, std::slice::from_ref(&(0..4)))
            .unwrap()
            .expect("mixed");
        assert!(!line.rtl());
        assert_eq!(
            line.order(text, 0..text.len(), &[0, 2, 4, 5, 6])
                .unwrap()
                .indices,
            [1, 0, 2, 3, 4]
        );
    }

    #[test]
    fn every_store_certificate_implies_plain() {
        use romacs_store::{Text, TextPiece};

        for ch in (char::MIN..=char::MAX).filter(|&ch| !plain(ch)) {
            let text = Text::new(&TextPiece::plain(ch.encode_utf8(&mut [0; 4])));
            assert!(!text.basic_ltr(0..text.len_bytes(), |_| true), "{ch:?}");
        }
    }

    #[test]
    fn fast_path_requires_plain_text_and_a_non_rtl_base() {
        for text in [
            "",
            "abc (1)\t",
            "Ελληνικά",
            "汉字",
            "\u{e000}\u{f0000}\u{100000}",
        ] {
            assert!(simple(text).unwrap());
            assert!(Levels::new(text, None, false).unwrap().is_none());
            assert!(Levels::new(text, Some(false), true).unwrap().is_none());
            let rtl = Levels::new(text, Some(true), false)
                .unwrap()
                .expect("forced RTL");
            assert!(rtl.rtl() && rtl.rtl_at(text.len()));
        }
        for text in [
            "א",
            "س",
            "١٢",
            "a\u{301}",
            "\u{200e}",
            "\u{202e}abc",
            "\u{2066}a\u{2069}",
            "क",
        ] {
            assert!(!simple(text).unwrap(), "{text:?}");
        }
        assert_eq!(visual("", Some(true)), "");
        assert_eq!(visual("A 23!", Some(true)), "!A 23");
    }

    #[test]
    fn numbers_stay_readable_in_both_base_directions() {
        assert_eq!(
            visual("שלום עולם 123 English", None),
            "English 123 םלוע םולש"
        );
        assert_eq!(
            visual("السلام عليكم 123 English", None),
            "English 123 مكيلع مالسلا"
        );
        assert_eq!(visual("abc שלום 123!", None), "abc 123 םולש!");
        assert_eq!(visual("سلام ١٢٣!", Some(false)), "١٢٣ مالس!");
    }

    #[test]
    fn graphemes_move_whole() {
        assert_eq!(visual("a שָׁב b", None), "a בשָׁ b");
        assert_eq!(visual("a مَرْ b", None), "a رْمَ b");
        assert_eq!(visual("א👩‍💻ב", None), "ב👩‍💻א");
    }

    #[test]
    fn bracket_pairing_resolves_the_closing_bracket_inside_an_ltr_sentence() {
        let text = "a (אב) ג";
        let close = "a (אב".len();
        let paired = Levels::new(text, None, false).unwrap().expect("paired");
        let unpaired = Levels::new(text, None, true).unwrap().expect("unpaired");
        assert!(!paired.rtl_at(close));
        assert!(unpaired.rtl_at(close));
        assert_eq!(visual(text, None), "a (בא) ג");
    }

    #[test]
    fn first_strong_ignores_isolates_but_wrapped_text_keeps_its_context() {
        let text = "\u{2067}א 12 ב\u{2069} c";
        let levels = Levels::new(text, None, false).unwrap().expect("isolate");
        assert!(!levels.rtl());
        let start = "\u{2067}א ".len();
        let end = start + "12 ב".len();
        assert_eq!(
            levels
                .order(text, start..end, &[start, start + 1, start + 2, start + 3])
                .unwrap()
                .indices,
            [3, 2, 0, 1]
        );
    }

    #[test]
    fn wrapping_resets_trailing_spaces_without_changing_the_hard_line() {
        let text = "a אב  ג";
        let levels = Levels::new(text, None, false).unwrap().expect("mixed line");
        let spaces = "a אב".len();
        let starts = [2, 4, spaces, spaces + 1, spaces + 2];
        assert_eq!(
            levels
                .order(text, 2..spaces + 2, &starts[..4])
                .unwrap()
                .indices,
            [1, 0, 2, 3]
        );
        assert!(levels.rtl_at(spaces));
        let wrapped = levels.order(text, 2..spaces + 2, &starts[..4]).unwrap();
        assert!(!wrapped.levels[2].is_rtl() && !wrapped.levels[3].is_rtl());
        assert_eq!(
            levels.order(text, 2..text.len(), &starts).unwrap().indices,
            [4, 3, 2, 1, 0]
        );
    }

    #[test]
    fn oversized_row_keeps_its_paragraph_levels_and_byte_origin() {
        let text = format!("ا {}", "שלום 42 abc ".repeat(5200));
        let offset = "ا ".len();
        let starts: Vec<_> = text[offset..]
            .char_indices()
            .map(|(i, _)| offset + i)
            .collect();
        assert!(text.len() - offset >= super::worker::LARGE);
        let levels = Levels::new(&text, None, false).unwrap().unwrap();
        let expected = Levels::resolve(&text, None, false);
        assert_eq!(levels.resolved, expected.resolved);
        let row = offset..text.len();
        assert_eq!(
            levels.order(&text, row.clone(), &starts).unwrap(),
            expected.order_row(&text, row, &starts)
        );
    }

    #[test]
    fn oversized_row_keeps_clipped_objects_and_source_offsets() {
        let text = format!("אבxy{}z\u{202e}אabc", "א".repeat(worker::LARGE / 2));
        let suffix = text.len() - 3;
        let objects = [4..6, suffix - 6..suffix];
        let levels = Levels::with_objects(&text, None, false, &objects)
            .unwrap()
            .unwrap();
        for range in [5..text.len(), 5..suffix - 2] {
            let starts: Vec<_> = text[range.clone()]
                .char_indices()
                .map(|(i, _)| range.start + i)
                .collect();
            assert!(range.len() >= worker::LARGE);
            assert_eq!(
                levels.order(&text, range.clone(), &starts).unwrap(),
                levels.order_row(&text, range, &starts)
            );
        }
    }

    #[test]
    fn wrapped_rows_match_full_line_resolution_for_all_breaks() {
        for text in [
            "א a   b\t12 ־",
            "a\u{202e}ab c \u{202c}d",
            "x\u{2068}א 1\u{2069} \tא",
            "ا \u{200c} \u{2066}xyz\u{2069}ب",
        ] {
            let offsets: Vec<_> = text
                .char_indices()
                .map(|(i, _)| i)
                .chain([text.len()])
                .collect();
            for base in [None, Some(true), Some(false)] {
                let levels = Levels::new(text, base, false)
                    .unwrap()
                    .expect("complex line");
                let info = ParagraphBidiInfo::new(
                    text,
                    base.map(|rtl| if rtl { Level::rtl() } else { Level::ltr() }),
                );
                for (i, &from) in offsets.iter().enumerate() {
                    for (j, &to) in offsets.iter().enumerate().skip(i + 1) {
                        let row = from..to;
                        let expected = info.reordered_levels(row.clone());
                        assert_eq!(levels.row_levels(text, row.clone()), expected[row.clone()]);
                        let chars: Vec<_> = offsets[i..j].iter().map(|&k| expected[k]).collect();
                        let ordered = levels.order(text, row, &offsets[i..j]).unwrap();
                        assert_eq!(ordered.levels, chars);
                        assert_eq!(ordered.indices, ParagraphBidiInfo::reorder_visual(&chars));
                    }
                }
            }
        }
    }
}
