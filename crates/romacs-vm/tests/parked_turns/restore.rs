//! A session restore whose view handler waits, as Dired's does for `ls`:
//! what the windows go through meanwhile costs the view nothing. And the
//! windows come back where they were, to the pixel.
use super::{Step, TurnId, Vm, Wait, bootstrap, host_wait, quoted, text};

const STEP: TurnId = TurnId(1);
const WINDOWS: &str = "(mapcar (lambda (w) (buffer-name (window-buffer w))) (window-list nil 'never (frame-first-window)))";

/// A directory of the user's alone, as a checkpoint's must be.
fn private_dir() -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir.path(), std::os::unix::fs::PermissionsExt::from_mode(0o700)).unwrap();
    dir
}

/// A restore of windows on r-left and r-right, stopped in the handler of a
/// view no window shows: from `t-in` it waits until `t-go`. `t-puts` counts
/// the layouts.
fn restoring() -> (Vm, tempfile::TempDir, Step) {
    let dir = private_dir();
    let mut vm = bootstrap(true, false, 0);
    vm.set_host_parking(true);
    vm.set_frame_geometry(1200, 800, 20, 10).unwrap();
    text(&mut vm, &format!(r#"(progn
      (require 'warm-restart)
      (setq warm-restart-directory {dir} romacs-checkpoint-directory {dir} t-in nil t-go nil t-puts 0 t-said nil)
      (define-derived-mode t-view-mode special-mode "T View")
      (push (cons 't-view-mode (lambda (_file name _misc)
              (with-current-buffer (get-buffer-create name)
                (t-view-mode)
                (setq t-in t)
                (while (not t-go) (sleep-for 0.01))
                (current-buffer))))
            desktop-buffer-mode-handlers)
      (dolist (name '("r-left" "r-right"))
        (with-current-buffer (get-buffer-create name) (text-mode) (insert name)))
      (with-current-buffer (get-buffer-create "r-view")
        (t-view-mode) (setq-local desktop-save-buffer (lambda (_) '(view))))
      (switch-to-buffer "r-left")
      (set-window-buffer (split-window-right) "r-right")
      (setq t-image (warm-restart-write))
      (delete-other-windows)
      (switch-to-buffer "*scratch*")
      (mapc #'kill-buffer '("r-left" "r-right" "r-view"))
      (advice-add 'warm-restart--put-frame :before (lambda (&rest _) (setq t-puts (1+ t-puts))))
      (advice-add 'warm-restart--announce :override (lambda (report) (push (plist-get report :problems) t-said)))
      (warm-restart-restore-image t-image t))"#, dir = quoted(&dir.path().canonicalize().unwrap())));
    assert!(vm.run_redisplay_turn(TurnId(8)).unwrap().is_none());
    let mut step = Step::Done;
    while text(&mut vm, "t-in") == "nil" {
        assert_eq!(text(&mut vm, "t-said"), "nil", "it reaches the view");
        step = next(&mut vm, &step);
    }
    assert!(matches!(step, Step::Waiting(Wait::Poll { .. })), "{step:?}");
    assert_eq!(text(&mut vm, &format!("(list t-puts {WINDOWS})")), r#"(1 ("r-left" "r-right"))"#);
    (vm, dir, step)
}

/// The restore's next step, as the host runs its timers, once STEP is over.
fn next(vm: &mut Vm, step: &Step) -> Step {
    if *step != Step::Done { return vm.resume_turn(STEP, host_wait(step)).unwrap(); }
    vm.enter_non_command_busy();
    vm.run_timer_turn(STEP).unwrap().expect("the restore goes on")
}

/// The frame gets its size from the compositor, as redisplay finds.
fn resized(vm: &mut Vm, width: u32) {
    vm.set_frame_geometry(width, 600, 20, 10).unwrap();
    assert!(vm.run_redisplay_turn(TurnId(9)).unwrap().is_none());
}

/// The handler goes on, and the restore ends.
fn restored(vm: &mut Vm, mut step: Step) {
    text(vm, "(setq t-go t)");
    while step != Step::Done || text(vm, "t-said") == "nil" { step = next(vm, &step); }
}

const VIEW: &str = "(list t-said (buffer-local-value 'major-mode (get-buffer \"r-view\")) (get-buffer-window \"r-view\" t))";

/// The window came late, its size after the layout: the layout made again
/// at once took the windows the handler waited in, and the view was lost.
#[test]
fn a_layout_made_again_waits_for_the_buffers_still_coming() {
    let (mut vm, _dir, step) = restoring();
    resized(&mut vm, 1000);
    resized(&mut vm, 900);
    assert_eq!(text(&mut vm, "t-puts"), "1", "no layout while a buffer is being restored");
    restored(&mut vm, step);
    assert_eq!(text(&mut vm, VIEW), "((nil) t-view-mode nil)", "the view is back, no problem");
    assert_eq!(text(&mut vm, &format!("(list t-puts {WINDOWS})")), r#"(2 ("r-left" "r-right"))"#, "laid out once more, at the end");
    resized(&mut vm, 1100);
    assert_eq!(text(&mut vm, "t-puts"), "2", "and never again");
}

/// A size that comes once every buffer is back lays the windows out then,
/// unless the user's first command came before.
#[test]
fn a_size_that_comes_after_the_restore_lays_out_again() {
    for (command, puts) in [("nil", "2"), ("(run-hooks 'pre-command-hook)", "1")] {
        let (mut vm, _dir, step) = restoring();
        restored(&mut vm, step);
        text(&mut vm, command);
        resized(&mut vm, 1000);
        assert_eq!(text(&mut vm, "t-puts"), puts, "{command}");
    }
}

/// A window the user, or an agent, deletes meanwhile stays deleted, a new
/// size or not, and the view is back all the same.
#[test]
fn a_window_deleted_while_a_handler_waits_costs_no_buffer() {
    for late in [false, true] {
        let (mut vm, _dir, step) = restoring();
        text(&mut vm, "(delete-window)");
        if late { resized(&mut vm, 1000); }
        restored(&mut vm, step);
        assert_eq!(text(&mut vm, VIEW), "((nil) t-view-mode nil)", "late {late}");
        assert_eq!(text(&mut vm, WINDOWS), r#"("r-right")"#, "late {late}");
    }
}

/// So does a window something shows meanwhile: a warning, a file asked for.
#[test]
fn a_window_shown_while_a_handler_waits_stays() {
    let (mut vm, _dir, step) = restoring();
    text(&mut vm, "(set-window-buffer (split-window) (get-buffer-create \"r-news\"))");
    resized(&mut vm, 1000);
    restored(&mut vm, step);
    assert_eq!(text(&mut vm, VIEW), "((nil) t-view-mode nil)");
    assert_eq!(text(&mut vm, WINDOWS), r#"("r-left" "r-news" "r-right")"#);
}

/// A split at half an odd width is no multiple of the character's: the
/// layout rounded it, and the edge between two windows moved.
#[test]
fn windows_come_back_at_their_pixel_edges_restart_after_restart() {
    const EDGES: &str = "(mapcar (lambda (w) (window-edges w nil nil t)) (window-list nil 'never (frame-first-window)))";
    let dir = private_dir();
    let mut vm = bootstrap(true, false, 0);
    vm.set_frame_geometry(1205, 807, 20, 10).unwrap();
    text(&mut vm, &format!(r#"(progn
      (require 'warm-restart)
      (setq warm-restart-directory {dir} romacs-checkpoint-directory {dir})
      (dolist (name '("r-left" "r-right" "r-below"))
        (with-current-buffer (get-buffer-create name) (text-mode) (insert name)))
      (switch-to-buffer "r-left")
      (let ((right (split-window-right)))
        (set-window-buffer right "r-right")
        (set-window-buffer (split-window right) "r-below")))"#, dir = quoted(&dir.path().canonicalize().unwrap())));
    let before = text(&mut vm, EDGES);
    assert_eq!(text(&mut vm, "(% (window-pixel-width) (frame-char-width))"), "5", "an edge between characters: {before}");
    for restart in 1..=3 {
        text(&mut vm, r#"(let ((image (warm-restart-write)))
          (delete-other-windows)
          (switch-to-buffer "*scratch*")
          (mapc #'kill-buffer '("r-left" "r-right" "r-below"))
          (warm-restart-restore-image image))"#);
        assert_eq!(text(&mut vm, EDGES), before, "restart {restart}");
    }
}
