//! The idle pass (`idle::pass`) as its host calls it: `romacs--idle-round`,
//! and `Vm::idle_round`, which runs it as Lisp outside any command.
use super::{Known, escape};
use crate::threaded;
use crate::{Value, Vm};
use std::time::Duration;

/// What one idle round did, for a host that waits for its keys itself.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct IdleRound {
    /// Background callbacks, events, process output, isolate messages, a
    /// timer or an auto-save ran: check again before blocking, and
    /// redisplay.
    pub ran: bool,
    /// The echo area holds a message the display has not shown
    /// (`romacs--echo-shown`), and no prompt keeps it back.
    pub message: bool,
    /// How long until the next thing is due; None when nothing is.
    pub delay: Option<Duration>,
    /// The host should collect now (`romacs-gc-idle-delay`).
    pub collect: bool,
}

impl Vm {
    /// The GUI's idle pass, `romacs--idle-round` with `AUTO_SAVE`, as
    /// `romacs--host-turn` runs it. It is `read_char`'s wait
    /// (`Vm::eval_as_wait`): a quit that ends it is the next key. None then,
    /// and when a throw to `top-level` did.
    ///
    /// # Errors
    /// A signal the round's Lisp ends with.
    pub fn idle_round(&mut self, auto_save: bool) -> crate::Result<Option<IdleRound>> {
        let round = self.as_wait(|vm| {
            let round = threaded::toplevel(vm, auto_save, |mut m, gc, auto_save| {
                let call = m.leaf(auto_save, |vm, auto_save| {
                    let call = [vm.known_symbol(Known::RomacsHostTurn), vm.known_symbol(Known::RomacsIdleRound), Value::from_bool(auto_save)];
                    vm.root_frame(&call)
                });
                let round = threaded::call_frame(&mut m, gc, &call, (), idle_answer);
                m.leaf(call, Vm::drop_frame);
                round
            });
            // REENTRY(finish_request, collector): the round's outcome is plain
            vm.finish_request(round.as_ref().map(|_| Value::NIL).map_err(Clone::clone))?;
            round
        })?;
        Ok(round.flatten().map(|(ran, message, micros, collect)| IdleRound { ran, message, delay: micros.map(Duration::from_micros), collect }))
    }
}

/// `romacs--idle-round`'s (RAN MESSAGE MICROS COLLECT).
type Answer = (bool, bool, Option<u64>, bool);

/// ANSWER, a list, read back; None for no list, or its signal as text.
fn idle_answer(vm: &mut Vm, (): (), answer: crate::Result<Value>) -> crate::Result<Option<Answer>> {
    let mut rest = answer.map_err(|error| {
        escape(vm, error);
        let (condition, data) = vm.fault(crate::prim::Fault::Escape);
        format!("{}: {}", vm.display(condition).unwrap_or_default(), vm.display(data).unwrap_or_default())
    })?;
    let mut fields = [Value::NIL; 4];
    for field in &mut fields {
        let Ok((head, tail)) = vm.cons_pair(rest) else { return Ok(None) };
        (*field, rest) = (head, tail);
    }
    let [ran, message, _, collect] = fields.map(|field| field != Value::NIL);
    Ok(Some((ran, message, fields[2].index_value().and_then(|n| u64::try_from(n).ok()), collect)))
}

/// `romacs--idle-round`: the GUI's idle pass (`pass`), with the idle
/// auto-save when its first argument is non-nil. Value: (RAN MESSAGE
/// MICROS COLLECT), MICROS the microseconds until the next thing is due
/// or nil, COLLECT non-nil when the host should collect now.
pub(crate) fn idle_round(call: crate::prim::ReadCall<'_, '_, '_, '_>) -> bool {
    let place = super::place(&call);
    let crate::prim::ReadCall { m, gc, out, .. } = call;
    let auto_save = m.leaf(place, |vm, place| super::arg(vm, place, 0) != Value::NIL);
    let outcome = super::idle::pass(m, gc, auto_save).map(|p| (p.ran, p.message, p.delay, p.collect));
    m.leaf((out, outcome), |vm, (out, outcome)| {
        let value = outcome.map(|(ran, message, delay, collect)| {
            #[expect(clippy::cast_possible_truncation, reason = "microseconds of a delay, saturated")]
            let micros = delay.map_or(Value::NIL, |delay| Value::integer((delay * 1e6).ceil() as i64).unwrap_or(Value::NIL));
            vm.list_value(&[Value::from_bool(ran), Value::from_bool(message), micros, Value::from_bool(collect)])
        });
        super::landed(vm, out, value)
    })
}
