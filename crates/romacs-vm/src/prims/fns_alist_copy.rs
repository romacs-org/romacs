//! GNU fns.c:1516, copying only the alist spine and its entry conses.
use super::{Fault, Leaf, Value};
use crate::tails::{TailWalk, tail_poll_due};

defsubr! { name = "copy-alist", gnu = "fns.c:1516", effect = Pure,
fn copy_alist(cx, alist: Value) {
    if alist == Value::NIL { return Ok(alist); }
    let Some((first, mut tail)) = cx.pair(alist) else {
        return Err(Fault::Wrong("listp", alist));
    };
    // Fcopy_sequence starts FOR_EACH_TAIL at CDR, not at the first cons.
    let mut elements = vec![first];
    let mut walk = TailWalk::new(tail);
    while let Some((car, cdr)) = cx.pair(tail) {
        elements.push(car);
        tail = cdr;
        let steps = walk.checked_step(tail)?;
        if tail_poll_due(steps) { cx.quittable(Leaf::native_poll)?; }
    }
    if tail != Value::NIL { return Err(Fault::Wrong("listp", tail)); }
    let mut out = Value::NIL;
    for (i, element) in elements.into_iter().rev().enumerate() {
        if i > 0 && i.is_multiple_of(4096) { cx.quittable(Leaf::native_poll)?; }
        let entry = if let Some((car, cdr)) = cx.pair(element) {
            cx.cons(car, cdr)
        } else { element };
        out = cx.cons(entry, out);
    }
    Ok(out)
}}

#[cfg(test)]
mod tests {
    use crate::{Vm, prim::{Body, Fault, Leaf, generated}, quit::QuitSignal};
    use std::sync::Arc;

    #[test]
    fn copy_alist_polls_quit_on_long_alist() {
        let mut vm = Vm::new();
        let signal = Arc::new(QuitSignal::new());
        vm.share_quit_signal(signal.clone());
        vm.enter_busy();
        let quit = vm.intern("quit");
        let alist = vm.eval_source_raw("(make-list 10000 '(k . v))").unwrap();
        let Body::Leaf(f) = generated(vm.eval_source_raw("(symbol-function 'copy-alist)").unwrap()).unwrap().body else { panic!("copy-alist") };
        assert!(signal.interrupt());
        let res = f(&mut Leaf::new(&mut vm), &[alist]);
        assert!(matches!(res, Err(Fault::Signal(c, _)) if c == quit));
        assert!(!signal.due());
    }
}
