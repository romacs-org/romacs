//! A narrowed buffer shown while its text's first parse runs on a thread:
//! Font Lock widens, so what its frames fontify from is a tree of the whole.
#[path = "support/output.rs"]
mod output;
use output::printed;
#[path = "support/evaluator.rs"]
mod evaluator;
use evaluator::on_evaluator;
#[path = "../../romacs-vm/tests/support/lisp_path.rs"]
mod lisp_path;
use lisp_path::{library, load_path};
use romacs_vm::{Vm, treesit_parses_on_this_thread as parses};
use std::path::Path;

/// Functions that take a thread far longer to parse than a frame takes.
const FUNCTIONS: usize = 40_000;

/// A VM on Romacs's loadup chain showing FUNCTIONS in `rust-ts-mode`,
/// SETUP evaluated before its first frame.
fn showing(setup: &str) -> Vm {
    showing_text("rust-ts-mode", &"fn one(a: i32) -> i32 {\n    a + 1\n}\n\n".repeat(FUNCTIONS), setup)
}

/// The same, of TEXT in MODE.
fn showing_text(mode: &str, text: &str, setup: &str) -> Vm {
    romacs_vm_gui::grammars::register();
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut vm = Vm::new();
    vm.eval_source("(setq noninteractive t)").unwrap();
    vm.set_frame_geometry(80, 25, 1, 1).unwrap();
    vm.set_load_path(&load_path(&root)).unwrap();
    vm.install_lisp_prelude().unwrap();
    vm.load_file(&library(&root, "romacs-loadup-bootstrap.el")).unwrap();
    vm.eval_source("(progn (setq treesit-extra-load-path nil) (require 'treesit) (load \"romacs-treesit\") (require 'rust-ts-mode) (require 'c-ts-mode))").unwrap();
    vm.set_background_wake(std::sync::Arc::new(|| {}));
    vm.eval_source(&format!("(progn (set-window-buffer nil (get-buffer-create \"narrow\")) (set-buffer \"narrow\") (insert {text:?}) \
        ({mode}) (let ((noninteractive nil)) (font-lock-mode 1)) \
        (setq-local fontification-functions '(jit-lock-function)) (goto-char 4001) {setup})")).unwrap();
    vm
}

/// One frame of a session; whether it left something to the next.
fn frame(vm: &mut Vm) -> bool {
    vm.defer_parse().unwrap();
    vm.frame_snapshot(800, 600).unwrap();
    vm.deferred_parse_done()
}

/// The frames a session shows until a thread's parse has landed.
fn settled(vm: &mut Vm) {
    let mut landed = false;
    for _ in 0..40_000 {
        landed |= vm.land_treesit();
        if !frame(vm) && landed && printed(vm, PARSING) == "nil" { return; }
        std::thread::sleep(std::time::Duration::from_micros(500));
    }
    panic!("the parse never settled");
}

const PARSING: &str = "(romacs--treesit-parsing-p)";
/// Whether the name of a function in the narrowing has its face.
const COLOURED: &str = "(save-excursion (goto-char (point-min)) (search-forward \"fn on\") (and (get-text-property (1- (point)) 'face) t))";

/// The first frame colours the rows from a tree of their own, and leaves the
/// whole text to its thread; the frame that thread wakes takes its tree.
#[test]
fn a_narrowed_buffer_leaves_its_first_parse_to_the_thread() {
    on_evaluator(|| {
        let mut vm = showing("(narrow-to-region 4001 9000)");
        let before = parses();
        frame(&mut vm);
        assert_eq!((parses() - before, printed(&mut vm, PARSING), printed(&mut vm, COLOURED)), (1, "t".into(), "t".into()));
        vm.eval_source("(set-window-point nil 4200)").unwrap();
        frame(&mut vm);
        assert_eq!((printed(&mut vm, PARSING), printed(&mut vm, COLOURED)), ("t".into(), "t".into()), "moving point takes the faces back");
        settled(&mut vm);
        assert_eq!((parses() - before, printed(&mut vm, COLOURED)), (1, "t".into()), "the evaluator parses the text again");
        vm.eval_source("(progn (goto-char 4100) (insert \" \"))").unwrap();
        while frame(&mut vm) {}
        assert_eq!(parses() - before, 2, "a letter takes more than its own reparse");
    });
}

/// A parser of included ranges sees only those: no frame lends it a tree of
/// what lies outside them, or changes them.
#[test]
fn a_parser_of_ranges_takes_no_view() {
    on_evaluator(|| {
        let mut vm = showing("(progn (setq-local font-lock-dont-widen t) \
            (treesit-parser-set-included-ranges treesit-primary-parser '((1 . 5000))) (narrow-to-region 4001 9000))");
        let before = parses();
        frame(&mut vm);
        assert_eq!(parses() - before, 0);
        assert_eq!(printed(&mut vm, "(treesit-parser-included-ranges treesit-primary-parser)"), "((1 . 5000))");
    });
}

/// `rust-ts-mode` asks its tree for the syntax of what is before point. What
/// asks for that after each command waits for no first parse, at either end
/// of the text, and gets it once the tree is there.
#[test]
fn a_letter_waits_for_no_first_parse() {
    on_evaluator(|| {
        for end in ["(point-min)", "(point-max)"] {
            let mut vm = showing(&format!("(goto-char {end})"));
            frame(&mut vm);
            assert_eq!(printed(&mut vm, "(romacs--treesit-first-parse-p)"), "t");
            let letter = "(let ((noninteractive nil)) (jit-lock--antiblink-note) (insert \"y\") (jit-lock--antiblink-note) (> syntax-propertize--done 0))";
            assert_eq!(printed(&mut vm, letter), "nil", "read at {end}");
            settled(&mut vm);
            assert_eq!((printed(&mut vm, "(romacs--treesit-first-parse-p)"), printed(&mut vm, letter)), ("nil".into(), "t".into()), "at {end}");
        }
    });
}

/// `c-ts-mode-emacs-sources-support` asks a second parser of C for its tree
/// while the first screen takes its faces, and makes that parser if there is
/// none. It does not keep the tree lent to the first for the screen's rows,
/// nor hand it back: each has one of the whole text once that landed.
#[test]
fn a_parser_made_during_a_view_takes_none_of_it() {
    on_evaluator(|| {
        let mut vm = showing_text("progn (setq c-ts-mode-emacs-sources-support t) (c-ts-mode)",
            &"int one (int a)\n{\n  return a + 1;\n}\n\n".repeat(FUNCTIONS),
            "(progn (treesit-parser-delete treesit-primary-parser) (setq treesit-primary-parser (car (treesit-parser-list))))");
        frame(&mut vm);
        assert_eq!(printed(&mut vm, "(length (treesit-parser-list nil 'c t))"), "2", "the frame made the second parser");
        for _ in 0..40_000 {
            vm.land_treesit();
            if !frame(&mut vm) && printed(&mut vm, PARSING) == "nil" { break; }
            std::thread::sleep(std::time::Duration::from_micros(500));
        }
        assert_eq!(printed(&mut vm, ROOTS), "(t t)");
    });
}

/// Whether each C parser's tree reaches the end of the text.
const ROOTS: &str = "(mapcar (lambda (p) (>= (treesit-node-end (treesit-parser-root-node p)) (1- (point-max)))) (treesit-parser-list nil 'c t))";
