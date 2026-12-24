//! Primitives the paired GNU/Romacs daily-journey bench found void, each
//! against pinned GNU, alone and through the command that reached it:
//! the posix- searches (ange-ftp's file-name test on every visit),
//! `ngettext' (query-replace's count, occur's header), `system-users' and
//! `system-groups' (file-name completion), `internal-event-symbol-parse-
//! modifiers' (`event-modifiers', C-h f), `accessible-keymaps' and
//! `keymap--get-keyelt' (C-h m, where-is), `print-unreadable-function'
//! (`readablep', C-h v) and `buffer-size' of a given buffer (help-fns).
#[path = "support/gnu_lisp.rs"]
mod gnu_lisp;
use gnu_lisp::gnu_lisp;
include!("support/eval_printed.rs");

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
