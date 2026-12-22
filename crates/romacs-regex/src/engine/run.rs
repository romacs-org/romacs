//! The matcher: one backtracker that remembers failures.
//!
//! It tries alternatives in priority order, as GNU's does, and returns the
//! first match. A search that has done more work than an ordinary one
//! starts to record each (state, position) that has failed, and never tries
//! one again. Without backreferences whether a state can match from a
//! position does not depend on how it was reached, so the record holds for
//! every later candidate of the search, in either direction, and all the
//! candidates together cost at most states times text.
//!
//! A loop whose body can match empty enters its body once per position, as
//! GNU's `CHECK_INFINITE_LOOP` has it. There a state can be reached again
//! while its first visit is still being tried, so in such a program a state
//! is recorded only when its visit has failed. Elsewhere it is recorded on
//! arrival, which is the same thing and needs no stack.

mod loops;

use super::memo::Memo;
use super::one_char::{Reader, char_equal};
use super::parse::MAX_GROUP;
use super::program::{Inst, NO_NODE, Node, Program};
use super::search::filters_off;
use super::subject::{Subject, text_char};
use crate::emacs_char;
use crate::engine::class::regex_unibyte_to_char;
use crate::engine::pattern::{MatchRegisters, register_position};
use crate::engine::translate::re_tr;
use std::cell::Cell;

/// Bytes the record of failures may take.
const RECORD_LIMIT: usize = 16 << 20;
/// Entries either stack may hold: 24 MB of choices, 16 MB of saved slots.
const STACK_LIMIT: usize = 1 << 20;
/// Entries whose storage is kept for the next search.
const STACK_KEPT: usize = 1 << 14;
/// Work between looks at the clock: `C-g`, and the budgets below.
const QUANTUM: i64 = 4096;
/// Characters a loop or comparison passes between looks for `C-g`.
const STRETCH: usize = 4096;
/// Work a search may do before it starts the record: a base, and so much
/// per byte it has covered.
const PLAIN_WORK: u64 = 8192;
const PLAIN_WORK_PER_BYTE: u64 = 8;
/// Work a search may do per state and byte with the record, which keeps it
/// far below this unless the record has to drop blocks.
const RECORD_WORK_PER_STATE: u64 = 64;
/// Work a pattern with a backreference may do.
const BACKREF_WORK: u64 = 1 << 28;

const UNSET: usize = usize::MAX;

/// A choice left to try. `lo` tells a plain branch from the end of a
/// state's visit and from a one-character loop at `pc`, whose exits down to
/// `lo` (greedy) or on from `d` (lazy) are left.
#[derive(Clone, Copy)]
struct Frame {
    pc: u32,
    undo: u32,
    d: usize,
    lo: usize,
}

const BRANCH: usize = usize::MAX;
const VISIT: usize = usize::MAX - 1;

/// When to record failures, and in how much room.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Recording {
    /// Work a search may do before it starts; `None` starts at once.
    pub(crate) after: Option<u64>,
    /// Bytes the record may take.
    pub(crate) limit: usize,
}

impl Recording {
    pub(crate) const WHEN_BUSY: Self = Self { after: Some(PLAIN_WORK), limit: RECORD_LIMIT };
    #[cfg(test)]
    pub(crate) const ALWAYS: Self = Self { after: None, limit: RECORD_LIMIT };
    /// One block: failures are mostly forgotten.
    #[cfg(test)]
    pub(crate) const TINY: Self = Self { after: None, limit: 1 };

    #[cfg(not(test))]
    fn current() -> Self {
        Self::WHEN_BUSY
    }

    #[cfg(test)]
    fn current() -> Self {
        RECORDING.get()
    }
}

#[cfg(test)]
thread_local! {
    /// How the searches of a test record.
    pub(crate) static RECORDING: Cell<Recording> = const { Cell::new(Recording::WHEN_BUSY) };
    /// Starts tried.
    pub(crate) static ATTEMPTS: Cell<u64> = const { Cell::new(0) };
    /// The most bytes a search has held.
    pub(crate) static PEAK_STORAGE: Cell<usize> = const { Cell::new(0) };
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Stop {
    Quit,
    /// The stack is full.
    Memory,
    /// The work limit is spent.
    Work,
    /// The match depends on text past a tentative end.
    Horizon,
}

impl Stop {
    /// What the user is told, of a pattern with BACKREFS or without.
    fn message(self, backrefs: bool) -> Option<&'static str> {
        match self {
            Self::Memory => Some(STACK_FULL),
            Self::Work if backrefs => Some("Regexp search gave up: its back reference takes too many tries on this text"),
            Self::Work => Some("Regexp search gave up: too much backtracking on this text"),
            Self::Quit | Self::Horizon => None,
        }
    }
}

thread_local! {
    static SPENT: Cell<u64> = const { Cell::new(0) };
    static GAVE_UP: Cell<Option<&'static str>> = const { Cell::new(None) };
}

/// GNU's message, for the same event: no room for another choice.
const STACK_FULL: &str = "Stack overflow in regexp matcher";

/// Why the last search gave up, if it did: a message for the user. Asking
/// forgets it. Such a search has reported no match.
#[must_use]
pub fn take_matcher_error() -> Option<&'static str> {
    GAVE_UP.take()
}

/// Work this thread's searches have done so far: candidates and choices
/// tried, and characters scanned. It counts across calls, so that a host
/// search made of several can be held to a bound as a whole.
#[must_use]
pub fn matcher_work() -> u64 {
    SPENT.get()
}

enum End {
    Found(usize),
    Failed,
    Stopped(Stop),
    /// Start the record and go on from here.
    Record(usize, usize),
}

/// Where a search has arrived at its program's `Arrive`, for some of the
/// positions last seen: a candidate that begins on a loop an earlier one has
/// followed fails at once, long before the full record is worth starting.
#[derive(Default)]
struct Arrivals {
    /// Per block of 64 positions, its search and number, and a bit for each.
    blocks: [((u64, usize), u64); 16],
    /// Counts searches, so that a new one need not clear the blocks.
    search: u64,
}

impl Arrivals {
    /// Note an arrival at D. Whether it is the first known one.
    #[inline]
    fn first(&mut self, d: usize) -> bool {
        let (tag, bit) = ((self.search, d / 64), 1 << (d % 64));
        let block = &mut self.blocks[d / 64 % 16];
        if block.0 != tag { *block = (tag, 0); }
        let first = block.1 & bit == 0;
        block.1 |= bit;
        first
    }
}

/// One search's state, its storage reused by the next.
#[derive(Default)]
pub(crate) struct Matcher {
    frames: Vec<Frame>,
    undo: Vec<(u32, usize)>,
    slots: Vec<usize>,
    best: Option<(usize, Vec<usize>)>,
    memo: Option<Memo>,
    arrivals: Arrivals,
    fuel: i64,
    /// What `fuel` was last filled to.
    filled: i64,
    work: u64,
    budget: u64,
    span: usize,
    /// Where the first candidate was.
    origin: Option<usize>,
    /// The candidate being tried.
    at: usize,
    /// Candidates after `.0`, up to `.1`, that must fail: they begin within
    /// the leading run of one that has failed.
    skip: (usize, usize),
    dirty: bool,
    record_limit: usize,
    pub(crate) stopped: Option<Stop>,
}

impl Matcher {
    /// Begin a search of PATTERN over candidates and matches within SPAN bytes.
    pub(crate) fn begin(&mut self, program: &Program, span: usize) {
        let recording = Recording::current();
        GAVE_UP.set(None);
        self.slots.clear();
        self.slots.resize(program.slots, UNSET);
        self.arrivals.search += 1;
        self.dirty = false;
        self.stopped = None;
        self.span = span;
        self.record_limit = recording.limit;
        self.work = 0;
        self.fuel = 0;
        self.filled = 0;
        self.origin = None;
        self.skip = (0, 0);
        self.budget = if program.backrefs { BACKREF_WORK + 64 * span as u64 } else { recording.after.unwrap_or(0) };
        if recording.after.is_none() && !program.backrefs { self.start_record(program); }
    }

    fn start_record(&mut self, program: &Program) {
        self.memo = Some(Memo::new(program.states, self.span, self.record_limit));
        self.work = 0;
        let size = (program.states + program.size) as u64;
        self.budget = RECORD_WORK_PER_STATE.saturating_mul(size).saturating_mul(self.span as u64 + 1024);
    }

    /// Move the fuel burnt into `work`, and refill.
    fn settle(&mut self, fuel: i64) {
        let burnt = (self.filled - self.fuel).cast_unsigned();
        self.work = self.work.saturating_add(burnt);
        SPENT.set(SPENT.get().wrapping_add(burnt));
        self.fuel = fuel;
        self.filled = fuel;
    }

    pub(crate) fn finish(&mut self) {
        #[cfg(test)]
        PEAK_STORAGE.set(PEAK_STORAGE.get().max(self.storage()));
        self.settle(0);
        self.memo = None;
        self.frames.clear();
        self.undo.clear();
        if self.frames.capacity() > STACK_KEPT { self.frames.shrink_to(STACK_KEPT); }
        if self.undo.capacity() > STACK_KEPT { self.undo.shrink_to(STACK_KEPT); }
    }

    #[cfg(test)]
    fn storage(&self) -> usize {
        self.frames.capacity() * size_of::<Frame>()
            + self.undo.capacity() * size_of::<(u32, usize)>()
            + self.memo.as_ref().map_or(0, Memo::bytes)
    }

    /// Match at POS, filling REGS. `None` with `stopped` set is no answer.
    pub(crate) fn candidate(&mut self, subject: &Subject<'_>, horizon: bool, pos: usize, regs: &mut MatchRegisters) -> Option<usize> {
        let program = &subject.pattern.program;
        #[cfg(test)]
        ATTEMPTS.set(ATTEMPTS.get() + 1);
        if self.stopped.is_some() { return None; }
        if !filters_off()
            && ((pos > self.skip.0 && pos <= self.skip.1) || (pos < subject.stop && !program.first[0].has(subject.text[pos])))
        {
            return self.pass_over();
        }
        self.start_at(pos);
        let reader = Reader {
            translate: subject.pattern.translation(),
            syntax: subject.syntax,
            multibyte: subject.pattern.target_multibyte(),
        };
        let exact = reader.translate.is_none() && subject.pattern.multibyte() == reader.multibyte;
        let mut machine = Machine { matcher: self, program, subject, reader, horizon, exact };
        let mut end = if machine.matcher.memo.is_some() { machine.run::<true>(0, pos) } else { machine.run::<false>(0, pos) };
        if let End::Record(pc, d) = end {
            machine.matcher.start_record(program);
            end = machine.run::<true>(pc, d);
        }
        match end {
            End::Found(end) => {
                self.publish(program, pos, end, regs);
                Some(end)
            }
            End::Stopped(stop) => {
                self.stopped = Some(stop);
                GAVE_UP.set(stop.message(program.backrefs));
                None
            }
            End::Failed | End::Record(..) => {
                self.skip.0 = pos;
                None
            }
        }
    }

    /// A candidate that must fail. Many in a row must still hear `C-g`.
    #[inline]
    fn pass_over(&mut self) -> Option<usize> {
        self.fuel -= 1;
        if self.fuel < -QUANTUM {
            self.settle(0);
            if crate::host::quit_pending() { self.stopped = Some(Stop::Quit); }
        }
        None
    }

    /// Forget the candidate before the one at POS.
    #[inline]
    fn start_at(&mut self, pos: usize) {
        self.fuel -= 1;
        self.origin.get_or_insert(pos);
        self.at = pos;
        self.skip = (0, 0);
        self.frames.clear();
        self.undo.clear();
        self.best = None;
        if self.dirty {
            self.slots.fill(UNSET);
            self.dirty = false;
        }
    }

    fn publish(&self, program: &Program, pos: usize, end: usize, regs: &mut MatchRegisters) {
        regs.start.clear();
        regs.end.clear();
        regs.start.push(register_position(pos));
        regs.end.push(register_position(end));
        let position = |slot: usize| if slot == UNSET { -1 } else { register_position(slot) };
        // Later groups count but capture nothing, and need no room.
        for group in 1..=program.groups.min(MAX_GROUP) {
            let (start, end) = (self.slots[2 * group], self.slots[2 * group + 1]);
            // An end is only meaningful once its group has begun again.
            regs.start.push(position(start));
            regs.end.push(position(end));
        }
    }
}

struct Machine<'a> {
    matcher: &'a mut Matcher,
    program: &'a Program,
    subject: &'a Subject<'a>,
    reader: Reader<'a>,
    horizon: bool,
    /// Literals compare as bytes.
    exact: bool,
}

/// `Break` ends the run.
type Flow<T> = Result<T, End>;

impl Machine<'_> {
    // SMELL(long-function): one arm per instruction, each a line or two or a
    // call, and splitting them costs the loop its registers.
    #[expect(clippy::too_many_lines, reason = "one arm per instruction, each a line or two or a call")]
    fn run<const RECORD: bool>(&mut self, mut pc: usize, mut d: usize) -> End {
        let program = self.program;
        let text = self.subject.text;
        let stop = self.subject.stop;
        macro_rules! flow {
            ($e:expr) => { match $e { Ok(value) => value, Err(end) => return end } };
        }
        loop {
            let mut go = !RECORD || flow!(self.arrive(pc, d));
            if go {
                match program.insts[pc] {
                    Inst::Lit { at, len } => {
                        let literal = &program.pool[at as usize..(at + len) as usize];
                        (go, d) = self.literal(literal, d);
                        pc += 1;
                    }
                    Inst::One(class) => {
                        let len = if d < stop { program.classes[class as usize].step(&self.reader, text, d) } else { 0 };
                        go = len != 0;
                        d += len;
                        pc += 1;
                    }
                    Inst::Run { .. } => {
                        if let Some(at) = flow!(self.run_loop::<RECORD>(pc, d)) {
                            d = at;
                            pc += 1;
                        } else {
                            go = false;
                        }
                    }
                    Inst::Split { first, second } => {
                        let (first, second) = (first as usize, second as usize);
                        if d < stop {
                            let byte = text[d];
                            match (program.first[first].has(byte), program.first[second].has(byte)) {
                                (true, true) => {
                                    flow!(self.push(second, d, BRANCH));
                                    pc = first;
                                }
                                (true, false) => pc = first,
                                (false, true) => pc = second,
                                (false, false) => go = false,
                            }
                        } else {
                            flow!(self.push(second, d, BRANCH));
                            pc = first;
                        }
                    }
                    Inst::Jump(to) => {
                        pc = to as usize;
                        self.matcher.fuel -= 1;
                        if self.matcher.fuel < 0 { flow!(self.refuel::<RECORD>(pc, d)); }
                    }
                    Inst::Arrive => {
                        go = RECORD || self.matcher.arrivals.first(d);
                        pc += 1;
                    }
                    Inst::Save(slot) | Inst::Open(slot) => {
                        flow!(self.set(slot, d));
                        pc += 1;
                    }
                    Inst::Check { slot, exit } => {
                        pc = if self.matcher.slots[slot as usize] == d { exit as usize } else { pc + 1 };
                    }
                    Inst::Zero(slot) => {
                        flow!(self.set(slot, 0));
                        pc += 1;
                    }
                    Inst::Need { slot, min, body } => {
                        pc = if self.matcher.slots[slot as usize] < usize::from(min) { body as usize } else { pc + 1 };
                    }
                    Inst::Full { slot, max, exit } => {
                        pc = if self.matcher.slots[slot as usize] >= usize::from(max) { exit as usize } else { pc + 1 };
                    }
                    Inst::Inc { slot, limit } => {
                        let count = self.matcher.slots[slot as usize];
                        if count < usize::from(limit) { flow!(self.set(slot, count + 1)); }
                        pc += 1;
                    }
                    Inst::Assert(assertion) => {
                        go = self.subject.holds(assertion, d);
                        pc += 1;
                    }
                    Inst::Backref(group) => {
                        (go, d) = flow!(self.backref(usize::from(group), d));
                        pc += 1;
                    }
                    Inst::Match => {
                        if self.horizon && d >= stop { return End::Stopped(Stop::Horizon); }
                        if !program.posix || d >= stop { return End::Found(d); }
                        if self.matcher.best.as_ref().is_none_or(|&(end, _)| d > end) {
                            self.matcher.best = Some((d, self.matcher.slots.clone()));
                        }
                        go = false;
                    }
                    Inst::Fail => go = false,
                }
            }
            if !go {
                if self.horizon && d >= stop { return End::Stopped(Stop::Horizon); }
                self.matcher.fuel -= 1;
                if self.matcher.fuel < 0 { flow!(self.refuel::<RECORD>(program.insts.len() - 1, d)); }
                (pc, d) = flow!(self.retry::<RECORD>());
            }
        }
    }

    /// Account for a quantum of work, off the fast path.
    #[cold]
    #[inline(never)]
    fn refuel<const RECORD: bool>(&mut self, pc: usize, d: usize) -> Flow<()> {
        let matcher = &mut *self.matcher;
        matcher.settle(QUANTUM);
        if crate::host::quit_pending() { return Err(End::Stopped(Stop::Quit)); }
        let covered = if RECORD { 0 } else { matcher.at.abs_diff(matcher.origin.unwrap_or(d)) + d.abs_diff(matcher.at) };
        let earned = PLAIN_WORK_PER_BYTE * covered as u64;
        if matcher.work <= matcher.budget.saturating_add(QUANTUM.cast_unsigned() + earned) { return Ok(()); }
        if RECORD || self.program.backrefs { return Err(End::Stopped(Stop::Work)); }
        Err(End::Record(pc, d))
    }

    /// The matches to try next, or the end of the candidate.
    #[inline]
    fn retry<const RECORD: bool>(&mut self) -> Flow<(usize, usize)> {
        loop {
            let Some(&frame) = self.matcher.frames.last() else {
                let Some((end, slots)) = self.matcher.best.take() else { return Err(End::Failed) };
                self.matcher.slots = slots;
                return Err(End::Found(end));
            };
            while self.matcher.undo.len() > frame.undo as usize {
                let (slot, value) = self.matcher.undo.pop().expect("longer than the mark");
                self.matcher.slots[slot as usize] = value;
            }
            if frame.lo == BRANCH {
                self.matcher.frames.pop();
                return Ok((frame.pc as usize, frame.d));
            }
            if RECORD && frame.lo == VISIT {
                self.matcher.frames.pop();
                self.record(frame.pc as usize, frame.d);
                continue;
            }
            if let Some(d) = self.next_exit::<RECORD>(frame)? {
                return Ok((frame.pc as usize + 1, d));
            }
        }
    }

    #[inline]
    fn push(&mut self, pc: usize, d: usize, lo: usize) -> Flow<()> {
        let matcher = &mut *self.matcher;
        if matcher.frames.len() == matcher.frames.capacity() { grow(&mut matcher.frames)?; }
        #[expect(clippy::cast_possible_truncation, reason = "both are bounded far below 2^32")]
        matcher.frames.push(Frame { pc: pc as u32, undo: matcher.undo.len() as u32, d, lo });
        Ok(())
    }

    /// Change a slot, so that the choices made before can restore it.
    #[inline]
    fn set(&mut self, slot: u32, value: usize) -> Flow<()> {
        let matcher = &mut *self.matcher;
        matcher.dirty = true;
        let old = std::mem::replace(&mut matcher.slots[slot as usize], value);
        if !matcher.frames.is_empty() {
            if matcher.undo.len() == matcher.undo.capacity() { grow(&mut matcher.undo)?; }
            matcher.undo.push((slot, old));
        }
        Ok(())
    }

    fn state(&self, node: Node) -> usize {
        let (from, to) = node.counters;
        let counts = self.program.counters[from as usize..to as usize].iter();
        node.base as usize + counts.map(|&(slot, stride)| self.matcher.slots[slot as usize] * stride as usize).sum::<usize>()
    }

    fn record(&mut self, state: usize, d: usize) {
        if let Some(memo) = &mut self.matcher.memo { memo.record(state, d); }
    }

    /// Whether to try the state at PC and D, or it has failed before.
    #[inline]
    fn arrive(&mut self, pc: usize, d: usize) -> Flow<bool> {
        let node = self.program.nodes[pc];
        if node.base == NO_NODE { return Ok(true); }
        let state = self.state(node);
        let Some(memo) = &mut self.matcher.memo else { return Ok(true) };
        if memo.failed(state, d) { return Ok(false); }
        if self.program.reentrant {
            self.push(state, d, VISIT)?;
        } else {
            memo.record(state, d);
        }
        Ok(true)
    }

    #[inline]
    fn literal(&self, literal: &[u8], d: usize) -> (bool, usize) {
        let text = &self.subject.text[d..self.subject.stop.max(d)];
        if self.exact {
            if let Some(window) = text.get(..literal.len()) {
                return if window == literal { (true, d + literal.len()) } else { (false, d) };
            }
            // Report the end of the text only if all before it matched.
            return (false, if literal.starts_with(text) { d + text.len() } else { d });
        }
        self.folded_literal(literal, d)
    }

    fn folded_literal(&self, literal: &[u8], mut d: usize) -> (bool, usize) {
        let Subject { text, stop, pattern, .. } = *self.subject;
        let mut at = 0;
        while at < literal.len() {
            if d >= stop { return (false, d); }
            let (byte, wanted) = (text[d], literal[at]);
            if byte < 0x80 && wanted < 0x80 {
                let folded = re_tr(self.reader.translate, u32::from(byte));
                if folded < 0x80 {
                    if folded != u32::from(wanted) { return (false, d); }
                    (at, d) = (at + 1, d + 1);
                    continue;
                }
            }
            let (wanted, width) = if pattern.multibyte() {
                emacs_char::string_char(&literal[at..])
            } else {
                (regex_unibyte_to_char(wanted), 1)
            };
            let Some((code, len)) = text_char(text, d, self.reader.multibyte) else { return (false, d) };
            if !char_equal(&self.reader, code, wanted) { return (false, d); }
            (at, d) = (at + width, d + len);
        }
        (true, d)
    }

    /// Whether the text at D repeats GROUP. It spans as many bytes, as in
    /// GNU, even where characters of other lengths fold together.
    fn backref(&mut self, group: usize, d: usize) -> Flow<(bool, usize)> {
        let text = self.subject.text;
        let (start, end) = (self.matcher.slots[2 * group], self.matcher.slots[2 * group + 1]);
        let Some(captured) = (start != UNSET && end != UNSET).then(|| text.get(start..end)).flatten() else { return Ok((false, d)) };
        let next = d + captured.len();
        if next > self.subject.stop { return Ok((false, self.subject.stop.max(d))); }
        let window = &text[d..next];
        let same = captured == window;
        // Most differ early: only a long one that agrees is worth charging.
        if same { self.matcher.fuel -= (captured.len() / 128).cast_signed() as i64; }
        Ok((same || (self.reader.translate.is_some() && self.folds_to(captured, window)?), next))
    }

    /// Whether A and B are the same characters but for their case.
    fn folds_to(&mut self, a: &[u8], b: &[u8]) -> Flow<bool> {
        let (mut at, mut other, mut seen) = (0, 0, 0usize);
        loop {
            let multibyte = self.reader.multibyte;
            let (Some((x, width)), Some((y, wide))) = (text_char(a, at, multibyte), text_char(b, other, multibyte)) else {
                return Ok(at == a.len() && other == b.len());
            };
            if x != y && re_tr(self.reader.translate, x) != re_tr(self.reader.translate, y) { return Ok(false); }
            (at, other, seen) = (at + width, other + wide, seen + 1);
            if seen.is_multiple_of(STRETCH) { poll()?; }
            if seen.is_multiple_of(16) { self.matcher.fuel -= 1; }
        }
    }
}

/// Stop for a pending `C-g`.
fn poll() -> Flow<()> {
    if crate::host::quit_pending() { Err(End::Stopped(Stop::Quit)) } else { Ok(()) }
}

#[cold]
#[inline(never)]
fn grow<T>(stack: &mut Vec<T>) -> Flow<()> {
    let len = stack.len();
    if len >= STACK_LIMIT { return Err(End::Stopped(Stop::Memory)); }
    stack.reserve_exact(len.max(64).min(STACK_LIMIT - len));
    Ok(())
}
