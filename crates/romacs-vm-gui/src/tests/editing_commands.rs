use crate::{command, echo, presentation};

use romacs_vm::{CommandEvent, HostEvent, HostFrame, HostInput, Vm};
use std::collections::VecDeque;

use super::printed;
use crate::test_world::editor;

fn setup() -> Vm {
    let mut vm = editor((1000, 700, 20, 10), "editing");
    vm.eval_source("(switch-to-buffer (get-buffer-create \"editing-contract\")) (transient-mark-mode 1) (delete-selection-mode 1) (insert \"first λ\nsecond\n\") (goto-char 5)").unwrap();
    let (line, column) = vm.canonical_cell();
    let engine = std::rc::Rc::new(std::cell::RefCell::new(romacs_layout::LayoutEngine::cells(line, column)));
    vm.set_layout_host(Some(Box::new(crate::measure::Host { engine })));
    vm
}
struct Keys(VecDeque<HostEvent>);
impl HostInput for Keys {
    fn input_pending(&mut self) -> bool { false }
    fn redisplay(&mut self, _: HostFrame) -> Result<Vec<romacs_vm::WindowEnd>, String> {
        Ok(vec![])
    }
    fn next_event(&mut self, _: Option<std::time::Duration>) -> Result<HostEvent, String> {
        self.0.pop_front().ok_or_else(|| "editing input exhausted".into())
    }
}
fn input(vm: &mut Vm, text: &str) {
    vm.set_host_input(Some(Box::new(Keys(text.chars().map(|c| HostEvent::Key(CommandEvent::Character(c as i64))).collect()))));
}
#[test]
fn active_selection_is_deleted_or_replaced_by_ordinary_keys() {
    let mut vm = setup();
    vm.set_display_host(Some(Box::new(crate::fonts::Display::new().unwrap())));
    assert!(vm.open_display());
    vm.eval_source("(normal-erase-is-backspace-mode 1)").unwrap();
    for reverse in [false, true] {
        for (event, expected, point) in [
            (CommandEvent::Character(127), "ac", 2),
            (CommandEvent::Character(4), "ac", 2),
            (CommandEvent::Named("backspace".into()), "ac", 2),
            (CommandEvent::Named("delete".into()), "ac", 2),
            (CommandEvent::Character(88), "aXc", 3),
        ] {
            vm.eval_source("(erase-buffer) (insert \"aλb界c\") (setq kill-ring '(\"sentinel\"))").unwrap();
            vm.eval_source(if reverse { "(goto-char 2) (set-mark 5)" } else { "(goto-char 5) (set-mark 2)" }).unwrap();
            let mut commands = command::Commands::default();
            let outcome = commands.dispatch(&mut vm, event.clone()).unwrap().unwrap_or_else(|| panic!("no command for {event:?}"));
            assert!(outcome.signal.is_none(), "SELECTION_EDIT_EXECUTES: {event:?} {outcome:?}");
            assert_eq!(printed(&mut vm, "(buffer-string)"), serde_json::to_string(expected).unwrap(), "ACTIVE_SELECTION_REPLACED: {event:?}, reverse={reverse}");
            assert_eq!(printed(&mut vm, "(point)"), point.to_string());
            assert_eq!(printed(&mut vm, "(list mark-active kill-ring)"), "(nil (\"sentinel\"))", "DELETE_SELECTION_DOES_NOT_KILL");
        }
    }
    let before = printed(&mut vm, "(buffer-string)");
    let mut commands = command::Commands::default();
    assert!(commands.dispatch(&mut vm, CommandEvent::Character(8)).unwrap().is_none());
    assert!(commands.in_prefix(), "C-h starts GNU's help prefix");
    assert_eq!(printed(&mut vm, "(buffer-string)"), before, "the help prefix does not edit");
}

#[test]
fn selection_replacement_respects_readonly_and_inactive_marks() {
    let mut vm = setup();
    vm.eval_source("(erase-buffer) (insert \"abcde\") (goto-char 4) (set-mark 2) (setq buffer-read-only t saved-tick (buffer-chars-modified-tick))").unwrap();
    let mut commands = command::Commands::default();
    for event in [127,4,88] {
        let out = commands.dispatch(&mut vm, CommandEvent::Character(event)).unwrap().unwrap();
        assert_eq!(out.signal.unwrap().condition,"buffer-read-only");
        assert_eq!(printed(&mut vm,"(list (buffer-string) (point) mark-active (= saved-tick (buffer-chars-modified-tick)))"),"(\"abcde\" 4 t t)","READONLY_SELECTION_MUST_REMAIN_INTACT");
    }
    vm.eval_source("(setq buffer-read-only nil) (deactivate-mark t)").unwrap();
    commands.dispatch(&mut vm, CommandEvent::Character(4)).unwrap();
    assert_eq!(printed(&mut vm,"(buffer-string)"),"\"abce\"","INACTIVE_MARK_DOES_NOT_SELECT_TEXT");
}

#[test]
fn selection_replacement_preserves_prefix_narrowing_and_empty_region_semantics() {
    let mut vm = setup();
    let mut commands = command::Commands::default();
    vm.eval_source("(erase-buffer) (insert \"abcdef\") (set-mark 2) (goto-char 5) (narrow-to-region 3 6)").unwrap();
    commands.dispatch(&mut vm, CommandEvent::Character(4)).unwrap();
    assert_eq!(printed(&mut vm,"(progn (widen) (buffer-string))"),"\"abef\"","SELECTION_DELETE_CLIPS_TO_ACCESSIBLE_REGION");
    vm.eval_source("(set-mark 2) (goto-char 3)").unwrap();
    commands.dispatch(&mut vm, CommandEvent::Character(21)).unwrap();
    commands.dispatch(&mut vm, CommandEvent::Character(88)).unwrap();
    assert_eq!(printed(&mut vm,"(buffer-string)"),"\"aXXXXef\"","PREFIX_REPLACES_SELECTION_ONCE_THEN_REPEATS_INSERTION");
    vm.eval_source("(goto-char 2) (set-mark 2) (setq use-empty-active-region t)").unwrap();
    commands.dispatch(&mut vm, CommandEvent::Character(4)).unwrap();
    assert_eq!(printed(&mut vm,"(buffer-string)"),"\"aXXXef\"","EMPTY_REGION_DOES_NOT_SWALLOW_DELETE_COMMAND");
    vm.eval_source("(delete-selection-mode -1) (goto-char 2) (set-mark 4)").unwrap();
    commands.dispatch(&mut vm, CommandEvent::Character(90)).unwrap();
    assert_eq!(printed(&mut vm,"(buffer-string)"),"\"aZXXXef\"","DISABLED_DELETE_SELECTION_DOES_NOT_REPLACE_TEXT");
    vm.eval_source("(delete-selection-mode 1) (goto-char 2) (set-mark 6) (delete-char 1)").unwrap();
    assert_eq!(printed(&mut vm,"(buffer-string)"),"\"aXXXef\"","PROGRAMMATIC_DELETION_DOES_NOT_REPLACE_SELECTION");
}

#[test]
fn selection_replacement_also_runs_inside_recursive_prompts() {
    let mut vm = setup();
    input(&mut vm,"abcd\u{2}\u{2}\u{2}\u{2}\0\u{6}\u{6}Z\r");
    assert_eq!(printed(&mut vm,"(read-string \"Choose: \")"),"\"Zcd\"","PROMPT_TYPING_REPLACES_ONLY_SELECTED_INPUT");
    input(&mut vm,"abcd\u{2}\u{2}\u{2}\u{2}\0\u{6}\u{6}\u{7f}\r");
    assert_eq!(printed(&mut vm,"(read-string \"Choose: \")"),"\"cd\"","PROMPT_BACKSPACE_DELETES_ONLY_SELECTED_INPUT");
    // C-a stops at the input's start, after the read-only prompt, so the
    // selection holds only input (pinned GNU's answers).
    for (code, expected) in [('Z', "\"Zcd\""), ('\u{7f}', "\"cd\""), ('\u{4}', "\"cd\"")] {
        input(&mut vm, &format!("abcd\u{1}\0\u{6}\u{6}{code}\r"));
        assert_eq!(printed(&mut vm,"(read-string \"Choose: \")"),expected,"PROMPT_BEGINNING_SELECTS_ONLY_INPUT");
    }
    assert_eq!(printed(&mut vm,"(list (buffer-string) (point) (minibuffer-depth))"),"(\"first λ\\nsecond\\n\" 5 0)","PROMPT_SELECTION_RESTORES_CALLER_STATE");
}

#[test]
fn ordinary_region_copy_kill_yank_and_registers_share_state() {
    let mut vm = setup();
    assert_eq!(printed(&mut vm, "(list (fboundp 'copy-region-as-kill) (not (null (interactive-form 'kill-region))) (fboundp 'copy-to-register))"),
               "(t t t)", "SHARED_EDITING_COMMANDS_AVAILABLE");
    assert_eq!(printed(&mut vm, "(progn (goto-char 1) (call-interactively 'set-mark-command) (goto-char 8) (call-interactively 'copy-region-as-kill) (list (car kill-ring) mark-active (buffer-string)))"),
               "(\"first λ\" t \"first λ\\nsecond\\n\")", "COPY_REGION_USES_ORDINARY_MARK");
    assert_eq!(printed(&mut vm, "(progn (copy-to-register ?a 1 8) (point-to-register ?p) (goto-char (point-max)) (insert-register ?a) (jump-to-register ?p) (point))"), "8", "TEXT_AND_POINT_REGISTERS_SHARE_BUFFER_MARKERS");
    assert_eq!(printed(&mut vm, "(progn (setq last-command nil) (kill-region 1 3) (setq last-command 'kill-region) (kill-region 1 3) (equal (car kill-ring) \"firs\"))"), "t", "CONSECUTIVE_KILLS_APPEND");
    assert_eq!(printed(&mut vm, "(progn (kill-new \"replacement\") (goto-char 1) (yank) (setq last-command 'yank) (yank-pop 1) (equal (buffer-substring-no-properties 1 5) \"firs\"))"), "t", "YANK_POP_REPLACES_ONLY_ITS_INSERTION");
    vm.eval_source("(setq buffer-read-only t last-command nil)").unwrap();
    assert_eq!(printed(&mut vm, "(condition-case e (kill-region 1 5) (buffer-read-only (list (car e) (equal (car kill-ring) \"firs\"))))"), "(buffer-read-only t)", "READONLY_KILL_COPIES_BUT_NEVER_DELETES");
}

/// GNU's answers for kills and yanks: handlers, exclusions, handled
/// properties, the ring's length and rotation. They were recorded in
/// `*scratch*`, whose mode makes `font-lock-defaults` local, so a row's
/// `let` of it does not reach the temporary buffer it yanks into.
#[test]
fn kills_and_yanks_answer_as_gnu_recorded() {
    let mut vm = setup();
    vm.eval_source("(setq-local font-lock-defaults nil)").unwrap();
    vm.set_collection_floor(1);
    let rows: Vec<_> = include_str!("../../tests/fixtures/yank-answers.jsonl").lines().collect();
    assert_eq!(rows.len(), 127);
    let mut failures = vec![];
    for (index, row) in rows.into_iter().enumerate() {
        let row: serde_json::Value = serde_json::from_str(row).unwrap();
        let entry = vm.compile(&romacs_vm::Form::from_json(row["form"].clone()).unwrap()).unwrap();
        let answer = vm.execute(entry).map(romacs_vm::Local::root);
        vm.collect_garbage();
        let answer = answer.and_then(|answer| answer.get(&vm)?.display());
        if answer.as_deref() != Ok(row["answer"].as_str().unwrap()) {
            failures.push(format!("{index}: {} => {answer:?}, GNU {}", row["form"], row["answer"]));
        }
    }
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

/// A kill and yank of "x" with PROPERTIES put on it, then ASKED.
fn yanked(vm: &mut Vm, properties: &str, asked: &str) -> String {
    printed(vm, &format!("(let ((kill-ring nil) (kill-ring-yank-pointer nil))
        (with-temp-buffer (insert \"x\") (add-text-properties 1 2 {properties}) (kill-region 1 2) (yank) {asked}))"))
}

#[test]
fn yank_callbacks_keep_property_identity_across_a_moving_collection() {
    let mut vm = setup();
    vm.set_gc_moving(true);
    let before = vm.heap_stats().collections;
    let killed = "(get-text-property 0 'p (car kill-ring))";
    assert_eq!(yanked(&mut vm, "(list 'p (vector 41) 'yank-handler (list (lambda (s) (garbage-collect) (insert s))))",
                      &format!("(list (get-text-property 1 'p) (eq (get-text-property 1 'p) {killed}))")), "([41] t)");
    // A handled property's callback runs before the property is excluded.
    vm.eval_source("(setq yank-excluded-properties '(p) yank-handled-properties
        (list (cons 'p (lambda (value start end) (garbage-collect) (put-text-property start end 'handled value)))))").unwrap();
    assert_eq!(yanked(&mut vm, "(list 'p (vector 42))",
                      &format!("(list (get-text-property 1 'p) (get-text-property 1 'handled) (eq (get-text-property 1 'handled) {killed}))")), "(nil [42] t)");
    assert!(vm.heap_stats().collections >= before + 2, "each callback must collect");
}

#[test]
fn default_yank_handlers_materialize_font_lock_face_and_category() {
    let mut vm = setup();
    vm.eval_source("(put 'cat 'face 'bold)").unwrap();
    assert_eq!(yanked(&mut vm, "'(font-lock-face italic)", "(get-text-property 1 'face)"), "italic");
    assert_eq!(yanked(&mut vm, "'(category cat)", "(get-text-property 1 'face)"), "bold");
}

#[test]
fn a_failing_yank_handler_unwinds_and_the_session_remains_usable() {
    let mut vm = setup();
    assert_eq!(printed(&mut vm, "(condition-case nil (with-temp-buffer (insert-for-yank (propertize \"x\" 'yank-handler (list (lambda (_) (signal 'error nil)))))) (error 7))"), "7");
    assert_eq!(printed(&mut vm, "(with-temp-buffer (insert \"ok\") (buffer-size))"), "2");
}

/// A handler found through a category is the one put directly: one run.
#[test]
fn a_yank_splits_only_where_the_resolved_handler_changes() {
    let mut vm = setup();
    assert_eq!(printed(&mut vm, "(let* ((s (copy-sequence \"λ🙂ê!\")) (parts nil)
          (handler (list (lambda (part) (push (list (length part) (get-text-property 2 'face part)) parts) (insert part)))))
        (put 'category-a 'yank-handler handler)
        (put-text-property 0 1 'yank-handler handler s)
        (put-text-property 1 3 'category 'category-a s)
        (put-text-property 2 3 'face 'bold s)
        (with-temp-buffer (insert-for-yank s) (list parts (buffer-substring-no-properties 1 (point-max)))))"), "(((3 bold)) \"λ🙂ê!\")");
}

#[test]
fn an_empty_clipboard_is_no_new_kill() {
    let mut vm = setup();
    vm.eval_source("(setq kill-ring nil)").unwrap();
    // An empty CLIPBOARD (another program, or a read racing a set) is no
    // new text: `current-kill' keeps the kill, as GNU's select.el does.
    assert_eq!(printed(&mut vm, "(let ((set (symbol-function 'romacs--clipboard-set)) (get (symbol-function 'romacs--clipboard-text)) (interprogram-cut-function 'romacs-clipboard-select-text) (interprogram-paste-function 'romacs-clipboard-selection-value))
        (defvar romacs-test-desktop nil)
        (unwind-protect
            (progn (fset 'romacs--clipboard-set (lambda (text) (setq romacs-test-desktop text)))
                   (fset 'romacs--clipboard-text (lambda () romacs-test-desktop))
                   (kill-new \"killed\") (setq romacs-test-desktop \"\")
                   (list (current-kill 0) (length kill-ring) (progn (setq romacs-test-desktop \"other\") (current-kill 0))))
          (fset 'romacs--clipboard-set set) (fset 'romacs--clipboard-text get)))"),
               "(\"killed\" 1 \"other\")", "EMPTY_CLIPBOARD_IS_NO_NEW_TEXT");
}

#[test]
fn active_regions_are_rendered_without_modifying_text() {
    let mut vm = setup();
    vm.eval_source("(goto-char 2) (set-mark 6) (activate-mark) (setq saved-tick (buffer-chars-modified-tick))").unwrap();
    let frame = vm.frame_snapshot(1000, 700).unwrap();
    let selected = frame.windows.iter().find(|w| w.snapshot.text.utf8 == "first λ\nsecond\n").unwrap();
    let snap = &selected.snapshot;
    let has_region = snap.text.face_runs.iter().any(|run| {
        run.bytes.contains(&2) && snap.faces[run.face.0 as usize].background == [25, 25, 25]
    });
    assert!(has_region, "ACTIVE_REGION_MUST_REACH_NATIVE_FACE_RUNS: {}", printed(&mut vm, "(list mark-active transient-mark-mode (face-background 'region) redisplay-highlight-region-function)"));
    assert_eq!(printed(&mut vm, "(list (point) (mark t) (= saved-tick (buffer-chars-modified-tick)) (get-text-property 3 'face))"), "(2 6 t nil)", "REGION_PAINT_IS_A_STATE_PRESERVING_QUERY");
    vm.eval_source("(deactivate-mark t)").unwrap();
    let frame = vm.frame_snapshot(1000, 700).unwrap();
    assert!(!frame.windows.iter().any(|w| w.snapshot.text.utf8 == "first λ\nsecond\n" && w.snapshot.text.face_runs.iter().any(|run| w.snapshot.faces[run.face.0 as usize].background == [25, 25, 25])));
}

#[test]
fn selection_errors_and_yank_pop_keep_user_orientation() {
    let mut vm = setup();
    assert_eq!(printed(&mut vm, "(condition-case e (call-interactively 'kill-region) (user-error 'no-region))"), "no-region", "NO_MARK_EXPLAINS_MISSING_REGION");
    vm.eval_source("(erase-buffer) (kill-new \"old\") (kill-new \"new\") (yank '(4)) (setq last-command 'yank) (yank-pop 1)").unwrap();
    assert_eq!(printed(&mut vm, "(list (point) (mark t) (equal (buffer-string) \"old\"))"), "(1 4 t)", "YANK_POP_PRESERVES_PREFIXED_YANK_ORIENTATION");
    vm.set_echo_area_host(true);
    vm.eval_source("(let ((eval-expression-print-length 2)) (eval-expression '(list 1 2 3)))").unwrap();
    // The value is the echo area's message, shown once the command returns.
    echo::show_current_message(&mut vm).unwrap();
    assert_eq!(echo::text(&mut vm).unwrap(), "(1 2 ...)", "EVAL_PRINT_CONTROLS_ARE_DYNAMIC");
}

#[test]
fn interactive_backward_kills_prepend_to_the_same_entry() {
    let mut vm = setup();
    vm.eval_source("(erase-buffer) (insert \"abcdef\") (set-mark 5) (goto-char 7)").unwrap();
    let mut commands = command::Commands::default();
    commands.dispatch(&mut vm, CommandEvent::Character(23)).unwrap();
    vm.eval_source("(set-mark 5) (goto-char 3)").unwrap();
    commands.dispatch(&mut vm, CommandEvent::Character(23)).unwrap();
    assert_eq!(printed(&mut vm, "(list (equal (car kill-ring) \"cdef\") (buffer-string))"), "(t \"ab\")", "BACKWARD_INTERACTIVE_KILLS_PREPEND");
}

#[test]
fn mark_history_and_moving_registers_are_buffer_owned() {
    let mut vm = setup();
    assert_eq!(printed(&mut vm, "(progn (goto-char 2) (push-mark 3 t) (push-mark 7 t) (pop-mark) (list (mark t) mark-active))"), "(3 nil)", "MARK_RING_REUSES_MOVING_MARKERS");
    assert_eq!(printed(&mut vm, "(progn (goto-char 6) (point-to-register ?p) (goto-char 1) (insert \"λ\") (jump-to-register ?p) (point))"), "7", "POINT_REGISTER_FOLLOWS_UNICODE_INSERTION");
    assert_eq!(printed(&mut vm, "(progn (copy-to-register ?t 1 2) (append-to-register ?t 2 3) (prepend-to-register ?t 3 4) (get-register ?t))"), "\"iλf\"", "TEXT_REGISTER_APPEND_PREPEND");
    vm.eval_source("(setq original-editing-buffer (current-buffer)) (set-mark 3) (switch-to-buffer (get-buffer-create \"independent-marks\")) (insert \"other\")").unwrap();
    assert_eq!(printed(&mut vm, "(list (mark t) mark-active mark-ring)"), "(nil nil nil)", "OTHER_BUFFER_HAS_NO_SELECTION_OR_RING");
    vm.eval_source("(switch-to-buffer original-editing-buffer) (set-mark 3) (goto-char 8) (narrow-to-region 4 10)").unwrap();
    let mut commands = command::Commands::default();
    commands.dispatch(&mut vm, CommandEvent::Character(134_217_788)).unwrap();
    assert_eq!(printed(&mut vm, "(point)"), "4", "META_LESS_HONORS_NARROWING");
    vm.eval_source("(widen) (kill-buffer original-editing-buffer)").unwrap();
    assert_eq!(printed(&mut vm, "(condition-case e (jump-to-register ?p) (user-error 'dead-point-register))"), "dead-point-register", "DEAD_POINT_REGISTER_REFUSES_WITHOUT_SWITCHING");
}

#[test]
fn editing_failures_quit_and_one_key_registers_preserve_the_document() {
    let mut vm = setup();
    let mut commands = command::Commands::default();
    input(&mut vm, "(setq must-not-run 1) (\r\u{7}");
    let result = commands.dispatch(&mut vm, CommandEvent::Character(134_217_786)).unwrap().unwrap();
    assert!(result.signal.is_some(), "MALFORMED_TRAILING_FORM_MUST_REMAIN_AT_PROMPT");
    assert_eq!(printed(&mut vm, "(list (boundp 'must-not-run) (point) read-expression-history (minibuffer-depth))"), "(nil 5 nil 0)");
    input(&mut vm, "(let ((captured 7)) (funcall (lambda () (+ captured 2))))\r");
    commands.dispatch(&mut vm, CommandEvent::Character(134_217_786)).unwrap();
    assert_eq!(printed(&mut vm, "(car values)"), "9", "EVAL_EXPRESSION_IS_LEXICAL");
    vm.eval_source("(goto-char 1) (set-mark 8)").unwrap();
    input(&mut vm, "z");
    for code in [24, 114, 115] {
        if let Some(outcome) = commands.dispatch(&mut vm, CommandEvent::Character(code)).unwrap() {
            assert!(outcome.signal.is_none(), "REGISTER_COMMAND_EXECUTES: {outcome:?}");
        }
    }
    assert_eq!(printed(&mut vm, "(get-register ?z)"), "\"first λ\"", "REGISTER_READER_ACCEPTS_ONE_KEY_WITHOUT_RETURN");
    vm.eval_source("(goto-char 2) (set-mark 6)").unwrap();
    let mut presentation = presentation::Presentation::default();
    presentation.command(&mut vm, &mut commands, CommandEvent::Character(65)).unwrap();
    assert_eq!(printed(&mut vm, "mark-active"), "nil", "ORDINARY_EDIT_DEACTIVATES_REGION");
}

#[test]
fn universal_prefix_survives_prompts_and_is_consumed_once() {
    let mut vm = setup();
    let mut commands = command::Commands::default();
    commands.dispatch(&mut vm, CommandEvent::Character(21)).unwrap();
    input(&mut vm, "(+ 1 2)\r");
    let result = commands.dispatch(&mut vm, CommandEvent::Character(134_217_786)).unwrap().unwrap();
    assert!(result.signal.is_none(), "PREFIXED_EXPRESSION_EXECUTES: {result:?}");
    assert_eq!(printed(&mut vm, "(list (buffer-string) (car read-expression-history) prefix-arg)"),
               "(\"firs3t λ\\nsecond\\n\" \"(+ 1 2)\" nil)", "PREFIX_SURVIVES_MINIBUFFER_AND_INSERTS_ONCE");
    commands.dispatch(&mut vm, CommandEvent::Character(21)).unwrap();
    commands.dispatch(&mut vm, CommandEvent::Character(7)).unwrap();
    assert_eq!(printed(&mut vm, "prefix-arg"), "nil", "QUIT_CLEARS_PREFIX");
    commands.dispatch(&mut vm, CommandEvent::Character(21)).unwrap();
    commands.dispatch(&mut vm, CommandEvent::Character(24)).unwrap();
    commands.dispatch(&mut vm, CommandEvent::Named("f24".into())).unwrap();
    assert_eq!(printed(&mut vm, "prefix-arg"), "nil", "UNDEFINED_SEQUENCE_CONSUMES_PREFIX");
    vm.eval_source("(set-mark 3) (goto-char (point-max))").unwrap();
    commands.dispatch(&mut vm, CommandEvent::Character(21)).unwrap();
    commands.dispatch(&mut vm, CommandEvent::Character(134_217_788)).unwrap();
    assert_eq!(printed(&mut vm, "(list (point) (mark t))"), "(1 3)", "PREFIXED_BUFFER_MOTION_PRESERVES_MARK");
}

#[test]
fn eval_expression_and_buffer_motion_are_real_editor_commands() {
    let mut vm = setup();
    assert_eq!(printed(&mut vm, "(list (fboundp 'eval-expression) (key-binding [134217786]) (fboundp 'beginning-of-buffer) (key-binding [134217788]))"),
               "(t eval-expression t beginning-of-buffer)", "EDITING_EVAL_AND_BUFFER_MOTION_BOUND");
    input(&mut vm, "(+ 20 22)\r");
    let mut commands = command::Commands::default();
    let mut presentation = presentation::Presentation::default();
    let result = presentation.command(&mut vm, &mut commands, CommandEvent::Character(134_217_786)).unwrap().unwrap();
    assert!(result.signal.is_none(), "EVAL_EXPRESSION_EXECUTES: {result:?}");
    assert_eq!(printed(&mut vm, "(list (car values) (point) (buffer-string))"), "(42 5 \"first λ\\nsecond\\n\")", "EVAL_EXPRESSION_PRESERVES_DOCUMENT");
    let result = presentation.command(&mut vm, &mut commands, CommandEvent::Character(134_217_788)).unwrap().unwrap();
    assert!(result.signal.is_none(), "BEGINNING_OF_BUFFER_EXECUTES: {result:?}");
    assert_eq!(printed(&mut vm, "(point)"), "1", "META_LESS_MOVES_TO_ACCESSIBLE_START");
}
