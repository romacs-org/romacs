//! A user's hash and test functions run inside the native probe, when they
//! are native reads and nothing more. Each is translated once, op for op,
//! into steps over a few registers, and stands until a function cell is
//! written anywhere (`world_version`). A step goes through `&Vm`: it makes
//! nothing, runs no Lisp and can stop anywhere, so where one cannot answer
//! the whole lookup starts over in the call's Lisp half (`user.rs`), which
//! signals the function's errors too.
use super::{HashTable, user::user_hash};
use crate::{Value, Vm, data, ir::Op, prim, sealed};

/// The aliases followed from a function's name to the function.
const ALIASES: usize = 8;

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

/// How a lookup runs one of the table's functions.
#[derive(Clone, Default, romacs_snapshot::Snapshot)]
pub(super) enum Way {
    InPlace(Room, Vec<Step>),
    #[default]
    Lisp,
    /// This function has no code yet. Its first call, from Lisp, compiles it.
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
    fn is_current(&self, vm: &Vm) -> bool {
        let compiled = |way: &Way| matches!(way, Way::Uncompiled(function) if vm.has_code(*function));
        self.world == vm.world_version && !compiled(&self.hash) && !compiled(&self.test)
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
    pub(super) fn way(&self, function: Value, argc: usize) -> Way {
        let Some(function) = self.unaliased(function) else { return Way::Lisp };
        if let Some(read) = read_of(function, argc) {
            return Way::InPlace(Room::R16, vec![Step::Read(0, read, 0), Step::Return(0)]);
        }
        let Some(closure) = function.index_if(4).and_then(|i| self.closures.get(i)) else { return Way::Lisp };
        if !self.has_code(closure.function) { return Way::Uncompiled(closure.function); }
        let f = &self.functions[self.current_code(closure.function)];
        if f.captures != 0 || f.rest || f.required != argc || f.arity != argc { return Way::Lisp; }
        let Some(room) = Room::of(f.regs) else { return Way::Lisp };
        let steps: Option<Vec<_>> = f.code.iter().enumerate().map(|(at, &op)| self.step(at, op)).collect();
        steps.map_or(Way::Lisp, |steps| Way::InPlace(room, steps))
    }
    /// The step of OP, the function's op number AT, or None for Lisp's.
    fn step(&self, at: usize, op: Op) -> Option<Step> {
        Some(match op {
            Op::Const(to, value) if value.tag_is(1) || value == Value::NIL || value == Value::TRUE => Step::Const(to, value),
            Op::Move(to, from) => Step::Move(to, from),
            Op::Direct(to, slot, start, argc) => Step::Read(to, read_of(self.unaliased(Value::reference(slot + 1, 7))?, argc)?, start),
            Op::Sealed(to, slot, start, argc) => Step::Read(to, read_of(sealed::target(&self.symbol_names[slot], argc)?, argc)?, start),
            Op::Jump(target) if target > at => Step::Jump(target),
            Op::Unless(from, target) if target > at => Step::Unless(from, target),
            Op::Return(from) => Step::Return(from),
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
    fn run_in_place(&self, way: &Way, x: Value, y: Value) -> Option<Value> {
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
    /// that whoever watches sees the functions run.
    pub(super) fn find_in_place(&mut self, table: Value, key: Value) -> Option<(Option<usize>, u64)> {
        if self.call_flags != 0 || self.tracking.is_some() { return None; }
        if !self.user_plan(table)?.1.is_current(self) { self.replan(table); }
        let (t, plan) = self.user_plan(table)?;
        let hash = user_hash(self, self.run_in_place(&plan.hash, key, Value::NIL)?);
        let same = |stored| self.run_in_place(&plan.test, key, stored).map(|same| same != Value::NIL).ok_or(());
        Some((t.find(key, hash, same).ok()?, hash))
    }
    fn user_plan(&self, table: Value) -> Option<(&HashTable, &Plan)> {
        let t = self.table(table).ok()?;
        Some((t, &t.user.as_ref()?.plan))
    }
    #[cold]
    #[inline(never)]
    fn replan(&mut self, table: Value) {
        let Ok(HashTable { user: Some(user), .. }) = self.table(table) else { return };
        let Some((hash, test)) = self.cons_pair_if(user.functions) else { return };
        let plan = Plan { world: self.world_version, hash: self.way(hash, 1), test: self.way(test, 2) };
        if let Some(user) = &mut self.table_mut(table.payload() - 1).0.user { user.plan = plan; }
    }
}
