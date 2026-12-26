//! Scrolling by pixels, as a finger on a touchpad moves the text.
//!
//! The window starts at the row at its top and its vscroll hides that
//! row's part above the edge. The rows are the heights layout paints, so
//! the text moves by the pixels asked for whatever the rows are.
use super::{redisplay::byte_at, Windows};
use crate::{
    coordinates::text_count, layout_view::QueryOpts, motion::{shown_row_start, Below}, prim::Fault,
    Result, Value, Vm,
};
use romacs_display_protocol::px;
use romacs_layout_input::{Query, Reply, Scrolled};

impl Vm {
    /// Move WINDOW's text up by PIXELS, down when they are negative, and
    /// point with it where its row would leave the window. The pixels it
    /// moved, fewer than asked for at an end of the text. Redisplay holds
    /// the window there unless NOFORCE, as for `set-window-start`.
    pub(crate) fn scroll_window_pixels(&mut self, window: Value, pixels: i64, noforce: bool) -> std::result::Result<i64, Fault> {
        let follow = Windows::new(self).old_point_is_point(window)?;
        let moved = self.with_window_buffer(window, |vm, buffer| vm.scroll_pixels_in(window, buffer, pixels, noforce))
            .map_err(|error| self.rows_fault(error))?;
        if moved != 0 && follow { Windows::new(self).old_point_to_point(window)?; }
        Ok(moved)
    }

    /// The pixels a scroll of WINDOW by N lines, or a page the way N goes,
    /// moves its text where a row taller than the window is in the way: by
    /// rows, the part of it that does not show would be skipped. A page
    /// keeps CONTEXT rows of the plain height. None where no such row is.
    pub(super) fn within_tall_row(&mut self, window: Value, buffer: Value, start: usize, (n, page, body, context): (i64, bool, u32, i64)) -> Result<Option<i64>> {
        let Some(laid) = self.window_layout(window)? else { return Ok(None) };
        let context = if page { context } else { 0 };
        let tall = if n > 0 {
            laid.filled.foot.is_some_and(|row| text_count(row) <= context.max(text_count(laid.filled.cut)))
        } else {
            laid.filled.head || n < 0 && self.window_scrolled(window, buffer, start, -1, body)?
                .is_some_and(|above| above.short == 0.0 && above.y + 1.0 > px::of(body))
        };
        let unit = i64::from(self.window_row_height(window)?);
        let pixels = if page { (i64::from(body) - context * unit).max(unit) * n.signum() } else { n * unit };
        Ok((tall && n != 0).then_some(pixels))
    }

    pub(super) fn scroll_pixels_in(&mut self, window: Value, buffer: Value, pixels: i64, noforce: bool) -> Result<i64> {
        self.mirror_shown(buffer)?;
        let body = self.window_text_body_height(window)?;
        let (marker, vscroll) = { let w = self.window(window)?; (w.start, w.vscroll_px) };
        let position = self.marker_position_value(marker)?.integer_value().unwrap_or(1);
        let mut start = byte_at(self.shown_text(buffer)?, position)?;
        let mut hidden = i64::from(vscroll);
        // A window's height at a time, so a quit is seen in a long way.
        let step = i64::from(body.max(1));
        let mut left = pixels;
        while left != 0 {
            self.native_poll_text()?;
            let part = left.clamp(-step, step);
            let place = self.window_scrolled(window, buffer, start, hidden + part, body)?.ok_or("no layout host")?;
            (start, hidden, left) = (place.start, px::truncate(place.y.round()), left - part);
            if place.short >= 1.0 { left += part.signum() * px::truncate(place.short.round()); break; }
        }
        // Text cut short under the window left it past the end already.
        if (pixels - left).signum() != pixels.signum() { return Ok(0); }
        let position = self.pos_at(buffer, start)?;
        self.set_lisp_window_start(window, position, noforce)?;
        self.set_window_vscroll_px(window, u32::try_from(hidden).unwrap_or(0))?;
        self.point_into_whole_rows(window, buffer, start, body)?;
        Ok(pixels - left)
    }

    /// The row Y pixels from the top of the one START begins, by the byte
    /// it starts at.
    fn window_scrolled(&mut self, window: Value, buffer: Value, start: usize, y: i64, body: u32) -> Result<Option<Scrolled>> {
        let opts = QueryOpts { width: None, body_height: Some(px::of(body)), vscroll_px: Some(0), point_byte: None };
        let y = px::signed(y);
        if self.is_plain_for_query(window, buffer)? {
            return Ok(match self.query_plain(window, buffer, opts, Query::Scrolled { start, y })? { Some(Reply::Scrolled(place)) => Some(place), _ => None });
        }
        let ends = { let r = self.shown_text(buffer)?.accessible(); (r.start.0, r.end.0) };
        let mut rows = self.rows_held(window, px::extent(y.abs()))?.saturating_add(2);
        loop {
            let (up, down) = if y < 0.0 { (rows, 0) } else { (0, rows) };
            let (from, to, shown) = self.shown_span_around(window, buffer, start, start, up, Below::Screen(down))?;
            let query = Query::Scrolled { start: shown.display_byte(start), y };
            let Some(Reply::Scrolled(place)) = self.query_shown(window, buffer, &shown, opts, query)? else { return Ok(None) };
            // A row taller than Y fills what was asked for: the text shown
            // ends with it, and it looks like the last one.
            if place.short > 0.0 && (if y < 0.0 { from > ends.0 } else { to < ends.1 }) {
                self.native_poll_text()?;
                rows = rows.saturating_mul(2);
                continue;
            }
            return Ok(Some(Scrolled { start: shown_row_start(&shown, self.shown_text(buffer)?, from, place.start), ..place }));
        }
    }

    /// Move WINDOW's point to the nearest whole row inside `scroll-margin`
    /// when its own, in a window starting at byte START, is not whole.
    fn point_into_whole_rows(&mut self, window: Value, buffer: Value, start: usize, body: u32) -> Result<()> {
        let point = self.window_point_value(window)?.as_integer()?;
        let point = byte_at(self.shown_text(buffer)?, point)?;
        let margin = self.scroll_margin_rows(window, body)?;
        let (cut, whole) = self.whole_rows(window, body)?;
        // One row taller than the window counts as shown.
        if whole < 1 && point == start { return Ok(()); }
        let (first, last) = (cut + margin, cut + (whole - 1 - margin).max(margin));
        let to = if whole < 1 { start } else {
            let (top, ..) = self.rows_vertical_motion_next(window, start, first, None)?.ok_or("no layout host")?;
            if point < top { top } else {
                let (bottom, _, next) = self.rows_vertical_motion_next(window, start, last, None)?.ok_or("no layout host")?;
                if next.is_none_or(|end| point < end) { return Ok(()); }
                bottom
            }
        };
        let position = self.pos_at(buffer, to)?;
        self.set_window_point_position(window, position)
    }
}
