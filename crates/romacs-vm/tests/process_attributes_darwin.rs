//! `process-attributes` and `list-system-processes` on macOS, from the
//! kernel's process records (`host/proc_table/darwin.rs`): the keys
//! of sysdep.c's Darwin branch in its order (`ttname` only with a
//! controlling terminal, which a test may lack), this VM's own record, and a
//! child's, which a live session's checkpoint relies on to tell it alive
//! (lisp/session/restart/romacs-checkpoint-write.el `romacs-checkpoint--proc-info`).
#![cfg(target_os = "macos")]
use romacs_vm::Vm;

#[test]
fn the_vm_and_its_child_have_gnus_darwin_attributes() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let got = vm.eval_source(r#"(let* ((exec-suffixes '("")) (p (make-process :name "attrs" :command '("/bin/sleep" "30") :connection-type 'pipe :noquery t))
           (a (process-attributes (emacs-pid)))
           (c (process-attributes (process-id p))))
      (prog1 (list (delq nil (mapcar (lambda (x) (unless (eq (car x) 'ttname) (car x))) a))
                   (equal (cdr (assq 'euid a)) (user-uid))
                   (equal (cdr (assq 'user a)) (user-login-name))
                   (cdr (assq 'state a))
                   (and (memq (emacs-pid) (list-system-processes)) t)
                   (equal (cdr (assq 'ppid c)) (emacs-pid))
                   (cdr (assq 'comm c))
                   (cdr (assq 'args c))
                   (> (cdr (assq 'thcount a)) 0)
                   (time-less-p (cdr (assq 'start a)) nil)
                   (process-attributes -1))
        (delete-process p)))"#)
        .and_then(romacs_vm::Local::display).unwrap();
    assert_eq!(got, r#"((args pmem thcount rss vsize pcpu etime start nice majflt time stime utime tpgid pgrp ppid state comm group egid user euid) t t "R" t t "sleep" "/bin/sleep 30" t t nil)"#);
}

/// GNU conses the kernel's records in order, so the last is first: launchd
/// and this process, which both outlive the test, are listed the other way
/// round from the kernel's own list.
#[test]
fn processes_are_listed_last_record_first() {
    let me = i32::try_from(std::process::id()).unwrap();
    let kernel = romacs_vm::host::process_ids().unwrap();
    let at = |pid| kernel.iter().position(|&p| p == pid).unwrap();
    let launchd_first = at(1) < at(me);
    let mut vm = Vm::new();
    let got = vm.eval_source("(let ((pids (list-system-processes))) (list (and (memq 1 pids) t) (and (memq (emacs-pid) (memq 1 pids)) t)))")
        .and_then(romacs_vm::Local::display).unwrap();
    assert_eq!(got, if launchd_first { "(t nil)" } else { "(t t)" });
}
