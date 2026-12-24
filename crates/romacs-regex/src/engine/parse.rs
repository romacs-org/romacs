//! The parser: a pattern to a [`Draft`] program, in one pass.
//!
//! GNU: `regex_compile` in regex-emacs.c. A postfix operator inserts its
//! instructions before the atom it repeats.

use super::gap;
use super::one_char::{Class, Fold, Kind};
use super::program::{Draft, Inst, Mode, Program, index};
use super::subject::{Assertion, Quit};
use crate::emacs_char;
use crate::engine::charset::parse_charset;
use crate::engine::class::{regex_char_to_unibyte, regex_unibyte_to_char};
use crate::engine::translate::CaseTranslation;
use crate::syntax_class::SyntaxClass;

/// Error from regex compilation.
#[derive(Debug, Clone)]
pub struct RegexCompileError {
    pub message: String,
    quit: bool,
}

impl std::fmt::Display for RegexCompileError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

impl RegexCompileError {
    pub(crate) fn new(message: &str) -> Self {
        Self {
            message: message.to_owned(),
            quit: false,
        }
    }

    pub(super) fn too_big() -> Self {
        Self::new("Regular expression too big")
    }

    pub(super) fn quit() -> Self {
        Self { quit: true, ..Self::new("Quit") }
    }

    /// Whether the host's quit stopped the compiler, not the pattern.
    #[must_use]
    pub fn is_quit(&self) -> bool {
        self.quit
    }

    fn invalid() -> Self {
        Self::new("Invalid regular expression")
    }
}

/// The alternatives of the innermost open group.
#[derive(Default)]
struct Arms {
    /// First instruction of the first arm.
    first: usize,
    /// First instruction of the current arm.
    start: usize,
    /// The jumps that leave the finished arms.
    exits: Vec<usize>,
    /// The current arm so far can match without consuming.
    empty: bool,
    /// Some finished arm can.
    any_empty: bool,
}

impl Arms {
    fn at(start: usize) -> Self {
        Self { first: start, start, exits: Vec::new(), empty: true, any_empty: false }
    }
}

struct Group {
    outer: Arms,
    number: Option<usize>,
    start: usize,
    made: Made,
}

/// What a postfix operator repeats, and whether the arm could be empty
/// before it.
#[derive(Clone, Copy)]
struct Atom {
    start: usize,
    empty: bool,
    before: bool,
    /// Only the last character of the literal at `start`.
    character: bool,
    made: Made,
}

/// The loops and classes there were before an atom: a zero interval takes
/// back those it made. Its groups still count.
#[derive(Clone, Copy)]
struct Made {
    loops: u32,
    classes: usize,
}

struct Parser<'a> {
    quit: Quit<'a>,
    bytes: &'a [u8],
    pos: usize,
    multibyte: bool,
    translate: Option<&'a CaseTranslation>,
    fold: Option<Fold<'a>>,
    draft: Draft,
    open: Vec<Group>,
    arms: Arms,
    last: Option<Atom>,
    loops: u32,
}

/// Loop slots are numbered from here until the group count is known.
const LOOP_SLOTS: u32 = 1 << 24;
const PREMATURE: &str = "Premature end of regular expression";

/// GNU `MAX_REGNUM`: later groups count but capture nothing.
pub(super) const MAX_GROUP: usize = 255;

/// Instructions a program may have, a literal counting as one. GNU's
/// compiled pattern may not pass as many bytes, and each instruction takes
/// one there at least, so no pattern GNU accepts is refused.
const MAX_INSTS: usize = 1 << 15;
/// Bytes one literal instruction may have, so that each compares few.
pub(super) const MAX_LITERAL: u32 = 4096;
/// Alternatives of one character each that one class may test in turn.
const MAX_UNION: usize = 32;
/// Characters or operators read between looks for a quit.
const POLL: usize = 64;

pub(crate) fn compile(bytes: &[u8], multibyte: bool, posix: bool, translate: Option<&CaseTranslation>, quit: Quit<'_>) -> Result<Program, RegexCompileError> {
    let draft = Draft { insts: Vec::new(), pool: Vec::new(), classes: Vec::new(), groups: 0, slots: 0, posix, nullable: false, reads_lookup: false };
    let mut parser = Parser {
        quit, bytes, pos: 0, multibyte, translate, fold: translate.map(Fold::new), draft, open: Vec::new(), arms: Arms::at(0), last: None, loops: 0,
    };
    parser.parse()?;
    let (mut draft, fold) = (parser.draft, parser.fold);
    let captures = 2 * (draft.groups.min(MAX_GROUP) + 1);
    draft.slots = captures + parser.loops as usize;
    let base = index(captures);
    for inst in &mut draft.insts {
        if let Inst::Check { slot, .. } | Inst::Open(slot) | Inst::Zero(slot) | Inst::Need { slot, .. }
            | Inst::Full { slot, .. } | Inst::Inc { slot, .. } = inst
        {
            *slot = *slot - LOOP_SLOTS + base;
        }
    }
    Ok(Program::finish(draft, fold.as_ref()))
}

fn distance(from: usize, to: usize) -> u32 {
    let too_far = "a program is far shorter than 2^31 instructions";
    i32::try_from(to.cast_signed() - from.cast_signed()).expect(too_far).cast_unsigned()
}

impl Parser<'_> {
    fn parse(&mut self) -> Result<(), RegexCompileError> {
        let mut steps = 0;
        while let Some(&c) = self.bytes.get(self.pos) {
            self.pos += 1;
            gap::step(1);
            steps += 1;
            if steps % POLL == 0 && (self.quit)() { return Err(RegexCompileError::quit()); }
            if self.here() > MAX_INSTS { return Err(RegexCompileError::too_big()); }
            match c {
                b'^' if self.pos == 1 || at_begline_loc_p(self.bytes, self.pos) => self.anchor(Assertion::LineStart),
                b'$' if self.pos == self.bytes.len() || at_endline_loc_p(self.bytes, self.pos) => self.assertion(Assertion::LineEnd),
                b'.' => self.one(Kind::Any),
                b'*' | b'+' | b'?' if self.last.is_some() => self.postfix(c),
                b'[' => self.charset()?,
                b'\\' => self.escape()?,
                _ => self.literal(c),
            }
        }
        if !self.open.is_empty() {
            return Err(RegexCompileError::new("Unmatched ( or \\("));
        }
        self.close_arms();
        // Two more end every program.
        if self.here() + 2 > MAX_INSTS { return Err(RegexCompileError::too_big()); }
        self.draft.nullable = self.arms.any_empty;
        Ok(())
    }

    fn here(&self) -> usize {
        self.draft.insts.len()
    }

    fn made(&self) -> Made {
        Made { loops: self.loops, classes: self.draft.classes.len() }
    }

    fn remove(&mut self, atom: Atom) {
        self.draft.insts.truncate(atom.start);
        self.draft.classes.truncate(atom.made.classes);
        self.loops = atom.made.loops;
    }

    fn take(&mut self, message: &str) -> Result<u8, RegexCompileError> {
        let &byte = self.bytes.get(self.pos).ok_or_else(|| RegexCompileError::new(message))?;
        self.pos += 1;
        Ok(byte)
    }

    fn atom(&mut self, inst: Inst, empty: bool) {
        let mut made = self.made();
        if let Inst::One(own) = inst { made.classes = own as usize; }
        self.last = Some(Atom { start: self.here(), empty, before: self.arms.empty, character: false, made });
        self.arms.empty &= empty;
        self.draft.insts.push(inst);
    }

    fn assertion(&mut self, test: Assertion) {
        self.draft.reads_lookup |= test.reads_syntax();
        self.atom(Inst::Assert(test), true);
    }

    // GNU gives ^ and \` no preceding atom. A following postfix is literal.
    fn anchor(&mut self, test: Assertion) {
        self.last = None;
        self.draft.insts.push(Inst::Assert(test));
    }

    fn class(&mut self, kind: Kind) -> u32 {
        self.draft.reads_lookup |= kind.reads_lookup();
        self.draft.classes.push(Class::new(kind, self.fold.as_ref()));
        index(self.draft.classes.len() - 1)
    }

    fn one(&mut self, kind: Kind) {
        let class = self.class(kind);
        self.atom(Inst::One(class), false);
    }

    fn charset(&mut self) -> Result<(), RegexCompileError> {
        let (negate, set) = parse_charset(self.bytes, &mut self.pos, self.multibyte, self.translate, self.quit)?;
        // Folding a wide range is long, and a quit cuts it short.
        if (self.quit)() { return Err(RegexCompileError::quit()); }
        self.one(Kind::Set { negate, bitmap: set.bitmap, ranges: set.ranges, classes: set.classes });
        Ok(())
    }

    fn escape(&mut self) -> Result<(), RegexCompileError> {
        let c = self.take("Trailing backslash")?;
        match c {
            b'(' => self.open_group()?,
            b')' => self.close_group()?,
            b'|' => self.alternate(),
            b'`' => self.anchor(Assertion::TextStart),
            b'\'' => self.assertion(Assertion::TextEnd),
            b'=' => self.assertion(Assertion::Point),
            b'b' => self.assertion(Assertion::WordBound),
            b'B' => self.assertion(Assertion::NotWordBound),
            b'<' => self.assertion(Assertion::WordStart),
            b'>' => self.assertion(Assertion::WordEnd),
            b'_' => match self.take(PREMATURE)? {
                b'<' => self.assertion(Assertion::SymbolStart),
                b'>' => self.assertion(Assertion::SymbolEnd),
                _ => return Err(RegexCompileError::invalid()),
            },
            b'w' | b'W' => self.one(Kind::Syntax { class: u8::from(SyntaxClass::Word), negate: c == b'W' }),
            b's' | b'S' => {
                let class = self.designator()?.and_then(SyntaxClass::from_syntax_spec_byte);
                let class = class.map_or(0o377, u8::from);
                self.one(Kind::Syntax { class, negate: c == b'S' });
            }
            b'c' | b'C' => {
                let category = self.designator()?.unwrap_or(u8::MAX);
                self.one(Kind::Category { category, negate: c == b'C' });
            }
            b'1'..=b'9' => {
                let group = usize::from(c - b'0');
                if group > self.draft.groups || self.is_open(group) {
                    return Err(RegexCompileError::new("Invalid back reference"));
                }
                self.atom(Inst::Backref(c - b'0'), true);
            }
            b'{' => self.interval()?,
            _ => self.literal(c),
        }
        Ok(())
    }

    /// The whole character that names a syntax class or a category; both are
    /// ASCII, so another character names none.
    fn designator(&mut self) -> Result<Option<u8>, RegexCompileError> {
        let first = self.take(PREMATURE)?;
        if first.is_ascii() { return Ok(Some(first)); }
        if self.multibyte { self.pos += emacs_char::string_char(&self.bytes[self.pos - 1..]).1 - 1; }
        Ok(None)
    }

    fn is_open(&self, n: usize) -> bool {
        gap::step(self.open.len());
        self.open.iter().any(|group| group.number == Some(n))
    }

    fn group_number(&mut self) -> Result<Option<usize>, RegexCompileError> {
        // GNU reads a last `\(?` as a group that begins with `?`.
        if self.bytes.get(self.pos) != Some(&b'?') || self.pos + 1 == self.bytes.len() {
            // Auto-numbering continues after the highest explicit group.
            return Ok(Some(self.draft.groups + 1));
        }
        self.pos += 1;
        if self.bytes.get(self.pos) == Some(&b':') {
            self.pos += 1;
            return Ok(None);
        }
        if self.bytes.get(self.pos) == Some(&b'0') {
            return Err(RegexCompileError::invalid());
        }
        // GNU regnum_t is signed int. Detect overflow as its digit is read.
        let mut n = 0i32;
        while let Some(&digit @ b'0'..=b'9') = self.bytes.get(self.pos) {
            self.pos += 1;
            n = n
                .checked_mul(10)
                .and_then(|v| v.checked_add(i32::from(digit - b'0')))
                .ok_or_else(RegexCompileError::too_big)?;
        }
        if self.pos == self.bytes.len() {
            return Err(RegexCompileError::new(PREMATURE));
        }
        let number = usize::try_from(n).map_err(|_| RegexCompileError::too_big())?;
        if number == 0 || self.bytes.get(self.pos) != Some(&b':') || (number <= self.draft.groups && self.is_open(number)) {
            return Err(RegexCompileError::invalid());
        }
        self.pos += 1;
        Ok(Some(number))
    }

    fn save(&mut self, group: usize, end: usize) {
        if group <= MAX_GROUP {
            self.draft.insts.push(Inst::Save(index(2 * group + end)));
        }
    }

    fn open_group(&mut self) -> Result<(), RegexCompileError> {
        let number = self.group_number()?;
        let (start, made) = (self.here(), self.made());
        if let Some(n) = number {
            self.draft.groups = self.draft.groups.max(n);
            self.save(n, 0);
        }
        let arms = Arms::at(self.here());
        let outer = std::mem::replace(&mut self.arms, arms);
        self.open.push(Group { outer, number, start, made });
        self.last = None;
        Ok(())
    }

    fn close_group(&mut self) -> Result<(), RegexCompileError> {
        let group = self.open.pop().ok_or_else(|| RegexCompileError::new("Unmatched ) or \\)"))?;
        self.join_arms();
        self.close_arms();
        if let Some(n) = group.number { self.save(n, 1); }
        let empty = self.arms.any_empty;
        self.arms = group.outer;
        self.last = Some(Atom { start: group.start, empty, before: self.arms.empty, character: false, made: group.made });
        self.arms.empty &= empty;
        Ok(())
    }

    /// Make alternatives of one character each a single class.
    fn join_arms(&mut self) {
        let from = self.arms.first;
        let count = self.arms.exits.len() + 1;
        // Each but the last is `Split; one; Jump`.
        if count < 2 || self.here() - from != 3 * count - 2 { return; }
        let arms: Vec<_> = self.draft.insts[from..].iter().skip(1).step_by(3).copied().chain(self.draft.insts.last().copied()).collect();
        let single = |inst: &Inst| match *inst {
            Inst::One(_) => true,
            Inst::Lit { at, len } => self.literal_char(at).1 == len as usize,
            _ => false,
        };
        if arms.len() != count || !arms.iter().all(single) { return; }
        let wide = self.fold.as_ref().is_some_and(Fold::takes_wide);
        let tested = |inst: &Inst| match *inst {
            Inst::One(class) => self.draft.classes[class as usize].tested(),
            // One in ASCII is a bit of the class's own.
            Inst::Lit { at, .. } => usize::from(wide || self.literal_char(at).0 >= 0x80),
            _ => 0,
        };
        // Longer, the arms are better tried and charged one by one.
        if arms.iter().map(tested).sum::<usize>() > MAX_UNION { return; }
        // The group's classes are the last made. Take them, for a copy at
        // each level of a nest would add up.
        let own = arms.iter().filter_map(|inst| if let Inst::One(class) = inst { Some(*class as usize) } else { None }).min();
        let base = own.unwrap_or(self.draft.classes.len());
        let mut taken: Vec<_> = self.draft.classes.split_off(base).into_iter().map(Some).collect();
        let of = arms.into_iter().filter_map(|inst| match inst {
            Inst::One(class) => taken[class as usize - base].take(),
            Inst::Lit { at, .. } => Some(Class::new(Kind::Char(self.literal_char(at).0), self.fold.as_ref())),
            _ => None,
        }).collect();
        self.draft.insts.truncate(from);
        self.arms.exits.clear();
        self.draft.classes.push(Class::union(of));
        self.atom(Inst::One(index(self.draft.classes.len() - 1)), false);
    }

    /// The character at AT of the literal pool and its length.
    fn literal_char(&self, at: u32) -> (u32, usize) {
        let bytes = &self.draft.pool[at as usize..];
        if self.multibyte { emacs_char::string_char(bytes) } else { (regex_unibyte_to_char(bytes[0]), 1) }
    }

    fn close_arms(&mut self) {
        let end = self.here();
        for at in self.arms.exits.drain(..) {
            self.draft.insts[at] = Inst::Jump(distance(at, end));
        }
        self.arms.any_empty |= self.arms.empty;
    }

    fn alternate(&mut self) {
        let start = self.arms.start;
        let next = self.here() + 2;
        gap::step((self.here() - start) / 8);
        self.draft.insts.insert(start, Inst::Split { first: 1, second: distance(start, next) });
        self.arms.exits.push(self.here());
        self.draft.insts.push(Inst::Jump(0));
        self.arms.start = next;
        self.arms.any_empty |= self.arms.empty;
        self.arms.empty = true;
        self.last = None;
    }

    /// The atom a postfix operator or interval takes, an instruction of its
    /// own if it is the last character of a literal.
    fn operand(&mut self) -> Option<Atom> {
        let mut atom = self.last.take()?;
        if atom.character && let Inst::Lit { at, len } = self.draft.insts[atom.start] {
            let bytes = &self.draft.pool[at as usize..(at + len) as usize];
            let lead = if self.multibyte { bytes.iter().rposition(|&b| b & 0xC0 != 0x80).unwrap_or(0) } else { bytes.len() - 1 };
            if lead > 0 {
                self.draft.insts[atom.start] = Inst::Lit { at, len: index(lead) };
                atom.start += 1;
                self.draft.insts.push(Inst::Lit { at: at + index(lead), len: len - index(lead) });
            }
        }
        atom.character = false;
        Some(atom)
    }

    /// Replace a one-character atom by a loop over its class.
    fn run(&mut self, start: usize, min: u16, max: u16, mode: Mode) -> bool {
        if start + 1 != self.here() { return false; }
        let class = match self.draft.insts[start] {
            Inst::One(class) => class,
            Inst::Lit { at, len } if self.literal_char(at).1 == len as usize => {
                let code = self.literal_char(at).0;
                self.class(Kind::Char(code))
            }
            _ => return false,
        };
        self.draft.insts[start] = Inst::Run { class, min, max, mode };
        true
    }

    fn insert(&mut self, at: usize, insts: &[Inst]) {
        gap::step((self.here() - at) / 8);
        self.draft.insts.splice(at..at, insts.iter().copied());
    }

    fn loop_slot(&mut self) -> u32 {
        self.loops += 1;
        LOOP_SLOTS + self.loops - 1
    }

    fn postfix(&mut self, first: u8) {
        let Some(atom) = self.operand() else { return };
        // GNU collapses adjacent operators, with any trailing ? marking
        // the resulting quantifier non-greedy. Intervals stay separate.
        let mut zero = first != b'+';
        let mut many = first != b'?';
        let mut greedy = true;
        while let Some(&c @ (b'*' | b'+' | b'?')) = self.bytes.get(self.pos) {
            self.pos += 1;
            if c == b'?' { greedy = false; } else {
                zero |= c == b'*';
                many = true;
            }
        }
        let empty = zero || atom.empty;
        self.arms.empty = atom.before && empty;
        // An interval may follow, and takes the whole of it.
        self.last = Some(Atom { empty, ..atom });
        let start = atom.start;
        if start == self.here() { return; }
        let mode = if greedy { Mode::Greedy } else { Mode::Lazy };
        if !many {
            let end = distance(start, self.here() + 1);
            self.insert(start, &[prefer(greedy, 1, end)]);
        } else if !self.run(start, u16::from(!zero), 0, mode) {
            if !zero && atom.empty { self.counted(start, 1, None, true, greedy); } else { self.repeat(start, zero, greedy, atom.empty); }
        }
    }

    /// Whether what follows START is one loop without a least: around it a
    /// greedy one adds no match, nor another order of them.
    fn is_star(&self, start: usize) -> bool {
        let end = self.here() - 1;
        match self.draft.insts[end] {
            Inst::Run { min: 0, max: 0, .. } => end == start,
            Inst::Jump(to) => to == distance(end, start),
            _ => false,
        }
    }

    /// `*` tests before its body, `+` after it. An iteration that ends where
    /// it began is the last.
    fn repeat(&mut self, start: usize, zero: bool, greedy: bool, empty: bool) {
        let body = self.here() - start;
        if greedy && self.is_star(start) { return; }
        let to = |n: usize| distance(0, n);
        if !zero { return self.draft.insts.push(prefer(greedy, distance(body, 0), 1)); }
        if empty {
            let slot = self.loop_slot();
            self.insert(start, &[prefer(greedy, 1, to(body + 4)), Inst::Open(slot)]);
            self.draft.insts.push(Inst::Check { slot, exit: 2 });
        } else {
            self.insert(start, &[prefer(greedy, 1, to(body + 2))]);
        }
        let back = distance(self.here(), start);
        self.draft.insts.push(Inst::Jump(back));
    }

    fn interval(&mut self) -> Result<(), RegexCompileError> {
        let after_brace = self.pos;
        let (min, max) = parse_interval(self.bytes, &mut self.pos)?;
        let Some(atom) = self.operand() else {
            // GNU unfetch_interval: validate first, then treat the opening
            // brace as literal if there was no preceding atom.
            self.pos = after_brace;
            self.literal(b'{');
            return Ok(());
        };
        let empty = min == 0 || atom.empty;
        self.arms.empty = atom.before && empty;
        self.last = Some(Atom { empty, ..atom });
        let start = atom.start;
        match (min, max) {
            (_, Some(0)) => self.remove(atom),
            (1, Some(1)) => {}
            (0, Some(1)) => {
                let end = distance(start, self.here() + 1);
                self.insert(start, &[prefer(true, 1, end)]);
            }
            _ if self.run(start, min, max.unwrap_or(0), Mode::Greedy) => {}
            (0, None) => self.repeat(start, true, true, atom.empty),
            (1, None) if !atom.empty => self.repeat(start, false, true, false),
            _ => self.counted(start, min, max, atom.empty, true),
        }
        Ok(())
    }

    /// `Zero; S: Need B; Full; Split; B: Open; Inc; body; Need S; Check; Jump S`,
    /// less the parts the bounds make pointless. An iteration past the least
    /// that ends where it began is the last, so there the count tells the
    /// least from more.
    fn counted(&mut self, start: usize, min: u16, max: Option<u16>, empty: bool, greedy: bool) {
        let more = max != Some(min);
        let empty = empty && more;
        let count = self.loop_slot();
        let position = if empty { self.loop_slot() } else { 0 };
        let least = u32::from(min);
        let limit = max.map_or(least + u32::from(empty), u32::from);
        let begin = 1 + [min > 0, max.is_some(), more].iter().filter(|&&part| part).count();
        let head = begin + usize::from(empty) + 1;
        let tail = 1 + usize::from(empty) + usize::from(empty && min > 0);
        let exit = head + (self.here() - start) + tail;
        let mut insts = vec![Inst::Zero(count)];
        if min > 0 { insts.push(Inst::Need { slot: count, min: least, body: distance(1, begin) }); }
        if let Some(max) = max { insts.push(Inst::Full { slot: count, max, exit: distance(insts.len(), exit) }); }
        if more { insts.push(prefer(greedy, 1, distance(insts.len(), exit))); }
        if empty { insts.push(Inst::Open(position)); }
        insts.push(Inst::Inc { slot: count, limit });
        self.insert(start, &insts);
        let back = |at: usize| distance(at, start + 1);
        if empty && min > 0 { let at = self.here(); self.draft.insts.push(Inst::Need { slot: count, min: least + 1, body: back(at) }); }
        if empty { self.draft.insts.push(Inst::Check { slot: position, exit: 2 }); }
        let at = self.here();
        self.draft.insts.push(Inst::Jump(back(at)));
    }

    fn literal(&mut self, first: u8) {
        let mut encoded = [0; emacs_char::MAX_MULTIBYTE_LENGTH];
        let len = if self.multibyte {
            let (c, len) = emacs_char::string_char(&self.bytes[self.pos - 1..]);
            self.pos += len - 1;
            let folded = self.translate.map_or(c, |table| table.translate(c));
            emacs_char::encode_char(folded, &mut encoded)
        } else {
            // Unibyte high bytes name opaque raw bytes. Only ASCII is folded,
            // and only within it.
            encoded[0] = if first.is_ascii() && let Some(table) = self.translate {
                regex_char_to_unibyte(table.translate(u32::from(first))).unwrap_or(first)
            } else {
                first
            };
            1
        };
        let at = index(self.draft.pool.len());
        self.draft.pool.extend_from_slice(&encoded[..usize::from(len)]);
        let joins = self.last.is_some_and(|atom| atom.start + 1 == self.here());
        if joins && let Some(Inst::Lit { at: start, len: before }) = self.draft.insts.last_mut() && *start + *before == at && *before < MAX_LITERAL {
            *before += u32::from(len);
            let start = self.here() - 1;
            self.last = Some(Atom { start, empty: false, before: self.arms.empty, character: true, made: self.made() });
            self.arms.empty = false;
        } else {
            self.atom(Inst::Lit { at, len: u32::from(len) }, false);
        }
    }
}

fn prefer(greedy: bool, body: u32, exit: u32) -> Inst {
    if greedy { Inst::Split { first: body, second: exit } } else { Inst::Split { first: exit, second: body } }
}

/// Read one count of an interval and the character after it, as GNU's
/// `GET_INTERVAL_COUNT` (regex-emacs.c): the pattern ending before that
/// character is "Unmatched \\{", and a count over `RE_DUP_MAX` is invalid
/// as soon as its digit is read.  No digits is `None`.
fn interval_count(pattern: &[u8], p: &mut usize) -> Result<(Option<u16>, u8), RegexCompileError> {
    let mut count: Option<u16> = None;
    loop {
        let &c = pattern
            .get(*p)
            .ok_or_else(|| RegexCompileError::new("Unmatched \\{"))?;
        *p += 1;
        if !c.is_ascii_digit() {
            return Ok((count, c));
        }
        let next = count
            .unwrap_or(0)
            .checked_mul(10)
            .and_then(|n| n.checked_add(u16::from(c - b'0')))
            .ok_or_else(|| RegexCompileError::new("Invalid content of \\{\\}"))?;
        count = Some(next);
    }
}

/// Parse the interval after `\{`, leaving `p` past its `\}`.
/// Returns (min, max) where max=None means unbounded.
///
/// GNU's `handle_interval` in regex-emacs.c, with its order of errors: a
/// missing lower bound is 0 and a missing upper bound after the comma is
/// unbounded; bounds that descend, or a character other than the closing
/// backslash, are "Invalid content of \\{\\}"; the pattern ending after
/// that backslash is "Trailing backslash".
fn parse_interval(
    pattern: &[u8],
    p: &mut usize,
) -> Result<(u16, Option<u16>), RegexCompileError> {
    let (lower, after_lower) = interval_count(pattern, p)?;
    let min = lower.unwrap_or(0);
    let (max, close) = if after_lower == b',' {
        interval_count(pattern, p)?
    } else {
        (Some(min), after_lower)
    };
    if max.is_some_and(|max| max < min) || close != b'\\' {
        return Err(RegexCompileError::new("Invalid content of \\{\\}"));
    }
    match pattern.get(*p) {
        None => Err(RegexCompileError::new("Trailing backslash")),
        Some(b'}') => {
            *p += 1;
            Ok((min, max))
        }
        Some(_) => Err(RegexCompileError::new("Invalid content of \\{\\}")),
    }
}

/// GNU `regex-emacs.c:2765` context check for `^`.
///
/// `p` points just after the `^` byte in `pattern`.  GNU treats `^` as a
/// beginning-of-line assertion only at pattern start, after an alternative
/// (`\|`), or after an opening group (`\(` / `\(?:` / `\(?N:`).  Everywhere
/// else it is a literal character.
fn at_begline_loc_p(pattern: &[u8], p: usize) -> bool {
    if p < 2 {
        return false;
    }

    let mut prev = p - 2;
    match pattern[prev] {
        b'(' | b'|' => {}
        b':' => {
            while prev > 0 && pattern[prev - 1].is_ascii_digit() {
                prev -= 1;
            }
            if !(prev > 1 && pattern[prev - 1] == b'?' && pattern[prev - 2] == b'(') {
                return false;
            }
            prev -= 2;
        }
        _ => return false,
    }

    let slash_end = prev;
    while prev > 0 && pattern[prev - 1] == b'\\' {
        prev -= 1;
    }
    ((slash_end - prev) & 1) != 0
}

/// GNU `regex-emacs.c:2801` context check for `$`.
///
/// `p` points just after the `$` byte in `pattern`.  `$` is an end-of-line
/// assertion only at pattern end, before a closing group (`\)`) or before an
/// alternative (`\|`).
fn at_endline_loc_p(pattern: &[u8], p: usize) -> bool {
    p + 1 < pattern.len() && pattern[p] == b'\\' && matches!(pattern[p + 1], b')' | b'|')
}
