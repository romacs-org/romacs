//! Fit in logical order, keeping the advances used by both paint and queries.
//! A shaping cluster may contain several independently addressable graphemes.
use super::{Cell, Character, Context, Levels, Mode, Restart, ShapedLine, Shown, Standing, Walk};
use crate::{line::LineText, tree};
use unicode_linebreak::linebreaks;

impl Walk<'_> {
    pub(super) fn shaped_line(&mut self, levels: &Levels) -> Result<(), String> {
        let line = self.line;
        if line.shaped.get().is_none() {
            let shaped = ShapedLine::new(line, levels, self.faces, &mut self.fonts)?;
            line.shaped.set(shaped).map_err(|_| "duplicate shaped line during layout")?;
        }
        Ok(())
    }

    /// The ordinary walker still owns images, tabs, escapes and stretches.
    pub(super) fn visual_item(&mut self, state: &Restart, ch: char) -> Character {
        let byte = state.at;
        let line = self.line;
        let Some(cell) = line.shaped.get().and_then(|s| s.cell(byte)) else {
            return self.character(state, ch, &mut 0);
        };
        let slot = line.slot_at(byte);
        let (a, h, nominal, space) = self.metrics(slot);
        let (ascent, height) = self.context.room.spacing.pad(cell.rise);
        let end = cell.end.min(line.len());
        let shown = Shown::Composed { end, advance: cell.width };
        let step = self.box_step(slot, end, true, state.box_open, &mut 0);
        Character { byte, ch, slot, shown, ascent, height, cell: nominal, space, step,
                    opening: !state.box_open, mixed: cell.rise != (a, h) }
    }

    /// Stop at LIMIT for a window start or an already fitted row. The compact
    /// entries keep even truncated lines free of per-character image payloads.
    pub(super) fn measure_cells(&mut self, pen: &mut Standing, limit: usize) -> Result<Vec<Cell>, String> {
        let mut cells = Vec::new();
        let mut cluster_end = 0;
        let mut cluster = 0;
        let origin = pen.x;
        let mut x = origin;
        let line = self.line;
        while pen.state.at < limit {
            crate::poll(cells.len())?;
            let at = pen.state.at;
            let Some(ch) = line.text[at..].chars().next() else { break };
            let first = at >= cluster_end;
            if first {
                cluster = cells.len();
                x = pen.x;
            }
            let item = self.visual_item(&pen.state, ch);
            let end = match item.shown { Shown::Composed { end, .. } => end, _ => at + ch.len_utf8() };
            let shaped = line.shaped.get().and_then(|s| s.cell(at));
            cluster_end = cluster_end.max(shaped.map_or(end, |s| s.cluster_end));
            let rule = self.context.mode == Mode::Truncate && line.stretch_at(at).is_some_and(|s| s.rule.is_some());
            let width = tree::rule_fit(self.advance_at(pen, &item), pen.x, rule.then_some(self.context.last_x + self.context.shift));
            cells.push(Cell { at, width, height: item.height, ascent: item.baseline(), mixed: item.mixed, first, open: pen.state.box_open });
            pen.x += width;
            pen.state.at = end;
            pen.state.box_open = item.step.open;
            if self.context.mode != Mode::Truncate && x > origin && pen.x > self.context.last_x && pen.x > x {
                let split = break_index(line, self.context, &cells, cluster, end);
                pen.state.at = cells[split].at;
                pen.state.box_open = cells[split].open;
                cells.truncate(split);
                pen.x = cells.iter().fold(origin, |sum, c| sum + c.width);
                break;
            }
        }
        for cell in &cells {
            pen.row_height = pen.row_height.max(cell.height);
            pen.baseline.meet(cell.ascent, cell.mixed);
        }
        Ok(cells)
    }
}

/// Search only as far as the overflowing cluster. Searching for the next
/// opportunity in the entire suffix on each row is quadratic for a long word.
fn break_index(line: &LineText, context: &Context, cells: &[Cell], overflow: usize, end: usize) -> usize {
    if context.mode != Mode::Word { return overflow; }
    let from = cells[0].at;
    let mut breaks = linebreaks(&line.text[from..end]).map(|(at, _)| at + from).peekable();
    let mut last = None;
    for (i, pair) in cells[..=overflow].windows(2).enumerate() {
        let (a, b) = (pair[0].at, pair[1].at);
        if !pair[1].first { continue; }
        while breaks.peek().is_some_and(|&at| at < b) { breaks.next(); }
        let space = |at| line.text[at..].starts_with([' ', '\t']) != line.flipped(at);
        let allowed = if line.flipped(a) || line.flipped(b) || line.text[a..].starts_with('\t') {
            space(a) && !space(b)
        } else { breaks.peek() == Some(&b) };
        if allowed { last = Some(i + 1); }
    }
    last.unwrap_or(overflow)
}
