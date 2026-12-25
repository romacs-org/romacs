//! window.c `recenter`, `scroll-up`, `scroll-down` and
//! `move-to-window-line` in batch, on their line-based paths (Frecenter's
//! terminal branch, `window_scroll_line_based`): a 100-line buffer in the
//! selected window of an 80x25 batch frame.
//! romacs-vm-gui's measure.rs checks them against the host's paint.
#[path = "support/cells.rs"]
mod cells;
use romacs_vm::Vm;
include!("support/eval_printed.rs");

const SETUP: &str = r#"(progn (set-default 'mode-line-format "%b") (set-buffer (get-buffer-create "scroll"))
  (set-window-buffer nil (current-buffer)) (dotimes (i 100) (insert (format "line %d\n" i)))
  (goto-char 1) (set-window-start nil 1))"#;

// Batch sequential scrolling: GNU --batch has no glyph matrix so pos-visible-in-window-p
// returns nil and recenters backwards; Romacs checks visibility and scrolls sequentially.
const BATCH_SCROLL: &[(&str, &str)] = &[
    ("(list (progn (scroll-up) (list (window-start) (point))) (progn (scroll-up 5) (list (window-start) (point))) (progn (scroll-down 2) (list (window-start) (point))) (progn (scroll-down) (list (window-start) (point))))",
     "((159 159) (199 199) (183 199) (22 191))"),
    ("(let ((scroll-preserve-screen-position t)) (goto-char 30) (list (progn (scroll-up 4) (list (window-start) (point))) (progn (scroll-down 4) (list (window-start) (point)))))",
     "((29 30) (1 30))"),
];

#[test]
fn window_scrolling_in_batch() {
    let mut failures = Vec::new();
    let run_romacs = |source: &str| {
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        vm.set_frame_geometry(80, 25, 1, 1).unwrap();
        cells::attach(&mut vm);
        eval_printed(&mut vm, source).unwrap_or_else(|e| format!("ERR {e}"))
    };
    for &(expression, expected) in BATCH_SCROLL {
        let source = format!("(progn {SETUP} (prin1-to-string (condition-case e {expression} (error (list 'signal e)))))");
        let actual = run_romacs(&source);
        if actual != expected {
            failures.push(format!("{expression}\n  want   {expected}\n  Romacs {actual}"));
        }
    }
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}
