//! What a selection trails from frame to frame: rows of 20 px, four of them
//! shown at a time out of a longer list.
use super::*;
use romacs_display_protocol::display_rows::{DisplayRow, PlacedRow};
use romacs_display_protocol::frame_glyphs::Slide;
use romacs_display_protocol::frame_time::observe_platform_now;
use romacs_display_protocol::types::Px;
use romacs_display_protocol::{Color, FaceId};
use std::sync::Arc;

const WINDOW: DisplayWindowId = DisplayWindowId::new(1);
const HIGH: f32 = 20.0;

struct List {
    rows: Vec<Arc<DisplayRow>>,
    tails: BoxTails,
    now: EventTime,
}

impl List {
    fn new() -> Self {
        let rows = (0..40).map(|_| Arc::new(DisplayRow::new(vec![], vec![]).lasting())).collect();
        Self { rows, tails: BoxTails::default(), now: observe_platform_now() }
    }

    /// The frame that shows the list from row FIRST on, with BOXES.
    fn frame(&self, first: usize, boxes: Vec<TextBlock>) -> FrameGlyphBuffer {
        let mut frame = FrameGlyphBuffer::with_size(200.0, 80.0);
        for (at, row) in self.rows[first..first + 4].iter().enumerate() {
            frame.rows.place(PlacedRow {
                origin: (0.0, top(at)), window: WINDOW, role: GlyphRowRole::Text, clip: None, ink_clip: None, cell: (8.0, HIGH),
                palette: Arc::from([FaceId::default(); 3]), row: Arc::clone(row),
            });
        }
        frame.blocks = boxes.into();
        frame
    }

    /// Commit the frame from FIRST on whose row ROW is selected.
    fn select(&mut self, first: usize, row: usize) {
        self.show(first, vec![selection(first, row)]);
    }

    fn show(&mut self, first: usize, boxes: Vec<TextBlock>) {
        self.commit(first, boxes);
        self.tails.note_drawn(|_| true);
    }

    fn commit(&mut self, first: usize, boxes: Vec<TextBlock>) {
        let frame = self.frame(first, boxes);
        self.tails.observe(&frame, self.now);
    }

    fn after(&mut self, ms: u64) { self.now = self.now.plus(Duration::from_millis(ms)); }

    /// The rows the tail covers now, by its top and bottom; none when none.
    fn tail(&mut self) -> Option<(Px, Px)> {
        self.tails.draw_at(self.now, 1.0);
        let tails = self.tails.of(0, self.now);
        assert!(tails.len() <= 1, "{tails:?}");
        assert_eq!(!tails.is_empty(), self.tails.motion() != Motion::default(), "it wakes while a tail is left, and no longer");
        tails.first().map(|tail| (Px(tail.bounds.y), Px(tail.bounds.bottom())))
    }
}

fn top(row: usize) -> f32 { romacs_display_protocol::px::count(row) * HIGH }

fn selection(first: usize, row: usize) -> TextBlock {
    let clip = Rect::new(0.0, 0.0, 200.0, 80.0);
    TextBlock {
        window: WINDOW, depth: 0, bounds: Rect::new(0.0, top(row) - top(first), 200.0, HIGH), clip, radius: 4.0, fill: Some(Color::BLUE),
        edge: Some(Color::WHITE), rail: None, base: Color::BLACK, within: None,
        slide: Some(Slide { buffer: 7, row: row as u64, tail: Tail::Trail, across: false }),
    }
}

/// Going down it reaches back to the old row's top, going up to its bottom,
/// and in 90 ms nothing is left, nor waited for.
#[test]
fn a_step_leaves_a_tail_from_the_row_it_left() {
    let mut list = List::new();
    list.select(0, 1);
    assert_eq!(list.tail(), None, "a selection that comes up moves from nowhere");
    list.select(0, 2);
    assert_eq!(list.tail(), Some((Px(20.0), Px(50.0))), "from the old row's top to behind its box");
    list.after(30);
    let (from, _) = list.tail().unwrap();
    assert!((from.0 - (40.0 - 20.0 / std::f32::consts::E)).abs() < 0.01, "{from:?}");
    list.after(61);
    assert_eq!(list.tail(), None, "under a pixel is nothing");
    list.select(0, 1);
    assert_eq!(list.tail(), Some((Px(30.0), Px(60.0))), "going up, to the old row's bottom");
}

/// A held key at 165 a second never leaves more than two rows, and turning
/// round drops what was left the other way.
#[test]
fn a_held_key_s_tail_is_two_rows_and_turns_round_at_once() {
    let mut list = List::new();
    list.select(0, 0);
    for row in 1..4 { list.after(6); list.select(0, row); }
    assert_eq!(list.tail(), Some((Px(20.0), Px(70.0))));
    list.after(6);
    list.select(0, 2);
    assert_eq!(list.tail(), Some((Px(50.0), Px(80.0))), "from the row it was on alone");
}

/// The list scrolls under a selection that goes on: on the screen it stays
/// where it is, and still it came from the row above.
#[test]
fn a_scroll_is_taken_off_the_way() {
    let mut list = List::new();
    list.select(0, 3);
    list.select(1, 4);
    assert_eq!(list.tail(), Some((Px(40.0), Px(70.0))));
    // Scrolled alone, it went nowhere.
    let mut list = List::new();
    list.select(0, 3);
    list.select(1, 3);
    assert_eq!(list.tail(), None);
}

/// A jump, another buffer or theme, a second selection, and rows that say
/// nothing of how far they went: the box is simply there.
#[test]
fn what_is_no_step_leaves_no_tail() {
    let other = |change: fn(&mut TextBlock)| { let mut block = selection(0, 1); change(&mut block); vec![block] };
    let cases: [(&str, usize, Vec<TextBlock>); 6] = [
        ("three rows", 0, vec![selection(0, 3)]),
        ("another buffer", 0, other(|block| block.slide.as_mut().unwrap().buffer = 8)),
        ("another theme", 0, other(|block| block.base = Color::WHITE)),
        ("the text area", 0, other(|block| block.clip.width = 100.0)),
        ("two selections", 0, vec![selection(0, 1), selection(0, 2)]),
        ("no row in common", 20, vec![selection(20, 21)]),
    ];
    for (what, first, boxes) in cases {
        let mut list = List::new();
        list.select(0, 0);
        list.show(first, boxes);
        assert_eq!(list.tail(), None, "{what}");
    }
}

/// Tiles slide along their line and jump to another.
#[test]
fn a_tile_slides_along_its_line_alone() {
    let tile = |row: u64, x: f32, y: f32| {
        let mut block = TextBlock { bounds: Rect::new(x, y, 50.0, 40.0), ..selection(0, 0) };
        block.slide = block.slide.map(|slide| Slide { row, across: true, ..slide });
        vec![block]
    };
    let mut list = List::new();
    list.show(0, tile(1, 0.0, 0.0));
    list.show(0, tile(2, 60.0, 0.0));
    let along = list.tails.of(0, list.now);
    assert_eq!((Px(along[0].bounds.x), Px(along[0].bounds.right())), (Px(0.0), Px(85.0)));
    list.after(200);
    list.tail();
    list.show(0, tile(3, 60.0, 40.0));
    assert_eq!(list.tail(), None);
}

/// Hidden, out of focus or no longer drawn, nobody is woken, and shown
/// again a box comes from no place that was not on screen. Out of focus it
/// was.
#[test]
fn nothing_moves_unseen() {
    let hide: [fn(&mut BoxTails); 3] = [|tails| tails.focus(false), |tails| tails.occlude(true), |tails| tails.note_drawn(|_| false)];
    for (at, hide) in hide.iter().enumerate() {
        let mut list = List::new();
        list.select(0, 0);
        list.select(0, 1);
        hide(&mut list.tails);
        assert_eq!(list.tail(), None, "{at}");
        list.commit(0, vec![selection(0, 2)]);
        assert_eq!(list.tail(), None, "{at}: nor for a step");
        list.tails.occlude(false);
        list.tails.focus(true);
        list.select(0, 3);
        assert_eq!(list.tail(), (at == 0).then_some((Px(40.0), Px(70.0))), "{at}");
    }
}

/// A popup's first draw fades it in from nothing: its frame is not sent
/// again for that, and the first key after it leaves a tail as any other.
#[test]
fn a_box_first_drawn_late_still_leaves_a_tail() {
    let mut list = List::new();
    list.commit(0, vec![selection(0, 0)]);
    list.tails.note_drawn(|_| false);
    list.tails.note_drawn(|_| true);
    list.select(0, 1);
    assert_eq!(list.tail(), Some((Px(0.0), Px(30.0))));
}

/// From a yellow card to a red one the yellow card's tail is yellow, for as
/// long as it lasts: red, it would read as failed too.
#[test]
fn a_tail_is_the_colour_of_the_row_it_left() {
    let card = |row, fill| vec![TextBlock { fill: Some(fill), ..selection(0, row) }];
    let mut list = List::new();
    list.show(0, card(0, Color::GREEN));
    list.show(0, card(1, Color::RED));
    list.show(0, card(1, Color::RED));
    let tail = list.tails.of(0, list.now)[0];
    assert_eq!(tail.fill, Some(Color::GREEN));
}

/// The tail is the fill alone, a soft one weaker.
#[test]
fn a_tail_is_no_second_selection() {
    let mut list = List::new();
    list.select(0, 1);
    let mut soft = selection(0, 2);
    soft.slide.as_mut().unwrap().tail = Tail::Soft;
    list.show(0, vec![soft]);
    let tail = list.tails.of(0, list.now)[0];
    assert_eq!((tail.edge, tail.rail, tail.slide), (None, None, None));
    assert!(tail.fill.unwrap().a < 0.5, "{tail:?}");
}
