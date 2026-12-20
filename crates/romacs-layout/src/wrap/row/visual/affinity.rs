//! A block usually represents the start of its glyph. Its trailing side
//! offers a second caret only where the next glyph starts elsewhere.
use super::{Cell, Walk};
use crate::{line::LineText, wrap::Row};
use romacs_layout_input::view::Split;

impl Walk<'_> {
    pub(crate) fn split_boundary(&mut self, row: &Row, at: usize, before: bool) -> Result<Option<Split>, String> {
        let line = self.line;
        let Some(levels) = line.levels.as_ref() else { return Ok(None) };
        self.shaped_line(levels)?;
        let mut pen = self.standing(&row.restart, false);
        pen.x = self.prefix(row.restart.at, row.restart.continuation, pen.x0, |_, _, _, _, _| {});
        let visual = self.arrange(levels, &mut pen, row.end)?;
        let index = visual.cells.partition_point(|cell| cell.at < at);
        let Some(index) = index.checked_sub(usize::from(before)) else { return Ok(None) };
        let Some(cell) = visual.cells.get(index) else { return Ok(None) };
        let point = visual.cells.get(index + 1).map_or(visual.end, |next| next.at);
        let target = if before { point } else { cell.at };
        if target != at || !editable(line, cell) { return Ok(None); }
        let mut current = None;
        let mut neighbor = None;
        for (i, (x, placed, _, rtl)) in visual.placed().enumerate() {
            crate::poll(i)?;
            if placed.at == cell.at { current = Some((x, rtl)); }
            if placed.at == point { neighbor = Some((x, placed, rtl)); }
            if current.is_some() && (neighbor.is_some() || point == row.end) { break; }
        }
        let Some((x, cell_rtl)) = current else { return Ok(None) };
        let split = Split { cell: cell.at, point, cell_rtl, row_rtl: visual.rtl };
        let trailing = if cell_rtl { x } else { x + cell.width };
        let leading = if point == row.end {
            // A continuation starts on another row. The newline is a
            // virtual cell beyond the reading end of the last row.
            if row.continued { return Ok(Some(split)); }
            if visual.rtl { visual.left } else { visual.right }
        } else {
            let Some((nx, next, next_rtl)) = neighbor else { return Ok(None) };
            if !editable(line, next) { return Ok(None); }
            if next_rtl { nx + next.width } else { nx }
        };
        Ok(((leading - trailing).abs() > f32::EPSILON).then_some(split))
    }
}

fn editable(line: &LineText, cell: &Cell) -> bool {
    cell.width > 0.0 && !line.text[cell.at..].starts_with(char::is_control)
        && line.stretch_at(cell.at).is_none() && line.image_at(cell.at).is_none()
}
