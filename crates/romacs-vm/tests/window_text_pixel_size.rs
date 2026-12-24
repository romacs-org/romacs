//! window.el fits windows to their text on a window-system frame, by the
//! answers recorded of GNU X11 (`window_dividers.el` and .gnu).
use romacs_vm::Vm;
#[path = "support/gui_probe.rs"]
mod gui_probe;

/// Fitted windows on a frame with window dividers and an internal border,
/// which a batch frame never has (frame.c:5862).
#[test]
fn window_el_fits_windows_with_dividers_as_pinned_gnu() {
    let failures = gui_probe::probe(include_str!("window_dividers.el"), include_str!("window_dividers.gnu"),
                                    "window_el_fits_windows_with_dividers_as_pinned_gnu", |_, _| {});
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

/// A host's published layout cannot answer for the terminal frame model,
/// so without an attached host layout a displayed window refuses (the
/// hosted answers are romacs-vm-gui's measure.rs); before any layout the
/// frame is like GNU's initial one.
#[test]
fn displayed_window_refuses_after_a_host_layout() {
    let mut vm = Vm::new();
    let face = vm.display_default_face().unwrap();
    let (line, column) = romacs_layout::frame_metrics(&face).unwrap();
    vm.set_frame_geometry(column * 80, line * 24, line, column).unwrap();
    vm.eval_source(r#"(progn (set-buffer (get-buffer-create "shown")) (insert "abc") (set-window-buffer nil (current-buffer)))"#).unwrap();
    let before = vm.eval_source("(list (window-text-pixel-size) (posn-at-point 1))").unwrap().display().unwrap();
    assert_eq!(before, format!("(({} . {}) nil)", 3 * column, line));
    let snapshot = vm.frame_snapshot(column * 80, line * 24).unwrap();
    let (_, ends) = romacs_layout::layout_frame(&snapshot, 1).unwrap();
    vm.display_apply_layout(&ends).unwrap();
    for (call, name) in [("(window-text-pixel-size)", "window-text-pixel-size"), ("(buffer-text-pixel-size)", "buffer-text-pixel-size"), ("(posn-at-point 1)", "posn-at-point")] {
        let refused = vm.eval_source(&format!("(condition-case e {call} (error (car (cdr e))))")).unwrap().display().unwrap();
        assert_eq!(refused, format!("\"Romacs VM {name} in a displayed window is unsupported\""));
    }
    assert_eq!(vm.eval_source("(condition-case e (window-text-pixel-size 'w) (error e))").unwrap().display().unwrap(), "(wrong-type-argument window-live-p w)");
}
