//! One direction of a buffer's case tables, read one character after another.
use super::{CaseMapping, Fault, Leaf, Value, Vm, ascii_case, byte_code, data, simple, special};
use crate::lstring::low_byte;

/// The event modifier bits an integer keeps through a case conversion.
pub(super) const FLAGS: i64 = 0x0fc0_0000;

/// One direction of the current buffer's case tables, found for a call
/// (`Leaf::case_table`), its flat view made current.
#[derive(Clone, Copy)]
pub(crate) struct CaseTable {
    pub(crate) table: Value,
    /// Whether it is Romacs's own startup table of that direction.
    pub(crate) native: bool,
    pub(crate) down: bool,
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
    pub(super) down: bool,
}

/// The bytes a casing pass adds to its result at once.
pub(super) const PIECE: usize = 64;

impl CaseReader<'_> {
    /// The character below END the table gives for CODE, as its view holds
    /// it. None is for the readers below: what no view holds yet, another
    /// character, and an entry that is none, nil among them.
    #[inline]
    fn held(&self, code: u32, end: u32) -> Option<u32> {
        self.table.held(code)?.fixnum_below(end)
    }

    /// The ASCII character the table gives for BYTE, an ASCII one (`held`).
    #[inline]
    pub(crate) fn ascii(&self, byte: u8) -> Option<u8> {
        if !byte.is_ascii() { return None; }
        self.held(u32::from(byte), 128).map(low_byte)
    }

    /// Add to OUT what CASED gives for each byte of PIECE, no longer than
    /// one, up to the first it has nothing for: how many it added.
    #[inline]
    fn push_piece(piece: &[u8], out: &mut data::StrBytes, cased: impl Fn(u8) -> Option<u8>) -> usize {
        let mut result = [0; PIECE];
        let n = result.iter_mut().zip(piece).map_while(|(slot, &byte)| { *slot = cased(byte)?; Some(()) }).count();
        out.extend_from_slice(&result[..n]);
        n
    }

    /// `push_piece` of ASCII, as `ascii` gives it. Its own function, as is the
    /// next: inlined, its loop shares registers and reloads what it reads.
    #[inline(never)]
    pub(super) fn push_ascii(&self, piece: &[u8], out: &mut data::StrBytes) -> usize {
        Self::push_piece(piece, out, |byte| self.ascii(byte))
    }

    /// `push_piece` of what `push_ascii` has nothing for: nil is the byte
    /// itself, in ASCII and, in unibyte text, above it.
    #[inline(never)]
    pub(super) fn push_kept(&self, piece: &[u8], out: &mut data::StrBytes) -> usize {
        let raw = self.table.held_page(crate::lstring::BYTE8_OFFSET);
        Self::push_piece(piece, out, |byte| self.ascii(byte).or_else(|| {
            let entry = if byte.is_ascii() { self.table.held(u32::from(byte))? } else { raw?[usize::from(byte)] };
            (entry == Value::NIL).then_some(byte)
        }))
    }

    #[inline]
    fn entry(&self, code: u32) -> std::result::Result<Value, Fault> {
        match self.table.held(code) {
            Some(entry) => Ok(entry),
            None => self.table.get(code).map_err(Fault::Error),
        }
    }

    /// The table's mapping of CODE, None for the Unicode default. A nil
    /// entry is identity (buffer.h downcase/upcase), except above ASCII
    /// in the native startup tables before GNU's Lisp enriches them
    /// (VM2-COMPLETION-CASE).
    #[inline]
    pub(crate) fn mapped(&self, code: u32) -> std::result::Result<Option<u32>, Fault> {
        self.mapping(code, self.entry(code)?)
    }

    /// `mapped` from VALUE, the table's entry for CODE.
    #[inline]
    fn mapping(&self, code: u32, value: Value) -> std::result::Result<Option<u32>, Fault> {
        if let Some(cased) = value.fixnum_below(crate::lstring::MAX_CHAR + 1) { return Ok(Some(cased)); }
        if value == Value::NIL {
            return Ok((code < 128 || !self.native).then_some(code));
        }
        // GNU ignores non-natural-number entries, but they remain explicit
        // identity overrides rather than requests for the Unicode default.
        if value.integer_value().is_none_or(|n| n < 0) {
            return Ok(Some(code));
        }
        super::super::charset::character(value).map(Some)
    }

    /// What casefiddle.c's `case_character` makes of CODE in a string or
    /// buffer that is MULTIBYTE or not, final sigma aside: in multibyte
    /// text the special casing first, then the table's mapping, else the
    /// Unicode default.
    pub(super) fn case_mapping(&self, code: u32, multibyte: bool, down: bool) -> std::result::Result<CaseMapping, Fault> {
        // No ASCII character cases to several (SpecialCasing has none).
        if let Some(special) = (multibyte && code >= 128).then(|| special(code, down)).flatten() {
            return Ok(special);
        }
        Ok(CaseMapping::One(self.mapped(byte_code(code, !multibyte))?
            .unwrap_or_else(|| if multibyte || code < 128 { simple(code, down) } else { code })))
    }

    /// buffer.h downcase or upcase of CODE.
    #[inline]
    pub(crate) fn of(&self, code: u32) -> std::result::Result<u32, Fault> {
        Ok(self.mapped(code)?.unwrap_or_else(|| simple(code, self.down)))
    }

    #[inline]
    pub(super) fn ascii_mapped(&self, byte: u8) -> std::result::Result<u32, Fault> {
        Ok(self.mapped(u32::from(byte))?.unwrap_or_else(|| u32::from(ascii_case(byte, self.down))))
    }

    #[inline]
    pub(super) fn unibyte_byte(&self, byte: u8) -> std::result::Result<u8, Fault> {
        let code = u32::from(byte);
        let mapped = self.mapped(byte_code(code, true))?.unwrap_or_else(|| if byte < 128 { u32::from(ascii_case(byte, self.down)) } else { code });
        Ok(Leaf::byte_case_result(mapped, code, self.down))
    }

    /// casefiddle.c `do_casify_natnum` of N, a character with its event
    /// modifiers, in a buffer that is MULTIBYTE or not: below 256 in a
    /// unibyte buffer it is a byte, cased as one.
    pub(super) fn natnum(&self, n: i64, multibyte: bool) -> std::result::Result<i64, Fault> {
        let code = u32::try_from(n & !FLAGS).expect("a character code below the modifier bits");
        let unibyte = code < 256 && !multibyte;
        let mapped = self.of(byte_code(code, unibyte))?;
        let mapped = if unibyte { u32::from(Leaf::byte_case_result(mapped, code, self.down)) } else { mapped };
        Ok(i64::from(mapped) | (n & FLAGS))
    }

    /// `upcase' or `downcase' of the character CODE in a buffer that is
    /// MULTIBYTE or not, as `Fcompare_strings` and completion fold one.
    #[inline]
    pub(crate) fn character(&self, code: u32, multibyte: bool) -> std::result::Result<u32, Fault> {
        match self.held(code, crate::lstring::MAX_CHAR + 1) {
            // Below 256 in a unibyte buffer, CODE is a byte and its case one.
            Some(cased) if multibyte || code >= 256 || (code | cased) < 128 => Ok(cased),
            _ => self.other_character(code, multibyte),
        }
    }

    /// `character` of what `held` does not answer.
    fn other_character(&self, code: u32, multibyte: bool) -> std::result::Result<u32, Fault> {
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
