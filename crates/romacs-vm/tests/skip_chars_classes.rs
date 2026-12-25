use romacs_vm::Vm;

/// A set of many `[:` with no `:]` anywhere parses in one pass: once one
/// finds no `:]`, every later one is two ordinary characters at once. Read
/// as before it would search the rest of the set from each, 4e10 steps here.
#[test]
fn many_unclosed_class_openers_parse_in_one_pass() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let start = std::time::Instant::now();
    let moved = vm.eval_source(r#"(with-temp-buffer (insert "[:[:ab:") (goto-char 1)
                                    (skip-chars-forward (concat (apply #'concat (make-list 200000 "[:")) "a")))"#)
        .unwrap().display().unwrap();
    assert_eq!(moved, "5");
    assert!(start.elapsed() < std::time::Duration::from_secs(5), "{:?}", start.elapsed());
}
