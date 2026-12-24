//! Bracket expressions (`[...]`).
//!
//! GNU: `regex_compile`'s `case '['` and the range-table work area
//! (`SETUP_ASCII_RANGE`, `SETUP_MULTIBYTE_RANGE`) in regex-emacs.c.

use crate::emacs_char;
use crate::engine::class::{
    PosixCharClassKind, parse_posix_char_class, regex_char_to_unibyte,
};
use crate::engine::gap;
use crate::engine::parse::RegexCompileError;
use crate::engine::subject::Quit;
use crate::engine::translate::CaseTranslation;

/// The set after a `[`, and whether it is negated.
pub(crate) fn parse_charset<'a>(
    pattern: &[u8],
    pos: &mut usize,
    multibyte: bool,
    translate: Option<&'a CaseTranslation>,
    quit: Quit<'a>,
) -> Result<(bool, Charset<'a>), RegexCompileError> {
    let negate = pattern.get(*pos) == Some(&b'^');
    *pos += usize::from(negate);
    let mut set = Charset { bitmap: [0; 32], ranges: Vec::new(), room: ROOM, classes: 0, multibyte, translate, quit };
    set.parse(pattern, pos)?;
    Ok((negate, set))
}

/// Members read between looks for a quit.
const POLL: usize = 64;
/// Ranges kept as they come before they are first merged.
const ROOM: usize = 1024;
/// Ranges a set may have. GNU's compiled pattern has room for a tenth.
const MAX_RANGES: usize = 1 << 16;

pub(crate) struct Charset<'a> {
    pub(crate) bitmap: [u8; 32],
    /// In order and apart once parsed.
    pub(crate) ranges: Vec<(u32, u32)>,
    /// How many there may be before the next merge.
    room: usize,
    pub(crate) classes: u32,
    multibyte: bool,
    translate: Option<&'a CaseTranslation>,
    quit: Quit<'a>,
}

impl Charset<'_> {
    fn parse(&mut self, pattern: &[u8], pos: &mut usize) -> Result<(), RegexCompileError> {
        let start = *pos;
        let mut pending = None;
        let mut members = 0;
        // Whether a `:]` may lie ahead: one look to the end finds none for all.
        let mut named = true;
        while *pos < pattern.len() {
            members += 1;
            gap::step(1);
            if members % POLL == 0 && (self.quit)() { return Err(RegexCompileError::quit()); }
            if self.ranges.len() > MAX_RANGES { return Err(RegexCompileError::too_big()); }
            if named && pattern[*pos..].starts_with(b"[:") {
                if let Some((class, len)) = parse_posix_char_class(&pattern[*pos..])? {
                    self.flush(pending.take());
                    self.add_class(class);
                    *pos += len;
                    continue;
                }
                named = false;
            }
            // Backslash is ordinary inside a bracket expression. A closing
            // bracket is literal only as the first member (after any ^).
            if pattern[*pos] == b']' && *pos != start {
                *pos += 1;
                self.flush(pending);
                self.merge();
                return Ok(());
            }
            let ch = self.read(pattern, pos);
            if ch == u32::from(b'-')
                && pattern.get(*pos) != Some(&b']')
                && let Some(lo) = pending.take()
            {
                if *pos == pattern.len() {
                    return Err(RegexCompileError::new(
                        "Premature end of regular expression",
                    ));
                }
                let hi = self.read(pattern, pos);
                self.add_range(lo, hi);
            } else {
                self.flush(pending.replace(ch));
            }
        }
        Err(RegexCompileError::new("Unmatched [ or [^"))
    }

    fn read(&self, pattern: &[u8], pos: &mut usize) -> u32 {
        let (ch, len) = if self.multibyte {
            emacs_char::string_char(&pattern[*pos..])
        } else {
            (u32::from(pattern[*pos]), 1)
        };
        *pos += len;
        ch
    }

    fn flush(&mut self, pending: Option<u32>) {
        if let Some(ch) = pending {
            self.add_range(ch, ch);
        }
    }

    fn set(&mut self, byte: u8) {
        self.bitmap[usize::from(byte / 8)] |= 1 << (byte % 8);
    }

    /// A character folding out of ASCII is a range, and its own bit.
    fn translated_byte(&mut self, byte: u8) {
        let code = self.translate.map_or(u32::from(byte), |table| table.translate(u32::from(byte)));
        if code >= 0x80 { self.push(code, code); }
        self.set(regex_char_to_unibyte(code).unwrap_or(byte));
    }

    fn add_range(&mut self, mut lo: u32, hi: u32) {
        if lo > hi || (emacs_char::char_byte8_p(hi) && lo >= 0x80 && !emacs_char::char_byte8_p(lo))
        {
            return;
        }
        if lo < 0x80 {
            let last = hi.min(0x7F);
            for ch in lo..=last {
                self.translated_byte(emacs_char::char_to_byte8(ch));
            }
            lo = if emacs_char::char_byte8_p(hi) {
                emacs_char::unibyte_to_char(0x80)
            } else {
                last + 1
            };
        }
        if lo > hi {
            return;
        }
        if emacs_char::char_byte8_p(lo) {
            for byte in emacs_char::char_to_byte8(lo)..=emacs_char::char_to_byte8(hi) {
                self.set(byte);
            }
        } else if self.multibyte {
            self.add_multibyte_range(lo, hi);
        } else if let (Ok(first), Ok(last)) = (u8::try_from(lo), u8::try_from(hi)) {
            // The ASCII part was consumed above. Unibyte high bytes
            // denote raw byte8 characters, never case-folded letters.
            for byte in first..=last {
                self.set(byte);
            }
        }
    }

    // GNU SETUP_MULTIBYTE_RANGE includes the original range and its
    // case-canonical image. A byte translation belongs in the bitmap.
    fn add_multibyte_range(&mut self, lo: u32, hi: u32) {
        self.push(lo, hi);
        let Some(table) = self.translate else { return };
        for code in lo..=hi {
            // The compiler asks again, and stops.
            if code > lo && (code - lo).is_multiple_of(1 << 14) && (self.quit)() { return; }
            gap::step(1);
            let translated = table.translate(code);
            if let Some(byte) = regex_char_to_unibyte(translated) {
                self.set(byte);
            }
            if !(lo..=hi).contains(&translated) {
                self.push(translated, translated);
            }
        }
    }

    /// Merging only when they have doubled keeps this linear, but for a sort.
    fn push(&mut self, lo: u32, hi: u32) {
        self.ranges.push((lo, hi));
        if self.ranges.len() > self.room {
            self.merge();
            self.room = 2 * self.ranges.len() + ROOM;
        }
    }

    fn merge(&mut self) {
        gap::step(self.ranges.len());
        self.ranges.sort_unstable();
        self.ranges.dedup_by(|next, last| {
            let joins = next.0 <= last.1.saturating_add(1);
            if joins { last.1 = last.1.max(next.1); }
            joins
        });
    }

    // GNU sets both raw and translated bitmap bits, for ASCII only.
    // Other codes are tested against the class bits at match time.
    fn add_class(&mut self, class: PosixCharClassKind) {
        use PosixCharClassKind as Class;
        self.classes |= class as u32;
        let add = |b| {
            self.set(b);
            if self.translate.is_some() {
                self.translated_byte(b);
            }
        };
        let letters = (b'A'..=b'Z').chain(b'a'..=b'z');
        match class {
            Class::Alpha => letters.for_each(add),
            Class::Digit => (b'0'..=b'9').for_each(add),
            Class::Alnum | Class::Word => letters.chain(b'0'..=b'9').for_each(add),
            Class::Blank => [b' ', b'\t'].into_iter().for_each(add),
            Class::Upper => (b'A'..=b'Z').for_each(add),
            Class::Lower => (b'a'..=b'z').for_each(add),
            Class::Punct => (0u8..=127).filter(u8::is_ascii_punctuation).for_each(add),
            Class::Print => (0x20..=0x7E).for_each(add),
            Class::Graph => (0x21..=0x7E).for_each(add),
            // GNU ISCNTRL excludes DEL.
            Class::Cntrl => (0..=0x1F).for_each(add),
            Class::Xdigit => (b'0'..=b'9')
                .chain(b'A'..=b'F')
                .chain(b'a'..=b'f')
                .for_each(add),
            Class::Ascii | Class::Unibyte => (0..=0x7F).for_each(add),
            Class::NonAscii | Class::Multibyte => self.push(0x80, emacs_char::MAX_CHAR),
            // A buffer may classify newline as comment-end. Never bake
            // standard whitespace into a table-dependent class.
            Class::Space => {}
        }
    }
}
