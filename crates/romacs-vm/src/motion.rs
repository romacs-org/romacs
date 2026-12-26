//! Lisp's row questions answered by pure layout queries (`LayoutHost::query`;
//! ledger/divergences VM2-VMOTION1): plain buffers borrow `&TextBody` directly
//! via `BufferView` with zero snapshot or text copying; buffers with display
//! specs, invisibility, overlays, or face properties fall back to `ShownText`.
mod affinity;

use crate::coordinates::{ByteOffset, CharOffset};
use crate::display::ShownText;
use crate::known::Known;
use crate::layout_view::QueryOpts;
use crate::text::Newlines;
use crate::{Result, Value, Vm};
use romacs_display_protocol::px;
use romacs_layout_input::{Goal, LineWrap, Query, Reply, SpanRows, Visibility};

/// Exact row requests (recenter) and a screen budget differ when
/// individual rows are taller than the default face.
#[derive(Clone, Copy)]
pub(crate) enum Below { Rows(usize), Screen(usize) }

/// One shown motion step: (the byte starting the row reached, the byte at
/// the goal x on it), the rows moved, the next row's start and whether
/// there can be more.
type MotionStep = ((usize, usize), i64, Option<usize>, bool);

/// The rows a motion goes between quit polls, at most.
const MOTION_STEP: i64 = 1024;
const ZERO_VSCROLL: QueryOpts = QueryOpts { width: None, body_height: None, vscroll_px: Some(0), point_byte: None };

/// Where a motion over rows starts from its byte: the row showing it, the
/// row it starts, or the far side of the strings standing at it.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Origin { Point, Row, Strings }

impl Vm {
    /// Current window geometry, independent of the last submitted frame.
    pub(crate) fn visual_motion(&mut self, window: Value, buffer: Value, pt: usize, right: bool) -> Result<Reply> {
        let pt = self.caret_byte(window, buffer, pt)?;
        let opts = QueryOpts { point_byte: Some(pt), ..ZERO_VSCROLL };
        if let Some(reply) = self.query_redisplay(window, buffer, opts, Query::Visual { pos: pt, right, anchor: None })? {
            return Ok(reply);
        }
        // A shown line can contain several buffer lines. Extend it only
        // when crossing a hard break needs the next line's reading edge.
        let bounds = self.shown_text(buffer)?.accessible();
        let mut from = self.visible_line_start(window, buffer, pt)?;
        let mut to = self.next_visible_line(window, buffer, pt, bounds.end.0)?.unwrap_or(bounds.end.0);
        loop {
            let shown = self.window_text_kept(window, 0, Some(from..to), true, Some(pt))?;
            let pos = shown.point_byte;
            let opts = QueryOpts { point_byte: Some(pos), ..ZERO_VSCROLL };
            // Only display cell starts are tested. The byte after PT
            // delimits all generated strings and the cell at that anchor.
            let anchor = shown.has_segments().then(|| {
                let past = if pt == bounds.end.0 { shown.text.utf8.len() + 1 } else { shown.display_byte(pt + 1) };
                (shown.display_byte(pt), past)
            });
            let q = Query::Visual { pos, right, anchor };
            match self.query_shown(window, buffer, &shown, opts, q)?.ok_or("missing visual layout")? {
                Reply::VisualBoundary { end: false } if from > bounds.start.0 => {
                    from = self.visible_line_start(window, buffer, from - 1)?;
                }
                Reply::Visual(at) if at < shown.text.utf8.len() || to == bounds.end.0 => {
                    return Ok(Reply::Visual(shown.buffer_byte(at)));
                }
                Reply::Visual(_) | Reply::VisualBoundary { end: true } if to < bounds.end.0 => {
                    to = self.next_visible_line(window, buffer, to, bounds.end.0)?.unwrap_or(bounds.end.0);
                }
                reply => return Ok(reply),
            }
            self.native_poll_text()?;
        }
    }

    /// GNU's vertical-motion over paint's rows, stepping in [`MOTION_STEP`]
    /// chunks with quit polls. None with no layout host.
    pub(crate) fn rows_vertical_motion(&mut self, window: Value, pt: usize, lines: i64, goal_x: Option<f32>) -> Result<Option<(usize, i64)>> {
        Ok(self.rows_vertical_motion_next(window, pt, lines, goal_x)?.map(|(p, m, _)| (p, m)))
    }

    /// Point's motion over those rows. Strings can show PT on several of
    /// them, so rows away can be PT again and point would never get past:
    /// it then goes to the row beyond them, if there is one.
    pub(crate) fn rows_point_motion(&mut self, window: Value, pt: usize, lines: i64, goal_x: Option<f32>) -> Result<Option<(usize, i64)>> {
        let motion = self.rows_vertical_motion(window, pt, lines, goal_x)?;
        let Some((at, moved)) = motion else { return Ok(None) };
        if at != pt || moved == 0 { return Ok(motion); }
        let beyond = self.with_window_buffer(window, |vm, buffer| vm.vertical_motion_in(window, buffer, pt, lines.signum(), goal_x, Origin::Strings))?;
        Ok(beyond.filter(|&(to, ..)| if lines > 0 { to > pt } else { to < pt }).map(|(to, ..)| (to, moved)).or(motion))
    }

    pub(crate) fn rows_vertical_motion_next(&mut self, window: Value, pt: usize, lines: i64, goal_x: Option<f32>) -> Result<Option<(usize, i64, Option<usize>)>> {
        if !self.ui.has_layout() { return Ok(None); }
        self.with_window_buffer(window, |vm, buffer| vm.vertical_motion_in(window, buffer, pt, lines, goal_x, Origin::Point))
    }

    fn vertical_motion_in(&mut self, window: Value, buffer: Value, pt: usize, lines: i64, goal_x: Option<f32>, origin: Origin) -> Result<Option<(usize, i64, Option<usize>)>> {
        if self.plain_measurement(window, buffer, pt..pt)?
            && let Some(reply) = self.plain_vertical_motion(window, buffer, pt, lines, goal_x, origin == Origin::Row)?
        {
            return Ok(Some(reply));
        }
        self.shown_vertical_motion(window, buffer, pt, lines, goal_x, origin)
    }

    fn plain_vertical_motion(&mut self, window: Value, buffer: Value, pt: usize, lines: i64, goal_x: Option<f32>, from_row: bool) -> Result<Option<(usize, i64, Option<usize>)>> {
        let (begv, start) = self.motion_bounds(window, buffer)?;
        let (mut at, moved, next) = if !from_row && self.window_line_wrap(window, buffer)? == LineWrap::Truncate {
            let b = self.shown_text(buffer)?;
            let (zv, line) = (b.accessible().end.0, crate::window::line_start(b, begv, pt));
            let anchor = if line < start && start <= pt { start } else { line };
            let (p, m) = if lines == 0 { (anchor, 0) } else { self.line_motion(buffer, if lines > 0 { anchor } else { pt }, lines)? };
            let next = (lines >= 0).then(|| self.shown_text(buffer).ok().and_then(|b| b.newline_after(p, zv).map(|nl| nl + 1))).flatten();
            (p, m, next)
        } else {
            let (mut at, mut moved) = (pt, 0i64);
            let mut next;
            loop {
                let step = (lines - moved).clamp(-MOTION_STEP, MOTION_STEP);
                let q = Query::Rows { from: at, n: step, anchor: (moved == 0).then_some(start), row_start: from_row || moved != 0 };
                let Some(Reply::Rows(r)) = self.query_motion(window, buffer, ZERO_VSCROLL, q)? else { return Ok(None) };
                (at, moved, next) = (r.pos, moved + r.moved, r.next);
                if moved == lines || r.moved != step || r.moved == 0 { break; }
                self.native_poll_text()?;
            }
            (at, moved, next)
        };
        if let Some(gx) = goal_x {
            let Some(Reply::PositionAt(byte)) = self.query_motion(window, buffer, ZERO_VSCROLL, Query::PositionAt { row_start: at, goal: Goal::Text(gx) })? else { return Ok(None) };
            at = byte;
        }
        Ok(Some((at, moved, next)))
    }

    fn shown_vertical_motion(&mut self, window: Value, buffer: Value, pt: usize, lines: i64, goal_x: Option<f32>, origin: Origin) -> Result<Option<(usize, i64, Option<usize>)>> {
        let (begv, start) = self.motion_bounds(window, buffer)?;
        if origin == Origin::Point {
            let line = self.visible_line_start(window, buffer, pt)?;
            let anchor = if line < start && start <= pt { start } else { line };
            let (fast_at, fast_moved) = if lines == 0 { (anchor, 0) } else { self.line_motion(buffer, if lines > 0 { anchor } else { pt }, lines)? };
            if self.rows_are_lines(window, buffer, fast_at.min(anchor)..fast_at.max(pt))? {
                let zv = self.shown_text(buffer)?.accessible().end.0;
                let next = (lines >= 0).then(|| self.shown_text(buffer).ok().and_then(|b| b.newline_after(fast_at, zv).map(|nl| nl + 1))).flatten();
                let at = match goal_x { Some(gx) => match self.shown_row_goal(window, buffer, fast_at, gx)? { Some(b) => b, None => return Ok(None) }, None => fast_at };
                return Ok(Some((at, fast_moved, next)));
            }
        }
        let (mut at, mut moved) = (pt, 0i64);
        let (mut goal, mut next);
        loop {
            let step = (lines - moved).clamp(-MOTION_STEP, MOTION_STEP);
            let Some(((reached, on_row), taken, next_row, more)) = self.shown_motion_step(window, buffer, at, step, goal_x, if moved == 0 { origin } else { Origin::Row }, begv, start)? else { return Ok(None) };
            (at, moved, goal, next) = (reached, moved + taken, on_row, next_row);
            if !more || taken == 0 || moved == lines { break; }
            self.native_poll_text()?;
        }
        if goal_x.is_some() { at = goal; }
        Ok(Some((at, moved, next)))
    }

    #[expect(clippy::too_many_arguments, reason = "internal step helper for ShownText motion fallback")]
    fn shown_motion_step(&mut self, window: Value, buffer: Value, pt: usize, lines: i64, goal_x: Option<f32>, origin: Origin, begv: usize, win_start: usize) -> Result<Option<MotionStep>> {
        let row_start = origin == Origin::Row;
        let zv = self.shown_text(buffer)?.accessible().end.0;
        let line = if row_start { pt } else { self.visible_line_start(window, buffer, pt)? };
        let anchor = if !row_start && line < win_start && win_start <= pt { win_start } else { line };
        let request = usize::try_from(lines.unsigned_abs()).unwrap_or(usize::MAX).saturating_add(usize::from(lines >= 0));
        // A single wrapped line often covers the entire request. Avoid
        // converting later lines unless the measured result needs them.
        let mut span = request;
        if lines > 0 && self.window_line_wrap(window, buffer)? != romacs_layout_input::LineWrap::Truncate {
            let columns = (self.window(window)?.width / self.window_state.column.max(1)) as usize;
            let end = self.shown_text(buffer)?.newline_after(pt, zv).unwrap_or(zv);
            if end - pt > columns.saturating_mul(request - 1) { span = 1; }
        }
        loop {
            let (from, to) = {
                let b = self.shown_text(buffer)?;
                if lines >= 0 {
                    let found = b.newlines_after(pt, zv, span);
                    (anchor, found.last.filter(|_| found.count == span).map_or(zv, |nl| nl + 1))
                } else {
                    let found = b.newlines_before(line, begv, span.saturating_add(1));
                    let from = if found.count <= span { begv } else { found.last.map_or(begv, |n| n + 1) };
                    (from, b.newline_after(pt, zv).map_or(zv, |nl| nl + 1))
                }
            };
            let from = if lines < 0 { self.visible_line_start(window, buffer, from)? } else { from };
            let to = self.visible_line_end(window, buffer, to, zv)?;
            let shown = self.shown_query_span(window, buffer, from..to, Some(pt))?;
            let anchor = (lines >= 0 && from > shown.range.start).then(|| shown.display_byte(from));
            let strings = if origin == Origin::Strings { shown.strings_at(pt) } else { None };
            let from_byte = strings.map_or(shown.point_byte, |at| at[usize::from(lines > 0)]);
            let q = Query::Rows { from: from_byte, n: lines, anchor, row_start };
            let Some(Reply::Rows(r)) = self.query_shown(window, buffer, &shown, ZERO_VSCROLL, q)? else { return Ok(None) };
            let hit_edge = if lines >= 0 { to >= zv } else { from <= begv };
            if hit_edge || (r.moved == lines && (lines < 0 || r.pos < shown.text.utf8.len())) {
                let empty = lines < 0 && from <= begv && r.pos == 0 && shown.buffer_byte(0) >= zv;
                // On the row reached: a string's rows share one buffer byte.
                let goal = match goal_x {
                    Some(gx) if !empty => match self.query_shown(window, buffer, &shown, ZERO_VSCROLL, Query::PositionAt { row_start: r.pos, goal: Goal::Text(gx) })? {
                        Some(Reply::PositionAt(byte)) => byte,
                        _ => return Ok(None),
                    },
                    _ => r.pos,
                };
                let b = self.shown_text(buffer)?;
                let first = if empty { (zv, zv) } else { (shown_row_start(&shown, b, from, r.pos), shown.buffer_byte(goal)) };
                let next_row = r.next.map(|o| if o < shown.text.utf8.len() { shown_row_start(&shown, b, from, o) } else { to });
                return Ok(Some((first, r.moved, next_row, !hit_edge && r.moved == lines)));
            }
            self.native_poll_text()?;
            span = request.max(span.saturating_mul(2));
        }
    }

    pub(crate) fn visible_line_end(&mut self, window: Value, buffer: Value, mut to: usize, zv: usize) -> Result<usize> {
        while to < zv && to > 0 && self.hides_at(window, buffer, to - 1)? {
            let run_end = self.hidden_run_end(window, buffer, to - 1, zv)?;
            to = self.shown_text(buffer)?.newline_after(run_end, zv).map_or(zv, |nl| nl + 1);
            self.native_poll_text()?;
        }
        Ok(to)
    }

    fn shown_row_goal(&mut self, window: Value, buffer: Value, from: usize, goal_x: f32) -> Result<Option<usize>> {
        let zv = self.shown_text(buffer)?.accessible().end.0;
        let to = self.shown_text(buffer)?.newline_after(from, zv).map_or(zv, |nl| nl + 1);
        let to = self.visible_line_end(window, buffer, to, zv)?;
        let shown = self.shown_query_span(window, buffer, from..to, None)?;
        let row_start = shown.display_byte(from);
        let Some(Reply::PositionAt(byte)) = self.query_shown(window, buffer, &shown, ZERO_VSCROLL, Query::PositionAt { row_start, goal: Goal::Text(goal_x) })? else { return Ok(None) };
        Ok(Some(shown.buffer_byte(byte)))
    }

    /// Explicit shown spans start at the line head for shaping. The
    /// window's marker can be further along, after display substitutions.
    pub(crate) fn query_start_byte(&self, window: Value, buffer: Value, shown: Option<&ShownText>, q: Query) -> Result<Option<usize>> {
        if !matches!(q, Query::XOf { .. } | Query::Visual { .. }) { return Ok(None); }
        let (_, start) = self.motion_bounds(window, buffer)?;
        Ok(match shown {
            None => Some(start),
            Some(s) if (s.range.start..=s.range.end).contains(&start) => Some(s.display_byte(start)),
            Some(_) => None,
        })
    }

    fn motion_bounds(&self, window: Value, buffer: Value) -> Result<(usize, usize)> {
        let start = self.window(window)?.start;
        let offset = if self.marker(start)?.buffer == buffer {
            // A unibyte buffer and its display mirror agree on characters, not bytes.
            self.marker_position_value(start)?.integer_value().and_then(CharOffset::from_position).unwrap_or_default()
        } else {
            CharOffset(0)
        };
        let b = self.shown_text(buffer)?;
        Ok((b.accessible().start.0, b.byte_of_char(offset)?.0))
    }

    /// RUN with WINDOW showing BUFFER (`wset_buffer`) for a question.
    pub(crate) fn showing<T>(&mut self, window: Value, buffer: Value, run: impl FnOnce(&mut Self) -> Result<T>) -> Result<T> {
        let own = self.window(window)?.buffer;
        if own == buffer { return run(self); }
        self.window_mut(window)?.buffer = buffer;
        let out = run(self);
        self.window_mut(window)?.buffer = own;
        out
    }

    pub(crate) fn with_window_buffer<T>(&mut self, window: Value, run: impl FnOnce(&mut Self, Value) -> Result<T>) -> Result<T> {
        let buffer = self.window(window)?.buffer;
        let saved = self.replace_buffer_cell(buffer);
        let out = run(self, buffer);
        self.set_buffer_cell(saved);
        out
    }

    /// Where ROWS rows of WINDOW's buffer from byte START end, or ZV.
    pub(crate) fn rows_end(&mut self, window: Value, start: usize, rows: usize) -> Result<Option<usize>> {
        if !self.ui.has_layout() { return Ok(None); }
        let n = i64::try_from(rows).unwrap_or(i64::MAX);
        self.with_window_buffer(window, |vm, buffer| Ok(vm.vertical_motion_in(window, buffer, start, n, None, Origin::Row)?.map(|(pos, _, _)| pos)))
    }

    /// `window-end` with UPDATE over paint's rows: first byte at or below BODY pixels, or ZV.
    pub(crate) fn rows_window_end(&mut self, window: Value, top: usize, body: u32) -> Result<Option<usize>> {
        Ok(self.window_rows_down(window, top, body)?.map(|(end, _)| end))
    }

    /// The rows of WINDOW's buffer from TOP down through BODY pixels, as
    /// painted, and the byte they end at.
    pub(crate) fn window_rows_down(&mut self, window: Value, top: usize, body: u32) -> Result<Option<(usize, SpanRows)>> {
        if !self.ui.has_layout() { return Ok(None); }
        self.with_window_buffer(window, |vm, buffer| {
            let zv = vm.shown_text(buffer)?.accessible().end.0;
            let limit = px::of(body);
            let opts = QueryOpts { body_height: Some(limit), ..ZERO_VSCROLL };
            if vm.is_plain_for_query(window, buffer)? {
                let q = Query::RowsBetween { row_start: true, from: top, to: zv, y_limit: Some(limit) };
                if let Some(Reply::RowsBetween(s)) = vm.query_plain(window, buffer, opts, q)? { return Ok(Some((s.end, s))); }
            }
            let from = vm.visible_line_start(window, buffer, top)?;
            let mut lines = vm.rows_held(window, body)?.saturating_add(1);
            loop {
                let to = vm.visible_lines_end(window, buffer, top..zv, lines)?;
                let shown = vm.window_text_down(window, from..to, None, top, lines)?;
                let to = shown.range.end;
                let q = Query::RowsBetween { row_start: true, from: shown.display_byte(top), to: shown.text.utf8.len(), y_limit: Some(limit) };
                let Some(Reply::RowsBetween(span)) = vm.query_shown(window, buffer, &shown, opts, q)? else { return Ok(None) };
                if to >= zv || span.reach(&shown.text.utf8, limit) {
                    // Hidden text at the end is in the window where the row
                    // it is on is: the last one, or an empty one after it.
                    let last = shown.text.utf8.len();
                    let ends = to >= zv && span.end >= last && (span.height < limit || !shown.text.utf8.ends_with('\n')
                        || span.rows.last().is_some_and(|row| row.start >= last));
                    return Ok(Some((if ends { zv } else { shown_row_start(&shown, vm.shown_text(buffer)?, top, span.end) }, span)));
                }
                vm.native_poll_text()?;
                lines = lines.saturating_mul(2);
            }
        })
    }

    /// Where the first LINES lines of SPAN end, the last of them where the
    /// line it shows on does; SPAN's end when it has fewer.
    pub(crate) fn visible_lines_end(&mut self, window: Value, buffer: Value, span: std::ops::Range<usize>, lines: usize) -> Result<usize> {
        let found = self.shown_text(buffer)?.newlines_after(span.start, span.end, lines);
        let Some(newline) = found.last.filter(|_| found.count == lines) else { return Ok(span.end) };
        self.visible_line_end(window, buffer, newline + 1, span.end)
    }

    pub(crate) fn rows_held(&mut self, window: Value, body: u32) -> Result<usize> {
        let faces = self.window_faces(window)?;
        Ok(usize::try_from(body / self.row_floor_of(&faces).max(1)).unwrap_or(usize::MAX))
    }

    /// Pure `Query::Rows`: window start `n` screen rows below (`n > 0`) or
    /// above (`n < 0`) byte `from`. None without a layout host.
    pub(crate) fn window_start_for_rows(&mut self, window: Value, from: usize, n: i64) -> Result<Option<usize>> {
        if !self.ui.has_layout() { return Ok(None); }
        self.with_window_buffer(window, |vm, buffer| {
            if vm.is_plain_for_query(window, buffer)?
                && let Some(Reply::Rows(row)) = vm.query_plain(window, buffer, ZERO_VSCROLL, Query::Rows { from, n, anchor: None, row_start: false })? { return Ok(Some(row.pos)); }
            Ok(vm.shown_vertical_motion(window, buffer, from, n, None, Origin::Point)?.map(|(b, _, _)| b))
        })
    }
    /// Pure `centre`: window start putting `pos` on visual `row` (or middle
    /// when `None`), respecting `margin` px. None when keeping start or unhosted.
    pub(crate) fn window_centre(&mut self, window: Value, pos: usize, row: Option<i64>, body: u32, margin: f32) -> Result<Option<usize>> {
        if !self.ui.has_layout() { return Ok(None); }
        self.with_window_buffer(window, |vm, buffer| {
            let opts = QueryOpts { body_height: Some(px::of(body)), ..ZERO_VSCROLL };
            if vm.is_plain_for_query(window, buffer)?
                && let Some(Reply::Centre(start)) = vm.query_plain(window, buffer, opts, Query::Centre { pos, row, margin })? { return Ok(start); }
            vm.shown_centre(window, buffer, pos, row, body, margin)
        })
    }

    /// Pure `just_visible` (point visibility rule) for `window` with text area
    /// `body` px tall. None without a layout host.
    #[expect(clippy::too_many_arguments, reason = "forwards Query::JustVisible fields")]
    pub(crate) fn window_just_visible(
        &mut self, window: Value, start: usize, pos: usize, body: u32,
        margin: f32, force_start: bool, never_centre: bool,
    ) -> Result<Option<Visibility>> {
        if !self.ui.has_layout() { return Ok(None); }
        self.with_window_buffer(window, |vm, buffer| {
            let vscroll = vm.window(window)?.vscroll_px;
            let opts = QueryOpts { body_height: Some(px::of(body)), vscroll_px: Some(vscroll), point_byte: Some(pos), width: None };
            let q = Query::JustVisible { start, pos, margin, force_start, never_centre };
            if let Some(Reply::JustVisible(v)) = vm.query_redisplay(window, buffer, opts, q)? {
                return Ok(Some(v));
            }
            vm.shown_just_visible(window, buffer, start, pos, body, vscroll, margin, force_start, never_centre)
        })
    }

    pub(crate) fn shown_span_around(
        &mut self, window: Value, buffer: Value, anchor: usize, pos: usize, up_need: usize, below: Below,
    ) -> Result<(usize, usize, ShownText)> {
        let (begv, zv) = { let r = self.shown_text(buffer)?.accessible(); (r.start.0, r.end.0) };
        let down_need = match below { Below::Screen(n) | Below::Rows(n) => n };
        let (mut up, mut down) = (up_need, down_need);
        loop {
            let (from, to) = {
                let b = self.shown_text(buffer)?;
                let from = if up == 0 {
                    anchor
                } else {
                    let line = crate::window::line_start(b, begv, anchor);
                    let f = b.newlines_before(line, begv, up.saturating_add(1));
                    if f.count <= up { begv } else { f.last.map_or(begv, |n| n + 1) }
                };
                let to = if down == 0 { b.newline_after(anchor, zv).map_or(zv, |nl| nl + 1) } else {
                    let f = b.newlines_after(anchor, zv, down);
                    f.last.filter(|_| f.count == down).map_or(zv, |nl| nl + 1)
                };
                (from, to)
            };
            // The window can start mid-row after an edit. Layout scans
            // from the anchor but recentres from the real line head.
            let from = self.visible_line_start(window, buffer, from)?;
            let to = self.visible_line_end(window, buffer, to, zv)?;
            let shown = match below {
                Below::Screen(n) if n > 0 => self.window_text_down(window, from..to, Some(pos), anchor, n)?,
                _ => self.window_text_kept(window, 0, Some(from..to), true, Some(pos))?,
            };
            let anchor_off = shown.display_byte(anchor);
            let up_vis = shown.text.utf8[..anchor_off].bytes().filter(|&b| b == b'\n').count();
            let down_vis = shown.text.utf8[anchor_off..].bytes().filter(|&b| b == b'\n').count();
            let need_up = from > begv && up_need > 0 && up_vis < up_need;
            let need_down = shown.range.end == to && to < zv && down_need > 0 && down_vis < down_need;
            if !need_up && !need_down { return Ok((from, shown.range.end, shown)); }
            if need_up { up = up.saturating_mul(2); }
            if need_down { down = down.saturating_mul(2); }
            self.native_poll_text()?;
        }
    }

    fn shown_centre(&mut self, window: Value, buffer: Value, pos: usize, row: Option<i64>, body: u32, margin: f32) -> Result<Option<usize>> {
        let up_need = match row { Some(k) if k >= 0 => usize::try_from(k).unwrap_or(0) + 2, _ => self.rows_held(window, body)? + 2 };
        let down_need = match row { Some(k) if k < 0 => usize::try_from(k.saturating_neg()).unwrap_or(0) + 2, _ => 0 };
        let (from, _, shown) = self.shown_span_around(window, buffer, pos, pos, up_need, Below::Rows(down_need))?;
        let opts = QueryOpts { body_height: Some(px::of(body)), ..ZERO_VSCROLL };
        let Some(Reply::Centre(opt)) = self.query_shown(window, buffer, &shown, opts, Query::Centre { pos: shown.point_byte, row, margin })? else { return Ok(None) };
        let b = self.shown_text(buffer)?;
        Ok(opt.map(|off| shown_row_start(&shown, b, from, off)))
    }

    #[expect(clippy::too_many_arguments, reason = "ShownText fallback for window_just_visible")]
    fn shown_just_visible(
        &mut self, window: Value, buffer: Value, start: usize, pos: usize,
        body: u32, vscroll: u32, margin: f32, force_start: bool, never_centre: bool,
    ) -> Result<Option<Visibility>> {
        let (begv, zv) = { let r = self.shown_text(buffer)?.accessible(); (r.start.0, r.end.0) };
        let body_rows = self.rows_held(window, body)?.saturating_add(2);
        let screen_rows = self.rows_held(window, body.saturating_add(vscroll))?.saturating_add(2);
        let margin_rows = if margin > 0.0 { self.rows_held(window, px::extent(margin.ceil()))?.saturating_add(2) } else { 0 };
        if !force_start && pos < start {
            return self.shown_just_visible_up(window, buffer, start, pos, body, body_rows, margin, margin_rows, never_centre);
        }
        let base_opts = QueryOpts { body_height: Some(px::of(body)), vscroll_px: Some(0), point_byte: None, width: None };
        let up_need = if margin > 0.0 && start > begv { margin_rows } else { 0 };
        let (from, to, shown) = self.shown_span_around(window, buffer, start, pos, up_need, Below::Screen(screen_rows))?;
        let start_off = shown.display_byte(start);
        let in_span = pos >= shown.range.start && (pos < shown.range.end || to >= zv);
        let q_pos = if in_span { shown.point_byte } else { shown.text.utf8.len() };
        let opts = QueryOpts { vscroll_px: Some(vscroll), point_byte: in_span.then_some(shown.point_byte), ..base_opts };
        let q = Query::JustVisible { start: start_off, pos: q_pos, margin, force_start, never_centre };
        let Some(Reply::JustVisible(vis)) = self.query_shown(window, buffer, &shown, opts, q)? else { return Ok(None) };
        if force_start && vis.start == start_off {
            let pt = if vis.point == q_pos && in_span { pos } else { shown_row_start(&shown, self.shown_text(buffer)?, from, vis.point) };
            return Ok(Some(Visibility { start, point: pt, vscroll: None }));
        }
        if in_span {
            let start = if vis.vscroll.is_some() { shown_row_start(&shown, self.shown_text(buffer)?, from, vis.start) } else { start };
            return Ok(Some(Visibility { start, point: pos, vscroll: vis.vscroll }));
        }
        let (from2, to2, shown2) = if never_centre { self.shown_span_around(window, buffer, pos, pos, body_rows, Below::Rows(0))? }
            else { self.shown_span_around(window, buffer, start, pos, 0, Below::Screen(screen_rows.saturating_add(body_rows)))? };
        if !never_centre && !(pos >= shown2.range.start && (pos < shown2.range.end || to2 >= zv)) {
            let new_start = self.shown_centre(window, buffer, pos, None, body, 0.0)?.unwrap_or(pos);
            return Ok(Some(Visibility { start: new_start, point: pos, vscroll: Some(0) }));
        }
        // The pixels hidden are above the window's start, not above `from2`.
        let opts2 = QueryOpts { vscroll_px: Some(if never_centre { 0 } else { vscroll }), point_byte: Some(shown2.point_byte), ..base_opts };
        let q2 = Query::JustVisible { start: if never_centre { 0 } else { shown2.start_byte() }, pos: shown2.point_byte, margin, force_start: false, never_centre };
        let Some(Reply::JustVisible(v2)) = self.query_shown(window, buffer, &shown2, opts2, q2)? else { return Ok(None) };
        Ok(Some(Visibility { start: shown_row_start(&shown2, self.shown_text(buffer)?, from2, v2.start), point: pos, vscroll: v2.vscroll.or(Some(0)) }))
    }

    #[expect(clippy::too_many_arguments, reason = "ShownText upward-jump helper for shown_just_visible")]
    fn shown_just_visible_up(
        &mut self, window: Value, buffer: Value, start: usize, pos: usize,
        body: u32, body_rows: usize, margin: f32, margin_rows: usize, never_centre: bool,
    ) -> Result<Option<Visibility>> {
        let zv = self.shown_text(buffer)?.accessible().end.0;
        let (up, down) = if never_centre { (margin_rows, 0) } else { (body_rows, body_rows) };
        let (from, to, shown) = self.shown_span_around(window, buffer, pos, pos, up, Below::Screen(down))?;
        let opts = QueryOpts { body_height: Some(px::of(body)), vscroll_px: Some(0), point_byte: Some(shown.point_byte), width: None };
        let start_off = shown.display_byte(start);
        let q = if !never_centre && start > to && to < zv { Query::Centre { pos: shown.point_byte, row: None, margin: 0.0 } }
            else if never_centre || start_off <= shown.point_byte { Query::Centre { pos: shown.point_byte, row: Some(0), margin } }
            else { Query::JustVisible { start: start_off, pos: shown.point_byte, margin, force_start: false, never_centre: false } };
        let off = match self.query_shown(window, buffer, &shown, opts, q)? {
            Some(Reply::Centre(Some(o))) => o,
            Some(Reply::JustVisible(v)) => v.start,
            _ => return Ok(None),
        };
        Ok(Some(Visibility { start: shown_row_start(&shown, self.shown_text(buffer)?, from, off), point: pos, vscroll: Some(0) }))
    }

    /// Motion by LINES buffer lines from byte PT of BUFFER's accessible text.
    pub(crate) fn line_motion(&self, buffer: Value, pt: usize, lines: i64) -> Result<(usize, i64)> {
        // Only the newlines it crosses are read, never a count to ZV.
        let b = self.shown_text(buffer)?;
        let (begv, zv) = (b.accessible().start.0, b.accessible().end.0);
        let pt = pt.clamp(begv, zv);
        if lines > 0 {
            let wanted = crate::text::newline_count(lines);
            let found = b.newlines_after(pt, zv, wanted);
            return Ok(found.last.filter(|_| found.count == wanted).map_or((zv, found.lines()), |nl| (nl + 1, lines)));
        }
        let wanted = crate::text::newline_count(lines).saturating_add(1);
        let found = b.newlines_before(pt, begv, wanted);
        Ok(found.last.filter(|_| found.count == wanted).map_or((begv, -found.lines()), |nl| (nl + 1, lines)))
    }

    /// LINES buffer lines from byte PT of BUFFER as `line-move' counts
    /// them: with HIDE, a newline WINDOW hides ends no line
    /// (`line-move-ignore-invisible'). Where it stopped, a line start
    /// unless it ran out of lines going down, and the lines moved.
    pub(crate) fn visible_line_motion(&mut self, window: Value, buffer: Value, pt: usize, lines: i64, hide: bool) -> Result<(usize, i64)> {
        let (at, moved) = self.line_motion(buffer, pt, lines)?;
        let invisible = self.known_symbol(Known::Invisible);
        if !hide || self.char_property_absent(buffer, invisible, pt.min(at).saturating_sub(1)..pt.max(at)) { return Ok((at, moved)); }
        let (begv, zv) = { let r = self.shown_text(buffer)?.accessible(); (r.start.0, r.end.0) };
        let (mut at, mut moved) = (pt, 0);
        while moved != lines {
            if lines > 0 {
                let Some(next) = self.next_visible_line(window, buffer, at, zv)? else { at = zv; break };
                (at, moved) = (next, moved + 1);
            } else {
                at = self.visible_line_start(window, buffer, at)?;
                if at <= begv { break; }
                (at, moved) = (self.visible_line_start(window, buffer, at - 1)?, moved - 1);
            }
            self.native_poll_text()?;
        }
        Ok((at, moved))
    }

    /// The start of the line after the first newline past AT that WINDOW
    /// shows; none when every newline to ZV is hidden.
    fn next_visible_line(&mut self, window: Value, buffer: Value, mut at: usize, zv: usize) -> Result<Option<usize>> {
        while let Some(newline) = self.shown_text(buffer)?.newline_after(at, zv) {
            if !self.hides_at(window, buffer, newline)? { return Ok(Some(newline + 1)); }
            at = self.hidden_run_end(window, buffer, newline, zv)?;
            self.native_poll_text()?;
        }
        Ok(None)
    }

    pub(crate) fn visible_line_start(&mut self, window: Value, buffer: Value, at: usize) -> Result<usize> {
        let line_start = |vm: &Self, at: usize| -> Result<(usize, usize)> {
            let b = vm.shown_text(buffer)?;
            let begv = b.accessible().start.0;
            Ok((begv, crate::window::line_start(b, begv, at)))
        };
        let (begv, mut start) = line_start(self, at)?;
        while start > begv && self.hides_at(window, buffer, start - 1)? {
            let run = self.hidden_run_start(window, buffer, start - 1, begv)?;
            start = line_start(self, run)?.1;
            self.native_poll_text()?;
        }
        Ok(start)
    }

    /// Whether WINDOW hides the character at AT of BUFFER.
    pub(crate) fn hides_at(&mut self, window: Value, buffer: Value, at: usize) -> Result<bool> {
        let invisible = self.known_symbol(Known::Invisible);
        if self.char_property_absent(buffer, invisible, at..at + 1) { return Ok(false); }
        let property = self.char_property_at_byte(buffer, at, invisible, Some(window))?.0;
        Ok(crate::prim::Leaf::new(self).invisible_kind(property).map_err(crate::watchers::fault_text)? != 0)
    }

    pub(crate) fn hidden_run_start(&mut self, window: Value, buffer: Value, at: usize, begv: usize) -> Result<usize> {
        let saved = self.replace_buffer_cell(buffer);
        let out = self.hidden_run_start_in(window, buffer, at, begv);
        self.set_buffer_cell(saved);
        out
    }

    fn hidden_run_start_in(&mut self, window: Value, buffer: Value, at: usize, begv: usize) -> Result<usize> {
        let invisible = self.known_symbol(Known::Invisible);
        let initial = self.char_property_at_byte(buffer, at, invisible, Some(window))?.0;
        let (start, floor) = match self.object_if(buffer) {
            Some(crate::data::Object::Buffer(_)) => (ByteOffset(self.shown_text(buffer)?.char_end_at(at)), ByteOffset(begv)),
            Some(crate::data::Object::ByteBuffer(_)) => {
                let shown = self.shown_text(buffer)?;
                (ByteOffset(shown.char_of_byte(ByteOffset(shown.char_end_at(at)))?.0), ByteOffset(shown.char_of_byte(ByteOffset(begv))?.0))
            }
            _ => return Err("buffer required".into()),
        };
        let found = self.previous_value_change_with(
            (buffer, invisible, initial),
            (start, floor),
            Some(window),
            Self::native_poll_text,
            std::convert::identity,
        )?;
        let Some(byte) = found else { return Ok(begv) };
        match self.object_if(buffer) {
            Some(crate::data::Object::Buffer(_)) => Ok(byte.0),
            Some(crate::data::Object::ByteBuffer(_)) => Ok(self.shown_text(buffer)?.byte_of_char(CharOffset(byte.0))?.0),
            _ => Err("buffer required".into()),
        }
    }

    pub(crate) fn hidden_run_end(&mut self, window: Value, buffer: Value, at: usize, zv: usize) -> Result<usize> {
        let saved = self.replace_buffer_cell(buffer);
        let out = self.hidden_run_end_in(window, buffer, at, zv);
        self.set_buffer_cell(saved);
        out
    }

    fn hidden_run_end_in(&mut self, window: Value, buffer: Value, at: usize, zv: usize) -> Result<usize> {
        let invisible = self.known_symbol(Known::Invisible);
        let initial = self.char_property_at_byte(buffer, at, invisible, Some(window))?.0;
        let (start, stop) = match self.object_if(buffer) {
            Some(crate::data::Object::Buffer(_)) => (ByteOffset(at), ByteOffset(zv)),
            Some(crate::data::Object::ByteBuffer(_)) => {
                let shown = self.shown_text(buffer)?;
                (ByteOffset(shown.char_of_byte(ByteOffset(at))?.0), ByteOffset(shown.char_of_byte(ByteOffset(zv))?.0))
            }
            _ => return Err("buffer required".into()),
        };
        let found = self.next_value_change_with(
            (buffer, invisible, initial),
            (start, stop),
            Some(window),
            Self::native_poll_text,
            std::convert::identity,
        )?;
        let Some(byte) = found else { return Ok(zv) };
        match self.object_if(buffer) {
            Some(crate::data::Object::Buffer(_)) => Ok(byte.0),
            Some(crate::data::Object::ByteBuffer(_)) => Ok(self.shown_text(buffer)?.byte_of_char(CharOffset(byte.0))?.0),
            _ => Err("buffer required".into()),
        }
    }

    fn rows_are_lines(&mut self, window: Value, buffer: Value, at: std::ops::Range<usize>) -> Result<bool> {
        if self.window_line_wrap(window, buffer)? != LineWrap::Truncate || self.window(window)?.display_table != Value::NIL { return Ok(false); }
        for k in [Known::SelectiveDisplay, Known::BufferDisplayTable, Known::StandardDisplayTable] {
            if !matches!(self.buffer_known(buffer, k)?, Value::NIL | Value::UNBOUND) { return Ok(false); }
        }
        let around = {
            let b = self.shown_text(buffer)?;
            let r = b.accessible();
            let high = b.char_end_at(at.end);
            b.char_start_before(at.start).max(r.start.0)..high.min(r.end.0)
        };
        let keys: Vec<Value> = [Known::Display, Known::Invisible, Known::BeforeString, Known::AfterString].into_iter().map(|k| self.known_symbol(k)).collect();
        Ok(keys.into_iter().all(|key| self.char_property_absent(buffer, key, around.clone())))
    }

    /// GNU's line-pixel-height: height of the row holding point in WINDOW.
    #[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "a row is whole pixels tall")]
    pub(crate) fn rows_line_height(&mut self, window: Value) -> Result<Option<u32>> {
        let reply = self.query_point_row(window, |from, start| Query::Rows { from, n: 0, anchor: Some(start), row_start: false })?;
        Ok(match reply { Some(Reply::Rows(r)) => Some(r.height.round() as u32), _ => None })
    }

    pub(crate) fn visual_row_end(&mut self, window: Value, exclusive: bool) -> Result<Option<usize>> {
        let reply = self.query_point_row(window, |from, anchor| Query::RowEnd { from, anchor, exclusive })?;
        Ok(match reply { Some(Reply::PositionAt(at)) => Some(at), _ => None })
    }

    /// Ask about the painted caret's row in WINDOW, mapping a returned
    /// position back through display substitutions before releasing the view.
    fn query_point_row(&mut self, window: Value, query: impl Fn(usize, usize) -> Query) -> Result<Option<Reply>> {
        if !self.ui.has_layout() { return Ok(None); }
        self.with_window_buffer(window, |vm, buffer| {
            let Ok(pt) = vm.shown_text(buffer).map(|b| b.point.0) else { return Ok(None) };
            let pt = vm.caret_byte(window, buffer, pt)?;
            let start = vm.motion_bounds(window, buffer)?.1;
            if vm.is_plain_for_query(window, buffer)? && let Some(reply) = vm.query_plain(window, buffer, ZERO_VSCROLL, query(pt, start))? {
                return Ok(Some(reply));
            }
            let line = vm.visible_line_start(window, buffer, pt)?;
            let from = if line < start && start <= pt { start } else { line };
            let zv = vm.shown_text(buffer)?.accessible().end.0;
            let to = vm.shown_text(buffer)?.newline_after(pt, zv).map_or(zv, |nl| nl + 1);
            let to = vm.visible_line_end(window, buffer, to, zv)?;
            let shown = vm.shown_query_span(window, buffer, from..to, Some(pt))?;
            let q = query(shown.point_byte, shown.display_byte(from));
            let reply = vm.query_shown(window, buffer, &shown, ZERO_VSCROLL, q)?;
            Ok(match reply {
                Some(Reply::PositionAt(at)) if at == shown.text.utf8.len() => Some(Reply::PositionAt(shown.range.end)),
                Some(Reply::PositionAt(at)) => Some(Reply::PositionAt(shown.buffer_byte(at))),
                other => other,
            })
        })
    }
}

/// Map display byte AT in SHOWN back to its buffer row start.
pub(crate) fn shown_row_start(shown: &ShownText, b: &crate::text::Text, from: usize, at: usize) -> usize {
    let bytes = shown.text.utf8.as_bytes();
    // A string's newline can stand at one of the buffer's.
    let own = |newline: usize| !shown.has_segments() || at.checked_sub(1).is_some_and(|i| !shown.of_string(i)) && b.newline_at(newline);
    match at.checked_sub(1).filter(|&i| bytes.get(i) == Some(&b'\n')).map(|i| shown.buffer_byte(i)) {
        Some(newline) if own(newline) => newline + 1,
        None if at == 0 => from,
        _ => shown.buffer_byte(at),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn visual_row_end_without_layout_uses_the_logical_line() {
        let mut vm = Vm::new();
        vm.eval_source(r#"(setq truncate-lines nil) (insert "אب\nnext") (goto-char 1)"#).unwrap();
        assert_eq!(vm.eval_source("(romacs--move-to-visual-row-end)").unwrap().as_integer().unwrap(), 3);
        assert_eq!(vm.eval_source("(romacs--move-to-visual-row-end t)").unwrap().as_integer().unwrap(), 3);
    }

    #[test]
    fn visible_line_end_skips_hidden_runs_and_respects_specs_and_narrowing() {
        let mut vm = Vm::new();
        vm.eval_source(r#"(progn
            (setq buffer-invisibility-spec '(a (b . t)))
            (insert "head\n")
            (let ((p1 (1- (point))))
              (dotimes (_ 200) (insert "a-line\n"))
              (put-text-property p1 (point) 'invisible 'a))
            (let ((p2 (point)))
              (dotimes (_ 200) (insert "b-line\n"))
              (put-text-property p2 (point) 'invisible 'b))
            (let ((p3 (point)))
              (insert "vis-1\nvis-2\n")
              (put-text-property p3 (point) 'invisible 'c)))"#).unwrap();
        let (win, buf) = (vm.selected_window_value().unwrap(), vm.buffer_cell());
        let (to, zv) = {
            let b = vm.shown_text(buf).unwrap();
            let zv = b.accessible().end.0;
            (b.newline_after(0, zv).unwrap() + 1, zv)
        };
        let end = vm.visible_line_end(win, buf, to, zv).unwrap();
        let vis1_end = zv - "vis-2\n".len();
        assert_eq!(end, vis1_end, "visible_line_end must jump past both hidden specs to end of vis-1");
        // Narrow inside the hidden region: must stop at narrowed zv.
        vm.eval_source("(narrow-to-region 1 100)").unwrap();
        let zv_narrow = vm.shown_text(buf).unwrap().accessible().end.0;
        assert_eq!(vm.visible_line_end(win, buf, to, zv_narrow).unwrap(), zv_narrow);
    }

    #[test]
    fn visible_line_end_respects_window_scoped_invisible_overlays() {
        let mut vm = Vm::new();
        vm.eval_source(r#"(let ((buf (get-buffer-create " *motion-win-ov*"))
                                (other (minibuffer-window)))
            (set-window-buffer (selected-window) buf)
            (set-buffer buf)
            (insert "line-0\n")
            (let ((p1 (1- (point))))
              (dotimes (_ 20) (insert "part1\n"))
              (let ((mid (point)))
                (dotimes (_ 20) (insert "part2\n"))
                (let ((ov-other (make-overlay p1 (point)))
                      (ov-mine (make-overlay p1 mid)))
                  (overlay-put ov-other 'invisible t)
                  (overlay-put ov-other 'window other)
                  (overlay-put ov-mine 'invisible t)
                  (overlay-put ov-mine 'window (selected-window))))))"#).unwrap();
        let (win, buf) = (vm.selected_window_value().unwrap(), vm.buffer_cell());
        let (to, zv) = {
            let b = vm.shown_text(buf).unwrap();
            let zv = b.accessible().end.0;
            (b.newline_after(0, zv).unwrap() + 1, zv)
        };
        let end = vm.visible_line_end(win, buf, to, zv).unwrap();
        // Ends right after the first visible line in part2 (part2\n), NOT at zv.
        let expected = "line-0\n".len() + 20 * "part1\n".len() + "part2\n".len();
        assert_eq!(end, expected);
    }

    #[test]
    fn visible_line_start_respects_window_scoped_invisible_overlays() {
        let mut vm = Vm::new();
        vm.eval_source(r#"(let ((buf (get-buffer-create " *motion-win-ov-start*"))
                                (other (minibuffer-window)))
            (set-window-buffer (selected-window) buf)
            (set-buffer buf)
            (insert "line-0\n")
            (let ((p1 (1- (point))))
              (dotimes (_ 10) (insert "part1\n"))
              (let ((mid (1- (point))))
                (dotimes (_ 10) (insert "part2\n"))
                (let ((end (point))
                      (ov-other (make-overlay p1 (point)))
                      (ov-mine (make-overlay mid (point))))
                  (overlay-put ov-other 'invisible t)
                  (overlay-put ov-other 'window other)
                  (overlay-put ov-mine 'invisible t)
                  (overlay-put ov-mine 'window (selected-window))
                  (insert "tail\n")))))"#).unwrap();
        let (win, buf) = (vm.selected_window_value().unwrap(), vm.buffer_cell());
        let tail_start = "line-0\n".len() + 10 * "part1\n".len() + 10 * "part2\n".len();
        let start = vm.visible_line_start(win, buf, tail_start).unwrap();
        // Only part2's newlines (starting at the last part1 newline) are hidden in `win`,
        // so visible_line_start stops at the start of the last line of part1, NOT at 0.
        let expected = "line-0\n".len() + 9 * "part1\n".len();
        assert_eq!(start, expected);
    }
}
