//! GNU DEFUNs daily commands found void, against pinned GNU in batch, each
//! through the Lisp that calls it: `other-window-for-scrolling` under
//! `scroll-other-window` and its siblings, `window-bump-use-time` under
//! `display-buffer-use-least-recent-window`, `buffer-line-statistics` under
//! so-long, `internal-lisp-face-empty-p` under `face-nontrivial-p`,
//! `bitmap-spec-p` under `face-attributes-as-vector`, `tty-type`, and
//! `x-display-pixel-width` and `-height` under `temp-buffer-max-height` and
//! `frame-geom-value-cons`.
//!
//! Known difference: GNU's `buffer-line-statistics` answers differently
//! when its gap splits a line (`prims/line_statistics.rs`); these cases put
//! the gap at the end or at a line's start. Pinned GNU crashes on a killed
//! buffer that held text (it reads the freed text); Romacs answers as for
//! an empty one, which the last test checks.
#[path = "support/gnu_lisp.rs"]
mod gnu_lisp;
#[path = "support/gnu_batch.rs"]
mod gnu_batch;
use gnu_lisp::gnu_lisp;
include!("support/eval_printed.rs");

fn romacs(cases: &[String]) -> Vec<String> {
    let cases = cases.to_vec();
    std::thread::Builder::new().stack_size(256 << 20).spawn(move || {
        let mut vm = gnu_lisp(&[]);
        cases.iter().map(|c| eval_printed(&mut vm, &format!("(prin1-to-string {c})"))
            .unwrap_or_else(|error| format!("error: {error}"))).collect()
    }).unwrap().join().unwrap()
}

/// On a graphic display the x-display- sizes are the display record's, and
/// `temp-buffer-max-height' and `-width' halve them in lines and columns.
/// GNU batch has no graphic display to compare with.
#[test]
fn graphic_display_sizes_come_from_the_display_record() {
    let case = r"(let ((romacs-display (append '(:graphic t :pixel-width 1600 :pixel-height 900) romacs-display)))
                    (save-window-excursion
                      (delete-other-windows)
                      (list (x-display-pixel-width) (x-display-pixel-height (selected-frame)) (x-display-pixel-width (frame-terminal))
                            (= (funcall temp-buffer-max-height (current-buffer)) (/ 900 (frame-char-height) 2))
                            (= (funcall temp-buffer-max-width (current-buffer)) (/ 1600 (frame-char-width) 2))
                            (equal (frame-geom-value-cons 'left -300) (list '+ (- 1600 300 (frame-pixel-width))))
                            (condition-case e (x-display-pixel-width 3) (error e)))))";
    assert_eq!(romacs(&[case.to_string()]), ["(1600 900 1600 t t t (wrong-type-argument frame-live-p 3))"]);
}

/// What GNU batch cannot show: C-M-v and C-M-S-v scroll the other window
/// there and back, and a killed buffer that held text has no lines.
#[test]
fn other_window_scrolls_back_and_a_killed_buffer_has_no_lines() {
    let scroll = r#"(save-window-excursion
         (delete-other-windows)
         (let* ((w1 (selected-window)) (w2 (split-window)) (b (get-buffer-create "ddp-scroll-back")))
           (with-current-buffer b (dotimes (i 200) (insert (format "line %d\n" i))) (goto-char 1))
           (set-window-buffer w2 b) (set-window-start w2 1) (set-window-point w2 1)
           (prog1 (list (progn (scroll-other-window 3) (window-start w2))
                        (progn (scroll-other-window 5) (window-start w2))
                        (progn (scroll-other-window-down 8) (window-start w2))
                        (eq (selected-window) w1))
             (kill-buffer b))))"#;
    let killed = r#"(let ((b (generate-new-buffer "ddp-killed-text"))) (with-current-buffer b (insert "abc\n")) (kill-buffer b) (buffer-line-statistics b))"#;
    assert_eq!(romacs(&[scroll.to_string(), killed.to_string()]), ["(22 57 1 t)", "(0 0 0.0)"]);
}

/// What GNU batch answers wrongly or cannot make: an edit mid-line leaves
/// `buffer-line-statistics` the true counts (`VM2-LINE-STATS1`), a deleted
/// child frame has no terminal while its parent's lives, and the
/// x-display- queries take the display's own name, or any Wayland one
/// (`wayland-` and digits) on a Wayland display, refuse another's and
/// refuse a deleted frame.
#[test]
fn edits_deleted_frames_and_display_names() {
    let cases = [
        r#"(with-temp-buffer (insert "abcdefgh\nij\nklmnopqrstu\nvw") (goto-char 6) (insert "X") (buffer-line-statistics))"#,
        r"(let ((c (romacs--create-frame `((parent-frame . ,(selected-frame)) (width . 10) (height . 2)))))
            (delete-frame c)
            (list (and (terminal-live-p (frame-terminal)) t) (terminal-live-p c)
                  (let ((e (condition-case e (tty-type c) (error e)))) (list (car e) (cadr e) (eq (nth 2 e) c)))
                  (let ((e (condition-case e (controlling-tty-p c) (error e)))) (list (car e) (cadr e) (eq (nth 2 e) c)))
                  (let ((e (condition-case e (x-display-pixel-width c) (error e)))) (list (car e) (cadr e) (eq (nth 2 e) c)))))",
        r#"(let ((romacs-display (append '(:graphic t :pixel-width 1600 :pixel-height 900) romacs-display)))
             (list (x-display-pixel-width (terminal-name)) (x-display-pixel-height (terminal-name))
                   (condition-case e (x-display-pixel-width "definitely-not-a-display.invalid:12345") (error e))))"#,
        r#"(list (condition-case e (x-display-pixel-width (terminal-name)) (error e))
                 (condition-case e (x-display-pixel-height "definitely-not-a-display.invalid:12345") (error e)))"#,
        r#"(let ((romacs-display (append '(:graphic t :pixel-width 1600) romacs-display))
                 (terminal-name (symbol-function 'terminal-name)))
             (unwind-protect
                 (mapcar (lambda (names)
                           (fset 'terminal-name (lambda (&optional _) (car names)))
                           (condition-case e (x-display-pixel-width (cdr names)) (error e)))
                         '(("wayland-1" . "wayland-42") ("wayland-1" . "wayland-bogus")
                           ("wayland-1" . "wayland-") ("wayland-bogus" . "wayland-42")))
               (fset 'terminal-name terminal-name)))"#,
    ];
    assert_eq!(romacs(&cases.map(ToString::to_string)), [
        "(4 11 6.0)",
        "(t nil (wrong-type-argument terminal-live-p t) (wrong-type-argument terminal-live-p t) (wrong-type-argument frame-live-p t))",
        r#"(1600 900 (error "Cannot connect to display server definitely-not-a-display.invalid:12345"))"#,
        r#"((error "Cannot connect to display server initial_terminal") (error "Cannot connect to display server definitely-not-a-display.invalid:12345"))"#,
        r#"(1600 (error "Cannot connect to display server wayland-bogus") (error "Cannot connect to display server wayland-") (error "Cannot connect to display server wayland-42"))"#,
    ]);
}
