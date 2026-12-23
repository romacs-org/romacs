use super::*;
use crate::evaluator::on_evaluator;

/// LIBRARY's file in this checkout's runtime tree, found as `load` finds it.
fn tree_library(library: &str) -> PathBuf {
    let dir = crate::startup::lisp_dir();
    crate::lisp_layout::locate(&crate::lisp_layout::own_load_path(&dir).unwrap(), library).unwrap()
}

#[test]
fn a_nested_file_is_named_from_the_lisp_directory() {
    let lisp = Path::new("/usr/share/romacs/lisp");
    assert_eq!(nested_name("/usr/share/romacs/lisp/elisp/pcase.el", lisp), "elisp/pcase.el");
    assert_eq!(nested_name("/usr/share/romacs/lisp/elisp/test/romacs-test.el", lisp), "elisp/test/romacs-test.el");
    assert_eq!(nested_name("/home/u/.emacs.d/init.el", lisp), "/home/u/.emacs.d/init.el");
}

#[test]
fn definition_spans_do_not_interpret_dynamic_loads() {
    let source = "(defun example (file) (load file))\n(defvar example-format (lambda (x) x))";
    let spans = form_spans(source).unwrap();
    assert_eq!(spans.len(), 2);
    assert_eq!(&source[spans[0].0..spans[0].1], "(defun example (file) (load file))");
    assert!(load_sites(source).unwrap_err().contains("without a literal file name"));
}

#[test]
fn load_sites_character_escapes_preserve_form_boundaries() {
    for literal in [r"?\n", r"?\s", r"?\(", r"?\)", r#"?\""#, r"?\\",
                    r"?\C-m", r"?\C-\(", r"?\M-\^@", r"?\^H", r"?\λ", "?λ"] {
        let form = format!("(setq c {literal})");
        let source = format!("{form}\n(load \"after\")");
        let (spans, sites) = load_sites(&source).unwrap_or_else(|error| panic!("{literal}: {error}"));
        assert_eq!(spans, [(0, form.len(), 1), (form.len() + 1, source.len(), 2)], "{literal}");
        assert_eq!(sites.len(), 1, "{literal}");
        assert_eq!((sites[0].name.as_str(), sites[0].form, sites[0].line), ("after", 1, 2));
    }
}

#[test]
fn load_sites_scans_unmodified_simple_el() {
    let source = std::fs::read_to_string(tree_library("simple")).unwrap();
    let (spans, _) = load_sites(&source).unwrap();
    for name in ["move-beginning-of-line", "move-end-of-line"] {
        let prefix = format!("(defun {name} ");
        assert_eq!(spans.iter().filter(|&&(start, end, _)| source[start..end].starts_with(&prefix)).count(), 1, "{name}");
    }
    assert_eq!(&source[spans.last().unwrap().0..spans.last().unwrap().1], "(provide 'simple)");
}

#[test]
fn load_sites_skip_strings_comments_and_characters() {
    let src = r#"
;; (load "commented")
(setq a "(load \"in-string\")")
(setq c ?\( d ?\" e ?\C-\( f ?;)
(load "one")
(if (featurep 'x)
    (progn (load "two" t) (message "x")))
(condition-case nil (load "three") (file-error (load "four.el")))
(setq unload 1 reload (overload "no"))
"#;
    let (spans, sites) = load_sites(src).unwrap();
    assert_eq!(spans.len(), 6);
    let names: Vec<_> = sites.iter().map(|s| (s.name.as_str(), s.form, s.line)).collect();
    assert_eq!(names, [("one", 2, 5), ("two", 3, 7), ("three", 4, 8), ("four.el", 4, 8)]);
    let form = &src[spans[4].0..spans[4].1];
    let inside: Vec<_> = sites.iter().filter(|s| s.form == 4).cloned().collect();
    assert_eq!(rewrite(form, spans[4].0, &inside),
               r#"(condition-case nil (romacs-loadup--load 3 "three") (file-error (romacs-loadup--load 4 "four.el")))"#);
}

/// The deviation and the regime, on files whose behaviour is known:
/// a failing FORM ends its FILE (GNU's readevalloop), a failing load SITE
/// does not end the drive (Romacs's deviation), a false condition never
/// calls its site, and loadup's own `file-error` handler still runs.
#[test]
fn failed_form_ends_its_file_but_not_the_drive() {
    let dir = std::env::temp_dir().join(format!("romacs-loadup-drive-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    for (file, text) in [
        ("loadup.el", r#";;; -*- lexical-binding: t -*-
(load "a")
(load "b")
(load "c")
(if (featurep 'no-such-feature) (load "d"))
(condition-case nil (load "missing") (file-error (load "e.el")))
(setq loadup-tail (list 'after (car 1)))
(load "f")
"#),
        ("a.el", "(setq a-1 t)\n(setq a-2 t)\n"),
        ("b.el", "(setq b-1 t)\n(car 1)\n(setq b-3 t)\n"),
        ("c.el", "(setq c-1 t)\n"),
        ("d.el", "(setq d-1 t)\n"),
        ("e.el", "(setq e-1 t)\n"),
        ("f.el", "(setq f-1 t)\n"),
    ] { std::fs::write(dir.join(file), text).unwrap(); }
    let (report, vars) = on_evaluator(move || {
        let mut vm = Vm::new();
        vm.set_collection_floor(1);
        let report = drive_bootstrap(&mut vm, &dir.join("loadup.el"), std::slice::from_ref(&dir)).unwrap();
        let v = vm.eval_source("(list (boundp 'a-2) (boundp 'b-1) (boundp 'b-3) (boundp 'c-1) (boundp 'd-1) (boundp 'e-1) (boundp 'f-1))").unwrap();
        (report, v.display().unwrap())
    });
    // b's third form never ran: the file stopped at form 2, as GNU's would.
    assert_eq!(vars, "(t t nil t nil t t)", "{}", report.table());
    let outcomes: Vec<(&str, &Outcome)> = report.rows.iter().map(|r| (r.site.name.as_str(), &r.outcome)).collect();
    assert!(matches!(outcomes[0], ("a", Outcome::Complete { forms: 2 })), "{outcomes:?}");
    assert!(matches!(outcomes[1], ("b", Outcome::Partial { forms: 1, failed: 2, line: 2, total: Total::Forms(3), .. })), "{outcomes:?}");
    assert!(matches!(outcomes[2], ("c", Outcome::Complete { forms: 1 })), "{outcomes:?}");
    assert!(matches!(outcomes[3], ("d", Outcome::NotReached { .. })), "{outcomes:?}");
    assert!(matches!(outcomes[4], ("missing", Outcome::Missing { .. })), "{outcomes:?}");
    assert!(matches!(outcomes[5], ("e.el", Outcome::Complete { forms: 1 })), "{outcomes:?}");
    assert!(matches!(outcomes[6], ("f", Outcome::Complete { forms: 1 })), "{outcomes:?}");
    assert_eq!(report.form_failures.iter().map(|f| f.form).collect::<Vec<_>>(), [5]);
    assert_eq!(report.gnu_would_stop().as_deref(), Some("load site 2 \"b\" (loadup.el line 3)"));
    assert_eq!((report.complete(), report.partial(), report.missing(), report.not_reached()), (4, 1, 1, 1));
}

/// The outcome reported for the one load site, of the library `a`, of a
/// file of FORMS, in which the variable `a' names that library's file.
fn outcome_of(forms: &str) -> Outcome {
    let dir = tempfile::tempdir().unwrap();
    let library = dir.path().join("a.el");
    std::fs::write(&library, "(setq a-1 t)\n").unwrap();
    let source = format!(";;; -*- lexical-binding: t -*-\n(defalias 'again #'(lambda () (load \"a\")))\n(setq a {library:?})\n{forms}\n");
    std::fs::write(dir.path().join("loadup.el"), source).unwrap();
    let root = dir.path().to_owned();
    on_evaluator(move || {
        let mut vm = Vm::new();
        drive_bootstrap(&mut vm, &root.join("loadup.el"), std::slice::from_ref(&root)).unwrap().rows.remove(0).outcome
    })
}

/// A site called again is reported by the file its last call found, with the
/// forms that ran, though another call in the same form found none.
#[test]
fn a_site_called_again_is_reported_once() {
    let gone = outcome_of("(again)\n(delete-file a)\n(again)");
    assert!(matches!(gone, Outcome::Missing { .. }), "{gone:?}");
    for forms in ["(again)\n(again)", "(progn (condition-case nil (let ((load-path nil)) (again)) (error nil)) (again))"] {
        let outcome = outcome_of(forms);
        assert!(matches!(outcome, Outcome::Complete { forms: 1 }), "{forms}: {outcome:?}");
    }
}

/// `load-path` as strings, read through `nth` (no GNU list function is
/// assumed to work after a partial loadup).
fn load_path_of(vm: &mut Vm) -> Vec<String> {
    let n: usize = vm.eval_source("(length load-path)").unwrap().display().unwrap().parse().unwrap();
    (0..n).map(|i| {
        let v = vm.eval_source(&format!("(nth {i} load-path)")).unwrap();
        serde_json::from_str::<String>(&v.display().unwrap()).unwrap()
    }).collect()
}

/// The chain leaves the load path its runtime tree's layout declares.  A
/// library is found by name in its directory; an input method of quail/
/// only through its parent, as GNU -Q finds leim/quail/'s.
#[test]
fn loadup_keeps_the_runtime_trees_declared_load_path() {
    let dir = crate::startup::lisp_root(&crate::startup::lisp_dir()).unwrap();
    let (found, path) = on_evaluator(|| {
        let (mut vm, _) = crate::test_world::chain(crate::test_world::Boot::LOADUP);
        let found = ["org", "calendar", "xterm", "latin-pre", "quail/latin-pre"].map(|library| {
            vm.eval_source(&format!("(locate-file-internal {library:?} load-path '(\".elc\" \".el\"))")).unwrap().display().unwrap()
        });
        (found, load_path_of(&mut vm))
    });
    let quoted = |rel: &str| format!("{:?}", dir.join(rel).to_string_lossy());
    assert_eq!(found, [quoted("org/org.el"), quoted("calendar/calendar.el"), "nil".into(), "nil".into(),
                       quoted("international/quail/latin-pre.el")], "{path:?}");
    let declared: Vec<String> = crate::startup::bundled_load_path(&dir).unwrap().iter()
        .map(|p| p.to_string_lossy().into_owned()).collect();
    assert_eq!(path, declared, "load-path after the chain is the runtime tree's");
}

/// The text `update-subdirs` writes around its `$subdirs` string.
fn subdirs_el_text(list: &str) -> String {
format!(";; In load-path, after this directory should come  -*- lexical-binding: t -*-\n;; certain of its subdirectories.  Here we specify them.\n(normal-top-level-add-to-load-path '({list}))\n;; Local Variables:\n;; version-control: never\n;; no-byte-compile: t\n;; no-update-autoloads: t\n;; End:\n")
}

/// A fixture on which GNU's own `build-aux/update-subdirs` (pin
/// 45b0f7699df, `LC_ALL=C`) wrote `lisp/subdirs.el` and `lisp/b/subdirs.el`
/// and nothing else; the expected texts are its output, byte for byte.
fn subdirs_fixture(name: &str) -> PathBuf {
    let root = std::env::temp_dir().join(format!("romacs-subdirs-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    let lisp = root.join("lisp");
    for d in ["obsolete", "term", "RCS", "CVS", "Old", "=x", "x~", "a.orig", "b.rej", "foo.el", "foo.elc", ".hidden",
              "alpha", "mh-e", "zeta", "empty", "b/c", "cedet/semantic", "leim/quail"] {
        std::fs::create_dir_all(lisp.join(d)).unwrap();
    }
    std::fs::write(lisp.join("zfile"), "").unwrap();
    std::os::unix::fs::symlink(lisp.join("alpha"), lisp.join("link")).unwrap();
    lisp.canonicalize().unwrap()
}

/// C-locale glob order is byte order, not case-folded or punctuation-ignored
/// collation. Prepending each name reverses that order in `subdirs.el`.
#[test]
fn update_subdirs_uses_c_locale_byte_order() {
    let dir = std::env::temp_dir().join(format!("romacs-subdirs-c-order-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    for name in ["Zed", "abc", "a-c", "ab"] {
        std::fs::create_dir_all(dir.join(name)).unwrap();
    }
    let actual = update_subdirs(&dir).unwrap();
    std::fs::remove_dir_all(&dir).unwrap();
    assert_eq!(actual, SubdirsEl::File {
        list: "\"abc\" \"ab\" \"a-c\" \"Zed\" ".into(),
        names: vec!["abc".into(), "ab".into(), "a-c".into(), "Zed".into()],
    }, "C-locale byte order must determine subdirs text and load-path precedence");
}

#[test]
fn update_subdirs_writes_what_gnus_script_writes() {
    let lisp = subdirs_fixture("script");
    let text = |dir: &Path| match update_subdirs(dir).unwrap() {
        SubdirsEl::File { list, .. } => Some(subdirs_el_text(&list)),
        SubdirsEl::None => None,
        other @ SubdirsEl::Unsupported(_) => panic!("{other:?}"),
    };
    let line3 = |t: String| t.lines().nth(2).unwrap().to_owned();
    assert_eq!(text(&lisp).map(line3).as_deref(),
               Some(r#"(normal-top-level-add-to-load-path '("zeta" "mh-e" "link" "leim" "empty" "cedet" "b" "alpha"  "obsolete"))"#));
    assert_eq!(text(&lisp.join("b")).map(line3).as_deref(), Some(r#"(normal-top-level-add-to-load-path '("c" ))"#));
    assert_eq!(text(&lisp.join("empty")), None);
    // The script would write one in cedet/, but GNU's Makefile never runs it there.
    assert_eq!(update_subdirs(&lisp.join("cedet")).unwrap(), SubdirsEl::File { list: "\"semantic\" ".into(), names: vec!["semantic".into()] });
    assert_eq!((gnu_subdirs_el(&lisp, &lisp.join("cedet")), gnu_subdirs_el(&lisp, &lisp.join("leim"))), (SubdirsEl::None, SubdirsEl::None));
    assert_eq!(gnu_subdirs_el(&lisp, &lisp.parent().unwrap().join("elsewhere")), SubdirsEl::None);
    std::fs::remove_dir_all(lisp.parent().unwrap()).unwrap();
}

/// GNU 32.0.50's own loop and `normal-top-level-add-to-load-path`, run
/// with `load-path` (b lisp alpha) over the fixture's script-written
/// files, left `b b/c b/c . zeta mh-e link leim empty cedet b alpha
/// obsolete alpha`: b/c twice (the second `b` splices after the FIRST),
/// spliced entries visited in turn, and no file outside lisp/.
#[test]
fn apply_subdirs_splices_as_gnus_startup_loop_does() {
    let lisp = subdirs_fixture("splice");
    let at = |rel: &str| if rel == "." { lisp.to_string_lossy().into_owned() } else { lisp.join(rel).to_string_lossy().into_owned() };
    let (path, applied, skipped) = apply_subdirs(vec![at("b"), at("."), at("alpha")], &lisp);
    assert!(skipped.is_empty(), "{skipped:?}");
    let gnu: Vec<String> = "b b/c b/c . zeta mh-e link leim empty cedet b alpha obsolete alpha".split(' ').map(at).collect();
    assert_eq!(path, gnu);
    assert_eq!(applied, [at("b"), at("."), at("b")]);
    // Absent parent: GNU's loop stops at the last element and splices after it.
    let mut tail = vec!["/x".to_owned(), "/y".to_owned()];
    assert_eq!(add_to_load_path(&mut tail, "/z/", &["d".to_owned()]), Some(1));
    assert_eq!(tail, ["/x", "/y", "/z/d"]);
    assert_eq!(add_to_load_path(&mut vec![], "/z", &["d".to_owned()]), None);
    std::fs::remove_dir_all(lisp.parent().unwrap()).unwrap();
}

/// Symlinked directories: GNU's Makefile finds directories with `find
/// -type d` (lisp/Makefile.in:121), which does not follow symlinks, so a
/// file exists behind `alias -> cedet` only if one exists in `cedet`
/// (none: excluded), and behind `balias -> b` it is b's. GNU 32.0.50,
/// files written by the script on that `find` set minus cedet%/leim%,
/// then startup.el's loop from `(lisp)`: `. cedet balias balias/c b b/c
/// alias`, and bare `analyze` (in cedet/semantic/) unfindable.
#[test]
fn apply_subdirs_follows_gnus_build_through_symlinks() {
    let root = std::env::temp_dir().join(format!("romacs-subdirs-links-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(root.join("lisp/b/c")).unwrap();
    std::fs::create_dir_all(root.join("lisp/cedet/semantic")).unwrap();
    std::os::unix::fs::symlink("cedet", root.join("lisp/alias")).unwrap();
    std::os::unix::fs::symlink("b", root.join("lisp/balias")).unwrap();
    let lisp = root.join("lisp").canonicalize().unwrap();
    let at = |rel: &str| if rel == "." { lisp.to_string_lossy().into_owned() } else { lisp.join(rel).to_string_lossy().into_owned() };
    let (path, _, _) = apply_subdirs(vec![at(".")], &lisp);
    std::fs::remove_dir_all(&root).unwrap();
    let gnu: Vec<String> = ". cedet balias balias/c b b/c alias".split(' ').map(at).collect();
    assert_eq!(path, gnu, "a symlinked directory is not GNU's build-time directory set");
}

/// Outside `portable`'s domain GNU does what the port does not model. On
/// script-written files GNU 32.0.50 added `/root` for a directory `~root`
/// and `<lisp>/az` for `a\z`, read a `"` in a name as the end of the
/// string and so applied NOTHING of that file, and keeps non-UTF-8 bytes;
/// lisp/Makefile.in word-splits a path with whitespace, so no file is
/// written there. The port applies none of such a directory's file and
/// reports it: never a directory GNU would not add, never a silent omission.
#[test]
fn apply_subdirs_applies_nothing_outside_its_domain_and_says_so() {
    use std::os::unix::ffi::OsStrExt;
    let root = std::env::temp_dir().join(format!("romacs-subdirs-names-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    let mut cases: Vec<(&str, &[&[u8]])> = vec![
        ("rewritten", &[b"ok", b"~root", b"a\\z"]),
        ("quote", &[b"ok", b"q\"x"]),
        ("space", &[b"ok", b"has space/child"]),
    ];
    // APFS refuses a name that is not UTF-8 (EILSEQ), so on macOS no
    // directory can have one.
    if cfg!(not(target_os = "macos")) {
        cases.insert(2, ("bytes", &[b"ok", b"bad\xff"]));
    }
    let mut results = vec![];
    for (case, dirs) in cases {
        let lisp = root.join(case).join("lisp");
        for d in dirs { std::fs::create_dir_all(lisp.join(std::ffi::OsStr::from_bytes(d))).unwrap(); }
        let lisp = lisp.canonicalize().unwrap();
        let top = lisp.to_string_lossy().into_owned();
        let (path, applied, skipped) = apply_subdirs(vec![top.clone()], &lisp);
        results.push((case, path == [top.clone()], applied.is_empty(), skipped.iter().map(|(d, why)| (d == &top, why.clone())).collect::<Vec<_>>()));
    }
    // The space case's inner path, reached as a load-path entry itself.
    let lisp = root.join("space/lisp").canonicalize().unwrap();
    let inner = lisp.join("has space").to_string_lossy().into_owned();
    let (path, _, skipped) = apply_subdirs(vec![lisp.to_string_lossy().into_owned(), inner.clone()], &lisp);
    std::fs::remove_dir_all(&root).unwrap();
    for (case, unchanged, none_applied, skipped) in &results {
        assert!(*unchanged && *none_applied, "{case}: a directory outside the domain reached load-path: {results:?}");
        assert_eq!(skipped.len(), 1, "{case}: not reported: {results:?}");
        assert!(skipped[0].0 && skipped[0].1.starts_with("subdirectory names outside the reproduced domain: "), "{case}: {skipped:?}");
    }
    assert_eq!(results[0].3[0].1, "subdirectory names outside the reproduced domain: a\\z, ~root");
    assert_eq!(path.len(), 2, "{path:?}");
    assert_eq!(skipped.last().map(|s| (s.0.as_str(), s.1.as_str())), Some((inner.as_str(), "directory has space is outside the reproduced domain")));
}

/// The text scan finds exactly the `load` calls GNU's reader would: count
/// them structurally in the VM's own read of each top-level form of this
/// tree's loadup.el, and check every span reads as one whole form.
#[test]
fn load_sites_agree_with_the_reader_on_loadup_el() {
    let text = std::fs::read_to_string(tree_library("loadup")).unwrap();
    let (spans, sites) = load_sites(&text).unwrap();
    let counts = on_evaluator(move || {
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        vm.eval_source("(defun romacs-count-loads (f) (if (consp f) (+ (if (eq (car f) 'load) 1 0) (romacs-count-loads (car f)) (romacs-count-loads (cdr f))) 0))").unwrap();
        spans.iter().map(|&(start, end, _)| {
            let form = &text[start..end];
            let (_, used) = vm.read_source(form).unwrap().unwrap();
            assert_eq!(used, form.len(), "span is not one form: {form}");
            let v = vm.eval_source(&format!("(romacs-count-loads (quote {form}))")).unwrap();
            v.display().unwrap().parse::<usize>().unwrap()
        }).collect::<Vec<_>>()
    });
    let per_form: Vec<usize> = (0..counts.len()).map(|k| sites.iter().filter(|s| s.form == k).count()).collect();
    assert_eq!(per_form, counts);
    assert!(sites.len() > 100, "{}", sites.len());
}

#[test]
fn malformed_loadup_reports_the_scanner_position() {
    for (source, message) in [
        ("(progn\n (load file))", "loadup.el line 2: load site without a literal file name"),
        ("(setq a 1)\n)", "loadup.el line 2: unbalanced )"),
        ("(load \"a\")\n(atom", "loadup.el: unbalanced ("),
        ("(progn \"a\nb\")\nword", "loadup.el line 3: top-level atom"),
        ("; comment\n\"word\"", "loadup.el line 2: top-level string"),
    ] {
        assert_eq!(load_sites(source).unwrap_err(), message);
    }
}
