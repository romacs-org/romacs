//! Command-line visits, saves and confirmation prompts.
use super::*;
use super::super::arguments::parse_position_number;

fn fileio_fixture(case: &str) -> (Vm, std::path::PathBuf) {
    let root = std::env::temp_dir()
        .join("romacs-fileio-gui-evidence").join(format!("{case}-{}", std::process::id()));
    std::fs::create_dir_all(&root).unwrap();
    let root = root.canonicalize().unwrap();
    let file = root.join("notes.org");
    std::fs::write(&file, "first\nsecond\nthird\n").unwrap();
    let (mut vm, started) = session(Boot::LOADUP.frame, case);
    finish_loadup(&mut vm, &Started { files: vec![file.clone()], ..started }).unwrap();
    assert_eq!(printed(&mut vm, "buffer-file-name"), lisp_string(file.to_str().unwrap()), "filename must not be ignored");
    assert_eq!(printed(&mut vm, "(buffer-string)"), "\"first\\nsecond\\nthird\\n\"");
    if let Ok(mutant) = std::env::var("ROMACS_FILEIO_GUI_MUTANT") {
        let source = match mutant.as_str() {
            "supersession" => "(defun verify-visited-file-modtime (&optional buffer) t)",
            "identity" => "(setq find-file-existing-other-name nil)",
            "quit" => "(defun romacs-gui-quit () (interactive) (setq romacs-gui-quit-requested t))",
            "indicator" => "(set-default 'mode-line-format '(\"  %b\"))",
            "prompt" => "(defun romacs-gui-echo (text) nil)",
            _ => panic!("unknown GUI mutant {mutant}"),
        };
        printed(&mut vm, source);
    }
    (vm, file)
}

fn fileio_native_keys(vm: &mut Vm, keys: &[i64]) {
    let mut commands = crate::command::Commands::default();
    let mut presentation = crate::presentation::Presentation::default();
    for code in keys {
        let outcome = presentation.command(vm, &mut commands, CommandEvent::Character(*code)).unwrap();
        if let Some(outcome) = outcome { println!("native key={code}: {outcome:?}"); }
    }
}

/// startup.el `command-line-1': `-l', `-f' and `--eval' run where they
/// stand among the files, after the files before them are visited.
#[test]
fn command_line_options_run_in_order_with_the_files() {
    let root = std::env::temp_dir().join(format!("romacs-startup-options-{}", std::process::id()));
    std::fs::create_dir_all(&root).unwrap();
    let (lib, file) = (root.join("lib.el"), root.join("a.txt"));
    std::fs::write(&lib, "(setq startup-order (list 'loaded)) (defun startup-mark () (setq startup-order (cons 'marked startup-order)))").unwrap();
    std::fs::write(&file, "text\n").unwrap();
    let (mut vm, started) = session(Boot::LOADUP.frame, "startup-options");
    let args: Vec<std::path::PathBuf> = ["-l", lib.to_str().unwrap(), file.to_str().unwrap(),
        "--eval", "(setq startup-order (cons (buffer-name) startup-order))", "-f", "startup-mark"].iter().map(Into::into).collect();
    finish_loadup(&mut vm, &Started { files: args, ..started }).unwrap();
    assert_eq!(printed(&mut vm, "startup-order"), "(marked \"a.txt\" loaded)");
    let trailing: Vec<std::path::PathBuf> = ["--eval", "(setq startup-x 1) junk"].iter().map(Into::into).collect();
    visit_startup_files(&mut vm, &trailing).unwrap();
    assert_eq!(printed(&mut vm, "(list startup-x inhibit-startup-screen)"), "(1 t)");
    let _ = std::fs::remove_dir_all(&root);
}

/// A full launch runs its command line after the user's init, so
/// `-f` reaches a function the init defined.
#[test]
fn a_session_runs_its_command_line_after_the_init() {
    let (mut vm, started) = session(Boot::LOADUP.frame, "startup-init-command");
    let started = Started { files: ["-f", "init-command"].iter().map(Into::into).collect(), ..started };
    printed(&mut vm, "(defun init-command () (setq init-command-ran t))");
    finish_loadup(&mut vm, &started).unwrap();
    assert_eq!(printed(&mut vm, "init-command-ran"), "t");
}

#[test]
fn fileio_gui_native_close_prompts_and_keeps_pending_redraw() {
    let (mut vm, file) = fileio_fixture("native-close");
    printed(&mut vm, "(insert \"unsaved\")");
    let mut presentation = crate::presentation::Presentation::default();
    presentation.submitted(1, std::time::Instant::now());
    assert!(!presentation.window_close(&mut vm).unwrap(), "native WindowClose bypassed unsaved confirmation");
    assert_eq!(printed(&mut vm, "romacs-gui-quit-requested"), "nil");
    // The question is the echo area's message, which the idle pass shows.
    crate::echo::sync_current_message(&mut vm).unwrap();
    let prompt = printed(&mut vm, "(with-current-buffer (window-buffer (minibuffer-window)) (buffer-string))");
    assert!(prompt.contains("(y/n"), "native close must show the keyboard quit prompt: {prompt}");
    assert!(!presentation.ready(), "must not overwrite an in-flight frame");
    presentation.completed(1);
    assert!(presentation.ready(), "pending native-close prompt must redraw after the in-flight frame");
    fileio_native_keys(&mut vm, &[110]);
    assert_eq!(printed(&mut vm, "romacs-gui-quit-requested"), "nil");
    assert!(!presentation.window_close(&mut vm).unwrap());
    fileio_native_keys(&mut vm, &[7]);
    assert_eq!(printed(&mut vm, "romacs-gui-quit-requested"), "nil");
    assert!(!presentation.window_close(&mut vm).unwrap());
    fileio_native_keys(&mut vm, &[121]);
    assert_eq!(printed(&mut vm, "romacs-gui-quit-requested"), "t");
    assert_eq!(std::fs::read_to_string(file).unwrap(), "first\nsecond\nthird\n");
}

fn native_close_rejects_stale_consent(interleave: &str) {
    let (mut vm, file) = fileio_fixture(&format!("stale-{interleave}"));
    printed(&mut vm, "(setq fileio-original (current-buffer)) (insert \"unsaved\")");
    if interleave == "hidden" {
        printed(&mut vm, "(set-buffer (get-buffer-create \"*scratch*\")) (set-window-buffer (selected-window) (current-buffer))");
    }
    let mut presentation = crate::presentation::Presentation::default();
    let mut commands = crate::command::Commands::default();
    assert!(!presentation.window_close(&mut vm).unwrap());
    assert_ne!(printed(&mut vm, "romacs-gui-pending"), "nil");
    if interleave == "switch" {
        printed(&mut vm, "(set-buffer (get-buffer-create \"*scratch*\")) (set-window-buffer (selected-window) (current-buffer))");
    }
    let before_keys = printed(&mut vm, "(buffer-string)");
    let keys: &[i64] = if interleave == "save" { &[24, 19, 121] }
        else if interleave == "switch" { &[121] } else { &[97, 121] };
    for code in keys {
        presentation.command(&mut vm, &mut commands, CommandEvent::Character(*code)).unwrap();
    }
    assert_eq!(printed(&mut vm, "romacs-gui-quit-requested"), "nil", "late y consent: interleave={interleave}");
    assert_eq!(printed(&mut vm, "romacs-gui-pending"), "nil");
    let original = printed(&mut vm, "(with-current-buffer fileio-original (buffer-string))");
    assert!(original.contains("unsaved"));
    if interleave == "edit" {
        assert_eq!(original, "\"unsavedayfirst\\nsecond\\nthird\\n\"");
    } else if interleave == "hidden" {
        assert_eq!(printed(&mut vm, "(buffer-string)"), format!("{}ay\"", before_keys.strip_suffix('"').unwrap()));
        assert_eq!(original, "\"unsavedfirst\\nsecond\\nthird\\n\"");
    }
    if interleave == "save" {
        assert!(std::fs::read_to_string(&file).unwrap().contains("unsaved"));
    } else {
        assert_eq!(std::fs::read_to_string(&file).unwrap(), "first\nsecond\nthird\n");
    }
    assert!(printed(&mut vm, "(buffer-string)").contains('y'), "late y must insert normally");
    println!("stale consent rejected: interleave={interleave}");
}

#[test]
fn fileio_gui_native_close_rejects_stale_consent_after_an_edit() { native_close_rejects_stale_consent("edit"); }
#[test]
fn fileio_gui_native_close_rejects_stale_consent_with_the_file_hidden() { native_close_rejects_stale_consent("hidden"); }
#[test]
fn fileio_gui_native_close_rejects_stale_consent_after_a_switch() { native_close_rejects_stale_consent("switch"); }
#[test]
fn fileio_gui_native_close_rejects_stale_consent_after_a_save() { native_close_rejects_stale_consent("save"); }

fn quit_by_keyboard(vm: &mut Vm, answers: &[i64]) -> romacs_vm::CommandOutcome {
    let events = answers.iter().map(i64::to_string).collect::<Vec<_>>().join(" ");
    printed(vm, &format!("(setq noninteractive nil use-dialog-box nil use-short-answers t
                                y-or-n-p-use-read-key t quit-question nil
                                unread-command-events '(24 3 {events}))"));
    let outcome = vm.host_command().unwrap();
    assert_eq!(outcome.command.as_deref(), Some("save-buffers-kill-terminal"));
    outcome
}

fn observe_quit_question(vm: &mut Vm) {
    printed(vm, "(advice-add 'yes-or-no-p :before (lambda (prompt) (setq quit-question prompt)))");
}

#[test]
fn fileio_gui_quit_checks_hidden_visit_and_restores_answer_keys() {
    let (mut vm, file) = fileio_fixture("hidden");
    printed(&mut vm, "(insert \"unsaved\") (switch-to-buffer \"*scratch*\") (goto-char (point-max))");
    observe_quit_question(&mut vm);
    assert!(quit_by_keyboard(&mut vm, &[110, 110]).signal.is_none());
    assert_eq!(printed(&mut vm, "quit-question"), "\"Modified buffers exist; exit anyway? \"");
    let start = printed(&mut vm, "(point)");
    fileio_native_keys(&mut vm, &[121]);
    assert_eq!(printed(&mut vm, &format!("(buffer-substring {start} (point-max))")), "\"y\"");
    assert_eq!(std::fs::read_to_string(file).unwrap(), "first\nsecond\nthird\n");
}

#[test]
fn file_identity_gui_hardlink_reuses_native_visit() {
    let (mut vm, file) = fileio_fixture("identity-hardlink");
    let hard = file.with_file_name("hard.org");
    let _ = std::fs::remove_file(&hard);
    std::fs::hard_link(&file, &hard).unwrap();
    printed(&mut vm, "(setq identity-original (current-buffer)) (insert \"live\")");
    let sym = file.with_file_name("symlink.org");
    let _ = std::fs::remove_file(&sym);
    std::os::unix::fs::symlink(&file, &sym).unwrap();
    for alias in [hard, sym, file.parent().unwrap().join("./notes.org")] {
        printed(&mut vm, &format!("(find-file {})", lisp_string(alias.to_str().unwrap())));
        assert_eq!(printed(&mut vm, "(eq identity-original (current-buffer))"), "t", "IDENTITY_GUI_HARDLINK_REUSES_NATIVE_BUFFER");
    }
    assert_eq!(printed(&mut vm, "(eq identity-original (current-buffer))"), "t", "IDENTITY_GUI_HARDLINK_REUSES_NATIVE_BUFFER");
    assert_eq!(printed(&mut vm, "(buffer-string)"), "\"livefirst\\nsecond\\nthird\\n\"", "IDENTITY_GUI_PRESERVES_EDITS");
}

#[test]
fn fileio_gui_duplicate_visit_reuses_live_edits() {
    let (mut vm, file) = fileio_fixture("duplicate");
    printed(&mut vm, "(setq fileio-first-buffer (current-buffer)) (insert \"local edit\")");
    let alias = file.parent().unwrap().join("./notes.org");
    printed(&mut vm, &format!("(find-file {})", lisp_string(alias.to_str().unwrap())));
    assert_eq!(printed(&mut vm, "(eq fileio-first-buffer (current-buffer))"), "t", "second visit created a stale competing buffer");
    assert_eq!(printed(&mut vm, "(buffer-string)"), "\"local editfirst\\nsecond\\nthird\\n\"");
    chord(&mut vm, 19);
    assert_eq!(std::fs::read_to_string(&file).unwrap(), "local editfirst\nsecond\nthird\n");
    println!("duplicate alias visit retained same buffer and saved its live edits");
}

#[test]
fn fileio_gui_modified_quit_requires_explicit_confirmation() {
    let (mut vm, file) = fileio_fixture("quit");
    printed(&mut vm, "(insert \"unsaved\")");
    observe_quit_question(&mut vm);
    vm.set_session_host(Some(Box::new(|code| std::panic::resume_unwind(Box::new(code)))));
    assert!(quit_by_keyboard(&mut vm, &[110, 110]).signal.is_none());
    assert_eq!(printed(&mut vm, "quit-question"), "\"Modified buffers exist; exit anyway? \"");
    assert!(quit_by_keyboard(&mut vm, &[110, 7]).signal.is_some());
    assert_eq!(printed(&mut vm, "(buffer-string)"), "\"unsavedfirst\\nsecond\\nthird\\n\"");
    assert_eq!(std::fs::read_to_string(&file).unwrap(), "first\nsecond\nthird\n");
    let exit = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        quit_by_keyboard(&mut vm, &[110, 121]);
    }));
    assert_eq!(*exit.expect_err("the discard answer ends the session").downcast::<i32>().unwrap(), 0);
    assert_eq!(std::fs::read_to_string(file).unwrap(), "first\nsecond\nthird\n");
}

#[test]
fn fileio_gui_plus_line_is_not_a_filename() {
    let (mut vm, file) = fileio_fixture("plus-line");
    visit_startup_files(&mut vm, &["+2".into(), file.clone()]).unwrap();
    assert_eq!(printed(&mut vm, "(point)"), "7");
    visit_startup_files(&mut vm, &["+2:3".into(), file.clone()]).unwrap();
    assert_eq!(printed(&mut vm, "buffer-file-name"), lisp_string(file.to_str().unwrap()));
    assert_eq!(printed(&mut vm, "(point)"), "9");
    let literal = std::env::current_dir().unwrap().join("+2:3");
    visit_startup_files(&mut vm, &["--".into(), "+2:3".into()]).unwrap();
    assert_eq!(printed(&mut vm, "buffer-file-name"), lisp_string(literal.to_str().unwrap()));
    assert_eq!(printed(&mut vm, "(buffer-string)"), "\"\"");
    let plus_two = lisp_string(std::env::current_dir().unwrap().join("+2").to_str().unwrap());
    assert_eq!(printed(&mut vm, &format!("(find-buffer-visiting {plus_two})")), "nil");
}

#[test]
fn fileio_gui_position_columns_follow_display_cells_and_require_digits() {
    let (mut vm, file) = fileio_fixture("display-columns");
    for (text, argument, point) in [("\tabc\n", "+1:4", "2"), ("日本語\n", "+1:3", "2"), ("a\u{301}b\n", "+1:3", "4")] {
        printed(&mut vm, &format!("(erase-buffer) (insert {})", lisp_string(text)));
        visit_startup_files(&mut vm, &[argument.into(), file.clone()]).unwrap();
        assert_eq!(printed(&mut vm, "(point)"), point, "{argument}: {text:?}");
    }
    printed(&mut vm, "(set-default 'mode-line-format '(\"GNU sentinel\"))");
    visit_startup_files(&mut vm, std::slice::from_ref(&file)).unwrap();
    assert_eq!(printed(&mut vm, "(default-value 'mode-line-format)"), "(\"GNU sentinel\")");
    for name in ["++2", "+2:+3", "+2:", "+:3"] {
        assert!(parse_position_number(name).is_none());
        visit_startup_files(&mut vm, &[name.into()]).unwrap();
        assert_eq!(printed(&mut vm, "buffer-file-name"), lisp_string(std::env::current_dir().unwrap().join(name).to_str().unwrap()));
    }
}

/// A session whose quit command never loaded can still be closed.
#[test]
fn native_close_works_without_the_quit_command() {
    let mut vm = editor(Boot::LOADUP.frame, "close-without-quit");
    vm.eval_source("(fmakunbound 'romacs-gui-quit)").unwrap();
    assert!(crate::presentation::Presentation::default().window_close(&mut vm).unwrap());
}

#[test]
fn fileio_gui_reverse_edit_to_saved_bytes_stays_modified() {
    let (mut vm, file) = fileio_fixture("counter-history");
    let before = vm.frame_snapshot(1200, 800).unwrap().windows[0].snapshot.mode_line.clone().unwrap().utf8;
    let original = printed(&mut vm, "(buffer-string)");
    fileio_native_keys(&mut vm, &[120, 127]);
    assert_eq!(printed(&mut vm, "(buffer-string)"), original, "COUNTERS_GUI_REVERSE_BYTES_EQUAL");
    let dirty = printed(&mut vm, "(romacs-gui-dirty-p)");
    let reversed = vm.frame_snapshot(1200, 800).unwrap().windows[0].snapshot.mode_line.clone().unwrap().utf8;
    println!("COUNTERS_REVERSE_EDIT bytes_equal=true dirty={dirty} before={before:?} reversed={reversed:?}; insertion followed by DEL, not undo");
    assert_eq!(dirty, "t", "COUNTERS_GUI_HISTORY_NOT_TEXT_EQUALITY");
    assert_ne!(before, reversed, "COUNTERS_GUI_REVERSE_INDICATOR_STAYS_MODIFIED");
    fileio_native_keys(&mut vm, &[24, 19]);
    assert_eq!(printed(&mut vm, "(romacs-gui-dirty-p)"), "nil", "COUNTERS_GUI_SAVE_CLEARS_NATIVE_STATE");
    assert_eq!(std::fs::read_to_string(file).unwrap(), "first\nsecond\nthird\n");
}

#[test]
fn fileio_gui_visiting_wires_modified_indicator() {
    let (mut vm, _) = fileio_fixture("indicator");
    let before = vm.frame_snapshot(1200, 800).unwrap().windows[0].snapshot.mode_line.clone().unwrap().utf8;
    key(&mut vm, 120);
    let dirty = vm.frame_snapshot(1200, 800).unwrap().windows[0].snapshot.mode_line.clone().unwrap().utf8;
    chord(&mut vm, 19);
    let saved = vm.frame_snapshot(1200, 800).unwrap().windows[0].snapshot.mode_line.clone().unwrap().utf8;
    assert_ne!(before, dirty, "visited buffer mode line does not expose modification");
    assert_eq!(before, saved);
}
