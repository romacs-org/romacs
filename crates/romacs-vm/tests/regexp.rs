use romacs_vm::Vm;
include!("support/eval_printed.rs");

#[test]
fn binary_match_data_uses_integer_registers() {
    let mut vm = Vm::new();
    let actual = match vm.eval_source("(with-temp-buffer (set-buffer-multibyte nil) (insert \"ab\") (goto-char 1) (looking-at \"ab\") (list (match-data) (match-beginning 0) (match-end 0)))") {
        Ok(v) => v.display().unwrap(),
        Err(e) => format!("VM error: {e}"),
    };
    assert_eq!(actual, "((1 3) 1 3)", "binary match-data integers");
}

#[test]
fn cyclic_match_data_reuse_is_bounded() {
    let mut vm = Vm::new();
    let result = vm.eval_source("(progn (string-match \"a\" \"a\") (let ((r (list 0))) (setcdr r r) (condition-case e (match-data nil r) (error e))))").unwrap();
    assert_eq!(
        result.display().unwrap(),
        "(error \"Circular match-data reuse list\")",
        "bounded match-data reuse"
    );
}

#[test]
fn match_string_after_actual_compaction() {
    let mut vm = Vm::new();
    vm.set_gc_moving(true);
    vm.set_collection_floor(usize::MAX);
    vm.eval_source("(dotimes (i 80) (copy-sequence \"dead\")) (setq subject (copy-sequence \"αabcβ\")) (string-match \"\\\\(ab\\\\)c\" subject)").unwrap();
    let old = format!("{:?}", vm.eval_source("subject").unwrap());
    let before = vm.heap_stats().collections;
    vm.collect_garbage();
    let new = format!("{:?}", vm.eval_source("subject").unwrap());
    assert_ne!(old, new, "fixture must move the source string");
    assert!(vm.heap_stats().collections > before, "fixture must collect");
    vm.set_collection_floor(1);
    let actual = match vm.eval_source("(list (match-string 0 subject) (match-string 1 subject) (match-beginning 0) (match-end 0))") {
        Ok(v) => v.display().unwrap(),
        Err(e) => format!("VM error: {e}"),
    };
    assert_eq!(actual, "(\"abc\" \"ab\" 1 4)", "moving-GC match-string");
}
