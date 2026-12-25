//! A text whose grammar would parse it for ever, as Kotlin's does `ENDLESS`,
//! has no tree: asking is an error, once until the text changes, and frames,
//! typing and code blocks go on without one.
#[path = "support/output.rs"]
mod output;
use output::printed;
#[path = "support/evaluator.rs"]
mod evaluator;
use evaluator::on_evaluator;
#[path = "../../romacs-vm/tests/support/lisp_path.rs"]
mod lisp_path;
use lisp_path::{library, load_path};
use romacs_vm::Vm;
use std::path::Path;

/// Kotlin that parses, and for ever once a `#` stands before `ofte`.
fn kotlin(typed: &str) -> String {
    format!("\"\"{{e\nr\n{typed}ofte,\n{}", "    val a = b(c)\n".repeat(20))
}

/// A VM on Romacs's loadup chain with the bundled grammars.
fn bootstrapped() -> Vm {
    romacs_vm_gui::grammars::register();
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut vm = Vm::new();
    vm.eval_source("(setq noninteractive t)").unwrap();
    vm.set_frame_geometry(80, 25, 1, 1).unwrap();
    vm.set_load_path(&load_path(&root)).unwrap();
    vm.install_lisp_prelude().unwrap();
    vm.load_file(&library(&root, "romacs-loadup-bootstrap.el")).unwrap();
    vm.eval_source("(progn (setq treesit-extra-load-path nil) (require 'treesit) (load \"romacs-treesit\"))").unwrap();
    vm
}

/// One frame of a session; whether it left an edit to the next.
fn frame(vm: &mut Vm) -> bool {
    vm.defer_parse().unwrap();
    vm.frame_snapshot(800, 600).unwrap();
    vm.deferred_parse_done()
}

/// The frames a session shows until the parse its text is due has landed,
/// a tree or none.
fn settled(vm: &mut Vm) {
    let mut landed = false;
    for _ in 0..40_000 {
        landed |= vm.land_treesit();
        if !frame(vm) && (landed || printed(vm, "(romacs--treesit-parsing-p)") == "nil") { return; }
        std::thread::sleep(std::time::Duration::from_micros(500));
    }
    panic!("the parse never settled");
}

/// Asked, the parser answers an error that says where, and parses nothing
/// more until the text changes; a text that takes long to balance is no
/// such text.
#[test]
fn an_endless_text_is_an_error_until_it_changes() {
    on_evaluator(|| {
        let mut vm = bootstrapped();
        vm.eval_source(&format!("(progn (set-buffer (get-buffer-create \"endless\")) (insert {:?}) (treesit-parser-create 'kotlin))", kotlin("#"))).unwrap();
        let ask = "(condition-case e (treesit-node-type (treesit-buffer-root-node 'kotlin)) (error (list (car e) (buffer-name (nth 1 e)) (nth 2 e) (integerp (nth 3 e)) (nth 4 e))))";
        assert_eq!(printed(&mut vm, ask), "(treesit-parse-error \"endless\" kotlin t endless)");
        let parses = romacs_vm::treesit_parses_in_process();
        assert_eq!(printed(&mut vm, ask), "(treesit-parse-error \"endless\" kotlin t endless)");
        assert_eq!(romacs_vm::treesit_parses_in_process(), parses, "asked again, it parses again");
        vm.eval_source("(progn (goto-char (point-min)) (search-forward \"#\") (delete-char -1))").unwrap();
        assert_eq!(printed(&mut vm, ask), "\"source_file\"");
        let dense = "(with-temp-buffer (insert \"[\") (dotimes (_ 60000) (insert \"1,\")) (insert \"1]\") (treesit-parser-create 'json) (treesit-node-type (treesit-buffer-root-node)))";
        assert_eq!(printed(&mut vm, dense), "\"document\"");
    });
}

/// A session showing the text: visited so, or a `#` typed into it, its
/// frames come out, ask nothing more once the text is refused, colour what
/// they can without a tree, and take the tree's faces once it has one.
#[test]
fn frames_go_on_without_a_tree() {
    on_evaluator(|| {
        let mut vm = bootstrapped();
        vm.set_background_wake(std::sync::Arc::new(|| {}));
        for typed in [false, true] {
            vm.eval_source(&format!("(progn (require 'kotlin-ts-mode) (set-window-buffer nil (get-buffer-create \"shown\")) (set-buffer \"shown\") \
                (insert {:?}) (kotlin-ts-mode) (font-lock-mode 1) (jit-lock-register #'font-lock-fontify-region) \
                (setq-local fontification-functions '(jit-lock-function)) (goto-char (point-min)) (search-forward {:?}))",
                kotlin(if typed { "" } else { "#" }), if typed { "r\n" } else { "#" })).unwrap();
            settled(&mut vm);
            if typed {
                vm.eval_source("(let ((last-command-event ?#)) (self-insert-command 1))").unwrap();
                settled(&mut vm);
            }
            assert_eq!(printed(&mut vm, "(condition-case nil (treesit-buffer-root-node) (treesit-parse-error 'none))"), "none", "typed {typed}");
            let parses = romacs_vm::treesit_parses_in_process();
            for _ in 0..3 {
                vm.eval_source("(put-text-property (point-min) (point-max) 'line-prefix (number-to-string (random)))").unwrap();
                frame(&mut vm);
            }
            assert_eq!(romacs_vm::treesit_parses_in_process(), parses, "typed {typed}: a frame parses again");
            let keyword = "(save-excursion (goto-char (point-max)) (search-backward \"val\") (get-text-property (point) 'face))";
            assert_eq!(printed(&mut vm, keyword), "font-lock-keyword-face", "typed {typed}: without a tree");
            vm.eval_source("(delete-char -1)").unwrap();
            coloured(&mut vm);
            assert_eq!(printed(&mut vm, "(treesit-node-type (treesit-buffer-root-node))"), "\"source_file\"", "typed {typed}: the tree is back");
            assert_eq!(printed(&mut vm, keyword), "font-lock-keyword-face", "typed {typed}: from the tree");
            vm.eval_source("(kill-buffer \"shown\")").unwrap();
        }
    });
}

/// A shown buffer named NAME of TEXT in MODE, its frames settled.
fn shown(vm: &mut Vm, name: &str, text: &str, mode: &str) {
    visited(vm, name, text, mode);
    settled(vm);
}

/// The same before its first frame.
fn visited(vm: &mut Vm, name: &str, text: &str, mode: &str) {
    vm.set_background_wake(std::sync::Arc::new(|| {}));
    vm.eval_source(&format!("(progn (require 'kotlin-ts-mode) (require 'js) (set-window-buffer nil (get-buffer-create {name:?})) (set-buffer {name:?}) \
        (insert {text:?}) ({mode}) (font-lock-mode 1) (jit-lock-register #'font-lock-fontify-region) \
        (setq-local fontification-functions '(jit-lock-function)) (goto-char (point-min)))")).unwrap();
}

/// The frames a session shows until all of its text, which has a tree, is
/// fontified.
fn coloured(vm: &mut Vm) {
    for _ in 0..40_000 {
        vm.land_treesit();
        frame(vm);
        if printed(vm, "(or (romacs--treesit-parsing-p) (text-property-any (point-min) (point-max) 'fontified nil))") == "nil" { return; }
        std::thread::sleep(std::time::Duration::from_micros(500));
    }
    panic!("the text never got its faces");
}

/// The face of the last WORD of the current buffer.
fn face(vm: &mut Vm, word: &str) -> String {
    printed(vm, &format!("(save-excursion (goto-char (point-max)) (search-backward {word:?}) (get-text-property (point) 'face))"))
}

/// A second parser, of a part of the text, has no tree: the buffer keeps
/// its primary's faces.
#[test]
fn another_parser_without_a_tree_costs_no_faces() {
    on_evaluator(|| {
        let mut vm = bootstrapped();
        shown(&mut vm, "two", &format!("/*\n{}*/\nfunction f() {{ return 1 }}\n", kotlin("#")), "js-ts-mode");
        vm.eval_source("(let ((other (treesit-parser-create 'kotlin))) \
            (treesit-parser-set-included-ranges other (list (cons 4 (- (progn (goto-char (point-max)) (search-backward \"*/\")) 0)))))").unwrap();
        assert_eq!(printed(&mut vm, "(condition-case e (treesit-buffer-root-node 'kotlin) (treesit-parse-error (nth 4 e)))"), "endless");
        for edit in ["nil", "(progn (goto-char (point-max)) (insert \"function g() {}\\n\"))"] {
            vm.eval_source(edit).unwrap();
            settled(&mut vm);
            coloured(&mut vm);
            assert_eq!(face(&mut vm, "function"), "font-lock-keyword-face", "{edit}");
        }
        vm.eval_source("(treesit-font-lock-fontify-region (point-min) (point-max))").unwrap();
        assert_eq!(face(&mut vm, "return"), "font-lock-keyword-face");
    });
}

/// While the first parse of such a text runs, the evaluator tries the rows
/// a window shows once, not again for each frame.
#[test]
fn a_view_given_up_is_not_tried_again() {
    on_evaluator(|| {
        let mut vm = bootstrapped();
        let more = "fun f(a: Int): Int {\n    return a + 1\n}\n".repeat(25_000);
        visited(&mut vm, "view", &(more + &kotlin("#")), "kotlin-ts-mode");
        vm.eval_source("(goto-char (point-max))").unwrap();
        let parses = romacs_vm::treesit_parses_on_this_thread();
        for _ in 0..5 {
            vm.eval_source("(put-text-property (- (point-max) 100) (point-max) 'line-prefix (number-to-string (random)))").unwrap();
            frame(&mut vm);
        }
        let tried = romacs_vm::treesit_parses_on_this_thread() - parses;
        assert!(!vm.land_treesit(), "the first parse ended before the frames did");
        assert_eq!(tried, 1);
        vm.eval_source("(kill-buffer \"view\")").unwrap();
    });
}

/// Narrowed to the inside of a comment, which alone would be parsed for
/// ever, and widened: the window takes the tree of it all.
#[test]
fn a_refusal_ends_with_its_narrowing() {
    on_evaluator(|| {
        let mut vm = bootstrapped();
        let text = format!("/*\n{}*/\nval last = 1\n", kotlin("#"));
        shown(&mut vm, "inside", &text, "progn (kotlin-ts-mode) (narrow-to-region 4 (progn (goto-char (point-max)) (search-backward \"*/\") (point)))");
        let root = "(condition-case e (treesit-node-type (treesit-buffer-root-node)) (treesit-parse-error (nth 4 e)))";
        assert_eq!(printed(&mut vm, root), "endless");
        vm.eval_source("(widen)").unwrap();
        coloured(&mut vm);
        assert_eq!(face(&mut vm, "last"), "font-lock-variable-name-face");
        assert_eq!(printed(&mut vm, root), "\"source_file\"");
    });
}

/// Narrowed to text that has a tree, Lisp gets it; Font Lock still sees all
/// of the text, so the window keeps its stopgap faces and asks nothing.
#[test]
fn a_narrowing_leaves_a_refused_text_its_faces() {
    on_evaluator(|| {
        let mut vm = bootstrapped();
        shown(&mut vm, "part", &kotlin("#"), "kotlin-ts-mode");
        let parses = romacs_vm::treesit_parses_in_process();
        vm.eval_source("(narrow-to-region (progn (goto-char (point-max)) (forward-line -3) (point)) (point-max))").unwrap();
        for _ in 0..3 { frame(&mut vm); }
        assert_eq!(face(&mut vm, "val"), "font-lock-keyword-face");
        assert_eq!(romacs_vm::treesit_parses_in_process(), parses, "a frame parses");
        let root = "(condition-case e (treesit-node-type (treesit-buffer-root-node)) (treesit-parse-error (nth 4 e)))";
        assert_eq!(printed(&mut vm, root), "\"source_file\"");
        let parses = romacs_vm::treesit_parses_in_process();
        assert_eq!(printed(&mut vm, &format!("(progn (widen) {root})")), "endless");
        assert_eq!(romacs_vm::treesit_parses_in_process(), parses, "widened, it parses again");
    });
}

/// What runs by itself in a buffer without a tree neither fails nor takes
/// the faces it has.
#[test]
fn what_runs_by_itself_goes_on_without_a_tree() {
    on_evaluator(|| {
        let mut vm = bootstrapped();
        shown(&mut vm, "self", &kotlin("#"), "kotlin-ts-mode");
        vm.eval_source("(progn (require 'which-func) (require 'elec-pair))").unwrap();
        assert_eq!(face(&mut vm, "val"), "font-lock-keyword-face");
        vm.eval_source("(jit-lock-fontify-now)").unwrap();
        assert_eq!(face(&mut vm, "val"), "font-lock-keyword-face", "stealth fontification");
        assert_eq!(printed(&mut vm, "(text-property-any (point-min) (point-max) 'fontified t)"), "nil");
        assert_eq!(printed(&mut vm, "(progn (which-function-mode 1) (which-func-update-1 (selected-window)) which-func-mode)"), "t");
        assert_eq!(printed(&mut vm, "(progn (treesit-inspect-mode 1) (run-hooks 'post-command-hook) \
            (and (memq #'treesit--inspect-post-command post-command-hook) t))"), "t");
        let pair = "(progn (electric-pair-mode 1) (goto-char (point-max)) (let ((last-command-event ?\\()) (self-insert-command 1)) \
            (buffer-substring (line-beginning-position) (point-max)))";
        assert_eq!(printed(&mut vm, pair), "\"()\"");
    });
}

/// A block of such code in another buffer stays plain, whole or growing,
/// and the block after it has its colours.
#[test]
fn a_code_block_without_a_tree_stays_plain() {
    on_evaluator(|| {
        let mut vm = bootstrapped();
        let (good, bad) = (kotlin(""), kotlin("#"));
        let source = format!("(progn (require 'romacs-treesit-code) (require 'kotlin-ts-mode) (with-temp-buffer (insert {bad:?}) \
            (let ((faces (lambda () (text-property-not-all (point-min) (point-max) 'face nil)))) \
              (list (progn (romacs-treesit-fontify-code 'kotlin (point-min) (point-max)) (funcall faces)) \
                (let ((from (point-max))) (goto-char from) (insert \"val b = 1\\n\") \
                  (romacs-treesit-fontify-grown 'kotlin (point-min) (point-max) from nil) (funcall faces)) \
                (progn (erase-buffer) (insert {good:?}) (romacs-treesit-fontify-code 'kotlin (point-min) (point-max)) (and (funcall faces) t))))))");
        assert_eq!(printed(&mut vm, &source), "(nil nil t)");
    });
}
