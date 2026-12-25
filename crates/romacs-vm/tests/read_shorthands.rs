//! Symbol shorthands (lread.c `oblookup_considering_shorthand`): the reader
//! renames a symbol whose name starts with a SHORTHAND of
//! `read-symbol-shorthands` to its LONGHAND, the first matching pair
//! winning; `#_` and names made only of `^*+-/<=>_|` are exempt. `load`
//! binds the variable for each source file to what
//! `hack-read-symbol-shorthands-function` finds in it (mule.el
//! load-with-code-conversion), so a file's shorthands end with the file.
use romacs_vm::Vm;

const FIXTURE: &str = ";;; shf.el --- -*- lexical-binding: t -*-
(defvar shf-x 1)
(defun shf-get () shf-x)
(setq shorthand-fixture-result
      (list (shf-get) (boundp 'shorthand-fixture-x) (boundp 'shf-x) '#_shf-raw
            (fboundp 'shorthand-fixture-get) 'shf-- read-symbol-shorthands))
;; Local Variables:
;; read-symbol-shorthands: ((\"shf-\" . \"shorthand-fixture-\"))
;; End:
";

/// Before mule.el defines `hack-read-symbol-shorthands-function` (early
/// loadup), a file that names the variable loads with no shorthands.
#[test]
fn load_without_the_hook_function_reads_names_as_written() {
    let dir = std::env::temp_dir().join(format!("read-shorthands-early-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let file = dir.join("shf.el");
    std::fs::write(&file, FIXTURE).unwrap();
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.load_file(&file).unwrap();
    let mine = vm.eval_source("(list (boundp 'shf-x) (fboundp 'shf-get) (boundp 'shorthand-fixture-x))").unwrap().display().unwrap();
    std::fs::remove_dir_all(&dir).unwrap();
    assert_eq!(mine, "(t t nil)");
}
