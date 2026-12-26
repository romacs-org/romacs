//! Scrolling by pixels, as a finger on a touchpad moves the text.
//!
//! The window starts at the row at its top and its vscroll hides that
//! row's part above the edge. The rows are the heights layout paints, so
//! the text moves by the pixels asked for whatever the rows are.
use super::{redisplay::byte_at, Windows};
use crate::{
    coordinates::text_count, display::ShownText, layout_view::QueryOpts, motion::{shown_row_start, Below}, prim::Fault,
    Result, Value, Vm,
};
use romacs_display_protocol::px;
use romacs_layout_input::{Query, Reply, Scrolled, Travel};

impl Vm {
    /// Move WINDOW's text up by PIXELS, down when they are negative, and
    /// point with it where its row would leave the window. The pixels it
    /// moved, fewer than asked for at an end of the text. Redisplay holds
    /// the window there unless NOFORCE, as for `set-window-start`.
    pub(crate) fn scroll_window_pixels(&mut self, window: Value, pixels: i64, noforce: bool) -> std::result::Result<i64, Fault> {
        let follow = Windows::new(self).old_point_is_point(window)?;
        let moved = self.with_window_buffer(window, |vm, buffer| vm.travel(window, buffer, Travel::Pixels(px::signed(pixels)), noforce))
            .map_err(|error| self.rows_fault(error))?.unwrap_or(0);
        if moved != 0 && follow { Windows::new(self).old_point_to_point(window)?; }
        Ok(moved)
    }

    /// How a scroll of WINDOW by N lines, or a page the way N goes, moves
    /// its text where a row taller than the window can be in the way: by
    /// rows, the part of it that does not show would be skipped. A page
    /// keeps CONTEXT rows of the plain height. None where no such row is.
    pub(super) fn past_tall_row(&mut self, window: Value, buffer: Value, start: usize, (n, page, body, context): (i64, bool, u32, i64)) -> Result<Option<Travel>> {
        let Some(laid) = self.window_layout(window)?.filter(|_| n != 0) else { return Ok(None) };
        let unit = i64::from(self.window_row_height(window)?);
        if !page {
            let shown = |row: usize| text_count(row) < text_count(laid.filled.cut) + n;
            let plain = n > 0 && !laid.filled.head && laid.filled.foot.is_none_or(|row| !shown(row)) && !shown(laid.filled.cut + laid.filled.whole);
            return Ok((!plain).then_some(Travel::Lines { n, unit: px::signed(unit) }));
        }
        let vscroll = self.window(window)?.vscroll_px;
        let tall = if n > 0 {
            laid.filled.foot.is_some_and(|row| text_count(row) <= context.max(text_count(laid.filled.cut)))
        } else {
            laid.filled.head || self.window_travelled(window, buffer, (start, vscroll), Travel::Pixels(-1.0), body)?
                .is_some_and(|above| above.moved < 0.0 && above.y + 1.0 > px::of(body))
        };
        Ok(tall.then_some(Travel::Pixels(px::signed((i64::from(body) - context * unit).max(unit) * n.signum()))))
    }

    /// TRAVEL in WINDOW, whose point goes along where its row would leave
    /// the window: the pixels the text moved, none where TRAVEL is by lines
    /// and those are all plain rows.
    pub(super) fn travel(&mut self, window: Value, buffer: Value, travel: Travel, noforce: bool) -> Result<Option<i64>> {
        self.mirror_shown(buffer)?;
        let body = self.window_text_body_height(window)?;
        let (marker, vscroll) = { let w = self.window(window)?; (w.start, w.vscroll_px) };
        let position = self.marker_position_value(marker)?.integer_value().unwrap_or(1);
        let mut at = (byte_at(self.shown_text(buffer)?, position)?, vscroll);
        // A window's height at a time, so a quit is seen in a long way.
        let step = px::of(body.max(1));
        let (mut left, mut moved) = (travel, 0.0);
        loop {
            self.native_poll_text()?;
            let part = match left { Travel::Pixels(by) => Travel::Pixels(by.clamp(-step, step)), lines @ Travel::Lines { .. } => lines };
            let place = self.window_travelled(window, buffer, at, part, body)?.ok_or("no layout host")?;
            if matches!(part, Travel::Lines { .. }) && !place.tall { return Ok(None); }
            at = (place.start, px::extent(place.y.round()));
            moved += place.moved;
            let (Travel::Pixels(by), Travel::Pixels(part)) = (left, part) else { break };
            if (by - part).abs() < 0.5 || (place.moved - part).abs() >= 0.5 { break; }
            left = Travel::Pixels(by - part);
        }
        let position = self.pos_at(buffer, at.0)?;
        self.set_lisp_window_start(window, position, noforce)?;
        self.set_window_vscroll_px(window, at.1)?;
        self.point_within_margin(window, buffer, at, body)?;
        Ok(Some(px::truncate(moved.round())))
    }

    /// Where WINDOW, BODY pixels high, is after TRAVEL from START, the byte
    /// its first row starts at and the pixels above its edge. The nearest
    /// place the text has comes first, which is all a TRAVEL of none asks.
    fn window_travelled(&mut self, window: Value, buffer: Value, (start, vscroll): (usize, u32), travel: Travel, body: u32) -> Result<Option<Scrolled>> {
        let opts = QueryOpts { width: None, body_height: Some(px::of(body)), vscroll_px: Some(0), point_byte: None };
        let y = px::of(vscroll);
        if self.is_plain_for_query(window, buffer)? {
            return Ok(match self.query_plain(window, buffer, opts, Query::Scrolled { start, y, travel })? { Some(Reply::Scrolled(place)) => Some(place), _ => None });
        }
        let ends = { let r = self.shown_text(buffer)?.accessible(); (r.start.0, r.end.0) };
        let (above, below, rows) = match travel {
            Travel::Pixels(by) => (px::extent((-by).max(0.0)), vscroll.saturating_add(px::extent(by.max(0.0))), 0),
            Travel::Lines { n, .. } => (0, vscroll, n),
        };
        let count = |rows: i64| usize::try_from(rows.max(0)).unwrap_or(usize::MAX);
        let mut up = if above > 0 || rows < 0 { self.rows_held(window, above)?.saturating_add(count(rows.saturating_neg())).saturating_add(2) } else { 0 };
        let mut down = self.rows_held(window, below)?.saturating_add(count(rows)).saturating_add(2);
        loop {
            let (from, to, shown) = self.shown_span_around(window, buffer, start, start, up, Below::Screen(down))?;
            let query = Query::Scrolled { start: shown.display_byte(start), y, travel };
            let Some(Reply::Scrolled(place)) = self.query_shown(window, buffer, &shown, opts, query)? else { return Ok(None) };
            // The shown text ends sooner than the buffer's where rows are
            // taller than plain ones.
            let more = (place.met[0] && from > ends.0, place.met[1] && to < ends.1);
            if more == (false, false) { return self.place_from_start(window, buffer, &shown, from, place).map(Some); }
            self.native_poll_text()?;
            if more.0 { up = up.saturating_mul(2).max(2); }
            if more.1 { down = down.saturating_mul(2); }
        }
    }

    /// PLACE in SHOWN, which starts at byte FROM, by the buffer byte a
    /// window starts at. Rows of strings that stand at that byte come
    /// first in such a window, so they count as above its edge.
    fn place_from_start(&mut self, window: Value, buffer: Value, shown: &ShownText, from: usize, place: Scrolled) -> Result<Scrolled> {
        let start = shown_row_start(shown, self.shown_text(buffer)?, from, place.start);
        let first = shown.display_byte(start);
        let mut y = place.y;
        if first < place.start {
            let rows = Query::RowsBetween { from: first, to: place.start, y_limit: None, row_start: true };
            if let Some(Reply::RowsBetween(span)) = self.query_shown(window, buffer, shown, QueryOpts { vscroll_px: Some(0), ..QueryOpts::default() }, rows)? {
                y += span.rows.iter().take_while(|row| row.start < place.start).map(|row| row.height).sum::<f32>();
            }
        }
        Ok(Scrolled { start, y, ..place })
    }

    /// Take WINDOW, whose text or size may have changed, back from past the
    /// end of its text, where only part of a row above its edge puts it.
    pub(super) fn settle_window_start(&mut self, window: Value, buffer: Value, start: usize, body: u32) -> Result<usize> {
        let vscroll = self.window(window)?.vscroll_px;
        if vscroll == 0 { return Ok(start); }
        let Some(place) = self.window_travelled(window, buffer, (start, vscroll), Travel::Pixels(0.0), body)?.filter(|place| place.past > 0.0) else { return Ok(start) };
        self.set_window_vscroll_px(window, px::extent(place.y.round()))?;
        Ok(place.start)
    }

    /// Move WINDOW's point to the nearest row redisplay would leave it on,
    /// when its own is not one, in a window that starts at AT.
    fn point_within_margin(&mut self, window: Value, buffer: Value, (start, vscroll): (usize, u32), body: u32) -> Result<()> {
        let point = self.window_point_value(window)?.as_integer()?;
        let point = byte_at(self.shown_text(buffer)?, point)?;
        let margin = self.scroll_margin_pixels(window, body)?;
        let to = self.window_row_within(window, buffer, (start, vscroll), (point, margin), body)?;
        if to == point { return Ok(()); }
        let position = self.pos_at(buffer, to)?;
        self.set_window_point_position(window, position)
    }

    fn window_row_within(&mut self, window: Value, buffer: Value, (start, vscroll): (usize, u32), (pos, margin): (usize, f32), body: u32) -> Result<usize> {
        let opts = QueryOpts { width: None, body_height: Some(px::of(body)), vscroll_px: Some(vscroll), point_byte: None };
        if self.is_plain_for_query(window, buffer)? {
            return Ok(match self.query_plain(window, buffer, opts, Query::Within { start, pos, margin })? { Some(Reply::PositionAt(to)) => to, _ => pos });
        }
        let rows = self.rows_held(window, body.saturating_add(vscroll))?.saturating_add(2);
        // With the row above, START is not the text's beginning, where no margin is.
        let (from, _, shown) = self.shown_span_around(window, buffer, start, pos, usize::from(margin > 0.0), Below::Screen(rows))?;
        let has_point = pos >= shown.range.start && pos <= shown.range.end;
        let at = if pos < start { 0 } else if has_point { shown.point_byte } else { shown.text.utf8.len() };
        let Some(Reply::PositionAt(to)) = self.query_shown(window, buffer, &shown, opts, Query::Within { start: shown.display_byte(start), pos: at, margin })? else { return Ok(pos) };
        Ok(if to == at && has_point { pos } else { shown_row_start(&shown, self.shown_text(buffer)?, from, to) })
    }
}
