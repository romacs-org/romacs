#[path = "find_file/fixture.rs"]
mod fixture;

use super::printed;
use fixture::{Fixture, attach, quoted};
use romacs_vm::CommandEvent;
use crate::{command, echo, presentation};

const META_X: i64 = (1 << 27) | b'x' as i64;

#[test]
fn find_file_public_api_and_relative_unicode_visit() {
    let fixture = Fixture::new("api");
    std::fs::write(fixture.root.join("notes λ.txt"), "hello λ\n").unwrap();
    let mut vm = fixture.vm();
    assert_eq!(
        printed(
            &mut vm,
            "(list (fboundp 'find-file) (fboundp 'find-file-noselect) (key-binding [24 6]))"
        ),
        "(t t find-file)",
        "FIND_FILE_PUBLIC_CALLABLE_AND_BINDING"
    );
    assert_eq!(
        printed(
            &mut vm,
            "(progn (find-file \"./notes λ.txt\") (buffer-string))"
        ),
        "\"hello λ\\n\"",
        "FIND_FILE_RELATIVE_UNICODE_BYTES"
    );
    assert_eq!(
        printed(&mut vm, "buffer-file-name"),
        quoted(fixture.root.join("notes λ.txt").to_str().unwrap())
    );
    assert_eq!(
        printed(&mut vm, "default-directory"),
        quoted(&format!("{}/", fixture.root.display()))
    );
    assert_eq!(
        printed(
            &mut vm,
            "(condition-case e (find-file 42) (wrong-type-argument e))"
        ),
        "(wrong-type-argument stringp 42)",
        "FIND_FILE_TYPED_FILENAME"
    );
}

#[test]
fn find_file_new_file_noselect_and_dirty_identity() {
    let fixture = Fixture::new("identity");
    let mut vm = fixture.vm();
    assert_eq!(
        printed(
            &mut vm,
            "(let ((old (current-buffer)) (window (window-buffer (selected-window)))) (setq fresh (find-file-noselect \"new file λ.txt\")) (list (eq old (current-buffer)) (eq window (window-buffer (selected-window)))))"
        ),
        "(t t)",
        "FIND_FILE_NOSELECT_PRESERVES_SELECTION"
    );
    assert!(
        !fixture.root.join("new file λ.txt").exists(),
        "FIND_FILE_DELAYED_CREATION"
    );
    assert_eq!(
        printed(
            &mut vm,
            "(progn (find-file \"new file λ.txt\") (insert \"unsaved λ\") (setq saved-point (point)) (find-file \"./new file λ.txt\") (list (eq fresh (current-buffer)) (buffer-string) (= saved-point (point)) (buffer-modified-p)))"
        ),
        "(t \"unsaved λ\" t t)",
        "FIND_FILE_REVISIT_PRESERVES_DIRTY_IDENTITY_AND_POINT"
    );
    assert!(!fixture.root.join("new file λ.txt").exists());
    assert!(!printed(&mut vm, "(save-buffer)").starts_with("VM-ERROR"));
    assert_eq!(
        std::fs::read_to_string(fixture.root.join("new file λ.txt")).unwrap(),
        "unsaved λ\n"
    );
}

/// Press KEYS as commands and answer the last one's outcome.
fn press(vm: &mut romacs_vm::Vm, keys: &[i64]) -> Option<romacs_vm::CommandOutcome> {
    let mut commands = command::Commands::default();
    let mut presentation = presentation::Presentation::default();
    let mut outcome = None;
    for &code in keys {
        outcome = presentation
            .command(vm, &mut commands, CommandEvent::Character(code))
            .unwrap();
    }
    outcome
}

#[test]
fn find_file_interactive_completion() {
    let fixture = Fixture::new("interactive");
    std::fs::write(fixture.root.join("completion λ.txt"), "visited\n").unwrap();
    let mut vm = fixture.vm();
    let seen = attach(&mut vm, "comp\t\r");
    let outcome = press(&mut vm, &[24, 6]);
    assert!(
        outcome.as_ref().is_some_and(|o| o.signal.is_none()),
        "FIND_FILE_REAL_CXCF_DISPATCH: {outcome:?}"
    );
    assert_eq!(
        printed(&mut vm, "(buffer-string)"),
        "\"visited\\n\"",
        "FIND_FILE_TAB_VISITS_COMPLETE_UNICODE_PATH"
    );
    assert!(
        seen.borrow()
            .iter()
            .any(|s| s == &format!("1/1 Find file: {}/completion λ.txt \ncompletion λ.txt\n", fixture.root.display())),
        "FIND_FILE_RENDERED_PROMPT_AND_COMPLETION: {:?}",
        seen.borrow()
    );
}

#[test]
fn find_file_abort_preserves_the_document() {
    let fixture = Fixture::new("abort");
    std::fs::write(fixture.root.join("completion λ.txt"), "visited\n").unwrap();
    let mut vm = fixture.vm();
    vm.eval_source("(find-file \"completion λ.txt\") (insert \"dirty\") (setq before-buffer (current-buffer) before-point (point) before-window (selected-window))").unwrap();
    attach(&mut vm, "absent\u{7}");
    assert_eq!(
        printed(
            &mut vm,
            "(condition-case e (call-interactively 'find-file) (quit 'cancelled))"
        ),
        "cancelled",
        "FIND_FILE_CANCEL_SIGNALS_QUIT"
    );
    assert_eq!(
        printed(
            &mut vm,
            "(list (eq before-buffer (current-buffer)) (= before-point (point)) (eq before-window (selected-window)) (buffer-string) (buffer-modified-p))"
        ),
        "(t t t \"dirtyvisited\\n\" t)",
        "FIND_FILE_ABORT_PRESERVES_DOCUMENT_POINT_SELECTION"
    );
    assert!(!fixture.root.join("absent").exists());
    assert_eq!(
        std::fs::read_to_string(fixture.root.join("completion λ.txt")).unwrap(),
        "visited\n"
    );
}

/// Two visited files: alpha, edited at its point, then beta, shown.
fn two_buffers(fixture: &Fixture) -> romacs_vm::Vm {
    std::fs::write(fixture.root.join("alpha λ.txt"), "Alpha\n").unwrap();
    std::fs::write(fixture.root.join("beta.txt"), "Beta\n").unwrap();
    let mut vm = fixture.vm();
    vm.eval_source("(find-file \"alpha λ.txt\") (goto-char 3) (insert \"dirty\") (setq alpha (current-buffer) alpha-point (point)) (find-file \"beta.txt\") (goto-char 2) (setq beta (current-buffer) beta-point (point))").unwrap();
    vm
}

#[test]
fn switch_buffer_native_entry_completes_and_preserves_the_buffer() {
    let fixture = Fixture::new("buffers");
    let mut vm = two_buffers(&fixture);
    assert_eq!(
        printed(&mut vm, "(key-binding [24 98])"),
        "switch-to-buffer",
        "BUFFER_SWITCH_PUBLIC_BINDING"
    );
    let seen = attach(&mut vm, "alpha\t\r");
    let outcome = press(&mut vm, &[24, 98]);
    assert!(
        outcome.as_ref().is_some_and(|o| o.signal.is_none()),
        "BUFFER_SWITCH_NATIVE_ENTRY: {outcome:?}"
    );
    assert_eq!(
        printed(
            &mut vm,
            "(list (eq alpha (current-buffer)) (eq alpha (window-buffer (selected-window))) (= alpha-point (point)) (buffer-string) (buffer-modified-p))"
        ),
        "(t t t \"Aldirtypha\\n\" t)",
        "BUFFER_SWITCH_PRESERVES_DIRTY_POINT_AND_IDENTITY"
    );
    assert!(
        seen.borrow().iter().any(|s| s.lines().next().is_some_and(|prompt| prompt.contains("Switch to buffer") && prompt.ends_with("alpha λ.txt "))),
        "BUFFER_SWITCH_COMPLETED_NAME: {:?}", seen.borrow()
    );
    assert_eq!(
        printed(
            &mut vm,
            "(progn (switch-to-buffer beta) (list (eq beta (window-buffer (selected-window))) (= beta-point (point)) (buffer-modified-p)))"
        ),
        "(t t nil)",
        "BUFFER_SWITCH_PROGRAMMATIC_SHARED_DISPLAY_ENGINE"
    );
}

#[test]
fn switch_buffer_history_is_recalled_and_outlasts_a_cancel() {
    let fixture = Fixture::new("buffer-history");
    let mut vm = two_buffers(&fixture);
    attach(&mut vm, "alpha\t\r");
    press(&mut vm, &[24, 98]);
    assert_eq!(
        printed(&mut vm, "(length buffer-name-history)"),
        "1",
        "BUFFER_SWITCH_HISTORY_RECORDED"
    );
    vm.eval_source("(switch-to-buffer beta)").unwrap();
    attach(&mut vm, "alpha\u{7}");
    assert_eq!(
        printed(
            &mut vm,
            "(condition-case e (call-interactively 'switch-to-buffer) (quit 'cancelled))"
        ),
        "cancelled"
    );
    assert_eq!(
        printed(
            &mut vm,
            "(list (eq beta (current-buffer)) (= beta-point (point)) (length buffer-name-history))"
        ),
        "(t t 1)",
        "BUFFER_SWITCH_CANCEL_PRESERVES_STATE_AND_HISTORY"
    );
    attach(&mut vm, "\u{1b}p\r");
    assert_eq!(
        printed(
            &mut vm,
            "(progn (call-interactively 'switch-to-buffer) (eq alpha (current-buffer)))"
        ),
        "t",
        "BUFFER_SWITCH_HISTORY_RECALL"
    );
    assert_eq!(
        std::fs::read_to_string(fixture.root.join("alpha λ.txt")).unwrap(),
        "Alpha\n"
    );
}

#[test]
fn find_file_history_is_recalled_and_outlasts_a_cancel() {
    let fixture = Fixture::new("history");
    std::fs::create_dir(fixture.root.join("sub dir")).unwrap();
    std::fs::write(fixture.root.join("sub dir/notes λ.txt"), "nested").unwrap();
    let mut vm = fixture.vm();
    vm.eval_source("(setq start (current-buffer))").unwrap();
    attach(&mut vm, "sub\tno\t\r");
    let visit = "(progn (call-interactively 'find-file) (buffer-string))";
    assert_eq!(printed(&mut vm, visit), "\"nested\"", "FIND_FILE_NESTED_DIRECTORY_COMPLETION");
    let history = printed(&mut vm, "file-name-history");
    assert_eq!(printed(&mut vm, "(length file-name-history)"), "1", "FIND_FILE_HISTORY_RECORDED: {history}");
    vm.eval_source("(switch-to-buffer start)").unwrap();
    attach(&mut vm, "\u{1b}p\r");
    assert_eq!(printed(&mut vm, visit), "\"nested\"", "FIND_FILE_HISTORY_RECALLED");
    assert_eq!(printed(&mut vm, "file-name-history"), history, "FIND_FILE_HISTORY_DEDUPLICATED");
    attach(&mut vm, "zz\u{7}");
    assert_eq!(
        printed(&mut vm, "(condition-case e (call-interactively 'find-file) (quit 'cancelled))"),
        "cancelled"
    );
    assert_eq!(printed(&mut vm, "file-name-history"), history, "FIND_FILE_ABORT_DOES_NOT_ADD_HISTORY");
}

/// C-x C-s over a file another program wrote since the visit asks first:
/// no keeps the disk's bytes and the edits, yes writes the edits.
#[test]
fn saving_over_an_external_write_asks_first() {
    let fixture = Fixture::new("superseded");
    let file = fixture.root.join("shared.txt");
    std::fs::write(&file, "first\n").unwrap();
    let mut vm = fixture.vm();
    vm.eval_source("(find-file \"shared.txt\") (insert \"local \")").unwrap();
    std::fs::write(&file, "external writer\n").unwrap();
    let seen = attach(&mut vm, "no\r");
    press(&mut vm, &[24, 19]);
    assert!(seen.borrow().iter().any(|s| s.contains("Save anyway?")), "SUPERSESSION_ASKS: {:?}", seen.borrow());
    assert_eq!(std::fs::read_to_string(&file).unwrap(), "external writer\n", "REFUSAL_KEEPS_DISK");
    assert_eq!(printed(&mut vm, "(list (buffer-string) (buffer-modified-p))"), "(\"local first\\n\" t)", "REFUSAL_KEEPS_EDITS");
    attach(&mut vm, "yes\r");
    let outcome = press(&mut vm, &[24, 19]);
    assert!(outcome.as_ref().is_some_and(|o| o.signal.is_none()), "CONSENT_SAVES: {outcome:?}");
    assert_eq!(std::fs::read_to_string(&file).unwrap(), "local first\n");
    assert_eq!(printed(&mut vm, "(list (buffer-modified-p) (verify-visited-file-modtime))"), "(nil t)");
}

#[test]
fn find_file_empty_new_buffer_is_created_only_by_explicit_save() {
    let fixture = Fixture::new("empty-save");
    let mut vm = fixture.vm();
    vm.eval_source("(find-file \"empty.txt\")").unwrap();
    assert!(!fixture.root.join("empty.txt").exists());
    vm.eval_source("(save-buffer)").unwrap();
    assert!(
        fixture.root.join("empty.txt").is_file(),
        "FIND_FILE_EMPTY_NEW_EXPLICIT_SAVE_CREATES_FILE"
    );
    assert_eq!(std::fs::read(fixture.root.join("empty.txt")).unwrap(), b"");
}

#[test]
fn extended_command_binding_completion_and_nested_file_prompt() {
    let fixture = Fixture::new("extended-command");
    std::fs::write(fixture.root.join("nested λ.txt"), "Nested file\n").unwrap();
    let mut vm = fixture.vm();
    assert_eq!(
        printed(&mut vm, "(list (not (null (interactive-form 'execute-extended-command))) (key-binding [27 120]))"),
        "(t execute-extended-command)",
        "EXTENDED_COMMAND_PUBLIC_ENTRY"
    );
    vm.eval_source("(defun mx-live-command () (interactive) (insert \"live\"))").unwrap();
    let seen = attach(&mut vm, "mx-live-c\t\r");
    let mut commands = command::Commands::default();
    let mut presentation = presentation::Presentation::default();
    let outcome = presentation.command(&mut vm, &mut commands,
        CommandEvent::Character((1 << 27) | 'x' as i64)).unwrap().unwrap();
    assert!(outcome.signal.is_none(), "EXTENDED_COMMAND_NATIVE_DISPATCH: {outcome:?}");
    assert!(seen.borrow().iter().any(|s| s == "1/1 M-x mx-live-command \nmx-live-command\n"), "{:?}", seen.borrow());
    assert_eq!(printed(&mut vm, "(buffer-substring-no-properties (- (point) 4) (point))"), "\"live\"");
    attach(&mut vm, "find-f\t\rnested λ.txt\r");
    assert_eq!(printed(&mut vm,
        "(progn (call-interactively 'execute-extended-command) (buffer-string))"),
        "\"Nested file\\n\"", "EXTENDED_COMMAND_NESTED_FIND_FILE");
}

#[test]
fn extended_command_cancel_history_rejection_and_prefix() {
    let fixture = Fixture::new("extended-command-policy");
    let mut vm = fixture.vm();
    vm.eval_source("(defun mx-prefix-command (arg) (interactive \"P\") (setq mx-prefix-seen arg)) (defun mx-not-interactive () (setq mx-forbidden t)) (setq mx-forbidden nil mx-prefix-seen nil) (goto-char 3) (setq mx-buffer (current-buffer) mx-point (point))").unwrap();
    assert_eq!(printed(&mut vm,
        "(progn (execute-extended-command '(4) \"mx-prefix-command\") mx-prefix-seen)"),
        "(4)", "EXTENDED_COMMAND_PREFIX_FORWARDED");
    attach(&mut vm, "mx-prefix-command\r");
    assert_eq!(printed(&mut vm,
        "(progn (call-interactively 'execute-extended-command) (car extended-command-history))"),
        "\"mx-prefix-command\"", "EXTENDED_COMMAND_HISTORY");
    attach(&mut vm, "\u{1b}p\r");
    assert_eq!(printed(&mut vm,
        "(progn (call-interactively 'execute-extended-command) (length extended-command-history))"),
        "1", "EXTENDED_COMMAND_HISTORY_RECALL");
    attach(&mut vm, "does-not-exist\u{7}");
    assert_eq!(printed(&mut vm,
        "(condition-case e (call-interactively 'execute-extended-command) (quit 'cancelled))"),
        "cancelled", "EXTENDED_COMMAND_CANCEL");
    assert_eq!(printed(&mut vm,
        "(list (eq mx-buffer (current-buffer)) (= mx-point (point)) (length extended-command-history))"),
        "(t t 1)", "EXTENDED_COMMAND_CANCEL_PRESERVES_STATE");
    for name in ["mx-not-interactive", "mx-no-such-command"] {
        assert_eq!(printed(&mut vm, &format!(
            "(condition-case e (execute-extended-command nil {}) (error 'refused))", quoted(name))),
            "refused", "EXTENDED_COMMAND_REJECTS_NONCOMMAND");
    }
    assert_eq!(printed(&mut vm, "mx-forbidden"), "nil");
}

/// An installed package's command is an interactive autoload: M-x offers
/// and accepts it by name without loading its file, and running it loads the
/// file. A non-interactive autoload stays refused, still unloaded.
#[test]
fn extended_command_runs_interactive_autoloads() {
    let fixture = Fixture::new("extended-command-autoload");
    let library = fixture.root.join("mx-package.el");
    std::fs::write(&library, "(setq mx-package-loads (1+ mx-package-loads))\n\
        (defun mx-autoloaded () (interactive) (setq mx-autoloaded-ran t))\n\
        (defun mx-auto-plain () (setq mx-forbidden t))\n").unwrap();
    let mut vm = fixture.vm();
    vm.eval_source(&format!("(setq mx-package-loads 0 mx-autoloaded-ran nil mx-forbidden nil)
        (autoload 'mx-autoloaded {0} nil t) (autoload 'mx-auto-plain {0})", quoted(&library.to_string_lossy()))).unwrap();
    assert_eq!(printed(&mut vm,
        "(list (and (member \"mx-autoloaded\" (all-completions \"mx-auto\" obarray #'commandp)) t) (member \"mx-auto-plain\" (all-completions \"mx-auto\" obarray #'commandp)) mx-package-loads)"),
        "(t nil 0)", "EXTENDED_COMMAND_OFFERS_AUTOLOAD_UNLOADED");
    assert_eq!(printed(&mut vm,
        "(condition-case e (execute-extended-command nil \"mx-auto-plain\") (error 'refused))"),
        "refused", "EXTENDED_COMMAND_REJECTS_NONINTERACTIVE_AUTOLOAD");
    attach(&mut vm, "mx-autol\t\r");
    assert_eq!(printed(&mut vm,
        "(progn (call-interactively 'execute-extended-command) (list mx-autoloaded-ran mx-package-loads mx-forbidden))"),
        "(t 1 nil)", "EXTENDED_COMMAND_LOADS_AUTOLOAD_ON_CALL");
    // GNU's M-x runs a named keyboard macro through command-execute.
    assert_eq!(printed(&mut vm,
        "(progn (fset 'mx-macro \"xy\") (erase-buffer) (execute-extended-command nil \"mx-macro\") (buffer-string))"),
        "\"xy\"", "EXTENDED_COMMAND_RUNS_NAMED_KEYBOARD_MACRO");
}

#[test]
fn extended_command_escape_entry_and_errors_keep_editor_usable() {
    let fixture = Fixture::new("extended-command-errors");
    let mut vm = fixture.vm();
    vm.eval_source("(defun mx-raises () (interactive) (error \"Command failed: 100%%\")) (defun mx-noncommand () (setq mx-forbidden t) (error \"must not run\")) (setq mx-forbidden nil mx-before (buffer-string) mx-point (point))").unwrap();
    let mut commands = command::Commands::default();
    let mut presentation = presentation::Presentation::default();
    attach(&mut vm, "mx-raises\r");
    assert!(presentation.command(&mut vm, &mut commands, CommandEvent::Character(27)).unwrap().is_none());
    let failed = presentation.command(&mut vm, &mut commands, CommandEvent::Character(120)).unwrap().unwrap();
    assert_eq!(failed.signal.as_ref().unwrap().condition, "error", "EXTENDED_COMMAND_PRESERVES_ERROR");
    assert_eq!(echo::text(&mut vm).unwrap(), "Command failed: 100%", "EXTENDED_COMMAND_ERROR_MESSAGE");
    attach(&mut vm, "mx-noncommand\r\u{7}");
    let rejected = presentation.command(&mut vm, &mut commands,
        CommandEvent::Character((1 << 27) | 'x' as i64)).unwrap().unwrap();
    assert_eq!(rejected.signal.as_ref().unwrap().condition, "minibuffer-quit", "THE_INVALID_NAME_STAYS_AT_THE_PROMPT");
    assert_eq!(printed(&mut vm, "mx-forbidden"), "nil", "EXTENDED_COMMAND_REJECTS_TYPED_NONCOMMAND");
    attach(&mut vm, "find-file\u{7}");
    let cancelled = presentation.command(&mut vm, &mut commands,
        CommandEvent::Character((1 << 27) | 'x' as i64)).unwrap().unwrap();
    assert!(cancelled.signal.is_some(), "EXTENDED_COMMAND_QUIT_REACHES_COMMAND_LOOP");
    assert_eq!(printed(&mut vm, "(list (equal mx-before (buffer-string)) (= mx-point (point)))"), "(t t)");
    presentation.command(&mut vm, &mut commands, CommandEvent::Character('!' as i64)).unwrap();
    assert_eq!(printed(&mut vm, "(buffer-substring-no-properties (- (point) 1) (point))"), "\"!\"", "EXTENDED_COMMAND_ERROR_RECOVERY");
}

#[test]
fn extended_command_preserves_prompted_command_identity() {
    let fixture = Fixture::new("mx-identity");
    let mut vm = fixture.vm();
    for spec in ["(list (read-string \"Argument: \"))", "(list (read-from-minibuffer \"Argument: \"))"] {
        vm.eval_source(&format!(
            "(defun mx-identity (arg) (interactive {spec}) (setq mx-identities (list this-command real-this-command last-command arg) this-command 'mx-repeat-sentinel)) (setq last-command 'prior-command real-last-command 'prior-real)"
        )).unwrap();
        attach(&mut vm, "mx-identity\ranswer\r");
        let mut commands = command::Commands::default();
        let mut presentation = presentation::Presentation::default();
        let outcome = presentation.command(&mut vm, &mut commands, CommandEvent::Character(META_X)).unwrap().unwrap();
        assert!(outcome.signal.is_none(), "MX_PROMPTED_IDENTITY_EXECUTION: {outcome:?}");
        assert_eq!(printed(&mut vm, "mx-identities"), "(mx-identity mx-identity prior-command \"answer\")", "MX_ARGUMENT_PREPARATION_RESTORES_IDENTITIES");
        assert_eq!(printed(&mut vm, "(list last-command real-last-command)"), "(mx-repeat-sentinel mx-identity)", "MX_COMMAND_LOOP_RECORDS_RESULTING_IDENTITIES");
    }
}

#[test]
fn extended_command_nested_raw_prompt_does_not_blanket_restore_identity() {
    let fixture = Fixture::new("mx-nested-identity");
    let mut vm = fixture.vm();
    vm.eval_source("(defun mx-inner-reader () (interactive) (let ((enable-recursive-minibuffers t)) (read-string \"Inner: \")) (setq mx-inner-identities (list this-command real-this-command last-command real-last-command))) (define-key minibuffer-local-map [1] 'mx-inner-reader) (defun mx-outer-reader (arg) (interactive (list (read-string \"Outer: \"))) (setq mx-outer-identities (list this-command real-this-command last-command))) (setq last-command 'prior-command)").unwrap();
    attach(&mut vm, "mx-outer-reader\r\u{1}inner\router\r");
    let mut commands = command::Commands::default();
    let mut presentation = presentation::Presentation::default();
    let outcome = presentation.command(&mut vm, &mut commands, CommandEvent::Character(META_X)).unwrap().unwrap();
    assert!(outcome.signal.is_none(), "MX_NESTED_IDENTITY_EXECUTION: {outcome:?}");
    assert_eq!(printed(&mut vm, "mx-inner-identities"), "(exit-minibuffer exit-minibuffer self-insert-command self-insert-command)", "MX_RAW_PROMPT_NOT_BLANKET_RESTORED");
    assert_eq!(printed(&mut vm, "mx-outer-identities"), "(mx-outer-reader mx-outer-reader prior-command)", "MX_OUTER_INTERACTIVE_BOUNDARY_RESTORES");
}
