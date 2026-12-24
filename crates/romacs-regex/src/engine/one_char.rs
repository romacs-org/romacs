//! One-character tests. A class whose answer for ASCII depends on the
//! character alone is a bitmap of the text's own bytes, case folding and
//! negation included.

use super::gap;
use super::program::First;
use crate::emacs_char;
use crate::engine::class::{
    CHARSET_CLASS_BIT_SPACE, CHARSET_CLASS_BIT_WORD, PosixClassCaseMode, posix_class_bits_read_ascii_syntax,
    posix_class_bits_read_syntax, posix_class_matches, regex_char_to_unibyte, regex_scalar_char,
};
use crate::engine::facts::{Facts, Tables, class_at, text_char};
use crate::engine::translate::{CaseTranslation, re_tr};
use crate::standard::Standard;
use crate::syntax_class::SyntaxClass;
use std::ops::Range;

#[derive(Clone)]
pub(crate) enum Kind {
    /// The case-folded character.
    Char(u32),
    Any,
    /// The ranges are in order and apart.
    Set { negate: bool, bitmap: [u8; 32], ranges: Vec<(u32, u32)>, classes: u32 },
    Syntax { class: u8, negate: bool },
    Category { category: u8, negate: bool },
    /// Alternatives of one character each, none a union itself.
    Union(Vec<Class>),
}

impl Kind {
    /// Whether a bracket class in it asks for an ASCII character's syntax.
    fn has_ascii_syntax_class(&self) -> bool {
        match self {
            Self::Set { classes, .. } => posix_class_bits_read_ascii_syntax(*classes),
            Self::Union(of) => of.iter().any(|class| class.kind.has_ascii_syntax_class()),
            _ => false,
        }
    }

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
    /// An ASCII character outside `ascii` still has to be tested.
    host_ascii: bool,
    kind: Kind,
    first: First,
}

/// What a test reads beside the character.
#[derive(Clone, Copy)]
pub(crate) struct Reader<'a> {
    pub(crate) translate: Option<&'a CaseTranslation>,
    pub(crate) facts: Option<&'a Facts<'a>>,
    /// Where the text begins in the whole, by which facts are asked for.
    pub(crate) base: usize,
    pub(crate) multibyte: bool,
    pub(crate) kin: Option<&'a Kin>,
}

/// For each ASCII character, those a bracket class tests for a character
/// that folds to it: itself and every one that folds to it. GNU's compiler
/// sets a class's members in the bitmap, each with its folded character,
/// and its matcher looks there for the folded one.
#[derive(Clone)]
pub(crate) struct Kin(Box<[u128; 128]>);

impl Kin {
    /// `None` where only the character itself is tested.
    pub(crate) fn of(classes: &[Class], fold: Option<&Fold<'_>>) -> Option<Self> {
        let fold = fold.filter(|_| classes.iter().any(|class| class.kind.has_ascii_syntax_class()))?;
        Some(Self(Box::new(std::array::from_fn(|c| fold.from[c] | 1 << c))))
    }
}

impl Reader<'_> {
    /// The class of CODE, were it the character at D.
    #[inline]
    fn class(&self, code: u32, d: usize) -> SyntaxClass {
        class_at(self.facts, code, self.base + d)
    }

    /// The class of CODE in TABLE.
    #[inline]
    pub(crate) fn class_in(&self, table: u64, code: u32) -> SyntaxClass {
        self.facts.map_or_else(|| Standard.class(table, code), |facts| facts.class(table, code))
    }

    /// The table of the character at D, and how far around it holds.
    pub(crate) fn stretch(&self, d: usize) -> (u64, Range<usize>) {
        let Some(run) = self.facts.map(|facts| facts.run_at(self.base + d)) else { return (0, 0..usize::MAX) };
        (run.table, run.start.saturating_sub(self.base)..run.end - self.base)
    }

    fn member(&self, set: u8, code: u32) -> bool {
        let code = u32::from(regex_scalar_char(code));
        self.facts.map_or_else(|| Standard.member(set, code), |facts| facts.member(set, code))
    }

    /// The ASCII characters whose syntax can decide for CODE, itself ASCII.
    /// `None` if a character past ASCII decides.
    pub(crate) fn kin(&self, code: u8) -> Option<u128> {
        let Some(Kin(kin)) = self.kin else { return Some(1 << code) };
        kin.get(re_tr(self.translate, u32::from(code)) as usize).map(|kin| kin | 1 << code)
    }
}

/// The members of SET.
pub(crate) fn members(mut set: u128) -> impl Iterator<Item = u8> {
    std::iter::from_fn(move || {
        let lowest = u8::try_from(set.trailing_zeros()).ok().filter(|&c| c < 0x80)?;
        set &= set - 1;
        Some(lowest)
    })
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
    pub(super) fn takes_wide(&self) -> bool {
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

/// The bytes that can begin a literal whose folded text starts with LEAD. One
/// that folds out of ASCII is itself in a unibyte pattern and text.
pub(crate) fn literal_first(lead: u8, fold: Option<&Fold<'_>>) -> First {
    if lead < 0x80 {
        let own = fold.map_or(0, |fold| fold.wide) & 1 << lead;
        First::new(Fold::ascii_of(fold, u32::from(lead)) | own, fold.is_some_and(Fold::takes_wide))
    } else {
        First::new(fold.map_or(0, |fold| fold.wide), true)
    }
}

impl Class {
    pub(crate) fn new(kind: Kind, fold: Option<&Fold<'_>>) -> Self {
        // A character folding out of ASCII is another one in unibyte text.
        let wide = fold.map_or(0, |fold| fold.wide);
        let baked = |set| (wide != 0, set & !wide, set | wide);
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
    /// test does not recur as deep as the pattern nests. One the class's own
    /// bits tell is left out.
    pub(crate) fn union(of: Vec<Self>) -> Self {
        let mut union = Self { ascii: [0; 2], host_ascii: false, kind: Kind::Any, first: First::default() };
        let mut members = Vec::new();
        for class in of {
            union.ascii = std::array::from_fn(|i| union.ascii[i] | class.ascii[i]);
            union.host_ascii |= class.host_ascii;
            union.first = union.first.or(class.first);
            let Kind::Union(mut more) = class.kind else {
                if class.tested() != 0 { members.push(class); }
                continue;
            };
            // Move the fewer.
            if more.len() > members.len() { std::mem::swap(&mut more, &mut members); }
            members.append(&mut more);
        }
        union.kind = Kind::Union(members);
        union
    }

    /// How many tests of a character it takes, beyond a look at the bits.
    pub(crate) fn tested(&self) -> usize {
        match &self.kind {
            Kind::Union(of) => of.len(),
            Kind::Char(c) => usize::from(self.host_ascii || *c >= 0x80 || self.first.has(0x80)),
            _ => 1,
        }
    }

    pub(crate) fn first(&self) -> First {
        self.first
    }

    /// The one character it stands for, case-folded.
    pub(crate) fn only(&self) -> Option<u32> {
        if let Kind::Char(c) = self.kind { Some(c) } else { None }
    }

    #[cfg(test)]
    pub(crate) fn ranges(&self) -> &[(u32, u32)] {
        if let Kind::Set { ranges, .. } = &self.kind { ranges } else { &[] }
    }

    /// The ASCII characters it can match as a set, and as syntax classes
    /// (bit `1 << class`). `None` when it is neither.
    pub(crate) fn lead(&self) -> Option<(u128, u16)> {
        let bit = |class: SyntaxClass| 1u16 << class as u16;
        let ascii = u128::from(self.ascii[0]) | u128::from(self.ascii[1]) << 64;
        match &self.kind {
            _ if !self.host_ascii => Some((self.first.ascii(), 0)),
            Kind::Syntax { class, negate } => {
                let classes = 1u16.checked_shl(u32::from(*class)).unwrap_or(0);
                Some((0, if *negate { !classes } else { classes }))
            }
            Kind::Set { negate: false, classes, .. } => {
                if !posix_class_bits_read_ascii_syntax(*classes) { return None; }
                let reads = |of: u32, class| if classes & of != 0 { bit(class) } else { 0 };
                Some((ascii, reads(CHARSET_CLASS_BIT_SPACE, SyntaxClass::Whitespace) | reads(CHARSET_CLASS_BIT_WORD, SyntaxClass::Word)))
            }
            Kind::Union(of) => of.iter().try_fold((ascii, 0), |(ascii, classes), class| {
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
        gap::step(self.tested());
        let Some((code, len)) = text_char(text, d, reader.multibyte) else { return 0 };
        if self.accepts(reader, code, d) { len } else { 0 }
    }

    fn accepts(&self, reader: &Reader<'_>, code: u32, d: usize) -> bool {
        match &self.kind {
            Kind::Union(of) => of.iter().any(|class| class.accepts(reader, code, d)),
            Kind::Char(wanted) => char_equal(reader, code, *wanted),
            Kind::Any => re_tr(reader.translate, code) != u32::from(b'\n'),
            Kind::Syntax { class, negate } => (reader.class(code, d) as u8 == *class) != *negate,
            Kind::Category { category, negate } => reader.member(*category, code) != *negate,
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
        let reader = Reader { translate: Some(self.table), facts: None, base: 0, multibyte: true, kin: None };
        (0..0x80u32).filter(|&c| in_set(kind, &reader, c, 0)).fold(0, |set, c| set | 1 << c)
    }
}

/// GNU `execute_charset`: the bitmap and the ranges hold folded characters,
/// and a class tests the folded character, or its [`Kin`] in ASCII.
fn in_set(kind: &Kind, reader: &Reader<'_>, code: u32, d: usize) -> bool {
    let Kind::Set { bitmap, ranges, classes, .. } = kind else { return false };
    let raw = !reader.multibyte && emacs_char::char_byte8_p(code);
    let folded = if raw { code } else { re_tr(reader.translate, code) };
    let mode = PosixClassCaseMode::from_translation(reader.translate);
    let holds = |tested, classes| posix_class_matches((tested, code), classes, || reader.class(tested, d), mode);
    if let Some(b) = regex_char_to_unibyte(folded) {
        // The bitmap shows every other class.
        let by_syntax = classes & (CHARSET_CLASS_BIT_SPACE | CHARSET_CLASS_BIT_WORD);
        return bitmap[usize::from(b / 8)] >> (b % 8) & 1 != 0 || (b.is_ascii() && by_syntax != 0 && match reader.kin {
            None => holds(folded, by_syntax),
            Some(kin) => members(kin.0[usize::from(b)]).any(|c| holds(u32::from(c), by_syntax)),
        });
    }
    let wide = if reader.multibyte { folded } else { code };
    let after = ranges.partition_point(|&(_, hi)| hi < wide);
    ranges.get(after).is_some_and(|&(lo, _)| lo <= wide) || (*classes != 0 && holds(wide, *classes))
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
    use crate::engine::syntax_lead::{LeadMemo, SyntaxLead};

    /// A table unlike the standard one: `a` is whitespace, space punctuation,
    /// `_` and `-` word constituents.
    struct Odd;
    impl Tables for Odd {
        fn class(&self, _: u64, code: u32) -> SyntaxClass {
            match char::from_u32(code) {
                Some('a') => SyntaxClass::Whitespace,
                Some(' ') => SyntaxClass::Punctuation,
                Some('_' | '-') => SyntaxClass::Word,
                _ => Standard.class(0, code),
            }
        }
        fn member(&self, set: u8, code: u32) -> bool {
            Standard.member(set, code)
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
                    for facts in [None, Some(&Facts::new(&Odd as &dyn Tables))] {
                        let reader = Reader { translate: pattern.translation(), facts, base: 0, multibyte: true, kin: pattern.program.kin.as_ref() };
                        for byte in 0..0x80u8 {
                            let accepts = class.accepts(&reader, u32::from(byte), 0);
                            assert_eq!(class.step(&reader, &[byte], 0) == 1, accepts, "{source:?} fold={fold} {byte:#x}");
                            assert!(!accepts || class.first().has(byte), "{source:?} fold={fold} {byte:#x}");
                            let admits = |(bytes, classes)| SyntaxLead { bytes, classes }.admits(byte, 0, &mut LeadMemo::new(), &reader);
                            assert!(!accepts || class.lead().is_none_or(admits), "{source:?} fold={fold} {byte:#x}");
                        }
                    }
                }
            }
        }
    }
}
