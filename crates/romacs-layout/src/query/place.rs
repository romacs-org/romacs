//! Where a window's top is in its text: at a row, some of it above the
//! edge. Rows and windows change their heights, so a place is first made
//! one that the text has now, and only then moved.
use super::{Kept, LineHandle, Pass, line_start};
use romacs_layout_input::{Scrolled, Travel};

/// The rows of a text, at one that a window starts with.
trait Rows {
    fn height(&mut self) -> Result<f32, String>;
    /// The height of the text below the row it is at when no window starts
    /// there, None when one does.
    fn below(&mut self) -> Result<Option<f32>, String>;
    /// On to the next row, which there is.
    fn down(&mut self) -> Result<(), String>;
    /// Back to the row above, false at the first.
    fn up(&mut self) -> Result<bool, String>;
    /// To the whole of the row, where a window starts within one.
    fn whole(&mut self) -> Result<(), String>;
}

/// How much of the row ROWS are at is above the edge of a window BODY
/// pixels high, how far it moved to get there, from how far past the end,
/// which ends of the text it looked at, and whether a row taller than the
/// window was in the way.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
struct Place { y: f32, moved: f32, past: f32, met: [bool; 2], tall: bool }

/// How far the last row goes up, BELOW it the text's end: to the window's
/// top, or if taller than the window until that end is at its foot.
fn reach(height: f32, below: f32, body: f32) -> f32 {
    if height > body { (height + below - body).min(height - 1.0) } else { 0.0 }
}

impl Place {
    /// Down ROWS until the edge is within the one they are at.
    fn settle(&mut self, rows: &mut impl Rows, body: f32) -> Result<(), String> {
        loop {
            let height = rows.height()?;
            if self.y <= reach(height, 0.0, body) { return Ok(()); }
            if let Some(below) = rows.below()? {
                let y = self.y.min(reach(height, below, body));
                (self.moved, self.y, self.met[1]) = (self.moved - (self.y - y), y, true);
                return Ok(());
            }
            if self.y < height { return Ok(()); }
            rows.down()?;
            self.y -= height;
        }
    }

    fn by_pixels(&mut self, rows: &mut impl Rows, by: f32, body: f32) -> Result<(), String> {
        (self.y, self.moved) = (self.y + by, self.moved + by);
        if by > 0.0 { return self.settle(rows, body); }
        if self.y < 0.0 { rows.whole()?; }
        while self.y < 0.0 {
            if !rows.up()? {
                (self.moved, self.y, self.met[0]) = (self.moved - self.y, 0.0, true);
                return Ok(());
            }
            self.y += rows.height()?;
        }
        Ok(())
    }

    /// One row down, or UNIT pixels of one taller than the window. False
    /// at the end.
    fn line_down(&mut self, rows: &mut impl Rows, unit: f32, body: f32) -> Result<bool, String> {
        let (height, below) = (rows.height()?, rows.below()?);
        let last = below.is_some();
        self.met[1] |= last;
        let within = below.map_or(height, |below| reach(height, below, body));
        let step = if height > body && (last || self.y + unit < height) { unit.min(within - self.y) } else if last { 0.0 } else { height - self.y };
        self.tall |= height > body;
        self.moved += step;
        if last || self.y + step < height { self.y += step; } else {
            rows.down()?;
            self.y = 0.0;
        }
        Ok(step > 0.0)
    }

    /// One row up, or UNIT pixels of one taller than the window. False at
    /// the beginning.
    fn line_up(&mut self, rows: &mut impl Rows, unit: f32, body: f32) -> Result<bool, String> {
        let mut height = rows.height()?;
        let step = if height > body && self.y > 0.0 { unit.min(self.y) } else {
            rows.whole()?;
            if !rows.up()? {
                (self.moved, self.y, self.met[0]) = (self.moved - self.y, 0.0, true);
                return Ok(false);
            }
            height = rows.height()?;
            let row = if height > body { unit.min(height) } else { height };
            let step = self.y + row;
            self.y += height;
            step
        };
        self.tall |= height > body;
        (self.moved, self.y) = (self.moved - step, self.y - step);
        Ok(true)
    }
}

/// The place Y pixels below the top of the row ROWS are at, or the nearest
/// one the text has, and TRAVEL from there. What it moved leaves out the
/// way to the nearest.
fn travelled(rows: &mut impl Rows, y: f32, travel: Travel, body: f32) -> Result<Place, String> {
    let mut place = Place { y, ..Place::default() };
    place.settle(rows, body)?;
    (place.past, place.moved) = (-place.moved, 0.0);
    match travel {
        Travel::Pixels(by) if by != 0.0 => place.by_pixels(rows, by, body)?,
        Travel::Pixels(_) => {}
        Travel::Lines { n, unit } => for _ in 0..n.unsigned_abs() {
            if !(if n > 0 { place.line_down(rows, unit, body)? } else { place.line_up(rows, unit, body)? }) { break; }
        },
    }
    Ok(place)
}

/// The rows of a pass's text, as a window that starts with one has them.
struct Laid<'p, 'a, 'v, 'k, 'c, 'f> {
    pass: &'p mut Pass<'a, 'v>,
    kept: &'k mut Kept<'c, 'f>,
    line: LineHandle,
    row: usize,
    /// LINE's rows are the text's own, from its hard line's start.
    own: bool,
}

impl Laid<'_, '_, '_, '_, '_, '_> {
    fn start(&mut self) -> Result<usize, String> {
        Ok(self.line.geometry(self.row, self.kept)?.map_or(self.line.start, |(start, _)| start))
    }

    fn next(&mut self) -> Result<Option<usize>, String> {
        Ok(self.line.next_line_start(self.pass.view, self.pass.view.bounds().end))
    }

    fn continued(&mut self) -> Result<bool, String> {
        Ok(self.line.row(self.row, self.kept)?.is_some_and(|row| row.continued))
    }
}

impl Rows for Laid<'_, '_, '_, '_, '_, '_> {
    fn height(&mut self) -> Result<f32, String> {
        Ok(self.line.geometry(self.row, self.kept)?.map_or(self.pass.metrics0.1, |(_, height)| height))
    }

    /// The empty row after a final newline is no place to start.
    fn below(&mut self) -> Result<Option<f32>, String> {
        if self.continued()? { return Ok(None); }
        let end = self.pass.view.bounds().end;
        Ok(match self.next()? {
            None => Some(0.0),
            Some(next) => (next >= end).then_some(self.pass.metrics0.1),
        })
    }

    fn down(&mut self) -> Result<(), String> {
        if self.continued()? {
            self.row += 1;
        } else if let Some(next) = self.next()? {
            self.line = self.pass.read_line(self.kept, next, self.pass.view.bounds().end, false, None)?;
            (self.row, self.own) = (0, true);
        }
        Ok(())
    }

    fn up(&mut self) -> Result<bool, String> {
        self.whole()?;
        if self.row > 0 {
            self.row -= 1;
            return Ok(true);
        }
        let line = self.line.start;
        if line <= self.pass.view.bounds().start { return Ok(false); }
        self.line = self.pass.read_line(self.kept, line_start(self.pass.view, line - 1), line, false, None)?;
        self.row = self.line.row_holding(usize::MAX, self.kept)?;
        Ok(true)
    }

    fn whole(&mut self) -> Result<(), String> {
        if self.own { return Ok(()); }
        let at = self.start()?;
        let line = line_start(self.pass.view, at);
        self.line = self.pass.read_line(self.kept, line, self.pass.view.bounds().end, false, None)?;
        (self.row, self.own) = (self.line.row_holding(at - line, self.kept)?, true);
        Ok(())
    }
}

impl Pass<'_, '_> {
    /// Where a window that starts Y pixels below the top of the row START
    /// begins is after TRAVEL.
    pub(super) fn scrolled(&mut self, kept: &mut Kept, start: usize, y: f32, travel: Travel) -> Result<Scrolled, String> {
        if self.ctx.width == 0 { return Ok(Scrolled { start, y, moved: 0.0, past: 0.0, met: [true; 2], tall: false }); }
        let (line, row) = self.first_line_rows(kept, start)?;
        let body = self.ctx.body_height;
        let mut rows = Laid { pass: self, kept, line, row, own: false };
        let Place { y, moved, past, met, tall } = travelled(&mut rows, y, travel, body)?;
        Ok(Scrolled { start: rows.start()?, y, moved, past, met, tall })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// ROWS, and as the text's end an empty one of BELOW.
    struct Heights { rows: &'static [f32], below: f32, at: usize }

    impl Rows for Heights {
        fn height(&mut self) -> Result<f32, String> { Ok(self.rows[self.at]) }
        fn below(&mut self) -> Result<Option<f32>, String> { Ok((self.at + 1 == self.rows.len()).then_some(self.below)) }
        fn down(&mut self) -> Result<(), String> { self.at += 1; Ok(()) }
        fn up(&mut self) -> Result<bool, String> {
            let more = self.at > 0;
            self.at -= usize::from(more);
            Ok(more)
        }
        fn whole(&mut self) -> Result<(), String> { Ok(()) }
    }

    /// The row and its hidden part a window of BODY pixels comes to from
    /// those of FROM, and how far that is.
    fn go(rows: &'static [f32], body: f32, from: (usize, f32), travel: Travel) -> (usize, f32, f32) {
        let mut rows = Heights { rows, below: 0.0, at: from.0 };
        let place = travelled(&mut rows, from.1, travel, body).unwrap();
        (rows.at, place.y, place.moved)
    }

    /// Heights of rows: plain ones, one taller than a window of 50, and a
    /// text that ends with one.
    const MIXED: &[f32] = &[10.0, 10.0, 200.0, 10.0, 10.0];
    const ENDS_TALL: &[f32] = &[10.0, 200.0];

    #[test]
    fn a_place_the_text_lost_is_made_one_it_has_before_it_moves() {
        for (what, rows, body, from, by, want) in [
            ("as it is", MIXED, 50.0, (2, 70.0), 0.0, (2, 70.0, 0.0)),
            ("the row got shorter", MIXED, 50.0, (0, 14.0), 0.0, (1, 4.0, 0.0)),
            ("rows were removed below", MIXED, 50.0, (3, 14.0), 0.0, (4, 0.0, 0.0)),
            ("a last row's foot stays at the window's", ENDS_TALL, 50.0, (1, 150.0), 0.0, (1, 150.0, 0.0)),
            ("the window got taller", ENDS_TALL, 120.0, (1, 150.0), 0.0, (1, 80.0, 0.0)),
            ("and then moves back at once", ENDS_TALL, 120.0, (1, 150.0), -3.0, (1, 77.0, -3.0)),
            ("but no further on", ENDS_TALL, 120.0, (1, 150.0), 3.0, (1, 80.0, 0.0)),
            ("taller than the row", ENDS_TALL, 300.0, (1, 150.0), -3.0, (0, 7.0, -3.0)),
            ("past both", MIXED, 50.0, (0, 14.0), -20.0, (0, 0.0, -14.0)),
        ] {
            assert_eq!(go(rows, body, from, Travel::Pixels(by)), want, "{what}");
        }
    }

    #[test]
    fn an_empty_last_row_shows_below_a_tall_one() {
        for (body, by, want) in [(50.0, 400.0, (1, 160.0)), (6.0, 400.0, (1, 199.0)), (300.0, 400.0, (1, 0.0))] {
            let mut rows = Heights { rows: ENDS_TALL, below: 10.0, at: 0 };
            let place = travelled(&mut rows, 0.0, Travel::Pixels(by), body).unwrap();
            assert_eq!((rows.at, place.y), want, "in a window of {body}");
        }
    }

    #[test]
    fn lines_go_through_a_row_taller_than_the_window() {
        let lines = |n| Travel::Lines { n, unit: 10.0 };
        for (what, rows, from, n, want) in [
            ("plain rows", MIXED, (0, 0.0), 2, (2, 0.0, 20.0)),
            ("into it", MIXED, (0, 0.0), 5, (2, 30.0, 50.0)),
            ("out of it", MIXED, (2, 170.0), 3, (3, 0.0, 30.0)),
            ("through it", MIXED, (1, 0.0), 22, (4, 0.0, 220.0)),
            ("no further than the last row", MIXED, (3, 0.0), 7, (4, 0.0, 10.0)),
            ("its foot stays at the window's", ENDS_TALL, (0, 0.0), 90, (1, 150.0, 160.0)),
            ("back into it", MIXED, (4, 0.0), -3, (2, 180.0, -30.0)),
            ("back out of it", MIXED, (2, 15.0), -3, (1, 0.0, -25.0)),
            ("back through it", MIXED, (4, 0.0), -23, (0, 0.0, -230.0)),
            ("a part of a plain row goes with the row above", MIXED, (1, 4.0), -1, (0, 0.0, -14.0)),
            ("no further than the first", MIXED, (1, 4.0), -9, (0, 0.0, -14.0)),
        ] {
            assert_eq!(go(rows, 50.0, from, lines(n)), want, "{what}");
        }
    }
}
