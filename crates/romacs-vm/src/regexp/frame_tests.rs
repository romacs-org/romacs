//! `looking-at`, `string-match` and their posix- kin run with no backtrace
//! frame (`prim_call::NO_ACTIVATION`): nothing collects while they run, and
//! whatever could see the frame sees it.
use crate::{HostEvent, HostFrame, HostInput, Primitive, QuitSignal, Vm, WindowEnd};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

/// `ft-look` and `ft-match` call from one site each, which has run before:
/// the first call of a site resolves it. `ft-seen` gets the debugger's
/// condition and the calls of interest below it.
const SETUP: &str = r##"(progn
  (defvar ft-seen nil)
  (defvar ft-names '(looking-at string-match posix-looking-at posix-string-match ft-look ft-match ft-posix-look ft-posix-match))
  (defun ft-debugger (&rest args)
    (let ((frames nil))
      (mapbacktrace (lambda (evaluated function arguments _flags)
        (if (memq function ft-names) (setq frames (cons (list evaluated function (mapcar #'ft-short arguments)) frames)))))
      (setq ft-seen (list args (nreverse frames)))))
  (defun ft-short (value) (if (and (stringp value) (> (length value) 20)) (list 'long (length value)) value))
  (defun ft-look (pattern) (looking-at pattern))
  (defun ft-match (pattern string) (string-match pattern string))
  (defun ft-posix-look (pattern) (posix-looking-at pattern))
  (defun ft-posix-match (pattern string) (posix-string-match pattern string))
  (defun ft-run (thunk)
    (setq ft-seen nil internal-when-entered-debugger -1)
    (let ((value (let ((debugger #'ft-debugger) (debug-ignored-errors nil) (debug-on-error t) (debug-on-quit t))
                   (condition-case e (funcall thunk) ((debug t) (list 'caught e))))))
      (list value ft-seen)))
  (setq case-fold-search nil)
  (insert (make-string 40 ?a)) (goto-char 1)
  (ft-look "a") (ft-match "a" "a") (ft-posix-look "a") (ft-posix-match "a" "a"))"##;

/// A pattern whose match in 40 `a's takes over a second, and is then given
/// up. No character it needs is missing, or it would fail at once.
const SLOW: &str = r#""\\(a*\\)*\\1[bc]""#;
/// One whose compilation takes seconds: wide ranges to fold.
const SLOW_SET: &str = r#"(concat "[" (apply #'concat (make-list 1000 "é-\U0010ffff")) "]")"#;

fn vm() -> (Vm, Arc<QuitSignal>) {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let signal = Arc::new(QuitSignal::new());
    vm.share_quit_signal(signal.clone());
    vm.enter_busy();
    vm.eval_source_raw(SETUP).unwrap();
    (vm, signal)
}

fn eval(vm: &mut Vm, source: &str) -> String {
    let value = vm.eval_source_raw(source).unwrap_or_else(|error| panic!("{source}: {error}"));
    vm.display(value).unwrap()
}

/// ACT on another thread, a while into SOURCE, whose value is printed.
fn meanwhile<T: Send + 'static>(vm: &mut Vm, source: &str, act: impl FnOnce() -> T + Send + 'static) -> (String, T) {
    let actor = std::thread::spawn(move || { std::thread::sleep(Duration::from_millis(200)); act() });
    let value = eval(vm, source);
    (value, actor.join().unwrap())
}

/// An error in the arguments or the pattern enters the debugger with the
/// call's frame and its evaluated arguments.
#[test]
fn an_error_shows_the_matchs_frame() {
    let (mut vm, _signal) = vm();
    let wrong = "(wrong-type-argument stringp 1)";
    let brackets = r#"(invalid-regexp "Unmatched [ or [^")"#;
    for (call, condition, primitive) in [
        ("(ft-look 1)", wrong, "(looking-at (1)"),
        ("(ft-look \"[\")", brackets, "(looking-at (\"[\")"),
        ("(ft-match 1 \"a\")", wrong, "(string-match (1 \"a\")"),
        ("(ft-match \"a\" 1)", wrong, "(string-match (\"a\" 1)"),
        ("(ft-match \"[\" \"a\")", brackets, "(string-match (\"[\" \"a\")"),
        ("(ft-posix-look 1)", wrong, "(posix-looking-at (1)"),
        ("(ft-posix-match 1 \"a\")", wrong, "(posix-string-match (1 \"a\")"),
    ] {
        let (caller, arguments) = call[1..call.len() - 1].split_once(' ').unwrap();
        let primitive = primitive.replacen('(', "(t ", 1);
        assert_eq!(eval(&mut vm, &format!("(ft-run (lambda () {call}))")),
            format!("((caught {condition}) ((error {condition}) ({primitive}) (t {caller} ({arguments})))))"), "{call}");
    }
    // The next match is as if nothing had failed.
    assert_eq!(eval(&mut vm, "(list (ft-look \"a\") (ft-match \"b\" \"ab\"))"), "(t 1)");
}

/// So does a C-g in the middle of a match.
#[test]
fn a_quit_shows_the_matchs_frame() {
    let (mut vm, signal) = vm();
    for (call, frames) in [
        (format!("(ft-look {SLOW})"), format!("((t looking-at ({SLOW})) (t ft-look ({SLOW})))")),
        (format!("(ft-match {SLOW} (buffer-string))"), format!("((t string-match ({SLOW} (long 40))) (t ft-match ({SLOW} (long 40))))")),
        (format!("(ft-posix-look {SLOW})"), format!("((t posix-looking-at ({SLOW})) (t ft-posix-look ({SLOW})))")),
        (format!("(ft-posix-match {SLOW} (buffer-string))"), format!("((t posix-string-match ({SLOW} (long 40))) (t ft-posix-match ({SLOW} (long 40))))")),
    ] {
        let press = signal.clone();
        let (seen, ()) = meanwhile(&mut vm, &format!("(ft-run (lambda () {call}))"), move || assert!(press.interrupt()));
        assert_eq!(seen, format!("((caught (quit)) ((error (quit)) {frames}))"), "{call}");
        assert_eq!(eval(&mut vm, "(list quit-flag (point))"), "(nil 1)");
    }
}

struct Keyboard(Arc<AtomicBool>);
impl HostInput for Keyboard {
    fn input_pending(&mut self) -> bool { self.0.load(Ordering::SeqCst) }
    fn redisplay(&mut self, _: HostFrame) -> Result<Vec<WindowEnd>, String> { Ok(Vec::new()) }
    fn next_event(&mut self, _: Option<Duration>) -> Result<HostEvent, String> { Ok(HostEvent::Timeout) }
}

/// Input under `throw-on-input` ends a match with a throw, which enters no
/// debugger: its frame is gone at the catch, where the next call has its own.
#[test]
fn input_throws_out_of_a_match() {
    let (mut vm, _signal) = vm();
    vm.set_frame_geometry(800, 600, 20, 10).unwrap();
    let typed = Arc::new(AtomicBool::new(false));
    vm.set_host_input(Some(Box::new(Keyboard(typed.clone()))));
    for call in [format!("(ft-look {SLOW})"), format!("(ft-match {SLOW} (buffer-string))")] {
        let key = typed.clone();
        let source = format!("(list (catch 'typed (let ((throw-on-input 'typed)) (ft-run (lambda () {call})) 'done)) ft-seen)");
        let (seen, ()) = meanwhile(&mut vm, &source, move || key.store(true, Ordering::SeqCst));
        typed.store(false, Ordering::SeqCst);
        assert_eq!(seen, "(t nil)", "{call}");
        assert_eq!(eval(&mut vm, "(ft-run (lambda () (ft-look 1)))"),
            "((caught (wrong-type-argument stringp 1)) ((error (wrong-type-argument stringp 1)) ((t looking-at (1)) (t ft-look (1)))))");
    }
}

/// An inspection in the middle of a match, a search or a compilation names
/// the call once, first, as in a session whose watchdog listens.
#[test]
fn an_inspection_names_the_match_once() {
    let _turn = crate::inspect::tests::inspection();
    let (mut vm, signal) = vm();
    vm.eval_source_raw(&format!(r"(progn (setq ft-set {SLOW_SET})
        (defun ft-search (pattern) (re-search-forward pattern nil t)))")).unwrap();
    crate::host::inspect_enable(true);
    crate::host::inspect_target();
    for (call, primitive) in [
        (format!("(ft-look {SLOW})"), "looking-at"),
        (format!("(ft-match {SLOW} (buffer-string))"), "string-match"),
        (format!("(ft-search {SLOW})"), "re-search-forward"),
        ("(let ((case-fold-search t)) (ft-match ft-set \"b\"))".into(), "string-match"),
    ] {
        let press = signal.clone();
        let (value, answer) = meanwhile(&mut vm, &format!("(condition-case nil {call} (quit 'quit))"), move || {
            let start = Instant::now();
            let generation = crate::host::inspect_raise();
            let answer = loop {
                if let Some(answer) = crate::host::inspect_answer_since(generation) { break Some(answer.json.to_string()); }
                if start.elapsed() > Duration::from_secs(30) { break None; }
                std::thread::sleep(Duration::from_millis(1));
            };
            assert!(press.interrupt());
            answer
        });
        let answer = answer.unwrap_or_else(|| panic!("{call}: no answer"));
        assert_eq!(value, "quit", "{call}: over before the inspection");
        let named = |name: &str| format!(r#"{{"fn":"{name}""#);
        assert!(answer.starts_with(&format!(r#"{{"frames":[{}"#, named(primitive))), "{call}: {answer}");
        assert_eq!(answer.matches(&named(primitive)).count(), 1, "{call}: {answer}");
        assert!(answer.contains(&format!(r#""depth":{},"in":"regexp""#, answer.matches(r#"{"fn":"#).count())), "{call}: {answer}");
    }
    crate::host::inspect_enable(false);
}

/// No call collects before it returns, though a collection is due at every
/// poll and forced at every Lisp entry: a hit, a miss, a first compilation,
/// an invalid pattern, a wrong argument, a search given up, and one that
/// reads a new syntax table.
#[test]
fn nothing_collects_during_a_match() {
    let (mut vm, _signal) = vm();
    vm.set_gc_stress(1);
    vm.set_collection_floor(1);
    let calls: Vec<(String, Primitive, bool)> = [("\"a+\"", true), ("\"b\"", true), (r#""\\(\\(a\\)a\\)+""#, true), ("\"[\"", false), ("7", false)].into_iter()
        .flat_map(|(pattern, fine)| [Primitive::LookingAt, Primitive::StringMatch, Primitive::PosixLookingAt, Primitive::PosixStringMatch]
            .map(|p| (format!("(list {pattern} \"aéaab\")"), p, fine)))
        .chain([
            (r#"(progn (set-syntax-table (copy-syntax-table)) (modify-syntax-entry ?a "_") (list "\\sw" "aé"))"#.into(), Primitive::StringMatch, true),
            (r#"(progn (set-syntax-table (copy-syntax-table)) (modify-syntax-entry ?a "w") (list "\\w" nil))"#.into(), Primitive::LookingAt, true),
            (format!("(list {SLOW} (make-string 40 ?a))"), Primitive::StringMatch, false),
        ]).collect();
    for (source, p, fine) in calls {
        let list = vm.eval_source_raw(&source).unwrap();
        let (pattern, rest) = vm.cons_pair(list).unwrap();
        let string = vm.cons_pair(rest).unwrap().0;
        let args = if matches!(p, Primitive::LookingAt | Primitive::PosixLookingAt) { vec![pattern] } else { vec![pattern, string] };
        // First compiled here, then found.
        for _ in 0..2 {
            let before = vm.heap_stats().collections;
            vm.mutator.stack.enter_kernel(&args);
            let (mut error, mut escape) = (None, None);
            let value = vm.regexp_call(p, 0, args.len(), &mut error, &mut escape);
            vm.mutator.stack.leave_kernel();
            assert_eq!(vm.heap_stats().collections, before, "{p:?} {source}");
            assert_eq!((value.is_some(), escape.is_some()), (fine, !fine), "{p:?} {source}: {error:?}");
        }
    }
}

/// Matches whose patterns and strings only their caller's registers hold
/// answer alike when a collection moves the whole heap before each.
#[test]
fn matches_answer_alike_under_a_moving_collector() {
    let program = r#"(let ((out nil) (i 0))
        (while (< i 60)
          (let ((pattern (concat "\\(b" (number-to-string (% i 7)) "\\)\\|" (if (= 0 (% i 5)) "[" "c"))))
            (setq out (cons (condition-case e
                (list (ft-match pattern (concat "aé" (number-to-string i) "b" (number-to-string (% i 7)))) (copy-sequence (match-data))
                      (ft-look (concat "a\\{" (number-to-string (1+ (% i 9))) "\\}")) (match-end 0))
              (error e)) out)))
          (garbage-collect)
          (setq i (1+ i)))
        out)"#;
    let (mut vm, _signal) = vm();
    let still = eval(&mut vm, program);
    vm.set_gc_stress(1);
    vm.set_gc_moving(true);
    let before = vm.heap_stats().collections;
    assert_eq!(eval(&mut vm, program), still);
    assert!(vm.heap_stats().collections >= before + 60, "the collector ran");
}
