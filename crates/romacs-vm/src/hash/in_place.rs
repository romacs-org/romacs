//! A user's hash and test functions run inside the native probe, when they
//! are native reads and nothing more, or call such functions. Each is
//! translated once, op for op and with the steps of what it calls in place of
//! the calls, into steps over a few registers, and stands until a function
//! cell is written anywhere (`world_version`). A step goes through `&Vm`: it
//! makes nothing, runs no Lisp and can stop anywhere, so where one cannot
//! answer the whole lookup starts over in the call's Lisp half (`user.rs`),
//! which signals the function's errors too.
use super::{HashTable, user::user_hash};
use crate::{Value, Vm, data, ir::{Function, Op}, prim, sealed};
use std::{ops::Range, result::Result};

/// The aliases followed from a function's name to the function.
const ALIASES: usize = 8;
/// The ops the functions called may add in all, one's again for each call of
/// it. What takes more is left to Lisp: a recursion, functions that each call
/// the next one twice, a chain of long ones.
const CALLED: usize = 128;

#[derive(Clone, Copy, romacs_snapshot::Snapshot)]
pub(super) enum Read {
    Car, Cdr, CarSafe, CdrSafe, Aref,
    Eq, Eql, Equal, EqualIncludingProperties, StringEqual, NumberEqual,
    Sxhash,
    Null, Consp, Listp, Stringp, Symbolp, Integerp, Numberp, Vectorp,
}

/// One op. A jump goes forward only, so every run ends.
#[derive(Clone, Copy, romacs_snapshot::Snapshot)]
pub(super) enum Step {
    /// A fixnum, nil or t, which no collection moves or frees.
    Const(usize, Value),
    Move(usize, usize),
    /// Destination, read and first argument, a second in the next register.
    Read(usize, Read, usize),
    Jump(usize),
    Unless(usize, usize),
    Return(usize),
}

/// The registers a function run in place gets, its arguments first. The
/// compiler shares few: an `if` of two comparisons takes 24, four `aref`
/// pairs 60. Every run clears them all, so each gets the fewest that do.
#[derive(Clone, Copy, Debug, PartialEq, Eq, romacs_snapshot::Snapshot)]
pub(super) enum Room { R16, R32, R64 }
impl Room {
    fn of(registers: usize) -> Option<Self> {
        match registers {
            0..=16 => Some(Self::R16),
            17..=32 => Some(Self::R32),
            33..=64 => Some(Self::R64),
            _ => None,
        }
    }
}

/// The steps of a function and of what it calls, if that FOLLOWS its calls,
/// the registers they use, and the ops its calls may still add.
struct Translation {
    follows: bool,
    budget: usize,
    steps: Vec<Step>,
    registers: usize,
}

/// The jumps whose op is not reached yet: the step each is, and that op's
/// number in its function, which a call before it puts at a later step.
#[derive(Default)]
struct Jumps(Vec<(usize, usize)>);
impl Jumps {
    fn add(&mut self, steps: &mut Vec<Step>, step: Step) {
        if let Step::Jump(op) | Step::Unless(_, op) = step { self.0.push((steps.len(), op)); }
        steps.push(step);
    }
    /// The next of STEPS is the first of the op numbered HERE.
    fn land(&mut self, steps: &mut [Step], here: usize) {
        let next = steps.len();
        self.0.retain(|&(jump, op)| {
            if op == here && let Step::Jump(target) | Step::Unless(_, target) = &mut steps[jump] { *target = next; }
            op != here
        });
    }
}

/// How a lookup runs one of the table's functions.
#[derive(Clone, Default, romacs_snapshot::Snapshot)]
pub(super) enum Way {
    InPlace(Room, Vec<Step>),
    #[default]
    Lisp,
    /// This function, the table's or one it calls, has no code yet. Its first
    /// call, from Lisp, compiles it.
    Uncompiled(usize),
}
#[derive(Clone, Default, romacs_snapshot::Snapshot)]
pub(super) struct Plan {
    /// The `world_version` it was made in; 0, which none is, before it is.
    world: u64,
    hash: Way,
    test: Way,
}
impl Plan {
    pub(super) fn is_current(&self, vm: &Vm) -> bool {
        let compiled = |way: &Way| matches!(way, Way::Uncompiled(function) if vm.has_code(*function));
        self.world == vm.world_version && !compiled(&self.hash) && !compiled(&self.test)
    }
}

#[cfg(test)]
impl Plan {
    /// Whether the hash function runs in place, and whether the test does.
    pub(super) fn in_place(&self) -> (bool, bool) {
        (matches!(self.hash, Way::InPlace(..)), matches!(self.test, Way::InPlace(..)))
    }
}

/// The read that a call of the subr SUBR with ARGC arguments is, if it is one.
fn read_of(subr: Value, argc: usize) -> Option<Read> {
    let (arity, read) = match prim::name(subr)? {
        "car" => (1, Read::Car),
        "cdr" => (1, Read::Cdr),
        "car-safe" => (1, Read::CarSafe),
        "cdr-safe" => (1, Read::CdrSafe),
        "aref" => (2, Read::Aref),
        "eq" => (2, Read::Eq),
        "eql" => (2, Read::Eql),
        "equal" => (2, Read::Equal),
        "equal-including-properties" => (2, Read::EqualIncludingProperties),
        "string-equal" => (2, Read::StringEqual),
        "=" => (2, Read::NumberEqual),
        "sxhash" | "sxhash-equal" | "sxhash-equal-including-properties" => (1, Read::Sxhash),
        "null" | "not" => (1, Read::Null),
        "consp" => (1, Read::Consp),
        "listp" => (1, Read::Listp),
        "stringp" => (1, Read::Stringp),
        "symbolp" => (1, Read::Symbolp),
        "integerp" => (1, Read::Integerp),
        "numberp" => (1, Read::Numberp),
        "vectorp" => (1, Read::Vectorp),
        _ => return None,
    };
    (arity == argc).then_some(read)
}

impl Vm {
    /// FUNCTION past its aliases; None where a macro is among them.
    fn unaliased(&self, mut function: Value) -> Option<Value> {
        for _ in 0..ALIASES {
            let Some(slot) = function.index_if(7).and_then(|i| i.checked_sub(1)) else { return Some(function) };
            if self.is_macro(slot) { return None; }
            function = self.slots.get(slot)?.function;
        }
        None
    }
    fn has_code(&self, function: usize) -> bool {
        !self.needs_compile(function) && self.functions[self.current_code(function)].pending.is_none()
    }
    /// How to run FUNCTION on ARGC arguments, one that calls functions of the
    /// user's in Lisp unless this FOLLOWS the calls.
    pub(super) fn way(&self, function: Value, argc: usize, follows: bool) -> Way {
        let Some(function) = self.unaliased(function) else { return Way::Lisp };
        if let Some(read) = read_of(function, argc) {
            return Way::InPlace(Room::R16, vec![Step::Read(0, read, 0), Step::Return(0)]);
        }
        let mut made = Translation { follows, budget: CALLED, steps: vec![], registers: 0 };
        match self.code_of(function, argc).and_then(|f| self.translate(&mut made, f, 0, None)) {
            Ok(()) => Room::of(made.registers).map_or(Way::Lisp, |room| Way::InPlace(room, made.steps)),
            Err(way) => way,
        }
    }
    /// The code of FUNCTION, a closure over nothing that takes just ARGC
    /// arguments, or the way of what calls it.
    fn code_of(&self, function: Value, argc: usize) -> Result<&Function, Way> {
        let closure = function.index_if(4).and_then(|i| self.closures.get(i)).ok_or(Way::Lisp)?;
        if !self.has_code(closure.function) { return Err(Way::Uncompiled(closure.function)); }
        let f = &self.functions[self.current_code(closure.function)];
        if f.captures != 0 || f.rest || f.required != argc || f.arity != argc { return Err(Way::Lisp); }
        Ok(f)
    }
    /// Add F's steps to MADE, its registers from BASE up. Its value goes to
    /// the register TO and the run on after the last step, or ends the run.
    fn translate(&self, made: &mut Translation, f: &Function, base: usize, to: Option<usize>) -> Result<(), Way> {
        let above = base + f.regs;
        if Room::of(above).is_none() { return Err(Way::Lisp); }
        made.registers = made.registers.max(above);
        made.steps.reserve(f.code.len());
        let mut jumps = Jumps::default();
        for (at, &op) in f.code.iter().enumerate() {
            jumps.land(&mut made.steps, at);
            match (op, to) {
                (Op::Direct(result, slot, start, argc), _) => {
                    self.translate_call(made, slot, base + start..base + start + argc, base + result, above)?;
                }
                // The compiler returns once, at the end.
                (Op::Return(from), Some(to)) if at + 1 == f.code.len() => made.steps.push(Step::Move(to, base + from)),
                (Op::Return(_), Some(_)) => return Err(Way::Lisp),
                _ => jumps.add(&mut made.steps, self.step(at, op, base).ok_or(Way::Lisp)?),
            }
        }
        Ok(())
    }
    /// Add a call of the symbol SLOT's function on the registers ARGUMENTS,
    /// its value to the register TO: a read, or the function's own steps on
    /// the registers from ABOVE up, which the caller does not use.
    fn translate_call(&self, made: &mut Translation, slot: usize, arguments: Range<usize>, to: usize, above: usize) -> Result<(), Way> {
        let function = self.unaliased(Value::reference(slot + 1, 7)).ok_or(Way::Lisp)?;
        if let Some(read) = read_of(function, arguments.len()) {
            made.steps.push(Step::Read(to, read, arguments.start));
            return Ok(());
        }
        if !made.follows { return Err(Way::Lisp); }
        let f = self.code_of(function, arguments.len())?;
        made.budget = made.budget.checked_sub(f.code.len()).ok_or(Way::Lisp)?;
        made.steps.extend(arguments.enumerate().map(|(n, from)| Step::Move(above + n, from)));
        self.translate(made, f, above, Some(to))
    }
    /// The step of OP, the function's op number AT, with its registers from
    /// BASE up and a jump's target still an op number, or None for Lisp's.
    fn step(&self, at: usize, op: Op, base: usize) -> Option<Step> {
        Some(match op {
            Op::Const(to, value) if value.tag_is(1) || value == Value::NIL || value == Value::TRUE => Step::Const(base + to, value),
            Op::Move(to, from) => Step::Move(base + to, base + from),
            Op::Sealed(to, slot, start, argc) => {
                Step::Read(base + to, read_of(sealed::target(&self.symbol_names[slot], argc)?, argc)?, base + start)
            }
            Op::Jump(target) if target > at => Step::Jump(target),
            Op::Unless(from, target) if target > at => Step::Unless(base + from, target),
            Op::Return(from) => Step::Return(base + from),
            _ => return None,
        })
    }
    /// READ of X and Y, or None where the primitive would signal or do more.
    #[inline]
    fn read_in_place(&self, read: Read, x: Value, y: Value) -> Option<Value> {
        let half = |first: bool, safe: bool| match self.cons_pair_if(x) {
            Some((car, cdr)) => Some(if first { car } else { cdr }),
            None => (safe || x == Value::NIL).then_some(Value::NIL),
        };
        Some(Value::from_bool(match read {
            Read::Car => return half(true, false),
            Read::Cdr => return half(false, false),
            Read::CarSafe => return half(true, true),
            Read::CdrSafe => return half(false, true),
            Read::Aref => return match self.object_if(x)? {
                data::Object::Vector(items) | data::Object::Record(items) => items.get(y.index_value()?).copied(),
                _ => None,
            },
            Read::Sxhash => return self.public_sxhash::<false>(x).map(prim::Leaf::sxhash_fixnum),
            Read::Eq => self.lisp_eq(x, y),
            Read::Eql => self.eql(x, y),
            Read::Equal => self.equal(x, y).ok()?,
            Read::EqualIncludingProperties => self.equal_including_properties(x, y).ok()?,
            Read::StringEqual => {
                let (a, b) = (self.str_view(x)?, self.str_view(y)?);
                (a.chars, a.bytes) == (b.chars, b.bytes)
            }
            Read::NumberEqual => self.numeric_ref(x)?.compare(self.numeric_ref(y)?) == Some(std::cmp::Ordering::Equal),
            _ => self.is_a(read, x),
        }))
    }
    /// Whether X is of the type the predicate READ asks for.
    #[inline]
    fn is_a(&self, read: Read, x: Value) -> bool {
        match read {
            Read::Null => x == Value::NIL,
            Read::Consp => x.tag_is(3),
            Read::Listp => x.tag_is(3) || x == Value::NIL,
            Read::Stringp => self.str_view(x).is_some(),
            Read::Symbolp => super::symbol_identity_key(x) || self.positioned_symbolp(x),
            Read::Integerp => x.tag_is(1) || matches!(self.object_if(x), Some(data::Object::Bignum(_))),
            Read::Numberp => self.numeric_ref(x).is_some(),
            Read::Vectorp => matches!(self.object_if(x), Some(data::Object::Vector(_))),
            _ => unreachable!("`read_in_place' answers the other reads"),
        }
    }
    /// WAY's function on X and Y, or None for Lisp to call it.
    pub(super) fn run_in_place(&self, way: &Way, x: Value, y: Value) -> Option<Value> {
        let Way::InPlace(room, steps) = way else { return None };
        match room {
            Room::R16 => self.run_steps(steps, &mut [Value::NIL; 16], x, y),
            Room::R32 => self.run_steps(steps, &mut [Value::NIL; 32], x, y),
            Room::R64 => self.run_steps(steps, &mut [Value::NIL; 64], x, y),
        }
    }
    fn run_steps(&self, steps: &[Step], regs: &mut [Value], x: Value, y: Value) -> Option<Value> {
        (regs[0], regs[1]) = (x, y);
        let mut at = 0;
        loop {
            at += 1;
            match *steps.get(at - 1)? {
                Step::Const(to, value) => regs[to] = value,
                Step::Move(to, from) => regs[to] = regs[from],
                Step::Read(to, read, start) => {
                    let second = regs.get(start + 1).copied().unwrap_or(Value::NIL);
                    regs[to] = self.read_in_place(read, regs[start], second)?;
                }
                Step::Jump(target) => at = target,
                Step::Unless(from, target) => if regs[from] == Value::NIL { at = target },
                Step::Return(from) => return Some(regs[from]),
            }
        }
    }
    /// The slot of KEY in a user's TABLE, which is fresh, if it is there, and
    /// KEY's hash; or None for the Lisp half. A watched call is Lisp's, so
    /// that whoever watches sees the functions run. So is one by a macro's
    /// expander: what is compiled with the expansion is compiled again once a
    /// macro these functions used changes, which entering them records
    /// (`record_expander_entry`).
    pub(super) fn find_in_place(&mut self, table: Value, key: Value) -> Option<(Option<usize>, u64)> {
        if self.call_flags != 0 || self.tracking.is_some() || !self.mutator.expanding.is_empty() { return None; }
        if !self.user_plan(table)?.1.is_current(self) { self.replan(table); }
        let (t, plan) = self.user_plan(table)?;
        let hash = user_hash(self, self.run_in_place(&plan.hash, key, Value::NIL)?);
        let same = |stored| self.run_in_place(&plan.test, key, stored).map(|same| same != Value::NIL).ok_or(());
        Some((t.find(key, hash, same).ok()?, hash))
    }
    pub(super) fn user_plan(&self, table: Value) -> Option<(&HashTable, &Plan)> {
        let t = self.table(table).ok()?;
        Some((t, &t.user.as_ref()?.plan))
    }
    #[cold]
    #[inline(never)]
    fn replan(&mut self, table: Value) {
        let Ok(HashTable { user: Some(user), .. }) = self.table(table) else { return };
        let Some((hash, test)) = self.cons_pair_if(user.functions) else { return };
        let test = self.way(test, 2, true);
        // Lisp asks the hash function again. So while the test is Lisp's, a
        // dearer hash than a few reads is not worth its run here.
        let hash = self.way(hash, 1, matches!(test, Way::InPlace(..)));
        let plan = Plan { world: self.world_version, hash, test };
        if let Some(user) = &mut self.table_mut(table.payload() - 1).0.user { user.plan = plan; }
    }
}
