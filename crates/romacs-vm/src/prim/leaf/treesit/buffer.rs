//! Accessible buffer text, character and byte positions, and line/column caches.
use super::{Fault, Leaf, R, Value, data, ts};
use crate::coordinates::{ByteOffset, CharOffset};
use crate::treesit::{Linecol, owner::needs_multibyte};

/// The 1-based byte bounds of a buffer's accessible region.
pub(super) struct Region {
    pub(super) begv_byte: i64,
    pub(super) zv_byte: i64,
}

impl Leaf<'_> {
    pub(super) fn ts_buffer_text(&self, buffer: Value) -> Option<&crate::text::Text> {
        match self.vm.object_if(buffer) {
            Some(data::Object::Buffer(b)) => Some(b),
            _ => None,
        }
    }
    /// BUFFER's text, which a unibyte buffer does not have.
    pub(super) fn ts_text(&self, buffer: Value) -> R<&crate::text::Text> {
        self.ts_buffer_text(buffer).ok_or_else(needs_multibyte)
    }
    pub(super) fn ts_text_mut(&mut self, buffer: Value) -> R<&mut crate::text::Text> {
        match self.vm.objects.entry_mut(buffer.object_index_if().ok_or_else(needs_multibyte)?) {
            data::Object::Buffer(b) => Ok(b),
            _ => Err(needs_multibyte()),
        }
    }
    pub(super) fn ts_base(&self, buffer: Value) -> Value {
        match self.vm.object_if(buffer) {
            Some(data::Object::Buffer(b)) if b.base != Value::NIL => b.base,
            _ => buffer,
        }
    }
    /// BUFFER, or the current buffer when nil, checked.
    pub(super) fn ts_buffer_arg(&mut self, buffer: Value) -> R<Value> {
        let buffer = if buffer == Value::NIL { self.current_buffer()? } else { buffer };
        match self.vm.object_if(buffer) {
            Some(data::Object::Buffer(_)) => Ok(buffer),
            // A unibyte buffer's text is not a rope: Romacs parses multibyte
            // buffers only (VM2-TREESIT-RUNTIME).
            Some(data::Object::ByteBuffer(_)) => Err(needs_multibyte()),
            _ => Err(Fault::Wrong("bufferp", buffer)),
        }
    }
    pub(super) fn ts_region(&self, buffer: Value) -> R<Region> {
        let (begv_byte, zv_byte) = ts::visible_bytes(self.ts_text(buffer)?);
        Ok(Region { begv_byte, zv_byte })
    }
    /// `BUF_BYTEPOS_TO_CHARPOS` for a 1-based byte. A node can start or end
    /// inside a raw byte: a grammar takes a backslash and one byte after it.
    pub(super) fn ts_char(&self, buffer: Value, byte: i64) -> R<i64> {
        let text = self.ts_text(buffer)?;
        let byte = ts::zero_based(byte).min(text.len_bytes());
        Ok(text.char_holding(ByteOffset(byte)).position())
    }
    /// `BUF_CHARPOS_TO_BYTEPOS` for a 1-based character.
    pub(super) fn ts_byte(&self, buffer: Value, pos: i64) -> R<i64> {
        let text = self.ts_text(buffer)?;
        let pos = ts::zero_based(pos).min(text.len_chars());
        Ok(text.byte_of_char(CharOffset(pos)).map_or(1, ts::byte_position))
    }
    /// `ts_position` + `ts_byte` in one buffer lookup.
    pub(super) fn ts_position_byte(&mut self, pos: Value, buffer: Value) -> R<i64> {
        Ok(self.ts_position_bytes(pos, pos, buffer)?.0)
    }
    /// Validate BEG and END and convert both to 1-based bytes in one buffer lookup.
    pub(super) fn ts_position_bytes(&mut self, beg: Value, end: Value, buffer: Value) -> R<(i64, i64)> {
        let b = self.fixnum_or_marker(beg)?;
        let e = if beg == end { b } else { self.fixnum_or_marker(end)? };
        let text = self.ts_text(buffer)?;
        let a = text.accessible();
        let begv = if a.start.0 == 0 { 1 } else { text.char_of_byte(a.start).map_or(1, CharOffset::position) };
        let zv = if a.end.0 == text.len_bytes() { CharOffset(text.len_chars()).position() } else { text.char_of_byte(a.end).map_or(1, CharOffset::position) };
        if b < begv || b > zv { return Err(Fault::Range1(beg)); }
        if e < begv || e > zv { return Err(Fault::Range1(end)); }
        let byte = |position| text.byte_of_char(CharOffset(ts::zero_based(position))).map_or(1, ts::byte_position);
        let start = byte(b);
        Ok((start, if b == e { start } else { byte(e) }))
    }
    /// `treesit_check_position`: POS, an integer or marker, within BUFFER's
    /// accessible region.
    pub(super) fn ts_position(&mut self, pos: Value, buffer: Value) -> R<i64> {
        let n = self.fixnum_or_marker(pos)?;
        let region = self.ts_region(buffer)?;
        let (begv, zv) = (self.ts_char(buffer, region.begv_byte)?, self.ts_char(buffer, region.zv_byte)?);
        if n < begv || n > zv { return Err(Fault::Range1(pos)); }
        Ok(n)
    }
    /// `treesit_check_buffer_size`.
    pub(super) fn ts_check_size(&mut self, buffer: Value) -> R<()> {
        let bytes = self.ts_buffer_text(buffer).map_or(0, |t| t.len_bytes());
        if bytes > u32::MAX as usize {
            return Err(self.ts_message("treesit-buffer-too-large", "Buffer size cannot be larger than 4GB", &[Value::expect_fixnum(bytes)]));
        }
        Ok(())
    }
    /// The linecol caches (BEGV, POINT, ZV) of BUFFER.
    pub(super) fn ts_linecols(&self, buffer: Value) -> [Linecol; 3] {
        self.ts_buffer_text(buffer).map_or([ts::EMPTY_LINECOL; 3], |t| t.ts_linecols)
    }
}
