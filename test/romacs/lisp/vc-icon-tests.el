;;; vc-icon-tests.el --- Open version control views follow the icons' options  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'vc-status-tests))
(require 'vc-review)
(require 'vc-region-history)

(defun vc-icon-tests--wait (done)
  "Wait until DONE, a function, says so."
  (let ((deadline (+ (float-time) 20)))
    (while (and (not (funcall done)) (< (float-time) deadline)) (accept-process-output nil 0.02))
    (should (funcall done))))

(defun vc-icon-tests--glyphs ()
  "The glyphs of Romacs Icons this buffer's text, as drawn, and header line show."
  (run-hook-with-args 'pre-redisplay-functions (get-buffer-window))
  (when jit-lock-functions (jit-lock-fontify-now))
  (let ((drawn (cl-loop for at from (point-min) below (point-max)
                        for display = (get-text-property at 'display)
                        concat (if (stringp display) display (string (char-after at))))))
    (seq-filter (lambda (c) (or (<= #xe000 c #xf8ff) (>= c #xf0000))) (concat drawn (format "%s" header-line-format)))))

(defun vc-icon-tests--follows (name)
  "Turn icons off and on: the view NAME, this buffer, has none, then all again.
Its folds, patches and the row at point stay, and no process is started."
  (let ((glyphs (vc-icon-tests--glyphs)) (text (buffer-substring-no-properties (point-min) (point-max)))
        (kept (lambda () (list name (line-number-at-pos) (romacs-sections-at) (mapcar #'romacs-section-hidden (romacs-sections-roots)))))
        before)
    (should (equal (list name (null glyphs)) (list name nil)))
    (setq before (funcall kept))
    (cl-letf (((symbol-function 'make-process) (lambda (&rest _) (error "%s started a process" name))))
      (romacs-icons-mode -1)
      (should (equal (list name (vc-icon-tests--glyphs)) (list name nil)))
      (should (equal (funcall kept) before))
      (romacs-icons-mode 1)
      (should (equal (list name (vc-icon-tests--glyphs)) (list name glyphs)))
      (should (equal (buffer-substring-no-properties (point-min) (point-max)) text))
      (should (equal (funcall kept) before)))))

(ert-deftest vc-icon-is-not-bold-beside-bold-words ()
  "A worktree's two folders ran together in its bold row and heading."
  (let ((romacs-icons-mode t) (romacs-icons-surfaces '(vc)))
    (with-temp-buffer
      (dolist (face '(vc-status-worktree-path vc-review-path romacs-ui-section-heading))
        (should (memq (face-attribute face :weight nil t) '(semi-bold bold)))
        (erase-buffer)
        (save-excursion (insert (vc-icon 'worktree face)))
        (should (equal (list face (faces--attribute-at-point :weight)) (list face 'normal)))))))

(ert-deftest vc-icon-keeps-its-hue-in-a-header ()
  "A header line draws a list of faces in the first it names."
  (let* ((romacs-icons-mode t) (romacs-icons-surfaces '(vc)) (noninteractive nil) ; Batch has no mode line.
         (shown (lambda (line) (get-text-property 0 'face (format-mode-line line)))))
    (should (eq (funcall shown (vc-icon 'check 'vc-status-clean)) 'vc-status-clean))
    (should (eq (funcall shown (vc-icon 'worktree 'romacs-icons-cyan)) 'romacs-icons-cyan))))

(ert-deftest vc-icon-before-the-trunk-is-not-bold ()
  "Review's header draws it in its first named face: the trunk's is bold."
  (let ((romacs-icons-mode t) (romacs-icons-surfaces '(vc)) (romacs-icons--font t) (romacs-icons-source 'romacs)
        (romacs-icons-ascii nil) (noninteractive nil)) ; Batch has no mode line.
    (with-temp-buffer
      (let* ((line (format-mode-line (vc-review--header)))
             (face (get-text-property (string-search (substring-no-properties (vc-icon 'branch)) line) 'face line)))
        (should (equal (list face (face-attribute face :weight nil t)) '(vc-review-chip-icon normal)))))))

(ert-deftest vc-icon-open-views-follow-the-options ()
  "Each view open is drawn again from what it has read."
  (vc-status-tests--with-repo
    (let ((romacs-icons-mode t) (romacs-icons--font t) (romacs-icons-source 'romacs) (romacs-icons-ascii nil)
          (romacs-icons-surfaces '(dired ibuffer completion vc)))
      (vc-status-tests--git root "branch" "-q" "topic")
      (vc-status-tests--git root "worktree" "add" "-q" (expand-file-name "tree" scratch) "topic")
      (vc-status-tests--git (expand-file-name "tree" scratch) "commit" "-q" "--allow-empty" "-m" "topic work")
      (vc-status-tests--git root "checkout" "-q" "-b" "work" "--track" "main")
      (vc-status-tests--write root "b.txt" "ahead\n")
      (vc-status-tests--git root "commit" "-q" "-am" "ahead")
      (vc-status-tests--write root "a.txt" "changed\n")
      (vc-status-tests--write root "new.txt" "new\n")
      (vc-status-tests--open root)
      (romacs-sections-collapse (vc-status-tests--section 'recent))
      (let ((file (car (romacs-section-children (vc-status-tests--section 'unstaged)))))
        (romacs-sections-expand-all (list file))
        (vc-icon-tests--wait (lambda () (romacs-section-children file)))
        (goto-char (romacs-section-start file)))
      (vc-icon-tests--follows "Status")
      (set-buffer (vc-change-show root "HEAD" :worktree))
      (vc-icon-tests--wait (lambda () (and (not (vc-change-busy-p)) (romacs-sections-roots))))
      (goto-char (romacs-section-start (car (romacs-sections-roots))))
      (vc-change-toggle-reviewed)
      (should (= (cl-count (string-to-char (vc-icon 'check)) (vc-icon-tests--glyphs)) 2)) ; Its header's and the row's.
      (vc-icon-tests--follows "Change")
      ;; In no window, it is drawn again once one shows it.
      (let ((buffer (current-buffer)) (text (buffer-string)))
        (switch-to-buffer "*scratch*")
        (romacs-icons-mode -1)
        (should (equal-including-properties (with-current-buffer buffer (buffer-string)) text))
        (switch-to-buffer buffer)
        (romacs--run-window-change-functions)
        (should-not (vc-icon-tests--glyphs))
        (romacs-icons-mode 1))
      (let ((default-directory root)) (vc-review))
      (vc-icon-tests--wait (lambda () (and vc-review--work (not vc-review--loading) (null (process-list)))))
      (vc-review--draw)
      (vc-icon-tests--follows "Review")
      (goto-char (point-min))
      (search-forward "topic work")
      (narrow-to-region (pos-bol) (pos-bol 2))
      (let ((lines (count-lines (point-min) (point-max))))
        (vc-icon-tests--follows "Review, narrowed")
        (should (equal (list lines (string-search "topic work" (buffer-string)) (buffer-narrowed-p)) (list 1 (string-search "topic work" (buffer-string)) t))))
      (set-buffer (vc-region-history-show root 'Git "a.txt" '(:lines 1 . 1)))
      (vc-icon-tests--wait (lambda () vc-region-history--done))
      (goto-char (point-min))
      (forward-line 1)
      (vc-icon-tests--follows "Region history"))))

(ert-deftest vc-icon-a-status-never-read-keeps-what-it-says ()
  "One restored whose repository is gone has nothing to draw again from."
  (with-temp-buffer
    (vc-status-mode)
    (let ((inhibit-read-only t) (romacs-icons-mode t)) (insert "The repository is gone")
      (switch-to-buffer (current-buffer))
      (romacs-icons-mode -1))
    (should (equal (buffer-string) "The repository is gone"))))

(ert-deftest vc-icon-counts-keep-their-direction ()
  "Ahead and behind are told apart by a mark where no icon does."
  (let ((romacs-icons-mode t) (romacs-icons--font t) (romacs-icons-source 'romacs) (romacs-icons-ascii nil)
        (romacs-icons-surfaces '(vc)) (roles romacs-icons-alist)
        (shown (lambda () (substring-no-properties (vc-status-render--ab 1 2)))))
    (should (equal (funcall shown) (concat (vc-icon 'vc-ahead) " 1 " (vc-icon 'vc-behind) " 2")))
    (let ((romacs-icons-ascii t)) (should (equal (funcall shown) "+1 -2")))
    (let ((romacs-icons-mode nil)) (should (equal (funcall shown) "+1 -2")))
    (let ((romacs-icons-alist (append '((vc-ahead nil nil nil) (vc-behind nil nil nil)) roles)))
      (should (equal (funcall shown) "+1 -2"))
      (let ((row '(:ahead 1 :behind 2)))
        (should (equal (substring-no-properties (vc-review--counts row (vc-review-count-widths (list row)))) "+1 -2"))))))

;;; vc-icon-tests.el ends here
