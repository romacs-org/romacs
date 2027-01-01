//! GNU fns.c:2062, reverse association using structural equality.
use super::{Fault, Leaf, Value};
use crate::tails::{TailWalk, tail_poll_due};

defsubr! { name = "rassoc", gnu = "fns.c:2062", effect = Reads,
fn rassoc(cx, key: Value, alist: Value) {
    let mut tail = alist;
    let mut walk = TailWalk::new(alist);
    while let Some((entry, cdr)) = cx.pair(tail) {
        if let Some((_, value)) = cx.pair(entry) && super::fns_equal::equal(cx, value, key)? {
            return Ok(entry);
        }
        tail = cdr;
        let steps = walk.checked_step(tail)?;
        if tail_poll_due(steps) { cx.quittable(Leaf::native_poll)?; }
    }
    if tail != Value::NIL { return Err(Fault::Wrong("listp", alist)); }
    Ok(Value::NIL)
}}

#[cfg(test)]
mod tests {
    use crate::{Vm, prim::{Body, Fault, Leaf, generated}, quit::QuitSignal};
    use std::sync::Arc;

    #[test]
    fn rassoc_polls_quit_on_long_alist() {
        let mut vm = Vm::new();
        let signal = Arc::new(QuitSignal::new());
        vm.share_quit_signal(signal.clone());
        vm.enter_busy();
        let quit = vm.intern("quit");
        let missing = vm.intern("missing");
        let alist = vm.eval_source_raw("(make-list 10000 '(k . v))").unwrap();
        let Body::Leaf(f) = generated(vm.eval_source_raw("(symbol-function 'rassoc)").unwrap()).unwrap().body else { panic!("rassoc") };
        assert!(signal.interrupt());
        let res = f(&mut Leaf::new(&mut vm), &[missing, alist]);
        assert!(matches!(res, Err(Fault::Signal(c, _)) if c == quit));
        assert!(!signal.due());
    }
}
