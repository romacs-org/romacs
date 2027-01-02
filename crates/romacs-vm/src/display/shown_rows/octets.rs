//! Bound binary display by rows even when the file has no newline.
use super::{Highlight, Input, Question, Result, Screen, Value, Vm, Walk};
use crate::data::Object;
use crate::layout_view::QueryOpts;
use romacs_display_protocol::px;
use romacs_layout_input::{LineWrap, Query, Reply};
use std::ops::Range;

impl Vm {
    pub(in crate::display) fn shows_octets(&self, buffer: Value, span: &Range<usize>) -> bool {
        matches!(self.object_if(buffer), Some(Object::ByteBuffer(_)))
            && self.shown_text(buffer).is_ok_and(|text| {
                !text.is_ascii()
                    && text
                        .store_text()
                        .chunks(span.clone())
                        .is_ok_and(|mut chunks| {
                            chunks.any(|(slice, _)| !slice.as_bytes().is_ascii())
                        })
            })
    }

    fn octet_probe_size(&self, screen: Screen) -> usize {
        let rows = screen.pixels.div_ceil(self.window_state.line.max(1));
        let column = self.window_state.column.max(1);
        let columns = screen.width.div_ceil(column).max(1);
        (rows.saturating_add(2) as usize).saturating_mul(columns as usize)
    }

    /// Probe progressively longer prefixes, always ending on a source
    /// boundary. A prefix ending inside a line cannot be appended to.
    pub(super) fn octet_screen(
        &mut self,
        window: Value,
        question: &mut Question,
        screen: Screen,
        highlight: &Highlight,
        kept: &mut Option<Walk>,
    ) -> Result<Option<Walk>> {
        let buffer = self.window(window)?.buffer;
        let limit = question.shown.end;
        if limit.saturating_sub(screen.anchor) <= romacs_store::CHUNK_BYTES
            || !self.shows_octets(buffer, &question.shown)
        {
            return Ok(None);
        }
        let text = self.shown_text(buffer)?;
        let newline = text.newline_after(screen.anchor, limit);
        if newline.is_some() && self.window_line_wrap(window, buffer)? == LineWrap::Truncate {
            return Ok(None);
        }
        let mut size = self.octet_probe_size(screen);
        let start = question.shown.start;
        while screen.anchor.saturating_add(size) < limit {
            let text = self.shown_text(buffer)?;
            let end = text.char_end_at(text.char_start_before(screen.anchor + size));
            if end >= limit {
                break;
            }
            let mut probe = question.clone();
            probe.shown.end = end;
            probe.at_zv = false;
            probe.screen = None;
            let input = Input::Elements(None);
            let walk = self.walk_over(window, start..end, input, highlight, kept.take())?;
            let Some(walk) = walk else { break };
            let shown = self.shown_from(window, &walk, probe.clone())?;
            if self.covers_octets(window, screen, &shown)? {
                *question = probe;
                return Ok(Some(walk));
            }
            *kept = Some(walk);
            self.native_poll_text()?;
            size = size.saturating_mul(2);
        }
        Ok(None)
    }

    fn covers_octets(
        &mut self,
        window: Value,
        screen: Screen,
        shown: &super::ShownText,
    ) -> Result<bool> {
        let buffer = self.window(window)?.buffer;
        let opts = QueryOpts {
            width: Some(screen.width),
            point_byte: Some(shown.point_byte),
            ..QueryOpts::default()
        };
        let from = shown.display_byte(screen.anchor);
        if self.window_line_wrap(window, buffer)? == LineWrap::Truncate {
            if shown.point_byte >= shown.text.utf8.len() || shown.text.utf8[from..].contains('\n') {
                return Ok(false);
            }
            let scroll = self.window_hscroll_px(window, buffer)?;
            let right = screen
                .width
                .saturating_add(scroll.rows.max(scroll.point_row));
            let query = Query::XOf {
                pos: shown.text.utf8.len(),
            };
            return Ok(
                matches!(self.query_shown(window, buffer, shown, opts, query)?,
                Some(Reply::XOf(p)) if p.line_x > px::of(right)),
            );
        }
        // Require a continuation past the viewport. An artificial final
        // row could otherwise decide the last visible word break.
        let to = shown.text.utf8.len();
        let query = Query::RowsBetween {
            from,
            to,
            row_start: true,
            y_limit: Some(px::of(screen.pixels)),
        };
        Ok(
            matches!(self.query_shown(window, buffer, shown, opts, query)?,
            Some(Reply::RowsBetween(r)) if r.end < to && r.height >= px::of(screen.pixels)),
        )
    }
}
