use romacs_vm::Vm;

/// A numeric LIMIT bounds the walk over runs with equal properties in
/// alternating orders: its cost does not grow with the text past LIMIT.
#[test]
fn property_change_walks_stop_at_limit() {
    let runs = |n: usize| format!("(dotimes (_ {n}) (insert (propertize \"a\" 'p 1 'q 2) (propertize \"b\" 'q 2 'p 1)))");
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
