//! The films a glyph pass draws (`romacs_motion`): which characters show one,
//! where its column goes, and the pictures of the frame being drawn.
//!
//! A character that shows a film draws the film's column in its cell and not
//! its own glyph. Its quad samples the film's place in the atlas, so a pass
//! drawn again from what was uploaded shows whatever picture is there now
//! (`play_films`).

use std::sync::Arc;
use std::time::Duration;

use romacs_display_protocol::display_rows::RowFilm;
use romacs_display_protocol::px;
use romacs_display_protocol::types::{Color, DisplayWindowId, Rect};
use romacs_motion::{Cast, Cell, Film, Grid};

use super::WgpuRenderer;
use super::super::glyph_atlas::{AnyAtlasEntry, WgpuGlyphAtlas};
use super::super::vertex::CoverageGlyphInstance;
use super::frame_pass::FrameParams;
use super::glyphs::coverage_background_color;
use super::layer_text::CoveragePaint;
use super::overhang::{PageRuns, clip_coverage};
use super::text_geometry::snap_glyph_origin;

/// The time all that plays in a frame is drawn at, and whether it moves.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PlayTime {
    pub grid: Grid,
    /// Since the grid began.
    pub at: Duration,
    pub moving: bool,
}

/// The films of a frame being drawn: without a time, their stills.
#[derive(Default)]
pub(super) struct FramePlay {
    time: Option<PlayTime>,
    next: Option<Duration>,
}

/// The films of a run of glyphs, found as the glyphs are read in order:
/// each with how many glyphs are before its row.
pub(super) struct FilmRuns<'f>(pub(super) &'f [(usize, &'f RowFilm)]);

impl<'f> FilmRuns<'f> {
    /// The film glyph INDEX shows and its column. No later call may ask for
    /// a glyph before it.
    pub(super) fn at(&mut self, index: usize) -> Option<(&'f Arc<Film>, u32)> {
        while let [(before, run), rest @ ..] = self.0 {
            let nth = index.checked_sub(before + run.glyphs.start as usize)?;
            if nth < run.glyphs.len() { return Some((&run.film, run.film.column(run.column as usize + nth))); }
            self.0 = rest;
        }
        None
    }
}

/// A character that shows a film, where its row draws it. A film stands on
/// whole device pixels, and where a cell falls on them is told by its place
/// in the target alone: a row kept from its own origin rounds otherwise at a
/// scale such as 1.05. So a row keeps this, as it does what its stretches
/// draw (`glyph_pass`'s `Mark`), and the quad is made where the row is placed
/// (`PlacedFilms`). Rows alike in two windows are one kept row, so this names
/// no window: the row's place does.
#[derive(Clone)]
pub(super) struct FilmMark {
    /// Its character's place among the pass's.
    owner: u32,
    film: Arc<Film>,
    column: u32,
    /// The device pixels the film has for each column, and this one's in the atlas.
    size: Cell,
    entry: AnyAtlasEntry,
    /// The character's cell and the text area it keeps to, in the target.
    cell: Rect,
    clip: Option<Rect>,
    /// The top and bottom of all it may draw, wherever it is placed.
    reach: (f32, f32),
    paint: CoveragePaint,
    /// Its window's background, where a box shows behind it.
    boxed: Option<Color>,
}

/// The films of a frame's rows where the rows are: their quads, the text
/// rows' and the chrome rows', and which films play.
#[derive(Default)]
pub(super) struct PlacedFilms {
    quads: [PageRuns<CoverageGlyphInstance>; 2],
    pub(super) cast: Cast,
}

impl PlacedFilms {
    /// The quads of PASS, to draw after its mask text. Where that is all
    /// opaque grayscale patches, a film so cuts a few pixels off a letter
    /// beside it that leans into its cell. In their own places among the
    /// text they would need draws of their own on another atlas page.
    pub(super) fn quads(&self, pass: usize) -> &PageRuns<CoverageGlyphInstance> { &self.quads[pass] }

    /// Add MARK, a character's of WINDOW in PASS, in PARAMS' target at SCALE:
    /// nothing where no pixel of it is drawn.
    pub(super) fn add(&mut self, pass: usize, mark: &FilmMark, window: DisplayWindowId, (params, scale): (&FrameParams<'_>, f32)) {
        let Some(quad) = mark.quad(params, scale) else { return };
        self.cast.show(&mark.film, mark.size, mark.column);
        let out = &mut self.quads[pass];
        let Some(base) = mark.boxed else { return out.push(mark.entry, quad) };
        let [left, top, right, bottom] = quad.bounds;
        for (piece, color) in super::blocks::pieces(params, window, base, Rect::new(left, top, right - left, bottom - top)) {
            let Some(part) = clip_coverage(quad, Some(&piece)) else { continue };
            out.push(mark.entry, CoverageGlyphInstance { bg_color: coverage_background_color(color), ..part });
        }
    }
}

/// What a character draws a film in.
#[derive(Clone, Copy)]
pub(super) struct FilmPaint {
    pub(super) owner: u32,
    pub(super) clips: [Option<Rect>; 2],
    pub(super) paint: CoveragePaint,
    pub(super) boxed: Option<Color>,
}

/// The size of a film's column in a cell of WIDTH and HEIGHT at SCALE.
pub(super) fn column_size((width, height): (f32, f32), scale: f32) -> Option<Cell> {
    Some(Cell { width: widest(width, scale)?, height: widest(height, scale)? })
}

/// The most device pixels SIDE covers at SCALE, wherever it starts: always
/// as many when it is whole ones, else one more than the whole ones in it.
/// Cells of such a side are some a pixel wider than others: all have a
/// film's column at the wider size, and a narrower one draws all of it a
/// little closer: each pixel mixes the two of the column's it falls between,
/// so all of them show, and none of another column's.
fn widest(side: f32, scale: f32) -> Option<u32> {
    // Of the edges, each a rounded sum and product: far more than their error.
    const ROUNDING: f64 = 0.01;
    let exact = f64::from(side) * f64::from(scale);
    let most = if exact.fract() == 0.0 { exact } else { (exact + ROUNDING).floor() + 1.0 };
    Some(px::extent64(most)).filter(|&most| most > 0)
}

/// The part of BOUNDS on whole device pixels at SCALE.
fn on_pixels(bounds: Rect, scale: f32) -> Rect {
    let edge = |x: f32, y: f32| {
        let (x, y) = snap_glyph_origin(x * scale, y * scale);
        (px::signed(i64::from(x)), px::signed(i64::from(y)))
    };
    let ((left, top), (right, bottom)) = (edge(bounds.x, bounds.y), edge(bounds.right(), bounds.bottom()));
    Rect::new(left, top, right - left, bottom - top)
}

/// What A and B both cover.
fn both(a: Rect, b: Rect) -> Rect {
    let (left, top) = (a.x.max(b.x), a.y.max(b.y));
    Rect::new(left, top, (a.right().min(b.right()) - left).max(0.0), (a.bottom().min(b.bottom()) - top).max(0.0))
}

impl FilmMark {
    /// Column COLUMN of FILM, at ENTRY of the atlas in SIZE, in CELL of a
    /// target at SCALE, in what PAINT says.
    pub(super) fn new((film, column): (&Arc<Film>, u32), (entry, size): (AnyAtlasEntry, Cell), (cell, scale): (Rect, f32), paint: FilmPaint) -> Self {
        let FilmPaint { owner, clips, paint, boxed } = paint;
        let clip = clips.into_iter().flatten().reduce(both);
        let shown = clip.map_or(cell, |clip| both(cell, clip));
        let reach = ((shown.y * scale).floor() / scale, (shown.bottom() * scale).ceil() / scale);
        Self { owner, film: film.clone(), column, size, entry, cell, clip, reach, paint, boxed }
    }

    /// It, DY further down, painted as PAINT gives its owner's paint, else as it was.
    pub(super) fn moved(&self, dy: f32, paint: Option<&dyn Fn(u32) -> Option<CoveragePaint>>) -> Self {
        let down = |rect: Rect| Rect { y: rect.y + dy, ..rect };
        let new = paint.and_then(|paint| paint(self.owner));
        Self {
            cell: down(self.cell),
            clip: self.clip.map(down),
            reach: (self.reach.0 + dy, self.reach.1 + dy),
            paint: new.unwrap_or(self.paint),
            boxed: self.boxed.filter(|_| new.is_none()),
            ..self.clone()
        }
    }

    pub(super) fn reach(&self) -> (f32, f32) { self.reach }

    pub(super) fn entry(&self) -> AnyAtlasEntry { self.entry }

    /// Its character's place among the pass's.
    pub(super) fn owner(&self) -> u32 { self.owner }

    /// Its quad in PARAMS' target at SCALE: none where no pixel of it is drawn.
    fn quad(&self, params: &FrameParams<'_>, scale: f32) -> Option<CoverageGlyphInstance> {
        let cell = on_pixels(self.cell, scale);
        let clips = [self.clip.map(|clip| on_pixels(clip, scale)), Some(params.drawable)];
        let shown = clips.into_iter().flatten().fold(cell, both);
        let (uv, (fg_color, bg_color)) = (self.entry.uv(), self.paint);
        let whole = CoverageGlyphInstance {
            bounds: [cell.x, cell.y, cell.right(), cell.bottom()],
            uv: [uv.min()[0], uv.min()[1], uv.max()[0], uv.max()[1]],
            fg_color, bg_color,
        };
        let quad = clip_coverage(whole, Some(&shown))?;
        Some(CoverageGlyphInstance { bounds: quad.bounds.map(|edge| edge / scale), ..quad })
    }
}

impl WgpuRenderer {
    /// Draw the films of the next frame, root and child frames alike, at TIME.
    pub fn set_play_time(&mut self, time: PlayTime) {
        self.films = FramePlay { time: Some(time), next: None };
    }

    /// How long after the frame's time a film it drew next changes; if films
    /// do not move, no time where one would.
    pub fn take_play_wait(&mut self) -> Option<Duration> {
        let FramePlay { time, next } = std::mem::take(&mut self.films);
        next.zip(time).map(|(next, time)| next.saturating_sub(time.at))
    }

    /// Have ATLAS hold the picture of each of CAST for the frame being drawn:
    /// before the pass that shows them is submitted.
    pub(super) fn play_films(&mut self, cast: &Cast, atlas: &mut WgpuGlyphAtlas) {
        let Some(PlayTime { grid, at, moving }) = self.films.time else {
            for showing in cast.iter() { atlas.show_film(&self.queue, showing, showing.film().still()); }
            return;
        };
        let play = if moving { cast.play(grid, at) } else { cast.rest(grid, at) };
        for (showing, picture) in cast.iter().zip(play.pictures) { atlas.show_film(&self.queue, showing, picture); }
        self.films.next = self.films.next.into_iter().chain(play.next).min();
    }
}
