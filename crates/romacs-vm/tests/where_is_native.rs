//! The reverse keymap lookup (keymap.c `where-is-internal`,
//! `accessible-keymaps`, `keymap--get-keyelt`) against the pinned GNU, how
//! much Lisp a lookup runs, and what its cache saves.
use romacs_vm::Vm;

/// WN-MAP makes a keymap of KEY DEFINITION pairs; WN-TRY gives a signal as
/// data, so both sides print it.
const SETUP: &str = r#"
(defun wn-map (&rest bindings)
  (let ((map (make-sparse-keymap)))
    (while bindings
      (define-key map (car bindings) (car (cdr bindings)))
      (setq bindings (cdr (cdr bindings))))
    map))
(defun wn-try (thunk) (condition-case e (funcall thunk) (error (list 'signal (prin1-to-string e)))))
(defun wn-keys (maps) (mapcar (lambda (entry) (car entry)) maps))
(autoload 'wn-auto "wn-no-such-file" nil nil 'keymap)
(put 'wn-non-key 'non-key-event t)
(defvar wn-global (current-global-map))
"#;

/// What a bare VM lacks of subr.el.
const BARE: &str = "(defun ignore (&rest _) nil)";

fn vm() -> Vm {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.eval_source(BARE).unwrap();
    vm.eval_source(SETUP).unwrap();
    vm
}

/// GNU follows a circular menu wrapper forever; here it signals, with or
/// without AUTOLOAD, however long the cycle, also when a filter closes it
/// and when a lookup meets it in a keymap.
#[test]
fn a_circular_menu_wrapper_signals() {
    let mut vm = vm();
    let circular = "(signal \"(error \\\"Circular menu item\\\")\")";
    for form in [
        "(let ((x (list \"a\"))) (setcdr x x) (keymap--get-keyelt x nil))",
        "(let ((x (list \"a\" \"b\" \"c\" \"d\" \"e\"))) (setcdr (nthcdr 4 x) x) (keymap--get-keyelt x t))",
        "(let ((x (list 'menu-item \"I\" nil))) (setcar (nthcdr 2 x) x) (keymap--get-keyelt x nil))",
        "(let ((x (list 'menu-item \"I\" 'd :filter nil))) (setcar (nthcdr 4 x) (list 'lambda '(_) (list 'quote x))) (keymap--get-keyelt x t))",
        "(let ((x (list \"a\"))) (setcdr x x) (where-is-internal 'wn-t (list (list 'keymap (cons ?a x)))))",
        "(let ((x (list \"a\"))) (setcdr x x) (accessible-keymaps (list 'keymap (cons ?a x))))",
    ] {
        assert_eq!(vm.eval_source(&format!("(wn-try (lambda () {form}))")).unwrap().display().unwrap(), circular, "{form}");
    }
    // A long wrapper that ends is no cycle.
    assert_eq!(vm.eval_source("(let ((x 'end) (i 0)) (while (< i 500) (setq x (cons \"s\" x) i (1+ i))) (keymap--get-keyelt x nil))").unwrap().display().unwrap(), "end");
}

/// The calls a form enters when run COUNT times, less the loop's own.
fn calls(vm: &mut Vm, form: &str, count: usize) -> usize {
    let mut run = |body: &str| {
        let before = vm.calls_entered();
        vm.eval_source(&format!("(let ((n {count})) (while (> n 0) {body} (setq n (1- n))))")).unwrap();
        vm.calls_entered() - before
    };
    let empty = run("nil");
    run(form) - empty
}

/// A command's keys in the active keymaps, the global map among them, are
/// found without entering a Lisp function: each lookup is one call, the
/// primitive itself.  A call here is a Lisp function or a primitive that
/// may call Lisp, as these three may for a menu item's `:filter`; walking
/// the keymaps, shadowing, remapping and the cache are none.  A Lisp
/// function around the lookup makes two.
#[test]
fn a_reverse_lookup_enters_no_lisp() {
    let mut vm = vm();
    vm.eval_source(r#"
        (let ((global (current-global-map)))
          (define-key global [f9] 'wn-command) (define-key global "\C-cw" 'wn-command) (define-key global "\M-_" 'wn-command)
          (define-key global [menu-bar wn] (cons "Menu" (wn-map [item] '(menu-item "Item" wn-command))))
          (define-key global [remap wn-other] 'wn-command) (define-key global [f8] 'wn-other))
        (use-local-map (wn-map "\C-cw" 'wn-shadow))
        (defun wn-wrapped () (where-is-internal 'wn-command))"#).unwrap();
    assert_eq!(vm.eval_source("(list (where-is-internal 'wn-command) (where-is-internal 'wn-command nil t) (length (accessible-keymaps (current-global-map))))").unwrap().display().unwrap(),
        "(([f9] [134217823] [menu-bar wn item] [f8]) [134217823] 7)");
    assert_eq!(calls(&mut vm, "(wn-wrapped)", 100), 200);
    for form in ["(where-is-internal 'wn-command)", "(where-is-internal 'wn-command nil t)", "(where-is-internal 'wn-command nil 'non-ascii)",
        "(where-is-internal 'wn-command nil nil t)", "(where-is-internal 'wn-command wn-global t t t)",
        "(accessible-keymaps wn-global)", "(accessible-keymaps wn-global [menu-bar])",
        "(keymap--get-keyelt '(menu-item \"I\" (\"S\" . wn-command)) nil)"] {
        assert_eq!(calls(&mut vm, form, 100), 100, "{form}");
    }
}

/// After a keymap change, ten definitions' first keys in one keymap come
/// from one walk of it, and later ones from none, until a keymap changes
/// again or other keymaps are searched.  A lookup of all keys walks, and
/// drops the cache as GNU's does.  What the cache holds is shared: the
/// sequence a second lookup gives is the object the first gave.
#[test]
fn ten_lookups_after_a_change_walk_the_keymap_once() {
    let mut vm = vm();
    vm.eval_source(r"
        (defvar wn-m (make-sparse-keymap))
        (defvar wn-commands '(wn-0 wn-1 wn-2 wn-3 wn-4 wn-5 wn-6 wn-7 wn-8 wn-9))
        (let ((commands wn-commands) (key ?a))
          (while commands
            (define-key wn-m (vector ?\C-c key) (car commands))
            (setq commands (cdr commands) key (1+ key))))
        (defun wn-round (&optional first) (mapcar (lambda (command) (where-is-internal command (list wn-m) first)) wn-commands))").unwrap();
    let walks = |vm: &mut Vm, form: &str| {
        let before = vm.where_is_walks();
        vm.eval_source(form).unwrap();
        vm.where_is_walks() - before
    };
    assert_eq!(walks(&mut vm, "(wn-round t)"), 1);
    assert_eq!(walks(&mut vm, "(wn-round t)"), 0);
    assert_eq!(walks(&mut vm, "(wn-round 'yes)"), 0);
    assert_eq!(vm.eval_source("(list (car (wn-round t)) (eq (car (wn-round t)) (car (wn-round t))))").unwrap().display().unwrap(), "([3 97] t)");
    assert_eq!(walks(&mut vm, "(progn (define-key wn-m [f5] 'wn-new) (wn-round t))"), 1);
    // A collection moves what the cache holds, and it still serves.
    assert_eq!(walks(&mut vm, "(progn (garbage-collect) (wn-round t))"), 0);
    assert_eq!(vm.eval_source("(where-is-internal 'wn-new (list wn-m) t)").unwrap().display().unwrap(), "[f5]");
    assert_eq!(walks(&mut vm, "(wn-round nil)"), 10);
    assert_eq!(walks(&mut vm, "(wn-round t)"), 1);
    assert_eq!(walks(&mut vm, "(where-is-internal 'wn-0 (list wn-m wn-m) t)"), 1);
    assert_eq!(walks(&mut vm, "(set-keymap-parent wn-m (make-sparse-keymap))"), 0);
    assert_eq!(walks(&mut vm, "(where-is-internal 'wn-0 (list wn-m wn-m) t)"), 1);
}
