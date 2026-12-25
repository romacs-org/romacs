use romacs_vm::Vm;
#[path = "support/lisp_path.rs"]
mod lisp_path;
#[path = "support/load_steps.rs"]
mod load_steps;
use lisp_path::{library, load_path};
use load_steps::{assert_file_completed, assert_file_stopped_at};

#[test]
fn indirect_function_keeps_macro_descriptors() {
    let mut vm = Vm::new();
    let value = vm.eval_source("(defmacro boot-indirect (x) (list '+ x 2))
        (defalias 'boot-indirect-copy (indirect-function 'boot-indirect))
        (boot-indirect-copy 40)").unwrap();
    assert_eq!(value.display().unwrap(), "42");
}

#[test]
fn fset_keeps_macro_descriptors() {
    let mut vm = Vm::new();
    let value = vm.eval_source("(defmacro boot-fset (x) (list '+ x 2))
        (fset 'boot-fset-copy (symbol-function 'boot-fset))
        (condition-case e (boot-fset-copy 40) (error 'lost-macro))").unwrap();
    assert_eq!(value.display().unwrap(), "42");
    vm.collect_garbage();
    let value = vm.eval_source("(fset 'boot-fset-copy (lambda (x) (- x 2))) (boot-fset-copy 40)").unwrap();
    assert_eq!(value.display().unwrap(), "38");
}

#[test]
fn vectorp_recognizes_only_ordinary_vectors() {
    let mut vm = Vm::new();
    let value = vm.eval_source("(list (vectorp []) (vectorp [1 nil]) (vectorp nil) (vectorp '(1)) (vectorp \"a\") (vectorp 1))").unwrap();
    assert_eq!(value.display().unwrap(), "(t t nil nil nil nil)");
}

#[test]
fn symbol_function_keeps_macro_aliases_expandable() {
    let mut vm = Vm::new();
    let value = vm.eval_source("(defmacro boot-macro (x) (list '+ x 2))
        (defalias 'boot-macro-copy (symbol-function 'boot-macro))
        (boot-macro-copy 40)").unwrap();
    assert_eq!(value.display().unwrap(), "42");
    let value = vm.eval_source("(car (symbol-function 'boot-macro))").unwrap();
    assert_eq!(value.display().unwrap(), "macro");
}

#[test]
fn symbol_function_reads_function_cells_without_following_aliases() {
    let mut vm = Vm::new();
    let value = vm.eval_source("(defalias 'boot-alias 'car)
        (list (symbol-function 'boot-alias) (symbol-function 'boot-undefined)
              (eq (symbol-function 'car) (symbol-function 'car)))").unwrap();
    assert_eq!(value.display().unwrap(), "(car nil t)");
}

#[test]
fn use_global_map_publishes_bindings() {
    let mut vm = Vm::new();
    let value = vm.eval_source("(let ((map (make-sparse-keymap)))
        (define-key map [97] 'boot-command)
        (list (use-global-map map) (key-binding [97])))").unwrap();
    assert_eq!(value.display().unwrap(), "(nil boot-command)");
    let value = vm.eval_source("(let ((map (make-sparse-keymap)))
        (define-key map [98] 'boot-frozen-command)
        (defalias 'boot-map map) (use-global-map 'boot-map)
        (defalias 'boot-map (make-sparse-keymap)) (key-binding [98]))").unwrap();
    assert_eq!(value.display().unwrap(), "boot-frozen-command");
    vm.collect_garbage();
    let value = vm.eval_source("(key-binding [98])").unwrap();
    assert_eq!(value.display().unwrap(), "boot-frozen-command");
}

#[test]
fn make_symbol_preserves_name_and_fresh_identity() {
    let mut vm = Vm::new();
    let value = vm.eval_source("(let ((a (make-symbol \"boot-fresh\")) (b (make-symbol \"boot-fresh\")))
        (list (equal (symbol-name a) \"boot-fresh\") (eq a b) (eq a 'boot-fresh) (boundp a) (fboundp a)))").unwrap();
    assert_eq!(value.display().unwrap(), "(t nil nil nil nil)");
}

#[test]
fn numberp_recognizes_numbers_without_coercing_other_values() {
    let mut vm = Vm::new();
    let value = vm.eval_source("(list (numberp 1) (numberp 1.5) (numberp nil) (numberp \"1\") (numberp '(1)))").unwrap();
    assert_eq!(value.display().unwrap(), "(t t nil nil nil)");
}

#[test]
fn macroexp_dynamic_context_starts_bound_and_empty() {
    let mut vm = Vm::new();
    let value = vm.eval_source("(list (boundp 'macroexp--dynvars) macroexp--dynvars)").unwrap();
    assert_eq!(value.display().unwrap(), "(t nil)");
}

#[test]
fn listp_accepts_nil_and_cons_including_improper_lists() {
    let mut vm = Vm::new();
    let value = vm.eval_source("(list (listp nil) (listp '(1)) (listp '(1 . 2)) (listp []) (listp 1))").unwrap();
    assert_eq!(value.display().unwrap(), "(t t t nil nil)");
}

#[test]
fn byte_run_loads_with_existing_t3_prelude() {
    let root = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.set_load_path(&load_path(&root)).unwrap();
    vm.load_file(&library(&root, "byte-run.el")).unwrap();
}

#[test]
fn eval_and_compile_runs_source_body_once() {
    let root = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.load_file(&library(&root, "byte-run.el")).unwrap();
    let value = vm.eval_source("(defvar bootstrap-count 0) (eval-and-compile (setq bootstrap-count (1+ bootstrap-count))) bootstrap-count").unwrap();
    assert_eq!(value.display().unwrap(), "1");
}

#[test]
// GNU's own byte-run.el (restored to the pin in Phase 0): `eval-and-compile`
// evaluates BODY while it is EXPANDED and returns the value quoted
// (lisp/elisp/byte-run.el, `(list 'quote (eval (cons 'progn body) ...))`).
// GNU 32.0.50: `(macroexpand-all '(eval-and-compile (setq bt (1+ bt))))` with bt
// 0 gives `'1`, bt is 1 after expansion, evaluating the expansion gives 1 and bt
// stays 1 (VM2-BOOT1 withdrawn).
// This used to assert the opposite (deferral to execution), which held only
// because lisp/elisp/byte-run.el had been edited in place.
fn eval_and_compile_evaluates_its_body_at_expansion_as_gnu_does() {
    let root = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.load_file(&library(&root, "byte-run.el")).unwrap();
    vm.eval_source("(defvar bootstrap-timing 0)").unwrap();
    let id = vm.compile_source("(eval-and-compile (setq bootstrap-timing (1+ bootstrap-timing)))").unwrap();
    let before = vm.eval_source("bootstrap-timing").unwrap();
    assert_eq!(before.as_integer().unwrap(), 1, "GNU runs the body during expansion");
    let value = vm.execute(id).unwrap();
    assert_eq!(value.as_integer().unwrap(), 1);
    let after = vm.eval_source("bootstrap-timing").unwrap();
    assert_eq!(after.as_integer().unwrap(), 1, "GNU's expansion is a quoted value: no second run");
}

#[test]
// The bare prelude has no autoload for pcase-dolist. Once it can run
// the definition from subr.el, assert GNU's result (nil 9 (nil)) below.
fn restore_state_needs_pcase_dolist_in_the_bare_prelude() {
    let root = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
    let source = std::fs::read_to_string(library(&root, "subr.el")).unwrap();
    let definition = source.split("(defun buffer-local-restore-state").nth(1).unwrap()
        .split("(defmacro push").next().unwrap();
    assert!(definition.contains("(pcase-dolist (`(,variable ,local ,value) states)"),
        "subr.el is GNU's again; this pins GNU's definition: {definition}");
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    // `.map(|_| ())` ends the result's borrow of `vm` (master's heap boundary:
    // a returned value borrows the VM) before the next request.
    let defined = vm.eval_source(&format!("(defun buffer-local-restore-state{definition}")).map(|_| ());
    let called = defined.and_then(|()| vm.eval_source("(defvar restore-a 5) (defvar restore-b 6)
        (defvar restore-kills nil)
        (defun kill-local-variable (symbol) (setq restore-kills (cons symbol restore-kills)))
        (buffer-local-restore-state '((restore-a t . tail) atom (restore-b t 9 extra)))
        (list restore-a restore-b restore-kills)").map(|v| v.display().unwrap()));
    // A source call whose head is still undefined at reach must name
    // that head before interpreting its pattern as an argument.
    assert_eq!(called, Err("(void-function pcase-dolist)".to_owned()),
        "frontier moved: if this is GNU's (nil 9 (nil)), turn the ratchet into the GNU assertion");
}

#[test]
// Sequential byte-run, subr, macroexp and pcase complete. files.el stops at its
// first minor mode, whose expander in easy-mmode.el calls bound-and-true-p,
// a macro bindings.el defines.
fn subr_cold_frontier_is_pinned() {
    let root = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut vm = Vm::new();
    vm.record_load_steps(true);
    vm.install_lisp_prelude().unwrap();
    vm.set_load_path(&load_path(&root)).unwrap();
    let canonical = |name: &str| library(&root, name).canonicalize().unwrap().to_string_lossy().into_owned();
    for name in ["byte-run.el", "subr.el"] {
        vm.load_file(&library(&root, name)).unwrap_or_else(|error| panic!("{name}: {error}"));
    }
    let report = vm.load_report();
    let forms = ["byte-run.el", "subr.el"].map(|name| assert_file_completed(&report, &canonical(name)).len());
    assert_eq!(report["completed_forms"], forms.iter().sum::<usize>(), "subr.el loads no other file");
    assert_eq!(vm.eval_source("(fboundp 'add-hook)").unwrap().display().unwrap(), "t", "SUBR_ADD_HOOK_MISSING");
    for (name, feature) in [("macroexp.el", "macroexp"), ("pcase.el", "pcase")] {
        vm.load_file(&library(&root, name)).unwrap_or_else(|error| panic!("BOOTSTRAP_CHAIN {name}: {error}"));
        assert_file_completed(&vm.load_report(), &canonical(name));
        assert_eq!(vm.eval_source(&format!("(featurep '{feature})")).unwrap().display().unwrap(), "t", "{name}");
    }
    let error = vm.load_file(&library(&root, "files.el")).map(drop).unwrap_err();
    let report = vm.load_report();
    let failed = assert_file_stopped_at(&report, &canonical("files.el"), "(define-minor-mode auto-save-visited-mode", "(void-function bound-and-true-p)");
    assert!(error.contains(&format!(" form {}: ", failed["ordinal"])) && error.ends_with("(void-function bound-and-true-p)"), "FILES_MACRO_FRONTIER_MOVED {error}");
    // Native defgroup is a compiler form, not a callable function cell.
    assert_eq!(vm.eval_source("(fboundp 'defgroup)").unwrap().display().unwrap(), "nil", "FILES_DEFGROUP_ATTRIBUTION_CHANGED");
}

#[test]
fn defalias_macro_descriptor_expands_and_redefinition_removes_macro_status() {
    let mut vm = Vm::new();
    let value = vm.eval_source("(defalias 'bootstrap-m (cons 'macro (lambda (x) (list '+ x 2)))) (bootstrap-m 40)").unwrap();
    assert_eq!(value.display().unwrap(), "42");
    let value = vm.eval_source("(defalias 'bootstrap-m (lambda (x) (- x 2))) (bootstrap-m 40)").unwrap();
    assert_eq!(value.display().unwrap(), "38");
}
