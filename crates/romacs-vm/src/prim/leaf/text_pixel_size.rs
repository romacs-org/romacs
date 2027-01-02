//! The pixel questions Lisp asks of a window's display
//! (window-text-pixel-size, buffer-text-pixel-size, vertical-motion,
//! line-pixel-height, pos-visible-in-window-p, posn-at-point and
//! posn-at-x-y), answered by paint's layout of the rows they touch
//! (`Vm::lay_out_asking`; ledger/divergences VM2-WTPS1, VM2-VMOTION1): in
//! the GUI's fonts, in a batch session's character cells. With no layout
//! host, a window moves and measures by its buffer's lines.
mod position;

use super::{Fault, Leaf, Value, Vm};
use super::display_elements::{Source, View, unsupported};
use crate::data::Object;
use crate::coordinates::{ByteOffset, CharOffset, text_count};
use romacs_display_protocol::px;
use crate::layout_view::QueryOpts;
use crate::window::TextArea;
use romacs_layout_input::{Query, Reply};

const INT_MAX: i64 = i32::MAX as i64;

/// The arguments `window_text_pixel_size` takes after WINDOW.
pub(crate) struct TextSizeArgs { pub from: Value, pub to: Value, pub x_limit: Value, pub y_limit: Value, pub mode_lines: Value, pub ignore_line_at_end: Value }

impl Leaf<'_> {
    /// `Fwindow_text_pixel_size` (xdisp.c:12078): measure with WINDOW's
    /// buffer current.
    pub(crate) fn window_text_pixel_size(&mut self, window: Value, args: &TextSizeArgs) -> super::super::Out {
        let area = self.windows().text_area(window, "window-text-pixel-size")?;
        let buffer = area.buffer;
        self.with_buffer(buffer, |leaf| leaf.text_pixel_size(&area, buffer, args))
    }

    /// `Fbuffer_text_pixel_size` (xdisp.c:12158): BUFFER-OR-NAME's text as
    /// WINDOW would show it, without the mode lines.
    pub(crate) fn buffer_text_pixel_size(&mut self, buffer_or_name: Value, window: Value, x_limit: Value, y_limit: Value, from: Value, to: Value) -> super::super::Out {
        let caller = "buffer-text-pixel-size";
        let mut area = self.windows().text_area(window, caller)?;
        let buffer = if buffer_or_name == Value::NIL { self.current_buffer()? } else { self.live_buffer_named(buffer_or_name)? };
        // With no limit, the text is as wide as WINDOW would give BUFFER's.
        if x_limit == Value::NIL && buffer != area.buffer {
            let window = area.window;
            area = self.vm.showing(window, buffer, |vm| Ok(crate::window::Windows::new(vm).text_area(window, caller))).map_err(Fault::Error)??;
        }
        let args = TextSizeArgs { from, to, x_limit, y_limit, mode_lines: Value::NIL, ignore_line_at_end: Value::NIL };
        self.with_buffer(buffer, |leaf| leaf.text_pixel_size(&area, buffer, &args))
    }

    /// BUFFER's text from FROM to TO measured by its lines, each line a
    /// row and each character a column of AREA's frame, no wider than its
    /// text area: what any layout shows at the least.
    fn line_text_size(&mut self, area: &TextArea, buffer: Value, args: &TextSizeArgs) -> super::super::Out {
        let (begv, zv) = self.text_bounds(buffer)?;
        let start = self.measure_from(args.from, begv, zv)?.0;
        let end = self.measure_to(args.to, start, zv)?;
        let (widest, lines) = self.line_dimensions(buffer, start, end)?;
        let (max_x, max_y) = limits(args);
        let x = widest.saturating_mul(area.column).min(area.body_width).min(max_x.unwrap_or(INT_MAX));
        let y = lines.saturating_mul(area.line).min(max_y) + self.mode_line_heights(area, args.mode_lines);
        let (x, y) = (Value::integer(x).map_err(Fault::Error)?, Value::integer(y).map_err(Fault::Error)?);
        Ok(self.cons(x, y))
    }

    fn text_bounds(&self, buffer: Value) -> std::result::Result<(i64, i64), Fault> {
        self.vm.text(buffer).map_err(|_| Fault::Wrong("bufferp", buffer))?.bounds().map_err(Fault::Error)
    }

    /// Widest line and line count between accessible positions A and B in
    /// either order. A unibyte buffer's bytes are each one character.
    fn line_dimensions(&mut self, buffer: Value, a: i64, b: i64) -> std::result::Result<(i64, i64), Fault> {
        use crate::text_access::TextRef;
        const CHUNK_CHARS: usize = 16 * 1024;
        let mut from = CharOffset::from_position(a.min(b)).unwrap_or_default();
        let end = CharOffset::from_position(a.max(b)).unwrap_or_default();
        let (mut widest, mut current, mut lines) = (0, 0, 1);
        // A chunk's first piece continues the previous chunk's last line.
        let mut piece = |(index, len): (usize, usize)| {
            if index != 0 { lines += 1; current = 0; }
            current += len;
            widest = widest.max(current);
        };
        while from < end {
            let to = CharOffset(from.0.saturating_add(CHUNK_CHARS)).min(end);
            let text = self.vm.text(buffer).map_err(|_| Fault::Wrong("bufferp", buffer))?;
            match text {
                TextRef::Multibyte(buf) => {
                    let byte = |pos| buf.byte_of_char(pos).map_err(Fault::Error);
                    let chunk = buf.slice(byte(from)?..byte(to)?).map_err(Fault::Error)?;
                    chunk.split('\n').map(|s| s.chars().count()).enumerate().for_each(&mut piece);
                }
                TextRef::Unibyte(buf) => {
                    let chunk = buf.slice_bytes(from.0..to.0).map_err(Fault::Error)?;
                    chunk.split(|&b| b == b'\n').map(<[u8]>::len).enumerate().for_each(&mut piece);
                }
            }
            from = to;
            if from < end { self.native_poll()?; }
        }
        Ok((text_count(widest), text_count(lines)))
    }

    fn with_buffer<T>(&mut self, buffer: Value, body: impl FnOnce(&mut Self) -> std::result::Result<T, Fault>) -> std::result::Result<T, Fault> {
        let slot = self.vm.known_captured(crate::known::Known::CurrentBuffer);
        let saved = self.vm.var(slot);
        self.vm.set_var(slot, buffer);
        let outcome = body(self);
        self.vm.set_var(slot, saved);
        outcome
    }
    /// `Fget_buffer`, which must find a live buffer.
    fn live_buffer_named(&mut self, v: Value) -> std::result::Result<Value, Fault> {
        if matches!(self.vm.object_if(v), Some(Object::Buffer(_) | Object::ByteBuffer(_))) {
            self.vm.require_live_buffer(v).map_err(Fault::Error)?;
            return Ok(v);
        }
        let name = self.buffer_name_text(v)?;
        self.vm.find_buffer(&name).ok_or_else(|| Fault::Wrong("bufferp", Value::NIL))
    }

    /// `window_text_pixel_size` (xdisp.c:11742) over the rows painting lays
    /// BUFFER's text out in from FROM to TO, in AREA's window as wide as
    /// X-LIMIT when given, or as BUFFER's `romacs-measure` lets it be: the
    /// widest row, capped there or at the text
    /// area's width, and the rows' height, less the row holding TO's with
    /// IGNORE-LINE-AT-END. FROM's vertical offset is not applied
    /// (VM2-WTPS1). With no layout host, its lines (`line_text_size`).
    fn text_pixel_size(&mut self, area: &TextArea, buffer: Value, args: &TextSizeArgs) -> super::super::Out {
        self.vm.mirror_shown(buffer).map_err(Fault::Error)?;
        let Ok((begv, zv)) = self.accessible_positions(buffer) else { return self.line_text_size(area, buffer, args) };
        let (start, vertical_offset) = self.measure_from(args.from, begv, zv)?;
        // TO t may end before FROM: nothing between.
        let end = self.measure_to(args.to, start, zv)?.max(start);
        let (max_x, max_y) = limits(args);
        let window_width = self.vm.window(area.window).map_err(Fault::Error)?.width;
        let measure = self.vm.measure_showing(area.window, buffer, window_width).map_err(Fault::Error)?.map_or(INT_MAX, i64::from);
        let max_x = max_x.map(|x| x.min(measure));
        let (begv_byte, from, to) = (self.byte_of(buffer, begv)?, self.byte_of(buffer, start)?, self.byte_of(buffer, end)?);
        let glyph = if area.sides.fringes[1] == 0 { area.column } else { 0 };
        let width = max_x.map(|x| u32::try_from((x + glyph).min(measure)).unwrap_or(u32::MAX).max(1));
        let y_limit = (max_y < 1 << 24).then_some(px::of(u32::try_from(max_y.max(0)).unwrap_or(0)));
        let Some((rows, widest, end_prefix)) = self.measure_span_rows(area.window, buffer, from, to, width, y_limit)? else {
            return self.line_text_size(area, buffer, args);
        };
        let mid_line = from > begv_byte && !self.vm.shown_text(buffer).map_err(Fault::Error)?.newline_at(from - 1);
        let counts = |row: &(usize, f32, f32)| row.0 < to || end_prefix || mid_line && row.1.to_bits() == rows[0].1.to_bits();
        let last = rows.last().filter(|row| args.ignore_line_at_end == Value::NIL && counts(row)).map_or(0.0, |row| row.2);
        let height = rows.first().zip(rows.last()).map_or(0.0, |(first, row)| row.1 - first.1 + last);
        let x = if max_y == 0 { 0 } else { px::truncate(widest.ceil()).min(max_x.unwrap_or((area.body_width - glyph).max(0))) };
        let y = px::truncate(height.ceil()).min(max_y) + self.mode_line_heights(area, args.mode_lines);
        let (x, y) = (Value::integer(x).map_err(Fault::Error)?, Value::integer(y).map_err(Fault::Error)?);
        if vertical_offset == 0 { return Ok(self.cons(x, y)); }
        let start = Value::integer(start).map_err(Fault::Error)?;
        Ok(self.vm.list_value(&[x, y, start]))
    }

    /// Lay out BUFFER's bytes FROM..TO in WINDOW via `Query::RowsBetween`,
    /// polling quit across chunks. No more of them than fills `Y_LIMIT` is
    /// converted. None without a layout host.
    fn measure_span_rows(
        &mut self,
        window: Value,
        buffer: Value,
        from: usize,
        to: usize,
        width: Option<u32>,
        y_limit: Option<f32>,
    ) -> std::result::Result<Option<SpanMeasure>, Fault> {
        self.vm.showing(window, buffer, |vm| {
            if !vm.ui.has_layout() { return Ok(None); }
            let opts = QueryOpts { width, body_height: Some(y_limit.unwrap_or(16_777_216.0)), vscroll_px: Some(0), point_byte: None };
            if vm.plain_measurement(window, buffer, from..to)?
                && let Some(measure) = measure_plain_span(vm, window, buffer, from, to, opts, y_limit)? { return Ok(Some(measure)); }
            measure_shown_span(vm, window, buffer, from..to, opts, y_limit)
        }).map_err(|e| self.vm.rows_fault(e))
    }

    /// The byte of BUFFER's position POS.
    pub(super) fn byte_of(&self, buffer: Value, pos: i64) -> std::result::Result<usize, Fault> {
        let b = self.vm.shown_text(buffer).map_err(Fault::Error)?;
        Ok(b.byte_of_char(CharOffset::from_position(pos).unwrap_or_default()).map_err(Fault::Error)?.0)
    }
    /// The position of BUFFER's byte BYTE.
    pub(super) fn position_of(&self, buffer: Value, byte: usize) -> std::result::Result<i64, Fault> {
        let b = self.vm.shown_text(buffer).map_err(Fault::Error)?;
        Ok(b.char_of_byte(ByteOffset(byte)).map_err(Fault::Error)?.position())
    }

    /// What AREA's window shows of BUFFER, in the host's pixels.
    fn view(area: &TextArea, font_width: u32, begv: i64, zv: i64) -> View {
        let column = area.column;
        let [left_margin, right_margin] = area.sides.margins.map(i64::from);
        View { window: area.window, buffer: area.buffer, begv, zv, column, font_width: i64::from(font_width),
               box_width: area.body_width, left_margin, right_margin }
    }

    /// The stretch each of SPECS, a list of `(space ...)' display
    /// specifications in WINDOW's header or mode line, makes there, in the
    /// pixels of a window-system frame: produce_stretch_glyph's width as
    /// calc_pixel_width_or_height computes it for the window's text area,
    /// an `:align-to' target from its left edge (VM2-MODE-LINE-STRETCH);
    /// None for another display. The window's geometry is read once.
    pub(crate) fn band_stretches(&mut self, window: Value, specs: Value, font_width: u32) -> std::result::Result<Vec<Option<romacs_layout_input::StretchWidth>>, Fault> {
        let mut area = self.windows().text_area(window, "redisplay")?;
        area.hosted = true;
        let buffer = area.buffer;
        self.with_buffer(buffer, |leaf| {
            let (begv, zv) = leaf.accessible_positions(buffer)?;
            let specs = leaf.vm.list_values(specs).map_err(Fault::Error)?;
            let mut source = Source::new(leaf, Self::view(&area, font_width, begv, zv), begv)?;
            Ok(specs.into_iter().map(|spec| source.band_stretch(spec)).collect())
        })
    }

    /// The elements WINDOW shows of its buffer from FROM, a line start,
    /// through TO, in the pixels of a window-system frame (VM2-WTPS1).
    pub(crate) fn window_shown_elements(&mut self, window: Value, from: i64, to: i64, pixels: Option<u32>, font_width: u32) -> std::result::Result<super::display_hosted::Elements, Fault> {
        // Redisplay only needs horizontal geometry. A hosted window can
        // publish elements before its layout host can measure a text area.
        let sides = self.vm.window_sides(window).map_err(Fault::Error)?;
        let w = self.vm.window(window).map_err(Fault::Error)?;
        let buffer = w.buffer;
        let box_width = i64::from(sides.shown_width(w.width));
        let [left_margin, right_margin] = sides.margins.map(i64::from);
        let column = i64::from(self.vm.window_state.column);
        self.with_buffer(buffer, |leaf| {
            let (begv, zv) = leaf.accessible_positions(buffer)?;
            let view = View {
                window,
                buffer,
                begv,
                zv,
                column,
                font_width: i64::from(font_width),
                box_width,
                left_margin,
                right_margin,
            };
            leaf.shown_elements(view, from, to, pixels)
        })
    }

    /// GNU `recenter`, `scroll-up`/`scroll-down`, and `move-to-window-line`
    /// directly over `romacs-layout`'s pure queries.
    pub(crate) fn recenter_window(&mut self, target: Option<i64>, redraw: bool) -> super::super::Out {
        self.vm.recenter_window(target, redraw)?;
        Ok(Value::NIL)
    }
    pub(crate) fn scroll_window(&mut self, whole: bool, n: i64) -> super::super::Out {
        self.vm.scroll_window(whole, n)?;
        Ok(Value::NIL)
    }
    pub(crate) fn scroll_window_pixels(&mut self, window: Value, pixels: i64, noforce: bool) -> std::result::Result<i64, Fault> {
        self.vm.scroll_window_pixels(window, pixels, noforce)
    }
    pub(crate) fn move_to_window_line(&mut self, target: Option<i64>) -> super::super::Out {
        let moved = self.vm.move_to_window_line(target).map_err(|e| self.vm.rows_fault(e))?;
        Value::integer(moved).map_err(Fault::Error)
    }

    /// Read display settings in the buffer that supplied SPANS.
    /// `PLAIN_LEN` is as `text_shows_glyphs` has it.
    pub(crate) fn buffer_text_shows_glyphs(&mut self, buffer: Value, spans: &[std::ops::Range<usize>], plain_len: Option<usize>) -> std::result::Result<bool, Fault> {
        self.vm.require_live_buffer(buffer).map_err(Fault::Error)?;
        self.vm.mirror_shown(buffer).map_err(Fault::Error)?;
        self.with_buffer(buffer, |leaf| leaf.text_shows_glyphs(spans, plain_len))
    }

    /// `Fvertical_motion` (indent.c:2207): move point LINES screen lines (or,
    /// for (COLS . LINES), to column COLS of that line) as WINDOW (default
    /// the selected one) shows the current buffer, over paint's rows
    /// (`Vm::rows_point_motion`); the screen lines moved. A window
    /// showing another buffer shows the current one for it. CUR-COL is
    /// checked, then the motion starts from point's row, as GNU's does
    /// without it. With no layout host, by the buffer's lines.
    pub(crate) fn vertical_motion(&mut self, lines: Value, window: Value, cur_col: Value) -> super::super::Out {
        let number = |leaf: &Self, v| leaf.number_value(v).ok_or_else(|| Fault::Wrong("numberp", v));
        let (cols, lines) = match self.pair(lines) {
            Some((cols, lines)) => (Some((number(self, cols)?, cols)), lines),
            None => (None, lines),
        };
        let lines = lines.integer_value().ok_or_else(|| Fault::Wrong("fixnump", lines))?;
        let area = self.windows().text_area(window, "vertical-motion")?;
        // Batch runs vmotion, which moves by lines only and reads no
        // CUR-COL (indent.c:2283).
        let noninteractive = self.vm.known_symbol(crate::known::Known::Noninteractive);
        let interactive = self.variable_value(noninteractive)?.is_none_or(|v| v == Value::NIL);
        if interactive && cur_col != Value::NIL { number(self, cur_col)?; }
        let goal = self.motion_goal(&area, cols.filter(|_| interactive))?.map(px::signed);
        let (buffer, pt) = (self.current_buffer()?, self.point_position()?);
        self.vm.mirror_shown(buffer).map_err(Fault::Error)?;
        let moved = if self.vm.ui.has_layout() && self.vm.shown_text(buffer).is_ok() {
            let byte = self.byte_of(buffer, pt)?;
            let moved = self.vm.showing(area.window, buffer, |vm| {
                let origin = vm.caret_byte(area.window, buffer, byte)?;
                vm.rows_point_motion(area.window, origin, lines, goal)
            });
            moved.map_err(|error| self.vm.rows_fault(error))?.map(|(byte, moved)| self.position_of(buffer, byte).map(|at| (at, moved))).transpose()?
        } else {
            None
        };
        let (at, moved) = match moved { Some(moved) => moved, None => self.buffer_line_motion(pt, lines)? };
        self.finish_visual_motion(area.window, buffer, at)?;
        Value::integer(moved).map_err(Fault::Error)
    }

    /// The x `vertical-motion` aims for in AREA's rows given COLS, its
    /// canonical columns and the value they came from: GNU's
    /// `window_column_x`, COLS in pixels rounded, counted from the text's
    /// left edge and, in a horizontally
    /// scrolled window, added to the scrolled columns (`first_x + to_x`).
    /// None without COLS.
    fn motion_goal(&mut self, area: &TextArea, cols: Option<(f64, Value)>) -> std::result::Result<Option<i64>, Fault> {
        let Some((cols, value)) = cols else { return Ok(None) };
        let x = cols * px::signed64(area.column) + 0.5;
        if !(f64::from(i32::MIN)..=f64::from(i32::MAX)).contains(&x) {
            let condition = self.intern("args-out-of-range");
            return Err(Fault::Signal(condition, self.vm.list_value(&[area.window, value])));
        }
        Ok(Some(px::truncate64(x) + area.first_visible * area.column))
    }

    /// The start of the buffer line LINES lines from PT's, within the
    /// accessible text (its end past the last line), and the lines moved:
    /// vertical motion where every buffer line is one screen line
    /// (`Vm::line_motion`).
    fn buffer_line_motion(&mut self, pt: i64, lines: i64) -> std::result::Result<(i64, i64), Fault> {
        let buffer = self.vm.buffer_cell();
        if self.vm.shown_text(buffer).is_err() { return Err(unsupported("in a unibyte buffer")); }
        let (byte, moved) = self.vm.line_motion(buffer, self.byte_of(buffer, pt)?, lines).map_err(Fault::Error)?;
        Ok((self.position_of(buffer, byte)?, moved))
    }

    /// `Fline_pixel_height` (xdisp.c:1545): the height of the screen line
    /// showing point in the selected window's buffer over paint's rows
    /// (`Vm::rows_line_height`); with no layout host, the frame's line.
    pub(crate) fn line_pixel_height(&mut self) -> super::super::Out {
        let window = self.vm.selected_window_value().map_err(Fault::Error)?;
        let area = self.windows().text_area(window, "line-pixel-height")?;
        let height = self.vm.rows_line_height(window).map_err(|error| self.vm.rows_fault(error))?.map_or(area.line, i64::from);
        Value::integer(height).map_err(Fault::Error)
    }

    /// `Fwindow_end` (window.c:1782). With UPDATE, a window a host lays out
    /// answers over paint's rows from its start (`Vm::rows_window_end`), as
    /// GNU recomputes an end its display may not have caught up with;
    /// elsewhere, as GNU's batch, the end the last layout recorded.
    pub(crate) fn window_end(&mut self, window: Value, update: Value) -> super::super::Out {
        let (w, recorded, top) = self.windows().window_end(window)?;
        if update == Value::NIL || !self.vm.display_state.hosted || self.vm.window_end_current(w).map_err(Fault::Error)? {
            return Value::integer(recorded).map_err(Fault::Error);
        }
        let area = self.windows().text_area(w, "window-end")?;
        let b = self.vm.shown_text(area.buffer).map_err(Fault::Error)?;
        let (zv, top_byte) = (b.accessible().end.0, b.byte_of_char(CharOffset::from_position(top).unwrap_or_default()).map_err(Fault::Error)?.0);
        // The rows a vscroll hides above the window show below it.
        let body = u32::try_from(area.body_height.saturating_add(area.vscroll).max(0)).unwrap_or(u32::MAX);
        if let Some(byte) = self.vm.rows_window_end(w, top_byte.min(zv), body).map_err(Fault::Error)? {
            return Value::integer(self.position_of(area.buffer, byte)?).map_err(Fault::Error);
        }
        // With no layout host, the end the last layout recorded, within
        // the window's text now.
        let (_, zv) = self.text_bounds(area.buffer)?;
        Value::integer(recorded.clamp(top.min(zv), zv)).map_err(Fault::Error)
    }

    /// FROM: nil, t (the first non-blank line), a position, or
    /// (POSITION . VERTICAL-OFFSET).
    fn measure_from(&mut self, from: Value, begv: i64, zv: i64) -> std::result::Result<(i64, i64), Fault> {
        if from == Value::NIL { return Ok((begv, 0)); }
        if from == Value::TRUE {
            return self.accessible_scan(usize::MAX, |text| {
                let mut at = text.iter().position(|b| !b" \t\n\r".contains(b)).unwrap_or(text.len());
                while at > 0 {
                    at -= 1;
                    if !b" \t".contains(&text[at]) { break; }
                }
                // dec_both stops on the character's first byte.
                while at > 0 && text[at] & 0xc0 == 0x80 { at -= 1; }
                at
            }).map(|start| (start, 0));
        }
        if let Some((position, offset)) = self.pair(from) {
            let start = self.fix_position(position)?.clamp(begv, zv);
            let offset = offset.integer_value().ok_or_else(|| Fault::Wrong("fixnump", offset))?;
            return Ok((start, offset));
        }
        Ok((self.fix_position(from)?.clamp(begv, zv), 0))
    }

    /// TO: nil, t (the end of the last non-blank line), or a position.
    fn measure_to(&mut self, to: Value, start: i64, zv: i64) -> std::result::Result<i64, Fault> {
        if to == Value::NIL { return Ok(zv); }
        if to != Value::TRUE { return Ok(self.fix_position(to)?.clamp(start, zv)); }
        // The buffer's last 64 KiB, doubled while they are blank; fewer bytes
        // than asked for are all of it.
        let mut tail = 1 << 16;
        loop {
            let mut found = false;
            let end = self.accessible_scan(tail, |text| {
                let last = text.iter().rposition(|b| !b" \t\n\r".contains(b));
                found = last.is_some() || text.len() < tail;
                let mut at = last.map_or(0, |i| i + 1);
                while at < text.len() {
                    let blank = b" \t".contains(&text[at]);
                    at += 1;
                    if !blank { break; }
                }
                at
            })?;
            if found { return Ok(end); }
            self.native_poll()?;
            tail *= 2;
        }
    }

    /// The position SCAN finds in the last TAIL of the current buffer's
    /// accessible bytes, from the start of a character.
    /// It tests only ASCII blanks; a byte inside a character it passed
    /// becomes the end of that character, as `fetch_char_advance` leaves it.
    fn accessible_scan(&mut self, tail: usize, scan: impl FnOnce(&[u8]) -> usize) -> std::result::Result<i64, Fault> {
        let text = self
            .vm
            .text(self.vm.buffer_cell())
            .map_err(|_| unsupported("in a unibyte buffer"))?;
        let mut r = text.accessible();
        r.start.0 = r.start.0.max(r.end.0.saturating_sub(tail));
        while !text.is_boundary(r.start) { r.start.0 -= 1; }
        let bytes = text.internal_bytes(r.clone()).map_err(Fault::Error)?;
        #[cfg(test)]
        tests::READS.with_borrow_mut(|reads| reads.push(bytes.len()));
        let mut at = scan(&bytes).min(bytes.len());
        if text.multibyte() {
            while at < bytes.len() && (bytes[at] & 0xC0) == 0x80 {
                at += 1;
            }
        }
        text.position(ByteOffset(r.start.0 + at)).map_err(Fault::Error)
    }

    /// BUFFER's accessible text's first and last positions.
    pub(crate) fn accessible_positions(&self, buffer: Value) -> std::result::Result<(i64, i64), Fault> {
        let Ok(b) = self.vm.shown_text(buffer) else { return Err(unsupported("in a unibyte buffer")) };
        let r = b.accessible();
        let pos = |byte| b.char_of_byte(byte).map(CharOffset::position).map_err(Fault::Error);
        Ok((pos(r.start)?, pos(r.end)?))
    }
    /// The current buffer's point.
    pub(super) fn point_position(&mut self) -> std::result::Result<i64, Fault> {
        let text = self.vm.text(self.vm.buffer_cell()).map_err(|_| unsupported("in a unibyte buffer"))?;
        text.pt().map_err(Fault::Error)
    }
    /// Line numbers occupy no space inside the text area.
    pub(crate) fn line_number_display_width(&mut self, pixelwise: Value) -> super::super::Out {
        if pixelwise == self.intern("columns") { return Ok(self.float(0.0)); }
        Value::integer(0).map_err(Fault::Error)
    }

    /// Sum the tab, header and mode lines requested by MODE-LINES (VM2-WIN3).
    fn mode_line_heights(&mut self, area: &TextArea, mode_lines: Value) -> i64 {
        let names = [self.intern("mode-line"), self.intern("tab-line"), self.intern("header-line")];
        let shown = |name: Value| mode_lines == Value::TRUE || mode_lines == name;
        let heights = [area.mode_line, area.tab_line, area.header_line];
        heights.into_iter().zip(names).filter_map(|(height, name)| shown(name).then_some(height)).sum()
    }
}

type SpanMeasure = (Vec<(usize, f32, f32)>, f32, bool);

/// Measure SPAN as shown: the lines that reach `Y_LIMIT`, or all of it. Where
/// they fall short, as lines in a fold do, more are taken after them.
fn measure_shown_span(vm: &mut Vm, window: Value, buffer: Value, span: std::ops::Range<usize>, opts: QueryOpts, y_limit: Option<f32>)
    -> crate::Result<Option<SpanMeasure>> {
    let mut lines = match y_limit { Some(limit) => vm.rows_held(window, px::extent(limit))?.saturating_add(1), None => usize::MAX };
    let mut to = span.start;
    loop {
        to = vm.visible_lines_end(window, buffer, to..span.end, lines)?;
        let shown = vm.shown_query_width(window, buffer, span.start..to, None, opts.width)?;
        let end = if to == shown.range.end { shown.text.utf8.len() } else { shown.display_byte(to) };
        let q = Query::RowsBetween { row_start: false, from: shown.display_byte(span.start), to: end, y_limit };
        let Some(Reply::RowsBetween(found)) = vm.query_shown(window, buffer, &shown, opts, q)? else { return Ok(None) };
        vm.native_poll_text()?;
        if to >= span.end || y_limit.is_some_and(|limit| found.reach(&shown.text.utf8[..end], limit)) {
            let rows = found.rows.iter().map(|r| (shown.buffer_byte(r.start), r.y, r.height)).collect();
            return Ok(Some((rows, found.widest, to >= span.end && shown.has_line_prefix(end))));
        }
        lines = lines.saturating_mul(2);
    }
}

/// Measure plain-buffer bytes FROM..TO in bounded chunks, polling quit
/// between chunks so C-g interrupts large spans.
fn measure_plain_span(
    vm: &mut Vm,
    window: Value,
    buffer: Value,
    from: usize,
    to: usize,
    opts: QueryOpts,
    y_limit: Option<f32>,
) -> crate::Result<Option<SpanMeasure>> {
    const CHUNK_LINES: usize = 1024;
    let (mut rows, mut widest, mut y, mut cur) = (Vec::new(), 0.0f32, 0.0f32, from);
    loop {
        let rem_limit = y_limit.map(|lim| (lim - y).max(0.0));
        if rem_limit.is_some_and(|r| r <= 0.0) { break; }
        let chunk_end = {
            let b = vm.shown_text(buffer)?;
            let line = b.line_of_byte(ByteOffset(cur))?;
            b.byte_of_line(line + CHUNK_LINES).map_or(to, |next| next.0.min(to))
        };
        let q = Query::RowsBetween { row_start: false, from: cur, to: chunk_end, y_limit: rem_limit };
        let Some(Reply::RowsBetween(span)) = vm.query_plain(window, buffer, opts, q)? else { return Ok(None) };
        vm.native_poll_text()?;
        widest = widest.max(span.widest);
        let final_chunk = chunk_end >= to;
        for row in &span.rows {
            if !final_chunk && row.start == chunk_end { continue; }
            rows.push((row.start, y + row.y, row.height));
        }
        y = rows.last().map_or(y, |r| r.1 + r.2);
        if final_chunk || y_limit.is_some_and(|lim| y >= lim) { break; }
        cur = chunk_end;
    }
    Ok(Some((rows, widest, false)))
}

/// `window_text_pixel_size`'s X-LIMIT and Y-LIMIT: the widest x (nil none,
/// anything but a natural number `INT_MAX`) and the tallest y (nil `INT_MAX`,
/// anything but a natural number 0).
fn limits(args: &TextSizeArgs) -> (Option<i64>, i64) {
    let max_x = match args.x_limit.integer_value() {
        Some(n) if (0..=INT_MAX).contains(&n) => Some(n),
        _ if args.x_limit != Value::NIL => Some(INT_MAX),
        _ => None,
    };
    let max_y = if args.y_limit == Value::NIL { INT_MAX } else { args.y_limit.integer_value().filter(|n| (0..=INT_MAX).contains(n)).unwrap_or(0) };
    (max_x, max_y)
}

#[cfg(test)]
mod tests {
    use super::{Fault, Leaf, Value, Vm};

    thread_local! {
        /// The bytes each `accessible_scan` of this thread read.
        pub(super) static READS: std::cell::RefCell<Vec<usize>> = const { std::cell::RefCell::new(Vec::new()) };
    }

    /// Where TO t ends in the current buffer, and the bytes each try read.
    fn end_and_reads(vm: &mut Vm) -> (Result<i64, Fault>, Vec<usize>) {
        READS.take();
        let end = Leaf::new(vm).quittable(|cx| cx.measure_to(Value::TRUE, 1, i64::MAX));
        (end, READS.take())
    }

    /// The end of the last text reads the tail it needs, not the buffer.
    #[test]
    fn the_last_text_is_found_from_the_buffers_tail() {
        const K: usize = 1 << 10;
        for (text, end, reads) in [
            ("(make-string 1000000 ?a) \"\\n\"", 1_000_002, vec![64 * K]),
            ("(make-string 1000000 ?a) (make-string 150000 ?\\n)", 1_000_002, vec![64 * K, 128 * K, 256 * K]),
            // A tail that would start inside a character starts before it.
            ("(make-string 100000 ?日) (make-string 65536 ?\\n)", 100_002, vec![64 * K, 128 * K + 2]),
            ("\"ab\" (make-string 100000 ?\\n)", 4, vec![64 * K, 100_002]),
            ("(make-string 100000 ?\\n)", 2, vec![64 * K, 100_000]),
            ("(make-string 65536 ?\\n)", 2, vec![64 * K, 64 * K]),
        ] {
            let mut vm = Vm::new();
            vm.eval_source_raw(&format!("(insert {text})")).unwrap();
            let (found, read) = end_and_reads(&mut vm);
            assert_eq!((found.ok(), read), (Some(end), reads), "{text}");
        }
    }

    /// A C-g ends the search between two tries.
    #[test]
    fn a_blank_tail_quits_at_its_next_try() {
        let (mut vm, signal) = crate::prim::quit_reach_tests::busy_vm();
        vm.eval_source_raw("(insert (make-string 1000000 ?\\n))").unwrap();
        assert!(signal.interrupt());
        let (end, reads) = end_and_reads(&mut vm);
        assert!(crate::prim::quit_reach_tests::quit_signalled(&mut vm, &end.map(|_| Value::NIL)));
        assert_eq!(reads, [1 << 16]);
    }

    #[test]
    fn fallback_dimensions_respect_narrowing_and_count_bytes_in_unibyte_buffers() {
        for setup in [
            r#"(insert "xéλ\n\n😀\ny")"#,
            "(set-buffer-multibyte nil) (insert (unibyte-string 120 255 254 10 10 128 10 121))",
        ] {
            let mut vm = Vm::new();
            vm.eval_source_raw(setup).unwrap();
            vm.eval_source_raw("(narrow-to-region 2 8)").unwrap();
            let buffer = vm.buffer_cell();
            let mut leaf = Leaf::new(&mut vm);
            assert_eq!(leaf.text_bounds(buffer).ok(), Some((2, 8)));
            assert_eq!(leaf.line_dimensions(buffer, 2, 8).ok(), Some((2, 4)));
            assert_eq!(leaf.line_dimensions(buffer, 8, 2).ok(), Some((2, 4)));
            assert_eq!(leaf.line_dimensions(buffer, 2, 2).ok(), Some((0, 1)));
        }
    }

    #[test]
    fn fallback_dimensions_continue_a_line_across_measurement_chunks() {
        let mut vm = Vm::new();
        vm.eval_source_raw(r#"(insert (make-string 65538 ?λ) "\n\nz")"#).unwrap();
        let buffer = vm.buffer_cell();
        let mut leaf = Leaf::new(&mut vm);
        assert_eq!(leaf.line_dimensions(buffer, 1, 65_542).ok(), Some((65_538, 3)));
    }
}
