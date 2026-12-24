//! window-text-pixel-size, buffer-text-pixel-size and posn-at-point
//! against pinned GNU in batch. GNU measures on its initial terminal
//! frame, 80 columns by 25 lines of 1x1 characters; the VM boots with
//! that geometry and GNU's Lisp as the package ERT runner does. Each case
//! runs in a fresh buffer shown in the selected window, from one Lisp
//! expression per line.
use romacs_vm::Vm;
use std::path::Path;
#[path = "support/gui_probe.rs"]
mod gui_probe;
use gui_probe::gnu_ert_vm;

const SETUP: &str = r#"(progn (let ((ignore-window-parameters t)) (delete-other-windows)) (setq truncate-partial-width-windows 50) (dolist (b (quote ("*w*" "*side*"))) (when (get-buffer b) (kill-buffer b))) (set-buffer (get-buffer-create "*w*")) (set-window-buffer nil (current-buffer)))"#;

/// window.el's callers, on side windows as keymap-popup makes them.
const CONSUMERS: &str = r#"
(let ((w (display-buffer-in-side-window (get-buffer-create "*side*") '((side . bottom))))) (with-current-buffer "*side*" (erase-buffer) (insert "a\nb\nc")) (fit-window-to-buffer w) (list (window-total-height w) (window-body-height w) (window-total-height (frame-root-window)) (window-text-pixel-size w nil t nil (frame-pixel-height) t)))
(let ((w (display-buffer-in-side-window (get-buffer-create "*side*") '((side . bottom))))) (with-current-buffer "*side*" (erase-buffer) (dotimes (i 40) (insert (format "line %d\n" i)))) (fit-window-to-buffer w) (list (window-total-height w) (progn (fit-window-to-buffer w 8 3) (window-total-height w)) (progn (with-current-buffer "*side*" (erase-buffer) (insert "x")) (fit-window-to-buffer w) (window-total-height w)) (progn (fit-window-to-buffer w nil 4) (window-total-height w))))
(let ((w (display-buffer-in-side-window (get-buffer-create "*side*") '((side . bottom))))) (with-current-buffer "*side*" (erase-buffer) (insert (make-string 200 ?w) "\nshort\n" (propertize "hidden\n" 'invisible t) "end")) (set-window-parameter w 'mode-line-format 'none) (fit-window-to-buffer w) (list (window-total-height w) (window-body-height w)))
(let ((fit-window-to-buffer-horizontally t) (w (display-buffer-in-side-window (get-buffer-create "*side*") '((side . left))))) (with-current-buffer "*side*" (erase-buffer) (insert "abc\nlonger line here\nx")) (fit-window-to-buffer w) (list (window-total-width w) (window-body-width w) (window-total-height w)))
(let ((w (split-window nil -10))) (set-window-buffer w (get-buffer-create "*side*")) (with-current-buffer "*side*" (erase-buffer) (insert "one\ntwo\n")) (list (shrink-window-if-larger-than-buffer w) (window-total-height w) (progn (with-current-buffer "*side*" (setq word-wrap t) (insert (mapconcat #'identity (make-list 40 "word") " "))) (fit-window-to-buffer w) (window-total-height w))))
"#;

fn oracle(expression: &str) -> String {
    let binary = std::env::var("ROMACS_GNU_ORACLE").expect("pinned GNU oracle");
    let source = format!("(progn {SETUP} (princ (prin1-to-string {expression})))");
    let output = std::process::Command::new(&binary).args(["-Q", "--batch", "--eval", &source])
        .env("LANG", "C.UTF-8").output().unwrap();
    assert!(output.status.success(), "{expression}: {}", String::from_utf8_lossy(&output.stderr));
    String::from_utf8(output.stdout).unwrap()
}


fn romacs(vm: &mut Vm, expression: &str) -> String {
    let source = format!("(progn {SETUP} (encode-coding-string (condition-case e (prin1-to-string {expression}) (error (format \"signal %S\" e))) 'utf-8))");
    match vm.eval_source(&source).and_then(|v| v.bytes().map(|b| String::from_utf8_lossy(b).into_owned())) {
        Ok(text) => text,
        Err(error) => format!("VM error: {error}"),
    }
}

fn compare(vm: &mut Vm, cases: &str) {
    let mut failures = vec![];
    for expression in cases.lines().filter(|line| !line.is_empty()) {
        let (expected, actual) = (oracle(expression), romacs(vm, expression));
        if expected != actual { failures.push(format!("{expression}\n  GNU:    {expected}\n  Romacs: {actual}")); }
    }
    assert!(failures.is_empty(), "{} mismatches:\n{}", failures.len(), failures.join("\n"));
}

#[test]
fn window_el_fits_side_windows_as_pinned_gnu() {
    compare(&mut gnu_ert_vm::bootstrapped(), CONSUMERS);
}

/// keymap-popup shows its popup in a bottom side window and fits it.
/// The same callers on a window-system frame with window dividers and an
/// internal border, which a batch frame never has (frame.c:5862), against
/// pinned GNU X11 on the same frame (`window_dividers.el` and .gnu).
#[test]
fn window_el_fits_windows_with_dividers_as_pinned_gnu() {
    let failures = gui_probe::probe(include_str!("window_dividers.el"), include_str!("window_dividers.gnu"),
                                    "window_el_fits_windows_with_dividers_as_pinned_gnu", |_, _| {});
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

/// A host's published layout cannot answer for the terminal frame model,
/// so without an attached host layout a displayed window refuses (the
/// hosted answers are romacs-vm-gui's measure.rs); before any layout the
/// frame is like GNU's initial one.
#[test]
fn displayed_window_refuses_after_a_host_layout() {
    let mut vm = Vm::new();
    let face = vm.display_default_face().unwrap();
    let (line, column) = romacs_layout::frame_metrics(&face).unwrap();
    vm.set_frame_geometry(column * 80, line * 24, line, column).unwrap();
    vm.eval_source(r#"(progn (set-buffer (get-buffer-create "shown")) (insert "abc") (set-window-buffer nil (current-buffer)))"#).unwrap();
    let before = vm.eval_source("(list (window-text-pixel-size) (posn-at-point 1))").unwrap().display().unwrap();
    assert_eq!(before, format!("(({} . {}) nil)", 3 * column, line));
    let snapshot = vm.frame_snapshot(column * 80, line * 24).unwrap();
    let (_, ends) = romacs_layout::layout_frame(&snapshot, 1).unwrap();
    vm.display_apply_layout(&ends).unwrap();
    for (call, name) in [("(window-text-pixel-size)", "window-text-pixel-size"), ("(buffer-text-pixel-size)", "buffer-text-pixel-size"), ("(posn-at-point 1)", "posn-at-point")] {
        let refused = vm.eval_source(&format!("(condition-case e {call} (error (car (cdr e))))")).unwrap().display().unwrap();
        assert_eq!(refused, format!("\"Romacs VM {name} in a displayed window is unsupported\""));
    }
    assert_eq!(vm.eval_source("(condition-case e (window-text-pixel-size 'w) (error e))").unwrap().display().unwrap(), "(wrong-type-argument window-live-p w)");
}
