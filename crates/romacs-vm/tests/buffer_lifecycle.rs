//! Buffers made, named, ordered, shown, chosen and killed, as pinned GNU
//! answers (buffer.c, and window.c where a window records its buffer).
#[path = "support/gnu_rows.rs"]
mod gnu_rows;

/// Each has a GNU process of its own: the buffer list is what they read.
const ROWS: &[&str] = &[
    // Creation's hook inhibition holds for the buffer's life; a lookup leaves
    // it, and a dead buffer looked up is itself. Killed, visiting
    // a file or not, it asks no query and runs no hook.
    r#"(let* ((events nil) (buffer-list-update-hook (list (lambda () (push 'list events))))
             (kill-buffer-query-functions (list (lambda () (push (list 'query (buffer-name)) events) t)))
             (kill-buffer-hook (list (lambda () (push (list 'kill (buffer-name)) events))))
             (normal (get-buffer-create "bl-normal")) (inhibited (get-buffer-create "bl-inhibited" t)) (visiting (get-buffer-create "bl-inhibited-visiting" t)))
         (get-buffer-create normal t) (get-buffer-create "bl-normal" t)
         (get-buffer-create inhibited nil) (get-buffer-create "bl-inhibited" nil)
         (kill-buffer normal) (kill-buffer inhibited)
         (with-current-buffer visiting (setq buffer-file-name "/nonexistent-romacs/v")) (kill-buffer visiting)
         (list (reverse events) (eq normal (get-buffer-create normal nil))))"#,
    // A kill's hook reads the buffer whole; then its markers point nowhere.
    r#"(let* ((kill-buffer-query-functions nil) (b (get-buffer-create "bl-cleanup")) (seen nil) (m nil) (old (current-buffer)))
         (with-current-buffer b
           (insert "abc") (setq m (copy-marker 2))
           (set (make-local-variable 'bl-local) 9)
           (let ((kill-buffer-hook (list (lambda () (setq seen (list (eq (current-buffer) b) bl-local (marker-position m)))))))
             (kill-buffer b)))
         (list seen (buffer-name b) (buffer-live-p b) (marker-buffer m) (marker-position m) (eq old (current-buffer))))"#,
    // A query that says no, or fails, keeps the buffer and the current one.
    r#"(let* ((b (get-buffer-create "bl-kept")) (old (current-buffer))
             (try (lambda (query) (let ((kill-buffer-query-functions (list query))) (list (condition-case e (kill-buffer b) (error e)) (buffer-live-p b) (eq old (current-buffer)))))))
         (list (funcall try (lambda () nil)) (funcall try (lambda () (error "No")))))"#,
    // A window whose buffer is killed shows another at real positions.
    r#"(let* ((a (selected-window)) (half (/ (window-pixel-height a) 2))
             (w (progn (set-window-new-pixel a (- (window-pixel-height a) half)) (split-window-internal a half nil 0.5)))
             (b (get-buffer-create "bl-shown" t)))
         (set-window-buffer w b) (kill-buffer b)
         (let ((positions (list (integerp (window-point w)) (integerp (window-start w)))))
           (select-window w) (list positions (buffer-live-p (current-buffer)))))"#,
    // With only a unibyte *scratch* left to show.
    r#"(progn (set-buffer (get-buffer-create "*scratch*" t)) (set-buffer-multibyte nil)
         (let ((b (get-buffer-create "bl-beside-bytes" t))) (set-buffer b) (list (kill-buffer b) (buffer-live-p (current-buffer)))))"#,
    // Overlays: none on a dead buffer, which each engine words its own way;
    // `overlay-recenter' only checks its
    // argument; `overlay-lists' has all, narrowed or not, newest first at a start.
    r#"(let ((dead (get-buffer-create "bl-dead"))) (kill-buffer dead) (condition-case e (make-overlay 1 1 dead) (error (car e))))"#,
    r"(list (overlay-recenter -100) (overlay-recenter (copy-marker (point))) (overlay-recenter #x100000000000000000000)
         (condition-case e (overlay-recenter nil) (error e)) (condition-case e (overlay-recenter (make-marker)) (error e)))",
    r#"(progn (set-buffer (get-buffer-create "bl-overlays")) (insert "abcdefgh")
         (let ((os (mapcar (lambda (r) (make-overlay (car r) (cdr r))) '((3 . 5) (1 . 4) (1 . 2) (3 . 3) (1 . 6) (1 . 2)))))
           (overlay-put (nth 2 os) 'n 'first) (overlay-put (nth 5 os) 'n 'second)
           (narrow-to-region 2 3)
           (list (mapcar (lambda (o) (list (overlay-start o) (overlay-end o) (overlay-get o 'n))) (car (overlay-lists))) (cdr (overlay-lists)))))"#,
    // Reads of the buffer asked about, and within its narrowing.
    r#"(let ((b (get-buffer-create "bl-file"))) (with-current-buffer b (setq buffer-file-name "λ.txt")) (setq buffer-file-name "here.txt")
         (list (buffer-file-name) (buffer-file-name b) (condition-case e (buffer-file-name "bl-file") (error e))))"#,
    r#"(with-temp-buffer (insert "aλ文z") (goto-char 3) (narrow-to-region 2 4)
         (list (char-before) (char-before 2) (char-before 4) (char-before 5) (point)))"#,
    // Renames, the order they leave, their hook, and names refused.
    r#"(let* ((a (get-buffer-create "ra")) (b (get-buffer-create "rb")) (c (get-buffer-create "rc")) (log nil)
             (names (lambda () (delq nil (mapcar (lambda (x) (car (member (buffer-name x) '("ra" "rb" "rc" "rz" "rb<2>")))) (buffer-list)))))
             (rename (lambda (&rest args) (with-current-buffer a (condition-case e (apply 'rename-buffer args) (error e)))))
             (buffer-list-update-hook (list (lambda () (setq log (cons (buffer-name) log))))))
         (list (funcall names) (funcall rename "rz") (buffer-name a) (get-buffer "ra") (eq (get-buffer "rz") a) (funcall names)
               (funcall rename "rz") (funcall rename "rb") (funcall rename "rb" t) (funcall names) (funcall rename "") (funcall rename 'x)
               (nreverse log) (progn (setq log nil) (bury-buffer-internal b)) (funcall names) log
               (condition-case e (bury-buffer-internal "rb") (error e))
               (progn (kill-buffer c) (funcall names)) (progn (get-buffer-create "rc") (funcall names))))"#,
    r#"(let ((q (get-buffer-create "rq" t)) (log nil) (buffer-list-update-hook (list (lambda () (setq log (cons 'hook log))))))
         (list (with-current-buffer q (rename-buffer "rq2")) (bury-buffer-internal q) log (buffer-name q)))"#,
    r#"(progn (get-buffer-create " rx") (random "abc") (list (generate-new-buffer-name " rx") (generate-new-buffer-name " rx")
         (with-current-buffer (get-buffer-create " ry") (rename-buffer " rx" t))))"#,
    r#"(progn (with-current-buffer (get-buffer-create "*scratch*") (rename-buffer "scr2"))
         (list (generate-new-buffer-name "*scratch*") (get-buffer "*scratch*") (buffer-live-p (get-buffer "scr2"))))"#,
    // A rename renames the auto-save file of a buffer that has one and visits
    // nothing; that name is the buffer's own.
    r#"(let ((a (get-buffer-create "sa")) (b (get-buffer-create "sb")) (v (get-buffer-create "sv")) (called nil))
         (fset 'rename-auto-save-file (lambda () (setq called (cons (buffer-name) called))))
         (with-current-buffer a (setq buffer-auto-save-file-name "/nonexistent-romacs/sa"))
         (with-current-buffer v (setq buffer-file-name "/nonexistent-romacs/v" buffer-auto-save-file-name "/nonexistent-romacs/sv"))
         (list (local-variable-p 'buffer-auto-save-file-name b) (buffer-local-value 'buffer-auto-save-file-name b)
               (with-current-buffer b (rename-buffer "sb2")) called (with-current-buffer v (rename-buffer "sv2")) called (with-current-buffer a (rename-buffer "sa2")) called))"#,
    // Of two buffers visiting a file, the first in the list is found.
    r#"(let ((a (get-buffer-create "fa")) (b (get-buffer-create "fb")) (found (lambda () (buffer-name (get-file-buffer "/nonexistent-romacs/same")))))
         (dolist (x (list a b)) (with-current-buffer x (setq buffer-file-name "/nonexistent-romacs/same")))
         (list (funcall found) (progn (with-current-buffer a (rename-buffer "fz")) (funcall found)) (progn (bury-buffer-internal a) (funcall found))
               (progn (set-window-buffer nil a) (select-window (selected-window)) (funcall found))))"#,
    // A buffer keeps one string as its name, the one it was renamed with.
    r#"(let* ((s (copy-sequence "bn-a")) (b (get-buffer-create s)) (n (buffer-name b)))
         (list (eq n (buffer-name b)) (eq s n)
               (with-current-buffer b (let ((r (copy-sequence "bn-b"))) (list (eq r (rename-buffer r)) (eq r (buffer-name)) (eq (buffer-name) (buffer-name b)))))
               (with-current-buffer b (let ((r (copy-sequence "bn-c"))) (rename-buffer r t) (eq r (buffer-name))))
               (let ((p (propertize "bn-p" 'face 'bold)) (q (propertize "bn-q" 'face 'bold)))
                 (list (text-properties-at 0 (buffer-name (get-buffer-create p))) (with-current-buffer b (rename-buffer q) (text-properties-at 0 (buffer-name)))))
               (progn (kill-buffer b) (buffer-name b))
               (let ((g (get-buffer-create "bn-h"))) (eq (buffer-name g) (buffer-name (get-buffer "bn-h"))))))"#,
    r#"(let* ((b (get-buffer-create "bn-i")) (n (buffer-name b)) (i (make-indirect-buffer b "bn-j" t)))
         (list (buffer-name i) (eq (buffer-name i) n) (eq (buffer-name i) (buffer-name i)) (eq n (buffer-name b))))"#,
    // `select-window' records its buffer, and runs the hook in it, unless
    // NORECORD or the buffer inhibits its hooks.
    r#"(let ((a (get-buffer-create "rec-a")) (b (get-buffer-create "rec-b")))
         (set-window-buffer nil a) (select-window (selected-window))
         (let ((first (eq (car (buffer-list)) a)))
           (set-window-buffer nil b) (select-window (selected-window) t)
           (list first (eq (car (buffer-list)) a) (progn (select-window (selected-window)) (eq (car (buffer-list)) b)))))"#,
    r#"(let* ((b (get-buffer-create "rec-hook")) (quiet (get-buffer-create " rec-quiet" t)) (log nil)
              (buffer-list-update-hook (list (lambda () (setq log (cons (buffer-name) log))))))
         (set-window-buffer nil b) (setq log nil)
         (select-window (selected-window)) (select-window (selected-window) t)
         (let ((seen log)) (set-window-buffer nil quiet) (setq log nil) (select-window (selected-window))
           (list seen log (eq (car (buffer-list)) quiet))))"#,
    // `set-window-configuration' records its selected window's buffer, the
    // hook running there before the saved current buffer is current again.
    r#"(let ((a (get-buffer-create "cfg-a")) (b (get-buffer-create "cfg-b")) (log nil))
         (set-window-buffer nil a) (select-window (selected-window))
         (let ((config (save-current-buffer (set-buffer b) (current-window-configuration))))
           (bury-buffer-internal a)
           (let ((buried (not (eq (car (buffer-list)) a))) (buffer-list-update-hook (list (lambda () (setq log (cons (buffer-name) log))))))
             (set-window-configuration config)
             (list buried log (buffer-name (current-buffer)) (buffer-name (car (buffer-list))) (eq (window-buffer (selected-window)) a)))))"#,
    // `window-discard-buffer-from-window' drops a live buffer from a window's
    // previous and next buffers and, with ALL, its quit-restore parameters.
    r#"(let ((a (get-buffer-create "dis-a")) (b (get-buffer-create "dis-b")) (w (selected-window)))
         (set-window-prev-buffers w (list (list a 1 1) (list b 1 1)))
         (set-window-next-buffers w (list a b))
         (set-window-parameter w 'quit-restore (list 'window 'window nil a))
         (set-window-parameter w 'quit-restore-prev (list 'other 'x))
         (window-discard-buffer-from-window a w)
         (list (length (window-prev-buffers w)) (eq (car (car (window-prev-buffers w))) b)
               (length (window-next-buffers w)) (eq (car (window-next-buffers w)) b)
               (and (window-parameter w 'quit-restore) t)
               (progn (window-discard-buffer-from-window a w t) (list (window-parameter w 'quit-restore) (window-parameter w 'quit-restore-prev)))
               (progn (kill-buffer a) (condition-case err (window-discard-buffer-from-window a w) (error err)))))"#,
    // `other-buffer' with no frame predicate: BUFFER absent, current or
    // another, a hidden buffer, one a window shows, a bury and a kill; then a
    // predicate rejecting all, so `get-scratch-buffer-create' answers: nil if
    // it signals, its throw reaching the caller, redisplay inhibited in it.
    r#"(let* ((names (lambda (v) (if (bufferp v) (buffer-name v) v)))
             (a (get-buffer-create "ob-a")) (b (get-buffer-create "ob-b")) (c (get-buffer-create "ob-c")) (hidden (get-buffer-create " ob-hidden"))
             (fallback (lambda (f) (fset 'get-scratch-buffer-create f) (catch 'done (funcall names (other-buffer b))))))
         (modify-frame-parameters nil (list (cons 'buffer-predicate nil)))
         (dolist (x (buffer-list)) (unless (or (memq x (list a b c)) (eq (aref (buffer-name x) 0) ?\s)) (kill-buffer x)))
         (set-window-buffer (selected-window) hidden)
         (list (funcall names (other-buffer))
               (funcall names (other-buffer a))
               (progn (set-buffer b) (funcall names (other-buffer (current-buffer))))
               (progn (set-window-buffer (selected-window) a) (funcall names (other-buffer b)))
               (funcall names (other-buffer))
               (funcall names (other-buffer b t))
               (progn (bury-buffer-internal a) (funcall names (other-buffer b)))
               (progn (kill-buffer c) (funcall names (other-buffer b)))
               (funcall names (other-buffer b nil (selected-frame)))
               (progn (modify-frame-parameters nil (list (cons 'buffer-predicate (lambda (_) nil))))
                      (funcall fallback (lambda () (get-buffer-create "*scratch*"))))
               (funcall fallback (lambda () (error "No scratch")))
               (funcall fallback (lambda () (throw 'done :escaped)))
               (funcall fallback (lambda () (get-buffer-create (if inhibit-redisplay "ob-inhibited" "ob-redisplayed"))))))"#,
    // The frame's predicate asked, which keeps each engine's own buffers out.
    r#"(let* ((names (lambda (v) (if (bufferp v) (buffer-name v) v))) (a (get-buffer-create "ob-a")) (b (get-buffer-create "ob-b")))
         (get-buffer-create " ob-hidden")
         (modify-frame-parameters nil (list (cons 'buffer-predicate (lambda (x) (string-match "ob-" (buffer-name x))))))
         (list (funcall names (other-buffer a))
               (funcall names (other-buffer))
               (funcall names (other-buffer 'not-a-buffer))
               (progn (set-window-buffer (selected-window) a) (funcall names (other-buffer b)))
               (funcall names (other-buffer b t))
               (let ((c (get-buffer-create "ob-c")))
                 (list (funcall names (other-buffer b)) (progn (kill-buffer c) (funcall names (other-buffer b)))))
               (funcall names (other-buffer nil nil (selected-frame)))
               (condition-case e (other-buffer nil nil 'nope) (error e))
               (progn (modify-frame-parameters nil (list (cons 'buffer-predicate (lambda (x) (eq x b))))) (funcall names (other-buffer a)))))"#,
];

#[test]
fn buffers_answer_as_pinned_gnu() {
    gnu_rows::agree(ROWS, 1);
}
