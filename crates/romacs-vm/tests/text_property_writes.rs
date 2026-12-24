//! The text-property writers (textprop.c `add_text_properties_1`,
//! `set_text_properties`, `Fremove_text_properties`,
//! `Fremove_list_of_text_properties`) must answer as pinned GNU does: their
//! return values, the buffer's modified state and counts, its undo records,
//! its hooks and its read-only refusals, over text whose runs already have
//! the properties, have others, or have them in part.
//!
//! GNU leaves intervals unmerged, which `object-intervals` and the undo
//! records of a later change show; a case reads each character's properties
//! and records undo on text whose intervals are its runs.
use romacs_vm::Vm;

/// Each character's properties of the current buffer or of a string.
const PLISTS: &str = "(defun tpw-plists (&optional object) \
    (let ((n (if (stringp object) (length object) (buffer-size))) (first (if (stringp object) 0 1)) (out nil)) \
      (dotimes (i n) (push (text-properties-at (+ first i) object) out)) \
      (nreverse out)))";

fn agree(body: &str) {
    let source = format!("(progn {PLISTS} {body})");
    let oracle = std::env::var("ROMACS_GNU_ORACLE").expect("pinned GNU oracle");
    let output = std::process::Command::new(&oracle).args(["-Q", "--batch", "--eval", &format!("(prin1 {source})")]).output().unwrap();
    assert!(output.status.success(), "{body}: {}", String::from_utf8_lossy(&output.stderr));
    let expected = String::from_utf8(output.stdout).unwrap();
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let actual = vm.eval_source(&source).and_then(romacs_vm::Local::display);
    assert_eq!(actual.as_deref(), Ok(expected.as_str()), "{body}");
}

/// A numeric LIMIT bounds the walk over runs with equal properties in
/// alternating orders, as GNU's does: the answer is GNU's, and its cost
/// does not grow with the text past LIMIT.
#[test]
fn property_change_walks_stop_at_limit() {
    let runs = |n: usize| format!("(dotimes (_ {n}) (insert (propertize \"a\" 'p 1 'q 2) (propertize \"b\" 'q 2 'p 1)))");
    agree(&format!("(with-temp-buffer {} (list (next-property-change 1 nil 3) (next-property-change 1) \
           (previous-property-change 9 nil 7) (previous-property-change 9)))", runs(4)));
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.eval_source(&format!("(progn (set-buffer (get-buffer-create \"limit\")) {})", runs(20_000))).unwrap();
    // The fastest of a few samples, so a preempted one cannot fail it.
    let mut time = |form: &str| (0..3).map(|_| {
        let started = std::time::Instant::now();
        vm.eval_source(&format!("(dotimes (_ 50) {form})")).unwrap();
        started.elapsed()
    }).min().unwrap();
    let (whole, bounded) = (time("(next-property-change 1)"), time("(next-property-change 1 nil 2)"));
    assert!(bounded * 20 < whole, "next: bounded {bounded:?}, whole {whole:?}");
    let (whole, bounded) = (time("(previous-property-change (point-max))"), time("(previous-property-change (point-max) nil (1- (point-max)))"));
    assert!(bounded * 20 < whole, "previous: bounded {bounded:?}, whole {whole:?}");
}
