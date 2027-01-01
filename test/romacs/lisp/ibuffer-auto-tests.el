;;; ibuffer-auto-tests.el --- Independent automatic views  -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'ibuf-ext)

(ert-deftest ibuffer-auto-isolates-broken-filters ()
  "A failing filter in one view must not prevent refresh of another."
  (with-temp-buffer
    (ibuffer-mode)
    (ibuffer-auto-mode 1)
    (with-temp-buffer
      (ibuffer-mode)
      (ibuffer-auto-mode 1)
      (setq-local ibuffer-never-show-predicates
                  (list (lambda (_) (error "Broken filter"))))
      (let ((new (generate-new-buffer "ibuffer-visible")))
        (unwind-protect
            (ibuffer--auto-refresh)
          (kill-buffer new))))
    (goto-char (point-min))
    (should (search-forward "ibuffer-visible" nil t))))

(ert-deftest ibuffer-a-question-that-loses-edits-has-the-bin ()
  "Reverting one marked buffer asks in the echo area, several under a list.
Undo brings back what a shell command replaced: that question is plain."
  (let* ((romacs-icons-mode t) (romacs-icons-source 'romacs) (romacs-icons-ascii nil) (romacs-icons--font t) (romacs-icons-surfaces '(question))
         asked (buffers (list (generate-new-buffer "ibuffer-a") (generate-new-buffer "ibuffer-b"))))
    (unwind-protect
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (question) (push question asked) nil)))
          (save-window-excursion
            (ibuffer nil "*ibuffer question*" '((name . "\\`ibuffer-[ab]")))
            (dolist (buffer buffers)
              (ibuffer-mark-on-buffer (lambda (other) (eq other buffer)))
              (ibuffer-do-revert)
              (ibuffer-do-shell-command-pipe-replace "true"))
            (ibuffer-do-delete))
          (let ((bin (concat (romacs-icons-for-role 'delete) " ")))
            (should (equal (nreverse asked)
                           (list (concat bin "Really revert buffer ibuffer-a? ") "Really replace buffer contents in buffer ibuffer-a? "
                                 (concat bin "Really revert 2 buffers? ") "Really replace buffer contents in 2 buffers? "
                                 (concat bin "Really kill 2 buffers? "))))))
      (mapc #'kill-buffer buffers)
      (kill-buffer "*ibuffer question*"))))

(ert-deftest ibuffer-active-filters-show-once ()
  "Wherever the column titles are, and with room beside them or without.
A `%' in one is text, no mode-line construct."
  (dolist (ibuffer-use-header-line '(title t nil))
    (dolist (formats '(((mark " " name)) ((mark " " (name 200 200)))))
      (save-window-excursion
        (ibuffer nil "*ibuffer filters*" '((name . "zzz%b")) nil nil nil formats)
        (unwind-protect
            (let ((shown (let ((noninteractive nil)) ; Batch has no mode line.
                           (concat (format-mode-line mode-line-process) (format-mode-line header-line-format)))))
              (should (= 2 (length (split-string shown "zzz%b")))))
          (kill-buffer "*ibuffer filters*"))))))

(defmacro ibuffer-auto-tests--moving (qualifiers &rest body)
  "Run BODY in an Ibuffer of QUALIFIERS, failing where it moves without end."
  (declare (indent 1))
  `(save-window-excursion
     (ibuffer nil "*ibuffer moving*" ,qualifiers)
     (unwind-protect
         ;; No timer runs in a loop that never waits, so count its steps.
         (let ((look (symbol-function 'get-text-property)) (steps 0))
           (cl-letf (((symbol-function 'get-text-property)
                      (lambda (&rest args)
                        (when (> (cl-incf steps) 1000) (ert-fail "The movement does not end"))
                        (apply look args))))
             ,@body))
       (kill-buffer "*ibuffer moving*"))))

(ert-deftest ibuffer-name-and-path-share-the-window ()
  "One long path or name should not force ordinary names or paths to be cut."
  (should (= (ibuffer--name-room 117 51 45) 37))
  (should (= (ibuffer--name-room 117 25 45) 25))
  (should (= (ibuffer--name-room 117 51 15) 51))
  (should (= (ibuffer--name-room 77 51 45) 18))
  (should (= (ibuffer--name-room 120 25 250) 25))
  (let* ((path "~/Worktrees/romacs/ui-b4-menus/test/romacs/lisp/romacs-complete-buffer-tests.el")
         (name (string-width (file-name-nondirectory path))))
    (should (= (ibuffer--name-room 117 name (string-width path)) name))))

(ert-deftest ibuffer-long-name-keeps-its-end-and-leaves-paths-whole ()
  (with-temp-buffer
    (rename-buffer "*ibuffer-sample: a long path to the checkout/ui-b4-menus*" t)
    (with-temp-buffer
      (rename-buffer "ibuffer-sample.el" t)
      (let ((buffer-file-name "/home/reader/Work/seminar/lisp/outline-57.el"))
        (cl-letf (((symbol-function 'romacs-fit-columns) (lambda () 117))
                  ((symbol-function 'window-body-width) (lambda (&rest _) 120)))
          (ibuffer-auto-tests--moving '((name . "ibuffer-sample"))
            (should (string-search "ui-b4-menus*" (buffer-string)))
            (goto-char (point-min))
            (search-forward "/home/reader/")
            (end-of-line)
            (should (<= (current-column) 117))))))))

(ert-deftest ibuffer-refit-keeps-each-windows-rows ()
  "A narrower layout must not change the target of the next mark."
  (let ((buffers (cl-loop repeat 16 collect (generate-new-buffer "ibuffer-resize-long-name"))))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (ibuffer nil "*ibuffer-resize*" '((name . "^ibuffer-resize")))
          (ibuffer-invert-sorting)
          (unwind-protect
              (let* ((left (selected-window)) (width ibuffer--name-width)
                     (order (ibuffer-current-state-list))
                     (right (split-window-right)))
                (cl-flet ((line (n) (save-excursion (goto-char (point-min)) (pos-bol n)))
                          (rows (w) (mapcar #'line-number-at-pos (list (window-start w) (window-point w)))))
                  (set-window-point left (line 5))
                  (set-window-start left (line 3))
                  (set-window-point right (line 12))
                  (set-window-start right (line 9))
                  (run-hook-with-args 'window-size-change-functions right)
                  (should (< ibuffer--name-width width))
                  (should (equal (rows left) '(3 5)))
                  (should (equal (rows right) '(9 12)))
                  (should (equal order (ibuffer-current-state-list)))
                  (let ((tick (buffer-chars-modified-tick)))
                    (run-hook-with-args 'window-size-change-functions left)
                    (should (= tick (buffer-chars-modified-tick))))))
            (kill-buffer "*ibuffer-resize*")))
      (mapc #'kill-buffer buffers))))

(ert-deftest ibuffer-refit-when-shown-in-a-narrower-window ()
  (with-temp-buffer
    (rename-buffer "ibuffer-reshown-long-name" t)
    (ibuffer-auto-tests--moving '((name . "^ibuffer-reshown"))
      (let ((width ibuffer--name-width) (list (current-buffer)))
        (switch-to-buffer "*scratch*")
        (let ((right (split-window-right)))
          (set-window-buffer right list)
          (with-current-buffer list
            (run-hook-with-args 'window-buffer-change-functions right)
            (should (< ibuffer--name-width width))))))))

(ert-deftest ibuffer-default-name-fits-the-window ()
  "The stock name can grow.  A user column and raw sizes stay literal."
  (with-temp-buffer
    (rename-buffer "ibuffer-window-width" t)
    (insert (make-string (* 678 1024) ?x))
    (let ((name (buffer-name)))
      (ibuffer-auto-tests--moving '((name . "^ibuffer-window-width"))
        (should (string-search name (buffer-string)))
        (should (string-search "678K" (buffer-string)))
        (ibuffer-set-mark ibuffer-marked-char)
        (setq-local ibuffer-human-readable-size nil)
        (let ((ibuffer-formats '((mark " " (name 10 10 :left :elide) " " size))))
          (ibuffer-update nil t)
          (should (eq (ibuffer-current-mark) ibuffer-marked-char))
          (should (string-search "ibuffer... 694272" (buffer-string))))))))

(ert-deftest ibuffer-read-only-names-use-the-ordinary-face ()
  (with-temp-buffer
    (rename-buffer "Commit · sample" t)
    (let ((normal (ibuffer-buffer-name-face (current-buffer) ?\s))
          (buffer-read-only t))
      (should (eq normal (ibuffer-buffer-name-face (current-buffer) ?\s)))
      (should (eq ibuffer-deletion-face (ibuffer-buffer-name-face (current-buffer) ibuffer-deletion-char))))))

(ert-deftest ibuffer-no-synthetic-heading ()
  (ibuffer-auto-tests--moving '((name . "scratch"))
    (goto-char (point-min))
    (should-not (get-text-property (point) 'ibuffer-filter-group-name))
    (ibuffer-backward-filter-group)
    (should (bobp))))

(ert-deftest ibuffer-backward-line-wraps-at-the-top ()
  "Whether the list's first line follows the column titles or is the buffer's."
  (dolist (ibuffer-use-header-line '(title nil))
    (with-temp-buffer
      (rename-buffer "ibuffer-moving" t)
      (let ((only (current-buffer)))
        (ibuffer-auto-tests--moving '((name . "\\`ibuffer-moving"))
          (setq-local ibuffer-show-empty-filter-groups nil)
          (let ((ibuffer-saved-filter-groups '(("Saved" ("Work" (name . "^ibuffer-moving"))))))
            (ibuffer-switch-to-saved-filter-groups "Saved"))
          (goto-char (point-min))
          (ibuffer-forward-line 0)
          (let ((top (point)))
            (should-not (ibuffer-current-buffer))
            (should (equal "Work" (get-text-property top 'ibuffer-filter-group-name)))
            (should (search-forward "▾ Work" (line-end-position) t))
            (goto-char (point-max))
            (ibuffer-jump-to-filter-group "Work")
            (should (= top (point)))
            (ibuffer-backward-line)
            (should (eq only (ibuffer-current-buffer)))
            (ibuffer-backward-line)
            (should (= top (point)))
            (ibuffer-toggle-filter-group)
            (ibuffer-redisplay t)
            (should (equal "Work" (get-text-property top 'ibuffer-filter-group-name)))
            (ibuffer-toggle-filter-group)
            (ibuffer-forward-line 1)
            (should (eq only (ibuffer-current-buffer)))))))))

(ert-deftest ibuffer-backward-line-ends-in-an-empty-list ()
  (ibuffer-auto-tests--moving '((name . "no such buffer"))
    (dolist (start (list (point-min) (point-max)))
      (dolist (skip-group-names '(t nil))
        (goto-char start)
        (ibuffer-backward-line 1 skip-group-names)
        (should-not (ibuffer-current-buffer))))))

(ert-deftest ibuffer-header-line-indents-to-body ()
  "Both header-line styles align their text to the body's left inset."
  (dolist (ibuffer-use-header-line '(title t))
    (save-window-excursion
      (ibuffer nil "*ibuffer header indent*" '((name . "scratch")))
      (unwind-protect
          (let ((spacer (nth 2 header-line-format)))
            (should (eq (nth 1 header-line-format) 'header-line-indent))
            (should (stringp spacer))
            (should (equal (get-text-property 0 'display spacer)
                           '(space :align-to header-line-indent-width))))
        (kill-buffer "*ibuffer header indent*")))))

;;; ibuffer-auto-tests.el ends here
