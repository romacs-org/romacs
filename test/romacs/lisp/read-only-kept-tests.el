;;; read-only-kept-tests.el --- Buffers stay read-only when filling them fails  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Commands that fill a read-only buffer.  A failure half way, an error or C-g,
;; must not leave the buffer open to typing.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'ibuffer)
(require 'find-dired)
(require 'finder)
(require 'info)
(require 'cmacexp)
(require 'reftex)
(require 'reftex-ref)
(require 'reftex-toc)
(require 'reftex-index)
(require 'tab-bar)

(defun read-only-kept-tests--state (buffer)
  "Whether BUFFER has text and is read-only."
  (with-current-buffer buffer (list (> (buffer-size) 0) buffer-read-only)))

(defun read-only-kept-tests--kill (buffer)
  "Kill BUFFER and its process."
  (when-let* ((process (get-buffer-process buffer))) (delete-process process))
  (kill-buffer buffer))

(defun read-only-kept-tests--check (buffer fails run)
  "RUN fills BUFFER, and leaves it read-only when function FAILS quits too."
  (save-window-excursion
    (unwind-protect
        (progn
          (cl-letf (((symbol-function fails) (lambda (&rest _) (signal 'quit nil))))
            (should (eq 'quit (condition-case nil (progn (funcall run) 'done) (quit 'quit)))))
          (should (equal (list buffer (read-only-kept-tests--state buffer)) (list buffer '(t t))))
          (read-only-kept-tests--kill buffer)
          (funcall run)
          (should (equal (list buffer (read-only-kept-tests--state buffer)) (list buffer '(t t)))))
      (when (get-buffer buffer) (read-only-kept-tests--kill buffer)))))

(ert-deftest read-only-kept-when-a-listing-fails ()
  (read-only-kept-tests--check "*Finder-package*" 'package--describe-add-library-links
                               (lambda () (finder-commentary "finder")))
  (let ((tab-bar-tabs-function (lambda (&rest _) '((tab (name . "one") (time . 2)) (tab (name . "two") (time . 1))))))
    (read-only-kept-tests--check
     (format " *Tabs*<%s>" (or (frame-parameter nil 'window-id) (frame-parameter nil 'name)))
     'tab-switcher-next-line #'tab-switcher-noselect))
  (cl-letf (((symbol-function 'c-macro-expansion) (lambda (&rest _) "int x;\n")))
    (read-only-kept-tests--check "*Macroexpansion*" 'c-macro-display-buffer
                                 (lambda () (with-temp-buffer (c-macro-expand (point) (point) nil)))))
  (read-only-kept-tests--check "*Find*" 'dired-insert-set-properties
                               (lambda () (with-temp-buffer (find-dired-with-command temporary-file-directory "true")))))

(ert-deftest read-only-kept-when-find-does-not-start-or-a-hook-opens-the-buffer ()
  (let ((find (lambda () (with-temp-buffer (find-dired-with-command temporary-file-directory "true"))))
        (dired-mode-hook (list (lambda () (read-only-mode -1)))))
    (save-window-excursion
      (unwind-protect
          (progn
            (let ((shell-file-name "/nonexistent/sh")) (should-error (funcall find)))
            (should (buffer-local-value 'buffer-read-only (get-buffer "*Find*")))
            (funcall find)
            (should (equal (read-only-kept-tests--state "*Find*") '(t t))))
        (when (get-buffer "*Find*") (read-only-kept-tests--kill "*Find*"))))))

(ert-deftest read-only-kept-when-the-ibuffer-question-fails ()
  (let (state)
    (cl-letf (((symbol-function 'ibuffer-columnize-and-insert-list) (lambda (&rest _) (insert "a") (signal 'quit nil))))
      (condition-case nil (ibuffer-confirm-operation-on "Kill" '("a" "b")) (quit nil)))
    (setq state (read-only-kept-tests--state "*Ibuffer confirmation*"))
    (kill-buffer "*Ibuffer confirmation*")
    (should (equal state '(t t)))))

(ert-deftest read-only-kept-when-a-virtual-info-node-fails ()
  (with-temp-buffer
    (Info-mode)
    (let ((Info-virtual-nodes `(("\\`Half\\'" (find-node . ,(lambda (&rest _) (insert "half") (signal 'quit nil)))))))
      (condition-case nil (Info-find-node-2 nil "Half" t) (quit nil)))
    (should (equal (read-only-kept-tests--state (current-buffer)) '(t t)))))

(ert-deftest read-only-kept-when-a-reftex-listing-fails ()
  (let* ((directory (make-temp-file "reftex" t)) (file (expand-file-name "a.tex" directory))
         (reftex-plug-into-AUCTeX nil) (reftex-display-copied-context-hook '(ignore)))
    (write-region "\\documentclass{article}\n\\usepackage{makeidx}\n\\makeindex\n\\begin{document}\n\\section{One}\n\\index{word}\n\\end{document}\n" nil file)
    (unwind-protect
        (with-current-buffer (find-file-noselect file)
          (save-window-excursion
            (switch-to-buffer (current-buffer))
            (reftex-mode 1)
            (dolist (run (list (cons "*toc*" #'reftex-toc)
                               (cons "*Index[" (lambda () (reftex-display-index "idx")))
                               (cons "*RefTeX Context Copy*"
                                     (lambda ()
                                       (with-temp-buffer
                                         (insert "one\rtwo\rthree") (setq buffer-invisibility-spec nil)
                                         (reftex-show-entry 5 8))))))
              (let ((reftex-display-copied-context-hook (list (lambda () (signal 'quit nil)))))
                (should (eq 'quit (condition-case nil
                                      (progn (save-window-excursion (save-current-buffer (funcall (cdr run)))) 'done)
                                    (quit 'quit)))))
              (let ((buffer (cl-find-if (lambda (b) (string-prefix-p (car run) (buffer-name b))) (buffer-list))))
                (should (equal (list (car run) (and buffer (read-only-kept-tests--state buffer))) (list (car run) '(t t))))
                (kill-buffer buffer)))
            (set-buffer-modified-p nil) (kill-buffer)))
      (delete-directory directory t))))

(provide 'read-only-kept-tests)
;;; read-only-kept-tests.el ends here
