//! `process-attributes` and `list-system-processes` over this system's own
//! process table (`host/proc_table.rs`): the keys of its sysdep.c branch in
//! their order, this VM's own record, and a child's, which a live session's
//! checkpoint relies on to tell it alive
//! (lisp/session/restart/romacs-checkpoint-write.el `romacs-checkpoint--proc-info`).
//! On Linux `substrate_oracle.rs` compares the values with pinned GNU's;
//! this needs no GNU.
use romacs_vm::Vm;

/// The branch's keys, last consed first.
#[cfg(target_os = "linux")]
const KEYS: &str = "(args pmem rss vsize thcount nice pri pcpu etime start ctime cstime cutime time stime utime \
                    cmajflt cminflt majflt minflt tpgid ttname sess pgrp ppid state comm group egid user euid)";
#[cfg(target_os = "macos")]
const KEYS: &str = "(args pmem thcount rss vsize pcpu etime start nice majflt time stime utime \
                    tpgid pgrp ppid state comm group egid user euid)";

/// Keys KEYS leaves out: Darwin gives `ttname` only with a controlling
/// terminal, which a test may lack.
const OPTIONAL: &str = if cfg!(target_os = "macos") { "(ttname)" } else { "()" };

/// This process's states: Linux tells its first thread's, which waits
/// while another runs the test, and Darwin the whole process's.
const STATES: &str = if cfg!(target_os = "macos") { r#"("R")"# } else { r#"("R" "S" "D")"# };

#[test]
fn the_vm_and_its_child_have_gnus_attributes() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let got = vm.eval_source(&format!(r#"(let* ((exec-suffixes '("")) (p (make-process :name "attrs" :command '("/bin/sleep" "30") :connection-type 'pipe :noquery t))
           (a (process-attributes (emacs-pid)))
           (c (process-attributes (process-id p))))
      (prog1 (list (delq nil (mapcar (lambda (x) (unless (memq (car x) '{OPTIONAL}) (car x))) a))
                   (equal (cdr (assq 'euid a)) (user-uid))
                   (equal (cdr (assq 'user a)) (user-login-name (user-uid)))
                   (and (member (cdr (assq 'state a)) '{STATES}) t)
                   (and (memq (emacs-pid) (list-system-processes)) t)
                   (equal (cdr (assq 'ppid c)) (emacs-pid))
                   (cdr (assq 'comm c))
                   (cdr (assq 'args c))
                   (> (cdr (assq 'thcount a)) 0)
                   (time-less-p (cdr (assq 'start a)) nil)
                   (process-attributes -1))
        (delete-process p)))"#))
        .and_then(romacs_vm::Local::display).unwrap();
    assert_eq!(got, format!(r#"({KEYS} t t t t t "sleep" "/bin/sleep 30" t t nil)"#));
}

/// GNU lists /proc's processes as read, and the Darwin kernel's last record
/// first: so stand process 1 and this one, which both outlive the test.
#[test]
fn processes_are_listed_in_gnus_order() {
    let me = i32::try_from(std::process::id()).unwrap();
    let table = romacs_vm::host::process_ids().unwrap();
    // The kernel lists /proc by rising pid.
    if cfg!(target_os = "linux") { assert!(table.is_sorted()); }
    let at = |pid| table.iter().position(|&p| p == pid).unwrap();
    let first_leads = (at(1) < at(me)) == cfg!(target_os = "linux");
    let mut vm = Vm::new();
    let got = vm.eval_source("(let ((pids (list-system-processes))) (list (and (memq 1 pids) t) (and (memq (emacs-pid) (memq 1 pids)) t)))")
        .and_then(romacs_vm::Local::display).unwrap();
    assert_eq!(got, if first_leads { "(t t)" } else { "(t nil)" });
}
