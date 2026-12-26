use super::*;
use super::definitions::launch_lisp;
use crate::evaluator::on_evaluator;

mod visits;
mod runtime_tree;
mod session;
use crate::test_home::private_home;
use crate::test_world::{Boot, editor, session};
use romacs_vm::CommandEvent;

fn printed(vm: &mut Vm, source: &str) -> String {
    let value = vm
        .eval_source(source)
        .unwrap_or_else(|error| panic!("{source}: {error}"));
    value.display().unwrap()
}
/// The default face's size (lisp/session/romacs-startup.el), in pixels.
const FOURTEEN_POINTS: f32 = 14.0 * 96.0 / 72.0;
#[test]
fn loadup_defaults_to_iosevka_without_a_launcher_override() {
    let vm = editor(Boot::LOADUP.frame, "startup");
    let face = vm.display_default_face().unwrap();
    assert_eq!(face.family, "Iosevka", "LOADUP_DEFAULT_MUST_BE_IOSEVKA");
    // Romacs's own size, 14 points, not the frame's 20-pixel cell.
    assert!((face.pixel_size - FOURTEEN_POINTS).abs() < 0.01, "{face:?}");
    assert_eq!(face.foreground, [212, 197, 160]);
    assert_eq!(face.background, [0, 0, 0]);
}

fn key(vm: &mut Vm, code: i64) {
    let outcome = vm.command_event(CommandEvent::Character(code)).unwrap();
    assert!(outcome.signal.is_none(), "{outcome:?}");
}
/// C-x CODE as one key sequence, through the command loop.
fn chord(vm: &mut Vm, code: i64) {
    let outcome = vm.command_keys(&[CommandEvent::Character(24), CommandEvent::Character(code)]).unwrap();
    assert!(outcome.signal.is_none(), "{outcome:?}");
}

#[test]
fn the_mode_line_shows_process_status_only_in_its_buffer() {
    let mut vm = editor(Boot::LOADUP.frame, "startup");
    printed(&mut vm, r#"(set-window-buffer (split-window-below) (get-buffer-create "*mode-line-probe*"))"#);
    printed(&mut vm, r#"(with-current-buffer "*scratch*"
        (make-local-variable 'mode-line-process)
        (setq mode-line-process '(:eval ":exited")))"#);
    let frame = vm.frame_snapshot(1200, 800).expect("workspace frame");
    for (window, expected) in frame.windows[..2].iter().zip([true, false]) {
        let band = window.snapshot.mode_line.as_ref().expect("visible mode line");
        assert_eq!(band.utf8.contains(":exited"), expected, "{}", band.utf8);
    }
}

#[test]
fn startup_publishes_mode_lines_and_the_stock_theme_s_faces() {
    let mut vm = editor(Boot::LOADUP.frame, "startup");
    printed(&mut vm, r#"(set-window-buffer (split-window-below) (get-buffer-create "*theme-probe*"))"#);
    let snapshot = vm.frame_snapshot(1200, 800).unwrap();
    for (window, name) in snapshot.windows.iter().zip(["*scratch*", "*theme-probe*"]) {
        let band = window.snapshot.mode_line.as_ref().expect("visible mode line");
        assert!(band.utf8.contains(name), "{}", band.utf8);
        assert!(band.utf8.contains("Top") || band.utf8.contains("All"), "{}", band.utf8);
    }
    for name in ["*scratch*", "*theme-probe*"] {
        assert_eq!(printed(&mut vm, &format!(
            "(with-current-buffer {name:?} (list (local-variable-p 'mode-line-format) (equal mode-line-format (default-value 'mode-line-format))))"
        )), "(nil t)");
    }
    printed(&mut vm, "(erase-buffer) (insert \"(defun stock-theme-probe () nil)\") (font-lock-ensure)");
    assert_eq!(printed(&mut vm, "(get-text-property 8 'face)"), "font-lock-function-name-face");
    printed(&mut vm, "(fundamental-mode) (erase-buffer) (insert \"x\")");
    assert_stock_theme_faces(&mut vm);
}

fn assert_stock_theme_faces(vm: &mut Vm) {
    let cases = [
        ("default", "d4c5a0", "000000"),
        ("cursor", "", "9099d9"),
        ("mode-line", "d4c5a0", "1b1814"),
        ("mode-line-inactive", "a99c84", "141414"),
        ("region", "d4c5a0", "191919"),
        ("fringe", "000000", "000000"),
        ("highlight", "d4c5a0", "7030af"),
        ("minibuffer-prompt", "d2b580", ""),
        ("font-lock-keyword-face", "c9a2f2", ""),
        ("font-lock-string-face", "aacb75", ""),
        ("font-lock-comment-face", "a99c84", ""),
        ("font-lock-function-name-face", "e3b56a", ""),
        ("font-lock-variable-name-face", "a8c6bf", ""),
        ("font-lock-constant-face", "e8a070", ""),
        ("font-lock-type-face", "5fb0a8", ""),
        ("font-lock-builtin-face", "d0a3e8", ""),
        ("font-lock-warning-face", "e89e30", ""),
        ("link", "4cc9f0", ""),
        ("error", "c97054", ""),
        ("warning", "e89e30", ""),
        ("success", "00b8ad", ""),
    ];
    let mut actual = Vec::new();
    for (name, foreground, background) in cases {
        printed(vm, &format!("(put-text-property 1 2 'face '{name})"));
        let snapshot = vm.frame_snapshot(1200, 800).unwrap();
        let window = &snapshot.windows[0].snapshot;
        let face = &window.faces[window.text.face_runs[0].face.0 as usize];
        for (expected, rgb) in [(foreground, face.foreground), (background, face.background)] {
            if !expected.is_empty() {
                let [r, g, b] = rgb;
                actual.push((name, format!("{r:02x}{g:02x}{b:02x}"), expected));
            }
        }
    }
    let mismatches: Vec<_> = actual.iter().filter(|(_, observed, expected)| observed != expected).collect();
    assert!(mismatches.is_empty(), "face, observed, expected: {mismatches:?}");
}


#[test]
fn a_file_argument_shows_the_file_beside_the_startup_screen() {
    let dir = std::env::temp_dir().join(format!("romacs-startup-file-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    // A file argument is visited by its canonical name, which a
    // symlinked temporary directory changes (macOS's /tmp).
    let dir = dir.canonicalize().unwrap();
    let file = dir.join("notes.org");
    std::fs::write(&file, "* Heading\nλ body\n").unwrap();
    let (mut vm, started) = session(Boot::LOADUP.frame, "startup-file");
    let started = Started { files: vec![file.clone()], ..started };
    finish_loadup(&mut vm, &started).unwrap();
    let snapshot = vm.frame_snapshot(1200, 800).unwrap();
    assert_eq!(snapshot.windows.len(), 3, "the file, startup screen and minibuffer");
    let bands: Vec<_> = snapshot.windows.iter().filter_map(|window| window.snapshot.mode_line.as_ref())
        .map(|band| band.utf8.as_str()).collect();
    for buffer in ["notes.org", STARTUP_SCREEN] {
        assert!(bands.iter().any(|band| band.contains(buffer)), "{bands:?}");
    }
    assert_eq!(printed(&mut vm, "(get-buffer-window \"*Romacs*\")"), printed(&mut vm, "(next-window)"));
    let path = lisp_string(file.to_str().unwrap());
    assert_eq!(
        printed(&mut vm, &format!(
            "(with-current-buffer (window-buffer (selected-window)) (list (equal buffer-file-name {path}) (buffer-string) (window-point (selected-window))))")),
        "(t \"* Heading\\nλ body\\n\" 1)"
    );
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn startup_point_is_after_the_initial_scratch_message() {
    let mut vm = editor(Boot::LOADUP.frame, "startup");
    assert_eq!(printed(&mut vm,
        r#"(and (equal (buffer-name) "*scratch*")
                (equal (buffer-string) (substitute-command-keys initial-scratch-message))
                (= (point) (point-max)) (= (window-point) (point)))"#), "t");
    let help = printed(&mut vm, "(buffer-string)");
    let start = printed(&mut vm, "(point)");
    key(&mut vm, 120);
    assert_eq!(printed(&mut vm, &format!("(buffer-substring (point-min) {start})")), help);
    assert_eq!(printed(&mut vm, &format!("(buffer-substring {start} (point-max))")), "\"x\"");
    let snapshot = vm.frame_snapshot(1200, 800).unwrap();
    assert_eq!(
        snapshot.windows[0].snapshot.point_byte,
        snapshot.windows[0].snapshot.text.utf8.len()
    );
}

#[test]
fn keymap_commands_manage_nested_windows_and_quit() {
    let mut vm = editor(Boot::LOADUP.frame, "startup");
    chord(&mut vm, 50); // C-x 2
    chord(&mut vm, 51); // C-x 3
    assert_eq!(
        printed(&mut vm, "(length (window-list))"),
        "3"
    );
    chord(&mut vm, 111); // C-x o
    chord(&mut vm, 48); // C-x 0
    assert_eq!(
        printed(&mut vm, "(length (window-list))"),
        "2"
    );
    chord(&mut vm, 49); // C-x 1
    assert_eq!(
        printed(&mut vm, "(length (window-list))"),
        "1"
    );
    key(&mut vm, 120);
    assert_eq!(
        printed(&mut vm, "(buffer-substring (- (point) 1) (point))"),
        "\"x\""
    );
    vm.set_session_host(Some(Box::new(|code| std::panic::resume_unwind(Box::new(code)))));
    let exit = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| chord(&mut vm, 3)));
    assert_eq!(*exit.expect_err("C-x C-c ended the session").downcast::<i32>().unwrap(), 0);
}

/// The WARM census and the boot chain start with the same libraries, but for
/// Romacs's own, which the census leaves out.
#[test]
fn preload_chain_is_the_warm_census_chain() {
    let script = std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/../../tools/lisp-census")).unwrap();
    let start = script.find("BOOTSTRAP_CHAIN = [").expect("census chain") + "BOOTSTRAP_CHAIN = [".len();
    let list = &script[start..start + script[start..].find(']').unwrap()];
    let census: Vec<&str> = list.split(',').map(|s| s.trim().trim_matches('\'')).filter(|s| !s.is_empty()).collect();
    let chain = std::fs::read_to_string(source_lisp().join(tree_file("romacs-loadup-bootstrap"))).unwrap();
    let (_, sites) = crate::loadup::load_sites(&chain).unwrap();
    let first: Vec<&str> = sites.iter().map(|s| s.name.trim_end_matches(".el"))
        .filter(|name| !name.starts_with("romacs-")).take(census.len()).collect();
    assert_eq!((census.len(), first), (17, census));
}

/// A world's noted errors are newest first: a session restored from it
/// takes the oldest as its first, and its own later notes do not
/// replace it.
#[test]
fn a_restored_world_s_oldest_lisp_error_comes_first() {
    let first = on_evaluator(|| {
        let mut vm = Vm::new();
        vm.eval_source(&format!("(setq {LISP_ERRORS} '(\"newest\" \"oldest\"))")).unwrap();
        first_noted_from_world(&mut vm).unwrap();
        note_lisp_error(&mut vm, "this process's own").unwrap();
        first_noted_lisp_error()
    });
    assert_eq!(first.as_deref(), Some("oldest"));
}

fn scratch_lisp(name: &str, files: &[(&str, &str)]) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!("romacs-startup-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    for (file, text) in files { std::fs::write(dir.join(file), text).unwrap(); }
    dir
}

/// The checkout's lisp/, the source tree scratch trees link into.
fn source_lisp() -> std::path::PathBuf {
    std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../lisp")
}

/// The file of the checkout's library NAME, relative to its lisp/: where
/// `load` finds it on the runtime tree's load path.
pub(super) fn tree_file(name: &str) -> String {
    let lisp = source_lisp();
    let file = crate::lisp_layout::locate(&crate::lisp_layout::own_load_path(&lisp).unwrap(), name)
        .unwrap_or_else(|| panic!("no library {name} in {}", lisp.display()));
    file.strip_prefix(&lisp).unwrap().to_string_lossy().into_owned()
}

/// A runtime root for `--loadup`: `lisp/` holding FILES (relative to it),
/// a shared chain of nothing, and an interactive session file that
/// clears `noninteractive` and stands in for the startup sequence, each
/// where the checkout has its library. Returns `lisp/`.
fn scratch_runtime(name: &str, files: &[(&str, &str)]) -> std::path::PathBuf {
    let root = scratch_lisp(name, &[]);
    let gnu = root.join("lisp");
    std::fs::create_dir_all(&gnu).unwrap();
    let place = |path: &str| {
        let file = gnu.join(path);
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        // A file of the tree's own replaces its link, never the source.
        let _ = std::fs::remove_file(&file);
        file
    };
    // Romacs's own Lisp, which the launch loads from its tree, and its
    // layout.
    let source = source_lisp();
    for path in launch_lisp().map(tree_file).chain(["bundled.json".to_owned()]) {
        std::os::unix::fs::symlink(source.join(&path), place(&path)).unwrap();
    }
    for (file, text) in files { std::fs::write(place(file), text).unwrap(); }
    // A scratch chain has no subr.el, whose first keymap makes the VM's own.
    std::fs::write(place(&tree_file(LOADUP_BOOTSTRAP)), "(make-sparse-keymap)\n").unwrap();
    // A scratch chain has no startup.el: its session file clears
    // `noninteractive', stands in for the screen's directory and
    // keymap, and always shows the full startup screen.
    std::fs::write(place(&tree_file("romacs-gui-loadup")), "(setq noninteractive nil)
(setq command-line-default-directory default-directory romacs-startup-screen-map (make-sparse-keymap))
(defun romacs-gui-loadup-after-init () nil)
(defun romacs-gui-loadup-command-line-1 () 'full)
(defun romacs-gui-loadup-startup-buffer (name)
  (or (get-buffer name)
      (with-current-buffer (get-buffer-create name)
        (setq default-directory command-line-default-directory)
        (use-local-map romacs-startup-screen-map)
        (insert \"Romacs\\n\")
        (setq buffer-read-only t)
        (set-buffer-modified-p nil)
        (goto-char (point-min))
        (current-buffer))))
(defun romacs-gui-loadup-startup-screen (buffer concise) (set-window-buffer nil buffer) (set-buffer buffer))
(defun romacs-gui-loadup-normal-top-level () nil)\n").unwrap();
    // A scratch chain has no minibuffer.el or icomplete.el to configure.
    std::fs::write(place(&tree_file("romacs-completion-defaults")), "(provide 'romacs-completion-defaults)\n").unwrap();
    gnu
}
