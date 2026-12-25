//! pos-visible-in-window-p (window.c:1998). In batch the window is on the
//! initial frame, where `pos_visible_p` (xdisp.c:1703) sees nothing, so after
//! GNU's argument checks the answer is nil, whatever `noninteractive` holds:
//! compared against pinned GNU. Once a host has laid the frame out, a
//! displayed window refuses unless a host layout is attached to answer
//! (VM2-POSVIS1); romacs-vm-gui's measure.rs tests the hosted answers.
use romacs_vm::Vm;

#[test]
fn displayed_window_refuses_after_a_host_layout() {
    let mut vm = Vm::new();
    let face = vm.display_default_face().unwrap();
    let (line, column) = romacs_layout::frame_metrics(&face).unwrap();
    vm.set_frame_geometry(column * 80, line * 24, line, column).unwrap();
    vm.eval_source(r#"(progn (set-buffer (get-buffer-create "visible")) (insert (make-string 100 ?x))
                             (set-window-buffer nil (current-buffer)) (goto-char (point-min)))"#).unwrap();
    // Before a host lays anything out the frame is like GNU's initial one.
    assert_eq!(vm.eval_source("(pos-visible-in-window-p 1)").unwrap().display().unwrap(), "nil");
    let snapshot = vm.frame_snapshot(column * 80, line * 24).unwrap();
    let (_, ends) = romacs_layout::layout_frame(&snapshot, 1).unwrap();
    vm.display_apply_layout(&ends).unwrap();
    let refused = vm.eval_source("(condition-case e (pos-visible-in-window-p 1) (error (car (cdr e))))").unwrap().display().unwrap();
    assert_eq!(refused, "\"Romacs VM pos-visible-in-window-p in a displayed window is unsupported\"");
    // GNU's range checks still answer nil first, and argument errors still signal.
    assert_eq!(vm.eval_source("(list (pos-visible-in-window-p 0) (pos-visible-in-window-p 1000))").unwrap().display().unwrap(), "(nil nil)");
    assert_eq!(vm.eval_source("(condition-case e (pos-visible-in-window-p \"x\") (error e))").unwrap().display().unwrap(), "(wrong-type-argument integer-or-marker-p \"x\")");
}
