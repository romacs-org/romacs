//! Images shown by text: a cell holding U+10EEEE names, by its colours and
//! combining marks, which part of which image belongs there.

pub(super) use alacritty_terminal::term::cell::IMAGE_PLACEHOLDER as PLACEHOLDER;

use alacritty_terminal::term::cell::Cell;
use alacritty_terminal::vte::ansi::Color;

/// What one cell asks for. The image may not exist, and may have fewer cells.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Tile {
    /// Of the grid.
    pub column: usize,
    pub image: u32,
    /// Zero stands for any.
    pub placement: u32,
    /// Of the image.
    pub image_row: u32,
    pub image_column: u32,
}

/// The tiles of one row of the grid, from the left. Values a placeholder leaves
/// out come from the one beside it.
pub(super) fn resolve<'a>(cells: impl IntoIterator<Item = &'a Cell>) -> impl Iterator<Item = Tile> {
    let mut left = None;
    cells.into_iter().enumerate().filter_map(move |(column, cell)| {
        left = if cell.c == PLACEHOLDER { read(column, cell, left) } else { None };
        left
    })
}

fn read(column: usize, cell: &Cell, left: Option<Tile>) -> Option<Tile> {
    let low = number(cell.fg)?;
    let placement = cell.underline_color().and_then(number).unwrap_or(0);
    let marks = cell.zerowidth().unwrap_or_default();
    let mark = |at: usize| marks.get(at).and_then(|&mark| value(mark));
    let (row, image_column, high) = (mark(0), mark(1), mark(2).filter(|&high| high < 256));
    let agrees = |mark: Option<u32>, expected| mark.is_none_or(|mark| mark == expected);
    let continued = left.filter(|left| {
        left.image & 0xff_ffff == low
            && left.placement == placement
            && agrees(row, left.image_row)
            && agrees(image_column, left.image_column + 1)
            && agrees(high, left.image >> 24)
    });
    Some(match continued {
        Some(left) => Tile { column, image_column: left.image_column + 1, ..left },
        None => Tile {
            column,
            image: high.unwrap_or(0) << 24 | low,
            placement,
            image_row: row.unwrap_or(0),
            image_column: image_column.unwrap_or(0),
        },
    })
}

/// The number a program wrote as a colour. A theme's own colours are none.
fn number(color: Color) -> Option<u32> {
    match color {
        Color::Spec(rgb) => Some(u32::from_be_bytes([0, rgb.r, rgb.g, rgb.b])),
        Color::Indexed(index) => Some(index.into()),
        Color::Named(name) => u32::try_from(name as usize).ok().filter(|&index| index < 16),
    }
}

fn value(mark: char) -> Option<u32> {
    MARKS.binary_search(&mark.into()).ok().and_then(|index| u32::try_from(index).ok())
}

/// The combining marks that stand for 0 to 296, as in Kitty's
/// rowcolumn-diacritics.txt. They ascend.
const MARKS: [u32; 297] = [
    0x305, 0x30d, 0x30e, 0x310, 0x312, 0x33d, 0x33e, 0x33f, 0x346, 0x34a, 0x34b, 0x34c, 0x350, 0x351, 0x352, 0x357,
    0x35b, 0x363, 0x364, 0x365, 0x366, 0x367, 0x368, 0x369, 0x36a, 0x36b, 0x36c, 0x36d, 0x36e, 0x36f, 0x483, 0x484,
    0x485, 0x486, 0x487, 0x592, 0x593, 0x594, 0x595, 0x597, 0x598, 0x599, 0x59c, 0x59d, 0x59e, 0x59f, 0x5a0, 0x5a1,
    0x5a8, 0x5a9, 0x5ab, 0x5ac, 0x5af, 0x5c4, 0x610, 0x611, 0x612, 0x613, 0x614, 0x615, 0x616, 0x617, 0x657, 0x658,
    0x659, 0x65a, 0x65b, 0x65d, 0x65e, 0x6d6, 0x6d7, 0x6d8, 0x6d9, 0x6da, 0x6db, 0x6dc, 0x6df, 0x6e0, 0x6e1, 0x6e2,
    0x6e4, 0x6e7, 0x6e8, 0x6eb, 0x6ec, 0x730, 0x732, 0x733, 0x735, 0x736, 0x73a, 0x73d, 0x73f, 0x740, 0x741, 0x743,
    0x745, 0x747, 0x749, 0x74a, 0x7eb, 0x7ec, 0x7ed, 0x7ee, 0x7ef, 0x7f0, 0x7f1, 0x7f3, 0x816, 0x817, 0x818, 0x819,
    0x81b, 0x81c, 0x81d, 0x81e, 0x81f, 0x820, 0x821, 0x822, 0x823, 0x825, 0x826, 0x827, 0x829, 0x82a, 0x82b, 0x82c,
    0x82d, 0x951, 0x953, 0x954, 0xf82, 0xf83, 0xf86, 0xf87, 0x135d, 0x135e, 0x135f, 0x17dd, 0x193a, 0x1a17, 0x1a75,
    0x1a76, 0x1a77, 0x1a78, 0x1a79, 0x1a7a, 0x1a7b, 0x1a7c, 0x1b6b, 0x1b6d, 0x1b6e, 0x1b6f, 0x1b70, 0x1b71, 0x1b72,
    0x1b73, 0x1cd0, 0x1cd1, 0x1cd2, 0x1cda, 0x1cdb, 0x1ce0, 0x1dc0, 0x1dc1, 0x1dc3, 0x1dc4, 0x1dc5, 0x1dc6, 0x1dc7,
    0x1dc8, 0x1dc9, 0x1dcb, 0x1dcc, 0x1dd1, 0x1dd2, 0x1dd3, 0x1dd4, 0x1dd5, 0x1dd6, 0x1dd7, 0x1dd8, 0x1dd9, 0x1dda,
    0x1ddb, 0x1ddc, 0x1ddd, 0x1dde, 0x1ddf, 0x1de0, 0x1de1, 0x1de2, 0x1de3, 0x1de4, 0x1de5, 0x1de6, 0x1dfe, 0x20d0,
    0x20d1, 0x20d4, 0x20d5, 0x20d6, 0x20d7, 0x20db, 0x20dc, 0x20e1, 0x20e7, 0x20e9, 0x20f0, 0x2cef, 0x2cf0, 0x2cf1,
    0x2de0, 0x2de1, 0x2de2, 0x2de3, 0x2de4, 0x2de5, 0x2de6, 0x2de7, 0x2de8, 0x2de9, 0x2dea, 0x2deb, 0x2dec, 0x2ded,
    0x2dee, 0x2def, 0x2df0, 0x2df1, 0x2df2, 0x2df3, 0x2df4, 0x2df5, 0x2df6, 0x2df7, 0x2df8, 0x2df9, 0x2dfa, 0x2dfb,
    0x2dfc, 0x2dfd, 0x2dfe, 0x2dff, 0xa66f, 0xa67c, 0xa67d, 0xa6f0, 0xa6f1, 0xa8e0, 0xa8e1, 0xa8e2, 0xa8e3, 0xa8e4,
    0xa8e5, 0xa8e6, 0xa8e7, 0xa8e8, 0xa8e9, 0xa8ea, 0xa8eb, 0xa8ec, 0xa8ed, 0xa8ee, 0xa8ef, 0xa8f0, 0xa8f1, 0xaab0,
    0xaab2, 0xaab3, 0xaab7, 0xaab8, 0xaabe, 0xaabf, 0xaac1, 0xfe20, 0xfe21, 0xfe22, 0xfe23, 0xfe24, 0xfe25, 0xfe26,
    0x10a0f, 0x10a38, 0x1d185, 0x1d186, 0x1d187, 0x1d188, 0x1d189, 0x1d1aa, 0x1d1ab, 0x1d1ac, 0x1d1ad, 0x1d242, 0x1d243,
    0x1d244,
];

/// The mark that stands for NUMBER.
#[cfg(test)]
pub(super) fn mark(number: u32) -> char {
    char::from_u32(MARKS[number as usize]).unwrap()
}

#[cfg(test)]
mod tests {
    use alacritty_terminal::Term;
    use alacritty_terminal::event::VoidListener;
    use alacritty_terminal::index::Line;
    use alacritty_terminal::term::{Config, test::TermSize};
    use alacritty_terminal::vte::ansi::{Processor, StdSyncHandler};

    use super::*;

    /// The first row of a terminal that read `text`. In it `P` is a placeholder
    /// and `{7}` the mark for 7.
    fn tiles(text: &str) -> Vec<Tile> {
        let mut bytes = String::new();
        for (at, part) in text.replace('P', "\u{10EEEE}").split('{').enumerate() {
            let (mark, rest) = if at == 0 { ("", part) } else { part.split_once('}').unwrap() };
            bytes.extend(mark.parse::<usize>().ok().and_then(|n| char::from_u32(MARKS[n])));
            bytes.push_str(rest);
        }
        let mut term = Term::new(Config::default(), &TermSize::new(80, 3), VoidListener);
        Processor::<StdSyncHandler>::new().advance(&mut term, bytes.as_bytes());
        resolve(&term.grid()[Line(0)]).collect()
    }

    fn tile(column: usize, image: u32, placement: u32, [image_row, image_column]: [u32; 2]) -> Tile {
        Tile { column, image, placement, image_row, image_column }
    }

    fn full(high: u32, low: u32) -> u32 {
        high << 24 | low
    }

    /// The terminal must give a placeholder one cell and its marks none.
    #[test]
    fn terminal_placeholders_take_one_cell_with_any_mark() {
        for (number, mark) in [(0, 0x305), (50, 0x5ab), (55, 0x611), (255, 0xa8e5), (256, 0xa8e6), (296, 0x1d244)] {
            assert_eq!(MARKS[number], mark, "{number}");
        }
        for n in 0..297 {
            let high = if n < 256 { n } else { 0 };
            let row = format!("\x1b[38;5;42mP{{{n}}}{{{n}}}{{{n}}}xP");
            assert_eq!(tiles(&row), [tile(0, full(high, 42), 0, [n, n]), tile(2, 42, 0, [0, 0])], "{n}");
        }
    }

    #[test]
    fn terminal_placeholders_inherit_only_what_agrees() {
        let cases: [(&str, &str, &[Tile]); 14] = [
            ("nothing marked", "\x1b[38;5;9mPP", &[tile(0, 9, 0, [0, 0]), tile(1, 9, 0, [0, 1])]),
            ("same row", "\x1b[38;5;9mP{4}{7}P{4}", &[tile(0, 9, 0, [4, 7]), tile(1, 9, 0, [4, 8])]),
            ("another row", "\x1b[38;5;9mP{4}{7}P{5}", &[tile(0, 9, 0, [4, 7]), tile(1, 9, 0, [5, 0])]),
            ("a column left out", "\x1b[38;5;9mP{4}{7}P{4}{9}", &[tile(0, 9, 0, [4, 7]), tile(1, 9, 0, [4, 9])]),
            ("text between", "\x1b[38;5;9mP{4}{7} P", &[tile(0, 9, 0, [4, 7]), tile(2, 9, 0, [0, 0])]),
            ("another image", "\x1b[38;5;9mP{4}{7}\x1b[38;5;8mP", &[tile(0, 9, 0, [4, 7]), tile(1, 8, 0, [0, 0])]),
            ("same high byte", "\x1b[38;5;9mP{4}{7}{2}P{4}{8}", &[
                tile(0, full(2, 9), 0, [4, 7]),
                tile(1, full(2, 9), 0, [4, 8]),
            ]),
            ("another high byte", "\x1b[38;5;9mP{4}{7}{2}P{4}{8}{3}P", &[
                tile(0, full(2, 9), 0, [4, 7]),
                tile(1, full(3, 9), 0, [4, 8]),
                tile(2, full(3, 9), 0, [4, 9]),
            ]),
            ("no high byte can be 256", "\x1b[38;5;9mP{4}{7}{2}P{4}{8}{256}", &[
                tile(0, full(2, 9), 0, [4, 7]),
                tile(1, full(2, 9), 0, [4, 8]),
            ]),
            ("placements", "\x1b[38;5;9;58;5;3mP{4}{7}P\x1b[58;2;0;1;0mP", &[
                tile(0, 9, 3, [4, 7]),
                tile(1, 9, 3, [4, 8]),
                tile(2, 9, 256, [0, 0]),
            ]),
            ("placement 0 is any", "\x1b[38;5;9mP{4}{7}\x1b[58;5;0mP", &[tile(0, 9, 0, [4, 7]), tile(1, 9, 0, [4, 8])]),
            ("the first 16 colours", "\x1b[31mP{4}\x1b[38;5;1mP\x1b[97mP", &[
                tile(0, 1, 0, [4, 0]),
                tile(1, 1, 0, [4, 1]),
                tile(2, 15, 0, [0, 0]),
            ]),
            ("no colour names no image", "P{4}{7}\x1b[38;5;9mP", &[tile(1, 9, 0, [0, 0])]),
            ("an unknown mark is none", "\x1b[38;5;9mP{4}{7}P\u{301}{8}", &[
                tile(0, 9, 0, [4, 7]),
                tile(1, 9, 0, [4, 8]),
            ]),
        ];
        for (name, text, expected) in cases {
            assert_eq!(tiles(text), expected, "{name}");
        }
    }
}
