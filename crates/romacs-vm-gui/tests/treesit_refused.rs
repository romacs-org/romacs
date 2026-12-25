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
            settled(&mut vm);
            assert_eq!(printed(&mut vm, "(list (treesit-node-type (treesit-buffer-root-node)) (text-property-any (point-min) (point-max) 'fontified nil))"),
                       "(\"source_file\" nil)", "typed {typed}: the tree is back");
            assert_eq!(printed(&mut vm, keyword), "font-lock-keyword-face", "typed {typed}: from the tree");
            vm.eval_source("(kill-buffer \"shown\")").unwrap();
        }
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
