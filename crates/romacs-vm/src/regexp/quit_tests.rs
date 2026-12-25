//! Native searches hear a C-g pressed before them: each one asks as it
//! ends, so a press made first needs no clock.
use crate::{HostEvent, HostFrame, HostInput, Primitive, QuitSignal, Value, Vm, WindowEnd, prim::Fault, quit::ESCAPED, threaded::Escape};
use std::sync::Arc;
use std::time::Duration;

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

/// A press made before a search too short to look for one raises the quit as
/// the search ends, which then leaves point and the match data as they were.
/// Under `inhibit-quit` the search answers and the press waits.
#[test]
fn a_short_search_ends_in_a_press_made_before_it() {
    let (mut vm, signal) = busy_vm();
    let quit = vm.intern("quit");
    vm.eval_source_raw(r#"(progn (insert "foo bar foo") (goto-char 5) (string-match "\\(a\\)" "xa"))"#).unwrap();
    let [word, group, string] = [r#""bar""#, r#""\\(o\\)o""#, r#""foo""#].map(|source| vm.eval_source_raw(source).unwrap());
    let nil = Value::NIL;
    let run = |vm: &mut Vm, p: Primitive| match p {
        Primitive::StringMatch => vm.regexp_string_match([group, string, nil, nil]),
        Primitive::LookingAt => vm.regexp_looking_at(word, nil),
        p => vm.regexp_buffer_search(p, [group, nil, nil, nil]),
    };
    for p in [Primitive::StringMatch, Primitive::LookingAt, Primitive::ReSearchForward, Primitive::ReSearchBackward] {
        vm.eval_source_raw("(goto-char 5)").unwrap();
        let before = vm.mutator.regexp.groups.clone();
        assert!(signal.interrupt());
        assert!(matches!(run(&mut vm, p), Err(super::Fault::Escape(Escape::Signal(condition, _))) if condition == quit), "{p:?}");
        assert_eq!(vm.mutator.regexp.groups, before, "{p:?}");
        assert_eq!(vm.eval_source_raw("(point)").unwrap(), Value::integer(5).unwrap(), "{p:?}");
        vm.eval_source_raw("(setq inhibit-quit t)").unwrap();
        assert!(signal.interrupt());
        assert!(run(&mut vm, p).is_ok_and(|found| found != nil), "{p:?}");
        assert!(vm.quit_input_pending(), "{p:?}: the press waits");
        assert_ne!(vm.mutator.regexp.groups, before, "{p:?}");
        signal.take();
        vm.eval_source_raw("(setq quit-flag nil inhibit-quit nil)").unwrap();
    }
}

/// The quit that stops one look of a bidi walk ends them all, so the walk is
/// not finished first.
#[test]
fn a_quit_in_one_look_stops_a_bidi_walks_later_ones() {
    let (mut vm, signal) = busy_vm();
    vm.eval_source_raw("(progn (insert (make-string 20000 ?a)) (goto-char 1))").unwrap();
    let patterns = [r#""a*b""#, r#""a""#].map(|source| {
        let pattern = vm.eval_source_raw(source).unwrap();
        vm.regexp_input(pattern).ok().unwrap()
    });
    let mut seen = Vec::new();
    let mut walk = |vm: &mut Vm| vm.with_buffer_looking_at(true, &patterns, |_, _| None, |_, _, _, looks| {
        seen.push([(1, 0), (0, 0), (1, 0), (1, 5)].map(|(index, at)| looks(index, at)));
    });
    assert!(walk(&mut vm).is_ok());
    assert!(signal.interrupt());
    let stopped = walk(&mut vm);
    assert!(is_quit(&mut vm, &stopped));
    assert!(walk(&mut vm).is_ok(), "the press is spent");
    // The short look before the long one ends without asking.
    let whole = [Some(1), None, Some(1), Some(1)];
    assert_eq!(seen, [whole, [Some(1), None, None, None], whole]);
}

/// A text that a quit stops does not say that it knows nothing, which takes
/// the search it saves.
#[test]
fn a_quit_is_the_answer_of_a_text_it_stops() {
    let (mut vm, signal) = busy_vm();
    let pattern = vm.eval_source_raw(r#""a""#).unwrap();
    let pattern = vm.regexp_input(pattern).ok().unwrap();
    let mut answers = Vec::new();
    let mut ask = |vm: &mut Vm| vm.with_buffer_looking_at(true, std::slice::from_ref(&pattern), |_, _| None, |_, text, _, _| {
        answers.push((text.last_blank(0..text.len()), text.last_letter(text.len()), text.poll()));
    });
    vm.eval_source_raw(r#"(insert "a\n\n1")"#).unwrap();
    assert!(ask(&mut vm).is_ok());
    // The edit forgets what the text kept.
    vm.eval_source_raw(r#"(insert "1")"#).unwrap();
    assert!(signal.interrupt());
    let stopped = ask(&mut vm);
    assert!(is_quit(&mut vm, &stopped));
    let quit = romacs_core::bidi::Quit;
    assert_eq!(answers, [(Ok(Some(2)), Ok(Some(1)), Ok(())), (Err(quit), Err(quit), Err(quit))]);
}

/// Whether short searches, of a string and of a buffer, each end in the quit
/// that MAKE leaves due with no press counted.
fn assert_short_searches_quit(vm: &mut Vm, signal: &QuitSignal, mut make: impl FnMut(&mut Vm)) {
    let quit = vm.intern("quit");
    vm.eval_source_raw(r#"(progn (insert "foo") (goto-char 1))"#).unwrap();
    let [pattern, string] = [r#""foo""#, r#""foo""#].map(|source| vm.eval_source_raw(source).unwrap());
    let nil = Value::NIL;
    for looking in [false, true] {
        let search = |vm: &mut Vm| if looking { vm.regexp_looking_at(pattern, nil) }
            else { vm.regexp_string_match([pattern, string, nil, nil]) };
        assert!(search(vm).is_ok_and(|found| found != nil));
        make(vm);
        assert!(!signal.pressed() && vm.quit_variables()[2] == nil, "nothing else makes the search ask");
        assert!(matches!(search(vm), Err(super::Fault::Escape(Escape::Signal(condition, _))) if condition == quit), "looking {looking}");
        assert!(search(vm).is_ok_and(|found| found != nil), "it is spent");
    }
}

/// So does `quit-flag` set before the search.
#[test]
fn a_short_search_ends_in_a_quit_flag_set_before_it() {
    let (mut vm, signal) = busy_vm();
    assert_short_searches_quit(&mut vm, &signal, |vm| {
        let slot = vm.slot("quit-flag");
        vm.set_var(slot, Value::TRUE);
        assert!(!signal.due());
    });
}

/// This test again in a process of its own, for what one has only one of;
/// whether this is that process.
fn alone(name: &str) -> bool {
    const CHILD: &str = "ROMACS_SHORT_SEARCH_CHILD";
    if std::env::var_os(CHILD).is_some() { return true; }
    let out = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", &format!("regexp::quit_tests::{name}"), "--nocapture"]).env(CHILD, "1").output().unwrap();
    let text = format!("{}{}", String::from_utf8_lossy(&out.stdout), String::from_utf8_lossy(&out.stderr));
    assert!(out.status.success() && text.contains("1 passed"), "{text}");
    false
}

fn wait_until(what: &str, done: impl Fn() -> bool) {
    let end = std::time::Instant::now() + Duration::from_secs(5);
    while !done() {
        assert!(std::time::Instant::now() < end, "{what}");
        std::thread::yield_now();
    }
}

/// So does the call's deadline, passed before the search.
#[test]
fn a_short_search_ends_in_a_deadline_passed_before_it() {
    use crate::host::call_deadline;
    if !alone("a_short_search_ends_in_a_deadline_passed_before_it") { return; }
    let (mut vm, signal) = busy_vm();
    let mut call = 0;
    assert_short_searches_quit(&mut vm, &signal, |vm| {
        call += 1;
        call_deadline::disarm(&signal);
        call_deadline::arm(signal.clone(), call, Duration::ZERO).unwrap();
        wait_until("the deadline passed", || signal.deadline_current());
        assert_eq!(vm.quit_variables()[0], Value::NIL);
    });
    call_deadline::disarm(&signal);
}

/// And in the signal `debug-on-event` names, there before the search.
#[test]
fn a_short_search_ends_in_a_debug_event_before_it() {
    if !alone("a_short_search_ends_in_a_debug_event_before_it") { return; }
    let (mut vm, signal) = busy_vm();
    vm.eval_source_raw("(setq debug-on-event 'sigusr1)").unwrap();
    crate::host::catch_user_signals().unwrap();
    assert_short_searches_quit(&mut vm, &signal, |vm| {
        rustix::process::kill_process(rustix::process::getpid(), rustix::process::Signal::USR1).unwrap();
        wait_until("the signal arrived", || crate::host::user_signal_waiting(u8::MAX));
        assert!(!signal.due() && vm.quit_variables()[0] == Value::NIL);
    });
}

/// A pattern whose compilation a quit stops is not kept, nor taken for an
/// invalid one: the search after it raises the quit.
#[test]
fn compiling_a_file_name_pattern_quits() {
    let (mut vm, signal) = busy_vm();
    let pattern = vm.eval_source_raw("(make-string 300 ?b)").unwrap();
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

/// A keyboard whose input is there at its asks'th ask, and after it if it
/// stays.
struct Typed {
    asks: usize,
    stays: bool,
}
impl HostInput for Typed {
    fn input_pending(&mut self) -> bool {
        let now = self.asks == 1;
        self.asks = self.asks.saturating_sub(1).max(usize::from(now && self.stays));
        now
    }
    fn redisplay(&mut self, _: HostFrame) -> Result<Vec<WindowEnd>, String> { Ok(Vec::new()) }
    fn next_event(&mut self, _: Option<Duration>) -> Result<HostEvent, String> { Ok(HostEvent::Timeout) }
}

/// `throw-on-input` throws whenever the input comes: before a search or a
/// compilation, at any look of its matcher, or as it ends. It never turns
/// into a quit or an error, nor is it lost.
#[test]
fn input_throws_out_of_a_search() {
    let (mut vm, _signal) = busy_vm();
    vm.set_frame_geometry(800, 600, 20, 10).unwrap();
    let long = r#"(string-match "\\(a*\\)*\\1b" (make-string 40 ?a))"#;
    let quick = r#"(while t (string-match "b" "aab") (looking-at "x") (re-search-forward "b" nil t))"#;
    let compiling = r#"(let ((n 0)) (while t (string-match (concat (make-string 5000 ?.) (number-to-string (setq n (1+ n)))) "")))"#;
    for body in [long, quick, compiling] {
        for (asks, stays) in (1..60).flat_map(|asks| [(asks, true), (asks, false)]) {
            vm.set_host_input(Some(Box::new(Typed { asks, stays })));
            let source = format!("(condition-case e (catch 'typed (let ((throw-on-input 'typed)) {body}) 'ended) ((quit error) e))");
            let value = vm.eval_source_raw(&source).unwrap();
            assert!(value != Value::NIL && value == vm.eval_source_raw("t").unwrap(), "{body} at ask {asks}, stays {stays}");
            assert_eq!(vm.eval_source_raw("quit-flag").unwrap(), Value::NIL);
        }
    }
}

/// Under `inhibit-quit` a press waits, and the one that forces a quit stops
/// a search as it does every native loop.
#[test]
fn a_forced_quit_stops_a_search_that_inhibits_quits() {
    let (mut vm, signal) = busy_vm();
    let [pattern, string] = [r#""\\(a*\\)*\\1b""#, "(make-string 40 ?a)"].map(|source| vm.eval_source_raw(source).unwrap());
    vm.eval_source_raw("(setq inhibit-quit t)").unwrap();
    vm.enter_non_command_busy();
    signal.interrupt();
    let search = |vm: &mut Vm| vm.string_looking_at(string, pattern, 1, 1);
    let held = search(&mut vm);
    assert!(!is_quit(&mut vm, &held));
    assert!(signal.interrupt(), "the second press forces");
    let stopped = search(&mut vm);
    assert!(is_quit(&mut vm, &stopped));
    vm.leave_busy();
}
