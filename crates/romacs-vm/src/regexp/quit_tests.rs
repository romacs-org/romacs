//! Native searches hear a C-g pressed before them: each one asks as it
//! starts, so a press made first needs no clock.
use crate::{QuitSignal, Value, Vm, prim::Fault, quit::ESCAPED};
use std::sync::Arc;

fn busy_vm() -> (Vm, Arc<QuitSignal>) {
    let mut vm = Vm::new();
    let signal = Arc::new(QuitSignal::new());
    vm.share_quit_signal(signal.clone());
    vm.enter_busy();
    (vm, signal)
}

fn is_quit<T>(vm: &mut Vm, result: &Result<T, Fault>) -> bool {
    let quit = vm.intern("quit");
    matches!(result, Err(Fault::Signal(condition, _)) if *condition == quit)
}

/// SEARCH answers, quits after a press, and answers again.
fn hears<T>(name: &str, vm: &mut Vm, signal: &QuitSignal, mut search: impl FnMut(&mut Vm) -> Result<T, Fault>) {
    assert!(search(vm).is_ok(), "{name}");
    assert!(signal.interrupt());
    let stopped = search(vm);
    assert!(is_quit(vm, &stopped), "{name}");
    assert!(search(vm).is_ok(), "{name}: the press is spent");
}

#[test]
fn a_native_search_quits() {
    let (mut vm, signal) = busy_vm();
    vm.eval_source_raw(r#"(insert "abc\nшал")"#).unwrap();
    let [pattern, string] = [r#""b""#, r#""abc""#].map(|source| vm.eval_source_raw(source).unwrap());
    hears("bytes_search", &mut vm, &signal, |vm| vm.bytes_search(pattern, b"abc", false, None));
    hears("string_looking_at", &mut vm, &signal, |vm| vm.string_looking_at(string, pattern, 1, 1));
    hears("with_paragraphs", &mut vm, &signal, |vm| vm.with_paragraphs(None, |_, point, base| base(point)));
    hears("file_name_match", &mut vm, &signal, |vm| vm.file_name_match(pattern, string));
}

/// A pattern whose compilation a quit stops is not kept, nor taken for an
/// invalid one: the search after it raises the quit.
#[test]
fn compiling_a_file_name_pattern_quits() {
    let (mut vm, signal) = busy_vm();
    let pattern = vm.eval_source_raw(r#"(make-string 300 ?b)"#).unwrap();
    let string = vm.eval_source_raw(r#""abc""#).unwrap();
    assert!(vm.table_free_pattern(pattern).is_some());
    assert!(signal.interrupt());
    assert!(vm.table_free_pattern(pattern).is_none());
    let stopped = vm.file_name_match(pattern, string);
    assert!(is_quit(&mut vm, &stopped));
    assert_eq!(vm.file_name_match(pattern, string).ok(), Some(None));
}

/// Layout finds a paragraph's direction without a quit when none could be
/// raised, and leaves the press for the next poll. Inside a primitive's
/// scope the quit is that primitive's.
#[test]
fn layout_quits_only_inside_a_scope() {
    let (mut vm, signal) = busy_vm();
    vm.eval_source_raw(r#"(progn (switch-to-buffer (get-buffer-create "bidi")) (insert "abc\n\nשלום\n") (goto-char 6))"#).unwrap();
    let (window, buffer) = (vm.eval_source_raw("(selected-window)").unwrap(), vm.buffer_cell());
    let direction = |vm: &mut Vm| vm.with_layout_bidi(window, buffer, |_, _, base| Ok(base.map(|base| base(5))));
    assert_eq!(direction(&mut vm), Ok(Some(true)));
    assert!(signal.interrupt());
    assert_eq!(direction(&mut vm), Ok(Some(true)));
    let result = vm.inside_quit_scope(direction);
    assert_eq!(result, Err(ESCAPED.to_owned()));
    let fault: Result<Value, Fault> = Err(vm.rows_fault(ESCAPED.to_owned()));
    assert!(is_quit(&mut vm, &fault));
    assert_eq!(vm.inside_quit_scope(direction), Ok(Some(true)));
}
