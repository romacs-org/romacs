//! The file compiler open-codes a call of a defsubst its own file defined
//! (lisp/elisp/compiler/romacs-compile.el, `romacs-compile--open-code`): a
//! file compiled so answers as its source does, through optional and rest
//! arguments, argument order, a closure, a docstring and a redefinition;
//! an argument named by a special variable is lexical, as GNU compiles
//! it.  A body reading a free variable the caller binds lexically is not
//! open-coded: the call still sees the global value, as GNU's inlined
//! bytecode does.  The file compiler also keeps a `save-match-data` form
//! for the compiler's native lowering, as source loading does: neither
//! calls `match-data`.
#[path = "support/compiled_store.rs"]
mod compiled_store;
#[path = "support/compiled_uses.rs"]
mod compiled_uses;
use compiled_uses::uses;
use std::path::Path;
use std::process::Command;

#[cfg(target_os = "linux")]
const CASES: &str = r#";;; -*- lexical-binding: t -*-
(defvar t-open-special 10)
(defsubst t-open-plain (x) (aref x 0))
(defsubst t-open-opt (a &optional b) (list a b))
(defsubst t-open-rest (a &rest r) (cons a r))
(defsubst t-open-special (x) (+ x t-open-special))
(defsubst t-open-free (x) (with-no-warnings (+ x t-open-undeclared)))
(defsubst t-open-order (a b) (list a b))
(defsubst t-open-shadow (t-open-special) (list t-open-special (t-open-read)))
(defun t-open-read () t-open-special)
(defsubst t-open-closure (x) (lambda () x))
(defsubst t-open-doc (x) "Doc." (1+ x))
(defsubst t-open-redefined (x) (* x 2))
(defsubst t-open-redefined (x) (* x 3))
(defsubst t-open-local ()
  (let ((t-open-later 42)) (list t-open-later (symbol-value 't-open-later))))
(defvar t-open-later 9)
(defun t-open-cases ()
  (let ((t-open-undeclared 100) (i 0))
    (list (t-open-plain [7 8]) (t-open-opt 1) (t-open-opt 1 2) (t-open-rest 1) (t-open-rest 1 2 3)
          (let ((t-open-special 1)) (t-open-special 1))
          (t-open-free 1)
          (t-open-order (setq i (1+ i)) (setq i (* i 10)))
          (t-open-shadow 5) (funcall (t-open-closure 4)) (t-open-doc 1) (t-open-redefined 2) (t-open-local))))
(set 't-open-undeclared 1000)
(provide 't-open)
"#;

const NATIVE: &str = r#";;; -*- lexical-binding: t -*-
(defun t-native-run ()
  (string-match "b" "ab")
  (save-match-data (string-match "a" "a"))
  (match-beginning 0))
(provide 't-native)
"#;

/// A batch session over ROOT's store, compiled Lisp on or off, that
/// evaluates EXPRESSION: what it prints.
fn session(root: &Path, compiled: bool, expression: &str) -> String {
    let home = root.join(if compiled { "on" } else { "off" });
    for dir in ["config", "cache", "tmp"] {
        std::fs::create_dir_all(home.join(dir)).unwrap();
    }
    let output = Command::new(env!("CARGO_BIN_EXE_romacs-vm-gui"))
        .args(["-Q", "--batch", "-L"]).arg(root.join("lib"))
        .args(["--eval", expression])
        .env_clear().env("PATH", "/usr/bin:/bin").env("HOME", &home).env("XDG_CONFIG_HOME", home.join("config"))
        .env("XDG_CACHE_HOME", home.join("cache")).env("TMPDIR", home.join("tmp")).env("LANG", "C.UTF-8")
        .env("ROMACS_COMPILED_LISP", if compiled { "on" } else { "off" }).env("ROMACS_COMPILED_LISP_STORE", root.join("store"))
        .envs(["ROMACS_RUNTIME_ROOT", "ROMACS_LISP_DIR", "LD_LIBRARY_PATH"].iter()
              .filter_map(|name| Some((name, std::env::var_os(name)?))))
        .output().unwrap();
    assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
    String::from_utf8_lossy(&output.stdout).into_owned()
}

// Linux's: world images are written from the world arena, which macOS does not have (src/world/arena.rs).
#[cfg(target_os = "linux")]
#[test]
fn an_open_coded_defsubst_answers_as_its_source() {
    let root = std::env::temp_dir().join(format!("romacs-compiled-open-code-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(root.join("lib")).unwrap();
    compiled_store::seed(&root.join("store"));
    std::fs::write(root.join("lib/t-open.el"), CASES).unwrap();
    // A sibling `.elc`: GNU would load compiled code, so Romacs does.
    std::fs::write(root.join("lib/t-open.elc"), "").unwrap();
    // In both modes the sibling .elc selects GNU compiled semantics.
    // The lexical argument is 5, while the getter sees the special's 10.
    let cases = "(progn (require 't-open) (prin1 (t-open-cases)))";
    let expected = "(7 (1 nil) (1 2) (1) (1 2 3) 2 1001 (1 10) (5 10) 4 2 6 (42 9))";
    assert_eq!(session(&root, false, cases), expected);
    assert_eq!(session(&root, true, cases), expected);
    assert!(uses(&root.join("store"), "/lib/t-open.el") > 0, "t-open.el was not run compiled");
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn a_compiled_save_match_data_is_lowered_natively_as_its_source() {
    let root = std::env::temp_dir().join(format!("romacs-compiled-native-form-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(root.join("lib")).unwrap();
    compiled_store::seed(&root.join("store"));
    std::fs::write(root.join("lib/t-native.el"), NATIVE).unwrap();
    std::fs::write(root.join("lib/t-native.elc"), "").unwrap();
    // The match data `save-match-data' saved is restored, and the save
    // is the compiler's own: `match-data' is never called.
    let native = "(progn (require 't-native) (let ((n 0)) \
                  (advice-add 'match-data :before (lambda (&rest _) (setq n (1+ n)))) \
                  (prin1 (list (t-native-run) n))))";
    assert_eq!(session(&root, false, native), "(1 0)");
    assert_eq!(session(&root, true, native), "(1 0)");
    // Where no world image can be made nothing is compiled.
    if romacs_vm::world::arena::images_possible() {
        assert!(uses(&root.join("store"), "/lib/t-native.el") > 0, "t-native.el was not run compiled");
    }
    let _ = std::fs::remove_dir_all(&root);
}
