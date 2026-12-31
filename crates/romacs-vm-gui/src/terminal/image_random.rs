//! Any sequence of what programs and users do leaves the images that the text
//! on the grid names, and nothing else. The test keeps its own account of the
//! images, so it does not ask the code it checks.

use std::collections::BTreeMap;

use alacritty_terminal::index::Line;

use super::seen::Seen;
use super::states::sent;
use super::text::{colour, image};
use super::*;
use crate::terminal::placeholders::{PLACEHOLDER, mark, resolve};

struct Dice(u64);

impl Dice {
    fn roll(&mut self, sides: u32) -> u32 {
        self.0 = self.0.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
        u32::try_from((self.0 >> 33) % u64::from(sides)).unwrap()
    }
}

/// An image placed for text: its colour and its cells.
#[derive(Clone, Copy)]
struct Virtual {
    value: u8,
    columns: u32,
    rows: u32,
}

/// Images of text have values from 1 to 199 and those at the cursor 200.
const DIRECT: u8 = 200;

/// By column: a value, and which cell of how many.
type Cells = BTreeMap<usize, (u8, [u32; 4])>;

struct Play {
    h: Harness,
    seen: Seen,
    dice: Dice,
    /// By screen: (image, placement) and the age.
    placed: [BTreeMap<(u32, u32), (u64, Virtual)>; 2],
    /// The value of each image that was sent.
    sent: BTreeMap<u32, u8>,
    age: u64,
}

impl Play {
    fn new(seed: u64, columns: usize, rows: usize, history: usize) -> Self {
        let mut h = Harness::new();
        let config = Config { scrolling_history: history, ..Config::default() };
        h.term = Term::new(config, &TermSize::new(columns, rows), h.tap.listener.clone());
        Self { h, seen: Seen::default(), dice: Dice(seed), placed: Default::default(), sent: BTreeMap::new(), age: 0 }
    }

    fn screen(&self) -> usize {
        usize::from(self.h.term.mode().contains(TermMode::ALT_SCREEN))
    }

    /// One of three images. Two differ in their high byte only.
    fn id(&mut self) -> u32 {
        [5, 5 | 7 << 24, 6][self.dice.roll(3) as usize]
    }

    fn place(&mut self, id: u32, name: u32, columns: u32, rows: u32) {
        self.age += 1;
        let placed = Virtual { value: self.sent[&id], columns, rows };
        let screen = self.screen();
        self.placed[screen].insert((id, name), (self.age, placed));
    }

    fn upload(&mut self) {
        let (id, columns, rows) = (self.id(), 2 + 2 * self.dice.roll(4), 1 + self.dice.roll(3));
        self.placed.iter_mut().for_each(|placed| placed.retain(|(image, _), _| *image != id));
        let value = u8::try_from(1 + self.age % 199).unwrap();
        self.sent.insert(id, value);
        self.place(id, 0, columns, rows);
        self.h.send(&image(id, columns, rows, value));
    }

    /// Place an image again.
    fn again(&mut self) {
        let (id, name, columns, rows) = (self.id(), self.dice.roll(3), 2 + self.dice.roll(8), 1 + self.dice.roll(3));
        self.h.send(&format!("\x1b_Ga=p,i={id},p={name},c={columns},r={rows},U=1\x1b\\"));
        let known = self.h.replies.try_iter().last().unwrap().contains(";OK");
        assert!(known || self.placed.iter().all(|placed| placed.keys().all(|key| key.0 != id)));
        if known {
            self.place(id, name, columns, rows);
        }
    }

    /// Show an image at the cursor, on what text shows there.
    fn direct(&mut self) {
        let (columns, rows, still) = (1 + self.dice.roll(6), 1 + self.dice.roll(3), self.dice.roll(2));
        self.h.send(&sent(&format!("q=2,a=T,f=32,s=1,v=1,i=9,c={columns},r={rows},C={still}"), &[DIRECT; 4]));
    }

    fn delete(&mut self) {
        let (id, name, free) = (self.id(), self.dice.roll(3), self.dice.roll(2) == 0);
        let screen = self.screen();
        self.placed[screen].retain(|&(image, placement), _| image != id || (name != 0 && placement != name));
        self.h.send(&format!("\x1b_Gq=2,a=d,d={},i={id},p={name}\x1b\\", if free { 'I' } else { 'i' }));
    }

    /// Placeholders with all marks, with few, or with some beyond the image.
    fn text(&mut self) {
        let (id, name, row, from, count) =
            (self.id(), self.dice.roll(3), self.dice.roll(4), self.dice.roll(4), 1 + self.dice.roll(12));
        let bare = self.dice.roll(2) == 0;
        let cell = |column: u32| match column {
            _ if bare && column != from => PLACEHOLDER.to_string(),
            _ => [PLACEHOLDER, mark(row), mark(column), mark(id >> 24)].iter().collect(),
        };
        let cells: String = (from..from + count).map(cell).collect();
        self.h.send(&format!("\x1b[58;5;{name}m{}{cells}\x1b[39;59m", colour(id)));
    }

    fn terminal(&mut self) {
        let n = 1 + self.dice.roll(3);
        let (row, column) = (1 + self.dice.roll(8), 1 + self.dice.roll(14));
        let sequence = match self.dice.roll(24) {
            0..4 => format!("\x1b[{row};{column}H"),
            4..8 => "\r\n".repeat(n as usize),
            8 => format!("\x1b[{n}S"),
            9 => format!("\x1b[{n}T"),
            10 => "\x1bM".into(),
            11 => format!("\x1b[{};{}r", row.min(4), 4 + n),
            12 => "\x1b[r".into(),
            13 => format!("\x1b[{n}L"),
            14 => format!("\x1b[{n}M"),
            15 => format!("\x1b[{n}@"),
            16 => format!("\x1b[{n}P"),
            17 => "\x1b[K".into(),
            18 => "\x1b[2J".into(),
            19 => "\x1b[3J".into(),
            20 => "\x1b[?1049h".into(),
            21 => "\x1b[?1049l".into(),
            22 => "\x1b[1;3H\x1b_Gq=2,a=d,d=a\x1b\\".into(),
            _ => "\x1b[1;3H\x1b_Gq=2,a=d,d=A\x1b\\".into(),
        };
        self.h.send(&sequence);
    }

    fn step(&mut self) {
        match self.dice.roll(40) {
            0..14 => self.text(),
            14..17 => self.h.send("words"),
            17..29 => self.terminal(),
            29 | 30 => self.upload(),
            31..33 => self.again(),
            33 => self.delete(),
            34 => self.direct(),
            35 | 36 => {
                let (columns, rows) = (6 + self.dice.roll(12), 3 + self.dice.roll(6));
                self.h.dimensions(columns as usize, rows as usize);
            }
            37 if self.dice.roll(4) == 0 => {
                self.h.send("\x1bc");
                self.placed = Default::default();
            }
            38 if self.dice.roll(4) == 0 => self.attach(),
            _ => self.publish(),
        }
    }

    /// A new session gets the screen first and then the history.
    fn attach(&mut self) {
        self.h.publisher = Publisher::default();
        self.seen = Seen::default();
        let first = self.h.capture_wanted(false).unwrap();
        self.seen.apply(&self.h, first);
        // More may happen before the rest is sent.
        self.text();
        self.publish();
    }

    fn publish(&mut self) {
        self.seen.update(&mut self.h);
        self.check();
    }

    /// Every row shows what its text names.
    fn check(&self) {
        assert!(lock(&self.h.tap.shared).images.agrees(), "a placement and its cells tell different stories");
        let grid = self.h.term.grid();
        for at in grid.topmost_line().0..=grid.bottommost_line().0 {
            let named = resolve(&grid[Line(at)]).filter_map(|tile| Some((tile.column, self.wanted(&tile)?)));
            let shown = self.seen.line(at as isize).iter().map(|slice| (slice.column, self.shown(slice)));
            let (named, shown): (Cells, Cells) = (named.collect(), shown.collect());
            for (column, cell) in &shown {
                assert!(cell.0 == DIRECT || named.get(column) == Some(cell), "line {at}, column {column}: {cell:?}");
            }
            for (column, cell) in &named {
                assert!(shown.contains_key(column), "line {at}, column {column} lacks {cell:?}");
            }
        }
    }

    /// The value and the share of the image, in cells, that TILE names.
    fn wanted(&self, tile: &crate::terminal::placeholders::Tile) -> Option<(u8, [u32; 4])> {
        let any = tile.placement == 0;
        let named = self.placed[self.screen()].iter();
        let named = named.filter(|((id, name), _)| *id == tile.image && (any || *name == tile.placement));
        let (_, Virtual { value, columns, rows }) = named.map(|(_, placed)| *placed).max_by_key(|placed| placed.0)?;
        (tile.image_column < columns && tile.image_row < rows)
            .then_some((value, [tile.image_column, tile.image_row, columns, rows]))
    }

    fn shown(&self, slice: &crate::terminal::proto::Slice) -> (u8, [u32; 4]) {
        let raster = &self.seen.rasters[&slice.key];
        let value = raster.rgba.chunks(4).find(|pixel| pixel[3] == 255 || pixel[0] == DIRECT).unwrap()[0];
        let [x, y, width, height] = slice.source;
        (value, [x / width, y / height, raster.width / width, raster.height / height])
    }
}

#[test]
fn what_is_shown_is_what_the_text_names() {
    for seed in 0..400 {
        let mut play = Play::new(seed, 12, 6, 12);
        for _ in 0..250 {
            play.step();
        }
        play.publish();
    }
}
