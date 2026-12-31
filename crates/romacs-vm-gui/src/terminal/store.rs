//! The pixels one terminal keeps: which are named, which are shown, and the
//! one count of their bytes.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::sync::Arc;

use romacs_vm::{TerminalImageKey, TerminalRaster};

use super::decode::Image;
use super::geometry::Fit;
use super::kitty::{MAX_IMAGES, MAX_TERMINAL_IMAGE_BYTES};

/// What a canvas was drawn from, to find it again while it is shown.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(super) struct Origin {
    pub original: u64,
    pub source: [u32; 4],
    pub fit: Fit,
}

#[derive(Debug)]
struct Kept {
    pixels: Arc<TerminalRaster>,
    opaque: bool,
    /// The id a program can place it by, or zero.
    image: u32,
    /// Placements on both screens, and one placing it now.
    holds: usize,
    origin: Option<Origin>,
}

/// A raster stays while it has a name or a hold.
#[derive(Debug, Default)]
pub(super) struct Rasters {
    kept: BTreeMap<u64, Kept>,
    names: HashMap<u32, u64>,
    canvases: HashMap<Origin, u64>,
    /// Named and not shown: the first to go, oldest first.
    spare: BTreeSet<u64>,
    bytes: usize,
    last: u64,
}

impl Rasters {
    pub(super) fn get(&self, key: TerminalImageKey) -> Option<(&Arc<TerminalRaster>, bool)> {
        self.kept.get(&key.0).map(|kept| (&kept.pixels, kept.opaque))
    }

    pub(super) fn named(&self, image: u32) -> Option<TerminalImageKey> {
        self.names.get(&image).copied().map(TerminalImageKey)
    }

    pub(super) fn canvas(&self, origin: &Origin) -> Option<TerminalImageKey> {
        self.canvases.get(origin).copied().map(TerminalImageKey)
    }

    /// Keep PIXELS under the id IMAGE. With zero, a placement has to hold them.
    pub(super) fn add(&mut self, pixels: Image, image: u32) -> TerminalImageKey {
        self.last += 1;
        let key = TerminalImageKey(self.last);
        let Image { width, height, rgba, opaque } = pixels;
        self.bytes += rgba.len();
        if image != 0 {
            self.names.insert(image, key.0);
            self.spare.insert(key.0);
        }
        let pixels = Arc::new(TerminalRaster { key, width, height, rgba });
        self.kept.insert(key.0, Kept { pixels, opaque, image, holds: 0, origin: None });
        key
    }

    pub(super) fn drawn_from(&mut self, key: TerminalImageKey, origin: Origin) {
        if let Some(kept) = self.kept.get_mut(&key.0) {
            kept.origin = Some(origin);
            self.canvases.insert(origin, key.0);
        }
    }

    pub(super) fn hold(&mut self, key: TerminalImageKey) {
        if let Some(kept) = self.kept.get_mut(&key.0) {
            kept.holds += 1;
            self.spare.remove(&key.0);
        }
    }

    pub(super) fn release(&mut self, key: TerminalImageKey) {
        let Some(kept) = self.kept.get_mut(&key.0) else { return };
        kept.holds -= 1;
        self.settle(key.0);
    }

    /// Forget the id IMAGE. Placements that show its raster keep it.
    pub(super) fn unname(&mut self, image: u32) {
        let Some(key) = self.names.remove(&image) else { return };
        if let Some(kept) = self.kept.get_mut(&key) {
            kept.image = 0;
            self.settle(key);
        }
    }

    fn settle(&mut self, key: u64) {
        let Some(kept) = self.kept.get(&key).filter(|kept| kept.holds == 0) else { return };
        if kept.image == 0 {
            self.discard(key);
        } else {
            self.spare.insert(key);
        }
    }

    fn discard(&mut self, key: u64) {
        self.spare.remove(&key);
        let Some(kept) = self.kept.remove(&key) else { return };
        if let Some(origin) = kept.origin {
            self.canvases.remove(&origin);
        }
        self.bytes -= kept.pixels.rgba.len();
    }

    /// Bytes and rasters kept. Dropped ones that a session is still being sent
    /// are not counted. That is one publication, so at most as much again.
    pub(super) fn used(&self) -> (usize, usize) {
        (self.bytes, self.kept.len())
    }

    /// Whether they are over QUARTERS of their limits.
    pub(super) fn over(&self, quarters: usize) -> bool {
        let used = self.used();
        used.0 > MAX_TERMINAL_IMAGE_BYTES / 4 * quarters || used.1 > MAX_IMAGES / 4 * quarters
    }

    /// Make room for a raster of BYTES by dropping what nothing shows, oldest
    /// first. If all of that is not enough, drop nothing and return false.
    pub(super) fn spare_room(&mut self, bytes: usize) -> bool {
        let mut left = self.used();
        if fits(left, bytes) {
            return true;
        }
        let fits_then = self.spare.iter().filter_map(|key| self.kept.get(key)).any(|kept| {
            left = (left.0 - kept.pixels.rgba.len(), left.1 - 1);
            fits(left, bytes)
        });
        while fits_then && !fits(self.used(), bytes) && self.drop_spare() {}
        fits_then
    }

    /// Drop the oldest raster nothing shows.
    pub(super) fn drop_spare(&mut self) -> bool {
        let Some(&key) = self.spare.first() else { return false };
        let image = self.kept.get(&key).map_or(0, |kept| kept.image);
        self.names.remove(&image);
        self.discard(key);
        true
    }
}

/// Whether one more raster of BYTES does.
fn fits(used: (usize, usize), bytes: usize) -> bool {
    used.0 + bytes <= MAX_TERMINAL_IMAGE_BYTES && used.1 < MAX_IMAGES
}
