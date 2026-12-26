//! How a host's call into Lisp ends (`host_lisp.rs`): which C-g, and which
//! exit, says that its function is stuck.
use crate::{Value, Vm, quit::QuitSignal};
use std::sync::Arc;

/// A VM whose host waits for a key, any call long enough to be stuck. Its
/// `run-away` runs until a quit ends it, and makes a directory first.
struct Host { vm: Vm, room: tempfile::TempDir }

impl Host {
    fn new() -> Self {
        let (mut vm, room) = (Vm::new(), tempfile::tempdir().unwrap());
        vm.install_lisp_prelude().unwrap();
        vm.share_quit_signal(Arc::new(QuitSignal::new()));
        vm.eval_source_raw(&format!("(progn (setq romacs--set-aside-after 0)
            (defun run-away () (make-directory-internal {:?}) (while t)))", room.path().join("away"))).unwrap();
        Self { vm, room }
    }

    /// RUN, with C-g pressed PRESSES times once `run-away` runs in it.
    fn pressed<T>(&mut self, presses: u32, run: impl FnOnce(&mut Vm) -> T) -> T {
        let (signal, away) = (self.vm.quit_signal(), self.room.path().join("away"));
        let user = (presses > 0).then(|| std::thread::spawn(move || {
            while std::fs::remove_dir(&away).is_err() { std::thread::yield_now(); }
            for _ in 0..presses { signal.interrupt(); }
        }));
        let outcome = run(&mut self.vm);
        if let Some(user) = user { user.join().unwrap(); }
        let _ = std::fs::remove_dir(self.room.path().join("away"));
        outcome
    }

    /// How SOURCE ends as a host's call after PRESSES: whether by a C-g, and
    /// whether stuck.
    fn ends(&mut self, presses: u32, source: &str) -> (bool, bool) {
        let (_, ended) = self.pressed(presses, |vm| vm.host_lisp(|vm| vm.eval_source_raw(source)));
        assert!(!self.vm.mutator.quit_unwinding, "{source}: nothing unwinds from it");
        (ended.quit, ended.stuck)
    }
}

#[test]
fn a_c_g_says_a_call_that_ran_for_long_is_stuck() {
    let mut host = Host::new();
    for source in [
        "(run-away)",
        // As `jit-lock-function' and `with-local-quit' raise it again.
        "(condition-case err (run-away) (quit (signal (car err) (cdr err))))",
        "(condition-case nil (run-away) (quit (setq quit-flag t) (run-away)))",
    ] {
        assert_eq!(host.ends(2, source), (true, true), "{source}");
    }
    host.vm.eval_source_raw("(setq romacs--set-aside-after 3600)").unwrap();
    assert_eq!(host.ends(2, "(run-away)"), (true, false), "it had only begun");
}

#[test]
fn a_quit_no_key_asked_for_ends_no_call_as_stuck() {
    let mut host = Host::new();
    let wrong: Vec<_> = [
        // The quit was dealt with, and something else went wrong.
        (2, "(condition-case nil (run-away) (quit (error \"Another\")))"),
        (0, "(progn (setq quit-flag t) (run-away))"),
        // `with-local-quit', written out: this VM has no subr.el.
        (0, "(condition-case nil (progn (setq quit-flag t) (run-away)) (quit (setq quit-flag t) (eval '(ignore nil) t)))"),
        (0, "(signal 'quit nil)"),
    ].into_iter().filter(|&(presses, source)| host.ends(presses, source) != (false, false)).collect();
    assert!(wrong.is_empty(), "{wrong:?}");
}

/// A call's budget spent quits as a C-g does (`romacs--call-deadline`).
#[test]
fn a_spent_budget_ends_no_call_as_stuck() {
    if !crate::alone_tests::in_child() { return; }
    let mut host = Host::new();
    crate::host::call_deadline::arm(host.vm.quit_signal(), 1, std::time::Duration::from_millis(10)).unwrap();
    let (outcome, ended) = host.vm.host_lisp(|vm| vm.eval_source_raw("(let ((end (+ (float-time) 10))) (while (< (float-time) end)))"));
    assert!(outcome.is_err(), "the budget ended it");
    assert_eq!((ended.quit, ended.stuck), (false, false));
}

/// The display's Lisp runs inside a command, as in `format-mode-line`: the one
/// C-g ends that Lisp and then the command, whose cleanup runs whole, and
/// what it cut short is drawn again.
#[test]
fn a_quit_in_a_command_s_display_quits_the_command_once() {
    let mut host = Host::new();
    host.vm.eval_source_raw("(setq told nil)").unwrap();
    let ended = host.vm.mutator.host_lisp.ended;
    host.vm.enter_busy();
    let outcome = host.pressed(1, |vm| vm.eval_source_raw(
        "(unwind-protect (progn (format-mode-line '((:eval (run-away)))) (setq told '(went-on)))
           (let ((n 0)) (while (< n 1000) (setq n (1+ n)))) (setq told (cons 'cleaned told)))"));
    assert!(outcome.is_err(), "the command quits");
    host.vm.mutator.quit_unwinding = false;
    assert_eq!(host.vm.mutator.host_lisp.ended, ended + 1);
    host.vm.leave_busy();
    assert!(!host.vm.take_quit_key(), "and leaves no C-g to read");
    host.vm.enter_busy();
    let told = host.vm.eval_source_raw("(prin1-to-string told)").expect("nor a quit for the next one");
    assert_eq!(host.vm.display(told).unwrap(), "\"(cleaned)\"");
    assert_eq!(host.ends(0, "(signal 'quit nil)"), (false, false));
    assert_eq!(host.vm.quit_variables()[0], Value::NIL, "no C-g, no quit of the command's");
}

/// The quit waits where the caller holds quits off, and is the caller's own
/// `with-local-quit`'s or `while-no-input`'s where it is in one.
#[test]
fn a_quit_in_a_command_s_display_is_its_caller_s() {
    let mut host = Host::new();
    for (presses, source, told, left) in [
        (1, "(let ((inhibit-quit t))
               (format-mode-line '((:eval (let ((inhibit-quit nil)) (run-away)))))
               (setq told (list 'held quit-flag)))", "(held t)", true),
        // `with-local-quit' and `while-no-input', written out.
        (1, "(condition-case nil (progn (format-mode-line '((:eval (run-away)))) (setq told '(went-on)))
               (quit (setq told '(local))))", "(local)", false),
        (0, "(setq told (list (catch 'typed (let ((throw-on-input 'typed))
               (format-mode-line '((:eval (progn (setq quit-flag 'typed) (run-away))))) 'went-on))))", "(t)", false),
    ] {
        host.vm.enter_busy();
        host.pressed(presses, |vm| vm.eval_source_raw(source)).map(|_| ()).unwrap();
        assert_eq!(host.vm.quit_variables()[0] != Value::NIL, left, "{source}");
        host.vm.leave_busy();
        assert_eq!(host.vm.take_quit_key(), left, "{source}");
        let value = host.vm.eval_source_raw("told").unwrap();
        assert_eq!(host.vm.display(value).unwrap(), told, "{source}");
    }
}
