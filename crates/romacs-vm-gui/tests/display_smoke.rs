//! Live X11 (Xvfb) and Wayland (headless labwc) editor display smoke tests:
//! verify backend class, terminal name, native clipboard round-trip, and
//! compositor/window-manager resize on the real `romacs-vm-gui` binary.

#![cfg(target_os = "linux")]

use std::path::Path;
use std::time::{Duration, Instant};

use romacs_infra::display::DisplaySession;
use stopped_worker::StoppedWorker;
use x11rb::protocol::xproto::{ClientMessageEvent, ConfigureWindowAux, ConnectionExt, EventMask};

#[path = "support/display_test.rs"]
mod display_test;
#[path = "support/stopped_worker.rs"]
mod stopped_worker;

fn editor_smoke(
    binary: &Path,
    root: &Path,
    session: &DisplaySession,
    class: &str,
    display: &str,
    resize: impl FnOnce(u32) -> Result<(), Box<dyn std::error::Error>>,
) {
    let workspace = romacs_infra::workspace_root();
    let fixture = romacs_infra::crate_root!().join("tests/fixtures/display-smoke.el");
    let log_path = root.join("editor.log");
    let log = std::fs::File::create(&log_path).unwrap();
    let mut child = session
        .isolated_command(root, "timeout")
        .unwrap()
        .args(["--kill-after=5", "90"])
        .arg(binary)
        .args(["-Q", "--loadup", "--geometry", "640x480", "-l"])
        .arg(fixture)
        .env("ROMACS_RUNTIME_ROOT", workspace)
        .env("ROMACS_WORLD", "off")
        .env("ROMACS_SMOKE_CLASS", class)
        .env("ROMACS_SMOKE_DISPLAY", display)
        .env("ROMACS_SMOKE_WTYPE", display_test::wtype())
        .stdout(log.try_clone().unwrap())
        .stderr(log)
        .spawn()
        .expect("launch editor smoke");
    let ready = root.join("display-smoke-ready");
    let started = Instant::now();
    let resize_result = loop {
        if let Ok(width) = std::fs::read_to_string(&ready)
            && let Ok(width) = width.trim().parse()
        {
            break resize(width);
        }
        if child.try_wait().unwrap().is_some() {
            break Err("editor exited before the resize".into());
        }
        if started.elapsed() >= Duration::from_secs(80) {
            break Err("editor did not request a native resize".into());
        }
        std::thread::sleep(Duration::from_millis(20));
    };
    let status = child.wait().expect("reap editor smoke");
    assert!(
        status.success(),
        "{class} editor exited {status}\n{}",
        std::fs::read_to_string(log_path).unwrap_or_default()
    );
    resize_result.expect("request native resize");
    assert_eq!(
        std::fs::read_to_string(root.join("display-smoke-result")).unwrap(),
        "inserted, pasted, resized\n"
    );
}

#[test]
fn x11_editor_smoke_inserts_pastes_and_resizes() {
    let root = tempfile::tempdir().unwrap();
    let Some(session) = display_test::start_xvfb_or_skip(root.path()) else {
        return;
    };
    let (display, authority) = display_test::x11_display_and_authority(&session);
    let binary = display_test::editor_binary();
    editor_smoke(
        &binary,
        root.path(),
        &session,
        "GdkX11Display",
        display,
        |before| {
            let (x, screen) = display_test::connect_x11(display, &authority)?;
            let window = display_test::find_viewable_window(&x, screen, before)?;
            x.configure_window(window, &ConfigureWindowAux::new().width(before + 160))?
                .check()?;
            Ok(())
        },
    );
}

#[test]
fn wayland_editor_smoke_inserts_pastes_and_resizes() {
    let root = tempfile::tempdir().unwrap();
    let config = concat!(
        "<labwc_config><core><xwayland>no</xwayland></core>",
        "<keyboard><keybind key=\"C-F11\"><action name=\"ToggleMaximize\"/></keybind></keyboard>",
        "</labwc_config>",
    );
    let Some((session, wtype_bin)) = display_test::start_labwc_or_skip(root.path(), config) else {
        return;
    };
    let display = session
        .env()
        .iter()
        .find_map(|(key, value)| (key == "WAYLAND_DISPLAY").then_some(value.as_str()))
        .expect("labwc session publishes WAYLAND_DISPLAY");
    let binary = display_test::editor_binary();
    editor_smoke(
        &binary,
        root.path(),
        &session,
        "GdkWaylandDisplay",
        display,
        |_| {
            let status = session
                .isolated_command(root.path(), "timeout")?
                .arg("5")
                .arg(&wtype_bin)
                .args(["-M", "ctrl", "-k", "F11", "-m", "ctrl"])
                .status()?;
            if !status.success() {
                return Err(format!("wtype resize binding exited {status}").into());
            }
            Ok(())
        },
    );
}

fn live_command(root: &Path, display: &DisplaySession) -> std::process::Command {
    let log = std::fs::File::create(root.join("editor.log")).unwrap();
    let mut command = display.isolated_command(root, "timeout").unwrap();
    // In this process's group: the end of one of its own would continue the
    // stopped processes in it, which no session's end does.
    command.args(["--foreground", "--kill-after=5", "90"]).arg(display_test::editor_binary())
        .args(["--loadup", "--geometry", "640x480"])
        .env("ROMACS_RUNTIME_ROOT", romacs_infra::workspace_root())
        .env("ROMACS_WORLD", "off").env("ROMACS_DIAGNOSTICS", "1")
        .stdout(log.try_clone().unwrap()).stderr(log);
    command
}

fn launch(root: &Path, display: &DisplaySession, server: bool) -> std::process::Command {
    let mut command = live_command(root, display);
    command.arg("-Q");
    if server { command.args(["--serve", "loss", "--serve-frame"]); }
    command
}

fn until_ready(child: &mut std::process::Child, mut ready: impl FnMut() -> bool) -> bool {
    let deadline = Instant::now() + Duration::from_secs(70);
    while Instant::now() < deadline {
        if child.try_wait().unwrap().is_some() { return false; }
        if ready() { return true; }
        std::thread::sleep(Duration::from_millis(50));
    }
    false
}

/// A real window close cancels the read and leaves the server able to
/// wait in its close hook and again on the next timer.
#[test]
fn closing_a_server_prompt_allows_subsequent_waits() {
    let dir = tempfile::tempdir_in("/tmp").unwrap();
    let root = dir.path();
    let config = concat!("<labwc_config><core><xwayland>no</xwayland></core>",
        r#"<keyboard><keybind key="C-F12"><action name="Close"/></keybind></keyboard></labwc_config>"#);
    let Some((display, wtype)) = display_test::start_labwc_or_skip(root, config) else { return };
    let mut child = launch(root, &display, true).arg("--eval").arg(r#"(progn
      (setq romacs-server-exit-with-last-frame nil)
      (add-hook 'romacs-server-window-closed-hook
        (lambda ()
          (write-region "closed\n" nil "calls" t 'silent)
          (sleep-for 0.1)
          (run-at-time 0 nil (lambda ()
            (sleep-for 0.1)
            (write-region "resumed\n" nil "calls" t 'silent)
            (kill-emacs 0)))))
      (run-at-time 0 nil (lambda () (read-from-minibuffer "Answer? "))))"#).spawn().unwrap();
    let log = || std::fs::read_to_string(root.join("editor.log")).unwrap_or_default();
    let ready = until_ready(&mut child, || log().contains("\"minibuffer\":\"Answer? \""));
    let close = display.isolated_command(root, "timeout").unwrap().arg("5").arg(wtype)
        .args(["-M", "ctrl", "-k", "F12", "-m", "ctrl"]).status();
    let status = child.wait().unwrap();
    assert!(ready && close.unwrap().success() && status.success(), "{}", log());
    assert_eq!(std::fs::read_to_string(root.join("calls")).unwrap(), "closed\nresumed\n");
}

/// The window's close runs no `kill-emacs`, but ends the workers as it
/// does. CLOSE closes the window, its width given.
fn close_ends_a_stopped_worker(root: &Path, display: &DisplaySession, close: impl FnOnce(u32) -> Result<(), Box<dyn std::error::Error>>) {
    let read = |name| std::fs::read_to_string(root.join(name)).unwrap_or_default();
    let worker = StoppedWorker::guard(root);
    let mut child = launch(root, display, false).args(["--eval", r#"(run-at-time 0.5 nil (lambda ()
        (add-hook 'kill-emacs-hook (lambda () (write-region "ran" nil "hook")))
        (load (getenv "ROMACS_SMOKE_WORKER") nil t)
        (write-region (format "%d\n" (frame-pixel-width)) nil "ready" nil 'silent)))"#])
        .env("ROMACS_SMOKE_WORKER", stopped_worker::fixture()).spawn().unwrap();
    let ready = until_ready(&mut child, || read("ready").ends_with('\n'));
    let closed = if ready { close(read("ready").trim().parse().unwrap()) } else { Err("never ready".into()) };
    if closed.is_err() { let _ = child.kill(); }
    let status = child.wait().unwrap();
    let log = read("editor.log");
    closed.unwrap_or_else(|error| panic!("{error}: {log}"));
    assert!(status.success() && log.contains("\"reason\":\"window-close\"") && !root.join("hook").exists(), "{log}");
    worker.assert_ended();
}

#[test]
fn closing_the_wayland_window_ends_a_retired_worker_that_does_not_run() {
    let dir = tempfile::tempdir_in("/tmp").unwrap();
    let root = dir.path();
    let config = concat!("<labwc_config><core><xwayland>no</xwayland></core>",
        r#"<keyboard><keybind key="C-F12"><action name="Close"/></keybind></keyboard></labwc_config>"#);
    let Some((display, wtype)) = display_test::start_labwc_or_skip(root, config) else { return };
    close_ends_a_stopped_worker(root, &display, |_| {
        let status = display.isolated_command(root, "timeout")?.arg("5").arg(wtype)
            .args(["-M", "ctrl", "-k", "F12", "-m", "ctrl"]).status()?;
        if status.success() { Ok(()) } else { Err(format!("wtype close binding exited {status}").into()) }
    });
}

#[test]
fn closing_the_x11_window_ends_a_retired_worker_that_does_not_run() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let Some(display) = display_test::start_xvfb_or_skip(root) else { return };
    let (name, authority) = display_test::x11_display_and_authority(&display);
    close_ends_a_stopped_worker(root, &display, |width| {
        let (x, screen) = display_test::connect_x11(name, &authority)?;
        let window = display_test::find_viewable_window(&x, screen, width)?;
        let atom = |name: &[u8]| -> Result<u32, Box<dyn std::error::Error>> { Ok(x.intern_atom(false, name)?.reply()?.atom) };
        let close = ClientMessageEvent::new(32, window, atom(b"WM_PROTOCOLS")?, [atom(b"WM_DELETE_WINDOW")?, x11rb::CURRENT_TIME, 0, 0, 0]);
        x.send_event(false, window, EventMask::NO_EVENT, close)?.check()?;
        Ok(())
    });
}

/// Wait for a frame drawn on the replacement device, independent of focus:
/// the renderer draws its last scene again, and the evaluator paints anew
/// only for the images that were lost.
fn repainted(log: &str) -> bool {
    let Some((_, rest)) = log.split_once("wgpu device lost") else { return false };
    let Some((_, rest)) = rest.split_once("romacs: gpu ") else { return false };
    rest.lines().any(|line| line.contains("\"diagnostic\":\"frame-cost\"") && line.contains("\"result\":\"Submitted\""))
}

const MODIFY: &str = r#"(progn
  (setq auto-save-timeout nil auto-save-interval 0)
  (find-file "original")
  (setq buffer-auto-save-file-name (expand-file-name "saved"))
  (goto-char (point-max))
  (insert "new text\n")
  (add-hook 'kill-emacs-hook (lambda ()
    (message nil)
    (sleep-for 2.1)
    (write-region "ran\n" nil "hook" t 'silent)))
  (add-hook 'kill-emacs-hook (lambda () (error "bad exit hook")))
  (add-hook 'auto-save-hook (lambda () (write-region "saving\n" nil "hook" t 'silent)))
  (write-region "armed" nil "armed" nil 'silent))"#;

/// Lose the whole display under a live evaluator, including a server
/// which would ordinarily survive closing its last window.
fn lose_display(root: &Path, display: DisplaySession, server: bool) {
    let read = |name| std::fs::read_to_string(root.join(name)).unwrap_or_default();
    std::fs::write(root.join("original"), "old\n").unwrap();
    // Interrupt a timer outside a command on X11. Its stop at a VM
    // safepoint must not interrupt the exit hook's sleep as well.
    let exercise = if server { "(run-at-time 1 nil #'romacs--debug-lose-device)" }
        else { r#"(run-at-time 1 nil (lambda () (write-region "loop" nil "busy" nil 'silent) (while t)))"# };
    let mut child = launch(root, &display, server)
        .arg("--eval").arg(MODIFY)
        .args(["--eval", exercise]).spawn().unwrap();
    let ready = until_ready(&mut child, || if server { repainted(&read("editor.log")) } else { read("busy") == "loop" });
    let armed = ready && read("armed") == "armed"
        && !root.join("saved").exists() && !root.join("hook").exists();
    drop(display);
    let status = child.wait().unwrap();
    check_loss(root, status, armed);
}

fn check_loss(root: &Path, status: std::process::ExitStatus, armed: bool) {
    let read = |name| std::fs::read_to_string(root.join(name)).unwrap_or_default();
    let log = read("editor.log");
    assert!(armed, "{log}");
    assert_eq!(status.code(), Some(1), "{log}");
    assert!(!log.contains("panicked at"), "{log}");
    let exits: Vec<_> = log.lines().filter(|line| line.starts_with("romacs-exit: ")).collect();
    assert!(exits.len() == 1 && exits[0].contains("\"reason\":\"display-lost\""), "{log}");
    assert_eq!(read("hook"), "ran\nsaving\n", "{log}");
    assert_eq!(read("saved"), "old\nnew text\n", "{log}");
    assert_eq!(std::fs::read_to_string(root.join("original")).unwrap(), "old\n");
}

#[test]
fn wayland_server_saves_on_display_loss() {
    let root = tempfile::tempdir_in("/tmp").unwrap();
    let config = "<labwc_config><core><xwayland>no</xwayland></core></labwc_config>";
    if let Some((display, _)) = display_test::start_labwc_or_skip(root.path(), config) {
        lose_display(root.path(), display, true);
    }
}

#[test]
fn x11_editor_saves_on_display_loss() {
    let root = tempfile::tempdir().unwrap();
    if let Some(display) = display_test::start_xvfb_or_skip(root.path()) {
        lose_display(root.path(), display, false);
    }
}

/// An ordinary end closes the window with its X11 socket still watched,
/// and must not pass for a lost display.
#[test]
fn x11_editor_exits_cleanly_with_its_socket_watched() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let Some(display) = display_test::start_xvfb_or_skip(root) else { return };
    let mut child = launch(root, &display, false).args(["--eval", r#"(progn
      (write-region (number-to-string (emacs-pid)) nil "pid" nil 'silent)
      (run-at-time 0.1 0.1 (lambda () (when (file-exists-p "leave") (kill-emacs 0)))))"#]).spawn().unwrap();
    let read = |name| std::fs::read_to_string(root.join(name)).unwrap_or_default();
    let painted = until_ready(&mut child, || !read("pid").is_empty() && read("editor.log").contains("\"diagnostic\":\"paint\""));
    let watched = painted && has_thread(&read("pid"), "romacs-x11-loss");
    std::fs::write(root.join("leave"), "").unwrap();
    let status = child.wait().unwrap();
    let log = read("editor.log");
    assert!(watched, "painted: {painted}\n{log}");
    assert_eq!(status.code(), Some(0), "{log}");
    let exits: Vec<_> = log.lines().filter(|line| line.starts_with("romacs-exit: ")).collect();
    assert!(exits.len() == 1 && exits[0].contains("\"reason\":\"kill-emacs\""), "{log}");
}

/// Whether process PID has a thread called NAME (at most 15 bytes).
fn has_thread(pid: &str, name: &str) -> bool {
    std::fs::read_dir(format!("/proc/{pid}/task")).is_ok_and(|tasks| tasks.flatten()
        .any(|task| std::fs::read_to_string(task.path().join("comm")).is_ok_and(|comm| comm.trim_end() == name)))
}

/// The public client can visit and modify a file before the server
/// ever realizes a native window.
#[test]
fn windowless_wayland_server_saves_client_work() {
    windowless_server_loss(false);
}

#[test]
fn wayland_server_saves_client_work_when_first_gpu_fails() {
    windowless_server_loss(true);
}

fn windowless_server_loss(fail_first_show: bool) {
    let dir = tempfile::tempdir_in("/tmp").unwrap();
    let root = dir.path();
    let config = "<labwc_config><core><xwayland>no</xwayland></core></labwc_config>";
    let Some((display, _)) = display_test::start_labwc_or_skip(root, config) else { return };
    std::fs::write(root.join("original"), "old\n").unwrap();
    let mut command = launch(root, &display, false);
    if fail_first_show {
        // Force actual surface acquisition to fail while the display stays up.
        let absent = root.join("missing-driver.json");
        command.env("WGPU_BACKEND", "vulkan").env("VK_DRIVER_FILES", &absent).env("VK_ICD_FILENAMES", &absent);
    }
    let mut child = command.args(["--serve", "loss"]).spawn().unwrap();
    let socket = root.join("romacs/loss/server.sock");
    let ready = until_ready(&mut child, || socket.exists());
    let eval = |form: &str| display.isolated_command(root, "timeout").unwrap()
        .arg("15").arg(display_test::editor_binary())
        .args(["--server", "loss", "--no-start", "-e", form]).output().unwrap();
    let client = eval(MODIFY);
    let armed = ready && root.join("armed").exists() && !root.join("saved").exists()
        && !root.join("hook").exists();
    if fail_first_show {
        let show = eval("(romacs--native-window 'show)");
        assert!(show.status.success(), "{}", String::from_utf8_lossy(&show.stderr));
    } else {
        drop(display);
    }
    let status = child.wait().unwrap();
    assert!(client.status.success(), "{}", String::from_utf8_lossy(&client.stderr));
    check_loss(root, status, armed);
    let log = std::fs::read_to_string(root.join("editor.log")).unwrap();
    assert!(!log.contains("\"diagnostic\":\"paint\""), "{log}");
    if fail_first_show {
        assert!(log.lines().any(|line| line.starts_with("romacs-exit: ") && line.contains("surface")), "{log}");
    }
}

#[test]
fn x11_loss_saves_with_stalled_stderr() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let Some(display) = display_test::start_xvfb_or_skip(root) else { return };
    let (reader, writer) = std::io::pipe().unwrap();
    stalled_stderr(root, display, reader.into(), &writer.into());
}

#[test]
fn wayland_loss_saves_with_stalled_journal_socket() {
    let dir = tempfile::tempdir_in("/tmp").unwrap();
    let root = dir.path();
    let config = "<labwc_config><core><xwayland>no</xwayland></core></labwc_config>";
    let Some((display, _)) = display_test::start_labwc_or_skip(root, config) else { return };
    let (reader, writer) = std::os::unix::net::UnixStream::pair().unwrap();
    stalled_stderr(root, display, reader.into(), &writer.into());
}

/// Leave the editor's stderr blocking, as it would be with a launcher
/// that stopped reading. Only the test's own writes can return EAGAIN.
fn fill_stderr(writer: &std::os::fd::OwnedFd) {
    use rustix::fs::{FileType, Mode, OFlags, fstat, open};
    use rustix::net::{SendFlags, send};
    use std::os::fd::AsRawFd;
    let pipe = (FileType::from_raw_mode(fstat(writer).unwrap().st_mode) == FileType::Fifo).then(|| {
        let path = format!("/proc/self/fd/{}", writer.as_raw_fd());
        open(path, OFlags::WRONLY | OFlags::NONBLOCK, Mode::empty()).unwrap()
    });
    for size in [4096, 1] {
        let bytes = vec![0; size];
        let fill = || match &pipe {
            Some(pipe) => rustix::io::write(pipe, &bytes),
            None => send(writer, &bytes, SendFlags::DONTWAIT | SendFlags::NOSIGNAL),
        };
        while fill().is_ok() {}
        assert_eq!(fill(), Err(rustix::io::Errno::AGAIN));
    }
}

fn stalled_stderr(root: &Path, display: DisplaySession, reader: std::os::fd::OwnedFd, writer: &std::os::fd::OwnedFd) {
    std::fs::write(root.join("original"), "old\n").unwrap();
    let mut child = launch(root, &display, false).env_remove("ROMACS_DIAGNOSTICS")
        .stderr(writer.try_clone().unwrap()).args(["--eval", MODIFY, "--eval",
            r#"(run-at-time 1 nil (lambda () (write-region "ready" nil "ready" nil 'silent)))"#])
        .spawn().unwrap();
    let ready = until_ready(&mut child, || root.join("ready").exists());
    assert!(ready);
    fill_stderr(writer);
    lose_with_stalled_stderr(root, display, reader, writer, child);
}

fn lose_with_stalled_stderr(root: &Path, display: DisplaySession, reader: std::os::fd::OwnedFd,
                            writer: &std::os::fd::OwnedFd, mut child: std::process::Child) {
    use rustix::fs::{OFlags, fcntl_getfl};
    drop(display);
    let deadline = Instant::now() + Duration::from_secs(15);
    while child.try_wait().unwrap().is_none() && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(50));
    }
    let ended = child.try_wait().unwrap().is_some();
    drop(reader);
    let status = child.wait().unwrap();
    assert!(ended && status.code() == Some(1), "{status}");
    assert!(!fcntl_getfl(writer).unwrap().contains(OFlags::NONBLOCK));
    assert_eq!(std::fs::read_to_string(root.join("hook")).unwrap(), "ran\nsaving\n");
    assert_eq!(std::fs::read_to_string(root.join("saved")).unwrap(), "old\nnew text\n");
    assert_eq!(std::fs::read_to_string(root.join("original")).unwrap(), "old\n");
}

fn init_read(root: &Path, display: &DisplaySession, cleanup: &str) -> std::process::Command {
    let mut command = live_command(root, display);
    std::fs::write(root.join("original"), "old\n").unwrap();
    let config = root.join("config/romacs");
    std::fs::create_dir_all(&config).unwrap();
    std::fs::write(config.join("init.el"), format!(r#"{MODIFY}
      (add-hook 'minibuffer-setup-hook (lambda () (write-region "reading" nil "reading" nil 'silent)))
      (unwind-protect (read-from-minibuffer "Init answer: ") {cleanup})"#)).unwrap();
    command.args(["--serve", "loss", "--serve-frame"]);
    command
}

/// A font change can fail geometry after the display interrupted init.
/// The evaluator still owns the file edited before the read.
#[test]
fn wayland_loss_saves_edits_even_when_init_geometry_fails() {
    let dir = tempfile::tempdir_in("/tmp").unwrap();
    let root = dir.path();
    let config = "<labwc_config><core><xwayland>no</xwayland></core></labwc_config>";
    let Some((display, _)) = display_test::start_labwc_or_skip(root, config) else { return };
    let mut child = init_read(root, &display, "(set-face-attribute 'default nil :height 2600)").spawn().unwrap();
    let log = || std::fs::read_to_string(root.join("editor.log")).unwrap_or_default();
    let ready = until_ready(&mut child, || log().contains("\"minibuffer\":\"Init answer: \""));
    let armed = ready && root.join("armed").exists() && !root.join("romacs/loss/server.sock").exists()
        && !root.join("saved").exists() && !root.join("hook").exists();
    drop(display);
    check_loss(root, child.wait().unwrap(), armed);
}

#[test]
fn x11_loss_during_init_read_saves_with_stalled_stderr() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let Some(display) = display_test::start_xvfb_or_skip(root) else { return };
    let (reader, writer) = std::io::pipe().unwrap();
    let mut child = init_read(root, &display, "nil").env_remove("ROMACS_DIAGNOSTICS")
        .stderr(writer.try_clone().unwrap()).spawn().unwrap();
    assert!(until_ready(&mut child, || root.join("reading").exists()));
    assert!(root.join("armed").exists() && !root.join("hook").exists() && !root.join("saved").exists());
    let writer = writer.into();
    fill_stderr(&writer);
    lose_with_stalled_stderr(root, display, reader.into(), &writer, child);
}

/// Answer while connected so the user-init phase must be written before
/// the listener opens, without the emergency writer installed at loss.
#[test]
fn wayland_traced_init_can_finish_and_save_with_stalled_stderr() {
    use rustix::fs::{OFlags, fcntl_setfl};
    use std::io::Read;
    let dir = tempfile::tempdir_in("/tmp").unwrap();
    let root = dir.path();
    let config = "<labwc_config><core><xwayland>no</xwayland></core></labwc_config>";
    let Some((display, wtype)) = display_test::start_labwc_or_skip(root, config) else { return };
    // Keep a keyboard on labwc's seat from before the window maps.
    let mut seat = display.isolated_command(root, &wtype.to_string_lossy()).unwrap()
        .args(["-s", "120000", "-k", "Shift_L"]).spawn().unwrap();
    let (mut reader, writer) = std::io::pipe().unwrap();
    let mut child = init_read(root, &display, "nil").arg("--trace-latency")
        .stderr(writer.try_clone().unwrap()).spawn().unwrap();
    fcntl_setfl(&reader, OFlags::NONBLOCK).unwrap();
    let mut log = Vec::new();
    let prompted = until_ready(&mut child, || {
        if let Err(error) = reader.read_to_end(&mut log) {
            assert_eq!(error.kind(), std::io::ErrorKind::WouldBlock);
        }
        String::from_utf8_lossy(&log).contains("\"minibuffer\":\"Init answer: \"")
    });
    let socket = root.join("romacs/loss/server.sock");
    let armed = prompted && root.join("armed").exists() && !socket.exists();
    let writer = writer.into();
    fill_stderr(&writer);
    let answer = display.isolated_command(root, "timeout").unwrap().arg("5").arg(wtype)
        .args(["-k", "Return"]).status().unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    until_ready(&mut child, || socket.exists() || Instant::now() >= deadline);
    let listening = socket.exists() && !root.join("hook").exists() && !root.join("saved").exists();
    let _ = seat.kill();
    seat.wait().unwrap();
    lose_with_stalled_stderr(root, display, reader.into(), &writer, child);
    assert!(armed && answer.success() && listening, "prompted={prompted}, armed={armed}, Return={answer}, listening={listening}");
}

/// A compositor may disappear during logout, with SIGTERM already
/// running kill-emacs. The hook must finish once, including its wait.
#[test]
fn wayland_loss_during_sigterm_finishes_the_same_hook() {
    let dir = tempfile::tempdir_in("/tmp").unwrap();
    let root = dir.path();
    let config = "<labwc_config><core><xwayland>no</xwayland></core></labwc_config>";
    let Some((display, _)) = display_test::start_labwc_or_skip(root, config) else { return };
    std::fs::write(root.join("original"), "old\n").unwrap();
    let mut child = launch(root, &display, false).args(["--eval", MODIFY, "--eval", r#"(progn
      (setq kill-emacs-hook (list (lambda ()
        (write-region "start\n" nil "hook" t 'silent)
        (sleep-for 2.1)
        (dotimes (_ 100000) (ignore 1))
        (write-region "end\n" nil "hook" t 'silent))))
      (run-at-time 1 nil (lambda () (signal-process (emacs-pid) 15))))"#]).spawn().unwrap();
    let started = until_ready(&mut child, || root.join("hook").exists());
    drop(display);
    let status = child.wait().unwrap();
    let log = std::fs::read_to_string(root.join("editor.log")).unwrap();
    assert!(started && status.code() == Some(1), "{log}");
    assert!(log.contains("\"reason\":\"display-lost\""), "{log}");
    assert_eq!(std::fs::read_to_string(root.join("hook")).unwrap(), "start\nend\nsaving\n");
    assert_eq!(std::fs::read_to_string(root.join("saved")).unwrap(), "old\nnew text\n");
}

#[test]
fn wayland_loss_ends_sigterm_confirmation() {
    let dir = tempfile::tempdir_in("/tmp").unwrap();
    let root = dir.path();
    let config = "<labwc_config><core><xwayland>no</xwayland></core></labwc_config>";
    let Some((display, _)) = display_test::start_labwc_or_skip(root, config) else { return };
    lose_during_confirmation(root, display);
}

#[test]
fn x11_loss_ends_sigterm_confirmation() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let Some(display) = display_test::start_xvfb_or_skip(root) else { return };
    lose_during_confirmation(root, display);
}

/// Each failed hook would ask for five seconds. Lose the display at
/// the first question and ensure all three run once before auto-save.
fn lose_during_confirmation(root: &Path, display: DisplaySession) {
    std::fs::write(root.join("original"), "old\n").unwrap();
    let mut child = launch(root, &display, false).args(["--eval", MODIFY, "--eval", r#"(progn
      (setq use-dialog-box nil kill-emacs-hook
            (list (lambda () (write-region "1" nil "hook" t 'silent) (error "first"))
                  (lambda () (write-region "2" nil "hook" t 'silent) (error "second"))
                  (lambda () (write-region "3" nil "hook" t 'silent) (error "third"))))
      (run-at-time 1 nil (lambda () (signal-process (emacs-pid) 15))))"#]).spawn().unwrap();
    let log = || std::fs::read_to_string(root.join("editor.log")).unwrap_or_default();
    let asking = until_ready(&mut child, || log().contains("\"minibuffer\":\"Error first; continue?"));
    drop(display);
    let status = child.wait().unwrap();
    assert!(asking && status.code() == Some(1), "{}", log());
    assert!(log().contains("\"reason\":\"display-lost\""), "{}", log());
    assert!(!log().contains("timed out waiting for display loss cleanup"), "{}", log());
    assert_eq!(std::fs::read_to_string(root.join("hook")).unwrap(), "123saving\n");
    assert_eq!(std::fs::read_to_string(root.join("saved")).unwrap(), "old\nnew text\n");
    assert_eq!(std::fs::read_to_string(root.join("original")).unwrap(), "old\n");
}
