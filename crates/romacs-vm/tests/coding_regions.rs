//! `decode-coding-region' and `encode-coding-region' (coding.c
//! `code_convert_region`) against the pinned GNU, and how much Lisp one runs.
#[path = "support/gnu_batch.rs"]
mod gnu_batch;
use romacs_vm::Vm;

const SETUP: &str = r#"
(define-coding-system-internal 'coding-region-utf8 85 'utf-8 nil t nil nil nil nil 0 nil nil 'unix nil)
(define-coding-system-internal 'coding-region-raw 82 'raw-text nil t nil nil nil nil 0 t nil 'unix)
(defun coding-region-probe (text from to body)
  "BODY's value in a buffer of TEXT, with what the change did around FROM..TO."
  (let ((buffer (get-buffer-create "coding-region")) (log nil))
    (unwind-protect
        (save-current-buffer
          (set-buffer buffer)
          (setq buffer-undo-list t last-coding-system-used 'unset)
          (insert text)
          (let ((markers (list (copy-marker from) (copy-marker from t) (copy-marker (1+ from))
                               (copy-marker to) (copy-marker to t) (copy-marker (point-max)))))
            (set (make-local-variable 'before-change-functions)
                 (list (lambda (b e) (setq log (cons (list 'before b e) log)))))
            (set (make-local-variable 'after-change-functions)
                 (list (lambda (b e l) (setq log (cons (list 'after b e l) log)))))
            (let ((value (condition-case e (funcall body) (error (list 'signal (car e))))))
              (let ((places nil))
                (while markers
                  (setq places (cons (marker-position (car markers)) places) markers (cdr markers)))
                (list value (vconcat (buffer-string)) (point) (nreverse places)
                      (nreverse log) deactivate-mark last-coding-system-used)))))
      (kill-buffer buffer))))
"#;

const RAW: &str = "(string-to-multibyte (unibyte-string 97 98 195 169 99 100 206 187 101 102))";

/// The calls a form enters when run COUNT times, less the loop's own.
fn calls(vm: &mut Vm, form: &str, count: usize) -> usize {
    let mut run = |body: &str| {
        let before = vm.calls_entered();
        vm.eval_source(&format!("(let ((n {count})) (while (> n 0) {body} (setq n (1- n))))")).unwrap();
        vm.calls_entered() - before
    };
    let empty = run("nil");
    run(form) - empty
}

/// dired decodes every listed line in place. With no hook to run that is
/// two calls, the primitive and the replacement it makes, and no Lisp
/// function: the Lisp version made a change group, an insertion and a
/// deletion of each.
#[test]
fn a_region_conversion_runs_no_lisp() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.eval_source(SETUP).unwrap();
    vm.eval_source(&format!("(progn (set-buffer (get-buffer-create \"coding-calls\")) (setq buffer-undo-list t) (insert {RAW}))")).unwrap();
    for form in ["(decode-coding-region 3 5 'coding-region-utf8)", "(encode-coding-region 3 4 'coding-region-utf8)",
                 "(decode-coding-region 1 2 nil)"] {
        assert_eq!(calls(&mut vm, form, 100), 200, "{form}");
    }
    assert_eq!(calls(&mut vm, "(decode-coding-region 1 2 'coding-region-utf8 t)", 100), 100);
}
