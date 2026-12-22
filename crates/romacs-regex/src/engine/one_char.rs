//! One-character tests. A class whose answer for ASCII depends on the
//! character alone is a bitmap of the text's own bytes, case folding and
//! negation included.

use super::program::First;
use crate::emacs_char;
use crate::engine::class::{
    CHARSET_CLASS_BIT_SPACE, CHARSET_CLASS_BIT_WORD, PosixClassCaseMode, posix_class_bits_read_ascii_syntax,
    posix_class_bits_read_syntax, posix_class_matches, regex_char_to_unibyte, regex_scalar_char, regex_unibyte_to_char,
};
use crate::engine::syntax::{DefaultSyntaxLookup, SyntaxLookup};
use crate::engine::translate::{CaseTranslation, re_tr};
use crate::syntax_class::SyntaxClass;

#[derive(Clone)]
pub(crate) enum Kind {
    /// The case-folded character.
    Char(u32),
    Any,
    Set { negate: bool, bitmap: [u8; 32], ranges: Vec<(u32, u32)>, classes: u32 },
    Syntax { class: u8, negate: bool },
    Category { category: u8, negate: bool },
    /// Alternatives of one character each, none a union itself.
    Union(Vec<Class>),
}

impl Kind {
    pub(crate) fn reads_lookup(&self) -> bool {
        match self {
            Self::Syntax { .. } | Self::Category { .. } => true,
            Self::Set { classes, .. } => posix_class_bits_read_syntax(*classes),
            Self::Union(of) => of.iter().any(|class| class.kind.reads_lookup()),
            Self::Char(_) | Self::Any => false,
        }
    }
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
    fn takes_wide(&self) -> bool {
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
        First::new(Fold::ascii_of(fold, u32::from(lead)), fold.is_some_and(Fold::takes_wide))
    } else {
        First::new(fold.map_or(0, |fold| fold.wide), true)
    }
}

impl Class {
    pub(crate) fn new(kind: Kind, fold: Option<&Fold<'_>>) -> Self {
        let baked = |set| (false, set, set);
        let (host_ascii, hit, possible) = match &kind {
            Kind::Syntax { .. } | Kind::Category { .. } => (true, 0, u128::MAX),
            Kind::Union(_) => unreachable!("`Class::union` makes those"),
            Kind::Any => baked(!Fold::ascii_of(fold, u32::from(b'\n'))),
            Kind::Char(c) => baked(Fold::ascii_of(fold, *c)),
            Kind::Set { negate, bitmap, classes, .. } => {
                let bits = u128::from_le_bytes(std::array::from_fn(|i| bitmap[i]));
                let hit = fold.map_or(bits, |fold| {
                    (0..128).filter(|&c| bits >> c & 1 != 0).fold(0, |set, c| set | fold.from[c])
                });
                if posix_class_bits_read_ascii_syntax(*classes) {
                    // Only the host knows its table's words and spaces.
                    if *negate { (true, 0, !hit) } else { (true, hit, u128::MAX) }
                } else {
                    let set = fold.map_or(hit, |fold| hit | fold.set_extras(&kind, *classes));
                    baked(if *negate { !set } else { set })
                }
            }
        };
        let high = match &kind {
            Kind::Char(c) => *c >= 0x80 || fold.is_some_and(Fold::takes_wide),
            _ => true,
        };
        let first = First::new(possible, high);
        Self { ascii: [first_word(hit), first_word(hit >> 64)], host_ascii, kind, first }
    }

    /// One of OF. The members of a union among them join it, so that the
    /// test does not recur as deep as the pattern nests.
    pub(crate) fn union(of: Vec<Self>) -> Self {
        let mut union = Self { ascii: [0; 2], host_ascii: false, kind: Kind::Any, first: First::default() };
        let mut members = Vec::new();
        for class in of {
            union.ascii = std::array::from_fn(|i| union.ascii[i] | class.ascii[i]);
            union.host_ascii |= class.host_ascii;
            union.first = union.first.or(class.first);
            let Kind::Union(mut more) = class.kind else {
                members.push(class);
                continue;
            };
            // Move the fewer.
            if more.len() > members.len() { std::mem::swap(&mut more, &mut members); }
            members.append(&mut more);
        }
        union.kind = Kind::Union(members);
        union
    }

    pub(crate) fn first(&self) -> First {
        self.first
    }

    /// The one character it stands for, case-folded.
    pub(crate) fn only(&self) -> Option<u32> {
        if let Kind::Char(c) = self.kind { Some(c) } else { None }
    }

    /// The ASCII characters it can match as a set, and as syntax classes
    /// (bit `1 << class`). `None` when it is neither.
    pub(crate) fn lead(&self) -> Option<(u128, u16)> {
        let bit = |class: SyntaxClass| 1u16 << class as u16;
        match &self.kind {
            _ if !self.host_ascii => Some((self.first.ascii(), 0)),
            Kind::Syntax { class, negate } => {
                let classes = 1u16.checked_shl(u32::from(*class)).unwrap_or(0);
                Some((0, if *negate { !classes } else { classes }))
            }
            Kind::Set { negate: false, classes, .. } => {
                let reads = |of: u32, class| if classes & of != 0 { bit(class) } else { 0 };
                let ascii = u128::from(self.ascii[0]) | u128::from(self.ascii[1]) << 64;
                Some((ascii, reads(CHARSET_CLASS_BIT_SPACE, SyntaxClass::Whitespace) | reads(CHARSET_CLASS_BIT_WORD, SyntaxClass::Word)))
            }
            Kind::Union(of) => of.iter().try_fold((0, 0), |(ascii, classes), class| {
                class.lead().map(|(a, c)| (ascii | a, classes | c))
            }),
            _ => None,
        }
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

/// The members of SET below 64.
#[expect(clippy::cast_possible_truncation, reason = "the low half is what is wanted")]
pub(crate) const fn first_word(set: u128) -> u64 {
    set as u64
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

/// GNU `execute_charset`. Classes test the folded character, except in ASCII,
/// where a search skips to the syntax its text has (`Class::lead`).
fn in_set(kind: &Kind, reader: &Reader<'_>, code: u32, d: usize) -> bool {
    let Kind::Set { bitmap, ranges, classes, .. } = kind else { return false };
    let raw = !reader.multibyte && emacs_char::char_byte8_p(code);
    let folded = if raw { code } else { re_tr(reader.translate, code) };
    let in_classes = || {
        let tested = if code < 0x80 { code } else { folded };
        let mode = PosixClassCaseMode::from_translation(reader.translate);
        *classes != 0 && posix_class_matches((tested, code), *classes, Some(d), reader.syntax, mode)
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::pattern::regex_compile;

    /// A table unlike the standard one: `a` is whitespace, space punctuation,
    /// `_` and `-` word constituents.
    struct Odd;
    impl SyntaxLookup for Odd {
        fn char_syntax(&self, c: char) -> SyntaxClass {
            match c {
                'a' => SyntaxClass::Whitespace,
                ' ' => SyntaxClass::Punctuation,
                '_' | '-' => SyntaxClass::Word,
                _ => DefaultSyntaxLookup.char_syntax(c),
            }
        }
        fn char_has_category(&self, c: char, cat: u8) -> bool {
            DefaultSyntaxLookup.char_has_category(c, cat)
        }
    }

    const CLASSES: [&str; 17] = [
        "alnum", "alpha", "blank", "cntrl", "digit", "graph", "lower", "print", "punct", "space", "upper",
        "xdigit", "ascii", "word", "nonascii", "unibyte", "multibyte",
    ];

    fn sources() -> impl Iterator<Item = String> {
        let of_classes = CLASSES.iter().flat_map(|class| {
            [format!("[[:{class}:]]"), format!("[^[:{class}:]]"), format!("[-_[:{class}:]]"), format!("[[:{class}:]a]\\|\\s-")]
        });
        let plain = ["[^\n]", ".", "k", "\u{e9}", "[a-z]", "[^k]", "[[:word:][:digit:]]\\|[^x]", "\\sw", "\\S-", "\\cl", "\\Cl", "a\\|[0-9]"];
        of_classes.chain(plain.into_iter().map(String::from))
    }

    /// The bitmap of a class, the first-byte set and the syntax lead all
    /// agree with the test of the character itself.
    #[test]
    fn an_ascii_byte_answers_as_its_character() {
        for source in sources() {
            for fold in [false, true] {
                let pattern = regex_compile(&source, false, fold).expect("compiles");
                for class in &pattern.program.classes {
                    for syntax in [&DefaultSyntaxLookup as &dyn SyntaxLookup, &Odd] {
                        let reader = Reader { translate: pattern.translation(), syntax, multibyte: true };
                        for byte in 0..0x80u8 {
                            let accepts = class.accepts(&reader, u32::from(byte), 0);
                            assert_eq!(class.step(&reader, &[byte], 0) == 1, accepts, "{source:?} fold={fold} {byte:#x}");
                            assert!(!accepts || class.first().has(byte), "{source:?} fold={fold} {byte:#x}");
                            let class_bit = syntax.char_syntax(char::from(byte)) as u16;
                            assert!(
                                !accepts || class.lead().is_none_or(|(ascii, classes)| ascii >> byte & 1 != 0 || classes >> class_bit & 1 != 0),
                                "{source:?} fold={fold} {byte:#x}"
                            );
                        }
                    }
                }
            }
        }
    }
}
