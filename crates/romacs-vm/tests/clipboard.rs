//! Native clipboard text, offer and image bridge (`romacs--clipboard-text`,
//! `romacs--clipboard-offers`, `romacs--clipboard-image`) through `HostInput`.
use romacs_display_protocol::Selection;
use romacs_core::{Step, TurnId, Wait, Woke};
use romacs_vm::host_calls::{self, Side};
use romacs_vm::{ClipboardAnswer, HostEvent, HostFrame, HostInput, QuitSignal, Vm, WindowEnd};
use std::cell::RefCell;
use std::rc::Rc;
use std::sync::Arc;
use std::time::Duration;
include!("support/eval_signal.rs");

#[derive(Default)]
struct State {
    offers: Option<Result<Vec<String>, String>>,
    image: Option<Result<Option<Vec<u8>>, String>>,
    offers_calls: usize,
    image_mimes: Vec<String>,
    interrupt_on_offers: Option<Arc<QuitSignal>>,
    interrupt_on_image: Option<Arc<QuitSignal>>,
    /// The text reads asked for and not answered yet.
    asked: Vec<ClipboardAnswer>,
}

struct StubClipboard {
    state: Rc<RefCell<State>>,
}

impl HostInput for StubClipboard {
    fn input_pending(&mut self) -> bool { false }
    fn redisplay(&mut self, _: HostFrame<'_>) -> Result<Vec<WindowEnd>, String> { Ok(Vec::new()) }
    fn next_event(&mut self, _: Option<Duration>) -> Result<HostEvent, String> { Err("no events".into()) }

    fn read_selection_text(&mut self, _: Selection, _: std::time::Instant, answer: ClipboardAnswer) -> Result<(), String> {
        self.state.borrow_mut().asked.push(answer);
        Ok(())
    }

    fn clipboard_offers(&mut self) -> Result<Vec<String>, String> {
        let mut state = self.state.borrow_mut();
        state.offers_calls += 1;
        if let Some(signal) = state.interrupt_on_offers.take() {
            assert!(signal.interrupt(), "busy evaluator accepts quit during offers");
        }
        state.offers.clone().unwrap_or_else(|| Ok(Vec::new()))
    }

    fn clipboard_image(&mut self, mime: &str) -> Result<Option<Vec<u8>>, String> {
        let mut state = self.state.borrow_mut();
        state.image_mimes.push(mime.to_owned());
        if let Some(signal) = state.interrupt_on_image.take() {
            assert!(signal.interrupt(), "busy evaluator accepts quit during image read");
        }
        state.image.clone().unwrap_or(Ok(None))
    }
}

struct DefaultOnlyHost;

impl HostInput for DefaultOnlyHost {
    fn input_pending(&mut self) -> bool { false }
    fn redisplay(&mut self, _: HostFrame<'_>) -> Result<Vec<WindowEnd>, String> { Ok(Vec::new()) }
    fn next_event(&mut self, _: Option<Duration>) -> Result<HostEvent, String> { Err("no events".into()) }
}

fn eval(vm: &mut Vm, source: &str) -> String {
    eval_signal(vm, source, "VM-ERROR")
}

fn vm_with_clipboard(state: State) -> (Vm, Rc<RefCell<State>>) {
    let mut vm = Vm::new();
    let state = Rc::new(RefCell::new(state));
    vm.set_host_input(Some(Box::new(StubClipboard { state: Rc::clone(&state) })));
    (vm, state)
}

fn count_of(name: &str) -> u64 {
    host_calls::counts().into_iter().find(|row| row.0 == name).map_or(0, |row| row.2)
}

#[test]
fn unavailable_without_host_or_with_default_trait_methods() {
    let mut bare = Vm::new();
    for form in [
        "(condition-case e (romacs--clipboard-text) (error e))",
        "(condition-case e (romacs--clipboard-offers) (error e))",
        "(condition-case e (romacs--clipboard-image \"image/png\") (error e))",
    ] {
        assert_eq!(eval(&mut bare, form), "(error \"native clipboard is unavailable\")", "{form}");
    }

    let mut default_host = Vm::new();
    default_host.set_host_input(Some(Box::new(DefaultOnlyHost)));
    for form in [
        "(condition-case e (romacs--clipboard-offers) (error e))",
        "(condition-case e (romacs--clipboard-image \"image/png\") (error e))",
    ] {
        assert_eq!(eval(&mut default_host, form), "(error \"native clipboard is unavailable\")", "{form}");
    }
}

#[test]
fn clipboard_offers_preserves_order_handles_empty_errors_and_counts() {
    let (mut vm, state) = vm_with_clipboard(State {
        offers: Some(Ok(vec![
            "text/plain;charset=utf-8".into(),
            "image/png".into(),
            "image/tiff".into(),
        ])),
        ..State::default()
    });
    vm.set_collection_floor(1);
    let before = count_of("input.clipboard_offers");
    assert_eq!(
        eval(&mut vm, "(let ((offers (romacs--clipboard-offers))) (garbage-collect) offers)"),
        "(\"text/plain;charset=utf-8\" \"image/png\" \"image/tiff\")"
    );
    assert_eq!(count_of("input.clipboard_offers"), before + 1);
    assert_eq!(
        (host_calls::side("input.clipboard_offers"), host_calls::side("sender.clipboard_offers")),
        (Side::Through, Side::Cross)
    );

    state.borrow_mut().offers = Some(Ok(Vec::new()));
    assert_eq!(eval(&mut vm, "(romacs--clipboard-offers)"), "nil");

    state.borrow_mut().offers = Some(Err("clipboard request timed out".into()));
    assert_eq!(
        eval(&mut vm, "(condition-case e (romacs--clipboard-offers) (error e))"),
        "(error \"clipboard request timed out\")"
    );
    assert_eq!(
        eval(&mut vm, "(condition-case e (romacs--clipboard-offers \"extra\") (error (car e)))"),
        "wrong-number-of-arguments"
    );
}

#[test]
fn clipboard_image_returns_exact_unibyte_bytes_nil_and_validates_mime() {
    let png = vec![0x89, b'P', b'N', b'G', 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x80, 0xfe, 0xff];
    let (mut vm, state) = vm_with_clipboard(State {
        image: Some(Ok(Some(png.clone()))),
        ..State::default()
    });
    vm.set_collection_floor(1);
    let before = count_of("input.clipboard_image");
    assert_eq!(
        eval(
            &mut vm,
            "(let ((raw (romacs--clipboard-image \"image/png\")))
               (garbage-collect)
               (list (stringp raw) (multibyte-string-p raw) (length raw) (string-bytes raw)
                     (aref raw 0) (aref raw 8) (aref raw 9) (aref raw 11)))"
        ),
        "(t nil 12 12 137 0 128 255)"
    );
    assert_eq!(count_of("input.clipboard_image"), before + 1);
    assert_eq!(
        (host_calls::side("input.clipboard_image"), host_calls::side("sender.clipboard_image")),
        (Side::Through, Side::Cross)
    );

    // Pure-ASCII payloads and empty payloads still return unibyte strings.
    state.borrow_mut().image = Some(Ok(Some(b"<svg/>".to_vec())));
    assert_eq!(
        eval(
            &mut vm,
            "(let ((raw (romacs--clipboard-image (string-make-unibyte \"image/svg+xml\"))))
               (list (stringp raw) (multibyte-string-p raw) (string-equal raw \"<svg/>\") (length raw)))"
        ),
        "(t nil t 6)"
    );

    state.borrow_mut().image = Some(Ok(Some(Vec::new())));
    assert_eq!(
        eval(
            &mut vm,
            "(let ((raw (romacs--clipboard-image \"image/png\")))
               (list (stringp raw) (multibyte-string-p raw) (length raw)))"
        ),
        "(t nil 0)"
    );

    // Absent image returns nil; host errors signal as errors.
    state.borrow_mut().image = Some(Ok(None));
    assert_eq!(eval(&mut vm, "(romacs--clipboard-image \"image/tiff\")"), "nil");

    state.borrow_mut().image = Some(Err("clipboard image exceeds limit".into()));
    assert_eq!(
        eval(&mut vm, "(condition-case e (romacs--clipboard-image \"image/png\") (error e))"),
        "(error \"clipboard image exceeds limit\")"
    );

    assert_eq!(
        state.borrow().image_mimes,
        vec!["image/png", "image/svg+xml", "image/png", "image/tiff", "image/png"]
    );

    // Invalid MIME arguments fail before entering the host.
    let calls_before = state.borrow().image_mimes.len();
    assert_eq!(
        eval(&mut vm, "(condition-case e (romacs--clipboard-image nil) (error e))"),
        "(wrong-type-argument stringp nil)"
    );
    assert_eq!(
        eval(&mut vm, "(condition-case e (romacs--clipboard-image 42) (error e))"),
        "(wrong-type-argument stringp 42)"
    );
    assert_eq!(
        eval(&mut vm, "(condition-case e (romacs--clipboard-image (unibyte-string 128)) (error (car e)))"),
        "not-unicode-string"
    );
    assert_eq!(
        eval(&mut vm, "(condition-case e (romacs--clipboard-image) (error (car e)))"),
        "wrong-number-of-arguments"
    );
    assert_eq!(state.borrow().image_mimes.len(), calls_before);
}

#[test]
fn clipboard_calls_honor_quit_before_during_and_under_inhibit_quit() {
    let signal = Arc::new(QuitSignal::new());
    let (mut vm, state) = vm_with_clipboard(State {
        offers: Some(Ok(vec!["image/png".into()])),
        image: Some(Ok(Some(vec![0x89, b'P', b'N', b'G']))),
        ..State::default()
    });
    vm.share_quit_signal(Arc::clone(&signal));
    vm.enter_busy();

    // Pending quit-flag aborts inside the primitive before calling the host.
    assert_eq!(
        eval(&mut vm, "(condition-case e (progn (setq quit-flag t) (romacs--clipboard-offers)) (quit e))"),
        "(quit)"
    );
    assert_eq!(state.borrow().offers_calls, 0);

    assert_eq!(
        eval(&mut vm, "(condition-case e (progn (setq quit-flag t) (romacs--clipboard-image \"image/png\")) (quit e))"),
        "(quit)"
    );
    assert!(state.borrow().image_mimes.is_empty());

    // Quit arriving during the host wait raises quit even if the host returned an error.
    state.borrow_mut().image = Some(Err("clipboard request timed out".into()));
    state.borrow_mut().interrupt_on_image = Some(Arc::clone(&signal));
    assert_eq!(
        eval(
            &mut vm,
            "(condition-case e
               (condition-case nil (romacs--clipboard-image \"image/png\") (error 'caught))
               (quit e))"
        ),
        "(quit)"
    );
    assert_eq!(state.borrow().image_mimes, vec!["image/png"]);

    // Quit arriving during offers probe raises quit before allocating results.
    state.borrow_mut().interrupt_on_offers = Some(Arc::clone(&signal));
    assert_eq!(
        eval(&mut vm, "(condition-case e (romacs--clipboard-offers) (quit e))"),
        "(quit)"
    );
    assert_eq!(state.borrow().offers_calls, 1);

    // inhibit-quit defers non-forced interrupts through the clipboard call.
    state.borrow_mut().image = Some(Ok(Some(vec![1, 2, 3])));
    state.borrow_mut().interrupt_on_image = Some(Arc::clone(&signal));
    assert_eq!(
        eval(
            &mut vm,
            "(let ((inhibit-quit t))
               (let ((raw (romacs--clipboard-image \"image/png\")))
                 (list (length raw) (aref raw 0) (aref raw 2))))"
        ),
        "(3 1 3)"
    );
}

/// A read waits parked, so another turn runs meanwhile: its text, no text, a
/// failure and a display that closed each end it, and so does C-g, at once,
/// whose text is then nobody's.
#[test]
fn a_text_read_parks_until_its_answer_or_a_quit() {
    let (mut vm, state) = vm_with_clipboard(State::default());
    vm.share_quit_signal(Arc::new(QuitSignal::new()));
    vm.enter_busy();
    let mut ended = |woken: &dyn Fn(ClipboardAnswer) -> Option<Woke>| {
        let id = TurnId(1);
        let step = vm.run_turn(id, "(setq got (condition-case e (romacs--clipboard-text) (quit 'quit) (error (car (cdr e)))))").unwrap();
        let Step::Waiting(Wait::Poll { fds, deadline: Some(_) }) = step else { panic!("{step:?}") };
        assert_eq!(vm.run_turn(TurnId(2), "(setq other (list 'ran))").unwrap(), Step::Done);
        let asked = state.borrow_mut().asked.pop().expect("the host was asked");
        let woke = woken(asked).unwrap_or_else(|| Woke::Polled(romacs_vm::poll_now(&fds).unwrap()));
        assert_eq!(vm.resume_turn(id, woke).unwrap(), Step::Done);
        eval(&mut vm, "(prog1 got (setq got nil))")
    };
    assert_eq!(ended(&|answer| { answer(Ok(Some("καλημέρα".into()))); None }), "\"καλημέρα\"");
    assert_eq!(ended(&|answer| { answer(Ok(None)); None }), "nil");
    assert_eq!(ended(&|answer| { answer(Err("no focus".into())); None }), "\"no focus\"");
    assert_eq!(ended(&|answer| { drop(answer); None }), "\"The display closed while reading the selection\"");
    let kept = RefCell::new(None);
    assert_eq!(ended(&|answer| { *kept.borrow_mut() = Some(answer); Some(Woke::Quit) }), "quit");
    kept.take().expect("kept")(Ok(Some("late".into())));
    assert_eq!(eval(&mut vm, "got"), "nil", "a late text is nobody's");
}

/// Where the turn may not park, an owner that never answers ends the wait at
/// its deadline.
#[test]
fn a_text_read_nobody_answers_ends_at_its_deadline() {
    let (mut vm, state) = vm_with_clipboard(State::default());
    let began = std::time::Instant::now();
    assert_eq!(eval(&mut vm, "(condition-case e (romacs--clipboard-text) (error e))"), "(error \"The program that owns the selection did not answer\")");
    assert!(began.elapsed() >= Duration::from_secs(1));
    assert_eq!(state.borrow().asked.len(), 1);
}
