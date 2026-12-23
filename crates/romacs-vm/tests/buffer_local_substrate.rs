//! Buffer-local variables on a VM without the prelude: what is local, read
//! and killed (buffer.c), what a collection keeps, and what `let` restores.
use romacs_vm::Vm;
include!("support/eval.rs");

/// Each row's value, pinned GNU's but where a row says otherwise.
const ROWS: &[(&str, &str)] = &[
    // The mode's fields are local from birth and reset even if marked
    // permanent, to one shared name; so is the invisibility spec.
    (r#"(with-temp-buffer (let ((name mode-name) (new (list major-mode (local-variable-p 'major-mode) (local-variable-p 'mode-name) (equal mode-name "Fundamental"))))
         (setq major-mode 'other mode-name "Other" buffer-invisibility-spec '(x t)) (put 'major-mode 'permanent-local t)
         (kill-local-variable 'major-mode) (kill-all-local-variables)
         (list new major-mode (eq name mode-name) (eq mode-name (default-value 'mode-name)) buffer-invisibility-spec (local-variable-p 'buffer-invisibility-spec))))"#,
     "((fundamental-mode t t t) fundamental-mode t nil t t)"),
    // Local, global and automatic; another buffer's value and inventory.
    ("(with-temp-buffer (setq bl-global 4) (make-variable-buffer-local 'bl-auto) (list (local-variable-p 'bl-global) (local-variable-p 'bl-auto) (local-variable-if-set-p 'bl-auto)))", "(nil nil t)"),
    (r#"(let ((b (get-buffer-create "local-other"))) (setq bl-x 7) (with-current-buffer b (set (make-local-variable 'bl-x) 12))
         (list (buffer-local-value 'bl-x b) bl-x (local-variable-p 'bl-x b) (cdr (assq 'bl-x (buffer-local-variables b)))))"#, "(12 7 t 12)"),
    // Errors, the symbol checked before the buffer.
    ("(list (condition-case e (buffer-local-value 3 nil) (error e)) (condition-case e (local-variable-p 3) (error e)) (condition-case e (kill-local-variable 3) (error e))
        (condition-case e (buffer-local-value 'bl-void (current-buffer)) (error e)))",
     "((wrong-type-argument symbolp 3) (wrong-type-argument symbolp 3) (wrong-type-argument symbolp 3) (void-variable bl-void))"),
    // Killing one local leaves the others, and ignores permanence.
    (r#"(with-temp-buffer (setq fill-column 31 buffer-file-name "visit" bl-p 7) (set (make-local-variable 'bl-p) 8) (put 'bl-p 'permanent-local t)
         (kill-local-variable 'fill-column) (kill-local-variable 'bl-p)
         (list fill-column (local-variable-p 'fill-column) buffer-file-name (local-variable-p 'buffer-file-name) bl-p (local-variable-p 'bl-p)))"#,
     r#"(70 nil "visit" t 7 nil)"#),
    // Killing all: of thirty Lisp locals the permanent ones survive, and of
    // the built-ins `truncate-lines', the visit and its coding.
    (r#"(with-temp-buffer
         (dotimes (i 30) (let ((s (intern (format "kl-v%d" i)))) (set (make-local-variable s) i) (when (= 0 (% i 3)) (put s 'permanent-local t))))
         (setq bl-global 7 fill-column 33 tab-width 3 truncate-lines t buffer-file-name "visit")
         (set (make-local-variable 'buffer-file-coding-system) 'raw-text)
         (kill-all-local-variables)
         (let (kept local) (dotimes (i 30) (when (local-variable-p (intern (format "kl-v%d" i))) (push i kept)))
           (dolist (v '(fill-column tab-width truncate-lines buffer-file-coding-system enable-multibyte-characters)) (push (local-variable-p v) local))
           (list (nreverse kept) kl-v3 bl-global fill-column tab-width truncate-lines buffer-file-name buffer-file-coding-system (nreverse local))))"#,
     r#"((0 3 6 9 12 15 18 21 24 27) 3 7 70 8 t "visit" raw-text (nil nil t t t))"#),
    // Afterwards the buffer holds the built-ins local in every buffer, only.
    ("(with-temp-buffer (setq fill-column 33) (set (make-local-variable 'kl-x) 1) (kill-all-local-variables)
        (let ((all (buffer-local-variables))) (list (length all) (assq 'kl-x all) (assq 'fill-column all))))", "(19 nil nil)"),
    // Its tables and keymap return to the standard ones.
    ("(with-temp-buffer (set-case-table (copy-sequence (standard-case-table))) (set-syntax-table (copy-syntax-table)) (use-local-map (make-sparse-keymap))
        (let ((read (lambda () (list (eq (current-case-table) (standard-case-table)) (eq (syntax-table) (standard-syntax-table)) (current-local-map)))))
          (list (funcall read) (progn (kill-all-local-variables) (funcall read)))))", "((nil nil (keymap)) (t t nil))"),
    (r#"(let ((b (get-buffer-create "untouched"))) (with-current-buffer b (setq fill-column 43))
         (with-temp-buffer (setq fill-column 32) (kill-all-local-variables)) (buffer-local-value 'fill-column b))"#, "43"),
    // KILL-PERMANENT kills those too, after the hook; `reset' the visit's.
    ("(with-temp-buffer (set (make-local-variable 'bl-p) 8) (put 'bl-p 'permanent-local t) (setq bl-seen nil)
        (let ((change-major-mode-hook (list (lambda () (setq bl-seen (local-variable-p 'bl-p)))))) (kill-all-local-variables t)) (list bl-seen (local-variable-p 'bl-p)))", "(t nil)"),
    ("(with-temp-buffer (setq fill-column 33 buffer-read-only t) (set (make-local-variable 'kl-y) 2) (put 'kl-y 'permanent-local t)
        (kill-all-local-variables 'reset) (list fill-column buffer-read-only (local-variable-p 'kl-y)))", "(70 nil nil)"),
    ("(condition-case e (with-temp-buffer (make-local-variable 'bl-h) (makunbound 'bl-h) (put 'bl-h 'permanent-local 'permanent-local-hook) (kill-all-local-variables))
        (error (list (car e) (car (cdr e)) (equal (symbol-name (car (cdr (cdr e)))) \"unbound\") (eq (car (cdr (cdr e))) 'unbound))))", "(wrong-type-argument arrayp t nil)"),
    // Built-in permanence goes by the symbol, not its name.
    (r#"(with-temp-buffer (let ((s (make-symbol "truncate-lines"))) (set s 1) (make-local-variable s) (set s 2) (kill-all-local-variables) (symbol-value s)))"#, "1"),
    // Romacs's own: GNU refuses to alias this hook (eval.c). Here it is found
    // through the alias, as `run-hooks' finds it.
    ("(progn (defvar kl-ran nil) (defvar kl-my-hook nil) (defvaralias 'change-major-mode-hook 'kl-my-hook) (setq kl-my-hook (list (lambda () (setq kl-ran t))))
        (with-temp-buffer (kill-all-local-variables)) kl-ran)", "t"),
];

#[test]
fn buffer_locals_answer_as_pinned_gnu() {
    let wrong: Vec<String> = ROWS.iter().filter_map(|&(source, expected)| {
        let actual = eval_display(&mut Vm::new(), source);
        (actual.as_deref() != Ok(expected)).then(|| format!("{source}\n  expected {expected}\n  actual   {actual:?}"))
    }).collect();
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
}

#[test]
fn killed_locals_are_not_retained_across_collections() {
    let mut vm = Vm::new();
    let source = "(with-temp-buffer (set (make-local-variable 'bl-retain) (list (make-vector 17 nil) (copy-sequence \"payload\"))) (put 'bl-retain 'permanent-local t) (setq fill-column 33 buffer-file-name (copy-sequence \"visit\")) (kill-local-variable 'fill-column) (kill-all-local-variables) (car (cdr bl-retain)))";
    let mut live = || {
        assert_eq!(eval_display(&mut vm, source).as_deref(), Ok("\"payload\""));
        vm.collect_garbage();
        let stats = vm.heap_stats();
        (stats.live_objects, stats.live_bytes)
    };
    let first = live();
    for _ in 0..32 { assert_eq!(live(), first, "live objects and bytes"); }
}

#[test]
fn unbinding_rechecks_the_owner_and_watchers_after_the_body() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.set_gc_moving(true);
    let source = r#"
        (defvar bl-indexed 10)
        (let ((owner (current-buffer)) (other (get-buffer-create "other")) (events nil))
          (set (make-local-variable 'bl-indexed) 11)
          (let ((bl-indexed 12))
            (kill-local-variable 'bl-indexed)
            (set (make-local-variable 'bl-indexed) 13)
            (set-buffer other)
            (set (make-local-variable 'bl-indexed) 14)
            (garbage-collect))
          (let ((bl-indexed 20))
            (add-variable-watcher 'bl-indexed
              (lambda (_ v op _where) (push (list op v) events))))
          (list (buffer-local-value 'bl-indexed owner) bl-indexed
                (default-value 'bl-indexed) events))"#;
    assert_eq!(eval_display(&mut vm, source).as_deref(), Ok("(11 14 10 ((unlet 14)))"));
}
