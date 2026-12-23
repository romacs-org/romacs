;;; romacs-tutorial.el --- Learn the keys by using them  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `romacs-tutorial' shows etc/tutorial.org as a buffer to practise in.
;; Like the manual, the text names commands and the reader sees the keys
;; that run them now.  A section tagged :emacs: or :vim: is only for
;; readers with that editing style.  help.el autoloads the command.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-manual)

(defconst romacs-tutorial--markup "~\\([^~ \t\n]+\\)~\\|=\\([^=\n]+\\)="
  "A command (group 1) or literal text (group 2) in the tutorial.")

(defun romacs-tutorial--sections (text style)
  "The sections of TEXT for a reader of STYLE, \"emacs\" or \"vim\".
Each is (TITLE . BODY), its TITLE without the tag."
  (cl-loop for (heading . body) in (romacs-manual--sections text)
           for tagged = (string-match " :\\([a-z]+\\):\\'" heading)
           when (or (not tagged) (equal (match-string 1 heading) style))
           collect (cons (substring heading 0 tagged) body)))

(defun romacs-tutorial--key (match)
  "The key or text that MATCH, a piece of `romacs-tutorial--markup', shows."
  (let* ((name (substring match 1 -1))
         (key (and (eq (aref match 0) ?~) (romacs-key-hint-key (intern name)))))
    (propertize (cond (key (key-description key))
                      ((eq (aref match 0) ?~) (romacs-manual--by-name name))
                      (t name))
                'face 'help-key-binding 'rear-nonsticky t)))

(defun romacs-tutorial--in-key-p ()
  "Whether point is inside a key, as between the two of C-c C-c."
  (and (get-text-property (point) 'face)
       (get-text-property (max (point-min) (1- (point))) 'face)))

(defun romacs-tutorial--insert (sections)
  "Insert SECTIONS with their keys shown and their paragraphs filled."
  (let ((adaptive-fill-mode nil) (fill-column 76) (sentence-end-double-space nil)
        (fill-nobreak-predicate '(romacs-tutorial--in-key-p)))
    (pcase-dolist (`(,title . ,body) sections)
      (insert (propertize title 'face '(:inherit bold :height 1.3) 'rear-nonsticky t) "\n\n")
      (let ((start (point)))
        (insert (romacs-manual--in-plain-buffer
                 (lambda () (replace-regexp-in-string romacs-tutorial--markup #'romacs-tutorial--key body t t)))
                "\n\n\n")
        (fill-region start (point))))))

(defun romacs-tutorial--fill ()
  "Fill the current buffer with a fresh tutorial."
  (erase-buffer)
  (fundamental-mode)
  (romacs-tutorial--insert
   (romacs-tutorial--sections (romacs-manual--text "tutorial.org")
                              (if (bound-and-true-p evil-mode) "vim" "emacs")))
  (goto-char (point-min))
  ;; Undo is one of the lessons: it must not take back the text itself.
  (setq buffer-undo-list nil)
  (set-buffer-modified-p nil))

(defun romacs-tutorial (&optional restart)
  "Learn the keys of Romacs by using them on a practice text.
Return to the tutorial where you left it; with a prefix argument,
RESTART it."
  (interactive "P")
  (let ((buffer (get-buffer "*Romacs tutorial*")))
    (pop-to-buffer-same-window (or buffer (get-buffer-create "*Romacs tutorial*")))
    (when (or restart (not buffer)) (romacs-tutorial--fill))))

(provide 'romacs-tutorial)
;;; romacs-tutorial.el ends here
