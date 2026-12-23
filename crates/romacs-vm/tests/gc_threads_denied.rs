//! A system that refuses a thread costs a collection its threads, never the
//! process: it marks on one and drops what it freed itself, through the VM's
//! end, and takes threads again once it can have them. A process of its own:
//! the limit is a whole process's.

// Linux's: RLIMIT_NPROC refuses threads there; on macOS it counts processes only.
#![cfg(target_os = "linux")]

#[path = "support/own_test.rs"]
mod own_test;
use romacs_vm::Vm;
use rustix::process::{Resource, Rlimit, getrlimit, setrlimit};

fn collector_threads() -> usize {
    std::fs::read_dir("/proc/self/task").unwrap()
        .filter(|task| std::fs::read_to_string(task.as_ref().unwrap().path().join("comm")).is_ok_and(|name| name.starts_with("romacs-gc")))
        .count()
}

const COLLECT: &str = "(progn (dotimes (_ 20000) (make-string 64 ?x)) (garbage-collect) (length kept))";

fn collected(vm: &mut Vm) {
    assert_eq!(vm.eval_source(COLLECT).unwrap().display().unwrap(), "50000");
}

#[test]
fn a_collection_refused_its_threads_does_without() {
    if !own_test::alone(module_path!(), "a_collection_refused_its_threads_does_without") { return; }
    let limit = getrlimit(Resource::Nproc);
    setrlimit(Resource::Nproc, Rlimit { current: Some(0), maximum: limit.maximum }).unwrap();
    assert!(std::thread::Builder::new().spawn(|| ()).is_err(), "the limit binds this user: root's does not");
    let session = |verify| {
        let mut vm = Vm::new();
        vm.set_gc_threads(4);
        vm.set_gc_verify(verify);
        vm.eval_source("(setq kept (make-list 50000 1.5))").unwrap();
        collected(&mut vm);
        vm
    };
    drop(session(true));
    let mut vm = session(false);
    assert_eq!(collector_threads(), 0);
    setrlimit(Resource::Nproc, limit).unwrap();
    collected(&mut vm);
    assert!(collector_threads() >= 3, "a refusal is not kept");
}
