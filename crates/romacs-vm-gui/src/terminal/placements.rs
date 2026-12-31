//! Whole placements and the cells they cover on one screen. The grid owns text.

use std::collections::{BTreeMap, BTreeSet, HashSet};

use alacritty_terminal::grid::ReflowedRow;
use romacs_vm::TerminalImageKey;

use super::geometry::Fit;
use super::kitty::{MAX_CELLS, MAX_IMAGES};
use super::layer::{Layer, Location, Name, Placed, Tile};
use super::store::Rasters;
use super::wire_images::Slice;

/// A cell of a row that text gives to a virtual placement.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Named {
    pub column: usize,
    pub serial: u64,
    pub source: [u32; 4],
}

#[derive(Default, Debug)]
pub(super) struct Screen {
    /// What the cursor placed. Such a placement ends with its last cell.
    direct: Layer,
    /// What text names, whenever that is written, so it stays without cells.
    /// It has no cell where the other layer has one.
    text: Layer,
    /// (image, name, serial) of the placements of images with an id.
    names: BTreeSet<(u32, u32, u64)>,
    /// (key, serial): which placements show a raster.
    shown: BTreeSet<(u64, u64)>,
    /// (image, serial) of the placements for text.
    virtuals: BTreeSet<(u32, u64)>,
    /// Counts the changes of cells and of the width.
    revision: u64,
    dirty: HashSet<u64>,
    /// Images whose text is to be read again. It is sent only if that
    /// changes what it shows.
    changed: HashSet<u32>,
    /// The images that the text of a row names in vain.
    waiting: BTreeMap<u64, Vec<u32>>,
}

impl Screen {
    fn mark(&mut self, row: u64) {
        self.revision += 1;
        if self.dirty.len() < MAX_CELLS {
            self.dirty.insert(row);
        }
    }

    pub(super) fn len(&self) -> usize {
        self.direct.len() + self.text.len()
    }

    pub(super) fn revision(&self) -> u64 {
        self.revision
    }

    pub(super) fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// No direct placement covers a newer row. Zero when there is none.
    pub(super) fn newest_row(&self) -> u64 {
        self.direct.newest_row()
    }

    #[cfg(test)]
    pub(super) fn placed(&self) -> usize {
        self.direct.placed().len() + self.text.placed().len()
    }

    #[cfg(test)]
    pub(super) fn agrees(&self) -> bool {
        self.direct.agrees() && self.text.agrees()
    }

    #[cfg(test)]
    pub(super) fn waiting(&self) -> usize {
        self.waiting.len()
    }

    /// The next younger placement than SERIAL.
    pub(super) fn after(&self, serial: u64) -> Option<u64> {
        let next = |layer: &Layer| layer.placed().range(serial + 1..).next().map(|(&serial, _)| serial);
        next(&self.direct).into_iter().chain(next(&self.text)).min()
    }

    /// Start a placement that covers no cell yet.
    pub(super) fn begin(&mut self, serial: u64, placed: Placed, rasters: &mut Rasters) {
        let Placed { key, name: Name { image, name }, .. } = placed;
        rasters.hold(key);
        self.shown.insert((key.0, serial));
        if image != 0 {
            self.names.insert((image, name, serial));
        }
        if placed.text.is_none() {
            self.direct.begin(serial, placed);
            return;
        }
        self.expect_text(image);
        self.virtuals.insert((image, serial));
        self.text.begin(serial, placed);
        // No cell or pixel counts a placement that no text shows.
        if self.text.placed().len() > MAX_IMAGES
            && let Some((&oldest, _)) = self.text.placed().first_key_value()
        {
            self.end(oldest, rasters);
        }
    }

    /// Give the cell AT to the direct placement SERIAL, whatever showed there.
    pub(super) fn cover(&mut self, at: Location, serial: u64, source: [u32; 4], rasters: &mut Rasters) {
        if self.direct.placed().contains_key(&serial) {
            self.text.uncover(at);
            if let Some(lost) = self.direct.cover(at, serial, source) {
                self.end_if_empty(lost, rasters);
            }
            self.mark(at.0);
        }
    }

    /// A direct placement that covers no cell cannot come back.
    pub(super) fn end_if_empty(&mut self, serial: u64, rasters: &mut Rasters) {
        if self.direct.placed().contains_key(&serial) && self.direct.cells_of(serial).next().is_none() {
            self.end(serial, rasters);
        }
    }

    pub(super) fn end(&mut self, serial: u64, rasters: &mut Rasters) {
        let Some((placed, cells)) = self.direct.end(serial).or_else(|| self.text.end(serial)) else { return };
        let Placed { key, name: Name { image, name }, .. } = placed;
        if self.virtuals.remove(&(image, serial)) {
            let next = self.virtuals.range((image, 0)..=(image, u64::MAX)).next_back();
            if next.is_some_and(|&(_, next)| next < serial) {
                // Text that took the newest takes that one, which may be larger.
                self.expect_text(image);
            }
        }
        for (row, _) in cells {
            self.mark(row);
        }
        self.names.remove(&(image, name, serial));
        self.shown.remove(&(key.0, serial));
        rasters.release(key);
    }

    /// The placements of an image, only the one of that name unless it is zero.
    pub(super) fn of_image(&self, Name { image, name }: Name) -> impl Iterator<Item = u64> + '_ {
        let last = if name == 0 { u32::MAX } else { name };
        self.names.range((image, name, 0)..=(image, last, u64::MAX)).map(|named| named.2)
    }

    /// The image of a direct placement.
    pub(super) fn image_of(&self, serial: u64) -> u32 {
        self.direct.placed().get(&serial).map_or(0, |placed| placed.name.image)
    }

    /// The placements with a cell in one of ROWS.
    pub(super) fn in_rows(&self, rows: impl Iterator<Item = u64>) -> BTreeSet<u64> {
        rows.flat_map(|row| self.direct.row(row).chain(self.text.row(row))).map(|(_, tile)| tile.serial).collect()
    }

    /// The direct ones of them.
    pub(super) fn direct_in_rows(&self, rows: impl Iterator<Item = u64>) -> BTreeSet<u64> {
        rows.flat_map(|row| self.direct.row(row)).map(|(_, tile)| tile.serial).collect()
    }

    /// Drop the cells of ROWS, or every direct placement. The rows are read
    /// again, so text that is still there shows its images.
    pub(super) fn clear(&mut self, rows: Option<HashSet<u64>>, rasters: &mut Rasters) {
        let Some(rows) = rows else {
            while let Some((&serial, _)) = self.direct.placed().first_key_value() {
                self.end(serial, rasters);
            }
            return;
        };
        for row in rows {
            self.clear_row(row, rasters);
        }
    }

    /// End every placement.
    pub(super) fn reset(&mut self, rasters: &mut Rasters) {
        while let Some(serial) = self.after(0) {
            self.end(serial, rasters);
        }
        self.waiting.clear();
        self.changed.clear();
    }

    pub(super) fn clear_row(&mut self, row: u64, rasters: &mut Rasters) {
        self.blank_row(row);
        let lost = self.direct.clear_row(row);
        if !lost.is_empty() {
            self.mark(row);
        }
        for serial in lost {
            self.end_if_empty(serial, rasters);
        }
    }

    /// Leave ROW without the images its text shows.
    pub(super) fn blank_row(&mut self, row: u64) {
        if !self.text.clear_row(row).is_empty() {
            self.mark(row);
        }
    }

    pub(super) fn prune(&mut self, keep: impl Fn(u64) -> bool, rasters: &mut Rasters) {
        let gone = |layer: &Layer| layer.rows().filter(|&row| !keep(row)).collect::<Vec<_>>();
        for row in [gone(&self.direct), gone(&self.text)].concat() {
            self.clear_row(row, rasters);
        }
        self.waiting.retain(|&row, _| keep(row));
    }

    /// Follow a width change that kept KEPT columns of each row that did not
    /// wrap. Tiles past them stay with such a row, for when it is wide again.
    /// All text is read again, and until then it takes no room.
    pub(super) fn reflow(&mut self, rows: &[ReflowedRow], kept: usize, rasters: &mut Rasters) {
        self.revision += 1;
        self.waiting.clear();
        if self.is_empty() || rows.is_empty() {
            return;
        }
        self.text.take_cells();
        let old = self.direct.take_cells();
        let mut cells = Vec::with_capacity(old.len());
        // Width changes already invalidate every projected row.
        for row in rows {
            for span in &row.sources {
                let left = span.old_column;
                for (&(_, column), tile) in old.range((span.old_row, left)..(span.old_row, left + span.columns)) {
                    cells.push(((row.id, span.new_column + column - left), *tile));
                }
            }
            if is_whole(row, kept) {
                cells.extend(old.range((row.id, kept)..=(row.id, usize::MAX)).map(|(&at, &tile)| (at, tile)));
            }
        }
        self.direct.set_cells(cells);
        for serial in self.direct.placed().keys().copied().collect::<Vec<_>>() {
            self.end_if_empty(serial, rasters);
        }
    }

    /// The rows to read again beside those with new text. None is every row.
    pub(super) fn take_unread(&mut self) -> Option<HashSet<u64>> {
        let changed = std::mem::take(&mut self.changed);
        (self.dirty.len() < MAX_CELLS && changed.len() < MAX_IMAGES).then(|| {
            let mut rows = if changed.is_empty() { HashSet::new() } else { self.naming(&changed) };
            rows.extend(&self.dirty);
            rows
        })
    }

    /// The placement of IMAGE that text with this NAME shows, the newest one
    /// for zero.
    pub(super) fn named(&self, Name { image, name }: Name) -> Option<(u64, &Fit)> {
        let serial = if name == 0 {
            self.virtuals.range((image, 0)..=(image, u64::MAX)).next_back()?.1
        } else {
            self.names.range((image, name, 0)..=(image, name, u64::MAX)).next_back()?.2
        };
        Some((serial, self.text.placed().get(&serial)?.text.as_deref()?))
    }

    /// The virtual placement of IMAGE without a name. There is only one.
    pub(super) fn unnamed(&self, image: u32) -> Option<u64> {
        let serials = self.virtuals.range((image, 0)..=(image, u64::MAX)).map(|&(_, serial)| serial);
        serials.rev().find(|serial| self.names.contains(&(image, 0, *serial)))
    }

    pub(super) fn virtuals(&self) -> impl Iterator<Item = u64> + '_ {
        self.text.placed().keys().copied()
    }

    /// The virtual placements whose text may still be on its way.
    pub(super) fn unused(&self) -> impl Iterator<Item = u64> + '_ {
        self.text.placed().iter().filter(|(_, placed)| !placed.used).map(|(&serial, _)| serial)
    }

    /// The placements of IMAGE changed, so what its text shows may.
    fn expect_text(&mut self, image: u32) {
        if self.changed.len() < MAX_IMAGES {
            self.changed.insert(image);
        }
    }

    /// The rows whose text shows one of IMAGES or waits for it.
    fn naming(&self, images: &HashSet<u32>) -> HashSet<u64> {
        let waiting = self.waiting.iter().filter(|(_, missing)| missing.iter().any(|image| images.contains(image)));
        let mut rows: HashSet<_> = waiting.map(|(&row, _)| row).collect();
        let serials = images.iter().flat_map(|&image| self.virtuals.range((image, 0)..=(image, u64::MAX)));
        rows.extend(serials.flat_map(|&(_, serial)| self.text.cells_of(serial)).map(|(row, _)| row));
        rows
    }

    /// Those of CELLS in ROW where the cursor placed nothing.
    pub(super) fn uncovered(&self, row: u64, mut cells: Vec<Named>) -> Vec<Named> {
        let direct: Vec<_> = self.direct.row(row).map(|(column, _)| column).collect();
        cells.retain(|cell| direct.binary_search(&cell.column).is_err());
        cells
    }

    /// Whether the text of ROW may show COUNT cells, instead of those it does.
    pub(super) fn has_room(&self, row: u64, count: usize) -> bool {
        self.len() - self.text.row(row).count() + count <= MAX_CELLS
    }

    /// The text of ROW shows CELLS, all uncovered, and names images that are
    /// MISSING.
    pub(super) fn show_text(&mut self, row: u64, cells: Vec<Named>, missing: Vec<u32>) {
        if missing.is_empty() {
            self.waiting.remove(&row);
        } else {
            self.waiting.insert(row, missing);
        }
        let last = self.text.row(row).map(|(column, &Tile { serial, source, .. })| Named { column, serial, source });
        if last.eq(cells.iter().copied()) {
            return;
        }
        self.text.clear_row(row);
        for Named { column, serial, source } in cells {
            self.text.cover((row, column), serial, source);
        }
        self.mark(row);
    }

    pub(super) fn take_dirty(&mut self) -> Option<HashSet<u64>> {
        let dirty = std::mem::take(&mut self.dirty);
        (dirty.len() < MAX_CELLS).then_some(dirty)
    }

    /// What ROW shows in its first COLUMNS columns.
    pub(super) fn row(&self, row: u64, columns: usize) -> Vec<Slice> {
        let cells = self.direct.row(row).chain(self.text.row(row)).filter(|(column, _)| *column < columns);
        let mut slices: Vec<_> =
            cells.map(|(column, tile)| Slice { column, key: tile.key, source: tile.source }).collect();
        slices.sort_unstable_by_key(|slice| slice.column);
        slices
    }

    /// The rasters with a cell in the first COLUMNS columns of a VISIBLE row.
    pub(super) fn rasters(&self, columns: usize, visible: impl Fn(u64) -> bool) -> impl Iterator<Item = TerminalImageKey> {
        let mut next = Some(0u64);
        std::iter::from_fn(move || {
            let &(key, _) = self.shown.range((next?, 0)..).next()?;
            next = key.checked_add(1);
            Some(key)
        })
        .filter(move |&key| {
            let mut serials = self.shown.range((key, 0)..=(key, u64::MAX)).map(|shown| shown.1);
            serials.any(|serial| self.direct.shows(serial, columns, &visible) || self.text.shows(serial, columns, &visible))
        })
        .map(TerminalImageKey)
    }
}

/// Whether ROW is one old row, its first KEPT cells where they were, that
/// neither wrapped nor joined another.
fn is_whole(row: &ReflowedRow, kept: usize) -> bool {
    row.hard_break == Some(row.id)
        && matches!(row.sources.as_slice(), [span]
            if (span.old_row, span.old_column, span.new_column, span.columns) == (row.id, 0, 0, kept))
}
