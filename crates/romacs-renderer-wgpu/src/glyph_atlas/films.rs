//! Films on the atlas's alpha pages. A film at one cell size has one block,
//! its columns side by side, whatever number of characters show it: each
//! draws its column of the block, and the block holds one picture at a time.
//! It goes with its page, as a glyph does, so what samples a page that is
//! still live samples blocks that are.

use std::hash::{Hash, Hasher};
use std::num::NonZeroU32;
use std::sync::Arc;

use romacs_motion::{Cell, Film, Print, Showing};
use rustc_hash::FxHashMap;

use super::WgpuGlyphAtlas;
use super::types::{AnyAtlasEntry, AtlasContentRect, AtlasEntry, GlyphMaterialKind, GlyphMetrics, PixelSize, UvRect};
use crate::cost;

/// Frames a film's pictures are kept without one being written.
const IDLE_FRAMES: u64 = 600;

#[derive(PartialEq, Eq)]
pub(super) struct Key { film: Arc<Film>, cell: Cell }

impl Hash for Key {
    fn hash<H: Hasher>(&self, h: &mut H) { (self.film.id(), self.cell).hash(h); }
}

/// Where a film is at one size.
pub(super) struct Block {
    /// The whole block.
    pub(super) entry: AnyAtlasEntry,
    /// The film's pictures, while they are in use.
    print: Option<Print>,
    /// The picture the block holds: none before the first.
    holds: Option<usize>,
    /// The frame that last wrote it.
    written: u64,
}

pub(super) type Films = FxHashMap<Key, Block>;

const NO_METRICS: GlyphMetrics = GlyphMetrics { bearing_x: 0.0, bearing_y: 0.0, advance_width: 0.0 };

impl WgpuGlyphAtlas {
    /// Column COLUMN of FILM in cells of CELL pixels, its page pinned: none
    /// where the atlas has no room for the film, and its text shows.
    pub(crate) fn film_cell(&mut self, device: &wgpu::Device, film: &Arc<Film>, cell: Cell, column: u32) -> Option<AnyAtlasEntry> {
        let key = Key { film: film.clone(), cell };
        let entry = match self.films.get(&key) {
            Some(block) => block.entry,
            None => self.film_block(device, key)?,
        };
        self.pin_live(entry).then(|| self.column(entry.entry(), cell, column)).flatten()
    }

    /// Make the block of KEY's film.
    fn film_block(&mut self, device: &wgpu::Device, key: Key) -> Option<AnyAtlasEntry> {
        let (width, height) = key.film.print_size(key.cell)?;
        let material = GlyphMaterialKind::AlphaMask;
        let slot = self.allocate_with_eviction(material, PixelSize::new(width, height)?, device).ok()?;
        let rect = slot.allocation.content_rect;
        let uv = UvRect::from_content_rect(rect, self.atlas_config.page_size);
        let entry = AnyAtlasEntry::new(material, AtlasEntry::new(slot.page_id, slot.generation, rect, uv, NO_METRICS));
        self.films.insert(key, Block { entry, print: None, holds: None, written: self.frame_number });
        Some(entry)
    }

    /// The CELL at COLUMN of the block at WHOLE.
    fn column(&self, whole: AtlasEntry, cell: Cell, column: u32) -> Option<AnyAtlasEntry> {
        let (width, height) = (NonZeroU32::new(cell.width)?, NonZeroU32::new(cell.height)?);
        let rect = AtlasContentRect::new(whole.rect().x() + column * cell.width, whole.rect().y(), width, height);
        let uv = UvRect::from_content_rect(rect, self.atlas_config.page_size);
        Some(AnyAtlasEntry::Alpha(AtlasEntry::new(whole.page(), whole.generation(), rect, uv, NO_METRICS)))
    }

    /// Have the block of SHOWING hold PICTURE when the frame being drawn is
    /// submitted: one write, and none when it holds it already.
    pub(crate) fn show_film(&mut self, queue: &wgpu::Queue, showing: &Showing, picture: usize) {
        let key = Key { film: showing.film().clone(), cell: showing.cell() };
        let Some(block) = self.films.get_mut(&key).filter(|block| block.holds != Some(picture)) else { return };
        let made = block.print.is_none();
        if made { block.print = key.film.print(key.cell); }
        (block.holds, block.written) = (Some(picture), self.frame_number);
        let block = &self.films[&key];
        let Some((page, print)) = self.live_page(block.entry).ok().zip(block.print.as_ref()) else { return };
        let (width, height) = print.size();
        Self::upload_to_atlas_page(queue, &page.texture, block.entry.rect(), print.picture(picture), width, height, 1);
        cost::add(cost::FILM_WRITES, 1);
        if made { self.drop_idle_prints(); }
    }

    /// A film drawn again after so long is printed again.
    fn drop_idle_prints(&mut self) {
        let frame = self.frame_number;
        for block in self.films.values_mut().filter(|block| frame.wrapping_sub(block.written) > IDLE_FRAMES) {
            block.print = None;
        }
    }
}
