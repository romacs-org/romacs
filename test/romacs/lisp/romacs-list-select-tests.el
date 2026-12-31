;;; romacs-list-select-tests.el --- The row at point of a view of lines  -*- lexical-binding: t; -*-

(require 'bookmark)
(require 'cl-lib)
(require 'dired)
(require 'ert)
(require 'ert-x)
(require 'ibuffer)
(require 'package)
(require 'proced)
(require 'wdired)

;; A command shows the row it left point on.  A redraw runs none, so it has to
;; show the row again itself: these tests run no `post-command-hook' after one.
(defun romacs-list-select-tests--shown ()
  "The rows shown, first to last: the text of each and the face it has."
  (mapcar (lambda (overlay)
            (cons (buffer-substring-no-properties (overlay-start overlay) (overlay-end overlay))
                  (if (derived-mode-p 'grep-mode 'xref--xref-buffer-mode 'occur-mode)
                      (plist-get (cdr (overlay-get overlay 'romacs-block)) :face)
                    (overlay-get overlay 'face))))
          (sort (seq-filter (lambda (overlay) (overlay-get overlay 'romacs-block)) (overlays-in (point-min) (point-max)))
                :key #'overlay-start)))

(defun romacs-list-select-tests--rows (&rest rows)
  "Check that ROWS alone are shown, each (WORD . FACE) with WORD in its line."
  (let ((shown (romacs-list-select-tests--shown)))
    (should (equal (mapcar #'cdr shown) (mapcar #'cdr rows)))
    (cl-mapc (lambda (row line) (should (string-search (car row) (car line)))) rows shown)))

(ert-deftest romacs-list-select-follows-dired-through-revert-and-wdired ()
  (ert-with-temp-directory dir
    :suffix ""
    (dolist (name '("one" "two")) (write-region "" nil (expand-file-name name dir) nil 'silent))
    (save-window-excursion
      (delete-other-windows)
      (let ((buffer (dired-noselect dir)))
        (unwind-protect
            (progn
              (switch-to-buffer buffer)
              (should (facep 'hl-line)) ; Without it the row has no colour to show.
              (dired-goto-file (expand-file-name "one" dir))
              (run-hooks 'post-command-hook)
              (romacs-list-select-tests--rows '("one" . romacs-list-row))
              (with-selected-window (split-window) (dired-goto-file (expand-file-name "two" dir)))
              (revert-buffer)
              (romacs-list-select-tests--rows '("one" . romacs-list-row) '("two" . romacs-list-row-inactive))
              (delete-other-windows)
              ;; A name being typed can end in half an escape.
              (wdired-change-to-wdired-mode)
              (goto-char (pos-eol))
              (insert "\\")
              (run-hooks 'post-command-hook)
              (romacs-list-select-tests--rows '("one\\" . romacs-list-row))
              (wdired-abort-changes)
              (goto-char (point-min))
              (run-hooks 'post-command-hook)
              (romacs-list-select-tests--rows))
          (kill-buffer buffer))))))

(ert-deftest romacs-list-select-proced-names-sort-direction ()
  (save-window-excursion
    (proced)
    (unwind-protect
        (progn
          (proced-sort-pcpu 1)
          (should (string-suffix-p "by CPU ascending" mode-name))
          (proced-sort-pmem -1)
          (should (string-suffix-p "by memory descending" mode-name)))
      (kill-buffer))))

(ert-deftest romacs-list-select-stays-through-a-redraw-without-a-command ()
  (save-window-excursion
    (dolist (view `((,#'ibuffer ,(lambda () (ibuffer-update nil t))) (,#'ibuffer ,#'ibuffer-redisplay)
                    (,#'proced ,(lambda () (proced-update t t)))))
      (delete-other-windows)
      (funcall (car view))
      (unwind-protect
          (progn
            (run-hooks 'post-command-hook)
            (should (= (length (romacs-list-select-tests--shown)) 1))
            (funcall (cadr view))
            (pcase-let ((`((,text . ,face)) (romacs-list-select-tests--shown)))
              (should (eq face 'romacs-list-row))
              (should (equal text (buffer-substring-no-properties (pos-bol) (1+ (pos-eol)))))))
        (kill-buffer)))))

;; Its rows come from a process, after the command that asked for them.
(ert-deftest romacs-list-select-shows-a-found-file-without-a-command ()
  (ert-with-temp-directory dir
    :suffix ""
    (write-region "" nil (expand-file-name "found" dir) nil 'silent)
    (save-window-excursion
      (delete-other-windows)
      (find-name-dired dir "found")
      (unwind-protect
          (let ((process (get-buffer-process (current-buffer))))
            (while (accept-process-output process))
            (romacs-list-select-tests--rows '("found" . romacs-list-row)))
        (kill-buffer)))))

(defun romacs-list-select-tests--press (key &optional count)
  "Run KEY's command with the argument COUNT, in a run of line motion."
  (let ((current-prefix-arg count) (last-command 'next-line) (this-command (key-binding (kbd key))))
    (call-interactively this-command)))

(ert-deftest romacs-list-select-line-motion-stays-on-the-rows ()
  "No key that moves or marks leaves the last row for the empty line after it."
  (ert-with-temp-directory dir
    :suffix ""
    (write-region "" nil (expand-file-name "last" dir) nil 'silent)
    (save-window-excursion
      (delete-other-windows)
      (dolist (view `((,(lambda () (dired dir)) ,#'dired-move-to-filename "m" "d" "u")
                      (,#'proced ,#'proced-pid-at-point "m" "u")
                      (,(lambda ()
                          (let ((bookmark-alist '(("one") ("two"))))
                            (switch-to-buffer (generate-new-buffer "*bookmarks*"))
                            (bookmark-bmenu-mode)
                            (bookmark-bmenu--revert)))
                       ,#'tabulated-list-get-id "m" "d" "u")
                      (,(lambda ()
                          (switch-to-buffer (generate-new-buffer "*packages*"))
                          (package-menu-mode)
                          (package-menu--generate nil '(ert seq)))
                       ,#'tabulated-list-get-id "i" "d" "u")
                      (,(lambda ()
                          (switch-to-buffer (generate-new-buffer "*tabulated*"))
                          (tabulated-list-mode)
                          (setq tabulated-list-format [("Name" 9 t)]
                                tabulated-list-groups '(("* One" (a ["a"]) (b ["bbb"])) ("* Two" (c ["ccc"]))))
                          (tabulated-list-print))
                       ,#'tabulated-list-get-id)))
        (funcall (car view))
        (unwind-protect
            (pcase-dolist (`(,key ,count) `(("n" nil) ("C-n" nil) ("<down>" nil) ("n" 9999) ("p" -9999)
                                            ,@(mapcar #'list (cddr view))))
              (goto-char (point-max))
              (romacs-list-select-tests--press "p")
              (let ((last (pos-bol)))
                (ert-info ((format "%s %s in %s" key count major-mode))
                  (should (funcall (cadr view)))
                  (when count (goto-char (point-min)))
                  (romacs-list-select-tests--press key count)
                  (should (= last (pos-bol)))))
              ;; One repeated until it fails has to end.
              (pcase-dolist (`(,key . ,end) `(("n" . end-of-buffer) ("p" . beginning-of-buffer)
                                              ,@(mapcar (lambda (key) (cons key 'end-of-buffer)) (cddr view))
                                              ,@(when (derived-mode-p 'dired-mode)
                                                  '((">" . end-of-buffer) ("<" . beginning-of-buffer)))
                                              ,@(when (cddr view) '(("DEL" . beginning-of-buffer)))))
                (goto-char (point-max))
                (forward-line -1)
                (ert-info ((format "%s in a macro in %s" key major-mode))
                  (should-error (execute-kbd-macro (kbd key) 999) :type end)))
              (goto-char (point-min))
              ;; A region takes the last row in from the line after it.
              (let ((transient-mark-mode t))
                (push-mark (point) t t)
                (romacs-list-select-tests--press "n" 9999)
                (should (eobp))
                (deactivate-mark)))
          (kill-buffer))))))

(ert-deftest romacs-list-select-a-run-of-marks-takes-files-one-by-one ()
  "In Dired `m' on a directory's last file went on to the next one's
heading, where another marked all of that directory."
  (ert-with-temp-directory dir
    :suffix ""
    (dolist (name '("a" "b" "c"))
      (make-directory (expand-file-name name dir))
      (write-region "" nil (expand-file-name (concat name "/1") dir) nil 'silent)
      (write-region "" nil (expand-file-name (concat name "/2") dir) nil 'silent))
    (save-window-excursion
      (let ((marked (lambda () (mapcar (lambda (file) (file-relative-name file dir)) (dired-get-marked-files nil 'marked)))))
        (with-current-buffer (dired dir "-lR")
          (unwind-protect
              (progn
                (dired-goto-subdir (expand-file-name "b" dir))
                (dired-hide-subdir 1)
                (goto-char (point-min))
                (dired-goto-file (expand-file-name "c" dir))
                (dolist (files '(("c") ("c" "a/1") ("c" "a/1" "a/2") ("c" "a/1" "a/2" "c/1")
                                 ("c" "a/1" "a/2" "c/1" "c/2") ("c" "a/1" "a/2" "c/1" "c/2")))
                  (romacs-list-select-tests--press "m")
                  (should (equal (funcall marked) files)))
                (should (equal (dired-get-filename t) "c/2"))
                (dired-unmark-all-marks)
                (dired-goto-subdir (expand-file-name "a" dir))
                (romacs-list-select-tests--press "m")
                (should (equal (funcall marked) '("a/1" "a/2")))
                ;; Up from the first file: no heading is marked, no directory unmarked.
                (dired-goto-file (expand-file-name "a" dir))
                (romacs-list-select-tests--press "d" -9)
                (should-not (save-excursion (goto-char (point-min)) (re-search-forward "^D" nil t)))
                (dotimes (_ 3) (romacs-list-select-tests--press "DEL"))
                (should (equal (dired-get-filename t) "a"))
                (should (equal (funcall marked) '("a/1" "a/2"))))
            (kill-buffer)))))))

(ert-deftest romacs-list-select-hidden-cursor-crosses-dired-subdirectory ()
  (ert-with-temp-directory dir
    :suffix ""
    (let ((sub (expand-file-name "sub" dir)))
      (make-directory sub)
      (write-region "" nil (expand-file-name "one" sub) nil 'silent)
      (save-window-excursion
        (dired dir "-l")
        (unwind-protect
            (progn
              (setq-local cursor-type nil)
              (dired-insert-subdir sub)
              (goto-char (point-max))
              (cl-loop repeat (count-lines (point-min) (point-max))
                       do (execute-kbd-macro (kbd "C-p"))
                       until (equal (dired-get-filename nil t) sub))
              (should (equal (dired-get-filename nil t) sub)))
          (kill-buffer))))))

(ert-deftest romacs-list-select-hidden-cursor-crosses-compiler-output ()
  (require 'compile)
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (compilation-mode)
      (setq-local cursor-type nil)
      (let ((inhibit-read-only t))
        (insert "main.c:3: error: first\nChecking sources\nCompiling\nlib.c:5: error: second\n")
        (compilation--ensure-parse (point-max)))
      (goto-char (point-min))
      (execute-kbd-macro (kbd "<down> <down> <down>"))
      (romacs-list-select-tests--rows '("second" . romacs-list-row)))))

(ert-deftest romacs-list-select-only-result-lines ()
  (require 'grep)
  (require 'xref)
  (save-window-excursion
    (dolist (mode '(compilation-mode grep-mode xref--xref-buffer-mode))
      (with-temp-buffer
        (switch-to-buffer (current-buffer))
        (funcall mode)
        (let ((inhibit-read-only t))
          (if (eq mode 'xref--xref-buffer-mode)
              (xref--insert-xrefs (list (list "main.c" (xref-make "hit" (xref-make-file-location "main.c" 3 0)))))
            (insert "Checking sources\nmain.c:3:hit\n")
            (compilation--ensure-parse (point-max))))
        (goto-char (point-min))
        (run-hooks 'post-command-hook)
        (romacs-list-select-tests--rows)
        (forward-line)
        (run-hooks 'post-command-hook)
        (romacs-list-select-tests--rows '("hit" . romacs-list-row))
        (when (memq mode '(grep-mode xref--xref-buffer-mode))
          (should-not (overlay-get romacs-list--selection-ov 'face)))
        (dolist (arg '(1 -1))
          (hl-line-mode arg)
          (run-hooks 'post-command-hook)
          (romacs-list-select-tests--rows))))))

(ert-deftest romacs-list-result-gaps-stay-in-the-view ()
  (require 'grep)
  (require 'xref)
  (let (kill-ring kill-ring-yank-pointer interprogram-cut-function interprogram-paste-function)
    (dolist (mode '(grep-mode xref--xref-buffer-mode occur-mode))
      (with-temp-buffer
        (funcall mode)
        (let ((inhibit-read-only t))
          (pcase mode
            ('grep-mode (insert "main.c:3:hit\n") (compilation--ensure-parse (point-max)))
            ('xref--xref-buffer-mode
             (xref--insert-xrefs (list (list "main.c" (xref-make "hit" (xref-make-file-location "main.c" 3 0))))))
            ('occur-mode
             (let ((out (current-buffer)))
               (with-temp-buffer (insert "\n\nhit\n") (occur-engine "hit" (list (current-buffer)) out 0 nil nil nil 'match t))))))
        (goto-char (point-min))
        (search-forward "3:")
        (should (equal ": " (get-char-property (1- (point)) 'display)))
        (kill-ring-save (- (point) 2) (pos-eol))
        (with-temp-buffer
          (yank)
          (should (equal (buffer-string) "3:hit"))
          (should-not (get-char-property 2 'display)))))))

(ert-deftest romacs-list-select-whole-frame-without-header ()
  (require 'debug)
  (save-window-excursion
    (dolist (mode '(backtrace-mode debugger-mode))
      (with-temp-buffer
        (switch-to-buffer (current-buffer))
        (funcall mode)
        (let ((inhibit-read-only t))
          (insert "Debugger entered\n" (propertize "  check(\n    arg)\n" 'backtrace-index 0)
                  (propertize "  caller()\n" 'backtrace-index 1)))
        (goto-char (point-min))
        (run-hooks 'post-command-hook)
        (romacs-list-select-tests--rows)
        (forward-line 2)
        (run-hooks 'post-command-hook)
        (should (equal (romacs-list-select-tests--shown) '(("  check(\n    arg)\n" . romacs-list-row))))))))

;;; romacs-list-select-tests.el ends here
