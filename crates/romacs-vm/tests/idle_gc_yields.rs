//! An idle collection yields to a key. A key that comes at any of its looks,
//! the first, one in its mark or the last before its sweep, ends it at once;
//! and on a big heap of conses or vectors its mark looks within a frame of
//! the evaluator's CPU time (CPU time, so load on the host does not count).
//! A big vector or strong hash table is traced in parts and a weak table's
//! rounds look too. A buffer's properties are traced whole, between two
//! looks unbroken: that shape is printed, not held to the frame.
use romacs_vm::{HostEvent, HostFrame, HostInput, Vm, WindowEnd};
use std::cell::RefCell;
use std::rc::Rc;
use std::time::Duration;

/// A host with no key, which notes the evaluator's CPU time at each of
/// the collection's looks for one.
struct Timed(Rc<RefCell<Vec<Duration>>>);
impl HostInput for Timed {
    fn input_pending(&mut self) -> bool { false }
    fn key_pending(&mut self) -> bool {
        self.0.borrow_mut().push(romacs_vm::host::thread_cpu_time());
        false
    }
    fn redisplay(&mut self, _: HostFrame) -> Result<Vec<WindowEnd>, String> { Ok(vec![]) }
    fn next_event(&mut self, _: Option<Duration>) -> Result<HostEvent, String> { Err("no events".into()) }
}

/// A host whose key comes at its look AT, noting the CPU time of that look.
struct KeyAt { looks: usize, at: usize, came: Rc<RefCell<Option<Duration>>> }
impl HostInput for KeyAt {
    fn input_pending(&mut self) -> bool { false }
    fn key_pending(&mut self) -> bool {
        self.looks += 1;
        if self.looks < self.at { return false; }
        self.came.borrow_mut().get_or_insert_with(romacs_vm::host::thread_cpu_time);
        true
    }
    fn redisplay(&mut self, _: HostFrame) -> Result<Vec<WindowEnd>, String> { Ok(vec![]) }
    fn next_event(&mut self, _: Option<Duration>) -> Result<HostEvent, String> { Err("no events".into()) }
}

/// A heap from SETUP, collected, then as much garbage again, on THREADS.
fn big_heap(setup: &str, threads: usize) -> Vm {
    let mut vm = Vm::new();
    vm.set_gc_threads(threads);
    vm.eval_source(setup).unwrap();
    vm.collect_garbage();
    litter(&mut vm);
    vm
}

/// Garbage on VM's heap for a collection to free.
fn litter(vm: &mut Vm) {
    vm.eval_source("(let ((i 0)) (while (< i 1000000) (cons i (make-vector 2 i)) (setq i (1+ i))))").unwrap();
}

/// The CPU time from the look at which a key comes, AT, to the end of the
/// idle collection of VM it ends, which leaves the heap as it was.
fn key_served(vm: &mut Vm, at: usize) -> Duration {
    let came = Rc::new(RefCell::new(None));
    vm.set_host_input(Some(Box::new(KeyAt { looks: 0, at, came: came.clone() })));
    assert!(!vm.collect_garbage_until_key(), "a key at look {at} ends it");
    let end = romacs_vm::host::thread_cpu_time();
    vm.set_host_input(None);
    let came = came.borrow().expect("it looked");
    end.checked_sub(came).expect("thread CPU time is monotonic")
}

/// An idle collection of VM, from its start: the longest stretch of CPU
/// time before a look or between two in its mark, and its tail, from the
/// last look of its mark to the look its record takes once it is over,
/// which no key can cut short.
fn idle_collection(vm: &mut Vm) -> (Duration, Duration, usize) {
    let looks = Rc::new(RefCell::new(Vec::new()));
    vm.set_host_input(Some(Box::new(Timed(looks.clone()))));
    let start = romacs_vm::host::thread_cpu_time();
    assert!(vm.collect_garbage_until_key(), "no key: it collects");
    vm.set_host_input(None);
    let mut times = vec![start];
    times.extend(looks.borrow().iter().copied());
    let gaps: Vec<Duration> = times.windows(2)
        .map(|w| w[1].checked_sub(w[0]).expect("thread CPU time is monotonic"))
        .collect();
    let (tail, mark) = gaps.split_last().expect("the record looks");
    (mark.iter().copied().max().unwrap_or_default(), *tail, gaps.len())
}

/// A frame at 120 Hz.
const FRAME: Duration = Duration::from_millis(8);

const SHAPES: [(&str, &str); 5] = [
    ("list", "(defvar kept nil) (let ((i 0)) (while (< i 3000000) (setq kept (cons (cons i i) kept)) (setq i (1+ i))))"),
    ("vector", "(defvar kept (make-vector 4000000 nil)) (let ((i 0)) (while (< i 4000000) (aset kept i (list i)) (setq i (1+ i))))"),
    ("hash", "(defvar kept (make-hash-table :size 1000000)) (let ((i 0)) (while (< i 1000000) (puthash i (list i) kept) (setq i (1+ i))))"),
    ("weak", "(defvar kept (make-hash-table :weakness 'key :size 1000000)) (defvar keys nil)
              (let ((i 0)) (while (< i 1000000) (let ((k (list i))) (if (= 0 (% i 2)) (setq keys (cons k keys))) (puthash k (list i) kept)) (setq i (1+ i))))"),
    ("buffer", "(set-buffer (get-buffer-create \"big\")) (let ((i 0)) (while (< i 200000) (insert (propertize \"some text \" 'face (list i))) (setq i (1+ i))))"),
];

/// The heaps take most of the time to build, so each serves all it can: a
/// collection a key ended leaves its heap as it was for the next key.
#[test]
fn an_idle_collection_looks_within_a_frame_and_a_key_ends_it_at_once() {
    let mut over = Vec::new();
    for threads in [1, 4] {
        for (name, setup) in SHAPES {
            let mut vm = big_heap(setup, threads);
            let (longest, tail, looks) = idle_collection(&mut vm);
            eprintln!("{name:6} threads {threads}: longest gap {longest:?}, tail {tail:?}, looks {looks}");
            if longest > FRAME {
                over.push(format!("{name} on {threads}: {longest:?}"));
            }
            // One in its mark, early enough that every run comes to it: on
            // more threads the coordinator looks as it waits, so a buffer
            // can take as few as fifty. Its last look before the sweep, the
            // one before the record's: the same in each run on one thread
            // over a heap made alike, which looks only as its work comes.
            let mut ats = vec![1, 20];
            if threads == 1 {
                drop(vm);
                vm = big_heap(setup, threads);
                ats.push(looks - 1);
            } else {
                litter(&mut vm);
            }
            for at in ats {
                let served = key_served(&mut vm, at);
                assert!(served <= Duration::from_millis(2), "{name} on {threads}, key at look {at}: {served:?}");
            }
        }
    }
    assert!(over.is_empty(), "past a frame between two looks: {over:?}");
}

/// The first key check cannot wait for the full property scan. After
/// two cancellations the next mark must keep live owners and free the rest.
#[test]
fn the_property_root_scan_yields_and_the_next_collection_is_complete() {
    let mut vm = Vm::new();
    vm.set_gc_threads(4);
    vm.eval_source("(progn
      (defvar kept nil)
      (let ((i 0))
        (while (< i 120000)
          (setq kept (cons (propertize \"x\" 'face (cons i 'live)) kept)
                i (1+ i)))))").unwrap();
    vm.collect_garbage();
    vm.eval_source("(let ((i 0)) (while (< i 30000)
                     (propertize \"x\" 'face (cons i 'dead)) (setq i (1+ i))))").unwrap();
    let before = vm.heap_stats();
    let came = Rc::new(RefCell::new(None));
    vm.set_host_input(Some(Box::new(KeyAt { looks: 0, at: 1, came: came.clone() })));
    let start = romacs_vm::host::thread_cpu_time();
    assert!(!vm.collect_garbage_until_key());
    let first = came.borrow().expect("it checked the host").checked_sub(start).expect("thread CPU time is monotonic");
    assert!(!vm.collect_garbage_until_key(), "the same key is still waiting");
    assert_eq!(vm.heap_stats().collections, before.collections);
    assert_eq!(vm.heap_stats().reclaimed, before.reclaimed);
    vm.set_host_input(None);
    vm.collect_garbage();
    assert!(vm.heap_stats().reclaimed.saturating_sub(before.reclaimed) >= 30_000);
    let value = vm.eval_source("(list (get-text-property 0 'face (car kept))
                                     (get-text-property 0 'face (nth 119999 kept)))").unwrap();
    assert_eq!(value.display().unwrap(), "((119999 . live) (0 . live))");
    assert!(first <= FRAME, "time before the first input check was {first:?}");
}

/// Counting what a big dead region's strings own looks for a key within a
/// frame too. Ended there, the region stays; the next collection frees it.
#[test]
fn a_dead_regions_property_scan_yields_and_the_next_collection_frees_it() {
    let mut vm = Vm::new();
    vm.set_gc_threads(1);
    vm.eval_source("(progn (defvar kept nil) (let ((i 0) all) (while (< i 200000)
                      (setq all (cons (propertize \"x\" 'face (list i)) all) i (1+ i)))
                      (setq kept (freeze all))))").unwrap();
    vm.collect_garbage();
    vm.eval_source("(setq kept nil)").unwrap();
    let regions = |vm: &mut Vm| vm.eval_source("(length (romacs--frozen-regions))").unwrap().as_integer().unwrap();
    // Its strings and their runs take 400,000 of the mark's steps, some 195 looks.
    for at in [20, 100, 180] {
        vm.set_host_input(Some(Box::new(KeyAt { looks: 0, at, came: Rc::default() })));
        assert!(!vm.collect_garbage_until_key(), "a key at look {at} ends it");
        vm.set_host_input(None);
        assert_eq!(regions(&mut vm), 1, "ended at look {at}");
    }
    let looks = Rc::new(RefCell::new(vec![romacs_vm::host::thread_cpu_time()]));
    vm.set_host_input(Some(Box::new(Timed(looks.clone()))));
    assert!(vm.collect_garbage_until_key(), "no key: it collects");
    vm.set_host_input(None);
    assert_eq!(regions(&mut vm), 0);
    let gaps: Vec<Duration> = looks.borrow().windows(2).map(|w| w[1].checked_sub(w[0]).expect("thread CPU time is monotonic")).collect();
    let (_, mark) = gaps.split_last().expect("the record looks");
    let longest = mark.iter().max().expect("the mark looks");
    assert!(gaps.len() > 180 && *longest <= FRAME, "{} looks, longest gap {longest:?}", gaps.len());
}
