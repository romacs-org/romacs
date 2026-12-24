//! `save-match-data` compiled natively (`match_save.rs`), its macro
//! defined here as subr.el defines it and marked as Romacs's own, as
//! subr.el marks it; `smd-macro` is the same macro unmarked,
//! compiled as its expansion. Against pinned GNU: the pins moved as GNU
//! moves markers, by an edit (an insertion before markers too, at the end
//! as inside), `transpose-regions` and a multibyte
//! conversion. Then what no oracle answers: unset match data, which GNU's
//! batch session never has, restores as the expansion does; and the
//! marked macro compiles to the native form.
use romacs_vm::Vm;
include!("support/eval.rs");

const PRELUDE: &str = r"(progn
(defmacro save-match-data (&rest body)
  (list 'let (list (list 'smd-saved '(match-data)))
        (list 'unwind-protect (cons 'progn body) (list 'set-match-data 'smd-saved t))))
(put 'save-match-data 'romacs-native-form (cdr (symbol-function 'save-match-data)))
(defmacro smd-macro (&rest body)
  (list 'let (list (list 'smd-saved '(match-data)))
        (list 'unwind-protect (cons 'progn body) (list 'set-match-data 'smd-saved t)))))";

fn after_unset(form: &str) -> String {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.eval_source(PRELUDE).unwrap();
    let probe = format!("(list ({form} (string-match \"q\" \"q\")) (match-data) (match-beginning 0) (match-data t))");
    eval_display(&mut vm, &probe).unwrap()
}

/// Instructions for 500 uses of FORM around a body that does nothing,
/// a buffer match's two registers saved.
#[cfg(target_os = "linux")]
fn cost(form: &str) -> i64 {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.eval_source(PRELUDE).unwrap();
    let probe = format!("(with-temp-buffer (insert \"hello world\") (goto-char 1) (re-search-forward \"wor\\\\(ld\\\\)\") \
        (let ((f (lambda () ({form} (+ 1 1))))) (funcall f) \
          (let ((a (romacs-instructions))) (let ((i 0)) (while (< i 500) (funcall f) (setq i (1+ i)))) (- (romacs-instructions) a))))");
    eval_display(&mut vm, &probe).unwrap().parse().unwrap()
}

/// The marked macro compiles as the native form, which makes no marker:
/// a use costs well under half what its expansion does.
// Linux's: it counts instructions, which macOS gives no thread (`romacs-instructions` is nil there).
#[cfg(target_os = "linux")]
#[test]
fn save_match_data_compiles_natively() {
    let (native, expanded) = (cost("save-match-data"), cost("smd-macro"));
    assert!(native * 2 < expanded, "native {native}, expanded {expanded}");
}

#[test]
fn save_match_data_restores_unset_match_data_as_its_expansion() {
    assert_eq!(after_unset("save-match-data"), after_unset("smd-macro"));
}
