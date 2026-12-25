//! `process-thread` through the code that reads it, in `romacs-vm-gui -Q
//! --batch` against pinned GNU's `emacs -Q --batch`: the process menu, with
//! real processes of each kind. Romacs is the threadless build: a process's
//! thread is nil, so the menu's Thread column is `--` where pinned GNU's is
//! `Main`.
#[path = "../../romacs-vm/tests/support/fast_tempdir.rs"]
mod fast_tempdir;
#[path = "support/installed.rs"]
mod installed;
use fast_tempdir::fast_tempdir;
use std::process::Command;

/// An accepted client takes its server's lock (process.c:5116): with no
/// thread to lock to, none.
#[test]
fn an_accepted_client_has_no_lock() {
    let form = r#"(let* (clients
                         (server (make-network-process :name "srv" :server t :host "127.0.0.1" :service t :noquery t
                                                       :log (lambda (_server client _message) (push client clients))))
                         (port (process-contact server :service)))
       (let ((client (make-network-process :name "c" :host "127.0.0.1" :service port :noquery t)))
         (while (null clients) (accept-process-output nil 0.05))
         (prin1 (list (process-thread server) (process-thread (car clients))))
         (delete-process client)))"#;
    let temp = fast_tempdir("process-thread-accept-");
    let dir = temp.path().to_path_buf();
    let output = Command::new(installed::romacs()).args(["-Q", "--batch", "--eval", form]).current_dir(&dir)
        .env("HOME", &dir).output().unwrap();
    assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
    assert_eq!(String::from_utf8(output.stdout).unwrap(), "(nil nil)");
}
