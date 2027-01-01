//! ISO-2022 invocation and designation, Mule leading bytes, Shift-JIS and Big5.
use super::{
    CHUNK, CodingToken, DESIGNATE_AT_BOL, DESIGNATION, Designation, EncodeFrom, FULL_SUPPORT, Fault, INIT_AT_BOL, IsoState,
    LONG_FORM, LOCKING_SHIFT, Leaf, Pass, RESET_AT_CNTL, RESET_AT_EOL, REVISION, SAFE, SEVEN_BITS,
    SINGLE_SHIFT, USE_OLDJIS, USE_ROMAN, Value,
};

use super::super::coding::CharsetRun;
use crate::coordinates::ByteOffset;

/// Source positions count a DOS CRLF as one character. Lookahead at the
/// beginning of a line walks a copy of the same cursor.
#[derive(Clone, Copy)]
struct IsoCursor<'a> {
    runs: &'a [CharsetRun],
    position: usize,
    mode: usize,
}

impl IsoCursor<'_> {
    fn advance(&mut self, token: CodingToken) -> Option<usize> {
        let at = self.position;
        if self.mode != 1 || !matches!(token, CodingToken::Byte(b'\n')) { self.position += 1; }
        while let Some(&(start, end, id)) = self.runs.first() {
            if at < end { return (at >= start).then_some(id); }
            self.runs = &self.runs[1..];
        }
        None
    }
}

impl Leaf<'_> {
    /// Clip to the source before converting absolute store bytes to relative
    /// character indices. A retry builds the same runs with a fresh cursor.
    fn iso_source_runs(
        &self, from: EncodeFrom, iso: &IsoState, list: &[usize], pass: &mut Pass,
    ) -> Result<Vec<CharsetRun>, Fault> {
        let Some(key) = self.vm.property_key("charset").map(crate::store_val::store_key) else { return Ok(Vec::new()) };
        let object = match from {
            EncodeFrom::String(string) => string,
            EncodeFrom::BufferBytes { .. } | EncodeFrom::Region { .. } => self.vm.buffer_cell(),
        };
        let Some(props) = self.vm.object_prop_runs(object).filter(|runs| runs.has_prop_key(key)) else { return Ok(Vec::new()) };
        let text = self.vm.property_text(object)?;
        let span = match from {
            EncodeFrom::String(_) => 0..usize::MAX,
            EncodeFrom::BufferBytes { start, end } => start..end,
            EncodeFrom::Region { from, to } => text.byte(from).map_err(Fault::Error)?.0..text.byte(to).map_err(Fault::Error)?.0,
        };
        let base = text.position(ByteOffset(span.start)).map_err(Fault::Error)?;
        let relative = |byte| {
            let at = text.position(ByteOffset(byte)).map_err(Fault::Error)?;
            usize::try_from(at - base).map_err(|_| Fault::Error("Invalid charset property position".into()))
        };
        let mut runs = super::Runs::default();
        let mut end = 0;
        let mut next = CHUNK;
        for (i, (range, set)) in props.iter(span).enumerate() {
            if !pass.goes_on(i, &mut next) { break; }
            let Some(prop) = set.get(key) else { continue };
            let name = self.vm.store_pool.resolve(&prop.value);
            let Some(index) = self.vm.charsets.lookup(name) else { continue };
            let id = self.vm.charsets.records[index].id();
            if self.vm.charsets.ids.get(id) != Some(&index) || !list.contains(&id) || !iso.can_reach(id) { continue; }
            let start = relative(range.start)?;
            if start != end { runs.end(end); }
            runs.record(start, id);
            end = relative(range.end)?;
        }
        Ok(runs.finish(end))
    }

    /// coding.c `encode_coding_iso_2022` over TOKENS whose line ends
    /// `consume_chars` already converted (mode 2: CR ends a line).
    pub(in crate::prim::leaf) fn coding_encode_iso_2022(
        &mut self, attrs: Value, tokens: &[CodingToken], from: EncodeFrom, mode: usize, pass: &mut Pass,
    ) -> Result<Vec<u8>, Fault> {
        let mut iso = self.iso_state(attrs)?;
        let flags = iso.flags;
        let ascii = self.named_charset_id("ascii")?;
        let list: Vec<usize> = if flags & FULL_SUPPORT != 0 {
            self.vm.charsets.iso_list.clone()
        } else {
            self.coding_charset_ids(attrs)?
        };
        let runs = self.iso_source_runs(from, &iso, &list, pass)?;
        let mut cursor = IsoCursor { runs: &runs, position: 0, mode };
        let ascii_compatible = self.vector_get(attrs, Value::expect_fixnum(5))? != Value::NIL && flags & (DESIGNATION | LOCKING_SHIFT) == 0;
        let default = self.coding_replacement(attrs)?;
        let mut out = Vec::with_capacity(tokens.len());
        let mut bol_designation = flags & DESIGNATE_AT_BOL != 0;
        let mut next = CHUNK;
        for (at, &token) in tokens.iter().enumerate() {
            if !pass.goes_on(at, &mut next) { break }
            if bol_designation {
                self.iso_designate_at_bol(&mut iso, &list, &tokens[at..], cursor, &mut out, pass)?;
                bol_designation = false;
            }
            let preferred = cursor.advance(token);
            let c = match token {
                CodingToken::Byte(b) if b >= 128 => { out.push(b); continue }
                CodingToken::Byte(b) => u32::from(b),
                CodingToken::Character(c) => c,
            };
            if let Ok(byte @ ..=127) = u8::try_from(c)
                && (byte.is_ascii_control() || ascii_compatible)
            {
                if byte == b'\n' || (byte == b'\r' && mode == 2) {
                    if flags & RESET_AT_EOL != 0 { self.iso_reset(&mut iso, &mut out); }
                    if flags & INIT_AT_BOL != 0 { iso.designation = iso.initial; }
                    bol_designation = flags & DESIGNATE_AT_BOL != 0;
                } else if byte.is_ascii_control() && flags & RESET_AT_CNTL != 0 {
                    self.iso_reset(&mut iso, &mut out);
                }
                out.push(byte);
            } else {
                let (id, code) = self.iso_character(&list, c, preferred, flags, (ascii, default), pass)?;
                let id = self.iso_written_charset(flags, id, ascii);
                // No reader of this system takes the escape that would announce it.
                if !iso.can_reach(id) { pass.may_substitute(c)?; }
                self.iso_encode_char(&mut iso, id, code, &mut out)?;
            }
        }
        if flags & RESET_AT_EOL != 0 { self.iso_reset(&mut iso, &mut out); }
        Ok(out)
    }

    fn iso_source_code(
        &mut self, list: &[usize], c: u32, preferred: Option<usize>,
    ) -> Result<Option<(usize, u32)>, Fault> {
        if c >= 128 && let Some(id) = preferred
            && let Some(code) = self.charset_encode(self.vm.charsets.ids[id], c)?
        {
            return Ok(Some((id, code)));
        }
        self.charset_code_in_list(list, c)
    }

    fn iso_character(
        &mut self, list: &[usize], c: u32, preferred: Option<usize>, flags: i64,
        (ascii, default): (usize, u32), pass: &Pass,
    ) -> Result<(usize, u32), Fault> {
        if c >= 128 {
            if let Some(encoded) = self.iso_source_code(list, c, preferred)? { return Ok(encoded); }
            pass.may_substitute(c)?;
        }
        let fallback = if c < 128 {
            c
        } else if flags & SAFE != 0 {
            u32::from(b'?')
        } else if let Some(encoded) = self.charset_code_in_list(list, default)? {
            return Ok(encoded);
        } else {
            default
        };
        Ok((ascii, self.charset_encode(self.vm.charsets.ids[ascii], fallback)?.unwrap_or(0)))
    }

    /// The charset `ENCODE_ISO_CHARACTER` writes for charset ID: FLAGS can
    /// ask for JIS Roman and the 1978 JIS X 0208 instead.
    fn iso_written_charset(&self, flags: i64, id: usize, ascii: usize) -> usize {
        let charsets = &self.vm.charsets;
        let other = if flags & USE_ROMAN != 0 && id == ascii {
            charsets.jis_roman
        } else if flags & USE_OLDJIS != 0 && Some(id) == charsets.jis_0208 {
            charsets.jis_1978
        } else {
            None
        };
        other.unwrap_or(id)
    }

    /// `ENCODE_ISO_CHARACTER`: designate and invoke the charset before
    /// writing the character's code.
    fn iso_encode_char(&mut self, iso: &mut IsoState, id: usize, code: u32, out: &mut Vec<u8>) -> Result<(), Fault> {
        let dimension = self.charset_record_of(id).codes.dimension;
        let bytes = code.to_be_bytes();
        let bytes = &bytes[if dimension == 1 { 3 } else { 2 }..];
        // Designation and invocation take at most two rounds.
        for _ in 0..3 {
            if iso.single_shifting {
                let seven = iso.flags & SEVEN_BITS != 0;
                out.extend(bytes.iter().map(|&b| if seven { b & 0x7F } else { b | 0x80 }));
                iso.single_shifting = false;
                return Ok(());
            } else if Some(id) == iso.invoked(0) {
                out.extend(bytes.iter().map(|&b| b & 0x7F));
                return Ok(());
            } else if Some(id) == iso.invoked(1) {
                out.extend(bytes.iter().map(|&b| b | 0x80));
                return Ok(());
            }
            self.iso_invoke_designate(iso, id, out);
        }
        Err(Fault::Error("Romacs VM ISO-2022 encoding could not invoke the character's charset".into()))
    }

    /// `encode_invocation_designation`.
    fn iso_invoke_designate(&mut self, iso: &mut IsoState, id: usize, out: &mut Vec<u8>) {
        let reg = if let Some(reg) = iso.designation.iter().position(|&d| d == Designation::Charset(id)) {
            reg
        } else {
            let reg = iso.request(id).unwrap_or(0);
            self.iso_designate(iso, id, reg, out);
            reg
        };
        if !iso.invocation.contains(&Some(reg)) {
            let seven = iso.flags & SEVEN_BITS != 0;
            match reg {
                0 => { out.push(0x0F); iso.invocation[0] = Some(0); }
                1 => { out.push(0x0E); iso.invocation[0] = Some(1); }
                2 | 3 if iso.flags & SINGLE_SHIFT != 0 => {
                    let (escape, byte) = if reg == 2 { (b'N', 0x8E) } else { (b'O', 0x8F) };
                    if seven { out.extend([0x1B, escape]); } else { out.push(byte); }
                    iso.single_shifting = true;
                }
                // GNU's locking-shift-3 also writes ESC n.
                _ => { out.extend([0x1B, b'n']); iso.invocation[0] = Some(reg); }
            }
        }
    }

    /// `ENCODE_DESIGNATION` of charset ID to register REG.
    fn iso_designate(&mut self, iso: &mut IsoState, id: usize, reg: usize, out: &mut Vec<u8>) {
        let chars96 = self.charset_chars96(id);
        let record = self.charset_record_of(id);
        let final_char = record.iso_final.unwrap_or(0xFF);
        if iso.flags & REVISION != 0 && let Some(revision) = record.iso_revision {
            out.extend([0x1B, b'&', b'@' + revision]);
        }
        out.push(0x1B);
        let (i94, i96) = (b"()*+"[reg], b",-./"[reg]);
        if record.codes.dimension == 1 {
            out.push(if chars96 { i96 } else { i94 });
        } else {
            out.push(b'$');
            if chars96 {
                out.push(i96);
            } else if iso.flags & LONG_FORM != 0 || reg != 0 || !(b'@'..=b'B').contains(&final_char) {
                out.push(i94);
            }
        }
        out.push(final_char);
        iso.designation[reg] = Designation::Charset(id);
    }

    /// `ENCODE_RESET_PLANE_AND_REGISTER`.
    fn iso_reset(&mut self, iso: &mut IsoState, out: &mut Vec<u8>) {
        if iso.invocation[0] != Some(0) { out.push(0x0F); iso.invocation[0] = Some(0); }
        for reg in 0..4 {
            if let Some(id) = iso.initial[reg].id() && iso.designation[reg] != iso.initial[reg] {
                self.iso_designate(iso, id, reg, out);
            }
        }
    }

    /// `encode_designation_at_bol`: the designations the line starting at
    /// TOKENS requests, before its first character.
    fn iso_designate_at_bol(
        &mut self, iso: &mut IsoState, list: &[usize], tokens: &[CodingToken], mut cursor: IsoCursor<'_>,
        out: &mut Vec<u8>, pass: &mut Pass,
    ) -> Result<(), Fault> {
        let mut r = [None; 4];
        let mut found = 0;
        let mut next = CHUNK;
        for (at, &token) in tokens.iter().enumerate() {
            if found >= 4 || !pass.goes_on(at, &mut next) { break }
            let c = token.character();
            if c == u32::from(b'\n') || (cursor.mode == 2 && c == u32::from(b'\r')) { break }
            let Some((id, _)) = self.iso_source_code(list, c, cursor.advance(token))? else { continue };
            if let Some(reg) = iso.request(id) && r[reg].is_none() {
                r[reg] = Some(id);
                found += 1;
            }
        }
        for (reg, id) in r.into_iter().enumerate() {
            if let Some(id) = id && iso.designation[reg] != Designation::Charset(id) { self.iso_designate(iso, id, reg, out); }
        }
        Ok(())
    }

    /// coding.c `encode_coding_emacs_mule` over line-converted TOKENS.
    pub(in crate::prim::leaf) fn coding_encode_emacs_mule(&mut self, attrs: Value, tokens: &[CodingToken], pass: &mut Pass) -> std::result::Result<Vec<u8>, Fault> {
        let list = self.vm.charsets.mule_list.clone();
        let default = self.coding_replacement(attrs)?;
        let mut out = Vec::with_capacity(tokens.len());
        let mut next = CHUNK;
        for (at, &token) in tokens.iter().enumerate() {
            if !pass.goes_on(at, &mut next) { break }
            let c = match token {
                CodingToken::Byte(b) => { out.push(b); continue }
                CodingToken::Character(c) => c,
            };
            let found = self.charset_code_in_list(&list, c)?;
            if found.is_none() { pass.may_substitute(c)?; }
            let (id, code) = if let Some(encoded) = found {
                encoded
            } else if let Ok(byte @ 0..=127) = u8::try_from(default) {
                out.push(byte);
                continue;
            } else if let Some(encoded) = self.charset_code_in_list(&list, default)? {
                encoded
            } else {
                out.push(b'?');
                continue;
            };
            let record = self.charset_record_of(id);
            // EMACS_MULE_LEADING_CODES. A redefined charset can lose its
            // Mule id but stay on the Mule list; GNU writes -1 as a byte.
            match record.mule_id {
                None => { pass.may_substitute(c)?; out.push(0xFF); }
                Some(lead @ ..0xA0) => out.push(lead),
                Some(lead @ 0xA0..0xE0) => out.extend([0x9A, lead]),
                Some(lead @ 0xE0..0xF0) => out.extend([0x9B, lead]),
                Some(lead @ 0xF0..0xF5) => out.extend([0x9C, lead]),
                Some(lead) => out.extend([0x9D, lead]),
            }
            let [_, _, high, low] = code.to_be_bytes();
            if record.codes.dimension != 1 { out.push(high | 0x80); }
            out.push(low | 0x80);
        }
        Ok(out)
    }

    /// coding.c `encode_coding_sjis` (SJIS) or `encode_coding_big5` over
    /// line-converted TOKENS; the charset list is (ROMAN KANA KANJI
    /// [KANJI2]) or (ROMAN BIG5).
    pub(in crate::prim::leaf) fn coding_encode_double(&mut self, attrs: Value, tokens: &[CodingToken], sjis: bool, pass: &mut Pass) -> std::result::Result<Vec<u8>, Fault> {
        let list = self.coding_charset_ids(attrs)?;
        let ascii_compatible = self.vector_get(attrs, Value::expect_fixnum(5))? != Value::NIL;
        let default = self.coding_replacement(attrs)?;
        let mut out = Vec::with_capacity(tokens.len());
        let mut next = CHUNK;
        for (at, &token) in tokens.iter().enumerate() {
            if !pass.goes_on(at, &mut next) { break }
            let c = match token {
                CodingToken::Byte(b) if b < 128 && ascii_compatible => { out.push(b); continue }
                CodingToken::Byte(b) if b >= 128 => { out.push(b); continue }
                CodingToken::Byte(b) => u32::from(b),
                CodingToken::Character(c) => c,
            };
            let encoded = if let Some(encoded) = self.charset_code_in_list(&list, c)? {
                Some(encoded)
            } else {
                pass.may_substitute(c)?;
                self.charset_code_in_list(&list, default)?
            };
            let Some((id, code)) = encoded else { out.push(b'?'); continue };
            let [_, _, high, low] = code.to_be_bytes();
            if sjis && Some(&id) == list.get(2) {
                out.extend(jis_to_sjis(code, false));
            } else if sjis && Some(&id) == list.get(1) {
                out.push(low | 0x80);
            } else if sjis && Some(&id) == list.get(3) {
                let c1 = code >> 8;
                if c1 == 0x21 || (0x23..=0x25).contains(&c1) || c1 == 0x28 || (0x2C..=0x2F).contains(&c1) || c1 >= 0x6E {
                    out.extend(jis_to_sjis(code, true));
                } else {
                    // Shift JIS has no codes for the other rows of plane 2.
                    pass.may_substitute(c)?;
                    out.push(low & 0x7F);
                }
            } else if !sjis && Some(&id) == list.get(1) {
                out.extend([high, low]);
            } else {
                out.push(low & 0x7F);
            }
        }
        Ok(out)
    }
}

/// coding.h `JIS_TO_SJIS`, or `JIS_TO_SJIS2` for JIS X 0213 plane 2.
fn jis_to_sjis(code: u32, plane2: bool) -> [u8; 2] {
    let (j1, j2) = (code >> 8, code & 0xFF);
    let (s1, s2) = if j1 & 1 != 0 {
        let s1 = if !plane2 { j1 / 2 + if j1 < 0x5F { 0x71 } else { 0xB1 } }
            else if j1 <= 0x25 { 0xF0 + (j1 - 0x21) / 2 }
            else if j1 <= 0x2F { 0xF3 + (j1 - 0x2D) / 2 }
            else { 0xF5 + (j1 - 0x6F) / 2 };
        (s1, j2 + if j2 >= 0x60 { 0x20 } else { 0x1F })
    } else {
        let s1 = if plane2 {
            match j1 { 0x28 => 0xF0, 0x24 => 0xF1, 0x2C => 0xF2, 0x2E => 0xF3, _ => 0xF4 + j1.wrapping_sub(0x6E) / 2 }
        } else { j1 / 2 + if j1 < 0x5F { 0x70 } else { 0xB0 } };
        (s1, j2 + 0x7E)
    };
    [s1.to_le_bytes()[0], s2.to_le_bytes()[0]]
}
