//! One-character tests. A class whose answer for ASCII depends on the
//! character alone is a bitmap of the text's own bytes, case folding and
//! negation included.

use super::program::First;
use crate::emacs_char;
use crate::engine::class::{
    PosixClassCaseMode, class_bits_widen_ascii_bitmap, posix_class_matches, regex_char_to_unibyte,
    regex_scalar_char, regex_unibyte_to_char,
};
use crate::engine::syntax::{DefaultSyntaxLookup, SyntaxLookup};
use crate::engine::translate::{CaseTranslation, re_tr};

#[derive(Clone)]
pub(crate) enum Kind {
    /// The case-folded character.
    Char(u32),
    Any,
    Set { negate: bool, bitmap: [u8; 32], ranges: Vec<(u32, u32)>, classes: u32 },
    Syntax { class: u8, negate: bool },
    Category { category: u8, negate: bool },
    /// Alternatives of one character each.
    Union(Vec<Class>),
}

#[derive(Clone)]
pub(crate) struct Class {
    ascii: [u64; 2],
    /// An ASCII character outside `ascii` still has to ask the host.
    host_ascii: bool,
    kind: Kind,
    first: First,
}

/// What a test reads beside the character.
#[derive(Clone, Copy)]
pub(crate) struct Reader<'a> {
    pub(crate) translate: Option<&'a CaseTranslation>,
    pub(crate) syntax: &'a dyn SyntaxLookup,
    pub(crate) multibyte: bool,
}

/// Which ASCII characters fold to each ASCII character, and which fold out
/// of ASCII: one pass over the case table per compiled pattern.
pub(crate) struct Fold<'a> {
    table: &'a CaseTranslation,
    from: [u128; 128],
    wide: u128,
}

impl<'a> Fold<'a> {
    pub(crate) fn new(table: &'a CaseTranslation) -> Self {
        let mut fold = Self { table, from: [0; 128], wide: 0 };
        for byte in 0..0x80u32 {
            match fold.from.get_mut(table.translate(byte) as usize) {
                Some(set) => *set |= 1 << byte,
                None => fold.wide |= 1 << byte,
            }
        }
        fold
    }

    /// Whether a character past ASCII might fold into it.
    fn from_wide(&self) -> bool {
        self.table.table.is_some()
    }

    /// The ASCII characters that fold to WANTED.
    fn ascii_of(fold: Option<&Self>, wanted: u32) -> u128 {
        match (fold, wanted < 0x80) {
            (None, true) => 1 << wanted,
            (None, false) => 0,
            (Some(fold), true) => fold.from[wanted as usize],
            (Some(fold), false) => (0..0x80u32)
                .filter(|&byte| fold.wide >> byte & 1 != 0 && fold.table.translate(byte) == wanted)
                .fold(0, |set, byte| set | 1 << byte),
        }
    }
}

/// The bytes that can begin a literal whose folded text starts with LEAD.
pub(crate) fn literal_first(lead: u8, fold: Option<&Fold<'_>>) -> First {
    if lead < 0x80 {
        First::new(Fold::ascii_of(fold, u32::from(lead)), fold.is_some_and(Fold::from_wide))
    } else {
        First::new(fold.map_or(0, |fold| fold.wide), true)
    }
}

impl Class {
    pub(crate) fn new(kind: Kind, fold: Option<&Fold<'_>>) -> Self {
        let baked = |set| (false, set, set);
        let (host_ascii, hit, possible) = match &kind {
            Kind::Syntax { .. } | Kind::Category { .. } => (true, 0, u128::MAX),
            Kind::Union(of) => of.iter().fold((false, 0, 0), |(host, hit, possible), class| {
                let ascii = class.ascii.map(u128::from);
                (host || class.host_ascii, hit | ascii[0] | ascii[1] << 64, possible | class.first.ascii())
            }),
            Kind::Any => baked(!Fold::ascii_of(fold, u32::from(b'\n'))),
            Kind::Char(c) => baked(Fold::ascii_of(fold, *c)),
            Kind::Set { negate, bitmap, classes, .. } => {
                let bits = u128::from_le_bytes(std::array::from_fn(|i| bitmap[i]));
                let hit = fold.map_or(bits, |fold| {
                    (0..128).filter(|&c| bits >> c & 1 != 0).fold(0, |set, c| set | fold.from[c])
                });
                if class_bits_widen_ascii_bitmap(*classes, false) {
                    // Only the host knows its table's words and spaces.
                    if *negate { (true, 0, !hit) } else { (true, hit, u128::MAX) }
                } else {
                    let set = fold.map_or(hit, |fold| hit | fold.set_extras(&kind, *classes));
                    baked(if *negate { !set } else { set })
                }
            }
        };
        let high = match &kind {
            Kind::Union(of) => of.iter().any(|class| class.first.has(0x80)),
            Kind::Char(c) => *c >= 0x80 || fold.is_some_and(Fold::from_wide),
            _ => true,
        };
        let first = First::new(possible, high);
        Self { ascii: [first_word(hit), first_word(hit >> 64)], host_ascii, kind, first }
    }

    pub(crate) fn first(&self) -> First {
        self.first
    }

    /// Length of the character at D if it matches, else 0.
    #[inline]
    pub(crate) fn step(&self, reader: &Reader<'_>, text: &[u8], d: usize) -> usize {
        let byte = text[d];
        if byte < 0x80 {
            if (self.ascii[usize::from(byte >> 6)] >> (byte & 63)) & 1 != 0 { return 1; }
            if !self.host_ascii { return 0; }
        }
        self.step_slow(reader, text, d)
    }

    #[inline(never)]
    fn step_slow(&self, reader: &Reader<'_>, text: &[u8], d: usize) -> usize {
        let (code, len) = if reader.multibyte {
            emacs_char::string_char(&text[d..])
        } else {
            (regex_unibyte_to_char(text[d]), 1)
        };
        if self.accepts(reader, code, d) { len } else { 0 }
    }

    fn accepts(&self, reader: &Reader<'_>, code: u32, d: usize) -> bool {
        match &self.kind {
            Kind::Union(of) => of.iter().any(|class| class.accepts(reader, code, d)),
            Kind::Char(wanted) => char_equal(reader, code, *wanted),
            Kind::Any => re_tr(reader.translate, code) != u32::from(b'\n'),
            Kind::Syntax { class, negate } => {
                let c = emacs_char::EmacsChar::from_code_unchecked(code);
                (reader.syntax.emacs_char_syntax_at(c, d) as u8 == *class) != *negate
            }
            Kind::Category { category, negate } => {
                reader.syntax.char_has_category(regex_scalar_char(code), *category) != *negate
            }
            Kind::Set { negate, .. } => in_set(&self.kind, reader, code, d) != *negate,
        }
    }
}

fn first_word(set: u128) -> u64 {
    (set & u128::from(u64::MAX)) as u64
}

impl Fold<'_> {
    /// What a set's bitmap does not show under folding: `[:upper:]` admits
    /// both cases, and a character folding out of ASCII is in the ranges.
    fn set_extras(&self, kind: &Kind, classes: u32) -> u128 {
        if classes == 0 && self.wide == 0 { return 0; }
        let reader = Reader { translate: Some(self.table), syntax: &DefaultSyntaxLookup, multibyte: true };
        (0..0x80u32).filter(|&c| in_set(kind, &reader, c, 0)).fold(0, |set, c| set | 1 << c)
    }
}

/// GNU `execute_charset`. Classes test the character before folding.
fn in_set(kind: &Kind, reader: &Reader<'_>, code: u32, d: usize) -> bool {
    let Kind::Set { bitmap, ranges, classes, .. } = kind else { return false };
    let raw = !reader.multibyte && emacs_char::char_byte8_p(code);
    let folded = if raw { code } else { re_tr(reader.translate, code) };
    let in_classes = || {
        let mode = PosixClassCaseMode::from_translation(reader.translate);
        *classes != 0 && posix_class_matches(code, *classes, Some(d), reader.syntax, mode)
    };
    if let Some(b) = regex_char_to_unibyte(folded) {
        return bitmap[usize::from(b / 8)] >> (b % 8) & 1 != 0 || (b.is_ascii() && in_classes());
    }
    let wide = if reader.multibyte { folded } else { code };
    ranges.iter().any(|&(lo, hi)| (lo..=hi).contains(&wide)) || in_classes()
}

/// Whether text character CODE matches the folded pattern character WANTED.
/// Unibyte text compares bytes and folds only ASCII.
pub(crate) fn char_equal(reader: &Reader<'_>, code: u32, wanted: u32) -> bool {
    if reader.multibyte {
        return re_tr(reader.translate, code) == wanted;
    }
    let Some(byte) = regex_char_to_unibyte(code) else { return false };
    let folded = if byte.is_ascii() {
        regex_char_to_unibyte(re_tr(reader.translate, code)).unwrap_or(byte)
    } else {
        byte
    };
    regex_char_to_unibyte(wanted) == Some(folded)
}
