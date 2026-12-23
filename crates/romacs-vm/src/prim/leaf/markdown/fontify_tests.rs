//! Fontifying a buffer by its block index: one parse per change, labels
//! defined elsewhere, and a C-g at any poll.
use crate::markdown::PARSES;
use crate::quit::query_polls;
use crate::{QuitSignal, Vm};

/// `show` faces what redisplay would, the text without `fontified`, marked
/// first and unmarked by a quit, as `jit-lock-fontify-now` does;
/// `cut-before` deletes as an edit JIT Lock saw; `faces` lists the buffer's
/// faces.
const PRELUDE: &str = r"(progn
  (defalias 'show (lambda ()
    (let ((inhibit-modification-hooks t) (buffer-undo-list t) pos)
      (while (setq pos (text-property-any (point-min) (point-max) 'fontified nil))
        (let ((end (or (next-single-property-change pos 'fontified) (point-max))))
          (put-text-property pos end 'fontified t)
          (condition-case err
              (romacs-markdown--fontify-buffer pos end
                '((link . link) (url . url) (code-block . code) (markup . markup) (emphasis . em)))
            (quit (put-text-property pos end 'fontified nil)
                  (signal (car err) (cdr err)))))))))
  (defalias 'cut-before (lambda (chars)
    (delete-region (- (point) chars) (point))
    (let ((inhibit-modification-hooks t) (buffer-undo-list t))
      (put-text-property (line-beginning-position) (line-end-position) 'fontified nil))))
  (defalias 'faces (lambda ()
    (let ((pos (point-min)) all)
      (while (< pos (point-max))
        (setq all (cons (cons pos (get-text-property pos 'face)) all)
              pos (or (next-single-property-change pos 'face) (point-max))))
      all)))
  (defalias 'fresh-faces (lambda ()
    (let ((text (buffer-substring-no-properties (point-min) (point-max))))
      (with-temp-buffer (insert text) (show) (faces)))))
  (set-buffer (get-buffer-create (symbol-name 'markdown)))
  (setq buffer-undo-list t))";

fn vm_showing(text: &str) -> Vm {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.eval_source_raw(PRELUDE).unwrap();
    vm.eval_source_raw(&format!("(progn (insert {text}) (show))")).unwrap();
    vm
}

fn eval(vm: &mut Vm, source: &str) -> String {
    let value = vm.eval_source_raw(source).unwrap_or_else(|error| panic!("{source}: {error}"));
    vm.display(value).unwrap()
}

/// The parses SOURCE makes.
fn parses(vm: &mut Vm, source: &str) -> usize {
    let before = PARSES.with(std::cell::Cell::get);
    eval(vm, source);
    PARSES.with(std::cell::Cell::get) - before
}

/// Prose in two scripts, a link whose label the last line defines, and a
/// fence left open or closed.
fn document(close: &str) -> String {
    format!(r#"(apply #'concat "Intro *one* é.\n\nSee [go][r] and é [on][r].\n\n~~~\n(code)\n"
        (append (make-list 1200 "more *code*\n") (list "{close}" "Between.\n\n[r]: /there\n\nTail [go][r].\n")))"#)
}

#[test]
fn a_change_is_parsed_once() {
    for close in ["", "~~~\\n\\n"] {
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        vm.eval_source_raw(PRELUDE).unwrap();
        assert_eq!(parses(&mut vm, &format!("(progn (insert {}) (show))", document(close))), 1, "the first sight");
        for at in ["(code)", "See", "Intro"] {
            let source = format!(r#"(progn (goto-char (point-min)) (search-forward "{at}") (insert "x") (put-text-property (1- (point)) (point) 'fontified nil) (show))"#);
            assert_eq!(parses(&mut vm, &source), 1, "typing after {at}, fence closed by {close:?}");
            assert_eq!(eval(&mut vm, "(equal (faces) (fresh-faces))"), "t", "faces after {at}");
        }
    }
}

#[test]
fn a_reparsed_block_keeps_links_to_labels_defined_elsewhere() {
    let mut vm = vm_showing(&document("~~~\\n\\n"));
    let link = r#"(progn (goto-char (point-min)) (search-forward "[go") (get-text-property (1- (point)) 'face))"#;
    assert_eq!(eval(&mut vm, link), "link");
    eval(&mut vm, r#"(progn (goto-char (point-min)) (search-forward "See") (insert "n") (show))"#);
    assert_eq!(eval(&mut vm, link), "link");
    // Without its definition it is text, and with it again a link.
    eval(&mut vm, r#"(progn (search-forward "[r]:") (cut-before 1) (show))"#);
    assert_eq!(eval(&mut vm, link), "nil");
    eval(&mut vm, r#"(progn (goto-char (point-min)) (search-forward "[r] /") (goto-char (- (point) 2)) (insert ":") (show))"#);
    assert_eq!(eval(&mut vm, link), "link");
}

/// A C-g at any poll of a change's fontifying quits, as does one at the
/// start of the next pass, and the pass after shows what a fresh buffer does.
#[test]
fn a_quit_at_any_poll_leaves_the_change_to_the_next_pass() {
    let edits = [
        // A fence opened over all that follows.
        r#"(progn (goto-char (point-min)) (search-forward "Intro") (insert "\n\n~~~\n"))"#,
        // The last definition of a label gone: the document is read again.
        r#"(progn (goto-char (point-min)) (search-forward "[r]:") (cut-before 4))"#,
        r#"(progn (goto-char (point-min)) (search-forward "Between") (insert "x"))"#,
    ];
    for edit in edits {
        let mut vm = vm_showing(r#""""#);
        let signal = std::sync::Arc::new(QuitSignal::new());
        vm.share_quit_signal(signal.clone());
        vm.enter_busy();
        let mut stops = 0;
        for poll in 1.. {
            // Another buffer each time, whose index the edit finds built.
            let shown = format!("(progn (kill-buffer nil) (set-buffer (get-buffer-create (symbol-name 'markdown))) (setq buffer-undo-list t) (insert {}) (show))", document("~~~\\n\\n"));
            eval(&mut vm, &shown);
            eval(&mut vm, edit);
            let pass = "(condition-case nil (progn (romacs-markdown--block-at 1) (show) 'shown) (quit 'quit))";
            let (outcome, polls) = query_polls::press(&signal, poll, || eval(&mut vm, pass));
            if polls < poll { break; }
            assert_eq!(outcome, "quit", "{edit}: poll {poll}");
            stops += 1;
            let (outcome, _) = query_polls::press(&signal, 1, || eval(&mut vm, pass));
            assert_eq!(outcome, "quit", "{edit}: again after poll {poll}");
            eval(&mut vm, "(show)");
            assert_eq!(eval(&mut vm, "(equal (faces) (fresh-faces))"), "t", "{edit}: after a quit at poll {poll}");
        }
        assert!(stops >= 1, "{edit}: no poll");
    }
}
