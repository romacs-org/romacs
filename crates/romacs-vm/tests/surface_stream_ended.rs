//! A surface stream's end (`src/display_host/surface_streams.rs`): the
//! special event `(romacs-surface-stream-ended STREAM-ID REASON)`, which
//! `special-event-map` runs at once with
//! `romacs-surface-stream-ended-functions`.
use romacs_display_protocol::SurfaceStreamEnd;
use romacs_vm::Vm;

fn eval(vm: &mut Vm, source: &str) -> String {
    match vm.eval_source(source) {
        Ok(value) => value.display().unwrap(),
        Err(e) => format!("ERROR {e}"),
    }
}

#[test]
fn an_ended_stream_runs_the_hook_with_its_id_and_reason() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    // The bare prelude has no subr.el `add-hook'.
    assert_eq!(eval(&mut vm, "(progn (defvar ended nil)
  (setq romacs-surface-stream-ended-functions (list (lambda (id reason) (setq ended (cons (list id reason) ended))))) t)"), "t");
    vm.run_surface_stream_ended(3, SurfaceStreamEnd::Closed).unwrap();
    vm.run_surface_stream_ended(4, SurfaceStreamEnd::Error).unwrap();
    assert_eq!(eval(&mut vm, "(reverse ended)"), "((3 closed) (4 error))");
    assert_eq!(eval(&mut vm, "last-input-event"), "(romacs-surface-stream-ended 4 error)");
}

#[test]
fn the_end_is_bound_in_special_event_map_by_default() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    assert_eq!(eval(&mut vm, "(progn (current-global-map) (lookup-key special-event-map [romacs-surface-stream-ended]))"),
               "romacs--surface-stream-ended");
}
