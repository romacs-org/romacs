//! How wide a line of a window is, and what marks where it is cut.
use super::{Kept, gutter};
use crate::wrap::{Context, Mode};
use crate::{faces, px};
use romacs_layout_input::{Hscroll, LineNumbers, LineWrap, Room, Sides, Spacing};

/// The line-wrapping geometry of a window, for its layout and its questions.
pub(crate) struct WrapGeom {
    pub(crate) width: f32,
    pub(crate) truncate: bool,
    pub(crate) word: bool,
    pub(crate) special: char,
    pub(crate) left_glyph: char,
    glyphs_mark: [bool; 2],
    special_width: f32,
    dollar: f32,
    pub(crate) tab_width: u32,
    pub(crate) numbers_cell: f32,
    /// The default face's cell.
    cell: f32,
    spacing: Spacing,
}

impl WrapGeom {
    #[expect(clippy::too_many_arguments, reason = "shared window wrap geometry computed once per pass")]
    pub(crate) fn new(
        width: u32, wrap: LineWrap, hscroll: Hscroll, (tab_width, spacing): (u32, Spacing),
        fringes: [u32; 2], line_glyphs: [Option<char>; 2], numbers_cell: f32,
        default: &faces::Realized, kept: &mut Kept,
    ) -> Self {
        let truncate = wrap == LineWrap::Truncate || !hscroll.is_zero();
        let word = wrap == LineWrap::Word && !truncate;
        let [truncation, continuation] = line_glyphs;
        let special = if truncate { truncation.unwrap_or('$') } else { continuation.unwrap_or('\\') };
        let glyphs_mark = fringes.map(|width| width == 0);
        let special_width = if glyphs_mark.contains(&true) { default.advance(special, kept.faces, kept.fonts) } else { 0.0 };
        let left_glyph = truncation.unwrap_or('$');
        let dollar = if glyphs_mark.contains(&true) { default.advance(left_glyph, kept.faces, kept.fonts) } else { 0.0 };
        Self { width: px::of(width), truncate, word, special, left_glyph, glyphs_mark, special_width, dollar, tab_width, numbers_cell, cell: default.metrics.2, spacing }
    }

    /// Each missing fringe costs space on its own physical side. A
    /// continuation takes the left fringe in a right-to-left paragraph.
    #[inline]
    pub(crate) fn directed(&self, mut context: Context, rtl: bool) -> Context {
        let leading = usize::from(rtl);
        context.glyphs_mark = self.glyphs_mark[1 - leading];
        context.last_x = context.width - if context.glyphs_mark { self.special_width } else { 0.0 };
        context.dollar = if self.glyphs_mark[leading] { self.dollar } else { 0.0 };
        context
    }

    /// What is beside the text of the line at `LINE_START`: its number's
    /// width, and SIDES as far as they fit.
    #[inline]
    pub(crate) fn beside(&self, line_numbers: Option<&LineNumbers>, line_start: usize, sides: Sides) -> (f32, Sides) {
        let gutter = gutter(line_numbers, self.numbers_cell, line_start).0;
        (gutter, sides.within(self.width - gutter - self.cell))
    }

    /// The context of the line at `LINE_START`, with SIDES free around it, as
    /// far as they fit: as in a window that much narrower.
    #[inline]
    pub(crate) fn context(&self, line_numbers: Option<&LineNumbers>, (line_start, sides): (usize, Sides), shift: f32, ghosts: Option<std::rc::Rc<[u64]>>) -> Context {
        let (gutter, sides) = self.beside(line_numbers, line_start, sides);
        let (x0, width) = (gutter + f32::from(sides.left), self.width - f32::from(sides.right));
        self.directed(Context {
            width,
            mode: if self.truncate { Mode::Truncate } else if self.word { Mode::Word } else { Mode::Window },
            last_x: width, glyphs_mark: false, special: self.special,
            left_glyph: self.left_glyph, dollar: 0.0, tab_width: self.tab_width,
            x0,
            number_cell: self.numbers_cell, numbered: line_numbers.is_some(), shift, room: Room { spacing: self.spacing, sides }, ghosts,
        }, false)
    }
}
