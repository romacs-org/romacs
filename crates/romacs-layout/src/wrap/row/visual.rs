//! Reorder only after the row has its final logical range. Physical positions
//! are measured before horizontal scrolling, including on right-aligned rows.
mod affinity;
mod fit;
pub(super) mod paint;

use super::{Ask, Character, Context, Goal, Mode, Progress, Restart, Shown, Standing, Started, Walk, Walked};
use crate::{bidi::Levels, shaping::ShapedLine, wrap::stops::Stops};
use std::rc::Rc;

struct Cell {
    at: usize,
    width: f32,
    height: f32,
    ascent: Option<f32>,
    mixed: bool,
    first: bool,
    open: bool,
}

struct Visual {
    cells: Vec<Cell>,
    order: crate::bidi::RowOrder,
    end: usize,
    left: f32,
    right: f32,
    rtl: bool,
    shift: f32,
}

impl Walk<'_> {
    pub(super) fn visual_row(&mut self, mut row: Progress, levels: &Levels, mut ask: Ask) -> Result<Walked, String> {
        self.shaped_line(levels)?;
        // Joining, explicit embeddings and paired brackets can all depend
        // on text beyond the break.
        row.horizon = usize::MAX;
        if let Some(at) = ask.until {
            self.measure_cells(&mut row.pen, at.min(self.line.len()))?;
            row.pen.state.at = at;
            return Ok(Walked::At(row.pen));
        }
        if ask.starting {
            let at = row.pen.state.at;
            let (how, restart) = if row.pen.x > row.pen.x0 {
                (Started::Forced, self.continuation(&row.pen))
            } else { (Started::InPlace, row.pen.state) };
            row.begin(how, restart, self.x0_at(at), self.default_metrics().1);
            self.start_prefix(&mut row, &mut ask);
        }
        let visual = self.arrange(levels, &mut row.pen, self.line.len())?;
        let next = (visual.end < self.line.len()).then(|| self.continuation(&row.pen));
        if let Some(goal) = ask.goal {
            let x = match goal {
                Goal::Window(x) => x,
                Goal::Text(x) => row.pen.x0 + x,
            };
            row.pen.state.at = visual.hit(x, next.is_some())?;
            return Ok(Walked::At(row.pen));
        }
        if self.context.mode == Mode::Truncate && row.pen.x > self.context.last_x + self.context.shift {
            row.pen.cut = Some(self.context.last_x);
        }
        let keep_stops = ask.keep_stops;
        let coverage = self.paint_visual(&visual, &mut row, &mut ask, next.is_some())?;
        let mut result = row.finish((self.line, self.context.room), next, ask);
        if let Walked::Row { row, unsettled: false, .. } = &mut result {
            row.spans = Some(coverage.spans().into());
            if keep_stops { row.stops = Some(Rc::new(visual.stops(row.continued)?)); }
        }
        Ok(result)
    }

    fn continuation(&self, pen: &Standing) -> Restart {
        let tab = self.line.text[pen.state.at..].starts_with('\t');
        let continued = pen.state.continued + self.context.taken(if tab { self.context.last_x } else { pen.x });
        Restart { continued, continuation: true, ..pen.state }
    }

    fn arrange(&mut self, levels: &Levels, pen: &mut Standing, limit: usize) -> Result<Visual, String> {
        #[cfg(test)]
        romacs_display_protocol::call_count::count("layout.visual-arrangements");
        let start = pen.state.at;
        let origin = pen.x;
        let cells = self.measure_cells(pen, limit)?;
        let end = pen.state.at;
        let starts: Vec<_> = cells.iter().map(|c| c.at).collect();
        let order = levels.order(&self.line.text, start..end, &starts)?;
        let rtl = levels.rtl();
        let left = if rtl { self.context.width - (pen.x - pen.x0) } else { origin };
        let right = if rtl { self.context.width - (origin - pen.x0) } else { pen.x };
        let shift = if rtl { -self.context.shift } else { self.context.shift };
        Ok(Visual { cells, order, end, left, right, rtl, shift })
    }
}

impl Visual {
    fn stops(&self, continued: bool) -> Result<Stops, String> {
        let cells = self.order.indices.iter().map(|&i| {
            let cell = &self.cells[i];
            (cell.width > 0.0).then_some((i, cell.at))
        });
        Stops::new(self.cells.len(), cells, (!continued).then_some(self.end), self.rtl)
    }

    /// Each cell's physical origin, logical start and exclusive end.
    fn placed(&self) -> impl Iterator<Item = (f32, &Cell, usize, bool)> {
        self.order.indices.iter().scan(self.left, |x, &i| {
            let cell = &self.cells[i];
            let end = self.cells.get(i + 1).map_or(self.end, |next| next.at);
            let at = *x;
            *x += cell.width;
            Some((at, cell, end, self.order.levels[i].is_rtl()))
        })
    }

    /// A block cursor owns both halves of its glyph. Outside the text, stop
    /// at the nearest physical end, including EOL only on its reading side.
    fn hit(&self, goal: f32, continued: bool) -> Result<usize, String> {
        if self.rtl && !continued && goal < self.left { return Ok(self.end); }
        let mut last = None;
        for (i, (x, cell, _, _)) in self.placed().enumerate() {
            crate::poll(i)?;
            if cell.width <= 0.0 { continue; }
            if goal < x + cell.width { return Ok(cell.at); }
            last = Some(cell.at);
        }
        Ok(if self.rtl || continued { last.unwrap_or(self.end) } else { self.end })
    }
}
