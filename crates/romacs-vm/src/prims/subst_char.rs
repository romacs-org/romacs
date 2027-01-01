//! GNU editfns.c subst-char-in-region: `modify_text`'s bracket from the
//! first character to change to END, then the rewrite after its hooks,
//! rescanned as GNU restarts, and one after-change over what changed.
use super::change::{self, Entered, Resume, position};
use super::{Leaf, Next, Step, Value};

// Registers between the steps:
//   [START, END, FROMCHAR, TOCHAR, NOUNDO, POS, STOP]
// POS..STOP is the region modify_text prepared, as positions before its
// hooks.
defsubr! { name = "subst-char-in-region", gnu = "editfns.c:2294", effect = Global,
fn subst_char_in_region(cx, start: Value, end: Value, fromchar: Value, tochar: Value; optional noundo: Value) -> Next {
    // Quittable before the change starts, as the rescan after the hooks is.
    let (plan, limit) = cx.quittable(|cx| cx.subst_char_hits(start, end, fromchar, tochar))?;
    let Some(plan) = plan else { return Ok(Step::Done(Value::NIL)) };
    let pos = plan.hits[0].0;
    let mut prepared = cx.prepare_change(pos, limit)?;
    // NOUNDO turns undo off around the change: no undo-auto call.
    if noundo != Value::NIL { prepared.drop_undo_notice(); }
    let caller = [start, end, fromchar, tochar, noundo, Value::expect_fixnum(pos), Value::expect_fixnum(limit)];
    match change::before(cx, pos, limit, None, &prepared, Resume::SubstEdit, &caller)? {
        Entered::Called(step) => Ok(step),
        Entered::Done(_, overlays) => substitute(cx, &caller, Some(plan), overlays),
    }
}}

/// The before entry's continuation, [PRESERVE, OVERLAYS, REGISTERS..]:
/// scanned again, as GNU restarts, before the change is counted, so a quit
/// in the scan leaves the buffer, and `deactivate-mark`, as they were.
pub(super) fn rescan(cx: &mut Leaf<'_>, _: Value, resumed: &[Value]) -> Next {
    let caller = &resumed[2..];
    let (plan, _) = cx.quittable(|cx| cx.subst_char_hits(caller[0], caller[1], caller[2], caller[3]))?;
    substitute(cx, caller, plan, resumed[1])
}

fn substitute(cx: &mut Leaf<'_>, caller: &[Value], plan: Option<crate::prim::leaf::subst_char::SubstPlan>, overlays: Value) -> Next {
    let noundo = caller[4] != Value::NIL;
    let inhibited = cx.change_inhibited()?;
    cx.change_deactivates_mark(inhibited)?;
    cx.modify_text_tail(position(caller[5])?, position(caller[6])?, noundo)?;
    let Some(plan) = plan else { return Ok(Step::Done(Value::NIL)) };
    let (Some(&(first, _)), Some(&(last, _))) = (plan.hits.first(), plan.hits.last()) else { return Ok(Step::Done(Value::NIL)) };
    cx.subst_char_write(plan, noundo)?;
    let end = last + 1;
    change::after_then(cx, first, end, end - first, overlays, Resume::Nil, &[])
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A quit in the rescan after the hooks, where a press can land, leaves
    /// the buffer and `deactivate-mark` as they were.
    #[test]
    fn a_quit_in_the_rescan_keeps_the_mark() {
        let mut vm = crate::Vm::new();
        vm.install_lisp_prelude().unwrap();
        let signal = std::sync::Arc::new(crate::quit::QuitSignal::new());
        vm.share_quit_signal(signal.clone());
        vm.enter_busy();
        let end = vm.eval_source_raw("(progn (insert (make-string 50000 ?a)) (set-buffer-modified-p nil) (setq buffer-undo-list t deactivate-mark nil) (point-max))").unwrap();
        let character = |c: char| Value::integer(c as i64).unwrap();
        let resumed = [Value::NIL, Value::NIL, Value::expect_fixnum(1), end, character('a'), character('b'), Value::NIL, Value::expect_fixnum(1), end];
        assert!(signal.interrupt(), "a busy evaluator takes the press");
        assert!(rescan(&mut Leaf::new(&mut vm), Value::NIL, &resumed).is_err(), "no quit in the rescan");
        vm.mutator.propagated_escape = None;
        vm.mutator.quit_ends();
        let state = vm.eval_source_raw("(and (string= (buffer-string) (make-string 50000 ?a)) (not deactivate-mark) (not (buffer-modified-p)))");
        assert_eq!(state.unwrap(), Value::TRUE);
    }
}
