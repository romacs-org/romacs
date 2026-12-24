//! C-g while a syntax scan has called Lisp for `syntax-table` properties.
use romacs_vm::{QuitSignal, Vm};
use std::sync::Arc;
use std::time::Duration;
include!("support/eval_or_error.rs");

/// The scan calls its propertizer muted, as errors of a mode's rules must
/// not end it; the user's C-g, pressed on another thread as a host does,
/// is no such error. It ends the scan as a quit with point and the text as
/// they were, and the next scan answers.
#[test]
fn a_scan_that_propertizes_quits_and_goes_on() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let signal = Arc::new(QuitSignal::new());
    vm.share_quit_signal(signal.clone());
    vm.enter_busy();
    let ready = eval(&mut vm, r#"(progn
      (insert "(" (make-string 100000 ?a) "$" (make-string 100000 ?a) ")")
      (setq parse-sexp-lookup-properties t slow 0 calls 0)
      (set (make-local-variable 'syntax-propertize--done) 1)
      (defalias 'internal--syntax-propertize (lambda (charpos)
        (setq calls (1+ calls))
        (let ((i 0)) (while (< i slow) (string-match "b" "ab") (setq i (1+ i))))
        (setq syntax-propertize--done (min (+ charpos 2000) (point-max)))))
      (set-buffer-modified-p nil) (goto-char 7) 'ready)"#);
    assert_eq!(ready, "ready");
    // The propertizer would run for minutes, so the press lands in it.
    let presser = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(200));
        signal.interrupt()
    });
    let ended = eval(&mut vm, "(progn (setq slow 100000000) (condition-case err (progn (scan-lists 1 1 0) 'finished) (quit err) (error (list 'error err))))");
    assert!(presser.join().unwrap(), "a busy evaluator takes the press");
    assert_eq!(ended, "(quit)");
    assert_eq!(eval(&mut vm, "(list (point) (buffer-modified-p) calls syntax-propertize--done)"), "(7 nil 1 1)");
    assert_eq!(eval(&mut vm, "(progn (setq slow 0) (list (= (scan-lists 1 1 0) (point-max)) (point)))"), "(t 7)");
}
