//! What a session leaves when it ends without destroying its heap
//! (`SessionVm`): its children end and its databases close as an ordinary
//! VM's do, though Lisp still held them.
use romacs_vm::{SessionVm, Vm};
use std::path::Path;
use std::time::{Duration, Instant};
#[path = "support/gnu_lisp.rs"]
mod gnu_lisp;
use gnu_lisp::gnu_lisp;
include!("support/eval_ok.rs");

/// PATH as a Lisp string.
fn lisp(path: &Path) -> String {
    format!("{:?}", path.to_str().unwrap())
}

fn present(pid: i32) -> bool {
    rustix::process::Pid::from_raw(pid).is_some_and(|pid| rustix::process::test_kill_process(pid).is_ok())
}

fn wait_until(what: &str, mut done: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(10);
    while !done() {
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(5));
    }
}

#[test]
fn the_end_hangs_up_every_child() {
    let mut vm = SessionVm::new(gnu_lisp(&[]));
    let scratch = tempfile::tempdir().unwrap();
    let job = scratch.path().join("job");
    let pids = eval(&mut vm, &format!(r#"(progn (setq default-directory "/")
        (setq t-live (list (make-process :name "pipe" :command '("sleep" "60") :connection-type 'pipe :noquery t)
                           (make-process :name "pty" :command '("sleep" "60") :connection-type 'pty :noquery t)))
        (romacs--process-start '("/bin/sh" "-c" "echo $$ > \"$0\"; exec sleep 60" {}) "" "/" 60)
        (mapcar #'process-id t-live))"#, lisp(&job)));
    let mut pids: Vec<i32> = pids.trim_matches(['(', ')']).split_whitespace().map(|pid| pid.parse().unwrap()).collect();
    wait_until("the CLI job", || std::fs::read_to_string(&job).is_ok_and(|pid| pid.ends_with('\n')));
    pids.push(std::fs::read_to_string(&job).unwrap().trim().parse().unwrap());
    assert!(pids.iter().all(|&pid| present(pid)));
    drop(vm);
    wait_until("the children's end", || !pids.iter().any(|&pid| present(pid)));
}

/// A database in WAL mode, with a committed row, an open transaction and a
/// result set half read, all still held by Lisp.
fn leave_open(vm: &mut Vm, file: &Path) {
    eval(vm, &format!(r#"(progn (setq t-db (sqlite-open {}))
        (sqlite-pragma t-db "journal_mode = wal")
        (sqlite-execute t-db "create table t (a)")
        (sqlite-execute t-db "insert into t values (1), (2)")
        (setq t-set (sqlite-select t-db "select a from t" nil 'set))
        (sqlite-next t-set)
        (sqlite-transaction t-db)
        (sqlite-execute t-db "insert into t values (3)"))"#, lisp(file)));
}

#[test]
fn the_end_closes_databases_lisp_still_holds() {
    let scratch = tempfile::tempdir().unwrap();
    let file = scratch.path().join("t.db");
    let mut vm = SessionVm::new(Vm::new());
    leave_open(&mut vm, &file);
    let log = scratch.path().join("t.db-wal");
    assert!(log.exists(), "the database logs ahead");
    drop(vm);
    assert!(!log.exists(), "the last close moves the log into the database");
    let mut next = Vm::new();
    assert_eq!(eval(&mut next, &format!(r#"(sqlite-select (sqlite-open {}) "select a from t")"#, lisp(&file))), "((1) (2))");
}
