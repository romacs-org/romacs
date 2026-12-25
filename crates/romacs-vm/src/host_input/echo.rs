//! The echo area's message, and whether the screen shows it already.
use crate::{Result, Value, Vm};

impl Vm {
    pub(crate) fn current_message(&mut self) -> Result<Value> {
        let noninteractive = self.known_slot(crate::known::Known::Noninteractive);
        let message = self.known_slot(crate::known::Known::EchoAreaMessage);
        self.current_message_at(noninteractive, message)
    }

    /// `current_message`, the slots of `noninteractive` and the echo area's
    /// message already resolved.
    pub(crate) fn current_message_at(&mut self, noninteractive: usize, message: usize) -> Result<Value> {
        // In batch, message writes to stderr and the echo area stays empty.
        if !matches!(self.variable_value(noninteractive)?, Value::NIL | Value::UNBOUND) {
            return Ok(Value::NIL);
        }
        Ok(match self.variable_value(message)? {
            Value::UNBOUND => Value::NIL,
            value => value,
        })
    }

    /// Whether the stock echo sync has nothing to show.
    ///
    /// Rule: advice on public functions must still dispatch. The answer is
    /// "current" only while the `current-message' and `minibuffer-depth'
    /// symbols the echo Lisp calls hold their own primitives and are still
    /// the ones their names read as; otherwise the wait takes its full path,
    /// which calls them. That covers changes made after the built-in echo
    /// Lisp is installed (advice, `fset', `unintern', aliasing); altering the
    /// reader (including `read-symbol-shorthands'), the evaluator or core
    /// macros before that install is outside this contract, as GC timing is.
    /// A pending read may skip the private
    /// `romacs--echo-sync' and `romacs--wait-state', advice included, and a
    /// collection or `post-gc-hook' those calls would have caused may move.
    pub(crate) fn echo_current(&mut self) -> bool {
        if !self.echo_functions_original() {
            return false;
        }
        if self.names.get("romacs--echo-sync").is_none_or(|&slot| self.function_void(slot)) {
            return true;
        }
        let shown = self.slot("romacs--echo-shown");
        let Ok(shown) = self.variable_value(shown) else { return false };
        if shown == Value::UNBOUND {
            return false;
        }
        let Ok(message) = self.current_message() else { return false };
        let level = self.slot("romacs--minibuf-level");
        message == shown || self.variable_value(level).ok()
            .and_then(Value::integer_value).is_some_and(|depth| depth > 0)
    }

    fn echo_functions_original(&self) -> bool {
        // Compiled Lisp calls the symbol it was read with, so the check reads
        // the symbols captured at startup, not whatever the names read as now:
        // an uninterned original may be advised while a namesake holds the
        // primitive. A name that no longer reads as its captured symbol means
        // Lisp read since may call another one, so that answers no as well.
        // A subr Value indexes its unique descriptor, whichever symbol holds it.
        [crate::known::Known::CurrentMessage, crate::known::Known::MinibufferDepth].into_iter().all(|k| {
            let (name, slot) = (k.name(), self.known_captured(k));
            self.names.get(name) == Some(&slot) && crate::prim::name(self.slots[slot].function) == Some(name)
        })
    }
}
