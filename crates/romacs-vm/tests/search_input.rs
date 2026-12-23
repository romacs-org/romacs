//! Input ends a search inside `while-no-input`: GNU's keyboard signal sets
//! `quit-flag` to the tag, and the matcher polls it.
use romacs_vm::{HostEvent, HostFrame, HostInput, QuitSignal, Vm, WindowEnd};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};
include!("support/eval_or_error.rs");

struct Keyboard(Arc<AtomicBool>);
impl HostInput for Keyboard {
    fn input_pending(&mut self) -> bool { self.0.load(Ordering::SeqCst) }
    fn redisplay(&mut self, _: HostFrame) -> Result<Vec<WindowEnd>, String> { Ok(Vec::new()) }
    fn next_event(&mut self, _: Option<Duration>) -> Result<HostEvent, String> { Ok(HostEvent::Timeout) }
}

/// The definition of NAME in subr.el.
fn define(vm: &mut Vm, name: &str) {
    let subr = include_str!("../../../lisp/elisp/subr.el");
    let at = subr.find(&format!("\n(defmacro {name} ")).expect("defined there") + 1;
    let form = &subr[at..at + subr[at..].find("\n\n").expect("a form ends")];
    assert_eq!(eval(vm, form), name);
}

/// A key 200 ms into a search, or a compilation, of a second and more.
#[test]
fn while_no_input_returns_t_from_a_search() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.share_quit_signal(Arc::new(QuitSignal::new()));
    vm.enter_busy();
    vm.set_frame_geometry(800, 600, 20, 10).unwrap();
    let typed = Arc::new(AtomicBool::new(false));
    vm.set_host_input(Some(Box::new(Keyboard(typed.clone()))));
    for name in ["with-local-quit", "while-no-input"] { define(&mut vm, name); }
    eval(&mut vm, "(progn (setq case-fold-search t) (defvar search-input-set (concat \"[\" (apply #'concat (make-list 1000 \"é-\\U0010ffff\")) \"]\")))");
    for body in [
        r#"(string-match "\\(a*\\)*\\1b" (make-string 40 ?a))"#,
        r#"(with-temp-buffer (insert (make-string 40 ?a)) (goto-char 1) (re-search-forward "\\(a*\\)*\\1b" nil t))"#,
        r#"(string-match search-input-set "é")"#,
    ] {
        assert_eq!(eval(&mut vm, "(while-no-input 'done)"), "done");
        let key = typed.clone();
        let typist = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(200));
            key.store(true, Ordering::SeqCst);
            Instant::now()
        });
        let value = eval(&mut vm, &format!("(while-no-input (list 'done {body}))"));
        let ended = Instant::now();
        let late = ended.saturating_duration_since(typist.join().unwrap());
        assert_eq!(value, "t", "{body}");
        assert!(late < Duration::from_millis(100), "{body}: {late:?} after the key");
        assert_eq!(eval(&mut vm, "quit-flag"), "nil");
        typed.store(false, Ordering::SeqCst);
    }
}
