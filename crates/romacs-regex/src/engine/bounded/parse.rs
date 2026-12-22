//! The parser: a pattern to a [`Draft`] program, in one pass.
//!
//! GNU: `regex_compile` in regex-emacs.c. A postfix operator inserts its
//! instructions before the atom it repeats.

use super::class::{Class, Fold, Kind};
use super::program::{Draft, Inst, Mode, Program};
use crate::emacs_char;
use crate::engine::class::{regex_char_to_unibyte, regex_unibyte_to_char};
use crate::engine::compile::charset::parse_charset;
use crate::engine::compile::repeat::parse_interval;
use crate::engine::compile::{RegexCompileError, at_begline_loc_p, at_endline_loc_p, syntax_spec_code};
use crate::engine::opcode::RegexOp;
use crate::engine::translate::CaseTranslation;
use crate::syntax_class::SyntaxClass;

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
}

/// What a postfix operator repeats, and whether the arm could be empty
/// before it.
#[derive(Clone, Copy)]
struct Atom {
    start: usize,
    empty: bool,
    before: bool,
}

pub(super) struct Parser<'a> {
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
/// GNU `MAX_REGNUM`: later groups count but capture nothing.
const MAX_GROUP: usize = 255;

pub(crate) fn compile(bytes: &[u8], multibyte: bool, posix: bool, translate: Option<&CaseTranslation>) -> Result<Program, RegexCompileError> {
    let draft = Draft { insts: Vec::new(), pool: Vec::new(), classes: Vec::new(), groups: 0, slots: 0, posix };
    let mut parser = Parser {
        bytes, pos: 0, multibyte, translate, fold: translate.map(Fold::new), draft, open: Vec::new(), arms: Arms::at(0), last: None, loops: 0,
    };
    parser.parse()?;
    let (mut draft, fold) = (parser.draft, parser.fold);
    let captures = 2 * (draft.groups.min(MAX_GROUP) + 1);
    draft.slots = captures + parser.loops as usize;
    let base = u32::try_from(captures).expect("at most 512 capture slots");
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
        while let Some(&c) = self.bytes.get(self.pos) {
            self.pos += 1;
            match c {
                b'^' if self.pos == 1 || at_begline_loc_p(self.bytes, self.pos) => self.anchor(RegexOp::BegLine),
                b'$' if self.pos == self.bytes.len() || at_endline_loc_p(self.bytes, self.pos) => self.assertion(RegexOp::EndLine),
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
        Ok(())
    }

    fn here(&self) -> usize {
        self.draft.insts.len()
    }

    fn take(&mut self, message: &str) -> Result<u8, RegexCompileError> {
        let &byte = self.bytes.get(self.pos).ok_or_else(|| RegexCompileError::new(message))?;
        self.pos += 1;
        Ok(byte)
    }

    fn atom(&mut self, inst: Inst, empty: bool) {
        self.last = Some(Atom { start: self.here(), empty, before: self.arms.empty });
        self.arms.empty &= empty;
        self.draft.insts.push(inst);
    }

    fn assertion(&mut self, op: RegexOp) {
        self.atom(Inst::Assert(op), true);
    }

    // GNU gives ^ and \` no preceding atom. A following postfix is literal.
    fn anchor(&mut self, op: RegexOp) {
        self.last = None;
        self.draft.insts.push(Inst::Assert(op));
    }

    fn class(&mut self, kind: Kind) -> u32 {
        self.draft.classes.push(Class::new(kind, self.fold.as_ref()));
        u32::try_from(self.draft.classes.len() - 1).expect("one class per pattern byte at most")
    }

    fn one(&mut self, kind: Kind) {
        let class = self.class(kind);
        self.atom(Inst::One(class), false);
    }

    fn charset(&mut self) -> Result<(), RegexCompileError> {
        let (negate, set) = parse_charset(self.bytes, &mut self.pos, self.multibyte, self.translate)?;
        self.one(Kind::Set { negate, bitmap: set.bitmap, ranges: set.ranges, classes: set.classes });
        Ok(())
    }

    fn escape(&mut self) -> Result<(), RegexCompileError> {
        const PREMATURE: &str = "Premature end of regular expression";
        let c = self.take("Trailing backslash")?;
        match c {
            b'(' => self.open_group()?,
            b')' => self.close_group()?,
            b'|' => self.alternate(),
            b'`' => self.anchor(RegexOp::BegBuf),
            b'\'' => self.assertion(RegexOp::EndBuf),
            b'=' => self.assertion(RegexOp::AtDot),
            b'b' => self.assertion(RegexOp::WordBound),
            b'B' => self.assertion(RegexOp::NotWordBound),
            b'<' => self.assertion(RegexOp::WordBeg),
            b'>' => self.assertion(RegexOp::WordEnd),
            b'_' => match self.take(PREMATURE)? {
                b'<' => self.assertion(RegexOp::SymBeg),
                b'>' => self.assertion(RegexOp::SymEnd),
                _ => return Err(RegexCompileError::invalid()),
            },
            b'w' | b'W' => self.one(Kind::Syntax { class: u8::from(SyntaxClass::Word), negate: c == b'W' }),
            b's' | b'S' => {
                let class = syntax_spec_code(self.take(PREMATURE)?);
                self.one(Kind::Syntax { class, negate: c == b'S' });
            }
            b'c' | b'C' => {
                let error = if c == b'c' { "\\c requires category character" } else { "\\C requires category character" };
                let category = self.take(error)?;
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

    fn is_open(&self, n: usize) -> bool {
        self.open.iter().any(|group| group.number == Some(n))
    }

    fn group_number(&mut self) -> Result<Option<usize>, RegexCompileError> {
        if self.bytes.get(self.pos) != Some(&b'?') {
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
        let number = usize::try_from(n).map_err(|_| RegexCompileError::too_big())?;
        if number == 0 || self.bytes.get(self.pos) != Some(&b':') || (number <= self.draft.groups && self.is_open(number)) {
            return Err(RegexCompileError::invalid());
        }
        self.pos += 1;
        Ok(Some(number))
    }

    fn save(&mut self, group: usize, end: usize) {
        if group <= MAX_GROUP {
            self.draft.insts.push(Inst::Save(u32::try_from(2 * group + end).expect("at most 512 slots")));
        }
    }

    fn open_group(&mut self) -> Result<(), RegexCompileError> {
        let number = self.group_number()?;
        let start = self.here();
        if let Some(n) = number {
            self.draft.groups = self.draft.groups.max(n);
            self.save(n, 0);
        }
        let arms = Arms::at(self.here());
        let outer = std::mem::replace(&mut self.arms, arms);
        self.open.push(Group { outer, number, start });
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
        self.last = Some(Atom { start: group.start, empty, before: self.arms.empty });
        self.arms.empty &= empty;
        Ok(())
    }

    /// Make alternatives of one character each a single class.
    fn join_arms(&mut self) {
        let from = self.arms.first;
        let arms: Vec<_> = self.draft.insts[from..].iter().skip(1).step_by(3).copied().chain(self.draft.insts.last().copied()).collect();
        let count = self.arms.exits.len() + 1;
        let single = |inst: &Inst| match *inst {
            Inst::One(_) => true,
            Inst::Lit { at, len } => self.literal_char(at).1 == len as usize,
            _ => false,
        };
        // Each but the last is `Split; one; Jump`.
        if count < 2 || self.here() - from != 3 * count - 2 || arms.len() != count || !arms.iter().all(single) { return; }
        let of = arms.into_iter().map(|inst| match inst {
            Inst::One(class) => self.draft.classes[class as usize].clone(),
            Inst::Lit { at, .. } => Class::new(Kind::Char(self.literal_char(at).0), self.fold.as_ref()),
            _ => unreachable!("each is a class or a literal"),
        }).collect();
        self.draft.insts.truncate(from);
        self.arms.exits.clear();
        self.one(Kind::Union(of));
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
        self.draft.insts.insert(start, Inst::Split { first: 1, second: distance(start, next) });
        self.arms.exits.push(self.here());
        self.draft.insts.push(Inst::Jump(0));
        self.arms.start = next;
        self.arms.any_empty |= self.arms.empty;
        self.arms.empty = true;
        self.last = None;
    }

    /// Replace a one-character atom by a loop over its class.
    fn run(&mut self, start: usize, min: u16, max: u16, mode: Mode) -> bool {
        if start + 1 != self.here() { return false; }
        let class = match self.draft.insts[start] {
            Inst::One(class) => class,
            Inst::Lit { at, .. } => {
                let code = self.literal_char(at).0;
                self.class(Kind::Char(code))
            }
            _ => return false,
        };
        self.draft.insts[start] = Inst::Run { class, min, max, mode };
        true
    }

    fn insert(&mut self, at: usize, insts: &[Inst]) {
        self.draft.insts.splice(at..at, insts.iter().copied());
    }

    fn loop_slot(&mut self) -> u32 {
        self.loops += 1;
        LOOP_SLOTS + self.loops - 1
    }

    fn postfix(&mut self, first: u8) {
        let Some(atom) = self.last.take() else { return };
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
        self.arms.empty = atom.before && (zero || atom.empty);
        let start = atom.start;
        let mode = if greedy { Mode::Greedy } else { Mode::Lazy };
        if !many {
            let end = distance(start, self.here() + 1);
            self.insert(start, &[prefer(greedy, 1, end)]);
        } else if !self.run(start, u16::from(!zero), 0, mode) {
            self.repeat(start, zero, greedy, atom.empty);
        }
    }

    /// `*` tests before its body, `+` after it.
    fn repeat(&mut self, start: usize, zero: bool, greedy: bool, empty: bool) {
        let body = self.here() - start;
        let slot = if empty { self.loop_slot() } else { 0 };
        let to = |n: usize| distance(0, n);
        match (zero, empty) {
            (true, false) => self.insert(start, &[prefer(greedy, 1, to(body + 2))]),
            (true, true) => self.insert(start, &[
                Inst::Check { slot, exit: to(body + 4) },
                prefer(greedy, 1, to(body + 3)),
                Inst::Open(slot),
            ]),
            (false, false) => return self.draft.insts.push(prefer(greedy, distance(body, 0), 1)),
            (false, true) => self.draft.insts.extend([
                Inst::Check { slot, exit: 4 },
                prefer(greedy, 1, 3),
                Inst::Open(slot),
            ]),
        }
        let back = distance(self.here(), start);
        self.draft.insts.push(Inst::Jump(back));
    }

    fn interval(&mut self) -> Result<(), RegexCompileError> {
        let after_brace = self.pos;
        let (min, max) = parse_interval(self.bytes, &mut self.pos)?;
        let Some(atom) = self.last.take() else {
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
            (_, Some(0)) => self.draft.insts.truncate(start),
            (1, Some(1)) => {}
            (0, Some(1)) => {
                let end = distance(start, self.here() + 1);
                self.insert(start, &[prefer(true, 1, end)]);
            }
            _ if self.run(start, min, max.unwrap_or(0), Mode::Greedy) => {}
            (0 | 1, None) => self.repeat(start, min == 0, true, atom.empty),
            _ => self.counted(start, min, max, atom.empty),
        }
        Ok(())
    }

    /// `Zero; Need; Full; Check; Split; Open; Inc; body; Jump Need`, less
    /// the parts the bounds make pointless.
    fn counted(&mut self, start: usize, min: u16, max: Option<u16>, empty: bool) {
        let count = self.loop_slot();
        let position = if empty { self.loop_slot() } else { 0 };
        let more = max != Some(min);
        let parts = [min > 0, max.is_some(), more && empty, more, more && empty];
        let head = 1 + parts.iter().filter(|&&part| part).count();
        // From the start: Inc sits at `head`, the exit past the final jump.
        let exit = head + 1 + (self.here() - start) + 1;
        let mut insts = vec![Inst::Zero(count)];
        let mut add = |wanted: bool, inst: &dyn Fn(usize) -> Inst| {
            if wanted { insts.push(inst(insts.len())); }
        };
        add(parts[0], &|at| Inst::Need { slot: count, min, body: distance(at, head) });
        add(parts[1], &|at| Inst::Full { slot: count, max: max.unwrap_or(0), exit: distance(at, exit) });
        add(parts[2], &|at| Inst::Check { slot: position, exit: distance(at, exit) });
        add(parts[3], &|at| prefer(true, 1, distance(at, exit)));
        add(parts[4], &|_| Inst::Open(position));
        add(true, &|_| Inst::Inc { slot: count, limit: max.unwrap_or(min) });
        self.insert(start, &insts);
        let back = distance(self.here(), start + 1);
        self.draft.insts.push(Inst::Jump(back));
    }

    fn literal(&mut self, first: u8) {
        let mut encoded = [0; emacs_char::MAX_MULTIBYTE_LENGTH];
        let len = if self.multibyte {
            let (c, len) = emacs_char::string_char(&self.bytes[self.pos - 1..]);
            self.pos += len - 1;
            let folded = self.translate.map_or(c, |table| table.translate(c));
            emacs_char::encode_char(folded, &mut encoded)
        } else {
            // Unibyte high bytes name opaque raw bytes. Only ASCII is folded.
            encoded[0] = if first.is_ascii() && let Some(table) = self.translate {
                regex_char_to_unibyte(table.translate(u32::from(first))).unwrap_or(first)
            } else {
                first
            };
            1
        };
        let at = u32::try_from(self.draft.pool.len()).expect("the pool is no longer than the pattern");
        self.draft.pool.extend_from_slice(&encoded[..usize::from(len)]);
        self.atom(Inst::Lit { at, len: u32::from(len) }, false);
    }
}

fn prefer(greedy: bool, body: u32, exit: u32) -> Inst {
    if greedy { Inst::Split { first: body, second: exit } } else { Inst::Split { first: exit, second: body } }
}
