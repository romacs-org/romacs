//! A quit in Lisp the session itself runs between commands ends that Lisp,
//! never the session: xdisp.c's `safe_call`, through which GNU calls
//! `pre-redisplay-function` and the window change functions, catches a quit
//! as it catches an error. SIGTERM's shutdown goes on with the next function
//! of `kill-emacs-hook`, so what later ones save is saved.

#![cfg(target_os = "linux")]

#[path = "support/display_test.rs"]
#[expect(dead_code, reason = "its X11 half: these sessions need one display")]
mod display_test;

const LABWC: &str = "<labwc_config><core><xwayland>no</xwayland></core></labwc_config>";

/// The lines a session running CASE of `quit-in-host-lisp.el` wrote, and
/// its exit code; its log when it wrote none. None without a display.
fn session(case: &str) -> Option<(String, Option<i32>)> {
    let root = tempfile::tempdir().unwrap();
    let root = root.path();
    let display = display_test::start_untyped_labwc_or_skip(root, LABWC)?;
    let log_path = root.join("editor.log");
    let log = std::fs::File::create(&log_path).unwrap();
    let status = display.isolated_command(root, "timeout").unwrap()
        .args(["--kill-after=5", "90"]).arg(display_test::editor_binary())
        .args(["-Q", "--loadup", "--geometry", "640x480", "-l"])
        .arg(romacs_infra::crate_root!().join("tests/fixtures/quit-in-host-lisp.el"))
        .env("ROMACS_RUNTIME_ROOT", romacs_infra::workspace_root())
        .env("ROMACS_WORLD", "off").env("QUIT_CASE", case)
        .stdout(log.try_clone().unwrap()).stderr(log)
        .status().expect("run the editor");
    let said = std::fs::read_to_string(root.join("home/quit-result"))
        .unwrap_or_else(|_| std::fs::read_to_string(&log_path).unwrap_or_default());
    Some((said, status.code()))
}

#[test]
fn a_quit_before_a_redisplay_leaves_the_session_running() {
    let Some(ended) = session("pre-redisplay") else { return };
    assert_eq!(ended, ("quit\nalive\n".into(), Some(0)));
}

#[test]
fn a_quit_in_a_window_change_function_leaves_the_session_running() {
    let Some(ended) = session("window-change") else { return };
    assert_eq!(ended, ("quit\nalive\n".into(), Some(0)));
}

#[test]
fn a_quit_in_an_echo_area_function_leaves_the_session_running() {
    let Some(ended) = session("echo-area") else { return };
    assert_eq!(ended, ("quit\nalive\n".into(), Some(0)));
}

/// What a failing function says is no reason to run it again: with the log
/// on screen too, it runs for the session's timers alone.
#[test]
fn a_function_failing_before_every_redisplay_leaves_the_session_idle() {
    let Some(ended) = session("failing") else { return };
    assert_eq!(ended, ("said once\nidle\n".into(), Some(0)));
}

#[test]
fn a_quit_in_kill_emacs_hook_goes_on_with_the_next_function() {
    let Some(ended) = session("shutdown") else { return };
    assert_eq!(ended, ("quit\nnext function\n".into(), Some(15)));
}
