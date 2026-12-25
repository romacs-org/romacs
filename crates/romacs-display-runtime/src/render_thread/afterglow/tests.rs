//! What a selection leaves glowing from frame to frame: rows of 20 px,
//! four of them shown at a time out of a longer list. A selected row is laid
//! out again in its own face, which fills the rest of its line, with a bar
//! before it, so it has another id in each frame and one glyph more.
use super::*;
use romacs_display_protocol::display_rows::{Look, PlacedRow, RowExtra, RowGlyph, RowInk};
use romacs_display_protocol::frame_time::observe_platform_now;
use romacs_display_protocol::types::Px;
use romacs_display_protocol::{BoxVerticalEdges, FaceId};
use std::time::Duration;

const WINDOW: DisplayWindowId = DisplayWindowId::new(1);
const HIGH: f32 = 20.0;

struct List {
    rows: Vec<Arc<DisplayRow>>,
    glow: Afterglow,
    now: EventTime,
}

/// What befalls a list between two frames.
type Change = fn(&mut List);

/// A row that reads as character CH, laid out just now, SELECTED or not.
fn row(ch: u32, selected: bool) -> Arc<DisplayRow> {
    let glyph = RowGlyph { x: 8.0, y: 0.0, dy: 0.0, width: 8.0, height: HIGH, ascent: 12.0, ch, byte: 0, slot: 0, kind: RowKind::Char, look: Look::new(BoxVerticalEdges::Both, RowInk::Face) };
    let mark = RowGlyph { x: 0.0, ch: u32::from(if selected { '\u{258E}' } else { ' ' }), ..glyph };
    let rest = RowGlyph { x: 16.0, width: 184.0, ch: 0, kind: RowKind::Stretch, ..glyph };
    let (glyphs, extras) = if selected { (vec![mark, glyph, rest], vec![RowExtra::Stretch { bg: Color::BLUE, tree: None, rule: None, ink: false }]) } else { (vec![mark, glyph], vec![]) };
    Arc::new(DisplayRow::new(glyphs, extras).lasting())
}

impl List {
    fn new() -> Self { Self { rows: (0..40).map(|n| row(65 + n, false)).collect(), glow: Afterglow::default(), now: observe_platform_now() } }

    /// The frame that shows the list from row FIRST on, with BOXES.
    fn frame(&self, first: usize, boxes: Vec<TextBlock>) -> FrameGlyphBuffer {
        let mut frame = FrameGlyphBuffer::with_size(200.0, 80.0);
        for (at, line) in self.rows[first..first + 4].iter().enumerate() {
            let selected = boxes.iter().any(|block| (block.bounds.y - top(at)).abs() < 1.0);
            frame.rows.place(PlacedRow {
                origin: (0.0, top(at)), window: WINDOW, role: GlyphRowRole::Text, clip: None, ink_clip: None, cell: (8.0, HIGH),
                palette: Arc::from([FaceId::default(); 3]), row: if selected { row(line.glyphs[1].ch, true) } else { Arc::clone(line) },
            });
        }
        frame.blocks = boxes.into();
        frame.afterglow = true;
        frame
    }

    /// Draw the frame from FIRST on whose row ROW is selected.
    fn select(&mut self, first: usize, row: usize) { self.show(first, vec![selection(first, row)]); }

    fn show(&mut self, first: usize, boxes: Vec<TextBlock>) {
        self.commit(first, boxes);
        self.glow.note_drawn(|_| true);
    }

    fn commit(&mut self, first: usize, boxes: Vec<TextBlock>) { self.glow.observe(&self.frame(first, boxes), self.now); }

    fn after(&mut self, ms: u64) { self.now = self.now.plus(Duration::from_millis(ms)); }

    /// What glows now; none when nothing does.
    fn glowing(&mut self) -> Option<TextBlock> {
        self.glow.draw_at(self.now);
        let glows = self.glow.of(0, self.now);
        assert!(glows.len() <= 1, "{glows:?}");
        assert_eq!(!glows.is_empty(), self.glow.motion() != Motion::default(), "it wakes while one is left, and no longer");
        glows.first().copied()
    }

    /// The top of the box that glows.
    fn at(&mut self) -> Option<Px> { self.glowing().map(|glow| Px(glow.bounds.y)) }
}

fn top(row: usize) -> f32 { romacs_display_protocol::px::count(row) * HIGH }

fn selection(first: usize, row: usize) -> TextBlock {
    let clip = Rect::new(0.0, 0.0, 200.0, 80.0);
    TextBlock {
        window: WINDOW, depth: 0, bounds: Rect::new(0.0, top(row) - top(first), 200.0, HIGH), clip, radius: 4.0, fill: Some(Color::BLUE),
        edge: Some(Color::WHITE), rail: None, base: Color::BLACK, within: None, selected: Some(row as u64),
    }
}

/// The box stays where it was, whole, and only fades: in 90 ms nothing is
/// left, nor waited for. However far the next row is.
#[test]
fn the_row_a_selection_leaves_glows() {
    for to in [2, 3] {
        let mut list = List::new();
        list.select(0, 1);
        assert_eq!(list.glowing(), None, "a selection that comes up was nowhere");
        list.select(0, to);
        let mut before = f32::INFINITY;
        for _ in 0..4 {
            let glow = list.glowing().expect("it glows");
            assert_eq!(TextBlock { fill: Some(Color::BLUE), edge: Some(Color::WHITE), selected: Some(1), ..glow }, selection(0, 1));
            let strength = glow.fill.unwrap().a;
            assert!(strength < before.min(0.5) && glow.edge.unwrap().a.to_bits() == strength.to_bits(), "{strength} after {before}");
            before = strength;
            list.after(20);
        }
        list.after(10);
        assert_eq!(list.glowing(), None);
    }
}

/// A held key: one row glows, the last one that was seen selected.
#[test]
fn a_held_key_leaves_one_row_glowing() {
    let mut list = List::new();
    for row in 0..3 { list.select(0, row); list.after(6); }
    assert_eq!(list.at(), Some(Px(20.0)));
    // Two keys to a draw: nobody saw the row between.
    list.commit(0, vec![selection(0, 3)]);
    list.commit(0, vec![selection(0, 1)]);
    assert_eq!(list.at(), Some(Px(40.0)));
    // Back before a draw, it left no row: what glowed beside it still does.
    list.commit(0, vec![selection(0, 2)]);
    assert_eq!(list.at(), Some(Px(20.0)));
}

/// The glow is its row's: it goes with that as the list scrolls, under a
/// selection that goes on or stays, and out of sight with it.
#[test]
fn a_glow_scrolls_with_its_row() {
    let mut list = List::new();
    list.select(0, 3);
    list.select(1, 4);
    assert_eq!(list.at(), Some(Px(40.0)));
    list.select(2, 4);
    assert_eq!(list.at(), Some(Px(20.0)));
    list.select(4, 4);
    assert_eq!(list.at(), None);
}

/// Another list in the window, a filter, a theme, a second selection: the
/// row is not there as it was, and nothing glows, nor goes on glowing.
#[test]
fn a_row_that_is_gone_does_not_glow() {
    let other = |change: fn(&mut TextBlock)| { let mut block = selection(0, 1); change(&mut block); vec![block] };
    let filtered = |list: &mut List| { list.rows.drain(..2); };
    let replaced = |list: &mut List| list.rows = (0..40).map(|n| row(200 + n, false)).collect();
    let nothing = |_: &mut List| ();
    let cases: [(&str, Change, Vec<TextBlock>); 5] = [
        ("another list", replaced, vec![selection(0, 1)]), ("a filter", filtered, vec![selection(0, 1)]),
        ("another theme", nothing, other(|block| block.base = Color::WHITE)), ("the text area", nothing, other(|block| block.clip.width = 100.0)),
        ("two selections", nothing, vec![selection(0, 1), selection(0, 2)]),
    ];
    for (what, change, boxes) in cases {
        for glowing in [false, true] {
            let mut list = List::new();
            list.select(0, 0);
            if glowing { list.select(0, 1); assert!(list.glowing().is_some()); }
            change(&mut list);
            list.show(0, boxes.clone());
            assert_eq!(list.glowing(), None, "{what}, glowing {glowing}");
        }
    }
}

/// With the theme's `:motion-selection` nil nothing glows from the next
/// frame on, whatever else stays.
#[test]
fn a_style_without_a_glow_ends_it() {
    let mut list = List::new();
    list.select(0, 0);
    list.select(0, 1);
    let mut still = list.frame(0, vec![selection(0, 1)]);
    still.afterglow = false;
    list.glow.observe(&still, list.now);
    assert_eq!(list.glowing(), None);
}

/// Hidden, out of focus or no longer drawn, nobody is woken, and shown
/// again a box leaves no row that was not on screen. Out of focus it was.
#[test]
fn nothing_glows_unseen() {
    let hide: [fn(&mut Afterglow); 3] = [|glow| glow.focus(false), |glow| glow.occlude(true), |glow| glow.note_drawn(|_| false)];
    for (at, hide) in hide.iter().enumerate() {
        let mut list = List::new();
        list.select(0, 0);
        list.select(0, 1);
        hide(&mut list.glow);
        assert_eq!(list.at(), None, "{at}");
        list.commit(0, vec![selection(0, 2)]);
        assert_eq!(list.at(), None, "{at}: nor for a step");
        if at == 0 { list.glow.note_drawn(|_| true); }
        list.glow.occlude(false);
        list.glow.focus(true);
        list.select(0, 3);
        assert_eq!(list.at(), (at == 0).then_some(Px(40.0)), "{at}");
    }
}

/// A popup's first draw fades it in from nothing: its frame is not sent
/// again for that, and the first key after it leaves a glow as any other.
#[test]
fn a_box_first_drawn_late_still_leaves_a_glow() {
    let mut list = List::new();
    list.commit(0, vec![selection(0, 0)]);
    list.glow.note_drawn(|_| false);
    list.glow.note_drawn(|_| true);
    list.select(0, 1);
    assert_eq!(list.at(), Some(Px(0.0)));
}

/// A card's fill says what state it is in: on one the outline alone glows,
/// and a tag, which lies in its row, is no card.
#[test]
fn a_glow_leaves_a_card_its_colour() {
    let beside = |other: TextBlock| {
        let boxes = |row| vec![TextBlock { selected: None, fill: Some(Color::RED), ..other }, selection(0, row)];
        let mut list = List::new();
        list.show(0, boxes(0));
        list.show(0, boxes(1));
        let glow = list.glowing().expect("it glows");
        (glow.fill.is_some(), glow.edge.is_some())
    };
    assert_eq!(beside(selection(0, 0)), (false, true));
    assert_eq!(beside(TextBlock { depth: 1, bounds: Rect::new(80.0, 0.0, 40.0, HIGH), ..selection(0, 0) }), (true, true));
    assert_eq!(beside(selection(0, 2)), (true, true));
}
