//! Publish row decorations separately from the text. A soft break is
//! known only to layout, so retain property boundaries in display bytes.
use super::{ByteOffset, Result, ShownText, Value, Vm};
use crate::properties::Key;
use romacs_layout_input::{Prefix, PrefixRun};
use std::{collections::HashMap, sync::Arc};

impl Vm {
    pub(crate) fn prefix_defaults(&mut self, buffer: Value) -> Result<[Value; 2]> {
        Ok([self.buffer_variable(buffer, "line-prefix")?, self.buffer_variable(buffer, "wrap-prefix")?]
            .map(|v| if v == Value::UNBOUND { Value::NIL } else { v }))
    }

    pub(super) fn row_prefixes(&mut self, window: Value, buffer: Value, shown: &mut ShownText) -> Result<()> {
        let defaults = self.prefix_defaults(buffer)?;
        let keys = [Key::LINE_PREFIX, Key::WRAP_PREFIX].map(Key::symbol);
        let absent = keys.map(|key| self.char_property_absent(buffer, key, shown.range.clone()));
        if absent == [true; 2] && defaults == [Value::NIL; 2] { return Ok(()); }

        let mut cache: HashMap<u64, Option<Arc<Prefix>>> = HashMap::new();
        let limit = shown.range.end;
        let mut at = shown.range.start;
        let mut start = 0;
        let mut steps = 0usize;
        loop {
            if steps.is_multiple_of(1024) { self.native_poll_text()?; }
            steps += 1;
            let mut values = defaults;
            let mut end = shown.text.utf8.len() + 1;
            if at < limit && absent != [true; 2] {
                for i in 0..2 {
                    if absent[i] { continue; }
                    let (value, _) = self.char_property_at_byte(buffer, at, keys[i], Some(window))?;
                    if value != Value::NIL { values[i] = value; }
                }
                at = self.next_property_boundary(buffer, ByteOffset(at), ByteOffset(limit))?.0;
                end = shown.display_byte(at);
            }
            if start < end {
                let [line, wrap] = values.map(|v| -> Result<_> {
                    if let Some(prefix) = cache.get(&v.0) { return Ok(prefix.clone()); }
                    let prefix = self.row_prefix(window, shown, v)?.map(Arc::new);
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

    fn row_prefix(&mut self, window: Value, shown: &mut ShownText, value: Value) -> Result<Option<Prefix>> {
        if value == Value::NIL { return Ok(None); }
        if self.cons_pair_if(value).is_some() {
            self.note_read(value);
            let specs = self.list_value(&[value]);
            let widths = crate::prim::Leaf::new(self).band_stretches(window, specs).map_err(crate::forwarded::fault_text)?;
            return Ok(widths.into_iter().next().flatten().map(Prefix::Space));
        }
        let Some(string) = self.str_view(value) else { return Ok(None) };
        // No more than one visible glyph per device pixel can fit.
        let width = self.window(window)?.width as usize;
        let chars: Vec<_> = string.chars().take(width).map(|c| char::from_u32(c).unwrap_or(char::REPLACEMENT_CHARACTER))
            .take_while(|&ch| ch != '\n').collect();
        self.note_string();
        let mut glyphs = Vec::with_capacity(chars.len());
        for (i, ch) in chars.into_iter().enumerate() {
            if i.is_multiple_of(1024) { self.native_poll_text()?; }
            let face = self.property_textget(value, crate::coordinates::text_count(i), Key::FACE.symbol())
                .map_err(crate::forwarded::fault_text)?;
            self.note_read(face);
            glyphs.push((ch, self.face_handle(self.face_table(&shown.table), &mut shown.merged, face)));
        }
        Ok((!glyphs.is_empty()).then_some(Prefix::Text(glyphs)))
    }
}

impl ShownText {
    fn push_prefix(&mut self, run: PrefixRun) {
        if run.line.is_none() && run.wrap.is_none() { return; }
        if let Some(last) = self.prefixes.last_mut()
            && last.bytes.end == run.bytes.start && last.line == run.line && last.wrap == run.wrap
        {
            last.bytes.end = run.bytes.end;
        } else { self.prefixes.push(run); }
    }
}
