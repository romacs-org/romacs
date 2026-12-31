//! Images shown by text. The text on the grid is the truth: each row that
//! changed is read again before it is sent, and its cells follow.

use std::collections::HashSet;
use std::ops::Range;

use alacritty_terminal::grid::{Dimensions, Grid};
use alacritty_terminal::index::Line;
use alacritty_terminal::term::cell::Cell;

use super::{FULL, Images, Quarters};
use crate::terminal::layer::Name;
use crate::terminal::placeholders::{self, Tile};
use crate::terminal::placements::{Named, Screen};
use crate::terminal::rows::ChangedRow;

/// Bytes are not what the cells of text are short of.
const FEWER_CELLS: Quarters = Quarters { cells: 3, shared: FULL.shared };

/// What the rows read so far have taken from those above.
struct Above {
    /// No text above this line shows an image.
    top: Line,
    pruned: bool,
    /// Nothing is left there to take.
    empty: bool,
}

impl Images {
    /// The rows to read again beside those with new text. None is every row.
    pub(in crate::terminal) fn unread(&mut self, alternate: bool) -> Option<HashSet<u64>> {
        self.screens[usize::from(alternate)].take_unread()
    }

    /// Give each of ROWS, oldest first, the images its text names. The lowest
    /// get theirs first, and take the room of what is above them.
    pub(in crate::terminal) fn read_text(&mut self, alternate: bool, grid: &Grid<Cell>, rows: &[ChangedRow]) {
        let target = usize::from(alternate);
        let mut above = Above { top: grid.topmost_line(), pruned: false, empty: false };
        for row in rows.iter().rev() {
            let (cells, missing) = named(&self.screens[target], &grid[row.line]);
            let mut cells = self.screens[target].uncovered(row.id, cells);
            // Settled before it is written: a row that changes and changes
            // back is sent again, with every line after it.
            if !self.screens[target].has_room(row.id, cells.len()) {
                self.take_from_above(target, grid, row.line, &mut above);
                if !self.screens[target].has_room(row.id, cells.len()) {
                    cells.clear();
                }
            }
            self.screens[target].show_text(row.id, cells, missing);
        }
    }

    /// Free cells above LINE, first those that text shows, from the top, then
    /// whole pictures. The session gets every line after them once more, so
    /// they go down to three quarters.
    fn take_from_above(&mut self, target: usize, grid: &Grid<Cell>, line: Line, above: &mut Above) {
        if above.empty {
            return;
        }
        if !std::mem::replace(&mut above.pruned, true) {
            self.prune_lost(target == 1, grid);
        }
        while above.top < line && self.over(target, FEWER_CELLS).cells {
            self.screens[target].blank_row(grid[above.top].row_stamp().0);
            above.top += 1;
        }
        if self.over(target, FEWER_CELLS).cells {
            let screen = &self.screens[target];
            let mut spared = screen.direct_in_rows(ids(grid, line..grid.bottommost_line() + 1));
            spared.extend(screen.virtuals());
            self.evict(target, FEWER_CELLS, |screen, serial| screen != target || spared.contains(&serial));
            above.empty = self.over(target, FEWER_CELLS).cells;
        }
    }
}

fn ids(grid: &Grid<Cell>, lines: Range<Line>) -> impl Iterator<Item = u64> + '_ {
    (lines.start.0..lines.end.0).map(|line| grid[Line(line)].row_stamp().0)
}

/// What the text of ROW shows on SCREEN, and the images it names in vain: ones
/// that are not there, or not that large. None can be sent as image 0.
fn named<'a>(screen: &Screen, row: impl IntoIterator<Item = &'a Cell>) -> (Vec<Named>, Vec<u32>) {
    let (mut cells, mut missing) = (Vec::new(), Vec::new());
    for Tile { column, image, placement, image_row, image_column } in placeholders::resolve(row) {
        let placed = screen.named(Name { image, name: placement });
        if let Some((serial, fit)) = placed.filter(|(_, fit)| image_column < fit.columns && image_row < fit.rows) {
            cells.push(Named { column, serial, source: fit.tile(image_column, image_row) });
        } else if image != 0 {
            missing.push(image);
        }
    }
    missing.sort_unstable();
    missing.dedup();
    (cells, missing)
}
