//! menu.c's popup menus on the GUI's `pgtk` frame
//! (lisp/ui/menus/romacs-menu.el), on the real `--loadup` chain with the
//! GUI's display and its keyboard (`romacs_vm::HostInput`). Expected
//! values: the events that lead to an item, (sub beta) for a submenu's; a
//! pane item's VALUE; a quit for a menu closed, or nil after a mouse event.
//! `popup-menu` runs the chosen command and returns its value.
#[path = "support/output.rs"]
mod output;
use output::printed;
#[path = "support/evaluator.rs"]
mod evaluator;
use evaluator::on_evaluator;
use romacs_vm_gui::{command, fonts, measure, presentation, startup};
use romacs_vm::{CommandEvent, HostEvent, HostFrame, HostInput, Vm};
use std::collections::VecDeque;
#[path = "support/home.rs"]
mod home;

struct Keys(VecDeque<HostEvent>);
impl HostInput for Keys {
    fn input_pending(&mut self) -> bool { false }
    fn redisplay(&mut self, _: HostFrame) -> Result<Vec<romacs_vm::WindowEnd>, String> { Ok(vec![]) }
    fn next_event(&mut self, _: Option<std::time::Duration>) -> Result<HostEvent, String> {
        self.0.pop_front().ok_or_else(|| "menu host script exhausted".into())
    }
}

/// Run EVENT's command as the GUI's outer loop does, the menu reading SCRIPT.
fn command(vm: &mut Vm, event: CommandEvent, script: &str) -> Option<romacs_vm::CommandSignal> {
    let keys = script.chars().map(|c| HostEvent::Key(CommandEvent::Character(c as i64))).collect();
    vm.set_host_input(Some(Box::new(Keys(keys))));
    let (mut commands, mut presentation) = (command::Commands::default(), presentation::Presentation::default());
    presentation.command(vm, &mut commands, event).unwrap().and_then(|o| o.signal)
}

const MENU: &str = "(let ((map (make-sparse-keymap \"Probe\")) (sub (make-sparse-keymap \"Sub\")))
  (define-key sub [beta] '(menu-item \"Beta\" (lambda () (interactive) (setq menu-probe-ran 'beta))))
  (define-key map [sub] (cons \"Sub\" sub))
  (define-key map [alpha] '(menu-item \"Alpha\" (lambda () (interactive) (setq menu-probe-ran 'alpha))))
  (define-key map [hidden] '(menu-item \"Hidden\" ignore :visible nil))
  (define-key map [disabled] '(menu-item \"Disabled\" ignore :enable nil))
  map)";

#[test]
fn popup_menus_answer_as_menu_c_does() {
    let report = on_evaluator(move || {
        let mut vm = Vm::new();
        vm.set_frame_geometry(1280, 800, 20, 10).unwrap();
        vm.set_display_host(Some(Box::new(fonts::Display::new().unwrap())));
        let root = home::private_home(&mut vm, "popup-menu");
        startup::initialize_loadup(&mut vm, None).unwrap();
        // A plain buffer, whose position `popup-menu' takes for F10.
        printed(&mut vm, &format!("(progn (switch-to-buffer (get-buffer-create \"plain\")) (insert \"plain text\")
            (defvar menu-probe-map {MENU}) (defvar menu-probe-result nil) (defvar menu-probe-ran nil)
            t)"));
        // The GUI lays the frame out, so `popup-menu' measures where the
        // menu goes as it would there.
        let engine = std::rc::Rc::new(std::cell::RefCell::new(romacs_layout::LayoutEngine::new().unwrap()));
        vm.set_layout_host(Some(Box::new(measure::Host { engine: engine.clone() })));
        let paint = |vm: &mut Vm| {
            let snapshot = vm.frame_snapshot(1280, 800).unwrap();
            let (_, ends) = engine.borrow_mut().layout_frame(&std::rc::Rc::new(snapshot.clone()), 1, None).unwrap();
            vm.display_apply_layout(&ends).unwrap();
        };
        paint(&mut vm);
        let mut report = vec![printed(&mut vm, "(list (framep (selected-frame)) (key-binding [f10]))")];
        let probe = |vm: &mut Vm, form: &str, script: &str| {
            // The menu reads inside a command, as a mouse or key binding runs it.
            let source = format!("(global-set-key [f5] (lambda () (interactive)
                (setq menu-probe-result (condition-case nil {form} (quit 'quit)))))");
            printed(vm, &source);
            printed(vm, "(setq menu-probe-result 'unset menu-probe-ran nil)");
            let signal = command(vm, CommandEvent::Named("f5".into()), script);
            format!("{signal:?} {}", printed(vm, "(list menu-probe-result menu-probe-ran)"))
        };
        report.push(probe(&mut vm, "(x-popup-menu t menu-probe-map)", "\r"));
        report.push(probe(&mut vm, "(x-popup-menu t menu-probe-map)", "n\r\r"));
        // Up to the submenu's first row, the way back, then Alpha.
        report.push(probe(&mut vm, "(x-popup-menu t menu-probe-map)", "n\rp\rp\r"));
        // The hidden item is not offered and the disabled one is no choice.
        report.push(printed(&mut vm, "(progn (require 'romacs-click-menu)
            (mapcar (lambda (row) (list (romacs-click-menu-row-label row) (romacs-click-menu-row-enabled row)))
                    (cdr (romacs-click-menu--rows menu-probe-map))))"));
        report.push(probe(&mut vm, "(x-popup-menu t '(\"Title\" (\"Pane\" (\"One\" . 1) (\"Two\" . 2))))", "n\r"));
        report.push(probe(&mut vm, "(x-popup-menu t menu-probe-map)", "\x07"));
        report.push(probe(&mut vm, "(x-popup-menu (list 'mouse-3 (posn-at-point)) menu-probe-map)", "\x07"));
        report.push(probe(&mut vm, "(x-popup-menu nil menu-probe-map)", ""));
        report.push(probe(&mut vm, "(popup-menu menu-probe-map (posn-at-point))", "n\r\r"));
        report.push(probe(&mut vm, "(popup-menu menu-probe-map (posn-at-point))", "n\rp\rp\r"));
        report.push(probe(&mut vm, "(x-popup-dialog t '(\"Really?\" (\"Yes\" . yes) nil (\"No\" . no)))", "n"));
        // What the user reads, as the minibuffer has it.
        printed(&mut vm, "(progn (setq menu-probe-asked nil) (add-hook 'minibuffer-setup-hook
            (lambda () (push (buffer-substring-no-properties (point-min) (point-max)) menu-probe-asked))))");
        for (ask, answer) in [
            ("(y-or-n-p \"Overwrite it?\")", "n"),
            ("(map-y-or-n-p \"Save %s? \" #'ignore '(\"one\") '(\"file\" \"files\" \"save\") '((?! ignore \"look at it\")))", "n"),
            ("(read-answer \"Recover it? \" '((\"yes\" ?y \"do\") (\"no\" ?n \"do not\") (\"later\" ?w \"wait\")))", "w"),
            ("(car (read-multiple-choice \"Connect?\" '((?a \"always\") (?s \"session only\"))))", "s"),
            ("(x-popup-dialog t '(\"Unsaved\" (\"Close\" . close) (\"Save All\" . save) (\"Cancel\" . cancel)))", "a"),
        ] {
            printed(&mut vm, "(setq menu-probe-asked nil)");
            let asked = probe(&mut vm, &format!("(let* ((last-nonmenu-event (list 'mouse-1 (posn-at-point))) (last-input-event last-nonmenu-event)) {ask})"), answer);
            report.push(format!("{asked} {}", printed(&mut vm, "menu-probe-asked")));
        }
        // F10 on the frame: the menu bar's menus.
        let signal = command(&mut vm, CommandEvent::Named("f10".into()), "\x07");
        report.push(format!("{:?}", signal.map(|signal| signal.condition)));
        let _ = std::fs::remove_dir_all(&root);
        report
    });
    assert_eq!(report, [
        "(pgtk menu-bar-open)",
        "None ((alpha) nil)",
        "None ((sub beta) nil)",
        "None ((alpha) nil)",
        r#"(("Disabled" nil) ("Alpha" t) ("Sub" t))"#,
        "None (2 nil)",
        "None (quit nil)",
        "None (nil nil)",
        "None (nil nil)",
        "None (beta beta)",
        "None (alpha alpha)",
        "None (no nil)",
        r#"None (nil nil) ("Overwrite it? (y) Yes  (n) No ")"#,
        r#"None (0 nil) ("Save one? (y) Yes  (n) No  (!) Look At It  (s) Save This But No More  (a) Save All Files  (f) No For All ")"#,
        r#"None ("later" nil) ("Recover it? (y) Yes  (n) No  (w) Later  (?) Help ")"#,
        r#"None (115 nil) ("Connect? (a) Always  (s) Session Only ")"#,
        r#"None (cancel nil) ("Unsaved (c) Close  (s) Save All  (a) Cancel ")"#,
        r#"Some("quit")"#,
    ], "{report:#?}");
}
