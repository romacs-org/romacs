//! What a match reads: the text, its end, the host's tables and point, and
//! the assertions that test a position without consuming.
//!
//! GNU: `AT_WORD_BOUNDARY`, `WORDCHAR_P` and the assertion opcodes of
//! `re_match_2_internal` in regex-emacs.c.

use crate::emacs_char;
use crate::engine::class::regex_unibyte_to_char;
use crate::engine::one_char::Reader;
use crate::engine::pattern::CompiledPattern;
use crate::engine::run::Stop;
use crate::engine::syntax::SyntaxLookup;
use crate::syntax_class::SyntaxClass;

/// Whether the host wants a search or a compilation to stop. It must not run
/// Lisp.
pub type Quit<'a> = &'a dyn Fn() -> bool;

/// The immutable input to one match.
#[derive(Clone, Copy)]
pub(crate) struct Subject<'a> {
    pub(crate) pattern: &'a CompiledPattern,
    pub(crate) text: &'a [u8],
    pub(crate) stop: usize,
    pub(crate) syntax: &'a dyn SyntaxLookup,
    pub(crate) point: usize,
    pub(crate) quit: Quit<'a>,
}

/// A test of a position that consumes nothing.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Assertion {
    LineStart,
    LineEnd,
    TextStart,
    TextEnd,
    Point,
    WordBound,
    NotWordBound,
    WordStart,
    WordEnd,
    SymbolStart,
    SymbolEnd,
}

impl Assertion {
    /// Whether it asks the syntax table.
    pub(crate) fn reads_syntax(self) -> bool {
        !matches!(self, Self::LineStart | Self::LineEnd | Self::TextStart | Self::TextEnd | Self::Point)
    }
}

impl<'a> Subject<'a> {
    /// Look for `C-g`.
    pub(super) fn poll(&self) -> Result<(), Stop> {
        if (self.quit)() { Err(Stop::Quit) } else { Ok(()) }
    }

    pub(crate) fn reader(&self) -> Reader<'a> {
        Reader {
            translate: self.pattern.translation(),
            syntax: self.syntax,
            multibyte: self.pattern.target_multibyte(),
            kin: self.pattern.program.kin.as_ref(),
        }
    }

    /// GNU's `wordbeg` and `symbeg` use the ordinary `PREFETCH`, so they
    /// fail at the match limit. The boundaries and ends look past it.
    #[inline]
    pub(crate) fn holds(&self, assertion: Assertion, d: usize) -> bool {
        let (text, syntax) = (self.text, self.syntax);
        let multibyte = self.pattern.target_multibyte();
        match assertion {
            Assertion::LineStart => d == 0 || text[d - 1] == b'\n',
            Assertion::LineEnd => d >= text.len() || text[d] == b'\n',
            Assertion::TextStart => d == 0,
            Assertion::TextEnd => d == text.len(),
            Assertion::Point => d == self.point,
            Assertion::WordBound => assert_word_boundary(text, d, multibyte, syntax),
            Assertion::NotWordBound => !assert_word_boundary(text, d, multibyte, syntax),
            Assertion::WordStart => d < self.stop && assert_word_beg(text, d, multibyte, syntax),
            Assertion::WordEnd => assert_word_end(text, d, multibyte, syntax),
            Assertion::SymbolStart => d < self.stop && assert_sym_beg(text, d, multibyte, syntax),
            Assertion::SymbolEnd => assert_sym_end(text, d, multibyte, syntax),
        }
    }
}

/// The Emacs character at `pos` and its length.
#[inline]
pub(crate) fn text_char(text: &[u8], pos: usize, target_multibyte: bool) -> Option<(u32, usize)> {
    if pos >= text.len() {
        return None;
    }
    if target_multibyte {
        Some(emacs_char::string_char(&text[pos..]))
    } else {
        Some((regex_unibyte_to_char(text[pos]), 1))
    }
}

/// Start byte of the character before `pos`.
#[inline]
fn prev_char_start(text: &[u8], pos: usize, target_multibyte: bool) -> Option<usize> {
    if pos == 0 {
        return None;
    }
    if !target_multibyte {
        return Some(pos - 1);
    }
    let mut p = pos - 1;
    while p > 0 && (text[p] & 0xC0) == 0x80 {
        p -= 1;
    }
    Some(p)
}

/// Character and syntax class at `pos`.  Keeping the character lets GNU word
/// boundaries distinguish adjacent word constituents from different scripts.
#[inline]
fn char_and_syntax(
    text: &[u8],
    pos: usize,
    target_multibyte: bool,
    syntax: &dyn SyntaxLookup,
) -> Option<(emacs_char::EmacsChar, SyntaxClass)> {
    text_char(text, pos, target_multibyte).map(|(c, _)| {
        let c = emacs_char::EmacsChar::from_code_unchecked(c);
        (c, syntax.emacs_char_syntax_at(c, pos))
    })
}

/// Is the char at `pos` a word OR symbol constituent?  (`false` past the ends.)
#[inline]
fn char_is_symbol(
    text: &[u8],
    pos: usize,
    target_multibyte: bool,
    syntax: &dyn SyntaxLookup,
) -> bool {
    text_char(text, pos, target_multibyte).is_some_and(|(c, _)| {
        let s = syntax.emacs_char_syntax_at(emacs_char::EmacsChar::from_code_unchecked(c), pos);
        s == SyntaxClass::Word || s == SyntaxClass::Symbol
    })
}

/// `\b` word boundary (mirrors GNU `regex-emacs.c` `case wordbound`).
#[inline]
fn assert_word_boundary(
    text: &[u8],
    d: usize,
    target_multibyte: bool,
    syntax: &dyn SyntaxLookup,
) -> bool {
    // GNU Case 1 (regex-emacs.c:4972-4974): a position at the beginning or end
    // of the searched region is *unconditionally* a word boundary — `\b`
    // succeeds and `\B` fails there, regardless of the adjacent character's
    // word syntax.  The previous neighbour-only computation treated the missing
    // edge character as non-word, so `\b` wrongly failed (and `\B` matched) at
    // the edges of a string / accessible buffer region whenever the adjacent
    // character was not a word constituent (e.g. `\b` on "." or the empty
    // string).  `d == 0` is AT_STRINGS_BEG and `d == text.len()` is
    // AT_STRINGS_END (the same edges `BegBuf` / `EndBuf` use).
    if d == 0 || d == text.len() {
        return true;
    }
    let previous = prev_char_start(text, d, target_multibyte)
        .and_then(|p| char_and_syntax(text, p, target_multibyte, syntax));
    let current = char_and_syntax(text, d, target_multibyte, syntax);
    match (previous, current) {
        (Some((_, previous)), Some((_, current))) => {
            (previous == SyntaxClass::Word) != (current == SyntaxClass::Word)
        }
        _ => false,
    }
}

/// `\<` word beginning.
#[inline]
fn assert_word_beg(
    text: &[u8],
    d: usize,
    target_multibyte: bool,
    syntax: &dyn SyntaxLookup,
) -> bool {
    let Some((_, SyntaxClass::Word)) = char_and_syntax(text, d, target_multibyte, syntax) else {
        return false;
    };
    prev_char_start(text, d, target_multibyte)
        .and_then(|p| char_and_syntax(text, p, target_multibyte, syntax))
        .is_none_or(|(_, class)| class != SyntaxClass::Word)
}

/// `\>` word end.
#[inline]
fn assert_word_end(
    text: &[u8],
    d: usize,
    target_multibyte: bool,
    syntax: &dyn SyntaxLookup,
) -> bool {
    let Some(previous) = prev_char_start(text, d, target_multibyte)
        .and_then(|p| char_and_syntax(text, p, target_multibyte, syntax))
    else {
        return false;
    };
    let (_, SyntaxClass::Word) = previous else {
        return false;
    };
    char_and_syntax(text, d, target_multibyte, syntax)
        .is_none_or(|(_, class)| class != SyntaxClass::Word)
}

/// `\_<` symbol beginning.
#[inline]
fn assert_sym_beg(
    text: &[u8],
    d: usize,
    target_multibyte: bool,
    syntax: &dyn SyntaxLookup,
) -> bool {
    let prev_sym = prev_char_start(text, d, target_multibyte)
        .is_some_and(|p| char_is_symbol(text, p, target_multibyte, syntax));
    let curr_sym = char_is_symbol(text, d, target_multibyte, syntax);
    !prev_sym && curr_sym
}

/// `\_>` symbol end.
#[inline]
fn assert_sym_end(
    text: &[u8],
    d: usize,
    target_multibyte: bool,
    syntax: &dyn SyntaxLookup,
) -> bool {
    let prev_sym = prev_char_start(text, d, target_multibyte)
        .is_some_and(|p| char_is_symbol(text, p, target_multibyte, syntax));
    let curr_sym = char_is_symbol(text, d, target_multibyte, syntax);
    prev_sym && !curr_sym
}
