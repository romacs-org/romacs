//! character.c's column widths: `CHARACTER_WIDTH` (buffer.h) over
//! `char-width-table`, `tab-width` and `ctl-arrow`, and `char_width`'s
//! display-table glyph sum.
use super::{Fault, Leaf, Value};
use crate::width_rule::{WidthCache, WidthRule};

/// Characters between two polls.
const POLL: usize = super::quit_poll::POLL_STEPS as usize;

/// disptab.h `DISP_TABLE_EXTRA_SLOTS` (`BOX_DOUBLE_UP_LEFT` + 1).
const DISP_TABLE_EXTRA_SLOTS: usize = 18;

/// What a text's columns depend on besides the text, the current buffer's
/// settings, read once.
pub(crate) struct Ruler {
    display: Option<Value>,
    rule: WidthRule,
    /// `composition-function-table`, for a text it can match.
    compositions: Option<Value>,
}

impl Ruler {
    /// Whether every printable ASCII character takes one column.
    pub(crate) fn plain_ascii(&self) -> bool { self.display.is_none() }
}

/// Bounded 4-character lookahead window for `composition-function-table`
/// (`PREV-CHARS` in `0..=3`), storing `(code, byte_offset, has_rules)`.
struct CharWindow {
    slots: [(u32, usize, bool); 4],
    len: usize,
    next_byte: usize,
    multibyte: bool,
}

impl CharWindow {
    const fn new(start_byte: usize, multibyte: bool) -> Self {
        Self { slots: [(0, 0, false); 4], len: 0, next_byte: start_byte, multibyte }
    }

    #[inline]
    fn any_rules(&self) -> bool {
        self.slots[..self.len].iter().any(|slot| slot.2)
    }

    #[inline]
    fn pop_front(&mut self) {
        self.slots.copy_within(1..self.len, 0);
        self.len -= 1;
    }

    fn advance(&mut self, span: usize, end_byte: usize) {
        if span < self.len {
            self.slots.copy_within(span..self.len, 0);
            self.len -= span;
        } else {
            self.len = 0;
            self.next_byte = end_byte;
        }
    }

    #[inline]
    fn refill(&mut self, bytes: &[u8], reader: &crate::char_table::TableReader<'_>) -> std::result::Result<(), Fault> {
        while self.len < 4 && self.next_byte < bytes.len() {
            let start = self.next_byte;
            let (code, width) = decode_at(bytes, start, self.multibyte);
            let has_rules = reader.get(code).map_err(Fault::Error)? != Value::NIL;
            self.slots[self.len] = (code, start, has_rules);
            self.len += 1;
            self.next_byte += width;
        }
        Ok(())
    }
}

#[inline]
fn decode_at(bytes: &[u8], pos: usize, multibyte: bool) -> (u32, usize) {
    let lead = bytes[pos];
    if !multibyte || lead < 0x80 {
        (u32::from(lead), 1)
    } else {
        crate::lstring::string_char(&bytes[pos..])
    }
}

impl Leaf<'_> {
    /// The ruler of a text, which holds a character beyond ASCII if WIDE.
    pub(crate) fn ruler(&mut self, wide: bool) -> std::result::Result<Ruler, Fault> {
        Ok(Ruler {
            display: self.character_glyphs()?,
            rule: self.vm.width_rule().map_err(Fault::Error)?,
            compositions: if wide { self.composition_table()? } else { None },
        })
    }
    /// `buffer_display_table` (indent.c): the buffer's `buffer-display-table`,
    /// else `standard-display-table`, when it is a display table.
    pub(super) fn display_table(&mut self) -> std::result::Result<Option<Value>, Fault> {
        use crate::known::Known;
        for name in [Known::BufferDisplayTable, Known::StandardDisplayTable] {
            let symbol = self.known_symbol(name);
            let Some(table) = self.variable_value(symbol)? else { continue };
            let purpose = self.known_symbol(Known::DisplayTable);
            if let Some(crate::data::Object::CharTable(t)) = self.vm.object_if(table)
                && t.purpose() == purpose && t.extras().len() == DISP_TABLE_EXTRA_SLOTS {
                return Ok(Some(table));
            }
        }
        Ok(None)
    }
    /// The display table, when it shows any character as other glyphs. One
    /// that only names the ellipsis or another extra slot costs its buffer's
    /// text nothing.
    pub(super) fn character_glyphs(&mut self) -> std::result::Result<Option<Value>, Fault> {
        Ok(self.display_table()?.filter(|&table| match self.vm.object_if(table) {
            Some(crate::data::Object::CharTable(t)) => t.parent() != Value::NIL || !t.all_nil(),
            _ => false,
        }))
    }
    /// `GLYPH_CODE_CHAR`: pairs carry a character and a face ID, packed
    /// codes put the face above the character's low 22 bits.
    pub(super) fn glyph_char(&self, glyph: Value) -> Option<u32> {
        let c = match self.pair(glyph) {
            Some((c, face)) => {
                if face.integer_value()? < 0 { return None; }
                c.integer_value().filter(|c| (0..=0x3f_ff_ff).contains(c))?
            }
            None => glyph.integer_value().filter(|&g| g >= 0)? & 0x3f_ff_ff,
        };
        u32::try_from(c).ok()
    }

    #[inline]
    fn char_width_in(&mut self, c: u32, ruler: &Ruler, cache: &mut WidthCache) -> std::result::Result<usize, Fault> {
        match ruler.display {
            Some(table) => self.glyphs_width(c, table, &ruler.rule, cache),
            None => Ok(cache.width(&ruler.rule, c)),
        }
    }
    /// `char_width` under display TABLE, whose vector entry is the sum of its
    /// glyphs' widths (a glyph code's character, or a character).
    fn glyphs_width(
        &mut self,
        c: u32,
        table: Value,
        rule: &WidthRule,
        cache: &mut WidthCache,
    ) -> std::result::Result<usize, Fault> {
        let entry = self.vm.char_table_get(table, c as usize).map_err(Fault::Error)?;
        let (mut width, mut start) = (0, 0);
        while let Some(glyphs) = self.vector_slots(entry) {
            let end = glyphs.len().min(start + POLL);
            for &glyph in &glyphs[start..end] {
                if let Some(code) = self.glyph_char(glyph) {
                    width += cache.width(rule, code);
                }
            }
            if end == glyphs.len() { return Ok(width); }
            self.native_poll()?;
            start = end;
        }
        Ok(cache.width(rule, c))
    }
    pub(crate) fn char_width(&mut self, c: u32) -> super::super::Out {
        let ruler = self.ruler(false)?;
        let mut cache = WidthCache::EMPTY;
        Value::integer(self.char_width_in(c, &ruler, &mut cache)?).map_err(Fault::Error)
    }
    /// `lisp_string_width` over characters FROM..TO. A unibyte string's
    /// characters are its bytes, as GNU reads them.
    pub(crate) fn string_width(&mut self, string: Value, from: usize, to: usize) -> super::super::Out {
        if from < to {
            let composition = self.intern("composition");
            let end = Value::integer(to).map_err(Fault::Error)?;
            let start = Value::integer(from).map_err(Fault::Error)?;
            if self.vm.property_textget(string, crate::coordinates::text_count(from), composition)? != Value::NIL
                || self.vm.next_single_property_change_values(start, composition, string, end)? != end {
                return Err(Fault::Error("string-width of composed text (the `composition' property) is not implemented".into()));
            }
        }
        self.uncomposed_width(string, from, to)
    }
    /// `string_width` with any `composition` property left unread: the
    /// characters' own widths, as the display draws composed text.
    pub(crate) fn uncomposed_width(&mut self, string: Value, from: usize, to: usize) -> super::super::Out {
        // GNU's `multibyte': fewer characters than bytes, a string holding a
        // character beyond ASCII, the only kind find_automatic_composition reads.
        let whole = self.vm.str_view(string).ok_or_else(|| Fault::Wrong("stringp", string))?;
        let wide = whole.multibyte && whole.chars < whole.bytes.len();
        let single_byte = whole.chars == whole.bytes.len();
        let ruler = self.ruler(wide && from < to)?;
        if from >= to {
            return Value::integer(0).map_err(Fault::Error);
        }
        let width = if single_byte {
            self.bytes_width(string, from, to, &ruler)?
        } else {
            self.ruled_width(string, from, to, &ruler)?
        };
        Value::integer(width).map_err(Fault::Error)
    }

    fn width_bytes(&self, string: Value) -> std::result::Result<&[u8], Fault> {
        Ok(self.vm.str_view(string).ok_or_else(|| Fault::Wrong("stringp", string))?.bytes)
    }

    fn string_byte_at(&self, string: Value, from: usize) -> std::result::Result<usize, Fault> {
        if from == 0 {
            return Ok(0);
        }
        let total = self.width_bytes(string)?.len();
        let tail = self.vm.str_view_from(string, from)
            .ok_or_else(|| Fault::Wrong("stringp", string))?
            .bytes
            .len();
        Ok(total - tail)
    }

    /// Chunked width of a 1-byte-per-character string (pure ASCII or unibyte).
    fn bytes_width(&mut self, string: Value, from: usize, to: usize, ruler: &Ruler) -> std::result::Result<usize, Fault> {
        let mut width = 0usize;
        let mut cache = WidthCache::EMPTY;
        let mut at = from;
        while at < to {
            if at > from { self.native_poll()?; }
            let end = to.min(at + POLL);
            if let Some(table) = ruler.display {
                width += self.display_bytes_width(string, at..end, table, &ruler.rule, &mut cache)?;
            } else {
                let part = &self.width_bytes(string)?[at..end];
                if part.iter().all(|&byte| matches!(byte, b' '..=b'~')) {
                    width += part.len();
                } else {
                    for &byte in part {
                        width += cache.width(&ruler.rule, u32::from(byte));
                    }
                }
            }
            at = end;
        }
        Ok(width)
    }

    fn display_bytes_width(
        &mut self,
        string: Value,
        range: std::ops::Range<usize>,
        table: Value,
        rule: &WidthRule,
        cache: &mut WidthCache,
    ) -> std::result::Result<usize, Fault> {
        let (mut width, mut pos) = (0usize, range.start);
        let mut buf = [0u8; 256];
        while pos < range.end {
            let len = {
                let slice = &self.width_bytes(string)?[pos..range.end];
                let len = slice.len().min(buf.len());
                buf[..len].copy_from_slice(&slice[..len]);
                len
            };
            for &byte in &buf[..len] {
                width += self.glyphs_width(u32::from(byte), table, rule, cache)?;
            }
            pos += len;
        }
        Ok(width)
    }

    fn ruled_width(&mut self, string: Value, from: usize, to: usize, ruler: &Ruler) -> std::result::Result<usize, Fault> {
        if let Some(table) = ruler.compositions {
            self.composed_width(string, from, to, ruler, table)
        } else {
            self.multibyte_width(string, from, to, ruler)
        }
    }

    /// Streaming width for multibyte text without `composition-function-table`.
    fn multibyte_width(&mut self, string: Value, from: usize, to: usize, ruler: &Ruler) -> std::result::Result<usize, Fault> {
        let mut byte_pos = self.string_byte_at(string, from)?;
        let (mut width, mut remaining) = (0usize, to - from);
        let mut cache = WidthCache::EMPTY;
        while remaining > 0 {
            if remaining < to - from { self.native_poll()?; }
            let take = remaining.min(POLL);
            let (chunk_width, next_byte) = self.multibyte_chunk_width(string, byte_pos, take, ruler, &mut cache)?;
            width += chunk_width;
            byte_pos = next_byte;
            remaining -= take;
        }
        Ok(width)
    }

    fn multibyte_chunk_width(
        &mut self,
        string: Value,
        byte_pos: usize,
        count: usize,
        ruler: &Ruler,
        cache: &mut WidthCache,
    ) -> std::result::Result<(usize, usize), Fault> {
        let (mut width, mut pos) = (0usize, byte_pos);
        if let Some(table) = ruler.display {
            let mut rem = count;
            let mut buf = [0u32; 256];
            while rem > 0 {
                let batch = rem.min(buf.len());
                {
                    let bytes = self.width_bytes(string)?;
                    for slot in &mut buf[..batch] {
                        let (code, len) = decode_at(bytes, pos, true);
                        *slot = code;
                        pos += len;
                    }
                }
                for &code in &buf[..batch] {
                    width += self.glyphs_width(code, table, &ruler.rule, cache)?;
                }
                rem -= batch;
            }
            return Ok((width, pos));
        }
        let bytes = self.width_bytes(string)?;
        for _ in 0..count {
            let lead = bytes[pos];
            if lead < 0x80 {
                width += ruler.rule.ascii_width(lead);
                pos += 1;
            } else {
                let (code, len) = crate::lstring::string_char(&bytes[pos..]);
                width += cache.width(&ruler.rule, code);
                pos += len;
            }
        }
        Ok((width, pos))
    }

    /// Streaming width with `composition-function-table` using a 4-char window.
    fn composed_width(
        &mut self,
        string: Value,
        from: usize,
        to: usize,
        ruler: &Ruler,
        table: Value,
    ) -> std::result::Result<usize, Fault> {
        self.vm.flatten_table(table);
        let multibyte = self.vm.str_view(string).ok_or_else(|| Fault::Wrong("stringp", string))?.multibyte;
        let mut window = CharWindow::new(self.string_byte_at(string, from)?, multibyte);
        let mut cache = WidthCache::EMPTY;
        let (mut width, mut char_idx, mut next_poll) = (0usize, from, from + POLL);
        while char_idx < to {
            if char_idx >= next_poll {
                next_poll = char_idx + POLL;
                self.native_poll()?;
            }
            let stop = to.min(next_poll);
            if ruler.display.is_none() {
                let bytes = self.width_bytes(string)?;
                let reader = self.vm.char_table_reader(table);
                while char_idx < stop {
                    window.refill(bytes, &reader)?;
                    if window.any_rules() { break; }
                    width += cache.width(&ruler.rule, window.slots[0].0);
                    window.pop_front();
                    char_idx += 1;
                }
                if char_idx >= stop { continue; }
            } else {
                let bytes = self.width_bytes(string)?;
                let reader = self.vm.char_table_reader(table);
                window.refill(bytes, &reader)?;
            }
            if window.any_rules()
                && let Some((abs_end, emoji)) = self.composition_at(table, string, &window.slots[..window.len], char_idx)?
            {
                width += self.apply_composition(string, &mut window, abs_end - char_idx, emoji, abs_end >= to, ruler, &mut cache)?;
                char_idx = abs_end;
                continue;
            }
            width += self.char_width_in(window.slots[0].0, ruler, &mut cache)?;
            window.pop_front();
            char_idx += 1;
        }
        Ok(width)
    }

    #[expect(clippy::too_many_arguments, reason = "internal composition-span helper keeps state on the stack")]
    fn apply_composition(
        &mut self,
        string: Value,
        window: &mut CharWindow,
        span: usize,
        emoji: bool,
        at_end: bool,
        ruler: &Ruler,
        cache: &mut WidthCache,
    ) -> std::result::Result<usize, Fault> {
        if emoji {
            if !at_end {
                let end_byte = if span <= window.len {
                    window.next_byte
                } else {
                    self.skip_chars(string, window.next_byte, span - window.len, window.multibyte)?
                };
                window.advance(span, end_byte);
            }
            return Ok(2);
        }
        let (run_width, end_byte) = self.sum_span_width(string, window.slots[0].1, span, window.multibyte, ruler, cache)?;
        if !at_end {
            window.advance(span, end_byte);
        }
        Ok(run_width)
    }

    fn sum_span_width(
        &mut self,
        string: Value,
        start_byte: usize,
        span: usize,
        multibyte: bool,
        ruler: &Ruler,
        cache: &mut WidthCache,
    ) -> std::result::Result<(usize, usize), Fault> {
        let (mut width, mut pos, mut rem) = (0usize, start_byte, span);
        while rem > 0 {
            if rem < span { self.native_poll()?; }
            let take = rem.min(POLL);
            if multibyte {
                let (part, next) = self.multibyte_chunk_width(string, pos, take, ruler, cache)?;
                width += part;
                pos = next;
            } else {
                width += self.bytes_width(string, pos, pos + take, ruler)?;
                pos += take;
            }
            rem -= take;
        }
        Ok((width, pos))
    }

    fn skip_chars(&mut self, string: Value, start_byte: usize, count: usize, multibyte: bool) -> std::result::Result<usize, Fault> {
        if !multibyte {
            return Ok(start_byte + count);
        }
        let (mut pos, mut rem) = (start_byte, count);
        while rem > 0 {
            if rem < count { self.native_poll()?; }
            let take = rem.min(POLL);
            let bytes = self.width_bytes(string)?;
            for _ in 0..take {
                let (_, len) = decode_at(bytes, pos, true);
                pos += len;
            }
            rem -= take;
        }
        Ok(pos)
    }

    /// How many characters the bytes RANGE of STRING hold, and the columns
    /// they take with nothing around them.
    pub(crate) fn isolated_width(&mut self, string: Value, range: std::ops::Range<usize>, ruler: &Ruler)
        -> std::result::Result<(usize, usize), Fault> {
        if let Some(table) = ruler.compositions {
            self.vm.flatten_table(table);
        }
        let mut cache = WidthCache::EMPTY;
        let (mut at, mut chars, mut width, mut composed) = (range.start, 0, 0, false);
        while at < range.end {
            if chars % POLL == POLL - 1 { self.native_poll()?; }
            let view = self.vm.str_view(string).ok_or_else(|| Fault::Wrong("stringp", string))?;
            let (c, bytes) = decode_at(view.bytes, at, view.multibyte);
            if let Some(table) = ruler.compositions.filter(|_| bytes > 1) {
                composed |= self.vm.char_table_reader(table).get(c).map_err(Fault::Error)? != Value::NIL;
            }
            width += self.char_width_in(c, ruler, &mut cache)?;
            at += bytes;
            chars += 1;
        }
        // Only a rule of `composition-function-table' makes them other than their sum.
        if composed {
            let bytes = self.vm.str_view(string).map_or(Vec::new(), |view| view.bytes[range].to_vec());
            let alone = self.make_string(bytes, true);
            width = self.ruled_width(alone, 0, chars, ruler)?;
        }
        Ok((chars, width))
    }

    /// `composition-function-table`, when it is a non-empty char-table.
    pub(super) fn composition_table(&mut self) -> std::result::Result<Option<Value>, Fault> {
        let symbol = self.intern("composition-function-table");
        let Some(table) = self.variable_value(symbol)? else { return Ok(None) };
        Ok(matches!(
            self.vm.object_if(table),
            Some(crate::data::Object::CharTable(t)) if t.parent() != Value::NIL || !t.all_nil()
        ).then_some(table))
    }

    /// `find_automatic_composition` at character AT of STRING, whose
    /// lookahead window is WINDOW: the first rule of TABLE for the character
    /// PREV-CHARS after AT, its PREV-CHARS that, whose regexp matches at AT
    /// (nil: that character alone) with a positive length. Returns its
    /// absolute end character index and whether its function is
    /// `compose-gstring-and-emoji`.
    fn composition_at(
        &mut self,
        table: Value,
        string: Value,
        window: &[(u32, usize, bool)],
        at: usize,
    ) -> std::result::Result<Option<(usize, bool)>, Fault> {
        for (k, &(code, _, has_rules)) in window.iter().enumerate() {
            if !has_rules { continue; }
            let mut rules = self.vm.char_table_reader(table).get(code).map_err(Fault::Error)?;
            let mut steps = crate::quit::Steps::default();
            while let Some((item, rest)) = self.pair(rules) {
                if steps.tick() { self.native_poll()?; }
                rules = rest;
                let Some(&[pattern, previous, function]) = self.vector_slots(item) else { continue };
                if previous.index_value() != Some(k) { continue; }
                let end = if pattern == Value::NIL {
                    Some(at + 1)
                } else if self.is_readable_string(pattern) {
                    self.vm.string_looking_at(string, pattern, at, window[0].1)?
                        .filter(|&end| end > at)
                } else {
                    None
                };
                if let Some(end) = end {
                    let emoji = self.obarray_lookup("compose-gstring-and-emoji");
                    return Ok(Some((end, emoji == Some(function))));
                }
            }
        }
        Ok(None)
    }
}

#[cfg(test)]
mod tests {
    use super::{Fault, Leaf, POLL, Value};
    use crate::prim::leaf::display_elements::{Method, Shape, Source, View};
    use crate::quit::QuitSignal;
    use std::sync::Arc;

    /// Looking up the emoji function must not create it. Only the interned
    /// function makes a matching composition two columns wide.
    #[test]
    fn width_observes_emoji_function_identity_without_interning_it() -> crate::Result<()> {
        let mut vm = crate::Vm::new();
        let source = r#"(let ((name "compose-gstring-and-emoji")
                             (composition-function-table (make-char-table nil)))
          (list (intern-soft name)
                (string-width "é")
                (intern-soft name)
                (progn (aset composition-function-table ?é (list (vector nil 0 (make-symbol name))))
                       (string-width "é"))
                (intern-soft name)
                (progn (aset composition-function-table ?é (list (vector nil 0 (intern name))))
                       (string-width "é"))))"#;
        let widths = vm.eval_source_raw(source)?;
        assert_eq!(vm.display(widths)?, "(nil 1 nil 1 nil 2)");
        Ok(())
    }

    #[test]
    fn display_table_glyphs_are_decoded_for_columns_and_display() -> crate::Result<()> {
        let mut vm = crate::Vm::new();
        let widths = vm.eval_source_raw(r#"(progn
            (put 'display-table 'char-table-extra-slots 18)
            (setq buffer-display-table (make-char-table 'display-table nil))
            (aset buffer-display-table 88 [#x400041 (66 . 0) -1 (100 . -1)])
            (insert "X")
            (list (char-width 88) (string-width "X")))"#)?;
        // Invalid glyphs contribute no width. Display substitutes a space for each.
        assert_eq!(vm.display(widths)?, "(2 2)");
        let mut leaf = Leaf::new(&mut vm);
        let view = View {
            window: Value::NIL, buffer: leaf.current_buffer().map_err(|_| "current buffer")?,
            begv: 1, zv: 2, column: 1, font_width: 1, box_width: 80, left_margin: 0, right_margin: 0,
        };
        let mut source = Source::new(&mut leaf, view, 1).map_err(|_| "display source")?;
        for (index, code) in [65, 66, 32, 32].into_iter().enumerate() {
            let item = source.slot(index).map_err(|_| "display slot")?.ok_or("missing glyph")?;
            assert_eq!(item.method, Method::Vector);
            assert_eq!(item.shape, Shape::Glyph(code));
        }
        Ok(())
    }

    #[test]
    fn streaming_width_handles_long_ascii_unibyte_multibyte_bounds_and_parents() -> crate::Result<()> {
        let mut vm = crate::Vm::new();
        let out = vm.eval_source_raw(
            r#"(let* ((parent (make-char-table nil))
                      (child (make-char-table nil))
                      (char-width-table child)
                      (tab-width 4)
                      (ctl-arrow nil))
                 (set-char-table-parent child parent)
                 (set-char-table-range parent '(#x4e00 . #x9fff) 2)
                 (set-char-table-range parent '(#x0300 . #x036f) 0)
                 (set-char-table-range parent '(#x1f600 . #x1f64f) 2)
                 (aset child ?字 3)
                 (let ((long-ascii (string-to-multibyte (make-string 10000 ?a)))
                       (long-ctl (string-to-multibyte (concat (make-string 4096 ?a) "\t\n\x01" (make-string 4096 ?b))))
                       (long-uni (concat (string-as-unibyte (make-string 4096 ?a)) (unibyte-string 200 255)))
                       (long-multi (concat (make-string 4095 ?a) "界字e\u0301😀" (make-string 4095 ?b))))
                   (list
                     (string-width long-ascii)
                     (string-width long-ascii 500 9500)
                     (string-width long-ctl)
                     (string-width long-uni)
                     (string-width long-multi)
                     (string-width long-multi 4094 4100))))"#,
        )?;
        // long-ascii: 10000; slice: 9000
        // long-ctl: 4096 + 4(\t) + 0(\n) + 4(\x01 under ctl-arrow nil) + 4096 = 8200
        // long-uni: 4096 + 1 + 1 = 4098 (unibyte bytes 200,255 default to 1)
        // long-multi: 4095 + 2(界) + 3(字) + 1(e) + 0(\u0301) + 2(😀) + 4095 = 8198
        // slice 4094..4100: a(1) + 界(2) + 字(3) + e(1) + \u0301(0) + 😀(2) = 9
        assert_eq!(vm.display(out)?, "(10000 9000 8200 4098 8198 9)");
        Ok(())
    }

    #[test]
    fn streaming_width_composition_lookahead_crosses_chunk_and_to_boundaries() -> crate::Result<()> {
        let mut vm = crate::Vm::new();
        let out = vm.eval_source_raw(
            r#"(let ((composition-function-table (make-char-table nil))
                     (char-width-table (make-char-table nil)))
                 (set-char-table-range char-width-table '(#x4e00 . #x9fff) 2)
                 ;; ASCII base char at index k-1 followed by combining mark #x0301 (previous = 1)
                 ;; and a 3-char lookahead rule on #x0302 (previous = 3).
                 (aset composition-function-table #x0301
                       (list (vector "a\u0301+" 1 'compose-gstring-and-emoji)))
                 (aset composition-function-table #x0302
                       (list (vector "xyz\u0302" 3 'compose-gstring-and-emoji)))
                 (aset composition-function-table #x0303
                       (list (vector "w\u0303界" 1 'compose-gstring-for-terminal)))
                 (let ((cross-chunk (concat (make-string 1023 ?b) "a\u0301\u0301" (make-string 10 ?c)))
                       (cross-4k (concat (make-string 4095 ?b) "a\u0301\u0301" (make-string 10 ?c)))
                       (look3 (concat (make-string 1022 ?d) "xyz\u0302" "e"))
                       (past-to "w\u0303界q")
                       (emoji-past-to "a\u0301\u0301q"))
                   (list
                     ;; 1023 + 2(emoji for a\u0301\u0301) + 10 = 1035
                     (string-width cross-chunk)
                     ;; 4095 + 2(emoji for a\u0301\u0301) + 10 = 4107
                     (string-width cross-4k)
                     ;; 1022 + 2(emoji for xyz\u0302) + 1 = 1025
                     (string-width look3)
                     ;; to=1 stops after 'w', but composition matches "w\u0303界" (past to!)
                     ;; non-emoji sums char widths of w(1) + \u0303(1) + 界(2) = 4
                     (string-width past-to 0 1)
                     ;; to=1 stops after 'a', emoji composition matches past to -> 2
                     (string-width emoji-past-to 0 1))))"#,
        )?;
        assert_eq!(vm.display(out)?, "(1035 4107 1025 4 2)");
        Ok(())
    }

    #[test]
    fn streaming_width_honors_quit_signal_across_all_paths() -> crate::Result<()> {
        let mut vm = crate::Vm::new();
        let signal = Arc::new(QuitSignal::new());
        vm.share_quit_signal(signal.clone());
        vm.enter_busy();
        let quit = vm.intern("quit");

        let ascii = vm.make_lisp_string(vec![b'a'; POLL * 2 + 5], true);
        let multi = vm.make_lisp_string("界".repeat(POLL * 2 + 5).into_bytes(), true);
        let ascii_len = vm.str_view(ascii).ok_or("ascii")?.chars;
        let multi_len = vm.str_view(multi).ok_or("multi")?.chars;

        // 1. >4 KiB ASCII path
        assert!(signal.interrupt());
        let res = Leaf::new(&mut vm).quittable(|cx| cx.string_width(ascii, 0, ascii_len));
        assert!(matches!(res, Err(Fault::Signal(sym, _)) if sym == quit), "ASCII quit");
        vm.mutator.quit_ends();

        // 2. >4 KiB multibyte without composition table
        assert!(signal.interrupt());
        let res = Leaf::new(&mut vm).quittable(|cx| cx.string_width(multi, 0, multi_len));
        assert!(matches!(res, Err(Fault::Signal(sym, _)) if sym == quit), "multibyte quit");
        vm.mutator.quit_ends();

        // 3. >4 KiB multibyte with composition table active
        vm.eval_source_raw(
            r#"(progn (setq composition-function-table (make-char-table nil))
                      (aset composition-function-table #x0301 (list (vector ".\\c^+" 1 'compose-gstring-for-terminal))))"#,
        )?;
        assert!(signal.interrupt());
        let res = Leaf::new(&mut vm).quittable(|cx| cx.string_width(multi, 0, multi_len));
        assert!(matches!(res, Err(Fault::Signal(sym, _)) if sym == quit), "composed quit");
        vm.mutator.quit_ends();
        Ok(())
    }
}
