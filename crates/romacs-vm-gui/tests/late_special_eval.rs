//! A `let' in a form `--eval' (so `eval', `eval-buffer', `eval-expression')
//! evaluates binds dynamically when its variable is special as the binding
//! is made, as GNU's interpreter decides at each `let' (eval.c Flet), even
//! when an earlier part of the same form made it special: a `require', an
//! `eval-buffer' or an `eval' of a `defvar' (VM2-LATE-SPECIAL1).
#[path = "../../romacs-vm/tests/support/disk_tempdir.rs"]
mod disk_tempdir;
#[path = "support/compiled_store.rs"]
mod compiled_store;
#[path = "support/compiled_uses.rs"]
mod compiled_uses;
use disk_tempdir::disk_tempdir;
use compiled_uses::uses;
use std::process::Command;

/// fixtures/late-special/late-file-test.el loaded: each `progn' makes a
/// variable special (a `require', a `defvar') and then let-binds it, and a
/// function it defines binds it later.  GNU binds dynamically loading the
/// file as source and as bytecomp compiles it (`byte-compile-file-form-progn'
/// takes each child in order, evaluating `require' and declaring `defvar' as
/// it goes); so does Romacs, loading source and through the compiled-Lisp
/// store's compile and its artifact.  late-file-early.el's function binds a
/// variable its file declares only later: dynamically where GNU interprets
/// the file, lexically where GNU loads it compiled, and Romacs alike.
#[test]
fn late_specials_in_loaded_files_bind_as_gnu() {
    let temp = disk_tempdir("late-special-files-");
    let root = temp.path().to_path_buf();
    let fixtures = std::path::Path::new(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/late-special"));
    let (source, home) = (root.join("source"), root.join("home"));
    for dir in [&source, &home.join("config"), &home.join("tmp")] { std::fs::create_dir_all(dir).unwrap(); }
    for name in ["late-file-lib.el", "late-file-test.el", "late-file-early.el"] {
        std::fs::copy(fixtures.join(name), source.join(name)).unwrap();
    }
    let probe = "(progn (require 'late-file-test) (require 'late-file-early) (prin1 (list (reverse late-file-results) late-early-result (late-early-f))))";
    compiled_store::seed(&root.join("store"));
    let run_probe = |binary: &str, dir: &std::path::Path, store: bool, probe: &str| -> String {
        let mut command = Command::new(binary);
        command.args(["-Q", "--batch", "-L"]).arg(dir).args(["--eval", probe])
            .env_clear().env("PATH", "/usr/bin:/bin").env("HOME", &home).env("XDG_CONFIG_HOME", home.join("config"))
            .env("XDG_CACHE_HOME", home.join("cache")).env("TMPDIR", home.join("tmp")).env("LANG", "C.UTF-8")
            .envs(["ROMACS_RUNTIME_ROOT", "ROMACS_LISP_DIR", "LD_LIBRARY_PATH"].iter().filter_map(|name| Some((name, std::env::var_os(name)?))));
        if store { command.env("ROMACS_COMPILED_LISP", "on").env("ROMACS_COMPILED_LISP_STORE", root.join("store")); }
        let output = command.output().unwrap();
        String::from_utf8_lossy(&output.stdout).into_owned()
    };
    let run = |binary: &str, dir: &std::path::Path, store: bool| run_probe(binary, dir, store, probe);
    // Romacs loading the source directory through the store: its answer,
    // with each file run from its artifact, not refused and read as source.
    let run_stored = || {
        let taken = || ["lib", "test", "early"].map(|name| uses(&root.join("store"), &format!("/source/late-file-{name}.el")));
        let before = taken();
        let answer = run(env!("CARGO_BIN_EXE_romacs-vm-gui"), &source, true);
        let after = taken();
        assert!(before.iter().zip(&after).all(|(before, after)| after > before), "a file was not run compiled: {before:?}, then {after:?}");
        answer
    };
    // A `load' naming the `.el' reads the source even beside an `.elc'.
    let explicit = |dir: &std::path::Path| format!("(progn (load {:?} nil t t) (prin1 (list late-early-result (late-early-f))))",
        dir.join("late-file-early.el").display().to_string());
    // A function late-file-early.el defines before its variable's `defvar'
    // binds dynamically interpreted (2) and lexically compiled (1).
    let (interpreted, compiled_answer) = ("(((require 2) (defvar 2) (later-call 3)) 2 2)", "(((require 2) (defvar 2) (later-call 3)) 1 1)");
    let romacs = env!("CARGO_BIN_EXE_romacs-vm-gui");
    // Source GNU would interpret: without a store Romacs reads it as GNU
    // does; with one it compiles the library into the store, as package.el
    // compiles a package it installs, and runs it compiled.
    assert_eq!(run(romacs, &source, false), interpreted, "Romacs loading source");
    assert_eq!(run_stored(), compiled_answer, "Romacs compiling a load-path library through a store");
    // A sibling `.elc': GNU would load compiled code.  Without a store
    // Romacs reads the source as GNU's compiled load would have it; with
    // one, the store's compile process makes the artifact, then a load runs it.
    for name in ["late-file-lib.elc", "late-file-test.elc", "late-file-early.elc"] { std::fs::write(source.join(name), "").unwrap(); }
    assert_eq!(run(romacs, &source, false), compiled_answer, "Romacs loading source GNU would load compiled");
    assert_eq!(run_probe(romacs, &source, false, &explicit(&source)), "(2 2)", "Romacs loading the .el beside an .elc");
    assert_eq!(run_probe(romacs, &source, true, &explicit(&source)), "(2 2)", "Romacs loading the .el beside an .elc and a store");
    assert_eq!(run_stored(), compiled_answer, "Romacs compiling through the store");
    assert_eq!(run_stored(), compiled_answer, "Romacs loading the store's artifact");
}
