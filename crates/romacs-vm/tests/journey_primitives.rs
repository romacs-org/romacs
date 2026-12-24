//! What a daily journey found: keys unbound in the minibuffer's map.
#[path = "support/gnu_lisp.rs"]
mod gnu_lisp;
use gnu_lisp::gnu_lisp;
include!("support/eval.rs");

/// GNU's minibuffer.el binds C-g, C-j and RET; a key a user unbinds stays
/// unbound across minibuffer reads, which bind their stand-ins only where
/// minibuffer.el never loaded.
#[test]
fn a_minibuffer_read_keeps_a_key_the_user_unbound() {
    let mut vm = gnu_lisp(&[]);
    let form = "(progn (define-key minibuffer-local-map \"\\C-j\" nil)
                  (condition-case nil (read-string \"x\") (error nil))
                  (list (lookup-key minibuffer-local-map \"\\C-j\") (lookup-key minibuffer-local-map \"\\r\")))";
    let got = eval_display(&mut vm, form).unwrap();
    assert_eq!(got, "(nil exit-minibuffer)");
}
