//! A call into user Lisp that the host makes between commands, as GNU's
//! `safe_calln` makes those of its redisplay. The evaluator is idle there
//! and an idle evaluator never quits, so the call marks it as running
//! non-command work, like a timer's: the first C-g is a key, a second
//! while the same call runs ends that Lisp. Inside a command, a timer or
//! another such call, whose own mark says what a C-g does, it only calls.
//!
//! The caller catches what leaves it. Lisp callers use
//! `romacs--host-lisp` (prims/keyboard.rs), which can park.
use crate::{Result, Value, Vm};
use std::time::Duration;

/// What a quit in an `:eval` logs, to *Messages* only (GNU `add_to_log`).
const QUIT: &str = "(lambda (form) (let ((inhibit-message t)) (message \"Quit during redisplay in %S\" form)))";

/// How long a call must have run when the user's C-g ends it for that to say
/// it is stuck, so that the display does without it (lisp/vm/set-aside.el). A
/// C-g typed for something else can end a healthy call, which then only runs
/// again at the next frame.
const STUCK: Duration = Duration::from_secs(1);

/// What a mutator knows of these calls.
#[derive(Default, romacs_snapshot::Snapshot)]
pub(crate) struct HostLisp {
    /// One has not ended (`Vm::in_host_lisp`).
    running: bool,
    /// How many quits a C-g raised, in one or not, whatever became of them.
    pub(crate) user_quits: u64,
    /// How many of the native ones (`Vm::host_lisp`) a C-g ended.
    pub(crate) ended: u64,
}

/// What the call's end needs: when it began and `HostLisp::user_quits` then,
/// and what it puts back. That is, for a call that found the evaluator idle,
/// (`inhibit-quit` . `HostLisp::running`) and `quit-flag` as they were, and
/// nil for one inside another. A quit asked for before it is
/// not the call's, and an `inhibit-quit` of the host's own (`safe_run_hooks`)
/// is not meant for the function.
pub(crate) type Held = [Value; 4];

/// How a call ended: by the user's C-g, and stuck by then.
#[derive(Clone, Copy)]
pub(crate) struct Ended { pub(crate) quit: bool, pub(crate) stuck: bool }

impl Vm {
    /// Whether the evaluator runs such a call. The commands of a recursive
    /// edit in one are the user's, and what its wait displays a call of its own.
    pub(crate) fn in_host_lisp(&self) -> bool { self.mutator.host_lisp.running && self.mutator.quit.non_command() }

    /// Whether a call the host makes now is the display's own, or one inside
    /// such a call, and no command's or timer's.
    pub(crate) fn runs_host_lisp(&self) -> bool { self.in_host_lisp() || !self.mutator.quit.busy() }

    /// The call begins, where `runs_host_lisp`: what its end puts back.
    pub(crate) fn host_lisp_begins(&mut self) -> Held {
        // HOST(quit::clock, pure): when the call began, to know a stuck one by
        let began = Value::integer(crate::quit::clock()).unwrap_or(Value::NIL);
        let quits = Value::integer(self.mutator.host_lisp.user_quits).unwrap_or(Value::NIL);
        if self.in_host_lisp() { return [began, quits, Value::NIL, Value::NIL]; }
        let [flag, inhibit, _] = self.quit_variables();
        self.set_quit_variables([Value::NIL; 2]);
        self.enter_non_command_busy();
        let outer = if std::mem::replace(&mut self.mutator.host_lisp.running, true) { Value::TRUE } else { Value::NIL };
        [began, quits, self.alloc_cons(inhibit, outer), flag]
    }

    /// The call ended, FAILED or not. A press it did not take is the next
    /// key, as is a `quit-flag` it left behind. It failed by the user's C-g
    /// if one quit in it: Lisp that cleans up after a quit signals it again
    /// (`jit-lock-function`), which `quit_unwinding` does not tell from its own.
    pub(crate) fn host_lisp_ends(&mut self, [began, quits, held, flag]: Held, failed: bool) -> Ended {
        let quit = failed && Value::integer(self.mutator.host_lisp.user_quits).is_ok_and(|now| now != quits);
        // HOST(quit::clock, pure): how long the call ran
        let ran = began.integer_value().and_then(|began| u64::try_from(began).ok()).map_or(0, |began| crate::quit::clock().saturating_sub(began));
        if let Some((inhibit, outer)) = self.cons_pair_if(held) {
            let left = self.quit_variables()[0];
            self.set_quit_variables([inhibit, if flag == Value::NIL { left } else { flag }]);
            self.mutator.host_lisp.running = outer != Value::NIL;
            self.leave_busy();
        }
        Ended { quit, stuck: quit && Duration::from_nanos(ran) >= STUCK }
    }

    fn set_quit_variables(&mut self, [inhibit, flag]: [Value; 2]) {
        let [old_flag, old_inhibit, _] = self.quit_variables();
        if old_inhibit != inhibit { self.set_quit_variable("inhibit-quit", inhibit); }
        if old_flag != flag { self.set_quit_variable("quit-flag", flag); }
    }

    /// RUN as such a call, for native code: its value, or its failure, and
    /// how it ended.
    pub(crate) fn host_lisp(&mut self, run: impl FnOnce(&mut Self) -> Result<Value>) -> (Result<Value>, Ended) {
        if !self.runs_host_lisp() {
            let (outcome, quit) = self.quit_watched(run);
            return (outcome, Ended { quit, stuck: false });
        }
        let held = self.host_lisp_begins();
        let frame = self.root_frame(&[held[0], held[1], held[2], held[3], Value::NIL]);
        let outer = std::mem::replace(&mut self.mutator.quit_unwinding, false);
        let outcome = run(self);
        if let Ok(value) = outcome { self.mutator.quit_unwinding = false; self.set_rooted(&frame, 4, value); }
        let ended = self.host_lisp_ends([0, 1, 2, 3].map(|i| self.rooted(&frame, i)), outcome.is_err());
        if ended.quit { self.mutator.host_lisp.ended += 1; }
        self.mutator.quit_unwinding = outer;
        let outcome = outcome.map(|_| self.rooted(&frame, 4));
        self.drop_frame(frame);
        (outcome, ended)
    }

    /// Whether this buffer does without FUNCTION, or a form equal to it.
    pub(crate) fn is_set_aside(&mut self, function: Value) -> bool {
        let slot = self.known_slot(crate::known::Known::RomacsSetAside);
        match self.variable_value(slot) {
            Ok(list) if !matches!(list, Value::NIL | Value::UNBOUND) => self.list_values(list)
                .is_ok_and(|list| list.into_iter().any(|v| self.equal_text(v, function).unwrap_or(false))),
            _ => false,
        }
    }

    /// Whether this buffer sets anything aside, for a caller that would have to make its form first.
    pub(crate) fn sets_aside(&mut self) -> bool {
        let slot = self.known_slot(crate::known::Known::RomacsSetAside);
        self.variable_value(slot).is_ok_and(|list| !matches!(list, Value::NIL | Value::UNBOUND))
    }

    /// The display does without FUNCTION in this buffer from now on.
    pub(crate) fn set_aside(&mut self, function: Value) {
        // REENTRY(call_prepared_source_raw, clean): FUNCTION is only the call's argument
        let _ = self.call_prepared_source_raw("(lambda (function) (romacs--set-aside function))", &[function]);
    }

    /// What was set aside and is gone from its hook or format since is
    /// forgotten: a mode turned on again gets it back.
    pub(crate) fn recall_set_aside(&mut self) {
        let slot = self.known_slot(crate::known::Known::RomacsSetAsideBuffers);
        if self.variable_value(slot).is_ok_and(|list| !matches!(list, Value::NIL | Value::UNBOUND)) {
            // REENTRY(call_prepared_source_raw, clean): no arguments, and its value is not kept
            let _ = self.call_prepared_source_raw("(lambda () (romacs--set-aside-recall))", &[]);
        }
    }

    /// `(:eval FORM)`, as the set-aside list names a mode line's form.
    pub(crate) fn eval_element(&mut self, form: &crate::Form) -> Result<Value> {
        self.literal(&crate::Form::List(vec![crate::Form::Sym(":eval".into()), form.clone()]))
    }

    /// A quit ended the evaluation of FORM in a mode line: it is logged, and
    /// the form set aside where it was STUCK.
    pub(crate) fn eval_quit(&mut self, form: &crate::Form, stuck: bool) {
        let Ok(element) = self.eval_element(form) else { return };
        let frame = self.root_frame(&[element]);
        // REENTRY(call_prepared_source_raw, rooted): the element is read back from FRAME
        let _ = self.call_prepared_source_raw(QUIT, &[element]);
        if stuck { self.set_aside(self.rooted(&frame, 0)); }
        self.drop_frame(frame);
    }

    /// WINDOW's redisplay was cut short by a C-g: what it shows is not kept,
    /// so that the next frame asks again for what the C-g ended, and the start
    /// it was FORCED to is asked for again too.
    pub(crate) fn redisplay_again(&mut self, window: Value, forced: bool) {
        let Ok(w) = self.window_mut(window) else { return };
        if !w.live() { return; }
        w.viewport.force_start |= forced;
        let id = w.id;
        self.display_state.repaint_window(id);
    }
}
