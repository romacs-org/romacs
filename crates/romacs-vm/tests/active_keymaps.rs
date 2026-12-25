//! The active keymaps and the lookups over them (keymap.c
//! `current-active-maps`, `key-binding`, `minor-mode-key-binding`,
//! `current-minor-mode-maps`, `command-remapping`) against the pinned GNU,
//! and how much Lisp a key's lookup runs.
use romacs_vm::Vm;

/// Keymaps are named by their prompts, so a list of them prints the same
/// on both sides; AK-IN runs BODY in a buffer of TEXT.
const SETUP: &str = r#"
(defvar ak-a nil) (defvar ak-b nil) (defvar ak-c nil) (defvar ak-em nil) (defvar ak-emulation nil)
(defvaralias 'ak-a-alias 'ak-a)
(defun ak-map (name &rest bindings)
  (let ((map (make-sparse-keymap name)))
    (while bindings
      (define-key map (car bindings) (car (cdr bindings)))
      (setq bindings (cdr (cdr bindings))))
    map))
(defun ak-names (maps)
  (if (consp maps)
      (mapcar (lambda (map) (cond ((eq map (current-global-map)) 'G) ((keymapp map) (keymap-prompt map)) (t map))) maps)
    maps))
(defalias 'ak-symbol-map (ak-map "SYM"))
(defun ak-in (text body)
  (let ((buffer (get-buffer-create "ak")))
    (unwind-protect
        (save-current-buffer
          (set-buffer buffer)
          (insert text)
          (goto-char 1)
          (ak-try body))
      (kill-buffer buffer))))
(defun ak-collect () nil)
(defun ak-try (thunk) (condition-case e (funcall thunk) (error (list 'signal (prin1-to-string e)))))
(defun ak-modes (body)
  "BODY with three minor modes on, an overriding entry and two emulation alists."
  (setq ak-a t ak-b t ak-c nil ak-em t)
  (let ((minor-mode-map-alist
         (list (cons 'ak-a (ak-map "A" "x" (ak-map "AX" "y" 'ak-a-xy) "r" 'ak-a-r))
               (cons 'ak-b (ak-map "B" "x" (ak-map "BX") "r" 'ak-b-r "n" 'ak-b-n))
               (cons 'ak-c (ak-map "C" "x" 'ak-c-x))
               (cons 'ak-void (ak-map "V" "x" 'ak-void-x))
               (cons 'ak-a 'ak-symbol-map) (cons 'ak-a 'ak-no-function) (cons 'ak-a nil)
               'junk (cons "string" (ak-map "S")) (cons t (ak-map "T" "x" 'ak-t-x)) (cons nil (ak-map "N"))))
        (minor-mode-overriding-map-alist (list (cons 'ak-b (ak-map "OB" "n" 'ak-ob-n)) (cons 'ak-c (ak-map "OC"))))
        (emulation-mode-map-alists (list 'ak-emulation (list (cons 'ak-em (ak-map "E2" "x" 'ak-e2-x))) 'ak-void-alist nil 5))
        (ak-emulation (list (cons 'ak-em (ak-map "E1" [t] 'ak-e1-default)))))
    (funcall body)))
"#;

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

/// The command loop asks for a typed key's binding three times. With three
/// minor modes on, each `key-binding` is one call, the primitive itself:
/// the active maps, the lookup in them and the remapping of the command
/// found enter no function. A call
/// here is a Lisp function or a primitive that may call Lisp, so a Lisp
/// function around `key-binding` makes two and `current-active-maps`,
/// which cannot call Lisp, none.
#[test]
fn a_typed_keys_binding_enters_no_lisp() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.eval_source(SETUP).unwrap();
    vm.eval_source(r#"
        (defvar ak-one t) (defvar ak-two t) (defvar ak-three t)
        (use-global-map (ak-map "G" "a" 'self-insert-command "b" 'ak-plain [remap ak-plain] 'ak-remapped))
        (use-local-map (ak-map "L"))
        (setq minor-mode-map-alist (list (cons 'ak-one (ak-map "1" "q" 'ak-q)) (cons 'ak-two (ak-map "2")) (cons 'ak-three (ak-map "3"))))
        (setq emulation-mode-map-alists (list (list (cons 'ak-one (ak-map "E")))))"#).unwrap();
    assert_eq!(vm.eval_source("(list (key-binding \"a\") (key-binding \"b\") (length (current-minor-mode-maps)))").unwrap().display().unwrap(),
        "(self-insert-command ak-remapped 4)");
    vm.eval_source("(defun ak-wrapped () (key-binding \"a\"))").unwrap();
    let per_run = |vm: &mut Vm, form: &str| calls(vm, form, 100) / 100;
    assert_eq!(per_run(&mut vm, "(ak-wrapped)"), 2);
    for form in ["(key-binding \"a\")", "(key-binding \"b\")", "(key-binding \"a\" t t)", "(command-remapping 'ak-plain)", "(minor-mode-key-binding \"q\")"] {
        assert_eq!(calls(&mut vm, form, 100), 100, "{form}");
    }
    assert_eq!(calls(&mut vm, "(current-active-maps t)", 100), 0);
}
