//! The host turns' buffer claims and fallback blocks seen from Lisp
//! (`crate::turn_claims`, `crate::owner_turn`). Not in GNU.
use crate::Value;
use crate::prim::{Leaf, Next, Step};

// An alist of ((SITE . WHY) . N), both interned, WHY nil for none, in order.
fn block_counts(cx: &mut Leaf<'_>, counts: impl DoubleEndedIterator<Item = ((&'static str, Option<&'static str>), u64)>) -> std::result::Result<Value, crate::prim::Fault> {
    let mut list = Value::NIL;
    for ((site, why), n) in counts.rev() {
        let why = why.map_or(Value::NIL, |why| cx.intern(why));
        let site = cx.intern(site);
        let site = cx.cons(site, why);
        let n = Value::integer(i64::try_from(n).unwrap_or(i64::MAX)).map_err(crate::prim::Fault::Error)?;
        let pair = cx.cons(site, n);
        list = cx.cons(pair, list);
    }
    Ok(list)
}

// An alist of (SITE . N), SITE interned, in site order.
fn site_counts(cx: &mut crate::prim::Leaf<'_>, counts: Vec<(&'static str, u64)>) -> std::result::Result<Value, crate::prim::Fault> {
    let mut list = Value::NIL;
    for (site, n) in counts.into_iter().rev() {
        let site = cx.intern(site);
        let n = Value::integer(i64::try_from(n).unwrap_or(i64::MAX)).map_err(crate::prim::Fault::Error)?;
        let pair = cx.cons(site, n);
        list = cx.cons(pair, list);
    }
    Ok(list)
}

// (romacs-turn-blocks): the waits a host turn blocked on in place, where it
// could not park, as an alist of ((SITE . WHY) . N). SITE is what waited:
// `read' and `read-timed' (a prompt, a prefix key, `sit-for'),
// `call-process', `process', `browser', or a file primitive whose calls a
// worker makes while its turn parks: `directory-files', `file-attributes'
// and its `account-names', `file-name-completion', `make-temp-file',
// `write-region' to a pipe... Other file calls never park and are not
// here (the stall record's `blocked_by' times them). WHY is what
// kept the turn from parking (`Vm::turn_blocks_at'): `prompt', a minibuffer
// being read, `selected-window', a window selected other than the one the
// turn began in, `window-excursion', `pattern', a regexp only the VM can
// match, or `case-table', a completion only the buffer's can fold; nil
// where the wait never parks or runs nested in native code. With TAKE, the
// running turn's since it last took them, which it takes (a usage log
// charges them to the command ending).
defsubr! { name = "romacs-turn-blocks", gnu = "romacs:turns", effect = Global,
fn turn_blocks(cx; optional take: Value) {
    let vm = cx.vm_mut();
    let counts = if take == Value::NIL {
        vm.owner_turns.blocks()
    } else {
        vm.turn_claims.running().map(|id| vm.owner_turns.take_blocks(id)).unwrap_or_default()
    };
    block_counts(cx, counts.into_iter())
}}

// (romacs-turn-buried): the waiting turns a fallback block kept from
// resuming after their wait ended, as (COUNT TOTAL LONGEST), the times in
// seconds from ready to resumed.
defsubr! { name = "romacs-turn-buried", gnu = "romacs:turns", effect = Reads,
fn turn_buried(cx) {
    let (count, total, longest) = cx.vm_mut().owner_turns.buried;
    let count = Value::integer(i64::try_from(count).unwrap_or(i64::MAX)).map_err(crate::prim::Fault::Error)?;
    let total = cx.float(total.as_secs_f64());
    let longest = cx.float(longest.as_secs_f64());
    Ok(cx.vm_mut().list_value(&[count, total, longest]))
}}

// (romacs-turn-claim-throughs): the writes into a buffer another turn
// held that went through rather than waiting, as an alist of (SITE . N),
// SITE a symbol: `text' or `point'.
defsubr! { name = "romacs-turn-claim-throughs", gnu = "romacs:turns", effect = Reads,
fn turn_claim_throughs(cx) {
    let counts = cx.vm_mut().turn_claims.throughs();
    site_counts(cx, counts)
}}

// (romacs--claim-text): the current buffer is the running turn's to write
// from here on, once the turn that holds it is done: what is then found out
// about the buffer still holds as the turn writes.
defsubr! { name = "romacs--claim-text", gnu = "romacs:turns", effect = Global,
fn claim_text(cx) -> Next {
    let vm = cx.vm_mut();
    let index = vm.buffer_index().map_err(crate::prim::Fault::Error)?;
    vm.claim_write(index, "text")?;
    Ok(Step::Done(Value::NIL))
}}

// (romacs--release-claim BUFFER): the running turn's claim on BUFFER ends
// here, handed to the turn queued first for it. A minibuffer's, as its read
// exits (lisp/vm/minibuf.el): the next read reuses that buffer, and a turn
// parked after its prompt would otherwise hold every later prompt.
defsubr! { name = "romacs--release-claim", gnu = "romacs:turns", effect = Global,
fn release_claim(cx, buffer: Value) -> Value {
    let vm = cx.vm_mut();
    if let Some(id) = vm.buffer_claim(buffer) {
        vm.turn_claims.release(romacs_core::ClaimKey::Buffer(id));
    }
    Value::NIL
}}

// (romacs--call-in-claim-scope FUNCTION &rest ARGS): FUNCTION's value for
// ARGS, a timer (`crate::prims::timer`) or an isolate's callback
// (lisp/vm/isolate-lifecycle.el) that runs in a command's wait. A buffer it
// newly claims is its own through its waits and let go as it ends, by an
// error or a quit too. The command's claims and own buffer stay the
// command's, and those of a timer or callback around it stay that one's.
defsubr! { name = "romacs--call-in-claim-scope", gnu = "romacs:turns", effect = Calls,
fn call_in_claim_scope(cx, function: Value; rest args) -> Step {
    let args = cx.step_vec(args);
    cx.vm_mut().hold_claim_scope();
    Step::Call { f: function, args, then: super::RETURNED, saved: Vec::new() }
}}

// (romacs-turn-waits): the turns the host has parked, as an alist of
// (ID . WAIT), WAIT the buffer whose claim the turn waits for, else `poll'.
defsubr! { name = "romacs-turn-waits", gnu = "romacs:turns", effect = Reads,
fn turn_waits(cx) {
    let waits = cx.vm_mut().turn_waits();
    let mut list = Value::NIL;
    for (id, buffer) in waits.into_iter().rev() {
        let id = Value::integer(i64::try_from(id).unwrap_or(i64::MAX)).map_err(crate::prim::Fault::Error)?;
        let wait = match buffer { Some(buffer) => buffer, None => cx.intern("poll") };
        let pair = cx.cons(id, wait);
        list = cx.cons(pair, list);
    }
    Ok(list)
}}

// (romacs-turn-background-p): non-nil if the command resumed while
// keyboard input belonged to another turn or buffer.
defsubr! { name = "romacs-turn-background-p", gnu = "romacs:turns", effect = Reads,
fn turn_background_p(cx) -> Value {
    if cx.vm_mut().owner_turns.swapped.is_some_and(|s| s.background) { Value::TRUE } else { Value::NIL }
}}

// (romacs-yield): let the host run other turns between chunks of a command.
// Finish shared updates before yielding.  The command keeps its buffer
// write claims.  Return t on resumption, or nil if unable to yield.
defsubr! { name = "romacs-yield", gnu = "romacs:turns", effect = Global,
fn yield_command(cx) -> Next {
    let vm = cx.vm_mut();
    if !vm.may_park() || !vm.mutator.quit.busy() || vm.owner_turns.owner.is_none() || vm.turn_blocks_at().is_some()
        || vm.mutator.quit_marks.unwinding || vm.aftermath_held() || vm.mutator.gc_holds != 0
        || vm.quit_variables()[1] != Value::NIL {
        return Ok(Step::Done(Value::NIL));
    }
    vm.stop_at_wait()?;
    vm.quit_fault()?;
    // The host takes ready waits once per pass. A zero deadline gives
    // input and redisplay a turn without sleeping or consuming a key.
    let wait = crate::quit::WaitRecord::input(Vec::new(), Some(std::time::Duration::ZERO)).at("yield");
    Ok(Step::Park { wait: Box::new(wait), then: yielded, saved: Vec::new() })
}}

fn yielded(cx: &mut Leaf<'_>, _: Value, _: &[Value]) -> Next {
    cx.vm_mut().stop_at_wait()?;
    cx.vm_mut().quit_fault()?;
    Ok(Step::Done(Value::TRUE))
}
