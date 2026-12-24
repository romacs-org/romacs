//! A kill of a buffer, with window.el, against pinned GNU: a buffer a window
//! showed, or named only in its previous or next buffers or its
//! `quit-restore` parameter, is gone from all of them afterwards; advice on
//! `replace-buffer-in-windows`, or a redefinition, runs at every kill, named
//! or not. Romacs skips window.el's walk for a buffer no window named
//! (`romacs--windows-may-name-p`), which the last test counts.
#[path = "support/gnu_lisp.rs"]
mod gnu_lisp;
#[path = "support/gnu_batch.rs"]
mod gnu_batch;
use gnu_lisp::gnu_lisp;
include!("support/eval_printed.rs");

/// Romacs only (GNU walks the windows at every kill): window.el's walk, seen
/// through its `window-list-1`, runs for a buffer a window named and not for
/// one none did, including a temporary buffer; advised, it runs for both;
/// with the advice removed the skip comes back, also after window.el was
/// reloaded under advice.
#[test]
fn kill_skips_windows_for_a_buffer_no_window_named() {
    let actual = std::thread::Builder::new().stack_size(256 << 20).spawn(|| {
        let mut vm = gnu_lisp(&[]);
        eval_printed(&mut vm, r#"(prin1-to-string
          (let* ((walks 0) (walk (lambda (&rest _) (setq walks (1+ walks))))
                 (count (lambda (thunk) (setq walks 0) (funcall thunk) walks))
                 (ignore (lambda (&rest _) nil)))
            (advice-add 'window-list-1 :before walk)
            (prog1
                (list (funcall count (lambda () (kill-buffer (get-buffer-create "ks-unnamed"))))
                      (funcall count (lambda () (with-temp-buffer nil)))
                      (funcall count (lambda () (let ((b (get-buffer-create "ks-prev")))
                                                  (set-window-prev-buffers nil (cons (list b 1 1) (window-prev-buffers)))
                                                  (kill-buffer b))))
                      (progn (advice-add 'replace-buffer-in-windows :before ignore)
                             (funcall count (lambda () (kill-buffer (get-buffer-create "ks-advised")))))
                      (progn (advice-remove 'replace-buffer-in-windows ignore)
                             (funcall count (lambda () (kill-buffer (get-buffer-create "ks-after")))))
                      (progn (advice-add 'replace-buffer-in-windows :before ignore)
                             (load "window" nil t)
                             (advice-remove 'replace-buffer-in-windows ignore)
                             (funcall count (lambda () (kill-buffer (get-buffer-create "ks-reloaded"))))))
              (advice-remove 'window-list-1 walk))))"#)
            .unwrap_or_else(|error| format!("error: {error}"))
    }).unwrap().join().unwrap();
    assert_eq!(actual, "(0 0 1 1 0 0)");
}
