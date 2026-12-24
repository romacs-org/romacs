//! The plain kill (`plain_kill`): `kill-buffer` of an inhibited buffer the
//! full path would only make not current, done without its phases. Against
//! pinned GNU, the state `with-temp-buffer` scopes leave; against the full
//! path, the buffer made current when the killed one was.
#[path = "support/gnu_lisp.rs"]
mod gnu_lisp;
#[path = "support/gnu_batch.rs"]
mod gnu_batch;
use gnu_lisp::gnu_lisp;
include!("support/eval.rs");

fn printed(source: &str) -> String {
    let source = source.to_owned();
    std::thread::Builder::new().stack_size(256 << 20).spawn(move || {
        let mut vm = gnu_lisp(&[]);
        eval_display(&mut vm, &format!("(prin1-to-string {source})"))
            .map_or_else(|e| format!("error: {e}"), |s| serde_json::from_str::<String>(&s).unwrap_or(s))
    }).unwrap().join().unwrap()
}

/// Killing the current temporary buffer in a session where one buffer is
/// shown and another buried: the plain kill makes current the buffer the
/// full path makes current (`other-buffer`'s choice) past a shown buffer,
/// twice. The full path is forced by advice on `replace-buffer-in-windows`.
#[test]
fn plain_kill_makes_current_what_the_full_path_does() {
    let scenario = r#"(lambda (force)
        (let ((ignore (lambda (&rest _) nil)) (names nil))
          (when force (advice-add 'replace-buffer-in-windows :before ignore))
          (let ((a (get-buffer-create "kp-a")) (b (get-buffer-create "kp-b")) (c (get-buffer-create "kp-c")))
            (dolist (x (buffer-list)) (unless (string-prefix-p "kp-" (buffer-name x)) (bury-buffer-internal x)))
            (set-window-buffer nil a) (bury-buffer-internal b)
            (let ((tmp (generate-new-buffer " *kp-tmp*" t)))
              (set-buffer tmp) (kill-buffer tmp) (push (buffer-name (current-buffer)) names))
            (set-window-buffer nil c)
            (let ((tmp (generate-new-buffer " *kp-tmp*" t)))
              (set-buffer tmp) (kill-buffer tmp) (push (buffer-name (current-buffer)) names)))
          (when force (advice-remove 'replace-buffer-in-windows ignore))
          (nreverse names)))"#;
    let lisp = printed(&format!("(funcall {scenario} t)"));
    let plain = printed(&format!("(funcall {scenario} nil)"));
    assert_eq!(plain, lisp, "the plain kill's successor differs from the full path's");
    // kp-a shown, so kp-c; then kp-c shown, so kp-a, kp-b being buried.
    assert_eq!(lisp, "(\"kp-c\" \"kp-a\")");
}

/// Before the windows exist, a kill takes the full path, whose
/// `(minibuffer-window)` makes them and gives the mini-window its buffer:
/// killing ` *Minibuf-0*` then keeps it, as beta's half did (Sol K3 r1 S1).
#[test]
fn plain_kill_waits_for_the_windows() {
    let mut vm = romacs_vm::Vm::new();
    let printed = eval_display(&mut vm, r#"(prin1-to-string (let ((b (get-buffer-create " *Minibuf-0*" t))) (kill-buffer b) (list (buffer-live-p b) (eq b (window-buffer (minibuffer-window))))))"#).unwrap();
    assert_eq!(printed, r#""(t t)""#);
}
