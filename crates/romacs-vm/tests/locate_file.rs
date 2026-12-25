use romacs_vm::Vm;
include!("support/eval.rs");
#[path = "support/own_test.rs"]
mod own_test;

#[test]
fn locate_file_searches_paths_and_suffixes_without_loading() {
    let root = std::env::temp_dir().join(format!("romacs-locate-file-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    for dir in ["first", "second", "first/directory.el"] {
        std::fs::create_dir_all(root.join(dir)).unwrap();
    }
    for file in ["first/library.el", "first/library.elc", "second/library.elc", "first/plain"] {
        std::fs::write(root.join(file), "(error \"must not load\")").unwrap();
    }
    let mut vm = Vm::new();
    vm.eval_source(&format!("(setq default-directory {:?})", format!("{}/", root.join("first").display()))).unwrap();
    let cases = [
        ("(locate-file-internal \"library\" '(\"first\" \"second\") '(\".el\" \".elc\"))".to_owned(), None),
        ("(locate-file-internal \"plain\" nil)".to_owned(), Some(root.join("first/plain"))),
        ("(locate-file-internal \"library\" '(nil) '(\".elc\" \".el\"))".to_owned(), Some(root.join("first/library.elc"))),
        (format!("(locate-file-internal \"library\" '({:?} {:?}) '(\".el\" \".elc\"))", root.join("first").display().to_string(), root.join("second").display().to_string()), Some(root.join("first/library.el"))),
        ("(funcall 'locate-file-internal \"plain\" '(nil))".to_owned(), Some(root.join("first/plain"))),
        ("(locate-file-internal \"plain\" '(nil 1))".to_owned(), Some(root.join("first/plain"))),
        ("(locate-file-internal \"directory\" '(nil) '(\".el\"))".to_owned(), None),
        ("(locate-file-internal \"absent\" '(nil))".to_owned(), None),
        (format!("(locate-file-internal {:?} nil)", root.join("first/./plain").display().to_string()), Some(root.join("first/./plain"))),
    ];
    for (source, path) in cases {
        let expected = path.map_or_else(|| "nil".to_owned(), |p| format!("{:?}", p.display().to_string()));
        let actual = eval_display(&mut vm, &source);
        assert_eq!(actual, Ok(expected), "locate-file readable search: {source}");
    }
    std::fs::remove_dir_all(root).unwrap();
}

/// files.el defines `locate-file`; the VM alone has none.
#[test]
fn locate_file_is_not_a_primitive() {
    let mut vm = Vm::new();
    assert_eq!(vm.eval_source("(fboundp 'locate-file)").unwrap().display().unwrap(), "nil");
}

#[test]
fn locate_file_reaches_the_last_candidate_after_long_miss_runs() {
    if !own_test::alone(module_path!(), "locate_file_reaches_the_last_candidate_after_long_miss_runs") { return; }
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir(dir.path().join("empty")).unwrap();
    let target = dir.path().join("lib.el");
    std::fs::write(&target, "").unwrap();
    let mut vm = Vm::new();
    let source = format!(r#"(let ((root {:?}) (file-name-handler-alist nil))
        (list (locate-file-internal "lib" (append (make-list 65536 (concat root "/empty")) (list root)) '(".el"))
              (locate-file-internal "lib" (list root) (append (make-list 8192 ".miss") '(".el")))))"#, dir.path());
    assert_eq!(eval_display(&mut vm, &source), Ok(format!("({target:?} {target:?})")));
}

#[test]
fn locate_file_stops_at_dotted_and_circular_ends() {
    let mut vm = Vm::new();
    let source = r#"(let ((roots (list "/a" "/b")) (suffixes (list ".x" ".y")) seen)
        (setcdr (cdr roots) roots)
        (setcdr (cdr suffixes) suffixes)
        (locate-file-internal "lib" roots suffixes (lambda (f) (setq seen (cons f seen)) nil))
        (locate-file-internal "lib" '("/c" . ignored) '(".z" . ignored) (lambda (f) (setq seen (cons f seen)) nil))
        seen)"#;
    assert_eq!(eval_display(&mut vm, source).as_deref(),
        Ok(r#"("/c/lib.z" "/b/lib.y" "/b/lib.x" "/a/lib.y" "/a/lib.x")"#));
}
