//! A frozen string's text property names its own region, through a handle
//! of the property store. That cycle keeps no region: one lives by what
//! names it from outside, and never dies while something does.
use super::*;

fn vm() -> Vm {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().expect("prelude");
    eval(&mut vm, "(setq gc-cons-threshold 1000000000 live nil)");
    vm.collect(&mut []);
    vm
}

fn eval(vm: &mut Vm, source: &str) -> String {
    vm.eval_source(source).and_then(crate::Local::display).unwrap_or_else(|e| format!("ERROR {e}"))
}

/// A full collection by name.
type Full = (&'static str, fn(&mut Vm));

/// Each kind of collection that must decide the same.
const FULLS: [Full; 4] = [
    ("one thread", |vm| { vm.set_gc_threads(1); vm.collect(&mut []); }),
    ("four threads", |vm| { vm.set_gc_threads(4); vm.collect(&mut []); }),
    ("compacting", Vm::collect_compacting),
    ("after a minor", |vm| { assert!(vm.collect_minor(&[])); vm.collect(&mut []); }),
];

/// CHECK on a VM of its own for each full collection, verified and not.
fn each_full(check: impl Fn(&mut Vm, &dyn Fn(&mut Vm), &str)) {
    for verify in [true, false] {
        for (name, full) in FULLS {
            let mut vm = vm();
            vm.set_gc_verify(verify);
            check(&mut vm, &full, &format!("{name}, verify {verify}"));
        }
    }
}

/// A list whose string has VALUE, frozen with it, as a property.
fn propertied(value: &str) -> String {
    format!("(freeze (list (propertize \"text\" 'face {value})))")
}

const CYCLE: &str = "(let ((s (copy-sequence \"text\")) (l (list nil))) (setcar l s) (put-text-property 0 4 'face l s) (freeze (list s)))";

#[test]
fn a_region_only_its_own_properties_name_is_freed() {
    let shapes = [propertied("(list 'bold 'live)"), propertied("(concat \"a\" \"b\")"), propertied("(make-symbol \"own\")"),
                  propertied("(propertize \"in\" 'face (list 'inner))"), CYCLE.to_string()];
    each_full(|vm, full, how| {
        let slots = vm.store_pool.live_slots();
        for shape in &shapes {
            eval(vm, &format!("(setq live {shape})"));
            for _ in 0..10 { eval(vm, &format!("(progn {shape} nil)")); }
            assert_eq!(vm.regions.live(), 11, "{shape}, {how}");
            full(vm);
            assert_eq!(vm.regions.live(), 1, "{shape}, {how}: the one held stays");
            assert_eq!(eval(vm, "(progn (setq live (car live)) (prog1 (substring-no-properties live) (setq live nil)))"), "\"text\"", "{shape}, {how}");
            full(vm);
            assert_eq!((vm.regions.live(), vm.store_pool.live_slots()), (0, slots), "{shape}, {how}: all freed");
        }
    });
}

/// Whatever still names one of the region's values keeps it whole, though
/// the frozen string itself is dropped: a value, text that shares the
/// string's property set, and what only a later round of the mark reaches.
#[test]
fn a_region_named_from_outside_stays() {
    let holders = [
        ("a value", "(setq live (get-text-property 0 'face (car f)))", "live"),
        ("a string", "(setq live (substring (car f) 1 3))", "(get-text-property 0 'face live)"),
        ("a buffer", "(with-current-buffer (get-buffer-create \"live\") (insert (car f)))", "(with-current-buffer \"live\" (get-text-property 2 'face))"),
        ("a weak table", "(progn (setq live (list (list 'k) (make-hash-table :test 'eq :weakness 'key))) (puthash (car live) (get-text-property 0 'face (car f)) (car (cdr live))))",
         "(gethash (car live) (car (cdr live)))"),
        ("undo", "(with-current-buffer (get-buffer-create \"live\") (buffer-enable-undo) (insert (car f)) (delete-region 1 5))",
         "(with-current-buffer \"live\" (let ((l buffer-undo-list) found) (while l (if (stringp (car-safe (car l))) (setq found (get-text-property 0 'face (car (car l))))) (setq l (cdr l))) found))"),
    ];
    each_full(|vm, full, how| {
        for (name, hold, read) in &holders {
            eval(vm, &format!("(progn (let ((f {})) {hold}) nil)", propertied("(list 'bold 'live)")));
            // A dead string and a dead region of its own beside it.
            eval(vm, &format!("(progn (substring (car {}) 1 3) nil)", propertied("(list 'dead)")));
            for _ in 0..2 {
                full(vm);
                assert_eq!(eval(vm, read), "(bold live)", "{name}, {how}");
                assert_eq!(vm.regions.live(), 1, "{name}, {how}: the dead one is freed");
            }
            eval(vm, "(progn (setq live nil) (if (get-buffer \"live\") (kill-buffer \"live\")))");
            full(vm);
            assert_eq!(vm.regions.live(), 0, "{name}, {how}: dropped");
        }
    });
}

/// A handle outside the VM's objects still counts as a root, whatever the
/// region's own strings hold.
#[test]
fn a_handle_outside_the_vm_keeps_a_region() {
    each_full(|vm, full, how| {
        let value = vm.eval_source_raw(&format!("(get-text-property 0 'face (car {}))", propertied("(list 'bold 'live)"))).unwrap();
        assert!(value.is_frozen());
        let handle = vm.intern_store_val(value);
        full(vm);
        assert_eq!(vm.regions.live(), 1, "{how}");
        assert_eq!(vm.display(vm.store_pool.resolve(&handle)).unwrap(), "(bold live)", "{how}");
        drop(handle);
        full(vm);
        assert_eq!(vm.regions.live(), 0, "{how}: the handle dropped");
    });
}

/// Twice as many replies as there are ids, one of them held throughout.
#[test]
fn dropped_propertied_values_never_use_up_the_ids() {
    let mut vm = vm();
    eval(&mut vm, &format!("(setq live {})", propertied("(list 'bold 'live)")));
    let rounds = 2 * MAX_REGIONS;
    assert_eq!(eval(&mut vm, &format!("(dotimes (i {rounds}) {})", propertied("(list i)"))), "nil");
    assert!(vm.regions.live() < MAX_REGIONS / 2, "{} regions live", vm.regions.live());
    vm.collect(&mut []);
    assert_eq!(vm.regions.live(), 1);
    assert_eq!(eval(&mut vm, "(get-text-property 0 'face (car live))"), "(bold live)");
}

/// The count can stop anywhere in a dead region, having added no root, and
/// skips a region the mark reached.
#[test]
fn counting_a_dead_region_stops_anywhere() {
    let mut vm = vm();
    eval(&mut vm, "(progn (freeze (let (all) (dotimes (i 1000) (setq all (cons (propertize \"x\" 'face (list i)) all))) all)) nil)");
    let count = |marks: &[bool], limit: usize| {
        let (mut looks, mut roots) = (0, Vec::new());
        let done = vm.external_store_roots(&mut roots, |v| !v.is_frozen(), |_| false, marks, || { looks += 1; looks > limit });
        (done.is_some(), looks, roots.len())
    };
    let (done, whole, roots) = count(&[], usize::MAX);
    assert!(done && roots == 0 && whole > 2000, "{whole} looks, {roots} roots");
    for limit in [0, whole / 4, whole - 1500, whole - 1] {
        assert_eq!(count(&[], limit), (false, limit + 1, 0));
    }
    // Reached, its strings are not read: here its values would be roots.
    let (done, skipped, roots) = count(&[true, true], usize::MAX);
    assert!(done && roots == 1000 && skipped < whole - 1000, "{skipped} of {whole} looks, {roots} roots");
}
