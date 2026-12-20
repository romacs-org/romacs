//! Point's motion by characters and lines in the current buffer, within
//! its accessible region; no buffer borrow escapes these non-collecting
//! leaves.
use super::{Fault, Leaf, Value};
use super::point_position::buffer_offset;
use crate::coordinates::ByteOffset;
use romacs_layout_input::Reply;

impl Leaf<'_> {
    /// Keep public event positions on the actual glyph. Only a text
    /// click can choose the other logical boundary of its block.
    pub(crate) fn mouse_caret(&mut self, position: Value) -> super::super::Out {
        let window = self.vm.selected_window_value().map_err(Fault::Error)?;
        let buffer = self.current_buffer()?;
        let posn = self.list_elements(position)?;
        let target = self.clicked_split(window, buffer, &posn)?;
        if let Some(point) = target { self.goto_char_position(point)?; }
        let marker = target.map(Value::integer).transpose().map_err(Fault::Error)?;
        self.vm.set_upstream(window, marker).map_err(Fault::Error)?;
        Ok(Value::NIL)
    }

    fn clicked_split(&mut self, window: Value, buffer: Value, posn: &[Value]) -> Result<Option<i64>, Fault> {
        let &[w, area, _, _, string, hit, _, image, offset, size] = posn else { return Ok(None) };
        if w != window || self.vm.window(window).map_err(Fault::Error)?.buffer != buffer
            || area != hit || string != Value::NIL || image != Value::NIL || hit.integer_value() != Some(self.point()?) {
            return Ok(None);
        }
        let pixel = |pair| self.pair(pair).and_then(|(x, y)| Some((x.integer_value()?, y.integer_value()?)));
        let Some(((dx, dy), (width, height))) = pixel(offset).zip(pixel(size)) else { return Ok(None) };
        if !(0..width).contains(&dx) || !(0..height).contains(&dy) { return Ok(None); }
        self.vm.mirror_shown(buffer).map_err(Fault::Error)?;
        let point = self.point()?;
        let at = self.byte_of(buffer, point)?;
        let Some(split) = self.vm.caret_split(window, buffer, at, false).map_err(|e| self.vm.rows_fault(e))? else {
            return Ok(None);
        };
        let old = self.vm.upstream_byte(window).map_err(Fault::Error)?;
        let trailing = match dx.cmp(&(width - dx)) {
            std::cmp::Ordering::Less => split.cell_rtl,
            std::cmp::Ordering::Greater => !split.cell_rtl,
            std::cmp::Ordering::Equal => old == Some(split.point) || split.cell_rtl != split.row_rtl,
        };
        if trailing { self.position_of(buffer, split.point).map(Some) } else { Ok(None) }
    }

    /// xdisp.c `Fmove_point_visually`: move one stop and return point.
    pub(crate) fn move_point_visually(&mut self, right: bool) -> super::super::Out {
        let buffer = self.current_buffer()?;
        if !self.vm.ui.has_layout() {
            let base = self.current_bidi_paragraph_direction(buffer)?;
            let rtl = base == self.intern("right-to-left");
            self.move_point_chars(if right == rtl { -1 } else { 1 })?;
            return Value::integer(self.point()?).map_err(Fault::Error);
        }
        let window = self.vm.selected_window_value().map_err(Fault::Error)?;
        self.vm.mirror_shown(buffer).map_err(Fault::Error)?;
        let point = self.point()?;
        let byte = self.byte_of(buffer, point)?;
        let result = self.vm.showing(window, buffer, |vm| vm.visual_motion(window, buffer, byte, right));
        match result.map_err(|error| self.vm.rows_fault(error))? {
            Reply::Visual(at) => {
                let position = self.position_of(buffer, at)?;
                self.finish_visual_motion(window, buffer, position)?;
                Value::integer(position).map_err(Fault::Error)
            }
            Reply::VisualBoundary { end } => {
                let condition = if end { "end-of-buffer" } else { "beginning-of-buffer" };
                Err(Fault::Signal(self.intern(condition), Value::NIL))
            }
            _ => Err(Fault::Error("unexpected visual motion reply".into())),
        }
    }

    /// Reaching the same logical point can still cross a soft wrap.
    pub(super) fn finish_visual_motion(&mut self, window: Value, buffer: Value, position: i64) -> Result<(), Fault> {
        self.goto_char_position(position)?;
        if self.vm.window(window).map_err(Fault::Error)?.buffer == buffer {
            self.vm.set_upstream(window, None).map_err(Fault::Error)?;
        }
        Ok(())
    }

    pub(crate) fn move_to_visual_row_end(&mut self, exclusive: bool) -> super::super::Out {
        let window = self.vm.selected_window_value().map_err(Fault::Error)?;
        let buffer = self.current_buffer()?;
        let end = if self.known_value(crate::known::Known::TruncateLines)?.is_some_and(|v| v != Value::NIL) {
            None
        } else {
            self.vm.mirror_shown(buffer).map_err(Fault::Error)?;
            self.vm.showing(window, buffer, |vm| vm.visual_row_end(window, exclusive)).map_err(|e| self.vm.rows_fault(e))?
        };
        let position = match end {
            Some(byte) => self.position_of(buffer, byte)?,
            None => self.line_field_position(Value::NIL, true)?.as_integer().map_err(Fault::Error)?,
        };
        self.finish_visual_motion(window, buffer, position)?;
        Value::integer(position).map_err(Fault::Error)
    }

    /// cmds.c `move_point`: point COUNT characters on, stopped at the
    /// accessible region's edge, which signals `beginning-of-buffer` or
    /// `end-of-buffer` with point left there.
    pub fn move_point_chars(&mut self, count: i64) -> std::result::Result<(), Fault> {
        let index = self.vm.buffer_index().map_err(Fault::Error)?;
        let (to, boundary) = {
            let read = self.vm.text_at(index).map_err(Fault::Error)?;
            let point = read.pt().map_err(Fault::Error)?;
            let (low, high) = read.bounds().map_err(Fault::Error)?;
            let target = point.saturating_add(count);
            let offset = buffer_offset(target.clamp(low, high))?;
            (read.byte_of_char(offset).map_err(Fault::Error)?, edge(target, low, high))
        };
        self.vm.put_point(index, to)?;
        match boundary {
            Some(condition) => Err(Fault::Signal(self.intern(condition), Value::NIL)),
            None => Ok(()),
        }
    }

    /// cmds.c `Fforward_line`: point COUNT lines on (to the start of a line,
    /// point's own for 0), within the accessible region; the lines short.
    pub fn move_point_lines(&mut self, count: i64) -> std::result::Result<i64, Fault> {
        let index = self.vm.buffer_index().map_err(Fault::Error)?;
        let (to, short) = {
            let text = self.vm.text_at(index).map_err(Fault::Error)?;
            let range = text.accessible();
            crate::prim::line_motion(&text, range.start.0..range.end.0, text.point().0, count)
        };
        self.vm.put_point(index, ByteOffset(to))?;
        Ok(short)
    }
}

/// The condition a motion to TARGET signals past LOW..HIGH.
fn edge(target: i64, low: i64, high: i64) -> Option<&'static str> {
    if target < low { Some("beginning-of-buffer") } else if target > high { Some("end-of-buffer") } else { None }
}
