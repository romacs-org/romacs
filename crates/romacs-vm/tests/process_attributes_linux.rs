//! `process-attributes` and `list-system-processes` on Linux, from /proc
//! (`host/proc_table/linux.rs`): the keys of sysdep.c's GNU/Linux branch in
//! its order, this VM's own record, and a child's. `substrate_oracle.rs`
//! compares the values with pinned GNU's; this needs no GNU.
#![cfg(target_os = "linux")]
use romacs_vm::Vm;

#[test]
fn the_vm_and_its_child_have_gnus_linux_attributes() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let got = vm.eval_source(r#"(let* ((p (make-process :name "attrs" :command '("/bin/sleep" "30") :connection-type 'pipe :noquery t))
           (a (process-attributes (emacs-pid)))
           (c (process-attributes (process-id p))))
      (prog1 (list (mapcar #'car a)
                   (equal (cdr (assq 'euid a)) (user-uid))
                   (equal (cdr (assq 'user a)) (user-login-name))
                   (length (cdr (assq 'state a)))
                   (and (memq (emacs-pid) (list-system-processes)) t)
                   (equal (cdr (assq 'ppid c)) (emacs-pid))
                   (cdr (assq 'comm c))
                   (cdr (assq 'args c))
                   (> (cdr (assq 'thcount a)) 0)
                   (time-less-p (cdr (assq 'start a)) nil)
                   (process-attributes -1))
        (delete-process p)))"#)
        .and_then(romacs_vm::Local::display).unwrap();
    assert_eq!(got, r#"((args pmem rss vsize thcount nice pri pcpu etime start ctime cstime cutime time stime utime cmajflt cminflt majflt minflt tpgid ttname sess pgrp ppid state comm group egid user euid) t t 1 t t "sleep" "/bin/sleep 30" t t nil)"#);
}

/// GNU gives /proc's order, in which the kernel lists processes by rising pid.
#[test]
fn processes_are_listed_in_procs_order() {
    let mut vm = Vm::new();
    let got = vm.eval_source("(let ((pids (list-system-processes))) (list (< 1 (length pids)) (equal pids (sort (copy-sequence pids) '<))))")
        .and_then(romacs_vm::Local::display).unwrap();
    assert_eq!(got, "(t t)");
}
