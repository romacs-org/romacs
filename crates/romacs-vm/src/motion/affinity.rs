//! Resolve only the requested boundary in the current window geometry.
use super::{Query, QueryOpts, Reply, Result, Value, Vm, ZERO_VSCROLL};
use romacs_layout_input::view::Split;

impl Vm {
    /// Display byte in buffer coordinates for an arrow or an x goal.
    pub(crate) fn caret_byte(&mut self, window: Value, buffer: Value, pt: usize) -> Result<usize> {
        if self.upstream_byte(window)? != Some(pt) { return Ok(pt); }
        Ok(self.caret_split(window, buffer, pt, true)?.map_or(pt, |split| split.cell))
    }

    pub(crate) fn caret_split(&mut self, window: Value, buffer: Value, pt: usize, before: bool) -> Result<Option<Split>> {
        if !self.ui.has_layout() || self.window(window)?.mini || matches!(self.object_if(buffer), Some(crate::data::Object::ByteBuffer(_))) {
            return Ok(None);
        }
        let (_, start) = self.motion_bounds(window, buffer)?;
        let opts = QueryOpts { point_byte: Some(pt), ..ZERO_VSCROLL };
        let q = Query::Split { win_start: start, pos: pt, before };
        if let Some(Reply::Split(split)) = self.query_redisplay(window, buffer, opts, q)? { return Ok(split); }
        let zv = self.shown_text(buffer)?.accessible().end.0;
        let from = self.visible_line_start(window, buffer, pt)?;
        let to = self.next_visible_line(window, buffer, pt, zv)?.unwrap_or(zv);
        let shown = self.shown_query_span(window, buffer, from..to, Some(pt))?;
        let pos = shown.point_byte;
        let opts = QueryOpts { point_byte: Some(pos), ..opts };
        let q = Query::Split { win_start: shown.display_byte(start), pos, before };
        let Some(Reply::Split(Some(split))) = self.query_shown(window, buffer, &shown, opts, q)? else { return Ok(None) };
        let Some(split) = shown.editable_split(split) else { return Ok(None) };
        Ok((pt == if before { split.point } else { split.cell }).then_some(split))
    }
}
