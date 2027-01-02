//! Bound binary display by rows even when the file has no newline.
use super::{Highlight, Input, Question, Result, Screen, TableRef, Value, Vm, Walk};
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

    pub(super) fn refused_rows(
        &mut self,
        buffer: Value,
        span: &Range<usize>,
        fault: crate::prim::Fault,
    ) -> Result<Option<Walk>> {
        self.iterator_refused(&fault)?;
        if !self.shows_octets(buffer, span) {
            return Ok(None);
        }
        // Only equal-width text can fall back to an identity walk.
        match fault {
            crate::prim::Fault::Error(message) => Err(message),
            crate::prim::Fault::Signal(condition, data) => {
                Err(format!("display element signal {condition:?} {data:?}"))
            }
            crate::prim::Fault::Wrong(predicate, _) => {
                Err(format!("display element requires {predicate}"))
            }
            _ => Err("display element iterator refused byte text".into()),
        }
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
        let anchor = screen.anchor.clamp(question.shown.start, limit);
        let screen = Screen { anchor, ..screen };
        if limit - anchor <= romacs_store::CHUNK_BYTES
            || !self.shows_octets(buffer, &question.shown)
            || self.window_line_wrap(window, buffer)? == LineWrap::Truncate
        {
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

fn join(joined: &mut Option<Walk>, part: Walk) {
    if let Some(walk) = joined {
        walk.extend(part);
    } else {
        *joined = Some(part);
    }
}

impl Vm {
    /// Omit only the invisible right tails. Keep real newlines and the
    /// logical end for window-end, and never cache a walk across gaps.
    pub(super) fn truncated_octets(
        &mut self,
        window: Value,
        question: &Question,
        highlight: &Highlight,
    ) -> Result<Option<Walk>> {
        let Some(screen) = question.screen else {
            return Ok(None);
        };
        let buffer = self.window(window)?.buffer;
        // An annotation or substitution can introduce or hide line
        // breaks in a skipped range. Only clip ordinary binary rows.
        if question.shown.len() <= romacs_store::CHUNK_BYTES
            || !self.ui.has_layout()
            || !matches!(self.object_if(buffer), Some(Object::ByteBuffer(own))
                if own.store().props_is_empty() && own.overlay_values.is_empty())
            || !self.shows_octets(buffer, &question.shown)
            || self.window_line_wrap(window, buffer)? != LineWrap::Truncate
            || self.textget_variables_in(buffer).1 != Value::NIL
            || self.window(window)?.display_table != Value::NIL
            || self.display_table_shows(buffer)?
        {
            return Ok(None);
        }
        let limit = question.shown.end;
        let anchor = screen.anchor.clamp(question.shown.start, limit);
        let screen = Screen { anchor, ..screen };
        let mut start = question.shown.start;
        let mut pending = start;
        let mut joined: Option<Walk> = None;
        let table = self.display_faces_for(window, buffer)?;
        while start < limit {
            let end = self
                .shown_text(buffer)?
                .newline_after(start, limit)
                .unwrap_or(limit);
            if end - start > romacs_store::CHUNK_BYTES {
                let mut probe = question.clone();
                probe.shown = start..end;
                if let Some(head) = self.truncated_head(window, probe, screen, highlight, &table)? {
                    self.append_octets(window, pending..start, highlight, &table, &mut joined)?;
                    join(&mut joined, head);
                    pending = end;
                }
            }
            start = end.saturating_add(1);
            self.native_poll_text()?;
        }
        if joined.is_some() {
            self.display_state.stats.texts += 1;
            self.append_octets(window, pending..limit, highlight, &table, &mut joined)?;
        }
        Ok(joined)
    }

    fn append_octets(
        &mut self,
        window: Value,
        range: Range<usize>,
        highlight: &Highlight,
        table: &TableRef,
        joined: &mut Option<Walk>,
    ) -> Result<()> {
        if !range.is_empty() {
            let input = Input::Elements(None);
            let part = self
                .convert_rows(window, range, input, highlight, table)?
                .ok_or("window text unconverted")?;
            join(joined, part);
        }
        Ok(())
    }

    fn truncated_head(
        &mut self,
        window: Value,
        mut probe: Question,
        screen: Screen,
        highlight: &Highlight,
        table: &TableRef,
    ) -> Result<Option<Walk>> {
        let buffer = self.window(window)?.buffer;
        let scroll = self.window_hscroll_px(window, buffer)?;
        let right = screen
            .width
            .saturating_add(scroll.rows.max(scroll.point_row));
        let limit = probe.shown.end;
        let start = probe.shown.start;
        let mut size = right.div_ceil(self.window_state.column.max(1)).max(1) as usize;
        probe.screen = None;
        probe.at_zv = false;
        while size < limit - start {
            let text = self.shown_text(buffer)?;
            let end = text.char_end_at(text.char_start_before(start + size));
            // An off-right point needs its true X for shown_just_visible
            // and horizontal scrolling. Keep that line whole in this case.
            if end >= limit
                || (end..=limit).contains(&probe.point_byte)
                || (end..=limit).contains(&screen.anchor)
            {
                break;
            }
            probe.shown.end = end;
            let input = Input::Elements(None);
            let Some(walk) = self.convert_rows(window, start..end, input, highlight, table)? else {
                break;
            };
            let shown = self.shown_from(window, &walk, probe.clone())?;
            let opts = QueryOpts {
                width: Some(screen.width),
                point_byte: Some(shown.point_byte),
                ..QueryOpts::default()
            };
            let query = Query::XOf {
                pos: shown.text.utf8.len(),
            };
            if matches!(self.query_shown(window, buffer, &shown, opts, query)?,
                Some(Reply::XOf(p)) if p.line_x > px::of(right))
            {
                return Ok(Some(walk));
            }
            size = size.saturating_mul(2);
            self.native_poll_text()?;
        }
        Ok(None)
    }
}
