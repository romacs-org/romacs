//! `kill-buffer`'s and `make-indirect-buffer`'s hooks, run natively
//! (`prims/buffer_lifecycle.rs`), against pinned GNU: escapes restore the
//! previous buffer and its point, a hook may kill the previous buffer, a
//! local hook's `t` runs the global one, an indirect buffer's veto keeps
//! its base, the current buffer gives way, a clone's hook runs in the clone
//! before the list's, and the hooks' order. Then what a killed buffer
//! keeps, an indirect buffer's kill and its base's, and new buffers' text.
#[path = "support/gnu_lisp.rs"]
mod gnu_lisp;
use gnu_lisp::gnu_lisp;
include!("support/eval_printed.rs");

/// FORM in a VM of its own prints WANT. Each case is a test, as a process
/// restores one world: a second VM in it boots from source.
fn prints(form: &str, want: &str) {
    std::thread::scope(|scope| {
        std::thread::Builder::new().stack_size(256 << 20).spawn_scoped(scope, || {
            let mut vm = gnu_lisp(&[]);
            let got = eval_printed(&mut vm, &format!("(prin1-to-string (condition-case e {form} (error (list 'ERR e))))"))
                .unwrap_or_else(|error| format!("error: {error}"));
            assert_eq!(got, want, "{form}");
        }).unwrap().join().unwrap();
    });
}

#[test]
fn a_query_escape_restores_the_buffer_and_its_point() {
    prints(r#"(let* ((prev (get-buffer-create "kb-prev")) (b (get-buffer-create "kb-q"))) (set-buffer prev) (insert "abcdef") (goto-char 3) (let ((kill-buffer-query-functions (list (lambda () (with-current-buffer prev (goto-char 6)) t) (lambda () (error "q2"))))) (list (condition-case e (kill-buffer b) (error (cadr e))) (eq (current-buffer) prev) (point) (buffer-live-p b))))"#,
           r#"("q2" t 3 t)"#);
}

#[test]
fn a_hook_escape_restores_the_buffer_and_its_point() {
    prints(r#"(let* ((prev (get-buffer-create "kb-prev2")) (b (get-buffer-create "kb-h")) (log nil)) (set-buffer prev) (insert "abcdef") (goto-char 2) (let ((kill-buffer-hook (list (lambda () (push (buffer-name) log) (set-buffer prev) (goto-char 5)) (lambda () (error "h2"))))) (list (condition-case e (kill-buffer b) (error (cadr e))) (eq (current-buffer) prev) (point) (buffer-live-p b) log)))"#,
           r#"("h2" t 2 t ("kb-h"))"#);
}

#[test]
fn a_hook_that_switches_buffers_leaves_the_previous_one_current() {
    prints(r#"(let* ((prev (get-buffer-create "kb-prev3")) (b (get-buffer-create "kb-m"))) (set-buffer prev) (insert "abcdef") (goto-char 2) (let ((kill-buffer-hook (list (lambda () (with-current-buffer prev (goto-char 6)) (set-buffer prev))))) (list (kill-buffer b) (eq (current-buffer) prev) (point) (buffer-live-p b))))"#,
           r"(t t 2 nil)");
}

#[test]
fn a_hook_may_kill_the_previous_buffer() {
    prints(r#"(let* ((prev (get-buffer-create "kb-prev4")) (b (get-buffer-create "kb-k"))) (set-buffer prev) (let ((kill-buffer-hook (list (lambda () (when (buffer-live-p prev) (let ((kill-buffer-hook nil)) (kill-buffer prev))))))) (list (kill-buffer b) (buffer-live-p prev) (buffer-live-p b) (buffer-live-p (current-buffer)))))"#,
           r"(t nil nil t)");
}

#[test]
fn a_local_hooks_t_runs_the_global_one() {
    prints(r#"(let* ((b (get-buffer-create "kb-local")) (log nil)) (let ((kill-buffer-hook (list (lambda () (push 'global log))))) (with-current-buffer b (add-hook 'kill-buffer-hook (lambda () (push 'local log)) nil t)) (list (kill-buffer b) (reverse log))))"#,
           r"(t (local global))");
}

#[test]
fn an_indirect_buffers_veto_keeps_its_base() {
    prints(r#"(let* ((base (get-buffer-create "kb-base")) (ind (make-indirect-buffer base "kb-ind"))) (let ((kill-buffer-query-functions (list (lambda () (not (eq (current-buffer) ind)))))) (list (condition-case e (kill-buffer base) (error (cadr e))) (buffer-live-p base) (buffer-live-p ind))))"#,
           r#"("Unable to kill buffer whose indirect buffer ‘kb-ind’ cannot be killed" t t)"#);
}

#[test]
fn the_current_buffer_gives_way() {
    prints(r#"(let* ((a (get-buffer-create "kb-a")) (b (get-buffer-create "kb-cur"))) (set-buffer b) (list (kill-buffer b) (buffer-live-p b) (buffer-live-p (current-buffer)) (not (eq (current-buffer) b))))"#,
           r"(t nil t t)");
}

#[test]
fn a_clones_hook_runs_in_the_clone_before_the_lists() {
    prints(r#"(let* ((base (get-buffer-create "kb-cbase")) (log nil) (here (current-buffer))) (with-current-buffer base (setq-local buffer-file-number 7)) (let ((clone-indirect-buffer-hook (list (lambda () (push (list 'clone (buffer-name) buffer-file-number) log)))) (buffer-list-update-hook (list (lambda () (push (list 'list (eq (current-buffer) here)) log))))) (let ((c (make-indirect-buffer base "kb-clone" t))) (list (eq (current-buffer) here) (reverse log) (buffer-name c)))))"#,
           r#"(t ((clone "kb-clone" nil) (list t)) "kb-clone")"#);
}

#[test]
fn the_hooks_run_in_order() {
    prints(r#"(let* ((events nil) (b (get-buffer-create "kb-ev")) (buffer-list-update-hook (list (lambda () (push 'list events)))) (kill-buffer-hook (list (lambda () (push (list 'kill (buffer-name)) events)))) (kill-buffer-query-functions (list (lambda () (push (list 'query (buffer-name)) events) t)))) (list (kill-buffer b) (reverse events)))"#,
           r#"(t ((query "kb-ev") (kill "kb-ev") list))"#);
}

#[test]
fn an_erring_query_keeps_the_buffer() {
    prints(r#"(let ((old (current-buffer)) (b (get-buffer-create "kb-err")) (kill-buffer-query-functions (list (lambda () (error "query"))))) (list (condition-case nil (kill-buffer b) (error 'err)) (eq old (current-buffer)) (buffer-live-p b)))"#,
           r"(err t t)");
}

// What a killed buffer keeps and drops (`AnnotatedBuffer::kill`): its
// file name, its base; not its text, markers, locals or name. New
// buffers share no text, and a renamed buffer's kill frees both names.
#[test]
fn a_killed_buffer_keeps_its_file_name_only() {
    prints(r#"(let ((b (get-buffer-create "kf-file"))) (with-current-buffer b (insert "text") (setq buffer-file-name "/tmp/kf-file-none") (set (make-local-variable 'kf-local) 1) (put-text-property 1 3 'face 'bold)) (let ((m (with-current-buffer b (copy-marker 3)))) (kill-buffer b) (list (buffer-live-p b) (buffer-name b) (buffer-local-value 'buffer-file-name b) (local-variable-p 'kf-local b) (marker-buffer m) (get-buffer "kf-file") (let ((again (get-buffer-create "kf-file"))) (list (eq again b) (buffer-live-p again) (with-current-buffer again (list (buffer-string) buffer-file-name)))))))"#,
           r#"(nil nil "/tmp/kf-file-none" nil nil nil (nil t ("" nil)))"#);
}

#[test]
fn an_indirect_buffers_kill_and_its_bases() {
    prints(r#"(let* ((base (get-buffer-create "kf-base")) (ind (progn (with-current-buffer base (insert "abc")) (make-indirect-buffer base "kf-ind"))) (m (with-current-buffer base (copy-marker 2))) (mi (with-current-buffer ind (copy-marker 3)))) (kill-buffer ind) (list (buffer-live-p ind) (with-current-buffer base (buffer-string)) (marker-position m) (marker-buffer mi) (eq (buffer-base-buffer ind) base) (with-current-buffer base (insert "d") (buffer-string)) (let ((ind2 (make-indirect-buffer base "kf-ind2"))) (kill-buffer base) (list (buffer-live-p base) (buffer-live-p ind2) (get-buffer "kf-ind2") (get-buffer "kf-base")))))"#,
           r#"(nil "abc" 2 nil t "abcd" (nil nil nil nil))"#);
}

#[test]
fn new_buffers_share_no_text() {
    prints(r#"(let ((a (get-buffer-create "kf-a")) (b (get-buffer-create "kf-b"))) (with-current-buffer a (insert "one")) (list (with-current-buffer b (buffer-string)) (progn (kill-buffer a) (with-current-buffer b (insert "two") (buffer-string))) (with-current-buffer (get-buffer-create "kf-a") (buffer-string)) (with-temp-buffer (insert "x") (buffer-string)) (with-temp-buffer (buffer-string))))"#,
           r#"("" "two" "" "x" "")"#);
}

#[test]
fn a_renamed_buffers_kill_frees_both_names() {
    prints(r#"(let ((b (get-buffer-create "kf-r"))) (with-current-buffer b (rename-buffer "kf-r2")) (kill-buffer b) (list (get-buffer "kf-r") (get-buffer "kf-r2") (buffer-name (get-buffer-create "kf-r2")) (eq (get-buffer-create "kf-r") b)))"#,
           r#"(nil nil "kf-r2" nil)"#);
}
