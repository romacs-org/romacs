//! A planned restart's last steps. From its successor's start to its own end
//! the old session's turn waits, for a supervisor's start and for what its
//! hooks wait on, and other turns run and edit. What they type is in the
//! image, or in a checkpoint the end leaves.
use super::{Step, TurnId, Vm, Wait, bootstrap, host_wait, quoted, text};
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};

const RESTART: TurnId = TurnId(1);

/// Every regular file below DIR.
fn files(dir: &Path) -> Vec<PathBuf> {
    std::fs::read_dir(dir).unwrap().map(|e| e.unwrap().path())
        .flat_map(|p| if p.is_dir() { files(&p) } else if p.is_file() { vec![p] } else { vec![] }).collect()
}

/// A session of a typed text, `late`, and an edited file, about to restart:
/// server SERVER's, whose supervisor `systemd-run` starts, slowly, or no
/// server's with nil. `t-phase` is nil until its successor is being started.
fn session(root: &Path, server: &str) -> Vm {
    std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let run = root.join("systemd-run");
    std::fs::write(&run, "#!/bin/sh\nsleep 0.05\ntouch \"$STARTED\"\n").unwrap();
    std::fs::set_permissions(&run, std::fs::Permissions::from_mode(0o700)).unwrap();
    std::fs::write(root.join("file.txt"), "on disk\n").unwrap();
    let mut vm = bootstrap(false, false, 0);
    vm.set_host_parking(true);
    vm.set_session_host(Some(Box::new(|code| std::panic::panic_any(code))));
    text(&mut vm, &format!(r#"(progn
      (require 'warm-restart)
      (require 'romacs-checkpoint)
      (defvar romacs-server-name nil)
      (defvar t-phase nil)
      (setq root (file-name-as-directory {root}) romacs-server-name {server}
            warm-restart-directory root romacs-checkpoint-directory (concat root "checkpoints/")
            auto-save-list-file-name nil
            exec-path (cons root exec-path) romacs-restart-command '("/bin/true"))
      (setenv "INVOCATION_ID" "a unit's")
      (setenv "XDG_STATE_HOME" root)
      (setenv "STARTED" (concat root "started"))
      (advice-add 'warm-restart--check-first :override #'ignore)
      ;; Elsewhere a supervisor is started without a wait: none here.
      (unless (eq system-type 'gnu/linux) (advice-add 'romacs-restart--supervise :override #'ignore))
      (advice-add 'romacs-restart--spawn :before (lambda (&rest _) (setq t-phase 'spawn)))
      (advice-add 'romacs-restart--spawn :after (lambda (&rest _) (setq t-phase 'hooks)))
      (advice-add 'romacs-checkpoint--at-handover :before (lambda (&rest _) (setq t-phase 'last)))
      (add-hook 'warm-restart-blocker-functions (lambda () (when t-phase (sleep-for 0.001)) nil))
      (setq kill-emacs-hook (list (lambda () (sleep-for 0.01))))
      (romacs-checkpoint--hooks t)
      (add-hook 'kill-emacs-hook (lambda () (sleep-for 0.01)) t)
      (add-hook 'auto-save-hook (lambda () (sleep-for 0.01)))
      (with-current-buffer (get-buffer-create "late") (text-mode) (insert "first"))
      (with-current-buffer (find-file-noselect (concat root "file.txt"))
        (auto-save-mode 1) (insert "first")))"#, root = quoted(root)));
    vm
}

/// Restart, and at each wait from its successor's start on type a token of
/// its own in BUFFER: the tokens, each with where the restart was.
fn typed_while_restarting(vm: &mut Vm, buffer: &str) -> Vec<(String, String)> {
    let mut typed = Vec::new();
    let previous = std::panic::take_hook();
    std::panic::set_hook(Box::new(|_| {}));
    let ended = vm.catching(|vm| {
        let mut step = vm.run_turn(RESTART, "(setq t-said (condition-case err (romacs-restart t) (error err)))").unwrap();
        while let Step::Waiting(Wait::Poll { .. }) = &step {
            let phase = text(vm, "t-phase");
            if phase != "nil" {
                let token = format!("token{}.", typed.len());
                text(vm, &format!("(with-current-buffer (get-buffer-create \"{buffer}\") (goto-char (point-max)) (insert \"{token}\"))"));
                typed.push((token, phase));
            }
            assert!(typed.len() < 50, "the restart ends");
            step = vm.resume_turn(RESTART, host_wait(&step)).unwrap();
        }
        text(vm, "t-said")
    });
    std::panic::set_hook(previous);
    match ended {
        Err(end) => match end.downcast::<i32>() {
            Ok(code) => assert_eq!(*code, 0),
            Err(other) => std::panic::resume_unwind(other),
        },
        Ok(said) => panic!("the restart did not end the session: {said}"),
    }
    typed
}

/// The tokens of TYPED no image and no checkpoint below ROOT holds.
fn lost(root: &Path, typed: &[(String, String)]) -> Vec<(String, String)> {
    let images: Vec<String> = files(root).iter().filter(|f| f.extension().is_some_and(|e| e == "image"))
        .map(|f| String::from_utf8_lossy(&std::fs::read(f).unwrap()).into_owned()).collect();
    typed.iter().filter(|(token, _)| !images.iter().any(|image| image.contains(token.as_str()))).cloned().collect()
}

/// The supervisor's start is one wait, `systemd-run`'s, on Linux; without a
/// server nothing waits there. A hook may wait before and after the checkpoint's,
/// and `auto-save-hook` past them all. From the last look on no other turn
/// runs, though what it asks a package waits.
#[test]
fn what_is_typed_while_the_successor_starts_is_not_lost() {
    let mut said = Vec::new();
    for (server, buffer) in [("\"rend\"", "late"), ("\"rend\"", "file.txt"), ("nil", "late")] {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let typed = typed_while_restarting(&mut session(&root, server), buffer);
        let phases: Vec<&str> = typed.iter().map(|(_, phase)| phase.as_str()).collect();
        assert_eq!(root.join("started").exists(), cfg!(target_os = "linux") && server != "nil", "the stand-in ran");
        said.push((server, buffer, phases.contains(&"spawn"), phases.contains(&"hooks"), phases.contains(&"last"), lost(&root, &typed)));
    }
    let starting = cfg!(target_os = "linux");
    assert_eq!(said, [("\"rend\"", "late", starting, true, false, vec![]), ("\"rend\"", "file.txt", starting, true, false, vec![]),
                      ("nil", "late", false, true, false, vec![])]);
}

/// Nothing typed since: the image has it all, and no checkpoint stays.
#[test]
fn a_restart_nobody_typed_in_leaves_no_checkpoint() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let mut vm = session(&root, "\"rend\"");
    text(&mut vm, "(romacs-checkpoint-now)");
    let checkpoints = || files(&root.join("checkpoints")).len();
    assert_eq!(checkpoints(), 1);
    typed_while_restarting(&mut vm, " internal");
    assert_eq!(checkpoints(), 0);
}
