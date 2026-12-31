//! Unicode defaults with a thin, buffer-local Lisp case-table override.
use super::{Fault, Kind, Leaf, Value, Vm, data};
use crate::coordinates::CharOffset;
use crate::threaded::Escape;
use icu_casemap::CaseMapper;
pub(super) mod batch;
mod prep;

/// Committed change span `(first, last, added)` paired with any deferred fault.
pub(crate) type CasifyOutcome = (Option<(i64, i64, i64)>, Option<Fault>);

const SIGMA: u32 = 0x3a3;
const SIGMA_UTF8: [u8; 2] = [0xce, 0xa3];
const FINAL_SIGMA_UTF8: [u8; 2] = [0xcf, 0x82];

/// Flattened syntax-table handles for zero-allocation word classification.
#[derive(Clone, Copy)]
pub(crate) struct WordSyntax { table: Option<Value>, standard: Option<Value>, symbols: bool }

impl WordSyntax {
    #[inline]
    pub(crate) fn reader(self, vm: &Vm) -> WordReader<'_> {
        WordReader { vm, table: self.table.map(|t| vm.char_table_reader(t)), standard: self.standard.map(|t| vm.char_table_reader(t)), symbols: self.symbols }
    }
}

/// Borrowed syntax-table reader for casing word-boundary checks.
pub(crate) struct WordReader<'a> {
    vm: &'a Vm,
    table: Option<crate::char_table::TableReader<'a>>,
    standard: Option<crate::char_table::TableReader<'a>>,
    symbols: bool,
}

impl WordReader<'_> {
    #[inline]
    pub(crate) fn is_word(&self, code: u32) -> bool {
        use romacs_regex::SyntaxClass;
        let get = |r: Option<&crate::char_table::TableReader<'_>>| r?.get(code).ok().map(|e| self.vm.syntax_entry_class(e));
        let class = get(self.table.as_ref()).or_else(|| get(self.standard.as_ref())).unwrap_or(
            match crate::prim::prims::capitalize::word_default(code) { 1 => SyntaxClass::Word, 2 => SyntaxClass::Symbol, _ => SyntaxClass::Punctuation },
        );
        class == SyntaxClass::Word || (self.symbols && class == SyntaxClass::Symbol)
    }

    pub(crate) fn ascii_table(&self) -> [bool; 128] {
        std::array::from_fn(|i| self.is_word(u32::try_from(i).unwrap_or(0)))
    }
}

#[derive(Clone, Copy)]
struct EncodedCase { bytes: [u8; 6], len: u8, sigma_changed: bool }

fn encode_multibyte_case(reader: &CaseReader<'_>, code: u32, down: bool) -> std::result::Result<EncodedCase, Fault> {
    if let Some(out) = special_inline(code, down) {
        return Ok(EncodedCase { bytes: out.bytes, len: out.byte_len, sigma_changed: false });
    }
    let cased = reader.of(code)?;
    let mut bytes = [0u8; 6];
    let len = crate::lstring::char_string(cased, &mut bytes);
    Ok(EncodedCase { bytes, len: u8::try_from(len).unwrap_or(6), sigma_changed: code == SIGMA && cased != SIGMA })
}

#[inline]
fn push_multibyte_char(out: &mut data::StrBytes, code: u32) {
    if let Ok(byte @ ..=127) = u8::try_from(code) { out.push(byte); return; }
    let mut buf = [0u8; 5];
    let len = crate::lstring::char_string(code, &mut buf);
    out.extend_from_slice(&buf[..len]);
}

fn ascii_case(byte: u8, down: bool) -> u8 {
    if down { byte.to_ascii_lowercase() } else { byte.to_ascii_uppercase() }
}

fn simple(code: u32, down: bool) -> u32 {
    if let Ok(byte @ ..=127) = u8::try_from(code) {
        return u32::from(ascii_case(byte, down));
    }
    let Some(c) = char::from_u32(code) else {
        return code;
    };
    let mapper = CaseMapper::new();
    u32::from(if down { mapper.simple_lowercase(c) } else { mapper.simple_uppercase(c) })
}

/// Characters a casing pass reads between two polls.
pub(crate) const CASE_CHUNK: usize = super::quit_poll::POLL_STEPS as usize * 16;

#[derive(Clone)]
pub(crate) enum CaseMapping {
    One(u32),
    Expansion(Vec<u32>),
}

impl CaseMapping {
    pub(crate) fn as_slice(&self) -> &[u32] {
        match self {
            Self::One(code) => std::slice::from_ref(code),
            Self::Expansion(codes) => codes,
        }
    }
}

#[derive(Default)]
struct SpecialCase {
    codes: [u32; 6],
    chars: usize,
    bytes: usize,
}

impl std::fmt::Write for SpecialCase {
    fn write_str(&mut self, text: &str) -> std::fmt::Result {
        self.bytes += text.len();
        if self.bytes > self.codes.len() { return Err(std::fmt::Error); }
        for c in text.chars() {
            self.codes[self.chars] = u32::from(c);
            self.chars += 1;
        }
        Ok(())
    }
}

/// GNU's unconditional special casing of CODE (uni-special-uppercase.el,
/// uni-special-lowercase.el): its full Unicode mapping when that is not
/// one character, and fits `case_character_impl`'s six-byte buffer.
fn special_inline(code: u32, down: bool) -> Option<batch::SmallCaseOut> {
    use writeable::Writeable;
    let c = char::from_u32(code)?;
    let mut bytes = [0; 4];
    let text = c.encode_utf8(&mut bytes);
    let mapper = CaseMapper::new();
    let locale = &icu_locale_core::LanguageIdentifier::UNKNOWN;
    let mut result = SpecialCase::default();
    if down { mapper.lowercase(text, locale).write_to(&mut result).ok()?; }
    else { mapper.uppercase(text, locale).write_to(&mut result).ok()?; }
    if result.chars == 1 { return None; }
    let mut out = [0u8; 6];
    let mut pos = 0usize;
    for &u in &result.codes[..result.chars] {
        let ch = char::from_u32(u)?;
        let n = ch.encode_utf8(&mut out[pos..]).len();
        pos += n;
    }
    Some(batch::SmallCaseOut {
        bytes: out,
        byte_len: u8::try_from(pos).ok()?,
        char_len: u8::try_from(result.chars).ok()?,
    })
}

fn special(code: u32, down: bool) -> Option<CaseMapping> {
    let out = special_inline(code, down)?;
    let s = std::str::from_utf8(&out.bytes[..usize::from(out.byte_len)]).ok()?;
    Some(CaseMapping::Expansion(s.chars().map(u32::from).collect()))
}

fn byte_code(code: u32, unibyte: bool) -> u32 {
    if unibyte && code >= 128 {
        code + crate::lstring::BYTE8_OFFSET
    } else {
        code
    }
}

impl Leaf<'_> {
    /// The Unicode simple uppercase of CODE, the default a case table refines.
    pub(crate) fn unicode_upcase(code: u32) -> u32 {
        simple(code, false)
    }

    pub(crate) fn byte_case_result(code: u32, original: u32, down: bool) -> u8 {
        if (128..crate::lstring::BYTE8_OFFSET + 128).contains(&code) {
            // A non-ASCII Unicode override cannot represent a byte. Use the
            // original unibyte text's octet, with its ordinary ASCII casing.
            ascii_case(original.to_le_bytes()[0], down)
        } else {
            // Both ASCII and byte8 carry the raw octet in their low byte.
            code.to_le_bytes()[0]
        }
    }
}

/// The event modifier bits an integer keeps through a case conversion.
const FLAGS: i64 = 0x0fc0_0000;

/// One direction of the current buffer's case tables, found for a call
/// (`Leaf::case_table`), its flat view made current.
#[derive(Clone, Copy)]
pub(crate) struct CaseTable {
    pub(super) table: Value,
    /// Whether it is Romacs's own startup table of that direction.
    pub(super) native: bool,
    pub(super) down: bool,
}

impl CaseTable {
    /// The table to read for this borrow of VM.
    #[inline]
    pub(crate) fn reader(self, vm: &Vm) -> CaseReader<'_> {
        CaseReader { table: vm.char_table_reader(self.table), native: self.native, down: self.down }
    }
}

/// A case table read one character after another (`CaseTable::reader`).
pub(crate) struct CaseReader<'a> {
    table: crate::char_table::TableReader<'a>,
    native: bool,
    down: bool,
}

impl CaseReader<'_> {
    fn entry(&self, code: u32) -> std::result::Result<Value, Fault> {
        self.table.get(code).map_err(Fault::Error)
    }

    /// The table's mapping of CODE, None for the Unicode default. A nil
    /// entry is identity (buffer.h downcase/upcase), except above ASCII
    /// in the native startup tables before GNU's Lisp enriches them
    /// (VM2-COMPLETION-CASE).
    pub(crate) fn mapped(&self, code: u32) -> std::result::Result<Option<u32>, Fault> {
        self.mapping(code, self.entry(code)?)
    }

    /// `mapped` from VALUE, the table's entry for CODE.
    fn mapping(&self, code: u32, value: Value) -> std::result::Result<Option<u32>, Fault> {
        if value == Value::NIL {
            return Ok((code < 128 || !self.native).then_some(code));
        }
        // GNU ignores non-natural-number entries, but they remain explicit
        // identity overrides rather than requests for the Unicode default.
        if value.integer_value().is_none_or(|n| n < 0) {
            return Ok(Some(code));
        }
        super::charset::character(value).map(Some)
    }

    /// What casefiddle.c's `case_character` makes of CODE in a string or
    /// buffer that is MULTIBYTE or not, final sigma aside: in multibyte
    /// text the special casing first, then the table's mapping, else the
    /// Unicode default.
    fn case_mapping(&self, code: u32, multibyte: bool, down: bool) -> std::result::Result<CaseMapping, Fault> {
        // No ASCII character cases to several (SpecialCasing has none).
        if let Some(special) = (multibyte && code >= 128).then(|| special(code, down)).flatten() {
            return Ok(special);
        }
        Ok(CaseMapping::One(self.mapped(byte_code(code, !multibyte))?
            .unwrap_or_else(|| if multibyte || code < 128 { simple(code, down) } else { code })))
    }

    /// buffer.h downcase or upcase of CODE.
    pub(crate) fn of(&self, code: u32) -> std::result::Result<u32, Fault> {
        Ok(self.mapped(code)?.unwrap_or_else(|| simple(code, self.down)))
    }

    #[inline]
    fn ascii_mapped(&self, byte: u8) -> std::result::Result<u32, Fault> {
        Ok(self.mapped(u32::from(byte))?.unwrap_or_else(|| u32::from(ascii_case(byte, self.down))))
    }

    #[inline]
    fn unibyte_byte(&self, byte: u8) -> std::result::Result<u8, Fault> {
        let code = u32::from(byte);
        let mapped = self.mapped(byte_code(code, true))?.unwrap_or_else(|| if byte < 128 { u32::from(ascii_case(byte, self.down)) } else { code });
        Ok(Leaf::byte_case_result(mapped, code, self.down))
    }

    fn ascii_lut(&self) -> Option<([u32; 128], bool)> {
        let (mut lut, mut all_ascii) = ([0u32; 128], true);
        for (i, slot) in lut.iter_mut().enumerate() {
            *slot = self.ascii_mapped(u8::try_from(i).unwrap_or(0)).ok()?;
            all_ascii &= *slot < 128;
        }
        Some((lut, all_ascii))
    }

    /// casefiddle.c `do_casify_natnum` of N, a character with its event
    /// modifiers, in a buffer that is MULTIBYTE or not: below 256 in a
    /// unibyte buffer it is a byte, cased as one.
    fn natnum(&self, n: i64, multibyte: bool) -> std::result::Result<i64, Fault> {
        let code = u32::try_from(n & !FLAGS).expect("a character code below the modifier bits");
        let unibyte = code < 256 && !multibyte;
        let mapped = self.of(byte_code(code, unibyte))?;
        let mapped = if unibyte { u32::from(Leaf::byte_case_result(mapped, code, self.down)) } else { mapped };
        Ok(i64::from(mapped) | (n & FLAGS))
    }

    /// `upcase' or `downcase' of the character CODE in a buffer that is
    /// MULTIBYTE or not, as `Fcompare_strings` and completion fold one.
    pub(crate) fn character(&self, code: u32, multibyte: bool) -> std::result::Result<u32, Fault> {
        let entry = self.entry(code)?;
        if entry == Value::NIL && (code < 128 || !self.native) {
            return Ok(code);
        }
        if code < 256 && !multibyte {
            return Ok(u32::from(Leaf::byte_case_result(self.of(byte_code(code, true))?, code, self.down)));
        }
        Ok(self.mapping(code, entry)?.unwrap_or_else(|| simple(code, self.down)))
    }
}

impl Leaf<'_> {
    /// Current buffer's syntax tables flattened for streaming word checks.
    pub(crate) fn word_syntax(&mut self) -> std::result::Result<WordSyntax, Fault> {
        let slot = self.vm.known_captured(crate::known::Known::CaseSymbolsAsWords);
        let value = self.vm.variable_value(slot).map_err(Fault::Error)?;
        let symbols = value != Value::NIL && value != Value::UNBOUND;
        let i = self.vm.buffer_index().map_err(Fault::Error)?;
        let raw_table = match &self.vm.objects[i] {
            data::Object::Buffer(b) => b.syntax_table,
            data::Object::ByteBuffer(b) => b.syntax_table,
            _ => unreachable!("buffer_index validates"),
        };
        let raw_std = self.vm.names.get("#:vm2-standard-syntax").map_or(Value::NIL, |&s| self.vm.var(s));
        let is_table = |v| matches!(self.vm.object_if(v), Some(data::Object::CharTable(_))).then_some(v);
        let (table, standard) = (is_table(raw_table), is_table(raw_std));
        if let Some(t) = table { self.vm.flatten_table(t); }
        if let Some(s) = standard { self.vm.flatten_table(s); }
        Ok(WordSyntax { table, standard, symbols })
    }

    #[inline]
    pub(crate) fn word_reader(&self, syntax: WordSyntax) -> WordReader<'_> { syntax.reader(self.vm) }

    #[inline]
    pub(crate) fn cap_readers(&self, syntax: WordSyntax, up: CaseTable, down: Option<CaseTable>) -> (WordReader<'_>, CaseReader<'_>, Option<CaseReader<'_>>) {
        (syntax.reader(self.vm), up.reader(self.vm), down.map(|t| t.reader(self.vm)))
    }

    pub(crate) fn capitalization_readers(
        &mut self, initials: bool,
    ) -> std::result::Result<(CaseReader<'_>, Option<CaseReader<'_>>), Fault> {
        let up = self.case_table(false)?;
        let down = if initials { None } else { Some(self.case_table(true)?) };
        Ok((up.reader(self.vm), down.map(|table| table.reader(self.vm))))
    }

    /// F over CODES a chunk at a time, its results in order, polled between
    /// chunks: what F makes of a code reads no other code.
    pub(crate) fn per_code_polled<T>(&mut self, codes: &[u32], mut f: impl FnMut(&mut Self, &[u32]) -> std::result::Result<Vec<T>, Fault>)
        -> std::result::Result<Vec<T>, Fault> {
        if codes.len() <= CASE_CHUNK { return f(self, codes); }
        let mut out = Vec::with_capacity(codes.len());
        for (k, part) in codes.chunks(CASE_CHUNK).enumerate() {
            if k > 0 { self.native_poll()?; }
            out.extend(f(self, part)?);
        }
        Ok(out)
    }

    /// Each of CODES as casefiddle.c's `case_character` cases it for upcase
    /// or downcase: in multibyte text the special casing first, then the
    /// case table's mapping, else the Unicode default, and a capital sigma
    /// changed after a word character and before none becomes final sigma.
    /// `IN_BUFFER`, a character with the syntax prefix flag starts no word.
    pub(crate) fn case_mappings(&mut self, codes: &[u32], multibyte: bool, down: bool, in_buffer: bool) -> std::result::Result<Vec<CaseMapping>, Fault> {
        let table = self.case_table(down)?;
        // Only a capital sigma reads word syntax.
        let (words, prefixes) = if multibyte && codes.contains(&SIGMA) {
            let prefixes = if in_buffer { self.per_code_polled(codes, Self::casing_prefix_flags)? } else { vec![false; codes.len()] };
            (crate::prim::prims::capitalize::word_flags(self, codes)?, prefixes)
        } else { (Vec::new(), Vec::new()) };
        let mut inword = false;
        let mut mappings = Vec::new();
        mappings.try_reserve(codes.len()).map_err(|_| Fault::Error("Memory exhausted".into()))?;
        let mut non_ascii: crate::HashMap<u32, CaseMapping> = crate::HashMap::default();
        // Nothing is changed yet: polled between chunks.
        let chunk = CASE_CHUNK;
        for start in (0..codes.len()).step_by(chunk) {
            if start > 0 { self.native_poll()?; }
            let table = table.reader(self.vm);
            for (i, &code) in codes.iter().enumerate().skip(start).take(chunk) {
                let was_inword = inword;
                inword = words.get(i).is_some_and(|&word| word && (was_inword || !prefixes[i]));
                let mapped = if code >= 128 {
                    if let Some(cached) = non_ascii.get(&code) {
                        cached.clone()
                    } else {
                        let m = table.case_mapping(code, multibyte, down)?;
                        non_ascii.insert(code, m.clone());
                        m
                    }
                } else {
                    table.case_mapping(code, multibyte, down)?
                };
                let cased = match mapped {
                    CaseMapping::One(cased) => cased,
                    expansion @ CaseMapping::Expansion(_) => { mappings.push(expansion); continue; }
                };
                let last = !words.get(i + 1).copied().unwrap_or(false);
                mappings.push(CaseMapping::One(if was_inword && code == SIGMA && cased != code && last { 0x3c2 } else { cased }));
            }
        }
        Ok(mappings)
    }

    pub fn case_convert(&mut self, value: Value, down: bool) -> super::super::Out {
        if let Some(n) = value.integer_value().filter(|n| *n >= 0) {
            // Preserve event modifiers and GNU's non-character integer domain.
            if n > FLAGS + i64::from(crate::lstring::MAX_CHAR) {
                return Ok(value);
            }
            let table = self.case_table(down)?;
            let multibyte = self.buffer_multibyte()?;
            return Value::integer(table.reader(self.vm).natnum(n, multibyte)?).map_err(Fault::Error);
        }
        if !matches!(self.kind(value), Kind::String | Kind::Bytes) {
            return Err(Fault::Wrong("char-or-string-p", value));
        }
        let table = self.case_table(down)?;
        let source = self.vm.str_view(value).ok_or_else(|| Fault::Wrong("char-or-string-p", value))?;
        let (multibyte, chars, byte_len) = (source.multibyte, source.chars, source.bytes.len());
        if chars == 0 {
            return Ok(value);
        }
        let bytes = if !multibyte || chars == byte_len {
            self.case_convert_bytes(value, byte_len, multibyte, table)?
        } else {
            self.case_convert_multibyte(value, chars, byte_len, table, down)?
        };
        let mut result = data::LispString::from_bytes(bytes, multibyte);
        // GNU's multibyte case path constructs fresh unpropertied text; its
        // unibyte path copies the string, including all property identities.
        if !multibyte
            && let Some(data::Object::String(s) | data::Object::RawString(s)) = self.vm.object_if(value)
        {
            result.properties = s.properties.clone();
        }
        let object = self.vm.string_object(result);
        Ok(self.vm.allocate_object(object))
    }

    fn case_convert_bytes(&mut self, value: Value, len: usize, multibyte: bool, table: CaseTable) -> std::result::Result<data::StrBytes, Fault> {
        let mut out = data::StrBytes::with_capacity(len);
        let (wide, fast) = if len < if multibyte { 128 } else { 256 } { (None, None) } else if multibyte {
            match table.reader(self.vm).ascii_lut() {
                Some((lut, true)) => (None, Some(std::array::from_fn(|i| u8::try_from(lut[i.min(127)]).unwrap_or(0)))),
                Some((lut, false)) => (Some(lut), None),
                None => (None, None),
            }
        } else {
            let reader = table.reader(self.vm);
            let mut lut = [0u8; 256];
            let ok = lut.iter_mut().enumerate().try_for_each(|(i, s)| { *s = reader.unibyte_byte(u8::try_from(i).unwrap_or(0)).ok()?; Some(()) });
            (None, ok.map(|()| lut))
        };
        for start in (0..len).step_by(CASE_CHUNK) {
            if start > 0 { self.native_poll()?; }
            let bytes = &self.vm.str_view(value).ok_or_else(|| Fault::Wrong("char-or-string-p", value))?.bytes[start..len.min(start + CASE_CHUNK)];
            if let Some(lut) = &fast { out.extend(bytes.iter().map(|&b| lut[usize::from(b)])); }
            else if let Some(lut) = &wide { for &b in bytes { push_multibyte_char(&mut out, lut[usize::from(b)]); } }
            else {
                let reader = table.reader(self.vm);
                if multibyte { for &b in bytes { push_multibyte_char(&mut out, reader.ascii_mapped(b)?); } }
                else { for &b in bytes { out.push(reader.unibyte_byte(b)?); } }
            }
        }
        Ok(out)
    }

    fn case_convert_multibyte(&mut self, value: Value, chars: usize, byte_len: usize, table: CaseTable, down: bool) -> std::result::Result<data::StrBytes, Fault> {
        let src_bytes = self.vm.str_view(value).ok_or_else(|| Fault::Wrong("char-or-string-p", value))?.bytes;
        let sigma = memchr::memchr_iter(SIGMA_UTF8[0], src_bytes).any(|i| src_bytes.get(i + 1) == Some(&SIGMA_UTF8[1]));
        let word_syntax = if sigma { Some(self.word_syntax()?) } else { None };
        let ascii = if chars >= 128 { table.reader(self.vm).ascii_lut().map(|(lut, _)| lut) } else { None };
        let (mut cache, mut out, mut pos, mut prev) = (crate::HashMap::default(), data::StrBytes::with_capacity(byte_len), 0usize, None);
        while pos < byte_len {
            if pos > 0 { self.native_poll()?; }
            let (reader, words) = (table.reader(self.vm), word_syntax.map(|s| s.reader(self.vm)));
            let bytes = self.vm.str_view(value).ok_or_else(|| Fault::Wrong("char-or-string-p", value))?.bytes;
            let mut taken = 0;
            while pos < byte_len && taken < CASE_CHUNK {
                let lead = bytes[pos];
                if lead < 0x80 {
                    push_multibyte_char(&mut out, match &ascii { Some(lut) => lut[usize::from(lead)], None => reader.ascii_mapped(lead)? });
                    prev = Some(u32::from(lead));
                    pos += 1;
                } else {
                    let (code, width) = crate::lstring::string_char(&bytes[pos..]);
                    let encoded = cached_multibyte_case(&mut cache, chars > 64, &reader, code, down)?;
                    let next_pos = pos + width;
                    let slice = if encoded.sigma_changed && is_final_sigma(words.as_ref(), prev, bytes, next_pos) { &FINAL_SIGMA_UTF8[..] } else { &encoded.bytes[..usize::from(encoded.len)] };
                    out.extend_from_slice(slice);
                    prev = Some(code);
                    pos = next_pos;
                }
                taken += 1;
            }
        }
        Ok(out)
    }
}

fn cached_multibyte_case(cache: &mut crate::HashMap<u32, EncodedCase>, use_cache: bool, reader: &CaseReader<'_>, code: u32, down: bool) -> std::result::Result<EncodedCase, Fault> {
    if !use_cache { return encode_multibyte_case(reader, code, down); }
    if let Some(&hit) = cache.get(&code) { return Ok(hit); }
    let computed = encode_multibyte_case(reader, code, down)?;
    cache.insert(code, computed);
    Ok(computed)
}

fn is_final_sigma(words: Option<&WordReader<'_>>, prev: Option<u32>, bytes: &[u8], next_pos: usize) -> bool {
    let Some(words) = words else { return false };
    if !prev.is_some_and(|code| words.is_word(code)) { return false; }
    if next_pos >= bytes.len() { return true; }
    let (next, _) = if bytes[next_pos] < 0x80 { (u32::from(bytes[next_pos]), 1) } else { crate::lstring::string_char(&bytes[next_pos..]) };
    !words.is_word(next)
}

/// The `case_action` of `casify_region` this VM implements.
#[derive(Clone, Copy)]
pub(crate) enum RegionCase {
    Up,
    Down,
    Capitalize,
    InitialsUp,
}

impl Leaf<'_> {
    /// What each character of START..END of the current buffer becomes,
    /// as `casify_region` cases it: a multibyte buffer's like a multibyte
    /// string's (word starts after a syntax prefix flag aside), a unibyte
    /// buffer's byte for byte like a unibyte string's.
    fn region_casing(&mut self, start: i64, end: i64, case: RegionCase) -> std::result::Result<(bool, Vec<u32>, Vec<CaseMapping>), Fault> {
        let (multibyte, codes) = self.region_codes(char_offsets(start, end)?)?;
        let cased = match case {
            RegionCase::Up => self.case_mappings(&codes, multibyte, false, true)?,
            RegionCase::Down => self.case_mappings(&codes, multibyte, true, true)?,
            RegionCase::Capitalize | RegionCase::InitialsUp => {
                let chars: Vec<u32> = codes.iter().map(|&c| byte_code(c, !multibyte)).collect();
                let prefixes = self.per_code_polled(&chars, Self::casing_prefix_flags)?;
                let initials = matches!(case, RegionCase::InitialsUp);
                crate::prim::prims::capitalize::capitalized_chars(self, &chars, Some(&prefixes), initials)?
            }
        };
        Ok((multibyte, codes, cased))
    }

    /// Whether the current buffer is multibyte, and the characters at RANGE
    /// of it (a unibyte buffer's bytes), streamed from store chunks, polled
    /// between chunks.
    fn region_codes(&mut self, range: std::ops::Range<usize>) -> std::result::Result<(bool, Vec<u32>), Fault> {
        let index = self.vm.buffer_index().map_err(Fault::Error)?;
        let text = self.vm.text_at(index).map_err(Fault::Error)?;
        let multibyte = text.multibyte();
        let from_byte = text.byte_of_char(CharOffset(range.start)).map_err(Fault::Error)?.0;
        let to_byte = text.byte_of_char(CharOffset(range.end)).map_err(Fault::Error)?.0;
        let mut codes = Vec::new();
        codes.try_reserve(range.len()).map_err(|_| Fault::Error("Memory exhausted".into()))?;
        if multibyte {
            self.stream_multibyte_codes(index, from_byte, to_byte, &mut codes)?;
        } else {
            for from in range.clone().step_by(CASE_CHUNK) {
                if from > range.start { self.native_poll()?; }
                let part = from..range.end.min(from + CASE_CHUNK);
                let text = self.vm.text_at(index).map_err(Fault::Error)?;
                let chars = text.store_text().chars(part).map_err(|_| Fault::Error("index out of range".into()))?;
                codes.extend(chars);
            }
        }
        Ok((multibyte, codes))
    }

    fn stream_multibyte_codes(
        &mut self,
        index: usize,
        from: usize,
        to: usize,
        codes: &mut Vec<u32>,
    ) -> std::result::Result<(), Fault> {
        let mut at = from;
        while at < to {
            if at != from { self.native_poll()?; }
            let mut cur = self.vm.text_at(index).map_err(Fault::Error)?.store_text().cursor();
            let mut taken = 0;
            while at < to && taken < CASE_CHUNK {
                if let Some((slice, off)) = cur.internal_bytes_at(at) {
                    let avail = &slice[at - off..(to - off).min(slice.len())];
                    let limit = avail.len().min(CASE_CHUNK - taken);
                    let ascii_len = avail[..limit].iter().take_while(|&&b| b < 0x80).count();
                    if ascii_len > 0 {
                        codes.extend(avail[..ascii_len].iter().map(|&byte| u32::from(byte)));
                        at += ascii_len;
                        taken += ascii_len;
                        continue;
                    }
                }
                let (code, width) = cur.char_at(at).ok_or_else(|| Fault::Error("index out of range".into()))?;
                codes.push(code);
                at += width;
                taken += 1;
            }
        }
        Ok(())
    }

    /// Fast path for unibyte upcase/downcase: stream bytes from the buffer into
    /// one `CaseSpan` so the entire region is overwritten in a single edit.
    fn region_case_unibyte_fast(&mut self, start: i64, end: i64, down: bool) -> std::result::Result<Option<CaseSpan>, Fault> {
        let range = char_offsets(start, end)?;
        let index = self.vm.buffer_index().map_err(Fault::Error)?;
        if !matches!(&self.vm.objects[index], data::Object::ByteBuffer(_)) {
            return Ok(None);
        }
        let table = self.case_table(down)?;
        let mut span = CaseSpan::try_new(range.len())?;
        for from in range.clone().step_by(CASE_CHUNK) {
            if from > range.start { self.native_poll()?; }
            let part = from..range.end.min(from + CASE_CHUNK);
            let data::Object::ByteBuffer(b) = &self.vm.objects[index] else {
                return Err(Fault::Error("buffer required".into()));
            };
            let reader = table.reader(self.vm);
            let slice = b.slice_bytes(part).map_err(Fault::Error)?;
            for (k, &orig) in slice.iter().enumerate() {
                let code = u32::from(orig);
                let mapped = reader.of(byte_code(code, true))?;
                let byte = Self::byte_case_result(mapped, code, down);
                let at = span.out.len();
                span.out.push(byte);
                if byte != orig {
                    span.changed(from - range.start + k, at..at + 1);
                }
            }
        }
        Ok(Some(span))
    }

    /// What `casify_region` makes of START..END, read before anything of the
    /// change is made, so a quit in it leaves the buffer as it was: a single
    /// same-length `CaseSpan` or a batched `BulkPlan`.
    fn region_case_plan(&mut self, start: i64, end: i64, case: RegionCase) -> std::result::Result<CasePlan, Fault> {
        if start < end && matches!(case, RegionCase::Up | RegionCase::Down) {
            let down = matches!(case, RegionCase::Down);
            match batch::stream_utf8_bulk_plan(self, start, end, down)? {
                batch::StreamPlan::Ready(mut plan) => {
                    prep::prepare_bulk_apply(self, &mut plan)?;
                    return Ok(CasePlan::Bulk(Some(plan)));
                }
                batch::StreamPlan::NoChange => return Ok(CasePlan::Bulk(None)),
                batch::StreamPlan::Fallback => {}
            }
            if let Some(span) = self.region_case_unibyte_fast(start, end, down)? {
                return Ok(CasePlan::SameLength(span));
            }
        }
        if start >= end {
            return Ok(CasePlan::Bulk(None));
        }
        let (multibyte, codes, cased) = self.region_casing(start, end, case)?;
        if !multibyte {
            let down = matches!(case, RegionCase::Down);
            return Ok(CasePlan::SameLength(self.unibyte_case_span(&codes, &cased, down)?));
        }
        let mut plan = batch::build_bulk_plan(self, start, &codes, &cased)?;
        if let Some(bulk) = &mut plan {
            prep::prepare_bulk_apply(self, bulk)?;
        }
        Ok(CasePlan::Bulk(plan))
    }

    fn unibyte_case_span(&mut self, codes: &[u32], cased: &[CaseMapping], down: bool) -> std::result::Result<CaseSpan, Fault> {
        let mut span = CaseSpan::try_new(codes.len())?;
        for (nth, (&code, out)) in codes.iter().zip(cased).enumerate() {
            if nth > 0 && nth.is_multiple_of(CASE_CHUNK) { self.native_poll()?; }
            let byte = Self::byte_case_result(out.as_slice()[0], code, down);
            let at = span.out.len();
            span.out.push(byte);
            if u32::from(byte) != code {
                span.changed(nth, at..at + 1);
            }
        }
        Ok(span)
    }

    /// A deferred FAULT as Values its `Step::Call` keeps, first whether it is
    /// a `throw-on-input` throw, which a poll leaves pending.
    pub(crate) fn save_deferred_fault(&mut self, fault: Fault) -> Vec<Value> {
        if let (Fault::Escape, Some(&Escape::Throw(tag, value))) = (&fault, self.vm.pending_escape()) {
            self.vm.mutator.propagated_escape = None;
            return vec![Value::TRUE, tag, value];
        }
        let (condition, data) = self.vm.fault(fault);
        vec![Value::NIL, condition, data]
    }

    /// Raise again what [`Self::save_deferred_fault`] kept.
    pub(crate) fn restore_deferred_fault(&mut self, saved: &[Value]) -> Fault {
        let &[throw, a, b] = saved else { unreachable!("a deferred fault's values") };
        if throw == Value::NIL { return Fault::Signal(a, b); }
        self.vm.leave_escape(Escape::Throw(a, b));
        Fault::Escape
    }

    /// Committed change span `(first, last, added)` paired with any deferred
    /// fault (such as mid-stepwise quit or unstorable char error after a
    /// committed prefix).
    pub(crate) fn casify_region_edit(
        &mut self,
        start: i64,
        end: i64,
        case: RegionCase,
    ) -> std::result::Result<CasifyOutcome, Fault> {
        let (_, begv, zv) = self.point_extent()?;
        let (start, end) = (start.max(begv), end.min(zv).max(start.max(begv)));
        let plan = self.quittable(|cx| cx.region_case_plan(start, end, case))?;
        let inhibited = self.change_inhibited()?;
        self.change_deactivates_mark(inhibited)?;
        self.modify_text_tail(start, end, false)?;
        let index = self.vm.buffer_index().map_err(Fault::Error)?;
        let buffer = self.current_buffer()?;
        let recording = self.vm.undo_list_of(index) != Value::TRUE;
        if recording {
            let text = self.vm.buffer_text(buffer, start, end)?;
            self.vm.record_delete(index, start, text, false).map_err(Fault::Error)?;
        }
        let mut committed = None;
        let deferred = match plan {
            CasePlan::SameLength(span) => {
                committed = span.overwrite(self.vm, index, start)?;
                None
            }
            CasePlan::Bulk(Some(mut bulk)) => {
                self.quittable(|cx| batch::apply_bulk_plan(cx, index, &mut bulk, &mut committed)).err()
            }
            CasePlan::Bulk(None) => None,
        };
        self.vm.display_state.version += 1;
        let added = committed.map_or(0, |(_, _, a)| a);
        if recording {
            self.vm.record_insert(index, start, end - start + added, false).map_err(Fault::Error)?;
        }
        match (committed, deferred) {
            (None, Some(fault)) => Err(fault),
            (span, deferred) => Ok((span, deferred)),
        }
    }
}

/// A region's new text, as its casing writes it in place: OUT, the whole
/// region's new bytes, and SPAN, from its first changed character to its
/// last, as a character range in the region and its bytes in OUT.
struct CaseSpan {
    out: Vec<u8>,
    span: Option<(std::ops::Range<usize>, std::ops::Range<usize>)>,
}

pub(super) fn char_offset(position: i64) -> Result<CharOffset, Fault> {
    CharOffset::from_position(position).ok_or_else(|| Fault::Error("Args out of range".into()))
}

/// START..END, buffer positions, as character offsets from the text's start.
pub(super) fn char_offsets(start: i64, end: i64) -> Result<std::ops::Range<usize>, Fault> {
    Ok(char_offset(start)?.0..char_offset(end)?.0)
}

/// `region_case_plan`'s reading of a region: either a same-length span for one
/// in-place overwrite, or a batched multibyte edit plan.
enum CasePlan {
    SameLength(CaseSpan),
    Bulk(Option<batch::BulkPlan>),
}

impl CaseSpan {
    fn overwrite(self, vm: &mut Vm, index: usize, start: i64) -> Result<Option<(i64, i64, i64)>, Fault> {
        let Some((chars, bytes)) = self.span else { return Ok(None) };
        let base = char_offset(start)?.0;
        let (from, to) = (CharOffset(base + chars.start), CharOffset(base + chars.end));
        let mut target = vm.text_at_mut(index).map_err(Fault::Error)?;
        let first = target.read().byte_of_char(from).map_err(Fault::Error)?;
        let last = target.read().byte_of_char(to).map_err(Fault::Error)?;
        target.overwrite(first..last, &self.out[bytes]).map_err(Fault::Error)?;
        Ok(Some((from.position(), to.position(), 0)))
    }

    fn try_new(capacity: usize) -> std::result::Result<Self, Fault> {
        let mut out = Vec::new();
        out.try_reserve(capacity).map_err(|_| Fault::Error("Memory exhausted".into()))?;
        Ok(CaseSpan { out, span: None })
    }

    /// The NTH character changed, its new bytes BYTES in OUT: the span
    /// grown to it.
    fn changed(&mut self, nth: usize, bytes: std::ops::Range<usize>) {
        match &mut self.span {
            Some((chars, span)) => { chars.end = nth + 1; span.end = bytes.end; }
            None => self.span = Some((nth..nth + 1, bytes)),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{CaseSpan, Leaf};

    #[test]
    fn unibyte_case_preserves_the_original_octet_for_unicode_overrides() {
        let map = Leaf::byte_case_result;
        assert_eq!(map(u32::from('Ā'), 0xe9, true), 0xe9);
        assert_eq!(map(u32::from('Ā'), u32::from('A'), true), b'a');
        assert_eq!(map(crate::lstring::BYTE8_OFFSET + 0xff, 0x80, false), 0xff);
        assert_eq!(map(u32::from('B'), 0x80, true), b'B');
    }

    #[test]
    fn the_changes_are_one_span_from_the_first_to_the_last() {
        // "a a a" upcased: changes at characters 0, 2 and 4.
        let Ok(mut span) = CaseSpan::try_new(5) else { panic!("allocate five case bytes") };
        for nth in [0, 2, 4] { span.changed(nth, nth..nth + 1); }
        assert_eq!(span.span, Some((0..5, 0..5)));
    }

    #[test]
    fn streaming_case_convert_handles_sigma_across_chunk_boundaries_and_overrides() {
        use super::{CASE_CHUNK, Fault};
        use crate::quit::QuitSignal;
        use std::sync::Arc;

        let mut vm = crate::Vm::new();
        // Put Σ at CASE_CHUNK - 1 (before ' ' and before 'Α') and at CASE_CHUNK (after 'Ο' and after ' ').
        let pad_m2 = "a".repeat(CASE_CHUNK - 2);
        let pad_m1 = "a".repeat(CASE_CHUNK - 1);
        for (input, expected_tail, label) in [
            (format!("{pad_m2}ΟΣ "), "ος ", "sigma at chunk-1 before space"),
            (format!("{pad_m2}ΟΣΑ"), "οσα", "sigma at chunk-1 before word"),
            (format!("{pad_m1}Ο"), "ο", "control"),
            (format!("{pad_m2} ΟΣ"), " ος", "sigma at chunk after word at eof"),
            (format!("{pad_m2}  Σ "), "  σ ", "sigma at chunk after space"),
        ] {
            let s = vm.make_lisp_string(input.into_bytes(), true);
            let out = Leaf::new(&mut vm).quittable(|cx| cx.case_convert(s, true)).ok().unwrap();
            let got = std::str::from_utf8(vm.str_view(out).unwrap().bytes).unwrap();
            assert!(got.ends_with(expected_tail), "{label}: got tail {:?}", &got[got.len().saturating_sub(12)..]);
        }

        // Custom syntax table making '-' a word char prevents final sigma before '-'.
        let custom_syn = vm.eval_source_raw(
            r#"(with-temp-buffer
                 (set-syntax-table (copy-syntax-table))
                 (modify-syntax-entry ?- "w")
                 (list (downcase "ΟΣ-") (downcase "ΟΣ ")))"#,
        ).unwrap();
        assert_eq!(vm.display(custom_syn).unwrap(), r#"("οσ-" "ος ")"#);

        // Custom case table overriding ASCII on long >CASE_CHUNK string + unibyte/multibyte property contract.
        let custom_case = vm.eval_source_raw(
            &format!(
                r#"(let* ((d (copy-sequence (standard-case-table)))
                          (u (copy-sequence (char-table-extra-slot d 0))))
                     (aset d ?A ?z)
                     (aset u ?a #x0100)
                     (set-char-table-extra-slot d 0 u)
                     (with-temp-buffer
                       (set-case-table d)
                       (let* ((long-a (string-to-multibyte (make-string {} ?A)))
                              (long-low (string-to-multibyte (make-string {} ?a)))
                              (uni (propertize (concat (string-as-unibyte (make-string 300 ?A)) (unibyte-string 97 233)) 'face 'bold))
                              (mb (propertize (string-to-multibyte "Aa") 'face 'bold))
                              (u-res (downcase uni))
                              (m-res (downcase mb)))
                         (list (aref (downcase long-a) 0)
                               (aref (downcase long-a) {})
                               (aref (upcase long-low) {})
                               (get-text-property 0 'face u-res)
                               (get-text-property 0 'face m-res)
                               (multibyte-string-p u-res)
                               (multibyte-string-p m-res)))))"#,
                CASE_CHUNK + 5, CASE_CHUNK + 5, CASE_CHUNK + 4, CASE_CHUNK + 4
            ),
        ).unwrap();
        assert_eq!(vm.display(custom_case).unwrap(), "(122 122 256 bold nil nil t)");

        // QuitSignal interrupts long ASCII and multibyte upcase/downcase.
        let signal = Arc::new(QuitSignal::new());
        vm.share_quit_signal(signal.clone());
        vm.enter_busy();
        let quit = vm.intern("quit");
        let long_ascii = vm.make_lisp_string(vec![b'a'; CASE_CHUNK * 2 + 10], true);
        let long_multi = vm.make_lisp_string("αΣ ".repeat(CASE_CHUNK).into_bytes(), true);
        for (val, down, label) in [
            (long_ascii, false, "upcase ascii"),
            (long_ascii, true, "downcase ascii"),
            (long_multi, false, "upcase multi"),
            (long_multi, true, "downcase multi"),
        ] {
            assert!(signal.interrupt());
            let res = Leaf::new(&mut vm).quittable(|cx| cx.case_convert(val, down));
            assert!(matches!(res, Err(Fault::Signal(sym, _)) if sym == quit), "{label} quit");
            vm.mutator.quit_ends();
        }
    }

    #[test]
    fn case_convert_ignores_unreached_malformed_case_table_entries_and_signals_reached() {
        let mut vm = crate::Vm::new();
        let out = vm.eval_source_raw(
            r#"(let* ((d (copy-sequence (standard-case-table)))
                      (u (copy-sequence (char-table-extra-slot d 0))))
                 (aset d ?z #x400000)
                 (aset u ?Z #x400000)
                 (set-char-table-extra-slot d 0 u)
                 (with-temp-buffer
                   (set-case-table d)
                   (let ((ascii (string-to-multibyte (make-string 128 ?A)))
                         (uni (string-as-unibyte (make-string 256 ?A)))
                         (non-ascii (make-string 128 ?Ω))
                         (hit-ascii (string-to-multibyte (concat (make-string 128 ?A) "z")))
                         (hit-uni (string-as-unibyte (concat (make-string 256 ?A) "z"))))
                     (list
                       (length (downcase ascii))
                       (aref (downcase ascii) 0)
                       (length (downcase uni))
                       (aref (downcase uni) 0)
                       (length (downcase non-ascii))
                       (length (upcase non-ascii))
                       (condition-case e (downcase hit-ascii) (wrong-type-argument (list (car e) (nth 1 e) (nth 2 e))))
                       (condition-case e (downcase hit-uni) (wrong-type-argument (list (car e) (nth 1 e) (nth 2 e))))
                       (condition-case e (upcase (string-to-multibyte (make-string 128 ?Z)))
                         (wrong-type-argument (list (car e) (nth 1 e) (nth 2 e))))))))"#,
        ).unwrap();
        assert_eq!(
            vm.display(out).unwrap(),
            "(128 97 256 97 128 128 (wrong-type-argument characterp 4194304) (wrong-type-argument characterp 4194304) (wrong-type-argument characterp 4194304))"
        );
    }
}
