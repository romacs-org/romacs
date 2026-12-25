//! What the engine knows of a text beyond its bytes: each character has a
//! class, each gap between two has marks. This is the only place that asks.
//! Where classes come from (syntax tables, text properties) and what the
//! caller marked (point) is the caller's.

use super::class::regex_unibyte_to_char;
use super::one_char::Reader;
use super::pattern::CompiledPattern;
use super::run::Stop;
use super::search::Window;
use crate::emacs_char;
use crate::standard::Standard;
use crate::syntax_class::SyntaxClass;
use std::cell::Cell;
use std::ops::Deref;

/// Whether the caller wants a search or a compilation to stop. It must not
/// run Lisp.
pub type Quit<'a> = &'a dyn Fn() -> bool;

/// A stretch of the text whose characters have their classes from one table.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Run {
    /// The caller's name for the table. 0 is the one most of its texts have.
    pub table: u64,
    pub start: usize,
    pub end: usize,
}

impl Run {
    /// All of a text that has one table.
    pub const ALL: Self = Self { table: 0, start: 0, end: usize::MAX };
}

/// The caller's tables. They do not change while a [`Facts`] asks them.
pub trait Tables {
    /// The class of the character CODE in TABLE.
    fn class(&self, table: u64, code: u32) -> SyntaxClass;

    /// Whether CODE is in SET, which a pattern names by a letter.
    fn member(&self, set: u8, code: u32) -> bool;

    /// Whether some of the text has another table than 0.
    fn varies(&self) -> bool {
        false
    }

    /// The stretch AT is in, a position in the whole text. Asked only if
    /// they vary, and where the last one ends.
    fn run(&self, at: usize) -> Run {
        let _ = at;
        Run::ALL
    }
}

/// The caller's [`Tables`] and what they have answered: asked lazily, as a
/// search comes to a character, and once for each ASCII one of table 0. The
/// engine takes any host's; a host's own loop may name the type of its tables
/// and spare the dynamic calls.
pub struct Facts<'a, T: ?Sized = dyn Tables + 'a> {
    /// The stretch last asked for: its table, start and length.
    table: Cell<u64>,
    start: Cell<usize>,
    len: Cell<usize>,
    ascii: [Cell<Option<SyntaxClass>>; 128],
    tables: &'a T,
}

impl<'a, T: Tables + ?Sized> Facts<'a, T> {
    #[inline]
    pub fn new(tables: &'a T) -> Self {
        let len = if tables.varies() { 0 } else { usize::MAX };
        // A constant, not `from_fn': its closure, called out of line for
        // each slot, cost more than many searches.
        Self { table: Cell::new(0), start: Cell::new(0), len: Cell::new(len), ascii: [const { Cell::new(None) }; 128], tables }
    }

    /// The class of the character CODE, were it at AT in the whole text.
    #[inline]
    pub fn class_at(&self, code: u32, at: usize) -> SyntaxClass {
        self.class(self.table_at(at), code)
    }

    /// The class of CODE in TABLE.
    #[inline]
    pub fn class(&self, table: u64, code: u32) -> SyntaxClass {
        if table == 0 && let Some(memo) = self.ascii.get(code as usize) {
            if let Some(class) = memo.get() { return class; }
            return self.first(memo, code);
        }
        self.tables.class(table, code)
    }

    #[inline(never)]
    fn first(&self, memo: &Cell<Option<SyntaxClass>>, code: u32) -> SyntaxClass {
        let class = self.tables.class(0, code);
        memo.set(Some(class));
        class
    }

    #[inline]
    fn table_at(&self, at: usize) -> u64 {
        if at.wrapping_sub(self.start.get()) >= self.len.get() { self.turn(at); }
        self.table.get()
    }

    /// The stretch AT is in.
    pub(crate) fn run_at(&self, at: usize) -> Run {
        let (table, start) = (self.table_at(at), self.start.get());
        Run { table, start, end: start.saturating_add(self.len.get()) }
    }

    #[cold]
    #[inline(never)]
    fn turn(&self, at: usize) {
        let run = self.tables.run(at);
        // Whatever it answers, a search goes on.
        let (start, end) = (run.start.min(at), run.end.max(at + 1));
        self.table.set(run.table);
        self.start.set(start);
        self.len.set(end - start);
    }

    pub(crate) fn member(&self, set: u8, code: u32) -> bool {
        self.tables.member(set, code)
    }
}

/// A mark a gap may have.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Mark {
    LineStart,
    LineEnd,
    TextStart,
    TextEnd,
    /// The caller's own.
    Placed,
    WordBound,
    NotWordBound,
    WordStart,
    WordEnd,
    SymbolStart,
    SymbolEnd,
}

impl Mark {
    /// Whether it asks for classes.
    pub(crate) fn reads_classes(self) -> bool {
        !matches!(self, Self::LineStart | Self::LineEnd | Self::TextStart | Self::TextEnd | Self::Placed)
    }
}

/// What the character before a gap was, as far as a mark may ask.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Behind(pub(crate) u8);

impl Behind {
    pub(crate) const NEWLINE: Self = Self(1);
    pub(crate) const WORD: Self = Self(2);
    pub(crate) const SYMBOL: Self = Self(4);

    pub(crate) fn has(self, one: Self) -> bool {
        self.0 & one.0 != 0
    }
}

impl std::ops::BitOr for Behind {
    type Output = Self;
    fn bitor(self, other: Self) -> Self {
        Self(self.0 | other.0)
    }
}

impl std::ops::BitAnd for Behind {
    type Output = Self;
    fn bitand(self, other: Self) -> Self {
        Self(self.0 & other.0)
    }
}

impl Mark {
    /// What it asks of the character before a gap.
    pub(crate) fn asks_behind(self) -> Behind {
        match self {
            Self::LineStart => Behind::NEWLINE,
            Self::WordBound | Self::NotWordBound | Self::WordStart | Self::WordEnd => Behind::WORD,
            Self::SymbolStart | Self::SymbolEnd => Behind::SYMBOL,
            Self::LineEnd | Self::TextStart | Self::TextEnd | Self::Placed => Behind::default(),
        }
    }

    /// What it asks of the one after.
    pub(crate) fn asks_ahead(self) -> Behind {
        match self {
            Self::LineStart => Behind::default(),
            Self::LineEnd => Behind::NEWLINE,
            other => other.asks_behind(),
        }
    }
}

/// The immutable input to one match: a pattern and a window whose `stop`
/// lies in its text.
#[derive(Clone, Copy)]
pub(crate) struct Subject<'a> {
    pub(crate) pattern: &'a CompiledPattern,
    pub(crate) window: &'a Window<'a>,
}

impl<'a> Deref for Subject<'a> {
    type Target = Window<'a>;
    fn deref(&self) -> &Window<'a> {
        self.window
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
            facts: self.window.facts,
            base: self.base,
            multibyte: self.pattern.target_multibyte(),
            kin: self.pattern.program.kin.as_ref(),
        }
    }

    /// Whether the gap at D has MARK. The window's first gap begins the text:
    /// no other window is asked about it ([`Window::base`]). As in GNU, a word or symbol start fails
    /// at the match limit, and the other marks look past it; both ends of the
    /// text are word boundaries, whatever is there.
    #[inline]
    pub(crate) fn has(&self, mark: Mark, d: usize) -> bool {
        let text = self.text;
        match mark {
            Mark::LineStart => d == 0 || text[d - 1] == b'\n',
            Mark::LineEnd => d >= text.len() || text[d] == b'\n',
            Mark::TextStart => d == 0,
            Mark::TextEnd => d == text.len(),
            Mark::Placed => self.base + d == self.mark,
            Mark::WordBound => self.word_bound(d),
            Mark::NotWordBound => !self.word_bound(d),
            Mark::WordStart => d < self.stop && is_word(self.after(d)) && !is_word(self.before(d)),
            Mark::WordEnd => is_word(self.before(d)) && !is_word(self.after(d)),
            Mark::SymbolStart => d < self.stop && in_symbol(self.after(d)) && !in_symbol(self.before(d)),
            Mark::SymbolEnd => in_symbol(self.before(d)) && !in_symbol(self.after(d)),
        }
    }

    /// All a mark may ask of the character before D.
    pub(crate) fn behind(&self, d: usize, asked: Behind) -> Behind {
        let mut is = Behind::default();
        if asked.has(Behind::NEWLINE) && d > 0 && self.text[d - 1] == b'\n' { is = is | Behind::NEWLINE; }
        if asked.has(Behind::WORD | Behind::SYMBOL) {
            let class = self.before(d);
            if is_word(class) { is = is | Behind::WORD; }
            if in_symbol(class) { is = is | Behind::SYMBOL; }
        }
        is & asked
    }

    fn word_bound(&self, d: usize) -> bool {
        d == 0 || d == self.text.len() || is_word(self.before(d)) != is_word(self.after(d))
    }

    /// The class of the character after D.
    #[inline]
    fn after(&self, d: usize) -> Option<SyntaxClass> {
        let (code, _) = text_char(self.text, d, self.pattern.target_multibyte())?;
        Some(class_at(self.facts, code, self.base + d))
    }

    /// The class of the one before it.
    #[inline]
    fn before(&self, d: usize) -> Option<SyntaxClass> {
        let mut at = d.checked_sub(1)?;
        let last = self.text[at];
        if last < 0x80 { return Some(class_at(self.window.facts, u32::from(last), self.base + at)); }
        if self.pattern.target_multibyte() {
            while at > 0 && self.text[at] & 0xC0 == 0x80 { at -= 1; }
        }
        self.after(at)
    }
}

fn is_word(class: Option<SyntaxClass>) -> bool {
    class == Some(SyntaxClass::Word)
}

fn in_symbol(class: Option<SyntaxClass>) -> bool {
    matches!(class, Some(SyntaxClass::Word | SyntaxClass::Symbol))
}

/// The class of CODE at AT in the whole text. Without FACTS the standard
/// tables answer, here and below.
#[inline]
pub(crate) fn class_at(facts: Option<&Facts<'_>>, code: u32, at: usize) -> SyntaxClass {
    facts.map_or_else(|| Standard.class(0, code), |facts| facts.class_at(code, at))
}

/// The class of CODE in TABLE.
#[inline]
pub(crate) fn class_in(facts: Option<&Facts<'_>>, table: u64, code: u32) -> SyntaxClass {
    facts.map_or_else(|| Standard.class(table, code), |facts| facts.class(table, code))
}

/// The stretch AT is in.
pub(crate) fn run_at(facts: Option<&Facts<'_>>, at: usize) -> Run {
    facts.map_or(Run::ALL, |facts| facts.run_at(at))
}

/// Whether CODE is in SET.
pub(crate) fn member(facts: Option<&Facts<'_>>, set: u8, code: u32) -> bool {
    facts.map_or_else(|| Standard.member(set, code), |facts| facts.member(set, code))
}

/// The Emacs character at POS and its length.
#[inline]
pub(crate) fn text_char(text: &[u8], pos: usize, multibyte: bool) -> Option<(u32, usize)> {
    let &byte = text.get(pos)?;
    if byte < 0x80 { return Some((u32::from(byte), 1)); }
    Some(if multibyte { emacs_char::string_char(&text[pos..]) } else { (regex_unibyte_to_char(byte), 1) })
}
