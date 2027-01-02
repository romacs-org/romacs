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

/// The walks FORM takes.
fn walks(vm: &mut Vm, form: &str) -> usize {
    let before = vm.where_is_walks();
    vm.eval_source(form).unwrap();
    vm.where_is_walks() - before
}
fn shown(vm: &mut Vm, form: &str) -> String {
    vm.eval_source(form).unwrap().display().unwrap()
}

/// After a keymap change, ten definitions' keys in one keymap come from
/// one walk of it, and later ones from none, until a keymap searched
/// changes again: the first key or all of them, in whatever list of
/// keymaps.  Each lookup gives a copy of its own of what the index holds.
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
    assert_eq!(walks(&mut vm, "(wn-round t)"), 1);
    assert_eq!(walks(&mut vm, "(wn-round t)"), 0);
    assert_eq!(walks(&mut vm, "(wn-round 'yes)"), 0);
    assert_eq!(shown(&mut vm, "(let ((one (car (wn-round t))) (two (car (wn-round t)))) (list (equal one two) (aset one 1 ?z) one two (car (wn-round t))))"), "(t 122 [3 122] [3 97] [3 97])");
    assert_eq!(walks(&mut vm, "(progn (define-key wn-m [f5] 'wn-new) (wn-round t))"), 1);
    // A collection moves what the cache holds, and it still serves.
    assert_eq!(walks(&mut vm, "(progn (garbage-collect) (wn-round t))"), 0);
    assert_eq!(vm.eval_source("(where-is-internal 'wn-new (list wn-m) t)").unwrap().display().unwrap(), "[f5]");
    assert_eq!(walks(&mut vm, "(wn-round nil)"), 0);
    assert_eq!(walks(&mut vm, "(wn-round t)"), 0);
    assert_eq!(walks(&mut vm, "(where-is-internal 'wn-0 (list wn-m wn-m) t)"), 0);
    assert_eq!(walks(&mut vm, "(set-keymap-parent wn-m (make-sparse-keymap))"), 0);
    assert_eq!(walks(&mut vm, "(where-is-internal 'wn-0 (list wn-m wn-m) t)"), 1);
}

/// A keymap changed by `setcar`, `setcdr`, `nconc` or `aset`, and a command
/// that becomes a prefix or stops being one, are seen by the next lookup of
/// a first key and of all, though no `define-key` tells of them.
#[test]
fn a_raw_change_is_seen_by_the_next_lookup() {
    let mut vm = vm();
    vm.eval_source(r#"
        (defvar wr-m (list 'keymap (cons ?a 'wr-x)))
        (defvar wr-inner (list 'keymap (cons 'i 'wr-x)))
        (defvar wr-sub (list 'keymap (cons ?k (list 'menu-item "S" 'wr-x))))
        (defvar wr-vector (vector 'wr-x 'wr-x 'wr-x))
        (defvar wr-parent (list 'keymap (cons ?p 'wr-x)))
        (defvar wr-dense (make-keymap))
        (define-key wr-dense "w" 'wr-command)
        (define-key wr-dense "v" 'wr-alias)
        (defvar wr-table (make-char-table 'keymap))
        (defvar wr-default (make-keymap))
        (defvar wr-top (append (list 'keymap (cons 'menu-bar (cons "M" wr-inner)) (cons 24 wr-sub) wr-vector) wr-parent))
        (defun wr-both (definition map) (list (where-is-internal definition (list map) t) (where-is-internal definition (list map))))"#).unwrap();
    for (definition, map, change, expected) in [
        ("wr-1", "wr-m", "(nconc wr-m (list (cons ?b 'wr-1)))", "([98] ([98]))"),
        ("wr-1", "wr-m", "(setcar (nth 2 wr-m) ?c)", "([99] ([99]))"),
        ("wr-1", "wr-m", "(setcdr (nth 1 wr-m) 'wr-1)", "([97] ([97] [99]))"),
        ("wr-1", "wr-m", "(setcdr wr-m nil)", "(nil nil)"),
        ("wr-2", "wr-top", "(setcdr (nth 1 wr-inner) 'wr-2)", "(nil ([menu-bar i]))"),
        ("wr-3", "wr-top", "(setcar (nthcdr 3 (nth 1 wr-sub)) 'wr-3)", "([24 107] ([24 107]))"),
        ("wr-4", "wr-top", "(setcdr (nth 1 wr-parent) 'wr-4)", "([112] ([112]))"),
        ("wr-5", "wr-top", "(aset wr-vector 2 'wr-5)", "([2] ([2]))"),
        ("wr-6", "wr-dense", "(aset (nth 1 wr-dense) ?q 'wr-6)", "([113] ([113]))"),
        ("wr-7", "wr-dense", "(fset 'wr-command (list 'keymap (cons ?n 'wr-7)))", "([119 110] ([119 110]))"),
        ("wr-7", "wr-dense", "(fset 'wr-alias 'wr-command)", "([118 110] ([118 110] [119 110]))"),
        ("wr-7", "wr-dense", "(fmakunbound 'wr-command)", "(nil nil)"),
        ("wr-9", "wr-dense", "(progn (set-char-table-parent (nth 1 wr-dense) wr-table) (aset wr-table ?r 'wr-9))", "([114] ([114]))"),
        ("wr-10", "wr-dense", "(aset wr-table ?s 'wr-10)", "([115] ([115]))"),
        ("wr-11", "wr-default", "(set-char-table-range (nth 1 wr-default) nil 'wr-11)", "([(0 . 4194303)] ([(0 . 4194303)]))"),
        // A function that was no keymap becomes one in place.
        ("wr-8", "wr-dense", "(progn (fset 'wr-command (list 'lambda (cons ?n 'wr-8))) (wr-both 'wr-8 wr-dense) (setcar (symbol-function 'wr-command) 'keymap))", "([118 110] ([118 110] [119 110]))"),
    ] {
        let both = format!("(wr-both '{definition} {map})");
        let before = shown(&mut vm, &both);
        // A first key last: a lookup of all keys must not be what hides a stale one.
        vm.eval_source(&format!("(where-is-internal '{definition} (list {map}) t)")).unwrap();
        vm.eval_source(change).unwrap();
        assert_eq!(shown(&mut vm, &both), expected, "{change}");
        assert_ne!(before, expected, "{change} changes the answer");
    }
}

/// A function cell written elsewhere costs no walk, nor does a bound
/// command's that stays a command; one that names a keymap, an alias or an
/// autoload does. `meta-prefix-char` is read anew, and what Lisp does to one
/// answer of all keys is in no other.
#[test]
fn an_index_stands_while_what_it_read_does() {
    let mut vm = vm();
    vm.eval_source(r#"(defvar wi-m (wn-map "a" 'wi-x "\M-b" 'wi-y)) (defun wi-all (d) (where-is-internal d (list wi-m)))"#).unwrap();
    assert_eq!(walks(&mut vm, "(wi-all 'wi-x)"), 1);
    assert_eq!(walks(&mut vm, "(progn (defun wi-other () 1) (fset 'wi-another 'ignore) (wi-all 'wi-x))"), 0);
    assert_eq!(walks(&mut vm, "(progn (defun wi-x () 1) (wi-all 'wi-x) (fset 'wi-x (lambda () 2)) (wi-all 'wi-x) (fmakunbound 'wi-x) (wi-all 'wi-x))"), 0);
    vm.eval_source("(defvar wi-n-map (list 'keymap (cons ?n 'wi-z))) (fset 'wi-prefix wi-n-map) (wi-all 'wi-z)").unwrap();
    for (function, found) in [("wi-n-map", "([97 110])"), ("(lambda () 3)", "nil"), ("'wi-prefix", "([97 110])"), ("'(autoload \"wi-no-such-file\" nil nil keymap)", "nil")] {
        vm.eval_source(&format!("(fset 'wi-x {function})")).unwrap();
        assert_eq!(walks(&mut vm, "(wi-all 'wi-z)"), 1, "{function}");
        assert_eq!(shown(&mut vm, "(wi-all 'wi-z)"), found, "{function}");
    }
    assert_eq!(shown(&mut vm, "(list (wi-all 'wi-y) (let ((meta-prefix-char ?a)) (wi-all 'wi-y)) (wi-all 'wi-y))"), "(([134217826]) ([27 98]) ([134217826]))");
    assert_eq!(shown(&mut vm, "(progn (aset (car (wi-all 'wi-x)) 0 ?z) (wi-all 'wi-x))"), "([97])");
    // What no watch covers, a Unicode property table's strings, is walked each time.
    vm.eval_source("(put 'char-code-property-table 'char-table-extra-slots 5) (defvar wi-table (make-char-table 'char-code-property-table)) (aset wi-table ?u 'wi-u)").unwrap();
    assert_eq!(shown(&mut vm, "(where-is-internal 'wi-u (list (list 'keymap wi-table)))"), "([117])");
    vm.eval_source("(defvar wi-n (list 'keymap wi-table))").unwrap();
    for _ in 0..2 { assert_eq!(walks(&mut vm, "(where-is-internal 'wi-u (list wi-n) t)"), 1); }
}

/// A first key's cons definition is the binding itself, as the cache told
/// bindings apart; all keys take an equal one.
#[test]
fn a_cons_definition_is_matched_as_each_lookup_does() {
    let mut vm = vm();
    vm.eval_source("(defvar wc-d (list 'lambda nil 1)) (defvar wc-m (wn-map \"a\" wc-d \"b\" (list 'lambda nil 1)))").unwrap();
    assert_eq!(shown(&mut vm, "(let ((same (list 'lambda nil 1)) (maps (list wc-m)))
        (list (where-is-internal wc-d maps) (where-is-internal same maps) (where-is-internal same maps 'non-ascii) (where-is-internal wc-d maps t) (where-is-internal same maps t)))"),
        "(([98] [97]) ([98] [97]) [98] [97] nil)");
}

/// A symbol with position is its bare symbol while `symbols-with-pos-enabled`
/// is set and another object while it is not, whichever held when the keymap
/// was last searched.
#[test]
fn a_symbol_with_position_is_found_as_the_flag_says() {
    let mut vm = vm();
    vm.eval_source("
        (defvar wp-p (position-symbol 'wp-c 2))
        (defvar wp-one (list 'keymap (cons ?a (position-symbol 'wp-c 1))))
        (defvar wp-both (list 'keymap (cons ?a 'wp-c) (cons ?b (position-symbol 'wp-c 1))))
        (defun wp-ask (on map definition)
          (let ((symbols-with-pos-enabled on)) (list (where-is-internal definition (list map) t) (where-is-internal definition (list map)))))").unwrap();
    for _ in 0..2 {
        for (on, map, definition, found) in [
            ("nil", "wp-one", "'wp-c", "(nil nil)"), ("nil", "wp-one", "wp-p", "(nil nil)"),
            ("nil", "wp-both", "'wp-c", "([97] ([97]))"), ("nil", "wp-both", "wp-p", "(nil nil)"),
            ("t", "wp-one", "'wp-c", "([97] ([97]))"), ("t", "wp-one", "wp-p", "([97] ([97]))"),
            ("t", "wp-both", "'wp-c", "([97] ([97] [98]))"), ("t", "wp-both", "wp-p", "([97] ([97] [98]))"),
        ] {
            assert_eq!(shown(&mut vm, &format!("(wp-ask {on} {map} {definition})")), found, "{definition} in {map}, flag {on}");
        }
    }
}

/// A command with position is remapped, and its advertised binding chosen, as
/// the bare one is, though the keymaps too hold symbols with position.
#[test]
fn a_command_with_position_is_remapped_and_advertised_as_its_symbol() {
    let mut vm = vm();
    vm.eval_source("
        (defun wq-at (symbol) (position-symbol symbol 7))
        (defun wq-map (new old)
          (list 'keymap (cons ?a 'wq-old) (cons ?n new) (cons ?x 'wq-ad) (cons ?y old) (list 'remap 'keymap (cons 'wq-old new))))
        (put 'wq-ad ':advertised-binding [?y])
        (defvar wq-bare (wq-map 'wq-new 'wq-ad))
        (defvar wq-placed (wq-map (wq-at 'wq-new) (wq-at 'wq-ad)))
        (defun wq-ask (on map definition)
          (let ((symbols-with-pos-enabled on) (maps (list map)))
            (list (where-is-internal definition maps t) (where-is-internal definition maps) (where-is-internal definition maps nil nil t))))").unwrap();
    let (remapped, advertised, neither) = ("([110] ([110] [97]) ([97]))", "([121] ([120] [121]) ([120] [121]))", "(nil nil nil)");
    for map in ["wq-bare", "wq-placed", "wq-bare", "wq-placed"] {
        for (on, definition, found) in [
            ("t", "'wq-old", remapped), ("t", "(wq-at 'wq-old)", remapped), ("t", "'wq-ad", advertised), ("t", "(wq-at 'wq-ad)", advertised),
            ("nil", "(wq-at 'wq-old)", neither), ("nil", "(wq-at 'wq-ad)", neither),
        ] {
            assert_eq!(shown(&mut vm, &format!("(wq-ask {on} {map} {definition})")), found, "{definition} in {map}, flag {on}");
        }
    }
    assert_eq!(shown(&mut vm, "(list (wq-ask nil wq-bare 'wq-old) (wq-ask nil wq-bare 'wq-ad))"), format!("({remapped} {advertised})"));
}

/// A symbol with position names no keymap, whatever the flag says and wherever
/// it is in an alias's chain: no lookup goes through it, so no lookup of a
/// definition finds keys there, the first time or the next.
#[test]
fn a_prefix_named_with_position_is_none_as_lookup_key_has_it() {
    let mut vm = vm();
    vm.eval_source("
        (fset 'wl-prefix (list 'keymap (cons ?n 'wl-c)))
        (fset 'wl-alias (position-symbol 'wl-prefix 3))
        (defun wl-ask (on binding)
          (let ((symbols-with-pos-enabled on) (m (list 'keymap (cons ?x binding))))
            (list (lookup-key m [?x ?n]) (where-is-internal 'wl-c (list m) t) (where-is-internal 'wl-c (list m) t)
                  (where-is-internal 'wl-c (list m)) (where-is-internal 'wl-c (list m)) (length (accessible-keymaps m)))))").unwrap();
    for on in ["nil", "t"] {
        assert_eq!(shown(&mut vm, &format!("(wl-ask {on} 'wl-prefix)")), "(wl-c [120 110] [120 110] ([120 110]) ([120 110]) 2)", "flag {on}");
        for binding in ["(position-symbol 'wl-prefix 9)", "'wl-alias", "(position-symbol 'wl-alias 9)"] {
            assert_eq!(shown(&mut vm, &format!("(wl-ask {on} {binding})")), "(1 nil nil nil nil 1)", "{binding}, flag {on}");
        }
    }
}

/// A symbol uninterned marks a menu item no more: what was the item's
/// command is found no longer, and the item itself is.
#[test]
fn an_uninterned_marker_is_seen_by_the_next_lookup() {
    let mut vm = vm();
    vm.eval_source(r#"
        (defvar wu-item (list 'menu-item "M" 'wu-c))
        (defvar wu-m (list 'keymap (cons ?a wu-item) (cons ?b 'wu-c)))
        (defun wu-ask () (list (where-is-internal wu-item (list wu-m) t) (where-is-internal 'wu-c (list wu-m) t) (where-is-internal 'wu-c (list wu-m))))"#).unwrap();
    for _ in 0..2 { assert_eq!(shown(&mut vm, "(wu-ask)"), "(nil [97] ([97] [98]))"); }
    vm.eval_source("(unintern 'menu-item obarray)").unwrap();
    for _ in 0..2 { assert_eq!(shown(&mut vm, "(wu-ask)"), "([97] [98] ([98]))"); }
    // Interned again, it is another symbol than the item's.
    assert_eq!(walks(&mut vm, "(progn (intern \"menu-item\") (where-is-internal 'wu-c (list wu-m)))"), 1);
    assert_eq!(shown(&mut vm, "(wu-ask)"), "([97] [98] ([98]))");
}

/// A menu filter that looks keys up while a lookup waits for it neither finds
/// a first key that was written to nor brings one back, though it writes to
/// one itself and a collection runs.
#[test]
fn a_first_key_written_to_is_not_found_from_within_a_filter() {
    let mut vm = vm();
    vm.eval_source("
        (defvar wh-in nil)
        (defvar wh-run nil)
        (defun wh-filter (definition) (setq wh-in (funcall wh-run)) (garbage-collect) definition)
        (defvar wh-m (list 'keymap (cons ?a 'wh-a) (list ?b 'menu-item \"B\" 'wh-b :filter 'wh-filter)))
        (defun wh-key (definition) (where-is-internal definition (list wh-m) t))
        (defun wh-ask (run) (setq wh-run run) (aset (wh-key 'wh-a) 0 ?z) (let ((outer (wh-key 'wh-b))) (list outer wh-in (wh-key 'wh-a))))").unwrap();
    for (run, inner) in [
        ("(lambda () (where-is-internal 'wh-a (list wh-m)))", "([97])"), ("(lambda () (wh-key 'wh-a))", "[97]"),
        ("(lambda () (aset (wh-key 'wh-a) 0 ?y) (wh-key 'wh-a))", "[97]"), ("(lambda () (where-is-internal 'wh-a (list (list 'keymap) wh-m) t))", "[97]"),
        ("(lambda () (condition-case nil (where-is-internal 'wh-a (list wh-m 42)) (error 'failed)))", "failed"),
    ] {
        assert_eq!(shown(&mut vm, &format!("(wh-ask {run})")), format!("([98] {inner} [97])"), "{run}");
    }
}

/// A lookup that signals, or that a menu filter's `throw` leaves, whatever it
/// was of and wherever it stopped, passes on no first key that was written to.
#[test]
fn a_first_key_written_to_is_not_found_after_a_lookup_that_fails() {
    let mut vm = vm();
    vm.eval_source("
        (defvar wx-circle (list 'keymap (cons ?p (list 'keymap (cons ?z 'wx-z)))))
        (let ((inner (cdr (nth 1 wx-circle)))) (setcdr (cdr inner) inner))
        (defvar wx-filter (list 'keymap (list 'remap 'keymap (list 'wx-c 'menu-item \"\" 'wx-d :filter (lambda (_) (throw 'wx-out 'failed))))))
        (defun wx-after (fails)
          (let ((m (list 'keymap (cons ?a 'wx-c))))
            (aset (where-is-internal 'wx-c (list m) t) 0 ?b)
            (list (catch 'wx-out (condition-case nil (progn (funcall fails m) 'ended) (error 'failed))) (where-is-internal 'wx-c (list m) t))))").unwrap();
    for arguments in ["", " t", " nil t", " t t", " 'non-ascii"] {
        for other in ["42", "'wn-auto", "wx-circle", "wx-filter"] {
            let fails = format!("(lambda (m) (where-is-internal 'wx-c (list {other} m){arguments}))");
            assert_eq!(shown(&mut vm, &format!("(wx-after {fails})")), "(failed [97])", "{fails}");
            let fails = format!("(lambda (m) (where-is-internal 'wx-c (list m {other}){arguments}))");
            assert_eq!(shown(&mut vm, &format!("(car (cdr (wx-after {fails})))")), "[97]", "{fails}");
        }
    }
}

/// Every answer has its own character ranges, of a first key and of all.
#[test]
fn a_range_written_to_is_in_no_other_answer() {
    let mut vm = vm();
    vm.eval_source("(defvar wk-m (make-keymap)) (set-char-table-range (nth 1 wk-m) '(97 . 99) 'wk-c)
        (defun wk-find (&optional first) (where-is-internal 'wk-c (list wk-m) first))
        (defun wk-spoil (sequence) (setcar (aref sequence 0) ?z) (setcdr (aref sequence 0) 1))").unwrap();
    assert_eq!(shown(&mut vm, "(let ((one (wk-find)) (two (wk-find)) (first (wk-find t))) (wk-spoil (car one)) (list two first (wk-find) (wk-find t)))"),
        "(([(97 . 99)]) [(97 . 99)] ([(97 . 99)]) [(97 . 99)])");
    assert_eq!(shown(&mut vm, "(let ((all (wk-find))) (wk-spoil (wk-find t)) (list all (wk-find) (wk-find t)))"),
        "(([(97 . 99)]) ([(97 . 99)]) [(97 . 99)])");
}

/// A menu's keys are no first key even where `meta-prefix-char` folds the
/// menu's event away.
#[test]
fn a_menu_folded_into_a_meta_character_is_no_first_key() {
    let mut vm = vm();
    vm.eval_source("(defvar wm-m (list 'keymap (list 'menu-bar 'keymap (cons ?a 'wm-c))))
        (defun wm-ask () (list (where-is-internal 'wm-c (list wm-m) t) (where-is-internal 'wm-c (list wm-m))))").unwrap();
    for _ in 0..2 {
        assert_eq!(shown(&mut vm, "(list (wm-ask) (let ((meta-prefix-char 'menu-bar)) (wm-ask)))"), "((nil ([menu-bar 97])) (nil ([134217825])))");
    }
}

/// A keymap whose list leads back into itself signals, as `lookup-key` does,
/// where the walk went round forever: by its tail, by embedding itself, by a
/// parent's name. One bound in itself is an ordinary prefix.
#[test]
fn a_circular_keymap_signals() {
    let mut vm = vm();
    vm.eval_source("(defvar wo-tail (list 'keymap (cons ?a 'wo-c))) (setcdr (cdr wo-tail) (cdr wo-tail))
        (defvar wo-inside (list 'keymap (cons ?a 'wo-c))) (setcdr (cdr wo-inside) (list wo-inside))
        (defvar wo-named (cons 'keymap 'wo-name)) (fset 'wo-name wo-named)
        (defvar wo-again (list 'keymap (cons ?a 'wo-c))) (nconc wo-again (list (cons ?r wo-again)))
        (defvar wo-shared (list 'keymap wo-again wo-again))").unwrap();
    for map in ["wo-tail", "wo-inside", "wo-named"] {
        for form in ["(accessible-keymaps top)", "(where-is-internal 'wo-c (list top))", "(where-is-internal 'wo-c (list top) t)", "(where-is-internal 'wo-c (list top) nil t)"] {
            let form = format!("(let ((top (list 'keymap (cons ?p {map})))) (wn-try (lambda () {form})))");
            assert_eq!(shown(&mut vm, &form), "(signal \"(error \\\"circular keymap\\\")\")", "{form}");
        }
    }
    assert_eq!(shown(&mut vm, "(list (where-is-internal 'wo-c (list wo-again)) (where-is-internal 'wo-c (list wo-shared) t))"), "(([97]) [97])");
}

/// A circular list is found out by its own length, not by that of the heap:
/// each step through this one reads 256 menu items, and a step for every cons
/// there is takes seconds and a gigabyte.
#[test]
fn a_circular_keymap_is_found_out_within_its_length() {
    let mut vm = vm();
    vm.eval_source("
        (defvar wz-heap (make-list 200000 nil))
        (defun wz-map (tail)
          (let* ((items (list (make-vector 256 (list 'menu-item \"Item\" 'wz-c)) 'wz-other)) (p (cons 'keymap items)))
            (setcdr (cdr items) (if tail (funcall tail items)))
            (list 'keymap (cons ?p p))))
        (defun wz-ask (map) (list (wn-try (lambda () (where-is-internal 'wz-c (list map) t))) (wn-try (lambda () (length (where-is-internal 'wz-c (list map)))))))").unwrap();
    assert_eq!(shown(&mut vm, "(wz-ask (wz-map nil))"), "([112 0] 256)");
    let circular = "(signal \"(error \\\"circular keymap\\\")\")";
    for tail in ["(lambda (items) items)", "(lambda (items) (setcdr items items))"] {
        let start = romacs_vm::host::thread_cpu_time();
        assert_eq!(shown(&mut vm, &format!("(wz-ask (wz-map {tail}))")), format!("({circular} {circular})"), "{tail}");
        let took = romacs_vm::host::thread_cpu_time().saturating_sub(start);
        assert!(took.as_millis() < 250, "{took:?} of CPU to find the circle of {tail}");
    }
}

/// Once the symbol `keymap` names a keymap, every keymap embeds that one by
/// its head, and that one itself.
#[test]
fn a_keymap_the_symbol_keymap_names_is_circular() {
    let mut vm = vm();
    vm.eval_source("(defvar wh-m (make-sparse-keymap)) (defvar wh-other (list 'keymap (cons ?a 'wh-c)))
        (defun wh-ask (map) (list (wn-try (lambda () (accessible-keymaps map) 'ends)) (wn-try (lambda () (where-is-internal 'wh-c (list map)))) (wn-try (lambda () (where-is-internal 'wh-c (list map) t)))))").unwrap();
    assert_eq!(shown(&mut vm, "(list (wh-ask wh-m) (wh-ask wh-other))"), "((ends nil nil) (ends ([97]) [97]))");
    vm.eval_source("(fset 'keymap wh-m)").unwrap();
    let circular = "(signal \"(error \\\"circular keymap\\\")\")";
    for map in ["wh-m", "wh-other"] {
        assert_eq!(shown(&mut vm, &format!("(wh-ask {map})")), format!("({circular} {circular} {circular})"), "{map}");
    }
    vm.eval_source("(fmakunbound 'keymap)").unwrap();
    assert_eq!(shown(&mut vm, "(wh-ask wh-other)"), "(ends ([97]) [97])");
}

/// A `:filter` that changes the keymap while the lookup waits for it, and an
/// autoload that becomes a keymap's in place, are seen by the next lookup.
#[test]
fn a_change_from_within_or_to_an_autoload_is_seen() {
    let mut vm = vm();
    vm.eval_source(r#"(defvar wf-m (list 'keymap (cons ?b 'wf-c) (list ?a 'menu-item "x" 'wf-c :filter (lambda (d) (setcar (nth 1 wf-m) ?d) d))))
        (fset 'wf-auto (list 'autoload "wf-no-such-file" nil nil nil))
        (defvar wf-n (list 'keymap 'wf-auto (cons ?a 'wf-c)))
        (defun wf-ask () (wn-try (lambda () (where-is-internal 'wf-c (list wf-n) t))))"#).unwrap();
    assert_eq!(shown(&mut vm, "(list (where-is-internal 'wf-c (list wf-m)) (where-is-internal 'wf-c (list wf-m)))"), "(([98] [97]) ([100] [97]))");
    assert_eq!(shown(&mut vm, "(list (wf-ask) (progn (setcar (nthcdr 4 (symbol-function 'wf-auto)) 'keymap) (wf-ask)))"),
        "([97] (signal \"(wrong-type-argument keymapp wf-auto)\"))");
}

/// The cells watched are still watched after a collection moves them, after
/// one frees others for reuse, and after `lookup-key`'s own index lets go of
/// the same cells.
#[test]
fn an_index_sees_a_change_after_a_collection_and_a_reset() {
    let mut vm = vm();
    vm.set_gc_stress(0);
    vm.eval_source(r#"
        (defun wg-long (command)
          (let ((map (list 'keymap)) (i 0))
            (while (< i 80) (setcdr map (cons (cons (intern (format "wg-%d" i)) command) (cdr map))) (setq i (1+ i)))
            map))
        (defvar wg-junk (make-list 5000 1))
        (defvar wg-m (wg-long 'wg-x))
        (defvar wg-other (wg-long 'wg-x))
        (defun wg-find (definition) (where-is-internal definition (list wg-m) t))
        (wg-find 'wg-x)
        (setq wg-junk nil)"#).unwrap();
    let change = |vm: &mut Vm, what: &str, to: &str| {
        assert_eq!(walks(vm, "(wg-find 'wg-x)"), 0, "still current after {what}");
        vm.eval_source(&format!("(setcdr (nth 40 wg-m) '{to})")).unwrap();
        assert_eq!(shown(vm, &format!("(wg-find '{to})")), "[wg-40]", "after {what}");
    };
    vm.collect_compacting();
    change(&mut vm, "a compaction", "wg-1");
    vm.eval_source("(garbage-collect)").unwrap();
    vm.eval_source("(setq wg-junk (make-list 5000 1))").unwrap();
    change(&mut vm, "reuse of freed cells", "wg-2");
    vm.eval_source("(progn (lookup-key wg-m [wg-none]) (lookup-key wg-other [wg-none]) (setcdr (nth 9 wg-other) 'wg-y) (lookup-key wg-other [wg-none]))").unwrap();
    change(&mut vm, "a reset of the lookup index", "wg-3");
}

/// An index outlives the first keys of the one before it: what Lisp stores in
/// the vectors that take their place in memory is no change to a keymap.
#[test]
fn an_index_stands_while_the_first_keys_before_it_die() {
    let mut vm = vm();
    vm.set_gc_stress(0);
    vm.eval_source(r#"
        (defvar wv-m (make-sparse-keymap))
        (defvar wv-commands nil)
        (let ((i 0))
          (while (< i 100)
            (setq wv-commands (cons (intern (format "wv-%d" i)) wv-commands))
            (define-key wv-m (vector 24 (+ i 200)) (car wv-commands))
            (setq i (1+ i))))
        (defun wv-round () (mapc (lambda (command) (where-is-internal command (list wv-m) t)) wv-commands) nil)
        (defun wv-store (count)
          (while (> count 0) (aset (make-vector 1 nil) 0 count) (where-is-internal 'wv-0 (list wv-m) t) (setq count (1- count))))
        (wv-round)
        (define-key wv-m [f5] 'wv-new)
        (wv-round)"#).unwrap();
    vm.eval_source("(garbage-collect)").unwrap();
    assert_eq!(walks(&mut vm, "(wv-store 2000)"), 0);
}

/// An index goes with its keymap, though its bindings lead back to it.
#[test]
fn an_abandoned_keymap_is_reclaimed_with_its_index() {
    let mut vm = vm();
    vm.eval_source(r#"
        (defvar wa-seen (make-hash-table :test 'eq :weakness 'key))
        (defun wa-abandon (i)
          (let ((map (make-sparse-keymap)) (prefix (make-sparse-keymap)))
            (define-key map "p" prefix) (define-key prefix "m" map) (define-key prefix "x" 'wa-x)
            (puthash map t wa-seen)
            (where-is-internal 'wa-x (list map) t) (where-is-internal 'wa-x (list prefix map))))
        (defvar wa-kept (wn-map "k" 'wa-x))
        (where-is-internal 'wa-x (list wa-kept))
        (let ((i 0)) (while (< i 50) (wa-abandon i) (setq i (1+ i))))"#).unwrap();
    vm.eval_source("(garbage-collect)").unwrap();
    // The last round's may still be in a register.
    let left = shown(&mut vm, "(hash-table-count wa-seen)").parse::<usize>().unwrap();
    assert!(left <= 1, "{left} abandoned keymaps are still held");
    assert_eq!(walks(&mut vm, "(where-is-internal 'wa-x (list wa-kept))"), 0);
}

/// Nor does the last lookup of a first key hold its keymaps, with no lookup
/// after it: not for one among them that lives on, nor by a definition that
/// leads back to them.
#[test]
fn keymaps_abandoned_after_a_first_key_lookup_are_reclaimed() {
    let mut vm = vm();
    vm.eval_source(r#"
        (defvar wy-seen (make-hash-table :test 'eq :weakness 'key))
        (defvar wy-kept (wn-map "k" 'wy-x))
        (defun wy-maps (count)
          (let (maps)
            (while (> count 0)
              (let ((map (make-sparse-keymap)) (prefix (make-sparse-keymap)))
                (define-key map "p" prefix) (define-key prefix "m" map) (define-key prefix "x" 'wy-x)
                (puthash map t wy-seen)
                (setq maps (cons map maps) count (1- count))))
            maps))
        (defun wy-find (maps) (if (where-is-internal 'wy-x maps t) 'found))
        (defun wy-find-prefix (maps) (if (where-is-internal (lookup-key (car maps) "p") maps t) 'found))
        (defun wy-scrub (&rest _) (let ((a 1) (b 2) (c 3) (d 4) (e 5) (f 6) (g 7) (h 8)) (list a b c d e f g h)))"#).unwrap();
    for find in ["(wy-find (wy-maps 50))", "(wy-find (cons wy-kept (wy-maps 50)))", "(wy-find (append (wy-maps 50) (list wy-kept)))", "(wy-find-prefix (wy-maps 1))"] {
        assert_eq!(shown(&mut vm, find), "found", "{find}");
        assert_eq!(shown(&mut vm, "(progn (wy-scrub 1 2 3 4 5 6 7 8) (garbage-collect) (hash-table-count wy-seen))"), "0", "{find}");
    }
}

/// A menu filter that writes to the very first key its lookup is about to give
/// changes neither that answer nor a later one, though it looks the key up
/// itself or a collection runs.
#[test]
fn a_first_key_written_to_while_it_is_looked_up_is_not_given() {
    let mut vm = vm();
    vm.eval_source("
        (defvar wi-run 'ignore)
        (defvar wi-m (list 'keymap (list ?a 'menu-item \"A\" 'wi-c :filter (lambda (definition) (funcall wi-run) definition))))
        (defun wi-find () (where-is-internal 'wi-c (list wi-m) t))
        (defun wi-ask (write)
          (let ((first (wi-find)))
            (setq wi-run (lambda () (setq wi-run 'ignore) (funcall write first)))
            (list (wi-find) (wi-find))))").unwrap();
    for write in ["(aset first 0 ?z)", "(progn (aset first 0 ?z) (wi-find))", "(progn (aset first 0 ?z) (garbage-collect))", "(aset (wi-find) 0 ?z)"] {
        assert_eq!(shown(&mut vm, &format!("(wi-ask (lambda (first) {write}))")), "([97] [97])", "{write}");
    }
}

/// What counts the keymaps in `wu-seen` that a collection leaves, stale
/// registers overwritten first.
const LEFT: &str = "(progn (wu-scrub 1 2 3 4 5 6 7 8) (garbage-collect) (hash-table-count wu-seen))";
const SEEN: &str = r#"
    (defvar wu-seen (make-hash-table :test 'eq :weakness 'key))
    (defvar wu-root (list 'keymap (cons ?a 'wu-x)))
    (defun wu-made () (let ((map (wn-map "x" 'wu-x))) (puthash map t wu-seen) map))
    (defun wu-scrub (&rest _) (let ((a 1) (b 2) (c 3) (d 4) (e 5) (f 6) (g 7) (h 8)) (list a b c d e f g h)))"#;

/// A keymap that lives on holds no keymap Lisp took out of it, with no lookup
/// after: bound in it, named by an uninterned symbol, or led to by an event,
/// for which no index is kept, or by a range's cons once it is out of it.
#[test]
fn a_live_keymap_holds_no_keymap_taken_out_of_it() {
    let mut vm = vm();
    vm.eval_source(SEEN).unwrap();
    vm.eval_source("
        (defun wu-fill (element)
          (let ((i 0))
            (clrhash wu-seen)
            (while (< i 50)
              (setcdr wu-root (cons (funcall element (+ i 200) (wu-made)) (cdr wu-root)))
              (setq i (1+ i)))
            (hash-table-count wu-seen)))
        (defun wu-name (prefix) (let ((name (make-symbol \"wu\"))) (fset name prefix) name))
        (defun wu-keys (definition)
          (list (where-is-internal definition (list wu-root) t) (length (where-is-internal definition (list wu-root)))))").unwrap();
    // The events are asked for a command no key runs: `lookup-key' signals at
    // one it cannot take.
    let held = [
        ("(cons n prefix)", "'wu-x", "([249 120] 50)"), ("(cons n (wu-name prefix))", "'wu-x", "([249 120] 50)"),
        ("(cons (list prefix) 'wu-x)", "'wu-none", "(nil 0)"), ("(cons (wu-name prefix) 'wu-x)", "'wu-none", "(nil 0)"),
        ("(cons (propertize \"item\" 'keymap prefix) 'wu-x)", "'wu-none", "(nil 0)"),
    ].map(|(element, definition, keys)| {
        vm.eval_source("(setcdr wu-root nil)").unwrap();
        assert_eq!(shown(&mut vm, &format!("(wu-fill (lambda (n prefix) {element}))")), "50", "{element}");
        let ask = format!("(wu-keys {definition})");
        assert_eq!(shown(&mut vm, &ask), keys, "{element}");
        let again = walks(&mut vm, &ask);
        vm.eval_source("(setcdr wu-root nil)").unwrap();
        (shown(&mut vm, LEFT), again)
    });
    assert_eq!(held.each_ref().map(|(left, _)| &left[..]), ["0"; 5], "bound, named, in an event, named by one, a property of one");
    assert_eq!(held.map(|(_, again)| again), [0, 0, 2, 2, 2], "walks with an index and without");
    vm.eval_source("
        (clrhash wu-seen)
        (let ((range (cons 97 99)))
          (setcdr wu-root (list (cons range 'wu-x)))
          (where-is-internal 'wu-none (list wu-root) t)
          (setcdr wu-root nil)
          (setcdr range (wu-made))
          nil)").unwrap();
    assert_eq!(shown(&mut vm, LEFT), "0", "stored in a range");
}

/// Nor does a first key Lisp dropped hold the keymap Lisp stored in it.
#[test]
fn a_dropped_first_key_holds_nothing_stored_in_it() {
    let mut vm = vm();
    vm.eval_source(SEEN).unwrap();
    vm.eval_source("(defun wu-find () (where-is-internal 'wu-x (list wu-root) t))").unwrap();
    assert_eq!(shown(&mut vm, "(progn (aset (wu-find) 0 (wu-made)) (hash-table-count wu-seen))"), "1");
    assert_eq!(shown(&mut vm, LEFT), "0");
    assert_eq!(shown(&mut vm, "(wu-find)"), "[97]");
}

/// An index has every binding of a keymap that stands after a collection, and
/// tells a definition as `eql` does: a number by its value.
#[test]
fn an_index_has_every_binding_after_a_collection() {
    let mut vm = vm();
    vm.eval_source("
        (defvar wq-cons (list 'wq-a))
        (defvar wq-name (make-symbol \"wq\"))
        (defvar wq-m (list 'keymap (cons ?a (/ 3 2.0)) (cons ?b (ash 1 70)) (cons ?c wq-cons) (cons ?d 'wq-c) (cons ?e wq-name) (cons ?f (list \"F\" 'menu))))
        (defun wq-find ()
          (mapcar (lambda (definition) (where-is-internal definition (list wq-m) t))
                  (list 1.5 (ash 2 69) wq-cons 'wq-c wq-name '(menu) 1.25 (list 'wq-a))))").unwrap();
    let found = "([97] [98] [99] [100] [101] nil nil nil)";
    assert_eq!(shown(&mut vm, "(wq-find)"), found);
    vm.eval_source("(garbage-collect)").unwrap();
    assert_eq!(walks(&mut vm, "(wq-find)"), 0);
    vm.collect_compacting();
    assert_eq!(shown(&mut vm, "(wq-find)"), found);
}
