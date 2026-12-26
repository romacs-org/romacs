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

/// What a quit in an `:eval` logs, to *Messages* only (GNU `add_to_log`).
const QUIT: &str = "(lambda (form) (let ((inhibit-message t)) (message \"Quit during redisplay in %S\" form)))";

/// What the call's end puts back: for one that found the evaluator idle
/// (`inhibit-quit` . `Mutator::host_lisp`) and `quit-flag` as they were, and
/// nil for one inside another. A quit asked for before it is not the call's,
/// and an `inhibit-quit` of the host's own (`safe_run_hooks`) is not meant
/// for the function.
pub(crate) type Held = [Value; 2];

impl Vm {
    /// Whether the evaluator runs such a call. The commands of a recursive
    /// edit in one are the user's, and what its wait displays a call of its own.
    pub(crate) fn in_host_lisp(&self) -> bool { self.mutator.host_lisp && self.mutator.quit.non_command() }

    /// Whether a call the host makes now is the display's own, or one inside
    /// such a call, and no command's or timer's.
    pub(crate) fn runs_host_lisp(&self) -> bool { self.in_host_lisp() || !self.mutator.quit.busy() }

    /// The call begins, where `runs_host_lisp`: what its end puts back.
    pub(crate) fn host_lisp_begins(&mut self) -> Held {
        if self.in_host_lisp() { return [Value::NIL; 2]; }
        let [flag, inhibit, _] = self.quit_variables();
        self.set_quit_variables([Value::NIL; 2]);
        self.enter_non_command_busy();
        let outer = if std::mem::replace(&mut self.mutator.host_lisp, true) { Value::TRUE } else { Value::NIL };
        [self.alloc_cons(inhibit, outer), flag]
    }

    /// The call ended, however it did. A press it did not take is the next
    /// key, as is a `quit-flag` it left behind. Whether the user's C-g ended it.
    pub(crate) fn host_lisp_ends(&mut self, [held, flag]: Held) -> bool {
        let quit = self.mutator.quit_unwinding;
        if let Some((inhibit, outer)) = self.cons_pair_if(held) {
            let left = self.quit_variables()[0];
            self.set_quit_variables([inhibit, if flag == Value::NIL { left } else { flag }]);
            self.mutator.host_lisp = outer != Value::NIL;
            self.leave_busy();
        }
        quit
    }

    fn set_quit_variables(&mut self, [inhibit, flag]: [Value; 2]) {
        let [old_flag, old_inhibit, _] = self.quit_variables();
        if old_inhibit != inhibit { self.set_quit_variable("inhibit-quit", inhibit); }
        if old_flag != flag { self.set_quit_variable("quit-flag", flag); }
    }

    /// RUN as such a call, for native code: its value, or its failure, and
    /// whether the user's C-g ended it.
    pub(crate) fn host_lisp(&mut self, run: impl FnOnce(&mut Self) -> Result<Value>) -> (Result<Value>, bool) {
        if !self.runs_host_lisp() { return self.quit_watched(run); }
        let held = self.host_lisp_begins();
        let frame = self.root_frame(&[held[0], held[1], Value::NIL]);
        let outer = std::mem::replace(&mut self.mutator.quit_unwinding, false);
        let outcome = run(self);
        if let Ok(value) = outcome { self.mutator.quit_unwinding = false; self.set_rooted(&frame, 2, value); }
        let quit = self.host_lisp_ends([self.rooted(&frame, 0), self.rooted(&frame, 1)]);
        if quit { self.mutator.host_quits += 1; }
        self.mutator.quit_unwinding = outer;
        let outcome = outcome.map(|_| self.rooted(&frame, 2));
        self.drop_frame(frame);
        (outcome, quit)
    }

    /// Log that a quit ended the evaluation of FORM in a mode line.
    pub(crate) fn log_eval_quit(&mut self, form: &crate::Form) {
        let Ok(element) = self.eval_element(form) else { return };
        // REENTRY(call_prepared_source_raw, clean): the element is only the call's argument
        let _ = self.call_prepared_source_raw(QUIT, &[element]);
    }

    fn eval_element(&mut self, form: &crate::Form) -> Result<Value> {
        self.literal(&crate::Form::List(vec![crate::Form::Sym(":eval".into()), form.clone()]))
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
