//! A frame's glyphs as rows (`FrameRows`): runs of glyphs that layout
//! made one by one, and rows it froze once and places again frame after
//! frame (`PlacedRow`), each an `Arc` of the content its line's cache
//! keeps (`DisplayRow`), shared by every frame that shows it.
//!
//! A frozen row holds only content: where a glyph is from the row's
//! origin, and which of its line's faces it draws in (`RowGlyph::slot`).
//! Where the row is shown, what clips it and which face ids its faces
//! have in this frame are its placement's. Read as glyphs (`FrameGlyph`),
//! a placed row makes each glyph whole, as layout drew them one by one
//! before (`view`).

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use crate::face::BoxVerticalEdges;
use crate::frame_glyphs::{FrameGlyph, GlyphRowRole, RuleStyle, TreeConnector};
use crate::image::ImageSourceRect;
use crate::types::{Color, DisplayWindowId, FaceId, ImageId, Rect, SurfaceId};

mod frame_rows;
mod view;
#[cfg(test)]
mod tests;

pub use frame_rows::{FrameRow, FrameRows};

/// What a frozen row is known by: minted once, when a cache keeps its
/// glyphs, and never again for other glyphs, so a frame that shows the row
/// again is known to show the same glyphs. A row no cache keeps is frozen
/// anew each layout and has none (`RowId::NONE`): it is known by its
/// content.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct RowId(u64);

impl RowId {
    /// No id: a row known only by its content.
    pub const NONE: Self = Self(0);

    /// A row id no row had before.
    #[must_use]
    pub fn mint() -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(1);
        Self(NEXT.fetch_add(1, Ordering::Relaxed))
    }

    /// Whether it names one row's glyphs for as long as they are kept.
    #[must_use]
    pub const fn lasts(self) -> bool {
        self.0 != 0
    }

    #[must_use]
    pub const fn get(self) -> u64 {
        self.0
    }
}

/// What a frozen glyph is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RowKind {
    /// A character: `RowGlyph::ch` its char.
    Char,
    /// A composed sequence, its text `RowExtra::Composed` at `ch`, drawn
    /// through its base character's font.
    Composed,
    /// An editable cell of positioned glyphs, `RowExtra::Shaped` at `ch`.
    Shaped,
    /// A stretch, `RowExtra::Stretch` at `ch`.
    Stretch,
    /// An image, `RowExtra::Image` at `ch`.
    Image,
    /// A shader surface, `RowExtra::Surface` at `ch`.
    Surface,
}

/// Glyphs of rows read as a frame's, whole rows at a time: the thread's
/// count of them (`call_count`).
pub const GLYPHS_READ: &str = "render.glyphs-read";

/// The inks of each of a line's face slots, one palette entry each.
pub const INKS_PER_SLOT: usize = RowInk::ALL.len();

/// Which of its face slot's faces a glyph is drawn in: the face itself,
/// the digits a glyphless character shows, or the lines of its box.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RowInk {
    Face,
    Digits,
    Line,
}

impl RowInk {
    /// Every ink, in a slot's palette order.
    pub const ALL: [Self; 3] = [Self::Face, Self::Digits, Self::Line];

    /// Its index in a palette, for the face slot SLOT.
    #[must_use]
    pub fn at(self, slot: u16) -> usize {
        let ink = match self { Self::Face => 0, Self::Digits => 1, Self::Line => 2 };
        usize::from(slot) * INKS_PER_SLOT + ink
    }
}

/// A glyph's box edges and its ink, in the one byte a `RowGlyph` has for them.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Look(u8);

impl Look {
    #[must_use]
    pub const fn new(edges: BoxVerticalEdges, ink: RowInk) -> Self {
        let edges = match edges {
            BoxVerticalEdges::Unboxed => 0,
            BoxVerticalEdges::Neither => 1,
            BoxVerticalEdges::Left => 2,
            BoxVerticalEdges::Right => 3,
            BoxVerticalEdges::Both => 4,
        };
        let ink = match ink { RowInk::Face => 0, RowInk::Digits => 1, RowInk::Line => 2 };
        Self(edges | ink << 3)
    }

    pub const fn edges(self) -> BoxVerticalEdges {
        match self.0 & 0b111 {
            0 => BoxVerticalEdges::Unboxed,
            1 => BoxVerticalEdges::Neither,
            2 => BoxVerticalEdges::Left,
            3 => BoxVerticalEdges::Right,
            _ => BoxVerticalEdges::Both,
        }
    }

    #[must_use]
    pub const fn ink(self) -> RowInk {
        match self.0 >> 3 { 0 => RowInk::Face, 1 => RowInk::Digits, _ => RowInk::Line }
    }
}

impl std::fmt::Debug for Look {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_tuple("Look").field(&self.edges()).field(&self.ink()).finish()
    }
}

/// One glyph of a frozen row, from the row's origin: X its left edge, Y
/// its top as the row was walked, DY how far settling the row on one
/// baseline then moved it (kept apart, so the glyph is placed as layout
/// placed it: `(origin + y) + dy`).
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct RowGlyph {
    pub x: f32,
    pub y: f32,
    pub dy: f32,
    pub width: f32,
    pub height: f32,
    pub ascent: f32,
    /// The character of a `RowKind::Char`, else its `RowExtra`'s index.
    pub ch: u32,
    /// The byte of the buffer character it shows, from its row's start;
    /// `u32::MAX` for none.
    pub byte: u32,
    /// Its line's face slot: its face the placement's palette's for the
    /// slot and its ink (`RowInk::at`).
    pub slot: u16,
    pub kind: RowKind,
    pub look: Look,
}

// A frozen row holds one of these a glyph: what it grows to is a decision.
const _: () = assert!(std::mem::size_of::<RowGlyph>() == 36);

impl RowGlyph {
    /// No buffer byte.
    pub const NO_BYTE: u32 = u32::MAX;
}

/// What a frozen glyph of a rarer kind holds besides its `RowGlyph`.
#[derive(Clone, Debug, PartialEq)]
pub enum RowExtra {
    Composed { text: Box<str>, base: char },
    Shaped(crate::font::ShapedSpan),
    Stretch { bg: Color, tree: Option<Box<TreeConnector>>, rule: Option<RuleStyle>, ink: bool },
    /// SLOT its cell's x, y, width and height from the row's origin.
    Image { image: ImageId, source: ImageSourceRect, slot: [f32; 4] },
    /// The surface and how its texture fits the glyph.
    Surface(SurfaceId, crate::SurfacePresentation),
}

/// Glyphs of a row that show FILM in place of their characters, the first
/// its column COLUMN and each one after it the next, round again.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RowFilm {
    /// Their indexes in the row.
    pub glyphs: std::ops::Range<u32>,
    pub film: Arc<romacs_motion::Film>,
    pub column: u32,
}

impl RowFilm {
    /// Have glyph AT, after all that FILMS have, show COLUMN of FILM.
    pub fn show(films: &mut Vec<Self>, at: u32, film: &Arc<romacs_motion::Film>, column: u32) {
        match films.last_mut() {
            Some(last) if last.continues(at, film, column) => last.glyphs.end += 1,
            _ => films.push(Self { glyphs: at..at + 1, film: film.clone(), column }),
        }
    }

    /// Whether glyph AT showing COLUMN of FILM is the next one of these.
    fn continues(&self, at: u32, film: &Arc<romacs_motion::Film>, column: u32) -> bool {
        self.glyphs.end == at && self.film == *film && self.film.column((self.column as usize) + self.glyphs.len()) == column
    }

    /// FILMS, where TO has each glyph go: one it has none for shows none.
    fn moved(films: &[Self], to: impl Fn(usize) -> Option<usize>) -> Vec<Self> {
        let mut out = vec![];
        for Self { glyphs, film, column } in films {
            for (nth, at) in glyphs.clone().enumerate() {
                let Some(at) = to(at as usize).and_then(|at| u32::try_from(at).ok()) else { continue };
                Self::show(&mut out, at, film, film.column(*column as usize + nth));
            }
        }
        out
    }
}

/// What a frozen row holds, so a frame asks it without a look at its glyphs.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[allow(clippy::struct_excessive_bools, reason = "independent facts a frame asks of a row, one each")]
pub struct RowFlags {
    pub images: bool,
    pub surfaces: bool,
    pub composed: bool,
    pub shaped: bool,
    /// A stretch draws a reply tree's connector or a `:rule`.
    pub marks: bool,
}

/// A row's glyphs, frozen: shared by every frame that shows the row.
#[derive(Clone, Debug)]
pub struct DisplayRow {
    pub id: RowId,
    pub glyphs: Box<[RowGlyph]>,
    pub extras: Box<[RowExtra]>,
    /// The films it shows: apart, so that a glyph pays for none.
    pub films: Box<[RowFilm]>,
    pub flags: RowFlags,
    /// The top and bottom of its glyphs' cells, from its origin.
    pub extent: (f32, f32),
}

impl DisplayRow {
    /// GLYPHS frozen with their EXTRAS, known by their content.
    #[must_use]
    pub fn new(glyphs: Vec<RowGlyph>, extras: Vec<RowExtra>) -> Self {
        let mut flags = RowFlags::default();
        for extra in &extras {
            match extra {
                RowExtra::Composed { .. } => flags.composed = true,
                RowExtra::Shaped(_) => flags.shaped = true,
                RowExtra::Image { .. } => flags.images = true,
                RowExtra::Surface(..) => flags.surfaces = true,
                RowExtra::Stretch { tree, rule, .. } => flags.marks |= tree.is_some() || rule.is_some(),
            }
        }
        let extent = glyphs.iter().map(|glyph| (glyph.y + glyph.dy, glyph.y + glyph.dy + glyph.height))
            .reduce(|(top, bottom), (t, b)| (top.min(t), bottom.max(b))).unwrap_or_default();
        Self { id: RowId::NONE, glyphs: glyphs.into(), extras: extras.into(), films: Box::default(), flags, extent }
    }

    /// It, showing FILMS.
    #[must_use]
    pub fn showing(self, films: Vec<RowFilm>) -> Self {
        Self { films: films.into(), ..self }
    }

    /// It, under an id of its own: a row a cache keeps.
    #[must_use]
    pub fn lasting(self) -> Self {
        Self { id: RowId::mint(), ..self }
    }

    /// The extra GLYPH names.
    #[must_use]
    pub fn extra(&self, glyph: &RowGlyph) -> Option<&RowExtra> {
        (glyph.kind != RowKind::Char).then(|| self.extras.get(glyph.ch as usize)).flatten()
    }

    /// The bytes it holds.
    #[must_use]
    pub fn bytes(&self) -> usize {
        std::mem::size_of::<Self>()
            + self.glyphs.len() * std::mem::size_of::<RowGlyph>()
            + self.extras.len() * std::mem::size_of::<RowExtra>()
            + self.films.len() * std::mem::size_of::<RowFilm>()
            + self.extras.iter().map(|extra| match extra {
                RowExtra::Shaped(span) => size_of_val(&*span.glyphs) + 2 * size_of::<usize>(),
                _ => 0,
            }).sum::<usize>()
    }
}

/// Two rows are alike when their glyphs and films are: their ids aside.
impl PartialEq for DisplayRow {
    fn eq(&self, other: &Self) -> bool {
        self.glyphs == other.glyphs && self.extras == other.extras && self.films == other.films
    }
}

/// A frozen row as one frame shows it: its origin, the window and row role
/// its glyphs take, their clip, the wider clip its characters' raster may
/// ink under, the frame's grid cell its slots count in, and the face id of
/// each of its inks in this frame.
#[derive(Clone, Debug, PartialEq)]
pub struct PlacedRow {
    pub origin: (f32, f32),
    pub window: DisplayWindowId,
    pub role: GlyphRowRole,
    pub clip: Option<Rect>,
    pub ink_clip: Option<Rect>,
    /// The frame's character width and height when the row was placed.
    pub cell: (f32, f32),
    pub palette: Arc<[FaceId]>,
    pub row: Arc<DisplayRow>,
}

/// Where a row stands: its window, and the frame's top and bottom of its
/// glyphs' cells.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct RowPlace {
    pub window: DisplayWindowId,
    pub top: f32,
    pub bottom: f32,
}

impl PlacedRow {
    /// Where it stands.
    #[must_use]
    pub fn place(&self) -> RowPlace {
        let (top, bottom) = self.row.extent;
        RowPlace { window: self.window, top: self.origin.1 + top, bottom: self.origin.1 + bottom }
    }

    /// Its glyphs as a frame's.
    pub fn glyphs(&self) -> impl Iterator<Item = FrameGlyph> + '_ {
        crate::call_count::add(GLYPHS_READ, self.row.glyphs.len() as u64);
        self.row.glyphs.iter().map(|glyph| view::glyph(self, glyph))
    }

    /// The face id of GLYPH's ink.
    #[must_use]
    pub fn face(&self, glyph: &RowGlyph) -> FaceId {
        self.palette.get(glyph.look.ink().at(glyph.slot)).copied().unwrap_or_default()
    }
}
