//! The root glyph pass, drawn whole every frame from its rows' instances,
//! each row's kept across frames: a frame tessellates only the rows it did
//! not draw before (`segments`, `key`), and a frame that repeats the last
//! one drawn tessellates nothing.
//!
//! A row is tessellated from an origin of its own: its top, less what puts
//! the origin on whole device pixels (`origin`). Its instances are kept
//! relative to that origin and moved to where the row is when the frame
//! is assembled (`assemble`), so a row that scrolled is drawn from the
//! instances it had where it was; an origin on whole device pixels keeps
//! its pixels the same there as here, at any scale.
//!
//! A kept row's text samples the glyph atlas: it is drawn again only while
//! every page it samples still holds what it did, and those pages are
//! pinned before any row of the frame is tessellated, so tessellation
//! cannot evict them. A row tessellated while the atlas refused a glyph a
//! slot (every page pinned) lacks it: it is drawn this frame but never
//! kept, and its frame never replayed. A change of scale, raster policy,
//! atlas or font catalog empties the cache.
//!
//! A frame's layers are uploaded once, when they are assembled; a frame
//! that repeats the last one draws them from where they are, so it uploads
//! none of its rows' rectangles or text (`GlyphPicture`).

use rustc_hash::FxHashMap;

use super::super::glyph_atlas::{AnyAtlasEntry, WgpuGlyphAtlas};
use super::glyph_pass::{GlyphPicture, Tessellated, Under, distinct_pages};

mod assemble;
mod key;
mod segments;
pub(super) use segments::Segment;
#[cfg(test)]
mod tests;

/// The bytes kept rows may hold: as many as layout keeps of its own rows.
const BUDGET: usize = 32 << 20;
/// Frames a row is kept without being drawn.
const IDLE_FRAMES: u64 = 64;

/// The root glyph pass's rows of one frame window, kept across frames, and
/// the last frame drawn from them.
#[derive(Default)]
pub struct RowCache {
    rows: FxHashMap<u64, Row>,
    /// What every kept row was drawn under.
    under: Option<Under>,
    /// The frames assembled so far: a replay draws none, and ages no row.
    frame: u64,
    bytes: usize,
    /// What the last frame drew, whole, and what makes another the same.
    picture: GlyphPicture,
}

/// One kept row: what it draws from its origin, and what that samples.
struct Row {
    layers: Tessellated,
    /// The top and bottom of all it draws, from its origin.
    ink: Option<(f32, f32)>,
    /// The atlas pages its text samples, one entry each.
    pages: Vec<AnyAtlasEntry>,
    bytes: usize,
    /// The frame that last drew it.
    used: u64,
    /// Whether it holds every glyph: none was refused an atlas slot.
    whole: bool,
}

impl Row {
    fn new(layers: Tessellated, used: u64, whole: bool) -> Self {
        let pages = distinct_pages(layers.entries());
        Self { ink: layers.y_extent(), bytes: layers.bytes(), pages, layers, used, whole }
    }

    /// Whether it draws nothing outside CLIP, rows from its origin.
    fn inside(&self, (top, bottom): (f32, f32)) -> bool {
        self.ink.is_none_or(|(t, b)| t >= top && b <= bottom)
    }

    /// Pin its pages in ATLAS and count it drawn in FRAME; false, and
    /// not drawn, when a page no longer holds its glyphs.
    fn keep(&mut self, atlas: &mut WgpuGlyphAtlas, frame: u64) -> bool {
        let live = self.pages.iter().all(|&entry| atlas.pin_live(entry));
        if live {
            self.used = frame;
        }
        live
    }
}

impl RowCache {
    /// Begin a frame drawn UNDER: the rows kept under anything else go.
    fn begin(&mut self, under: Under) {
        if self.under != Some(under) {
            self.rows.clear();
            (self.bytes, self.under) = (0, Some(under));
        }
    }

    /// The row under KEY, when this frame has drawn or tessellated it.
    fn drawn(&self, key: u64) -> Option<&Row> {
        self.rows.get(&key).filter(|row| row.used == self.frame)
    }

    fn insert(&mut self, key: u64, row: Row) {
        self.bytes += row.bytes;
        if let Some(old) = self.rows.insert(key, row) {
            self.bytes -= old.bytes;
        }
    }

    /// Drop the rows not drawn for `IDLE_FRAMES`, then the least recently
    /// drawn until the rest fit in three quarters of `BUDGET`.
    fn evict(&mut self) {
        let frame = self.frame;
        self.rows.retain(|_, row| frame - row.used <= IDLE_FRAMES);
        self.bytes = self.rows.values().map(|row| row.bytes).sum();
        if self.bytes <= BUDGET {
            return;
        }
        let mut ages: Vec<(u64, u64)> = self.rows.iter().map(|(&key, row)| (row.used, key)).collect();
        ages.sort_unstable();
        for (_, key) in ages {
            if self.bytes <= BUDGET / 4 * 3 {
                break;
            }
            if let Some(row) = self.rows.remove(&key) {
                self.bytes -= row.bytes;
            }
        }
    }
}
