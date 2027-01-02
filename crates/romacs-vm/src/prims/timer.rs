//! GNU `keyboard.c`'s timers over `timer.el`'s lists: idleness
//! (`timer_start_idle`, `timer_stop_idle`), the choice of the next timer
//! (`timer_check_2`) and the pass that runs every ripe one (`timer_check`).
//!
//! `timer-list` and `timer-idle-list` stay the truth: vectors `timer.el`
//! makes and Lisp writes, watched by the live indexes. A
//! pass with nothing ripe reads them and answers, with no Lisp and no
//! allocation but its answer; a ripe timer runs through
//! `lisp/vm/subprocess.el`'s `romacs--timer-run`, so `timer-event-handler`
//! is called in Lisp, where advice and the debugger see it.
use super::{checked_fixnum, Fault, Leaf, Next, Step, Value};

use crate::known::Known;

defsubr! { name = "current-idle-time", gnu = "keyboard.c:4949", effect = Reads,
fn current_idle_time(cx) {
    // timer_idleness_start_time is valid only while the command loop waits
    // idle for a key (`romacs--timer-start-idle'); a running command sees nil.
    match cx.idle_since() {
        Some(since) => cx.lisp_time(since.elapsed().as_nanos().cast_signed()),
        None => Ok(Value::NIL),
    }
}}

/// When TIMER, a `timer.el` vector, fires, in picoseconds since the epoch,
/// exactly (`list_index::timers::timer_picos`). Read in place.
fn timer_picos(cx: &Leaf<'_>, timer: Value) -> Option<i128> {
    crate::list_index::timers::timer_picos(cx.vector_slots(timer)?)
}

/// The nanosecond deadline of an untriggered timer.
fn decode_timer(cx: &Leaf<'_>, timer: Value) -> Option<i64> {
    crate::list_index::timers::deadline(cx.vector_slots(timer)?)
}

/// `timer--activate`'s walk of TIMERS, a sorted timer list, for a list
/// with no index: the last cell whose timer fires before TIMER, nil when
/// TIMER goes first; None at a timer whose time it cannot read, for
/// `timer--time-less-p` to compare.
fn walk_before(cx: &Leaf<'_>, timer: Value, timers: Value) -> Result<Option<Value>, Fault> {
    let Some(time) = timer_picos(cx, timer) else { return Ok(None) };
    let (mut last, mut tail, mut tortoise, mut steps) = (Value::NIL, timers, timers, 0);
    while let Some((head, _)) = cx.pair(tail) {
        match timer_picos(cx, head) {
            None => return Ok(None),
            Some(fires) if fires >= time => break,
            Some(_) => {}
        }
        last = tail;
        (tail, tortoise, steps) = super::fns_equal::for_each_tail_step(cx, tail, tortoise, steps)?;
    }
    Ok(Some(last))
}

/// The cdr of CELL, a cons or nil.
fn rest_of(cx: &Leaf<'_>, cell: Value) -> Value {
    cx.pair(cell).map_or(Value::NIL, |(_, rest)| rest)
}

defsubr! { name = "romacs--timer-insert", gnu = "timer.el:183", effect = MutatesArgs,
fn timer_insert(cx, timer: Value, timers: Value, cell: Value, idle: Value) {
    // `timer--activate''s insertion of TIMER into TIMERS, `timer-idle-list'
    // when IDLE else `timer-list': before the first timer not earlier, in
    // CELL when non-nil. The list's new head; nil, TIMERS untouched, when
    // a timer's time is not one it reads.
    let idle = idle != Value::NIL;
    let indexed = cx.vm_mut().timer_place(idle, timers, timer);
    let found = match indexed { Some(previous) => Some(previous), None => walk_before(cx, timer, timers)? };
    let Some(previous) = found else { return Ok(Value::NIL) };
    let next = if previous == Value::NIL { timers } else { rest_of(cx, previous) };
    let cell = if cell == Value::NIL {
        cx.cons(timer, next)
    } else {
        cx.setcar(cell, timer)?;
        cx.setcdr(cell, next)?;
        cell
    };
    let head = if previous == Value::NIL { cell } else { cx.setcdr(previous, cell)?; timers };
    if indexed.is_some() { cx.vm_mut().timer_inserted(idle, timer, [cell, previous, next, head]); }
    Ok(head)
}}

defsubr! { name = "romacs--timer-aset", gnu = "timer.el:213", effect = MutatesArgs,
fn timer_aset(cx, timer: Value, slot: Value, value: Value) {
    // (aset TIMER SLOT VALUE), a timer's flag or field set as timer.el's
    // `setf' of it sets it.
    timer_set(cx, timer, slot, value)?;
    Ok(value)
}}

/// Set TIMER's SLOT to VALUE: a slot no index orders by, its triggered flag
/// or idle delay say, leaves a current one current.
fn timer_set(cx: &mut Leaf<'_>, timer: Value, slot: Value, value: Value) -> Result<(), Fault> {
    let current = cx.vm_mut().timer_indexes_current();
    cx.vector_set(timer, slot, value)?;
    if !matches!(slot.integer_value(), Some(1 | 2 | 3 | 8)) { cx.vm_mut().timer_flags_kept(current, (slot.integer_value() == Some(0)).then_some(timer)); }
    Ok(())
}

defsubr! { name = "romacs--timer-cell", gnu = "timer.el:179", effect = Reads,
fn timer_cell(cx, timer: Value, timers: Value, idle: Value) -> Next {
    // (memq TIMER TIMERS), TIMERS being `timer-idle-list' when IDLE else
    // `timer-list'.
    match cx.vm_mut().timer_cell(idle != Value::NIL, timers, timer) {
        Some((cell, _)) => Ok(Step::Done(cell)),
        None => super::command_twins::handed_to(cx, "memq", &[timer, timers]),
    }
}}

defsubr! { name = "romacs--timer-delete", gnu = "timer.el:233", effect = MutatesArgs,
fn timer_delete(cx, timer: Value, timers: Value, idle: Value) -> Next {
    // (delq TIMER TIMERS), TIMERS being `timer-idle-list' when IDLE else
    // `timer-list': the list's new head.
    let idle = idle != Value::NIL;
    let Some((cell, previous)) = cx.vm_mut().timer_cell(idle, timers, timer) else {
        return super::command_twins::handed_to(cx, "delq", &[timer, timers]);
    };
    if cell == Value::NIL { return Ok(Step::Done(timers)); }
    let next = rest_of(cx, cell);
    let head = if previous == Value::NIL { next } else { cx.setcdr(previous, next)?; timers };
    cx.vm_mut().timer_removed(idle, timer, [cell, next, head]);
    Ok(Step::Done(head))
}}

/// Timer distances saturate by magnitude, even before the epoch.
fn timer_nanos(nanos: i128) -> i64 {
    let magnitude = i64::try_from(nanos.unsigned_abs()).unwrap_or(i64::MAX);
    if nanos < 0 { -magnitude } else { magnitude }
}

fn now_nanos() -> i64 {
    timer_nanos(super::time_value::now_nanos())
}

/// NANOS as float seconds, as Lisp times are.
fn float_seconds(cx: &mut Leaf<'_>, nanos: i64) -> Value {
    cx.float(nanos as f64 / 1e9)
}

/// The first valid timer of TIMERS, a live list, and when it fires: GNU's
/// head-first walk. `timer.el` keeps the lists ordered, so it is the one
/// that fires first, found without reading the rest.
fn first_valid(cx: &mut Leaf<'_>, timers: Value, idle: bool) -> Option<(Value, i64)> {
    if let Some(first) = cx.vm_mut().indexed_first(idle, timers) {
        return Some((first, decode_timer(cx, first)?));
    }
    members(cx, timers).find_map(|timer| Some((timer, decode_timer(cx, timer)?)))
}

/// The valid timer of TIMERS that fires first (the first of equals), and
/// when. The copy a pass walks keeps a repeating timer that just ran at
/// its old place with its new time, where GNU's head-only walk lets it
/// hide the ripe timers behind it until the next wait round.
fn earliest(cx: &Leaf<'_>, timers: impl Iterator<Item = Value>) -> Option<(Value, i64)> {
    let mut first: Option<(Value, i64)> = None;
    for timer in timers {
        if let Some(time) = decode_timer(cx, timer)
            && first.is_none_or(|(_, earliest)| time < earliest)
        {
            first = Some((timer, time));
        }
    }
    first
}

/// The members of LIST, a timer list; what follows a dotted tail is none.
fn members<'a>(cx: &'a Leaf<'_>, mut list: Value) -> impl Iterator<Item = Value> + 'a {
    std::iter::from_fn(move || {
        let (head, rest) = cx.pair(list)?;
        list = rest;
        Some(head)
    })
}

/// What `timer_check_2` chooses.
#[derive(Clone, Copy)]
enum Due {
    /// This timer is ripe: run it.
    Ripe(Value),
    /// The next valid timer is ripe in this many nanoseconds.
    In(i64),
    /// No timer is valid.
    Never,
}

/// A list's next timer, when it fires and what its clock reads, both in
/// nanoseconds.
#[derive(Clone, Copy)]
struct Head {
    timer: Value,
    time: i64,
    clock: i64,
}

impl Head {
    fn ripe(self) -> bool {
        self.time <= self.clock
    }

    /// How far TIME is from CLOCK, either way.
    fn distance(self) -> i64 {
        self.clock.saturating_sub(self.time).saturating_abs()
    }

    fn due(self) -> Due {
        if self.ripe() { Due::Ripe(self.timer) } else { Due::In(self.distance()) }
    }
}

/// `timer_check_2`'s choice between each list's next timer: the ripe one; of
/// two ripe, the one ripe longest; of two waiting, the one due first. The
/// idle one wins a tie.
fn choose(ordinary: Option<Head>, idle: Option<Head>) -> Due {
    let (ordinary, idle) = match (ordinary, idle) {
        (None, None) => return Due::Never,
        (Some(head), None) | (None, Some(head)) => return head.due(),
        (Some(ordinary), Some(idle)) => (ordinary, idle),
    };
    let ordinary_first = match (ordinary.ripe(), idle.ripe()) {
        (true, true) => idle.distance() < ordinary.distance(),
        (false, false) => ordinary.distance() < idle.distance(),
        (ripe, _) => ripe,
    };
    if ordinary_first { ordinary.due() } else { idle.due() }
}

/// The choice now between ORDINARY and IDLE, each list's next timer and when
/// it fires, each clock read only for a list with one. An idle timer's time
/// counts from the start of idleness, zero when Emacs is not idle.
fn choose_now(cx: &Leaf<'_>, ordinary: Option<(Value, i64)>, idle: Option<(Value, i64)>) -> Due {
    let ordinary = ordinary.map(|(timer, time)| Head { timer, time, clock: now_nanos() });
    let idle = idle.map(|(timer, time)| {
        let clock = cx.idle_since().map_or(0, |since| timer_nanos(since.elapsed().as_nanos().cast_signed()));
        Head { timer, time, clock }
    });
    choose(ordinary, idle)
}

/// Whether the idle timers are for the running turn's wait to run. One the
/// host can park leaves them to the host, which runs each in the user's
/// window, not the waiting command's.
pub(crate) fn wait_runs_idle(cx: &mut Leaf<'_>) -> bool {
    let vm = cx.vm_mut();
    !(vm.host_parks() && vm.may_park() && vm.turn_blocks_at().is_none())
}

/// The lists a pass reads now: the ordinary timers, and with IDLE the idle
/// timers while Emacs is idle (nil otherwise). A void list is empty: a VM
/// without `timer.el` has no timers.
fn live_lists(cx: &mut Leaf<'_>, idle: bool) -> Result<(Value, Value), Fault> {
    let timers = cx.known_value(Known::TimerList)?.unwrap_or(Value::NIL);
    let idle_timers = if idle && cx.idle_since().is_some() { cx.known_value(Known::TimerIdleList)?.unwrap_or(Value::NIL) } else { Value::NIL };
    Ok((timers, idle_timers))
}

/// What the live lists hold next: GNU's choice over their heads.
fn choose_live(cx: &mut Leaf<'_>, timers: Value, idle_timers: Value) -> Due {
    let first = first_valid(cx, timers, false);
    let idle = first_valid(cx, idle_timers, true);
    choose_now(cx, first, idle)
}

/// The nanoseconds until the next valid timer in the live lists is ripe,
/// 0 when one is, or None: the deadline a wait blocks until
/// (`Vm::next_timer_deadline`). IDLE counts the idle timers too.
pub(crate) fn next_deadline(cx: &mut Leaf<'_>, idle: bool) -> Result<Option<i64>, Fault> {
    let (timers, idle_timers) = live_lists(cx, idle)?;
    Ok(match choose_live(cx, timers, idle_timers) {
        Due::Ripe(_) => Some(0),
        Due::In(nanos) => Some(nanos),
        Due::Never => None,
    })
}

/// DUE as the Lisp waits take it: 0 when ripe, else seconds, or nil.
fn delay(cx: &mut Leaf<'_>, due: Due) -> Result<Value, Fault> {
    Ok(match due {
        Due::Ripe(_) => checked_fixnum(0)?,
        Due::In(nanos) => float_seconds(cx, nanos),
        Due::Never => Value::NIL,
    })
}

defsubr! { name = "romacs--timer-first", gnu = "keyboard.c:4763", effect = Reads,
fn timer_first(cx, timers: Value, idle: Value) -> Value {
    // The timer whose deadline a live wait uses from this queue.
    first_valid(cx, timers, idle != Value::NIL).map_or(Value::NIL, |(timer, _)| timer)
}}

defsubr! { name = "romacs--timer-time", gnu = "keyboard.c:4735", effect = Reads,
fn timer_time(cx, timer: Value) -> Value {
    // decode_timer, as seconds: when TIMER fires, or nil.
    match decode_timer(cx, timer) {
        Some(nanos) => float_seconds(cx, nanos),
        None => Value::NIL,
    }
}}

defsubr! { name = "romacs--timer-delay", gnu = "keyboard.c:4851", effect = Reads,
fn timer_delay(cx) {
    // What `romacs--timer-check' would answer now, without running a
    // timer: 0 when one is ripe, the seconds until the next, or nil.
    let idle = wait_runs_idle(cx);
    let (timers, idle_timers) = live_lists(cx, idle)?;
    let due = choose_live(cx, timers, idle_timers);
    delay(cx, due)
}}

// A continuation roots two private order trees. The fallback for
// non-indexable lists holds their members in original order instead.
const START: usize = 0;
const COMPACTIONS: usize = 1;
const QUEUES: usize = 2;
const STORES: usize = 4;

defsubr! { name = "romacs--timer-check", gnu = "keyboard.c:4851", effect = Global,
fn timer_check(cx; optional idle: Value) -> Next {
    // keyboard.c timer_check: run every ripe timer, idle ones only while
    // Emacs is idle and the host does not run them (`wait_runs_idle'), or
    // with IDLE, from a read that holds the host's loop; answer the seconds until the next, or nil. Once the
    // pass has run `romacs-timer-pass-budget' and input is pending, it
    // stops and answers 0: the ripe timers left run on the next pass.
    let idle = idle != Value::NIL || wait_runs_idle(cx);
    pass(cx, idle)
}}

defsubr! { name = "romacs--timer-run-ripe", gnu = "keyboard.c:4851", effect = Global,
fn timer_run_ripe(cx) -> Next {
    // One ripe timer of the live lists, run as a host turn of its own
    // (`Vm::run_timer_turn`): t once it has run, nil when none is ripe.
    let (timers, idle_timers) = live_lists(cx, true)?;
    let Due::Ripe(timer) = choose_live(cx, timers, idle_timers) else { return Ok(Step::Done(Value::NIL)) };
    let f = cx.known_symbol(Known::RomacsTimerRun);
    let args = cx.step_vec(&[timer]);
    Ok(Step::Call { f, args, then: super::RETURN_TRUE, saved: Vec::new() })
}}

fn monotonic_micros() -> i64 {
    // HOST(quit::clock, pure): a pass measures elapsed time across callbacks
    (crate::quit::clock() / 1_000).cast_signed()
}

fn past_budget(start: i64, now: i64, budget: i64) -> bool {
    now - start > budget
}

/// Run ripe timers in order, including idle timers with IDLE.
fn pass(cx: &mut Leaf<'_>, idle: bool) -> Next {
    let (timers, idle_timers) = live_lists(cx, idle)?;
    let first = match choose_live(cx, timers, idle_timers) {
        Due::Ripe(timer) => timer,
        due => return Ok(Step::Done(delay(cx, due)?)),
    };
    let start = checked_fixnum(monotonic_micros())?;
    let mut saved = cx.step_vec(&[start, Value::NIL]);
    if let Some(ordinary) = cx.vm_mut().timer_snapshot(false, timers)
        && let Some(idle) = cx.vm_mut().timer_snapshot(true, idle_timers)
    {
        saved.extend([ordinary, idle, Value::NIL, Value::NIL]);
        stamp(cx, &mut saved);
    } else {
        for list in [timers, idle_timers] {
            let entries = members(cx, list).collect();
            saved.push(cx.vector_from(entries));
        }
    }
    Ok(run(cx, first, saved))
}

/// Run TIMER through `romacs--timer-run`, what it claims its own and not
/// the turn's whose wait this is, then go on with the pass.
fn run(cx: &mut Leaf<'_>, timer: Value, saved: Vec<Value>) -> Step {
    let [f, run] = [Known::RomacsCallInClaimScope, Known::RomacsTimerRun].map(|name| cx.known_symbol(name));
    let args = cx.step_vec(&[run, timer]);
    Step::Call { f, args, then: ran, saved }
}

fn ran(cx: &mut Leaf<'_>, _: Value, saved: &[Value]) -> Next {
    if let Some(budget) = cx.known_value(Known::RomacsTimerPassBudget)?.filter(|&budget| budget != Value::NIL) {
        let budget_micros = micros(cx, budget)?;
        let start = saved[START].integer_value().unwrap_or(0);
        if past_budget(start, monotonic_micros(), budget_micros) && input_pending(cx)? {
            // Ripe timers are left for the next pass: 0.
            return Ok(Step::Done(checked_fixnum(0)?));
        }
    }
    let mut saved = cx.step_vec(saved);
    let [ordinary, idle] = [false, true].map(|idle| next_in_pass(cx, &mut saved, idle));
    match choose_now(cx, ordinary, idle) {
        Due::Ripe(timer) => {
            if saved[COMPACTIONS] != Value::NIL { stamp(cx, &mut saved); }
            Ok(run(cx, timer, saved))
        }
        due => Ok(Step::Done(delay(cx, due)?)),
    }
}

fn stamp(cx: &mut Leaf<'_>, saved: &mut [Value]) {
    let vm = cx.vm_mut();
    saved[COMPACTIONS] = Value::expect_fixnum(vm.pass_compactions());
    for idle in [false, true] {
        saved[STORES + usize::from(idle)] = Value::expect_fixnum(vm.pass_stores(idle));
    }
}

fn next_in_pass(cx: &mut Leaf<'_>, saved: &mut [Value], idle: bool) -> Option<(Value, i64)> {
    let slot = usize::from(idle);
    let queue = saved[QUEUES + slot];
    let Some(compactions) = saved[COMPACTIONS].integer_value() else {
        return earliest(cx, cx.vector_slots(queue)?.iter().copied());
    };
    let before = saved[STORES + slot].integer_value()?.cast_unsigned();
    let vm = cx.vm_mut();
    let root = vm.timer_refresh(queue, idle, compactions.cast_unsigned(), before);
    saved[QUEUES + slot] = root;
    let timer = vm.timer_best(root);
    Some((timer, vm.timer_nanos(timer)?))
}

/// `input-pending-p`: requeued input, or the host's.
pub(crate) fn input_pending(cx: &mut Leaf<'_>) -> Result<bool, Fault> {
    let unread = cx.known_value(Known::UnreadCommandEvents)?.unwrap_or(Value::NIL);
    Ok(unread != Value::NIL || cx.host_input_pending())
}

/// SECONDS, a number, as whole microseconds.
#[expect(clippy::cast_possible_truncation, reason = "a budget in seconds, saturated to microseconds")]
fn micros(cx: &Leaf<'_>, seconds: Value) -> Result<i64, Fault> {
    match seconds.integer_value() {
        Some(n) => Ok(n.saturating_mul(1_000_000)),
        None if cx.is_float(seconds) => Ok((cx.float_value(seconds)? * 1e6) as i64),
        None => Err(Fault::Wrong("numberp", seconds)),
    }
}

defsubr! { name = "romacs--timer-start-idle", gnu = "keyboard.c:4695", effect = Global,
fn timer_start_idle(cx) -> Next {
    match start_idle(cx)? {
        Some(redefined) => Ok(Step::Call { f: redefined, args: Vec::new(), then: super::RETURN_NIL, saved: Vec::new() }),
        None => Ok(Step::Done(Value::NIL)),
    }
}}

/// `keyboard.c` `timer_start_idle`: unless already idle, Emacs is idle
/// from now on, and every idle timer may run once more. `timer.el`'s
/// `internal-timer-start-idle` is this file's primitive, done here; a
/// redefinition or advice of it is answered, for the caller to call.
pub(crate) fn start_idle(cx: &mut Leaf<'_>) -> Result<Option<Value>, Fault> {
    if cx.idle_since().is_some() { return Ok(None); }
    cx.set_idle_since(Some(crate::host::monotonic()));
    let f = cx.known_symbol(Known::InternalTimerStartIdle);
    let definition = cx.symbol_function(f)?;
    if definition == Value::NIL { return Ok(None); }
    if crate::prim::name(definition) != Some("internal-timer-start-idle") { return Ok(Some(f)); }
    rearm_idle_timers(cx)?;
    Ok(None)
}

defsubr! { name = "romacs--timer-stop-idle", gnu = "keyboard.c:4706", effect = Global,
fn timer_stop_idle(cx) -> Value {
    cx.set_idle_since(None);
    Value::NIL
}}

defsubr! { name = "internal-timer-start-idle", gnu = "timer.el:578", effect = Global,
fn internal_timer_start_idle(cx) {
    // Mark all idle-time timers as once again candidates for running.
    rearm_idle_timers(cx)?;
    Ok(Value::NIL)
}}

/// Clear the triggered flag of each timer of `timer-idle-list`.
fn rearm_idle_timers(cx: &mut Leaf<'_>) -> Result<(), Fault> {
    let mut list = cx.known_value(Known::TimerIdleList)?.unwrap_or(Value::NIL);
    if list == Value::NIL { return Ok(()); }
    if let Some(triggered) = cx.vm_mut().idle_rearm(list) {
        for timer in triggered { timer_set(cx, timer, checked_fixnum(0)?, Value::NIL)?; }
        return Ok(());
    }
    let indexed = cx.vm_mut().indexed_first(true, list).is_some();
    let mut changed = false;
    let first_slot = checked_fixnum(0)?;
    while let Some((timer, rest)) = cx.pair(list) {
        // timer.el's `timerp': a vector of 10.
        if cx.vector_slots(timer).is_some_and(crate::list_index::timers::is_triggered) {
            cx.vector_set(timer, first_slot, Value::NIL)?;
            changed = true;
        }
        list = rest;
    }
    if changed && indexed { cx.vm_mut().timers_rearmed(); }
    Ok(())
}

#[cfg(test)]
mod tests {
    use crate::Vm;

    #[test]
    fn timer_distances_fit_on_both_sides_of_the_epoch() {
        let limit = i128::from(i64::MAX);
        for distance in [0, 1, limit - 1, limit, limit + 1, i128::MAX] {
            let ticks = i64::try_from(distance).unwrap_or(i64::MAX);
            assert_eq!(super::timer_nanos(distance), ticks);
            assert_eq!(super::timer_nanos(-distance), -ticks);
        }
    }

    fn printed(vm: &mut Vm, source: &str) -> String {
        let value = vm.eval_source_raw(source).unwrap();
        vm.display(value).unwrap()
    }

    /// A VM with the prelude (`romacs--timer-run`) and, in `timer.el`'s
    /// place, a handler that calls the timer's function, a maker of timer
    /// vectors firing SECONDS from now, and empty lists.
    fn timers_vm() -> Vm {
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        vm.eval_source_raw("(defvar timer-list nil) (defvar timer-idle-list nil) (defvar ran nil)
            (defun timer-event-handler (timer) (apply (aref timer 5) (aref timer 6)))
            (defun at (seconds function &optional args idle)
              (let* ((s (+ (if idle 0 (float-time)) seconds)) (whole (floor s)))
                (vector nil (/ whole 65536) (% whole 65536) (floor (* 1e6 (- s whole))) nil function args idle 0 nil)))").unwrap();
        vm
    }

    /// `timer_check_2`'s choice at fixed clocks. A head is (TIME, CLOCK), the
    /// ordinary timer is t and the idle one nil.
    #[test]
    fn the_choice_follows_ripeness_then_distance_and_the_idle_timer_wins_ties() {
        use super::{Due, Head, Value};

        let chosen = |ordinary: Option<(i64, i64)>, idle: Option<(i64, i64)>| {
            let head = |timer| move |(time, clock)| Head { timer, time, clock };
            match super::choose(ordinary.map(head(Value::TRUE)), idle.map(head(Value::NIL))) {
                Due::Ripe(timer) if timer == Value::TRUE => "ordinary".to_owned(),
                Due::Ripe(_) => "idle".to_owned(),
                Due::In(nanos) => nanos.to_string(),
                Due::Never => "never".to_owned(),
            }
        };
        for (ordinary, idle, expected) in [
            (None, None, "never"),
            (Some((5, 5)), None, "ordinary"),
            (None, Some((0, 0)), "idle"),
            (None, Some((10, 0)), "10"),
            // Both ripe: the one ripe longest, the idle one at a tie.
            (Some((90, 100)), Some((0, 9)), "ordinary"),
            (Some((91, 100)), Some((0, 10)), "idle"),
            (Some((90, 100)), Some((0, 10)), "idle"),
            // One ripe, however near the other is.
            (Some((0, 100)), Some((11, 10)), "ordinary"),
            (Some((101, 100)), Some((0, 100)), "idle"),
            // Both waiting: the one due first.
            (Some((103, 100)), Some((14, 10)), "3"),
            (Some((105, 100)), Some((14, 10)), "4"),
            (Some((104, 100)), Some((14, 10)), "4"),
            // Distances saturate.
            (Some((i64::MAX, i64::MIN)), None, "9223372036854775807"),
            (Some((i64::MIN, i64::MAX)), Some((0, i64::MAX)), "idle"),
            (Some((i64::MIN, i64::MAX)), Some((1, i64::MAX)), "ordinary"),
        ] {
            assert_eq!(chosen(ordinary, idle), expected, "{ordinary:?} {idle:?}");
        }
    }

    /// Lists with no valid timer have no next one, and a time is read as
    /// `decode_timer` reads it.
    #[test]
    fn invalid_timers_have_no_time() {
        let mut vm = timers_vm();
        printed(&mut vm, "(setq timer-list (list 'junk [1 2] [t 0 1 0 nil x nil nil 0 nil]))");
        assert_eq!(printed(&mut vm, "(list (romacs--timer-delay) (romacs--timer-check) romacs--timers-run)"), "(nil nil 0)");
        assert_eq!(printed(&mut vm, "(romacs--timer-time [nil 0 1000 500000 nil x nil nil 0 nil])"), "1000.5");
        assert_eq!(printed(&mut vm, "(romacs--timer-time [t 0 1 0 nil x nil nil 0 nil])"), "nil");
    }

    /// A timer that ends idleness leaves the pass its idle timers, whose
    /// time then counts from zero idleness.
    #[test]
    fn a_pass_whose_timer_ends_idleness_counts_from_zero() {
        let mut vm = timers_vm();
        printed(&mut vm, "(setq timer-list (list (at -1 (lambda () (push 'stop ran) (romacs--timer-stop-idle))) (at 60 #'ignore))
                                 timer-idle-list (list (at 0 (lambda () (push 'idle ran)) nil t) (at 10 #'ignore nil t)))
                          (romacs--timer-start-idle)");
        assert_eq!(printed(&mut vm, "(list (romacs--timer-check) (reverse ran))"), "(10.0 (stop idle))");
    }

    /// `timer--activate`'s insertion: a new timer goes before the first
    /// timer not earlier than it (so before its equals), triggered timers
    /// keep their place, picoseconds count, a cell given is reused, an old
    /// `.elc`'s 9-slot timer is read, and a time it cannot read is left to
    /// `timer--time-less-p` (nil); `romacs--timer-cell` and
    /// `romacs--timer-delete` are memq and delq, with or without an index;
    /// `romacs--timer-aset` of a flag keeps the indexes.
    #[test]
    fn timer_lists_change_as_timer_el_changes_them() {
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        vm.eval_source_raw("(defun at (low ps &optional triggered) (vector triggered 0 low 0 nil 'f nil nil ps nil))
            (defun lows (timers) (mapcar (lambda (timer) (list (aref timer 2) (aref timer 8))) timers))
            (defun into (timer timers &optional cell) (romacs--timer-insert timer timers cell nil))").unwrap();
        assert_eq!(printed(&mut vm, "(list (lows (into (at 5 0) nil)) (lows (into (at 1 0) (list (at 2 0)))) (lows (into (at 9 0) (list (at 2 0) (at 4 0)))))"),
            "(((5 0)) ((1 0) (2 0)) ((2 0) (4 0) (9 0)))");
        assert_eq!(printed(&mut vm, "(let* ((new (at 4 0)) (l (into new (list (at 2 0) (at 4 0) (at 4 0))))) (list (lows l) (eq (car (cdr l)) new)))"), "(((2 0) (4 0) (4 0) (4 0)) t)");
        assert_eq!(printed(&mut vm, "(lows (into (at 5 0) (list (at 2 0 t) (at 4 0 t) (at 6 0))))"), "((2 0) (4 0) (5 0) (6 0))");
        assert_eq!(printed(&mut vm, "(lows (into (at 4 2) (list (at 4 1) (at 4 3))))"), "((4 1) (4 2) (4 3))");
        assert_eq!(printed(&mut vm, "(let ((cell (list 'old))) (eq (into (at 1 0) (list (at 2 0)) cell) cell))"), "t");
        assert_eq!(printed(&mut vm, "(list (into (at 5 0) (list (at 2 0) 'junk)) (into (at 5 0) (list (vector nil 1.5 0 0 nil 'f nil nil 0 nil))))"), "(nil nil)");
        assert_eq!(printed(&mut vm, "(lows (into (vector nil 0 5 0 nil 'f nil nil 0) (list (at 2 0) (vector nil 0 9 0 nil 'f nil nil 0))))"), "((2 0) (5 0) (9 0))");
        assert_eq!(printed(&mut vm, "(let* ((a (at 1 0)) (b (at 2 0)) (c (at 3 0)) (l (list a b c)))
            (setq l (into (at 0 0) l))
            (list (eq (car (romacs--timer-cell b l nil)) b) (romacs--timer-cell (at 9 0) l nil)
                  (lows (setq l (romacs--timer-delete b l nil))) (lows (setq l (romacs--timer-delete (car l) l nil)))
                  (progn (aset c 2 0) (lows (into (at 2 5) l)))))"),
            "(t nil ((0 0) (1 0) (3 0)) ((1 0) (3 0)) ((1 0) (0 0) (2 5)))");
        assert_eq!(printed(&mut vm, "(let ((l (list (at 2 0) (at 1 0)))) (list (lows (romacs--timer-delete (car l) l nil)) (lows (into (at 3 0) l))))"),
            "(((1 0)) ((2 0) (1 0) (3 0)))");
        assert_eq!(printed(&mut vm, "(let* ((a (at 1 0)) (b (at 3 0)) (l (into (at 2 0) (list a b)))
                (idle (romacs--timer-insert (at 7 0) (list (at 6 0)) nil t)))
            (romacs--timer-aset b 0 t)
            (setq l (romacs--timer-delete a (into (at 4 0) l) nil))
            (list (aref b 0) (lows l) (lows (romacs--timer-insert (at 5 0) idle nil t))))"),
            "(t ((2 0) (3 0) (4 0)) ((5 0) (6 0) (7 0)))");
    }

    /// Without timer.el, or with nothing ripe, a pass runs nothing and
    /// answers the delay: nil, or the seconds until the next timer.
    #[test]
    fn pass_with_nothing_ripe_answers_the_delay() {
        let mut vm = Vm::new();
        assert_eq!(printed(&mut vm, "(list (romacs--timer-check) (romacs--timer-delay) (romacs--timer-start-idle) (not (current-idle-time)) (romacs--timer-check))"), "(nil nil nil nil nil)");
        let mut vm = timers_vm();
        assert_eq!(printed(&mut vm, "(list (romacs--timer-check) (romacs--timer-delay) romacs--timers-run)"), "(nil nil 0)");
        printed(&mut vm, "(setq timer-list (list 'junk [1 2] (at 30 (lambda () (push 'late ran)))))");
        assert_eq!(printed(&mut vm, "(let ((check (romacs--timer-check)) (delay (romacs--timer-delay))) (list (< 29 check 30.01) (< 29 delay 30.01) ran romacs--timers-run))"), "(t t nil 0)");
        assert_eq!(vm.next_timer_deadline().unwrap().map(|wait| wait.as_secs()), Some(29));
    }

    /// The ripe timers run once each, earliest first, with `deactivate-mark'
    /// kept and quits held; one a timer adds waits for the next pass, which
    /// `romacs--timer-delay' already sees.
    #[test]
    fn pass_runs_ripe_timers_in_order_and_not_ones_added_meanwhile() {
        let mut vm = timers_vm();
        printed(&mut vm, "(setq timer-list (list (at -2 (lambda () (push 'first ran) (push (at -3 (lambda () (push 'added ran))) timer-list)))
                                                 (at -1 (lambda () (push (list 'second inhibit-quit) ran) (setq deactivate-mark t)))
                                                 (at 60 #'ignore))
                                 deactivate-mark nil)");
        assert_eq!(printed(&mut vm, "(let ((check (romacs--timer-check))) (list (< 59 check 60.01) (reverse ran) deactivate-mark romacs--timers-run (romacs--timer-delay)))"),
            "(t (first (second t)) nil 2 0)");
        assert_eq!(printed(&mut vm, "(progn (romacs--timer-check) (list (car ran) romacs--timers-run))"), "(added 3)");
        assert_eq!(vm.next_timer_deadline().unwrap().map(|wait| wait.as_secs()), Some(59));
    }

    #[test]
    fn a_nested_pass_changes_the_outer_snapshot_only_through_writes_to_its_timers() {
        let mut vm = timers_vm();
        printed(&mut vm, "(defun enqueue (tm)
              (setq timer-list (romacs--timer-insert tm timer-list nil nil)))
            (setq later (at 600 (lambda () (push 'later ran))))
            (enqueue later)
            (enqueue (at -1 (lambda ()
              (push 'outer ran)
              (enqueue (at -2 (lambda () (push 'inner ran))))
              (romacs--timer-check)
              (setq timer-list (romacs--timer-delete later timer-list nil))
              (aset later 1 0)
              (enqueue (at -3 (lambda () (push 'deferred ran)))))))");
        assert_eq!(printed(&mut vm, "(list (romacs--timer-check) ran (romacs--timer-delay))"),
                   "(nil (later inner outer) 0)");
        assert_eq!(printed(&mut vm, "(progn (romacs--timer-check) ran)"), "(deferred later inner outer)");
    }

    #[test]
    fn a_minor_in_a_callback_copies_only_the_winners_paths() {
        for future in [64_u32, 1024] {
            let mut vm = timers_vm();
            vm.set_gc_stress(0);
            vm.set_gc_moving(false);
            vm.set_gc_minor(true);
            printed(&mut vm, &format!("(setq gc-cons-threshold 1000000000)
                (dotimes (i {future})
                  (setq timer-list (romacs--timer-insert (at (+ 600 i) #'ignore) timer-list nil nil)))
                (setq timer-list (romacs--timer-insert
                  (at -5 (lambda ()
                    (romacs--take-collections)
                    (make-string (* 5 1024 1024) ?x)
                    (romacs--safepoint)
                    (setq ran (mapcar #'car (cdr (romacs--take-collections))))))
                  timer-list nil nil))"));
            vm.collect_garbage();
            let before = vm.live_census().vectors;
            assert_eq!(printed(&mut vm, "(list (floatp (romacs--timer-check)) ran)"), "(t (minor))");
            // Nothing allocated on resumption can have been swept yet.
            // Count all new vectors, including the live and saved AVL paths.
            let added = vm.live_census().vectors - before;
            assert!(added <= (4 * future.ilog2() + 8) as usize, "{future} future timers, {added} new vectors");
        }
    }

    #[test]
    fn a_moving_collection_keeps_pass_members_even_after_list_surgery() {
        let mut vm = timers_vm();
        vm.set_gc_moving(true);
        printed(&mut vm, "(setq timer-list (list
            (at -5 (lambda () (setcdr timer-list nil) (garbage-collect)))
            (at -4 (lambda () (push 'original ran)))))");
        assert_eq!(printed(&mut vm, "(list (romacs--timer-check) ran)"), "(nil (original))");
    }

    /// Triggered timers are passed over, and one rearmed in its place hides
    /// no ripe one behind it, across a moving collection. A list with a
    /// member no index orders is walked instead, its junk passed over.
    #[test]
    fn a_pass_runs_ripe_timers_past_triggered_and_rearmed_ones() {
        for junk in ["", "'junk [1 2]"] {
            let mut vm = timers_vm();
            vm.set_gc_moving(true);
            printed(&mut vm, &format!("(setq again (at -5 (lambda () (push 'again ran) (aset again 1 (1+ (aref again 1))) (aset again 0 nil) (garbage-collect)))
                                     over (at -9 (lambda () (push 'over ran)))
                                     timer-list (list {junk} over again (at -1 (lambda () (push 'behind ran))))
                                     timer-idle-list (list {junk} (at 0 (lambda () (push 'idle ran)) nil t)))
                              (aset over 0 t)
                              (romacs--timer-start-idle)"));
            assert_eq!(printed(&mut vm, "(let ((check (romacs--timer-check))) (list (< 65000 check 65537) (reverse ran)))"), "(t (again behind idle))", "{junk}");
        }
    }

    /// Hosts run the idle pass through `romacs--idle-round', and no primitive
    /// is there for tests alone.
    #[test]
    fn a_fresh_vm_has_no_timer_primitive_without_a_caller() {
        let mut vm = timers_vm();
        assert_eq!(printed(&mut vm, "(mapcar #'fboundp '(romacs--timer-check romacs--timer-check-idle romacs--timer-next romacs--set-idle))"), "(t nil nil nil)");
    }

    #[test]
    fn retriggering_the_winner_keeps_original_tie_order() {
        let mut vm = timers_vm();
        printed(&mut vm, "(setq first (at -5 (lambda ()
              (push 'a ran)
              (when (null (cdr ran))
                (aset first 1 (aref second 1))
                (aset first 2 (aref second 2))
                (aset first 3 (aref second 3))
                (romacs--timer-aset first 0 nil))))
            second (at -4 (lambda () (push 'b ran)))
            timer-list (list first second))");
        assert_eq!(printed(&mut vm, "(list (romacs--timer-check) ran)"), "(nil (b a a))");
    }

    /// A timer that signals ends the pass with its signal; it stays
    /// triggered, and the next pass runs the ripe timers after it.
    #[test]
    fn a_signal_ends_the_pass_and_the_next_runs_the_rest() {
        let mut vm = timers_vm();
        printed(&mut vm, "(setq timer-list (list (at -2 (lambda () (error \"boom\"))) (at -1 (lambda () (push 'after ran)))))");
        assert_eq!(printed(&mut vm, "(condition-case err (romacs--timer-check) (error (list (car (cdr err)) ran (aref (car timer-list) 0))))"), "(\"boom\" nil t)");
        assert_eq!(printed(&mut vm, "(progn (romacs--timer-check) ran)"), "(after)");
    }

    #[test]
    fn a_pass_at_the_budget_can_continue() {
        assert!(!super::past_budget(50, 58, 8));
        assert!(super::past_budget(50, 59, 8));
        assert!(!super::past_budget(50, 50, 0));
    }

    #[test]
    fn an_idle_pass_yields_without_reading_the_wall_clock() {
        use romacs_display_protocol::call_count::of;

        let mut vm = timers_vm();
        vm.set_gc_stress(0); // Forced collections timestamp their own records.
        printed(&mut vm, "(setq timer-idle-list (list (at 0 (lambda () (push 'first ran)) nil t)
                                                      (at 0 (lambda () (push 'later ran)) nil t))
                                 romacs-timer-pass-budget -1 unread-command-events (list ?a))
                          (romacs--timer-start-idle)");
        let (wall, ticks) = (of("clock"), of("monotonic"));
        assert_eq!(printed(&mut vm, "(list (romacs--timer-check) ran)"), "(0 (first))");
        assert_eq!(of("clock"), wall);
        assert!(of("monotonic") >= ticks + 2);
    }

    /// Past `romacs-timer-pass-budget`, with input pending, the pass stops
    /// and answers 0, an integer, as the waits compare it with `eql`.
    #[test]
    fn a_spent_budget_with_input_pending_answers_zero() {
        let mut vm = timers_vm();
        printed(&mut vm, "(setq timer-list (list (at -2 (lambda () (push 'slow ran) (let ((end (+ (float-time) 0.002))) (while (< (float-time) end)))))
                                                 (at -1 (lambda () (push 'later ran))))
                                 romacs-timer-pass-budget 0.001 unread-command-events (list ?a))");
        assert_eq!(printed(&mut vm, "(list (romacs--timer-check) ran)"), "(0 (slow))");
        assert_eq!(printed(&mut vm, "(progn (setq unread-command-events nil) (list (romacs--timer-check) ran))"), "(nil (later slow))");
    }

    /// `input-pending-p' with CHECK-TIMERS runs the ripe timers first, and
    /// sees what they requeue; without it, or with input requeued, none
    /// runs, as GNU's. `romacs--input-pending-p' never runs one.
    #[test]
    fn input_pending_p_with_check_timers_runs_ripe_timers() {
        let mut vm = timers_vm();
        printed(&mut vm, "(setq timer-list (list (at -1 (lambda () (push 'ran ran) (push ?k unread-command-events)))))");
        assert_eq!(printed(&mut vm, "(list (input-pending-p) (romacs--input-pending-p) ran)"), "(nil nil nil)");
        printed(&mut vm, "(setq unread-command-events (list ?a))");
        assert_eq!(printed(&mut vm, "(list (input-pending-p t) ran)"), "(t nil)");
        assert_eq!(printed(&mut vm, "(progn (setq unread-command-events nil) (list (input-pending-p t) ran unread-command-events))"), "(t (ran) (107))");
        assert_eq!(printed(&mut vm, "(progn (setq unread-command-events nil) (list (input-pending-p t) ran))"), "(nil (ran))");
    }

    #[test]
    fn idle_rearm_recomputes_all_triggered_deadlines_in_one_cycle() {
        let mut vm = timers_vm();
        printed(&mut vm, "(dotimes (_ 64)
          (let ((tm (at 0 (lambda () (push t ran)) nil t)))
            (aset tm 0 t)
            (setq timer-idle-list (romacs--timer-insert tm timer-idle-list nil t))))");
        for count in [64, 128] {
            assert_eq!(printed(&mut vm, "(progn (romacs--timer-start-idle)
                (romacs--timer-check) (romacs--timer-check) (romacs--timer-stop-idle) (length ran))"), count.to_string());
        }
    }

    /// Idle timers run only while idle; starting idleness rearms them
    /// natively, or through a redefinition of `internal-timer-start-idle`.
    #[test]
    fn idle_start_rearms_idle_timers_or_calls_a_redefinition() {
        let mut vm = timers_vm();
        printed(&mut vm, "(setq timer-idle-list (list (at 0 (lambda () (push 'idle ran)) nil t)))");
        assert_eq!(printed(&mut vm, "(list (romacs--timer-check) ran (current-idle-time))"), "(nil nil nil)");
        assert_eq!(printed(&mut vm, "(progn (romacs--timer-start-idle) (romacs--timer-check) (romacs--timer-check) ran)"), "(idle)");
        // Still idle: started again, nothing is rearmed.
        assert_eq!(printed(&mut vm, "(progn (romacs--timer-start-idle) (romacs--timer-check) ran)"), "(idle)");
        assert_eq!(printed(&mut vm, "(progn (romacs--timer-stop-idle) (romacs--timer-start-idle) (romacs--timer-check) ran)"), "(idle idle)");
        assert_eq!(printed(&mut vm, "(progn (romacs--timer-stop-idle) (list (current-idle-time) (romacs--timer-delay)))"), "(nil nil)");
        printed(&mut vm, "(defvar rearmed 0) (defun internal-timer-start-idle () (setq rearmed (1+ rearmed)))");
        assert_eq!(printed(&mut vm, "(progn (romacs--timer-start-idle) (romacs--timer-check) (list rearmed ran))"), "(1 (idle idle))");
    }
}
