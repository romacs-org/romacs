//! A window made to show a buffer counts it shown and stamps the time
//! (window.c `set_window_buffer`:4356): `buffer-display-count` and
//! `buffer-display-time`, which `clean-buffer-list` and `ibuffer` read.
use romacs_vm::Vm;
include!("support/eval.rs");

fn vm() -> Vm {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm
}

/// Rows of what shows a buffer, a form, and its value.
const SHOWN: &[(&str, &str, &str)] = &[
    // Pinned GNU's `emacs -Q --batch`: *scratch* once at the start; then each
    // showing, a split's too, counts one; a nil count stays nil.
    ("a window", r#"(let* ((b (get-buffer-create "shown")) (out nil)
          (read (lambda (b) (push (with-current-buffer b (list buffer-display-count (consp buffer-display-time))) out))))
       (push (buffer-local-value 'buffer-display-count (window-buffer)) out)
       (funcall read b) (set-window-buffer nil b) (funcall read b)
       (set-window-buffer nil b) (set-window-buffer nil b t) (funcall read b)
       (let* ((a (selected-window)) (h (window-pixel-height a)) (half (/ h 2)))
         (set-window-new-pixel a (- h half)) (split-window-internal a half nil 0.5))
       (funcall read b)
       (with-current-buffer b (setq buffer-display-count nil buffer-display-time nil))
       (set-window-buffer nil b) (funcall read b)
       (nreverse out))"#, "(1 (0 nil) (1 t) (3 t) (4 t) (nil t))"),
    // window.c `replace_buffer_in_windows_safely`.
    ("a killed buffer's window", r#"(let ((doomed (get-buffer-create "doomed")))
       (set-window-buffer nil doomed)
       (let ((before (mapcar (lambda (b) (cons b (buffer-local-value 'buffer-display-count b))) (buffer-list))))
         (kill-buffer doomed)
         (list (buffer-live-p (window-buffer))
               (- (buffer-local-value 'buffer-display-count (window-buffer)) (cdr (assq (window-buffer) before))))))"#, "(t 1)"),
    // Pinned GNU X11 (`child_frames_oracle.py --probe`): a prompt shows its
    // reused minibuffer afresh (minibuf.c:1068).
    ("a prompt", r#"(let (seen)
       (let ((minibuffer-setup-hook (list (lambda () (push (list buffer-display-count (and buffer-display-time t)) seen)))))
         (dotimes (_ 3)
           (let ((unread-command-events (list ?\r)) (executing-kbd-macro t)) (read-from-minibuffer "P: "))))
       (nreverse seen))"#, "((1 t) (1 t) (1 t))"),
];

#[test]
fn showing_a_buffer_counts_and_stamps_it() {
    for &(shows, form, expected) in SHOWN {
        assert_eq!(eval_display(&mut vm(), form).as_deref(), Ok(expected), "{shows}");
    }
}

/// A world's recipe stamps no time (it reads no clock), so a restored
/// process stamps what every frame's windows show, a child frame's child's
/// too, and counts none again.
#[test]
fn a_restored_world_stamps_what_its_windows_show() {
    let mut vm = vm();
    vm.set_frame_geometry(800, 600, 20, 10).unwrap();
    let read = |vm: &mut Vm, form: &str| eval_display(vm, form).unwrap_or_else(|e| panic!("{form}: {e}"));
    for form in [r#"(setq child (get-buffer-create "child") nested (get-buffer-create "nested") shown (list child nested (window-buffer)))"#,
                 "(setq c (with-current-buffer child (romacs--create-frame `((parent-frame . ,(selected-frame)) (width . 10) (height . 2)))))",
                 "(setq f (with-current-buffer nested (romacs--create-frame `((parent-frame . ,c) (width . 5) (height . 2)))))",
                 "(setq counts (mapcar (lambda (b) (with-current-buffer b (setq buffer-display-time nil) buffer-display-count)) shown))"] {
        read(&mut vm, form);
    }
    assert_eq!(read(&mut vm, "(list (eq (frame-parent c) (selected-frame)) (eq (frame-parent f) c) (eq (window-buffer (frame-root-window c)) child) (eq (window-buffer (frame-root-window f)) nested))"), "(t t t t)");
    vm.world_reinit();
    assert_eq!(read(&mut vm, "(list (mapcar (lambda (b) (consp (buffer-local-value 'buffer-display-time b))) shown)
        (equal counts (mapcar (lambda (b) (buffer-local-value 'buffer-display-count b)) shown)) (nth 2 counts))"), "((t t t) t 1)");
}
