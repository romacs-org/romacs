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
use romacs_display_protocol::frame_glyphs::FrameGlyph;
use romacs_display_protocol::px;
use romacs_display_protocol::types::Rect;
use romacs_motion::{Cast, Cell, Film, Grid};

use super::WgpuRenderer;
use super::super::glyph_atlas::WgpuGlyphAtlas;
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

/// Where a character's cell is in the target.
pub(super) struct FilmCell {
    /// Its top left, in whole device pixels.
    pub(super) origin: (f32, f32),
    /// The device pixels a film has for each column.
    pub(super) cell: Cell,
    /// The cell in logical pixels, its edges on whole device pixels.
    pub(super) bounds: Rect,
}

impl FilmCell {
    /// The cell of GLYPH, a character, moved by OFFSET, at SCALE. Cells of a
    /// fractional width are some a pixel wider than others: all have a film's
    /// column at the wider size and draw as much as they cover, pixel for
    /// pixel, so no cell shows another column's ink.
    pub(super) fn of(glyph: &FrameGlyph, offset: (f32, f32), scale: f32) -> Option<Self> {
        let FrameGlyph::Char { x, y, width, height, .. } = glyph else { return None };
        let (x, y) = (x + offset.0, y + offset.1);
        let edge = |x: f32, y: f32| {
            let (x, y) = snap_glyph_origin(x * scale, y * scale);
            (px::signed(i64::from(x)), px::signed(i64::from(y)))
        };
        let (left, top) = edge(x, y);
        let (right, bottom) = edge(x + width, y + height);
        // Less than any real fraction, more than a product's rounding.
        let whole = |side: f32| u32::try_from(px::position((side * scale - 0.01).ceil())).ok();
        Some(Self {
            origin: (left, top),
            cell: Cell { width: whole(*width)?, height: whole(*height)? },
            bounds: Rect::new(left / scale, top / scale, (right - left) / scale, (bottom - top) / scale),
        })
    }
}

/// What A and B both cover.
pub(super) fn both(a: Rect, b: Rect) -> Rect {
    let (left, top) = (a.x.max(b.x), a.y.max(b.y));
    Rect::new(left, top, (a.right().min(b.right()) - left).max(0.0), (a.bottom().min(b.bottom()) - top).max(0.0))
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
