//! The matcher.
//!
//! It tries alternatives in priority order, as GNU's does, and returns the
//! first match. A search that has done more work than an ordinary one goes on
//! in [`lockstep`]: the same program, all its paths at once. Only one with a
//! back reference cannot, and gives up at a limit instead.

mod lockstep;
mod loops;

use super::gap;
use super::one_char::{Reader, char_equal};
use super::parse::MAX_GROUP;
use super::program::{Inst, Program};
use super::search::Found;
use super::facts::{Subject, text_char};
use crate::emacs_char;
use crate::engine::class::regex_unibyte_to_char;
use crate::engine::translate::re_tr;
use std::ops::Range;

/// Entries a stack may hold: 24 MB of choices, 16 MB of saved slots.
const STACK_LIMIT: usize = 1 << 20;
/// Entries whose storage is kept for the next search.
const STACK_KEPT: usize = 1 << 14;
/// Work between looks for `C-g`, and at the budgets below. One unit is an
/// instruction run, a character a loop passes or a start tried.
const QUANTUM: i64 = 4096;
/// Work of a short search, which need not know what a longer one remembers.
const SHORT: i64 = 256;
/// Characters a loop, or bytes a comparison, passes between looks for `C-g`.
const STRETCH: usize = 4096;
/// A literal longer than this is work by its length too.
const LONG_LITERAL: usize = 64;
/// Work a search may do before it goes on in lockstep: a base, and so much
/// per byte it has covered.
const FREE_WORK: u64 = 8 << 10;
const WORK_PER_BYTE: u64 = 8;
/// Work a search may do that cannot go on so, with a back reference or
/// because its pattern is too large, and so much per byte of its windows.
const BACKREF_WORK: u64 = 1 << 28;
const LARGE_WORK: u64 = 1 << 19;
const ALONE_WORK_PER_BYTE: u64 = 64;

const UNSET: usize = usize::MAX;
const NOWHERE: (usize, usize) = (UNSET, 0);

/// The work of setting or copying SLOTS slots.
fn slot_work(slots: usize) -> i64 {
    (slots / 8).cast_signed() as i64
}

/// A choice left to try. `lo` tells a plain branch from a one-character loop
/// at `pc`, whose exits down to `lo` (greedy) or on from `d` (lazy) are left,
/// or in lockstep, that has passed `lo` characters and may pass another.
#[derive(Clone, Copy)]
struct Frame {
    pc: u32,
    undo: u32,
    d: usize,
    lo: usize,
}

const BRANCH: usize = usize::MAX;

/// Why a search has no answer.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Stop {
    /// It depends on text past the window. Every start searched before this
    /// one fails.
    More(usize),
    /// The host's probe asked for it.
    Quit,
    /// A limit on work or memory is reached, for the user to read.
    GaveUp(&'static str),
}

/// GNU's message, for the same event: no room for another choice.
const STACK_FULL: &str = "Stack overflow in regexp matcher";
const BACKREF_SPENT: &str = "Regexp search gave up: its back reference takes too many tries on this text";
const COUNTS_SPENT: &str = "Regexp search gave up: with its counts written out the pattern is too large for this text";
const SIZE_SPENT: &str = "Regexp search gave up: the pattern is too large for this text";

enum End {
    Found(usize),
    Failed,
    Stopped(Stop),
    /// It has done more work than an ordinary search, or left more choices.
    Spent,
    Full,
}

/// What a search has come to.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Pace {
    /// A short one need not know what a longer one remembers.
    Short,
    /// It has done enough work to look for `C-g`: all of that is in use.
    Busy,
    /// An attempt has run out as well: look at the allowance before the next.
    Broke,
}

/// One logical search: its limits, what it has spent of them and its
/// storage, over all the windows of text it looks at.
pub(crate) struct Matcher {
    frames: Vec<Frame>,
    undo: Vec<(u32, usize)>,
    slots: Vec<usize>,
    /// How many groups the slots begin with. Later ones of the pattern count
    /// but capture nothing, and need no room.
    groups: usize,
    best: Option<(usize, Vec<usize>)>,
    crowd: lockstep::Crowd,
    fuel: i64,
    /// What `fuel` was last filled to.
    filled: i64,
    /// Work of the searches before this one since the last look for `C-g`.
    /// It decides only when the next look is, never what a search does.
    unlooked: i64,
    work: u64,
    /// The bytes of all windows until now.
    bytes: u64,
    /// Those read in the windows before this one, and the stretch of this.
    covered: usize,
    read: Range<usize>,
    /// Work paths did at once, which no attempt is charged with.
    apart: u64,
    pace: Pace,
    /// [`Program::run`], once busy.
    run: usize,
    /// The candidate being tried.
    at: usize,
    /// The leading loop, entered from the first to the last of these, fails.
    fails: (usize, usize),
    /// Will be `fails` if the candidate fails.
    passes: (usize, usize),
    dirty: bool,
    /// The work each attempt may do before lockstep goes on, if not what a
    /// search in use may: none at 0, all it needs at the most.
    #[cfg(test)]
    pub(crate) allowance: Option<u64>,
    #[cfg(test)]
    pub(crate) tried: u64,
    #[cfg(test)]
    pub(crate) peak: usize,
    /// Run the program from every start: what the filters are compared with.
    #[cfg(test)]
    pub(crate) every_start: bool,
}

impl Matcher {
    pub(crate) fn new() -> Self {
        Self {
            frames: Vec::new(),
            undo: Vec::new(),
            slots: Vec::new(),
            groups: 0,
            best: None,
            crowd: lockstep::Crowd::default(),
            fuel: SHORT,
            filled: SHORT,
            unlooked: 0,
            work: 0,
            bytes: 0,
            covered: 0,
            read: 0..0,
            apart: 0,
            pace: Pace::Short,
            run: UNSET,
            at: 0,
            fails: NOWHERE,
            passes: NOWHERE,
            dirty: false,
            #[cfg(test)]
            allowance: None,
            #[cfg(test)]
            tried: 0,
            #[cfg(test)]
            peak: 0,
            #[cfg(test)]
            every_start: false,
        }
    }

    fn busy(&self) -> bool {
        self.pace != Pace::Short
    }

    /// The allowance a test sets.
    #[inline]
    #[cfg_attr(not(test), expect(clippy::unused_self, reason = "only a test sets one"))]
    fn forced(&self) -> Option<u64> {
        #[cfg(test)]
        return self.allowance;
        #[cfg(not(test))]
        None
    }

    /// Whether to try every start.
    #[inline]
    #[cfg_attr(not(test), expect(clippy::unused_self, reason = "only a test turns them off"))]
    pub(crate) fn filters_off(&self) -> bool {
        #[cfg(test)]
        return self.every_start;
        #[cfg(not(test))]
        false
    }

    /// Start another search, with nothing spent: its limits and what it learns
    /// come when they would after any other. What is left of the work since
    /// the last look is kept apart, so that many short ones look as often as
    /// a long one.
    #[inline]
    pub(crate) fn renew(&mut self) {
        self.unlooked += SHORT - self.fuel;
        (self.fuel, self.filled) = (SHORT, SHORT);
        (self.work, self.bytes) = (0, 0);
        if self.busy() { self.end_busy(); }
    }

    /// Look for `C-g` if the searches before this one owe it.
    #[inline]
    pub(crate) fn look_if_due(&mut self, subject: &Subject<'_>) -> Result<(), Stop> {
        if self.unlooked < QUANTUM { Ok(()) } else { self.look(subject) }
    }

    #[cold]
    fn look(&mut self, subject: &Subject<'_>) -> Result<(), Stop> {
        self.unlooked = 0;
        subject.poll()
    }

    /// Go on at START in a window of SPAN bytes. What has failed in another window
    /// does not hold here: a position is another one, and so is the end.
    #[inline]
    pub(crate) fn enter(&mut self, program: &Program, start: usize, span: usize) {
        gap::step(program.slots / 8);
        self.slots.clear();
        self.slots.resize(program.slots, UNSET);
        self.groups = program.groups.min(MAX_GROUP);
        self.fuel -= slot_work(program.slots);
        self.dirty = false;
        self.bytes += span as u64;
        self.at = start;
        if self.busy() { self.forget(); }
    }

    /// Whether SPAN more bytes complete a STRETCH of those searched in the
    /// windows before. The first window ends none: its own scan looks as it goes.
    pub(crate) fn ends_stretch(&self, span: usize, stretch: usize) -> bool {
        self.bytes != 0 && self.bytes / stretch as u64 != (self.bytes + span as u64) / stretch as u64
    }

    /// Done with a window. Keep a little storage for the next.
    #[inline]
    pub(crate) fn leave(&mut self) {
        self.settle(self.fuel);
        #[cfg(test)]
        { self.peak = self.peak.max(self.storage()); }
        self.best = None;
        self.drop_stacks();
        if self.busy() {
            self.saw(self.at);
            self.covered += self.read.len();
            self.crowd.shrink();
        }
    }

    /// Keep a little of the stacks.
    fn drop_stacks(&mut self) {
        #[cfg(test)]
        { self.peak = self.peak.max(self.storage()); }
        self.frames.clear();
        self.undo.clear();
        if self.frames.capacity() > STACK_KEPT { self.frames.shrink_to(STACK_KEPT); }
        if self.undo.capacity() > STACK_KEPT { self.undo.shrink_to(STACK_KEPT); }
    }

    /// Work spent, up to the last look at it.
    pub(crate) fn work(&self) -> u64 {
        self.work
    }

    /// Move the fuel burnt into `work`, and go on with FUEL.
    fn settle(&mut self, fuel: i64) {
        let burnt = (self.filled - self.fuel).cast_unsigned();
        self.work = self.work.saturating_add(burnt);
        self.fuel = fuel;
        self.filled = fuel;
    }

    /// The search has read up to D, for a match at `at`.
    fn saw(&mut self, d: usize) {
        self.read = self.read.start.min(self.at)..self.read.end.max(d);
    }

    /// Whether attempts have not yet done all the work they may.
    fn affords(&mut self) -> bool {
        if let Some(work) = self.forced() { return work > 0; }
        self.settle(self.fuel);
        self.work - self.apart <= FREE_WORK + WORK_PER_BYTE * (self.covered + self.read.len()) as u64
    }

    /// Whether an attempt may go on.
    fn check(&mut self, subject: &Subject<'_>, d: usize) -> Result<(), End> {
        let program = &subject.pattern.program;
        if !self.busy() {
            self.start_busy(program);
            self.passes = self.passed_before(subject);
            if self.forced().is_none() {
                // A loop may have overdrawn the fuel: that is owed a look.
                self.unlooked -= self.fuel;
                self.settle(QUANTUM - SHORT);
                return Ok(());
            }
        }
        self.settle(QUANTUM);
        self.look(subject)?;
        if self.crowd.on { return Ok(()); }
        self.saw(d);
        if program.alone {
            let (most, why) = limit(program);
            return if self.work > most + ALONE_WORK_PER_BYTE * self.bytes { Err(End::Stopped(Stop::GaveUp(why))) } else { Ok(()) };
        }
        let goes_on = self.forced().map_or_else(|| self.affords(), |work| work == u64::MAX);
        if goes_on { Ok(()) } else { Err(End::Spent) }
    }

    #[cold]
    fn start_busy(&mut self, program: &Program) {
        (self.pace, self.run) = (Pace::Busy, program.run);
        (self.covered, self.apart) = (0, 0);
        self.forget();
    }

    /// What the leading loop's fact would be had the search been busy when
    /// this candidate entered it. Its frame is the lowest, unless that is of
    /// a later turn round an outer loop: then it began further on.
    fn passed_before(&self, subject: &Subject<'_>) -> (usize, usize) {
        let program = &subject.pattern.program;
        let Some(frame) = self.frames.first().filter(|frame| frame.pc as usize == program.run && frame.lo != BRANCH) else { return NOWHERE };
        let Inst::Run { class, min, .. } = program.insts[program.run] else { return NOWHERE };
        let (class, reader) = (&program.classes[class as usize], subject.reader());
        let least = (0..min).fold(self.at, |d, _| if d < frame.lo { d + class.step(&reader, subject.text, d) } else { d });
        if least == frame.lo { (self.at, frame.d) } else { NOWHERE }
    }

    #[cold]
    fn end_busy(&mut self) {
        self.crowd.renew();
        (self.pace, self.run) = (Pace::Short, UNSET);
        self.unlooked += QUANTUM - SHORT;
    }

    /// Nothing is known yet of this window.
    fn forget(&mut self) {
        self.read = self.at..self.at;
        (self.fails, self.passes) = (NOWHERE, NOWHERE);
        self.crowd.enter();
    }

    /// Whether no match starts at POS, as other starts have shown.
    fn is_past(&self, program: &Program, pos: usize) -> bool {
        self.crowd.tried.contains(&pos) || self.fails.0 < pos && pos <= self.fails.1 && program.run_stands && !self.filters_off()
    }

    /// Charge for STEPS each less than an instruction's work.
    #[inline]
    fn spend(&mut self, steps: usize) {
        gap::step(steps);
        self.fuel -= (steps / 2).cast_signed() as i64;
    }

    /// A filter asked the caller STEPS times: that is work.
    pub(crate) fn asked(&mut self, subject: &Subject<'_>, steps: usize) -> Result<(), Stop> {
        self.spend(2 * steps);
        self.breathe(subject)
    }

    /// Within a long step, which has charged its work: hear `C-g`.
    fn breathe(&mut self, subject: &Subject<'_>) -> Result<(), Stop> {
        if self.fuel >= -QUANTUM { return Ok(()); }
        self.settle(0);
        self.look(subject)
    }

    #[cfg(test)]
    pub(crate) fn storage(&self) -> usize {
        let slots = self.slots.capacity() + self.best.as_ref().map_or(0, |(_, slots)| slots.capacity());
        self.frames.capacity() * size_of::<Frame>()
            + self.undo.capacity() * size_of::<(u32, usize)>()
            + slots * size_of::<usize>()
            + self.crowd.bytes()
    }

    /// The bytes a filter passes over on its way to POS are cheap, but not
    /// free.
    #[inline]
    pub(crate) fn pass_over(&mut self, pos: usize) {
        self.fuel -= 1 + (pos.abs_diff(self.at) / 64).cast_signed() as i64;
    }

    /// The match at POS, its groups left in `slots`. In lockstep, that of the
    /// first start from POS to LAST which has one.
    pub(crate) fn candidate(&mut self, subject: &Subject<'_>, pos: usize, last: usize) -> Result<Option<Found>, Stop> {
        let program = &subject.pattern.program;
        #[cfg(test)]
        { self.tried += 1; }
        self.pass_over(pos);
        self.at = pos;
        if (!self.filters_off() && pos < subject.stop && !program.first[0].has(subject.text[pos])) || self.busy() && self.is_past(program, pos) {
            // Many in a row must still hear `C-g`.
            self.breathe(subject)?;
            return Ok(None);
        }
        self.reset();
        let reader = subject.reader();
        let exact = reader.translate.is_none() && (program.ascii || subject.pattern.multibyte() == reader.multibyte);
        #[cfg(test)]
        if let Some(work) = self.allowance && work < u64::MAX && !program.alone {
            self.settle(work.cast_signed());
            if work == 0 && !self.busy() { self.start_busy(program); }
            if work == 0 { self.pace = Pace::Broke; }
        }
        let attempts = self.pace != Pace::Broke || program.alone || self.affords();
        let mut machine = Machine { matcher: self, program, subject: *subject, reader, exact };
        let end = if attempts { machine.run::<false>(0, pos) } else { End::Spent };
        let found = match end {
            End::Found(end) => Found { start: pos, end },
            End::Failed => {
                if self.busy() { self.fails = self.passes; }
                return Ok(None);
            }
            End::Stopped(stop) => return Err(stop),
            End::Full if program.alone => return Err(Stop::GaveUp(STACK_FULL)),
            End::Spent | End::Full => match machine.together(pos, last)? {
                Some(found) => found,
                None => return Ok(None),
            },
        };
        // Slots no instruction names: the whole match is the first group.
        self.slots[..2].copy_from_slice(&[found.start, found.end]);
        Ok(Some(found))
    }

    /// Forget the candidate before this one.
    #[inline]
    fn reset(&mut self) {
        self.frames.clear();
        self.undo.clear();
        self.best = None;
        if self.dirty {
            gap::step(self.slots.len() / 8);
            self.slots.fill(UNSET);
            self.fuel -= slot_work(self.slots.len());
            self.dirty = false;
        }
    }

    /// Where the match just found lies, then each group of it.
    pub(crate) fn groups(&self) -> impl Iterator<Item = Option<(usize, usize)>> + '_ {
        self.slots[..2 * (self.groups + 1)].chunks_exact(2)
            .map(|group| (group[0] != UNSET && group[1] != UNSET).then_some((group[0], group[1])))
    }
}

/// The work a search of PROGRAM may do that only attempts can make, and what
/// to say after it.
fn limit(program: &Program) -> (u64, &'static str) {
    if program.backrefs { return (BACKREF_WORK, BACKREF_SPENT); }
    (LARGE_WORK, if program.counted { COUNTS_SPENT } else { SIZE_SPENT })
}

struct Machine<'a> {
    matcher: &'a mut Matcher,
    program: &'a Program,
    subject: Subject<'a>,
    reader: Reader<'a>,
    /// Literals compare as bytes.
    exact: bool,
}

/// `Break` ends the run.
type Flow<T> = Result<T, End>;

impl From<Stop> for End {
    fn from(stop: Stop) -> Self {
        Self::Stopped(stop)
    }
}

impl Machine<'_> {
    // SMELL(long-function): one arm per instruction, each a line or two or a
    // call, and splitting them costs the loop its registers.
    #[expect(clippy::too_many_lines, reason = "one arm per instruction, each a line or two or a call")]
    fn run<const STEP: bool>(&mut self, mut pc: usize, mut d: usize) -> End {
        let program = self.program;
        let text = self.subject.text;
        let stop = self.subject.stop;
        macro_rules! flow {
            ($e:expr) => { match $e { Ok(value) => value, Err(end) => return end } };
        }
        loop {
            gap::step(1);
            self.matcher.fuel -= 1;
            // Here every path passes, so none escapes it.
            if self.matcher.fuel < 0 { flow!(self.refuel(d)); }
            let mut go = !STEP || self.arrive(pc, 0, d);
            if go {
                match program.insts[pc] {
                    Inst::Lit { at, len } => {
                        if STEP {
                            flow!(self.step_literal(pc, 0, d));
                            go = false;
                        } else {
                            let literal = &program.pool[at as usize..(at + len) as usize];
                            (go, d) = self.literal(literal, d);
                            pc += 1;
                        }
                    }
                    Inst::One(class) => {
                        let len = if d < stop { program.classes[class as usize].step(&self.reader, text, d) } else { 0 };
                        if STEP {
                            if len != 0 { self.carry(pc + 1, 0, d + len); }
                            go = false;
                        } else {
                            go = len != 0;
                            d += len;
                            pc += 1;
                        }
                    }
                    Inst::Run { .. } => {
                        if STEP {
                            go = flow!(self.step_loop(pc, 0, d));
                            pc += 1;
                        } else if let Some(at) = flow!(self.run_loop(pc, d)) {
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
                                    flow!(if STEP { self.push_step(second, BRANCH) } else { self.push(second, d, BRANCH) });
                                    pc = first;
                                }
                                (true, false) => pc = first,
                                (false, true) => pc = second,
                                (false, false) => go = false,
                            }
                        } else {
                            flow!(if STEP { self.push_step(second, BRANCH) } else { self.push(second, d, BRANCH) });
                            pc = first;
                        }
                    }
                    Inst::Jump(to) => pc = to as usize,
                    Inst::Save(slot) | Inst::Open(slot) => {
                        flow!(self.set::<STEP>(slot, d));
                        pc += 1;
                    }
                    Inst::Check { slot, exit } => {
                        pc = if self.matcher.slots[slot as usize] == d {
                            exit as usize
                        } else {
                            pc + 1
                        };
                    }
                    Inst::Zero(slot) => {
                        flow!(self.set::<STEP>(slot, 0));
                        pc += 1;
                    }
                    Inst::Need { slot, min, body } => {
                        pc = if self.matcher.slots[slot as usize] < min as usize { body as usize } else { pc + 1 };
                    }
                    Inst::Full { slot, max, exit } => {
                        pc = if self.matcher.slots[slot as usize] >= usize::from(max) { exit as usize } else { pc + 1 };
                    }
                    Inst::Inc { slot, limit } => {
                        let count = self.matcher.slots[slot as usize];
                        if count < limit as usize { flow!(self.set::<STEP>(slot, count + 1)); }
                        pc += 1;
                    }
                    Inst::Assert(mark) => {
                        go = self.subject.has(mark, d);
                        pc += 1;
                    }
                    Inst::Backref(group) => {
                        (go, d) = flow!(self.backref(usize::from(group), d));
                        pc += 1;
                    }
                    Inst::Match => {
                        if self.subject.more && d >= stop { return self.wants_more(); }
                        if !program.posix || d >= stop { return End::Found(d); }
                        if self.matcher.best.as_ref().is_none_or(|&(end, _)| d > end) {
                            gap::step(program.slots / 8);
                            self.matcher.fuel -= slot_work(program.slots);
                            self.matcher.best = Some((d, self.matcher.slots.clone()));
                        }
                        go = false;
                    }
                    Inst::Fail => go = false,
                }
            }
            if !go {
                if self.subject.more && d >= stop { return self.wants_more(); }
                (pc, d) = flow!(self.retry::<STEP>());
            }
        }
    }

    /// The answer depends on what follows the window.
    fn wants_more(&self) -> End {
        End::Stopped(Stop::More(self.matcher.at))
    }

    /// Account for a quantum of work, off the fast path.
    #[cold]
    #[inline(never)]
    fn refuel(&mut self, d: usize) -> Flow<()> {
        self.matcher.check(&self.subject, d)
    }

    /// The matches to try next, or the end of the candidate.
    #[inline]
    fn retry<const STEP: bool>(&mut self) -> Flow<(usize, usize)> {
        loop {
            let Some(&frame) = self.matcher.frames.last() else {
                let Some((end, slots)) = self.matcher.best.take() else { return Err(End::Failed) };
                self.matcher.slots = slots;
                self.matcher.crowd.held = lockstep::CHANGED;
                return Err(End::Found(end));
            };
            let saved = self.matcher.undo.len() - frame.undo as usize;
            if saved > STRETCH / 8 { self.roll_back(frame.undo as usize)?; } else { self.matcher.spend(saved); }
            while self.matcher.undo.len() > frame.undo as usize {
                let (slot, value) = self.matcher.undo.pop().expect("longer than the mark");
                self.matcher.slots[slot as usize] = value;
            }
            gap::step(1);
            if frame.lo == BRANCH {
                self.matcher.frames.pop();
                return Ok((frame.pc as usize, if STEP { self.matcher.crowd.back_to(frame.d) } else { frame.d }));
            }
            if STEP {
                self.matcher.frames.pop();
                let d = self.matcher.crowd.back_to(frame.d);
                self.pass_another(frame.pc as usize, frame.lo, d)?;
            } else if let Some(d) = self.next_exit(frame)? {
                return Ok((frame.pc as usize + 1, d));
            }
            // No instruction runs between this choice and the next: pay for it
            // and for the character it looked at.
            self.matcher.fuel -= 2;
            self.matcher.breathe(&self.subject)?;
        }
    }

    /// Restore slots down to MARK, looking for `C-g` as it goes.
    #[cold]
    fn roll_back(&mut self, mark: usize) -> Flow<()> {
        while self.matcher.undo.len() > mark {
            let from = self.matcher.undo.len().saturating_sub(STRETCH).max(mark);
            self.matcher.spend(self.matcher.undo.len() - from);
            for (slot, value) in self.matcher.undo.drain(from..).rev() { self.matcher.slots[slot as usize] = value; }
            self.matcher.breathe(&self.subject)?;
        }
        Ok(())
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
    fn set<const STEP: bool>(&mut self, slot: u32, value: usize) -> Flow<()> {
        let matcher = &mut *self.matcher;
        matcher.dirty = true;
        if STEP && (slot as usize) < self.program.kept { matcher.crowd.held = lockstep::CHANGED; }
        let old = std::mem::replace(&mut matcher.slots[slot as usize], value);
        if !matcher.frames.is_empty() {
            if matcher.undo.len() == matcher.undo.capacity() { grow(&mut matcher.undo)?; }
            matcher.undo.push((slot, old));
        }
        Ok(())
    }

    #[inline]
    fn literal(&mut self, literal: &[u8], d: usize) -> (bool, usize) {
        let text = &self.subject.text[d..self.subject.stop.max(d)];
        if self.exact {
            if let Some(window) = text.get(..literal.len()) {
                // Most differ early: only a long one that agrees is dear.
                if literal.len() > LONG_LITERAL && window[..LONG_LITERAL] == literal[..LONG_LITERAL] {
                    gap::step(literal.len() / 16);
                    self.matcher.fuel -= (literal.len() / LONG_LITERAL).cast_signed() as i64;
                }
                return if window == literal { (true, d + literal.len()) } else { (false, d) };
            }
            // Report the end of the text only if all before it matched.
            return (false, if self.subject.more && literal.starts_with(text) { d + text.len() } else { d });
        }
        let (same, end) = self.folded_literal(literal, d);
        self.matcher.fuel -= ((end - d) / 4).cast_signed() as i64;
        (same, end)
    }

    fn folded_literal(&self, literal: &[u8], mut d: usize) -> (bool, usize) {
        let mut at = 0;
        while at < literal.len() {
            gap::step(1);
            let Some((width, len)) = self.literal_char(literal, at, d) else { return (false, d) };
            (at, d) = (at + width, d + len);
        }
        (true, d)
    }

    /// The lengths of the character of LITERAL at AT and of that of the text
    /// at D, if they are the same.
    #[inline]
    fn literal_char(&self, literal: &[u8], at: usize, d: usize) -> Option<(usize, usize)> {
        let (text, stop, pattern) = (self.subject.text, self.subject.stop, self.subject.pattern);
        if d >= stop { return None; }
        let (byte, wanted) = (text[d], literal[at]);
        if byte < 0x80 && wanted < 0x80 {
            let folded = re_tr(self.reader.translate, u32::from(byte));
            if folded < 0x80 { return (folded == u32::from(wanted)).then_some((1, 1)); }
        }
        let (wanted, width) = if pattern.multibyte() {
            emacs_char::string_char(&literal[at..])
        } else {
            (regex_unibyte_to_char(wanted), 1)
        };
        let (code, len) = text_char(text, d, self.reader.multibyte)?;
        char_equal(&self.reader, code, wanted).then_some((width, len))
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
        let mut same = true;
        for (a, b) in captured.chunks(STRETCH).zip(window.chunks(STRETCH)) {
            gap::step(a.len() / 16);
            self.matcher.fuel -= (a.len() / 128).cast_signed() as i64;
            same = a == b;
            if !same { break; }
            self.matcher.breathe(&self.subject)?;
        }
        Ok((same || (self.reader.translate.is_some() && self.folds_to(captured, window)?), next))
    }

    /// Whether A and B are the same characters but for their case.
    fn folds_to(&mut self, a: &[u8], b: &[u8]) -> Flow<bool> {
        let (mut at, mut other, mut seen) = (0, 0, 0usize);
        loop {
            gap::step(1);
            let multibyte = self.reader.multibyte;
            let (Some((x, width)), Some((y, wide))) = (text_char(a, at, multibyte), text_char(b, other, multibyte)) else {
                return Ok(at == a.len() && other == b.len());
            };
            if x != y && re_tr(self.reader.translate, x) != re_tr(self.reader.translate, y) { return Ok(false); }
            (at, other, seen) = (at + width, other + wide, seen + 1);
            if seen.is_multiple_of(STRETCH) { self.subject.poll()?; }
            if seen.is_multiple_of(4) { self.matcher.fuel -= 1; }
        }
    }
}

#[cold]
#[inline(never)]
fn grow<T>(stack: &mut Vec<T>) -> Flow<()> {
    let len = stack.len();
    if len >= STACK_LIMIT { return Err(End::Full); }
    stack.reserve_exact(len.max(64).min(STACK_LIMIT - len));
    Ok(())
}
