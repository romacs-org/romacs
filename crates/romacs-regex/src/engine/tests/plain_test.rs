//! A second, independent matcher: a pattern as a tree, matched in the most
//! direct way. It shares nothing with the engine but the standard case
//! table's results. Choices are tried in order, captures copied at each, and
//! nothing is compiled, fused, filtered or remembered.

use crate::engine::pattern::{MatchRegisters, register_position};
use crate::engine::facts::Tables;
use crate::standard::Standard;
use crate::syntax_class::SyntaxClass;
use std::cell::Cell;

/// Steps one start may take before its case is left out.
const STEPS: u32 = 10_000;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Boundary {
    Line, LineEnd, Text, TextEnd, Point, Word, NotWord, WordStart, WordEnd, SymbolStart, SymbolEnd,
}

#[derive(Clone, Copy, Debug)]
pub(super) enum Set {
    NotNewline,
    AnyOf(&'static str),
    NoneOf(&'static str),
    /// All from one character to another.
    Between(char, char),
    Word,
    NotWord,
    Space,
    NotSpace,
    Alpha,
    /// `[[:word:]]` or `[[:space:]]`, or all but it.
    Class { class: SyntaxClass, negate: bool },
}

/// The standard syntax table but for some characters.
#[derive(Clone, Debug, Default)]
pub(super) struct Changed(pub(super) Vec<(char, SyntaxClass)>);

impl Changed {
    fn of(&self, c: char) -> Option<SyntaxClass> {
        self.0.iter().find(|(changed, _)| *changed == c).map(|&(_, class)| class)
    }
}

impl Tables for Changed {
    fn class(&self, _: u64, code: u32) -> SyntaxClass {
        char::from_u32(code).and_then(|c| self.of(c)).unwrap_or_else(|| Standard.class(0, code))
    }
    fn member(&self, set: u8, code: u32) -> bool {
        Standard.member(set, code)
    }
}

/// A pattern. A `Loop`'s `id` numbers it among the pattern's loops.
#[derive(Clone, Debug)]
pub(super) enum Tree {
    Char(char),
    Set(Set),
    At(Boundary),
    Again(usize),
    Seq(Vec<Tree>),
    Either(Vec<Tree>),
    Group(usize, Box<Tree>),
    Loop { id: usize, body: Box<Tree>, min: u32, max: Option<u32>, lazy: bool },
}

impl Tree {
    fn can_be_empty(&self) -> bool {
        match self {
            Self::Char(_) | Self::Set(_) => false,
            Self::At(_) | Self::Again(_) => true,
            Self::Seq(all) => all.iter().all(Self::can_be_empty),
            Self::Either(arms) => arms.iter().any(Self::can_be_empty),
            Self::Group(_, body) => body.can_be_empty(),
            Self::Loop { body, min, .. } => *min == 0 || body.can_be_empty(),
        }
    }

    /// As a pattern's text, in forms with one reading only.
    pub(super) fn source(&self) -> String {
        match self {
            Self::Char(c) => c.to_string(),
            Self::Set(set) => match set {
                Set::NotNewline => ".".to_owned(),
                Set::AnyOf(chars) => format!("[{chars}]"),
                Set::NoneOf(chars) => format!("[^{chars}]"),
                Set::Between(first, last) => format!("[{first}-{last}]"),
                Set::Word => r"\w".to_owned(),
                Set::NotWord => r"\W".to_owned(),
                Set::Space => r"\s-".to_owned(),
                Set::NotSpace => r"\S-".to_owned(),
                Set::Alpha => "[[:alpha:]]".to_owned(),
                Set::Class { class, negate } => {
                    format!("[{}[:{}:]]", if *negate { "^" } else { "" }, if *class == SyntaxClass::Word { "word" } else { "space" })
                }
            },
            Self::At(boundary) => match boundary {
                Boundary::Line => r"\(?:^\)",
                Boundary::LineEnd => r"\(?:$\)",
                Boundary::Text => r"\`",
                Boundary::TextEnd => r"\'",
                Boundary::Point => r"\=",
                Boundary::Word => r"\b",
                Boundary::NotWord => r"\B",
                Boundary::WordStart => r"\<",
                Boundary::WordEnd => r"\>",
                Boundary::SymbolStart => r"\_<",
                Boundary::SymbolEnd => r"\_>",
            }.to_owned(),
            Self::Again(group) => format!(r"\{group}"),
            Self::Seq(all) => all.iter().map(|part| match part {
                Self::Either(_) => format!(r"\(?:{}\)", part.source()),
                _ => part.source(),
            }).collect(),
            Self::Either(arms) => arms.iter().map(Self::source).collect::<Vec<_>>().join(r"\|"),
            Self::Group(_, body) => format!(r"\({}\)", body.source()),
            Self::Loop { body, min, max, lazy, .. } => {
                let mark = match (min, max, lazy) {
                    (0, None, _) => "*",
                    (1, None, _) => "+",
                    (0, Some(1), _) => "?",
                    _ => "",
                };
                let mark = match max {
                    _ if !mark.is_empty() => format!("{mark}{}", if *lazy { "?" } else { "" }),
                    None => format!(r"\{{{min},\}}"),
                    Some(max) if max == min => format!(r"\{{{min}\}}"),
                    Some(max) => format!(r"\{{{min},{max}\}}"),
                };
                let whole = match **body {
                    Self::Char(_) | Self::Set(_) | Self::Again(_) | Self::Group(..) => true,
                    // An interval takes all of the loop before it.
                    Self::Loop { .. } => mark.starts_with('\\'),
                    _ => false,
                };
                if whole { body.source() + &mark } else { format!(r"\(?:{}\){mark}", body.source()) }
            }
        }
    }
}

/// What a path through the pattern has set.
#[derive(Clone)]
struct Path {
    groups: Vec<Option<(usize, usize)>>,
    /// Where each loop last began an iteration it could have done without.
    began: Vec<Option<usize>>,
}

/// What is left to match after a part: whether to stop there.
type Then<'k> = &'k mut dyn FnMut(&Path, usize) -> bool;

/// A pattern on a text, whose positions are characters here.
pub(super) struct Plain<'a> {
    pub(super) tree: &'a Tree,
    pub(super) groups: usize,
    pub(super) loops: usize,
    pub(super) fold: bool,
    pub(super) table: &'a Changed,
    pub(super) text: &'a [char],
    /// Where a match must end by; what is past it can still be seen.
    pub(super) stop: usize,
    pub(super) point: usize,
}

/// What C is where case does not count. Small letters that share a capital,
/// as both sigmas do, are the one that is this capital's lower case.
fn folded(c: char) -> char {
    // GNU's table has no other case for the Kelvin sign.
    if c == '\u{212a}' { return c; }
    let low = |c: char| c.to_lowercase().next().unwrap_or(c);
    let mut capital = low(c).to_uppercase();
    if capital.len() == 1 { capital.next().map_or(c, low) } else { low(c) }
}

impl Plain<'_> {
    fn same(&self, a: char, b: char) -> bool {
        a == b || self.fold && folded(a) == folded(b)
    }

    fn syntax(&self, c: char) -> SyntaxClass {
        self.table.of(c).unwrap_or(match c {
            '_' | '-' => SyntaxClass::Symbol,
            _ if c.is_alphanumeric() => SyntaxClass::Word,
            _ if c.is_whitespace() => SyntaxClass::Whitespace,
            _ => SyntaxClass::Punctuation,
        })
    }

    fn is_word(&self, c: char) -> bool {
        self.syntax(c) == SyntaxClass::Word
    }

    fn is_symbol(&self, c: char) -> bool {
        matches!(self.syntax(c), SyntaxClass::Word | SyntaxClass::Symbol)
    }

    /// Whether C is in a bracket class. One ASCII character in it brings
    /// those of its other case; past ASCII the folded character decides.
    fn in_class(&self, class: SyntaxClass, c: char) -> bool {
        let holds = |c: char| self.syntax(c) == class || class == SyntaxClass::Word && c.is_ascii_alphanumeric();
        if c.is_ascii() { return (0..0x80u8).map(char::from).any(|other| self.same(other, c) && holds(other)); }
        holds(if self.fold { folded(c) } else { c })
    }

    fn has(&self, set: Set, c: char) -> bool {
        let among = |chars: &str| chars.chars().any(|of| self.same(of, c));
        match set {
            Set::NotNewline => c != '\n',
            Set::AnyOf(chars) => among(chars),
            Set::NoneOf(chars) => !among(chars),
            Set::Between(first, last) => (first..=last).any(|of| self.same(of, c)),
            Set::Word => self.is_word(c),
            Set::NotWord => !self.is_word(c),
            Set::Space => self.syntax(c) == SyntaxClass::Whitespace,
            Set::NotSpace => self.syntax(c) != SyntaxClass::Whitespace,
            Set::Alpha => c.is_alphabetic(),
            Set::Class { class, negate } => self.in_class(class, c) != negate,
        }
    }

    fn holds(&self, boundary: Boundary, at: usize) -> bool {
        let before = at.checked_sub(1).map(|at| self.text[at]);
        let after = self.text.get(at).copied();
        let is = |kind: fn(&Self, char) -> bool, c: Option<char>| c.is_some_and(|c| kind(self, c));
        let (is_word, is_symbol) = (Self::is_word, Self::is_symbol);
        // The start of a word or symbol is a character of the match's range.
        let first = after.filter(|_| at < self.stop);
        let edge = before.is_none() || after.is_none();
        match boundary {
            Boundary::Line => before.is_none_or(|c| c == '\n'),
            Boundary::LineEnd => after.is_none_or(|c| c == '\n'),
            Boundary::Text => before.is_none(),
            Boundary::TextEnd => after.is_none(),
            Boundary::Point => at == self.point,
            Boundary::Word => edge || is(is_word, before) != is(is_word, after),
            Boundary::NotWord => !edge && is(is_word, before) == is(is_word, after),
            Boundary::WordStart => !is(is_word, before) && is(is_word, first),
            Boundary::WordEnd => is(is_word, before) && !is(is_word, after),
            Boundary::SymbolStart => !is(is_symbol, before) && is(is_symbol, first),
            Boundary::SymbolEnd => is(is_symbol, before) && !is(is_symbol, after),
        }
    }

    /// Where a repetition of the characters FROM..TO ends, if AT begins one
    /// of as many bytes.
    fn repeated(&self, (from, to): (usize, usize), at: usize) -> Option<usize> {
        let end = at + (to - from);
        let (first, second) = (&self.text[from..to], self.text[..self.stop].get(at..end)?);
        let bytes = |chars: &[char]| chars.iter().map(|c| c.len_utf8()).sum::<usize>();
        let same = first.iter().zip(second).all(|(&a, &b)| self.same(a, b));
        (same && bytes(first) == bytes(second)).then_some(end)
    }

    /// Try TREE at AT in every way, best first, until THEN is content.
    fn tries(&self, tree: &Tree, path: &Path, at: usize, left: &Cell<u32>, then: Then<'_>) -> bool {
        if left.get() == 0 { return true; }
        left.set(left.get() - 1);
        let next = self.text[..self.stop].get(at).copied();
        match tree {
            Tree::Char(c) => next.is_some_and(|next| self.same(*c, next)) && then(path, at + 1),
            Tree::Set(set) => next.is_some_and(|next| self.has(*set, next)) && then(path, at + 1),
            Tree::At(boundary) => self.holds(*boundary, at) && then(path, at),
            Tree::Again(group) => path.groups[*group].and_then(|span| self.repeated(span, at)).is_some_and(|end| then(path, end)),
            Tree::Seq(all) => match all.split_first() {
                None => then(path, at),
                Some((first, rest)) => {
                    let rest = Tree::Seq(rest.to_vec());
                    self.tries(first, path, at, left, &mut |path, at| self.tries(&rest, path, at, left, then))
                }
            },
            Tree::Either(arms) => arms.iter().any(|arm| self.tries(arm, path, at, left, then)),
            Tree::Group(group, body) => self.tries(body, path, at, left, &mut |path, end| {
                let mut path = path.clone();
                path.groups[*group] = Some((at, end));
                then(&path, end)
            }),
            Tree::Loop { id, .. } => {
                let mut path = path.clone();
                path.began[*id] = None;
                self.repeats(tree, 0, &path, at, left, then)
            }
        }
    }

    /// Go on with TREE, a loop, after COUNT iterations.
    ///
    /// One the loop could do without is begun once per position. A loop
    /// entered again by one around it begins anew.
    fn repeats(&self, tree: &Tree, count: u32, path: &Path, at: usize, left: &Cell<u32>, then: Then<'_>) -> bool {
        let Tree::Loop { id, body, min, max, lazy } = tree else { unreachable!("not a loop") };
        let iterate = |path: &Path, then: Then<'_>| {
            self.tries(body, path, at, left, &mut |path, at| self.repeats(tree, count + 1, path, at, left, then))
        };
        if count < *min { return iterate(path, then); }
        if Some(count) == *max { return then(path, at); }
        let mut begun = path.clone();
        if body.can_be_empty() && *max != Some(1) {
            if path.began[*id] == Some(at) { return then(path, at); }
            begun.began[*id] = Some(at);
        }
        if *lazy && then(path, at) { return true; }
        iterate(&begun, then) || (!*lazy && then(path, at))
    }

    /// The match at AT, its end and groups. `Err` if it takes too long.
    pub(super) fn match_at(&self, at: usize) -> Result<Option<(usize, MatchRegisters)>, ()> {
        let path = Path { groups: vec![None; self.groups + 1], began: vec![None; self.loops] };
        let left = Cell::new(STEPS);
        let mut found: Option<(usize, Path)> = None;
        self.tries(self.tree, &path, at, &left, &mut |path, end| {
            found = Some((end, path.clone()));
            true
        });
        if left.get() == 0 { return Err(()); }
        Ok(found.map(|(end, path)| (self.byte(end), self.registers((at, end), &path))))
    }

    /// The first match from one of STARTS.
    pub(super) fn find(&self, starts: impl Iterator<Item = usize>) -> Result<Option<(usize, MatchRegisters)>, ()> {
        for at in starts {
            if let Some((_, registers)) = self.match_at(at)? { return Ok(Some((self.byte(at), registers))); }
        }
        Ok(None)
    }

    /// The byte offset of character AT.
    pub(super) fn byte(&self, at: usize) -> usize {
        self.text[..at].iter().map(|c| c.len_utf8()).sum()
    }

    fn registers(&self, whole: (usize, usize), path: &Path) -> MatchRegisters {
        let mut registers = MatchRegisters::new(self.groups + 1);
        for (group, span) in std::iter::once(Some(whole)).chain(path.groups[1..].iter().copied()).enumerate() {
            let Some((from, to)) = span else { continue };
            registers.start[group] = register_position(self.byte(from));
            registers.end[group] = register_position(self.byte(to));
        }
        registers
    }
}
