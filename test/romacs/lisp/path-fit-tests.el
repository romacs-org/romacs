;;; path-fit-tests.el --- Long paths in lists, in their window  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'bookmark)
(require 'cl-lib)
(require 'ert)
(require 'ibuffer)

(defconst path-fit-tests--path "/srv/αρχεία/日本/a/very/long/directory/of/many/parts/the_module_itself.txt")

(defun path-fit-tests--drawn ()
  "Point's line as it is drawn, its strings in place of its text."
  (let ((at (pos-bol)) (end (pos-eol)) (pieces nil))
    (while (< at end)
      (let ((next (next-single-char-property-change at 'display nil end)) (shown (get-char-property at 'display)))
        (push (if (stringp shown) shown (buffer-substring-no-properties at next)) pieces)
        (setq at next)))
    (string-join (nreverse pieces))))

(defun path-fit-tests--check (columns)
  "Check point's row, whose text ends with the path, as drawn in COLUMNS."
  (cl-letf (((symbol-function 'romacs-fit-columns) (lambda () columns)))
    (romacs-fit--again)
    (jit-lock-fontify-now)
    (let ((row (path-fit-tests--drawn)) (copied (filter-buffer-substring (pos-bol) (pos-eol))))
      (ert-info ((format "%s in %d: %s" major-mode columns row))
        (should (<= (string-width row) columns))
        (should (string-suffix-p (if (>= columns 75) "/the_module_itself.txt" "itself.txt") row))
        (should (eq (> columns 150) (string-suffix-p path-fit-tests--path row)))
        ;; Copied and searched, it is whole.
        (should (string-suffix-p path-fit-tests--path copied))
        (should-not (text-property-not-all 0 (length copied) 'display nil copied))))))

(ert-deftest path-fit-bookmarks-keep-url-passwords-out-of-view ()
  (let* ((url "https://demo:invented@example.invalid/page")
         (bookmark-alist (list (list url (cons 'location url))))
         (bookmark-bmenu-toggle-filenames t))
    (with-temp-buffer
      (bookmark-bmenu-mode)
      (bookmark-bmenu--revert)
      (should (string-search "example.invalid/page" (buffer-string)))
      (should-not (string-search "invented" (buffer-string)))
      (should (equal (bookmark-bmenu-bookmark) url)))))

(ert-deftest path-fit-shows-the-name-at-the-end-of-a-long-path ()
  "In a list drawn for any width, again in another, and drawn anew."
  (let ((bookmark-alist `(("one" (filename . ,path-fit-tests--path))))
        (file (generate-new-buffer "one")) (bookmark-bmenu-toggle-filenames t))
    (unwind-protect
        (save-window-excursion
          (with-current-buffer file (setq buffer-file-name path-fit-tests--path))
          (dolist (view `((,(lambda ()
                              (switch-to-buffer (generate-new-buffer "*bookmarks*"))
                              (bookmark-bmenu-mode)
                              (bookmark-bmenu--revert))
                           . ,#'tabulated-list-print)
                          (,(lambda ()
                              (ibuffer nil "*path-fit*" '((filename . "the_module_itself")))
                              (goto-char (point-min))
                              (ibuffer-jump-to-buffer (buffer-name file)))
                           . ,(lambda () (ibuffer-mark-forward (point) (point) 1) (ibuffer-jump-to-buffer (buffer-name file))))))
            (funcall (car view))
            (unwind-protect
                (progn
                  (dolist (columns '(200 80 70 200 75)) (path-fit-tests--check columns))
                  (funcall (cdr view))
                  (path-fit-tests--check 75)
                  ;; Where lines wrap it is drawn whole.
                  (dolist (wrap (list #'visual-line-mode (lambda () (toggle-truncate-lines -1) (revert-buffer))))
                    (setq truncate-lines t)
                    (path-fit-tests--check 200)
                    (path-fit-tests--check 75)
                    (funcall wrap)
                    (jit-lock-fontify-now)
                    (should (string-suffix-p path-fit-tests--path (path-fit-tests--drawn)))
                    (visual-line-mode -1)))
              (kill-buffer))))
      (with-current-buffer file (setq buffer-file-name nil) (set-buffer-modified-p nil))
      (kill-buffer file))))

(ert-deftest bookmark-list-shows-types-once-a-bookmark-has-one ()
  "A search that finds none with a type moves no column."
  (put 'path-fit-tests--jump 'bookmark-handler-type "Test")
  (let ((plain '("one" (filename . "/a"))) (typed '("two" (filename . "/b") (handler . path-fit-tests--jump)))
        (all (default-toplevel-value 'bookmark-alist))
        (names (lambda () (mapcar #'car (append tabulated-list-format nil)))))
    (unwind-protect
        (with-temp-buffer
          (cl-letf (((symbol-function 'path-fit-tests--jump) #'ignore))
            (let ((bookmark-alist (list plain)))
              (bookmark-bmenu-mode)
              (bookmark-bmenu--revert)
              (should (equal (funcall names) '("" "Bookmark Name" "File"))))
            (set-default-toplevel-value 'bookmark-alist (list plain typed))
            (bookmark-bmenu--revert)
            (should (equal (funcall names) '("" "Bookmark Name" "Type" "File")))
            (goto-char (point-min))
            (should (re-search-forward "two +Test +/b$" nil t))
            (let ((bookmark-alist (list plain))) (bookmark-bmenu--revert))
            (should (equal (funcall names) '("" "Bookmark Name" "Type" "File")))
            ;; The list may be sorted by it when the last one goes.
            (set-default-toplevel-value 'bookmark-alist (list plain))
            (let ((bookmark-sort-flag 'by-name))
              (setq tabulated-list-sort-key '("Type" . nil))
              (bookmark-bmenu--revert))
            (should (equal (funcall names) '("" "Bookmark Name" "File")))
            (goto-char (point-min))
            (should (re-search-forward "one +/a$" nil t))
            (let ((bookmark-bmenu-toggle-filenames nil)) (bookmark-bmenu--revert))
            (should (equal (funcall names) '("" "Bookmark Name")))))
      (set-default-toplevel-value 'bookmark-alist all))))

;;; path-fit-tests.el ends here
