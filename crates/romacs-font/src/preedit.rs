//! Map IME byte offsets to the same visual clusters that supplied the ink.
use romacs_display_protocol::font::ResolvedGlyph;
use std::ops::Range;
use unicode_bidi::BidiInfo;
use unicode_segmentation::UnicodeSegmentation;

struct Cell {
    bytes: Range<usize>,
    left: f32,
    right: f32,
    rtl: bool,
}

/// Logical pixels in a single, independently composed line.
#[derive(Default)]
pub struct Preedit {
    cells: Vec<Cell>,
    pub width: f32,
    pub rtl: bool,
}

impl Preedit {
    /// Glyphs arrive in paint order. Each fallback run starts its byte
    /// offsets at zero. Keep marks grouped with their base.
    pub fn append(&mut self, offset: usize, glyphs: &[ResolvedGlyph]) {
        for cluster in glyphs.chunk_by(|a, b| a.cluster_start == b.cluster_start) {
            let first = &cluster[0];
            let bytes = offset + first.cluster_start as usize..offset + first.cluster_end as usize;
            let left = self.width;
            self.width += cluster.iter().map(|g| g.x_advance).sum::<f32>();
            self.cells.push(Cell {
                bytes,
                left,
                right: self.width,
                rtl: false,
            });
        }
    }

    /// Resolve direction once on the complete text, before caching.
    #[must_use]
    pub fn finish(mut self, text: &str) -> Self {
        let bidi = BidiInfo::new(text, None);
        let mut levels = bidi.levels.clone();
        for paragraph in &bidi.paragraphs {
            let range = paragraph.range.clone();
            let reset = bidi.reordered_levels(paragraph, range.clone());
            levels[range.clone()].copy_from_slice(&reset[range]);
        }
        self.rtl = bidi.paragraphs.first().is_some_and(|p| p.level.is_rtl());
        for mut cell in std::mem::take(&mut self.cells) {
            cell.rtl = levels
                .get(cell.bytes.start)
                .is_some_and(unicode_bidi::Level::is_rtl);
            self.split_cluster(text, cell);
        }
        self
    }

    // A ligature may contain several insertion stops. Divide its advance
    // between graphemes without splitting a pointed letter or a joined emoji.
    fn split_cluster(&mut self, text: &str, cell: Cell) {
        let Some(span) = text.get(cell.bytes.clone()) else {
            return;
        };
        let count = span.graphemes(true).count();
        if count <= 1 {
            self.cells.push(cell);
            return;
        }
        let step = (cell.right - cell.left)
            / romacs_display_protocol::px::of(u32::try_from(count).unwrap_or(u32::MAX));
        let mut left = if cell.rtl { cell.right } else { cell.left };
        for (index, part) in span.grapheme_indices(true) {
            let start = cell.bytes.start + index;
            if cell.rtl {
                left -= step;
            }
            self.cells.push(Cell {
                bytes: start..start + part.len(),
                left,
                right: left + step,
                rtl: cell.rtl,
            });
            if !cell.rtl {
                left += step;
            }
        }
    }

    /// At a split use the following cluster's leading edge. At the end
    /// of the string use the paragraph's reading end.
    #[must_use]
    pub fn caret(&self, byte: usize) -> f32 {
        if let Some(cell) = self.cells.iter().find(|c| c.bytes.contains(&byte)) {
            if cell.rtl { cell.right } else { cell.left }
        } else if self.rtl {
            0.0
        } else {
            self.width
        }
    }

    /// A single logical selection may paint disjoint intervals.
    pub fn selection(&self, a: usize, b: usize) -> impl Iterator<Item = Range<f32>> + '_ {
        self.cells
            .iter()
            .filter(move |c| a != b && c.bytes.start < a.max(b) && a.min(b) < c.bytes.end)
            .map(|c| c.left..c.right)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn map(text: &str, spans: &[Range<usize>]) -> Preedit {
        let mut map = Preedit::default();
        for bytes in spans {
            let left = map.width;
            map.width += 10.0;
            map.cells.push(Cell {
                bytes: bytes.clone(),
                left,
                right: map.width,
                rtl: false,
            });
        }
        map.finish(text)
    }

    #[test]
    fn trailing_isolate_space_uses_line_direction() {
        let line = map("a\u{2067}אב \u{2069}", &[0..1, 6..8, 4..6, 8..9, 9..12]);
        assert!(line.caret(8) < line.caret(9));
    }

    #[test]
    fn mixed_selection_can_cross_a_visual_gap() {
        let mix = map("xאבy", &[0..1, 3..5, 1..3, 5..6]);
        assert_eq!(
            mix.selection(3, 0).collect::<Vec<_>>(),
            [0.0..10.0, 20.0..30.0]
        );
        assert_eq!(mix.selection(2, 2).count(), 0);
        assert!(mix.caret(1) > mix.caret(3));
    }

    #[test]
    fn ligature_has_an_inner_stop_but_marks_stay_with_their_base() {
        let rtl = map("لابَ", &[4..8, 0..4]);
        assert!(rtl.rtl);
        assert!(rtl.caret(0) > rtl.caret(2) && rtl.caret(2) > rtl.caret(4));
        assert_eq!(rtl.caret(4).to_bits(), rtl.caret(6).to_bits());
        assert!(rtl.caret(8) < rtl.caret(6));
    }
}
