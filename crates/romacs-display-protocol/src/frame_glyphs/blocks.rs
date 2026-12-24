//! Boxes behind a window's own text, apart from chrome's `RoundedFill`s:
//! pointers read those, and nothing hits these.
use crate::types::{Color, DisplayWindowId, Rect};

/// A rounded box under the text rows of WINDOW and their backgrounds, over
/// the window's own.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct TextBlock {
    pub window: DisplayWindowId,
    /// How many boxes it nests in: it lies over all of those.
    pub depth: u8,
    /// The box, past CLIP (the window's text area) where its text goes on:
    /// what CLIP cuts has no round corner there.
    pub bounds: Rect,
    pub clip: Rect,
    pub radius: f32,
    /// None fills nothing.
    pub fill: Option<Color>,
    /// A one device pixel outline inside the box.
    pub edge: Option<Color>,
    /// A bar down its left side, inside its corners.
    pub rail: Option<Color>,
    /// The window's default background. Text painted on it here has no
    /// background of its own, so the box shows behind it.
    pub base: Color,
    /// The round box a square one lies in: what is past its corners, or on
    /// its outline, shows none of this one's fill.
    pub within: Option<RoundBox>,
    /// It leaves a tail as it moves to another row.
    pub slide: Option<Slide>,
}

/// What a box that moves from row to row is on. Its window holds one: with
/// two, neither leaves a tail.
#[derive(Clone, Copy, Debug, PartialEq, Eq, romacs_snapshot::Snapshot)]
pub struct Slide {
    /// Its buffer, and its row in that: a new row of the same buffer is a
    /// move, whatever became of the text.
    pub buffer: u64,
    pub row: u64,
    pub tail: Tail,
    /// Its rows are tiles side by side: it slides along a line of them and
    /// jumps from line to line.
    pub across: bool,
}

/// How the tail of a selection looks: the theme's `:motion-selection`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, romacs_snapshot::Snapshot, strum::EnumString)]
#[strum(serialize_all = "kebab-case")]
pub enum Tail {
    /// As the box itself.
    Trail,
    /// Plainly weaker, so that the box alone reads as selected.
    #[default]
    Soft,
}

/// A box with round corners, and whether an outline goes round it.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct RoundBox {
    pub bounds: Rect,
    pub radius: f32,
    pub edge: bool,
}

impl TextBlock {
    /// What shows of the box; none outside its text area.
    #[must_use]
    pub fn shown(&self) -> Option<Rect> {
        let (a, b) = (&self.bounds, &self.clip);
        let (x, y) = (a.x.max(b.x), a.y.max(b.y));
        let (width, height) = (a.right().min(b.right()) - x, a.bottom().min(b.bottom()) - y);
        (width > 0.0 && height > 0.0).then(|| Rect::new(x, y, width, height))
    }
}
