//! Publish row decorations separately from the text. A soft break is
//! known only to layout, so retain property boundaries in display bytes.
use super::{ByteOffset, Result, ShownText, Value, Vm};
use crate::properties::Key;
use romacs_layout_input::{Prefix, PrefixRun};
use std::sync::Arc;
use crate::annotations::PropertyText;
use romacs_store::Dir::Forward;

impl Vm {
    pub(crate) fn prefix_defaults(&mut self, buffer: Value) -> Result<[Value; 2]> {
        Ok([self.buffer_variable(buffer, "line-prefix")?, self.buffer_variable(buffer, "wrap-prefix")?]
            .map(|v| if v == Value::UNBOUND { Value::NIL } else { v }))
    }

    fn prefix_limit(&self, buffer: Value, limit: usize) -> Result<usize> {
        // A span ending after a newline still paints an empty row at TO.
        // Include its first character's properties without copying its line.
        let text = self.shown_text(buffer)?;
        let at_head = limit == text.accessible().start.0 || (limit > 0 && text.newline_at(limit - 1));
        Ok(if at_head && limit < text.accessible().end.0 {
            let at = text.char_of_byte(ByteOffset(limit))?;
            text.byte_of_char(crate::coordinates::CharOffset(at.0 + 1))?.0
        } else { limit })
    }

    pub(super) fn row_prefixes(&mut self, window: Value, buffer: Value, labels: Option<crate::prim::LineLabels>, width: Option<u32>, shown: &mut ShownText) -> Result<()> {
        let defaults = self.prefix_defaults(buffer)?;
        let keys = [Key::LINE_PREFIX, Key::WRAP_PREFIX].map(Key::symbol);
        let limit = shown.range.end;
        let next = self.prefix_limit(buffer, limit)?;
        let absent = keys.map(|key| self.char_property_absent(buffer, key, shown.range.start..next));
        if absent == [true; 2] && defaults == [Value::NIL; 2] { return Ok(()); }

        let scroll = self.window_hscroll_px(window, buffer)?;
        let width = width.unwrap_or(self.window(window)?.width).saturating_add(scroll.rows.max(scroll.point_row)) as usize;
        let mut deciding = Vec::new();
        for (i, key) in keys.iter().enumerate() {
            if !absent[i] { deciding.extend(self.deciding_keys(*key)?); }
        }
        let mask = self.keys_overlay_mask(buffer, &deciding);
        let mut cache = rustc_hash::FxHashMap::<u64, Option<Arc<Prefix>>>::default();
        let mut at = shown.range.start;
        let mut start = 0;
        let mut steps = 0usize;
        loop {
            if steps.is_multiple_of(1024) { self.native_poll_text()?; }
            steps += 1;
            let mut values = defaults;
            let mut end = shown.text.utf8.len() + 1;
            if at < next && absent != [true; 2] {
                for i in 0..2 {
                    if absent[i] { continue; }
                    let (value, _) = self.char_property_at_byte_masked(buffer, at, keys[i], Some(window), Some(mask))?;
                    if value != Value::NIL { values[i] = value; }
                }
            }
            if at < limit && absent != [true; 2] {
                at = if self.text(buffer)?.multibyte() {
                    self.char_boundary(buffer, Forward, (ByteOffset(at), ByteOffset(limit)), Some(&deciding), mask)?
                } else { self.next_property_boundary(buffer, ByteOffset(at), ByteOffset(limit))? }.0;
                end = shown.display_byte(at);
            }
            if start < end {
                let [line, wrap] = values.map(|v| -> Result<_> {
                    if let Some(prefix) = cache.get(&v.0) { return Ok(prefix.clone()); }
                    let prefix = self.row_prefix(window, labels, width, shown, v)?.map(Arc::new);
                    cache.insert(v.0, prefix.clone());
                    Ok(prefix)
                });
                shown.push_prefix(PrefixRun { bytes: start..end, line: line?, wrap: wrap? });
                start = end;
            }
            if start > shown.text.utf8.len() { break; }
        }
        Ok(())
    }

    fn row_prefix(&mut self, window: Value, labels: Option<crate::prim::LineLabels>, width: usize, shown: &mut ShownText, value: Value) -> Result<Option<Prefix>> {
        if value == Value::NIL { return Ok(None); }
        let mut spec = value;
        if let Some(text) = self.object_if(value).and_then(PropertyText::of) {
            let end = text.accessible().end;
            self.note_string(value);
            if end.0 > 0 && self.next_property_boundary(value, ByteOffset(0), end)? == end {
                let display = self.property_textget(value, 0, Key::DISPLAY.symbol()).map_err(crate::forwarded::fault_text)?;
                if display != Value::NIL { spec = display; }
            }
        }
        if self.cons_pair_if(spec).is_some() {
            self.note_read(spec);
            let specs = self.list_value(&[spec]);
            let widths = crate::prim::Leaf::new(self).row_stretches(window, specs, labels).map_err(crate::forwarded::fault_text)?;
            if let Some(width) = widths.into_iter().next().flatten() { return Ok(Some(Prefix::Space(width))); }
        }
        let string = if self.str_view(spec).is_some() { spec } else { value };
        self.prefix_string(string, width, shown)
    }

    fn prefix_string(&mut self, value: Value, width: usize, shown: &mut ShownText) -> Result<Option<Prefix>> {
        let Some(string) = self.str_view(value) else { return Ok(None) };
        let count = string.len();
        self.note_string(value);
        let mut glyphs = Vec::with_capacity(width.min(count).min(1024));
        let mut index = 0;
        while index < count && glyphs.len() < width {
            self.native_poll_text()?;
            let text = self.object_if(value).and_then(PropertyText::of).ok_or("missing prefix string")?;
            let at = text.byte(crate::coordinates::text_count(index))?;
            let limit = text.byte(crate::coordinates::text_count(count.min(index + 1024)))?;
            let next = self.next_property_boundary(value, at, limit)?;
            let through = usize::try_from(text.position(next)?).map_err(|e| e.to_string())?;
            let place = text.place_at_byte(&self.store_pool, at)?;
            let face = self.annotation_resolve(&place, Key::FACE.symbol())?;
            let invisible = self.annotation_resolve(&place, Key::INVISIBLE.symbol())?;
            self.note_read(invisible);
            if invisible == Value::NIL || crate::prim::Leaf::new(self).invisible_kind(invisible).map_err(crate::forwarded::fault_text)? == 0 {
                self.note_read(face);
                let handle = self.face_handle(self.face_table(&shown.table), &mut shown.merged, face);
                let chars = self.str_view_from(value, index).ok_or("missing prefix run")?;
                for c in chars.chars().take((through - index).min(width - glyphs.len())) {
                    let ch = char::from_u32(c).unwrap_or(char::REPLACEMENT_CHARACTER);
                    if ch == '\n' { return Ok((!glyphs.is_empty()).then_some(Prefix::Text(glyphs))); }
                    glyphs.push((ch, handle));
                }
            }
            index = through;
        }
        Ok((!glyphs.is_empty()).then_some(Prefix::Text(glyphs)))
    }
}

impl ShownText {
    pub(crate) fn has_line_prefix(&self, at: usize) -> bool {
        let i = self.prefixes.partition_point(|p| p.bytes.end <= at);
        self.prefixes.get(i).is_some_and(|run| run.bytes.contains(&at) && run.line.is_some())
    }

    fn push_prefix(&mut self, run: PrefixRun) {
        if run.line.is_none() && run.wrap.is_none() { return; }
        if let Some(last) = self.prefixes.last_mut()
            && last.bytes.end == run.bytes.start && last.line == run.line && last.wrap == run.wrap
        {
            last.bytes.end = run.bytes.end;
        } else { self.prefixes.push(run); }
    }
}
