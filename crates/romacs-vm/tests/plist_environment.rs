//! `get`, and `function-get` through it, read `overriding-plist-environment`
//! first, where the byte compiler keeps the properties a file being compiled
//! puts (romacs#374). As GNU's `Fget`, a nil there is
//! no override: the symbol's own plist answers.
include!("support/eval_printed.rs");
#[path = "support/gnu_lisp.rs"]
mod gnu_lisp;

#[test]
fn a_non_list_overriding_plist_environment_is_refused() {
    let mut vm = gnu_lisp::gnu_lisp(&[]);
    // Pinned GNU recurses until it crashes here: signalling reads the
    // condition's plist through `get` and meets the same environment.
    let refused = vm.eval_source("(prin1-to-string (let ((overriding-plist-environment 5)) (condition-case e (get 'pe-sym 'p) (error e))))");
    assert_eq!(refused.and_then(romacs_vm::Local::display).as_deref(), Ok(r#""(wrong-type-argument listp 5)""#));
}

/// While a buffer compiles, `function-put` files its symbol as the reader
/// positioned it; a `get` with another occurrence, positioned elsewhere or
/// bare, is `eq` to it and finds the entry.
const POSITIONED: &str = r#"(progn
  (require 'bytecomp)
  (defvar pe-seen nil)
  (defmacro pe-probe (s) (setq pe-seen (list (get s 'p1) (get s 'p2) (function-get s 'p1) (get 'pe-pos 'p1))) nil)
  (with-temp-buffer
    (insert "(function-put 'pe-pos 'p1 t)\n(function-put 'pe-pos 'p2 t)\n(pe-probe pe-pos)\n")
    (let ((byte-compile-warnings nil)) (byte-compile-from-buffer (current-buffer)))
    pe-seen))"#;

#[test]
fn get_finds_a_positioned_symbol_entry() {
    let mut vm = gnu_lisp::gnu_lisp(&[]);
    let actual = eval_printed(&mut vm, &format!("(prin1-to-string {POSITIONED})"));
    assert_eq!(actual.as_deref(), Ok("(t t t t)"));
}
