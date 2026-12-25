;;; romacs-manual.el --- The Romacs manual, for people and agents  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; One manual, etc/manual.org, read two ways: `romacs-manual' shows it,
;; and `romacs-manual-answer' gives an agent a section by its title (the
;; MCP tool romacs_help).  The text names commands and options in ~tildes~
;; and never their keys: `romacs-manual--with-keys' adds the key each
;; command has now.  help.el, which binds the commands, autoloads them.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-key-hint)

(defvar org-hide-emphasis-markers)
(declare-function evil-local-mode "evil-core" (&optional arg))
(declare-function org-fold-show-all "org-fold" (&optional types))

(defconst romacs-manual--symbol "~\\([^~ \t\n]+\\)~"
  "A command or option as the manual names it.")

;;;; Sections: pure text

(defun romacs-manual--sections (text)
  "The sections of Org TEXT, each (TITLE . BODY), in order.
A section ends where the next heading starts, at any level."
  (cl-loop for part in (cdr (split-string (concat "\n" text) "\n\\*+ "))
           for end = (or (string-search "\n" part) (length part))
           collect (cons (substring part 0 end) (string-trim (substring part end)))))

;;;; What the machine adds

(defun romacs-manual--text (&optional file)
  "The manual as it is written, or etc/FILE."
  (with-temp-buffer
    (insert-file-contents (expand-file-name (or file "manual.org") data-directory))
    (buffer-string)))

(defun romacs-manual-titles (&optional text)
  "The titles of the main sections of the manual, whose TEXT is read if nil."
  (let ((text (or text (romacs-manual--text))) (start 0))
    (cl-loop while (string-match "^\\* \\(.+\\)$" text start)
             do (setq start (match-end 0)) collect (match-string 1 text))))

(defun romacs-manual--about (body)
  "The first sentence of BODY, a section, as plain text."
  (let ((line (replace-regexp-in-string "=\\([^=]+\\)=\\|~\\([^~ ]+\\)~" "\\1\\2" (string-replace "\n" " " body))))
    (substring line 0 (string-match-p "\\.\\(?: \\|\\'\\)" line))))

(defun romacs-manual-contents ()
  "What there is to read of Romacs's own: the tutorial, then the manual's
main sections, each (TITLE . ABOUT), ABOUT a sentence."
  (let* ((text (romacs-manual--text)) (sections (romacs-manual--sections text)))
    (cons '("Tutorial" . "Learn the everyday keys by using them")
          (mapcar (lambda (title) (cons title (romacs-manual--about (cdr (assoc title sections)))))
                  (romacs-manual-titles text)))))

(defun romacs-manual--by-name (name)
  "What the reader types to run command NAME by its name."
  (concat (key-description (romacs-key-hint-key 'execute-extended-command)) " " name))

(defun romacs-manual--command (name)
  "How the reader runs command NAME: its key, or by name."
  (if-let* ((key (romacs-key-hint-key (intern name))))
      (format "=%s= (~%s~)" (key-description key) name)
    (format "=%s=" (romacs-manual--by-name name))))

(defun romacs-manual--in-plain-buffer (function)
  "Call FUNCTION where keys are those of a plain buffer.
They are the reader's editing style's, whichever buffer is current."
  (with-temp-buffer
    (when (bound-and-true-p evil-mode) (evil-local-mode 1))
    (funcall function)))

(defun romacs-manual--with-keys (text)
  "TEXT with each command it names shown with the key that runs it."
  (romacs-manual--in-plain-buffer
   (lambda ()
     (replace-regexp-in-string
      romacs-manual--symbol
      (lambda (match)
        (let ((name (substring match 1 -1)))
          (if (commandp (intern-soft name)) (romacs-manual--command name) match)))
      text t t))))

(defun romacs-manual-answer (title)
  "The manual's sections with TITLE in their heading, with current keys.
When there is none, the headings."
  (let* ((case-fold-search t)
         (sections (romacs-manual--sections (romacs-manual--text)))
         (found (seq-filter (lambda (section)
                              (string-match-p (regexp-quote title) (car section)))
                            sections)))
    (if found
        (mapconcat (lambda (section)
                     (format "* %s\n%s" (car section) (romacs-manual--with-keys (cdr section))))
                   found "\n\n")
      (format "No section %S. The manual has: %s."
              title (mapconcat #'car sections ", ")))))

;;;; Reading it

(defun romacs-manual--fill ()
  "Fill the current buffer with the manual, read-only in Org."
  (let ((inhibit-read-only t))
    (erase-buffer)
    (insert (romacs-manual--with-keys (romacs-manual--text))))
  ;; Before the mode's hooks: Flyspell leaves a read-only buffer alone.
  (setq buffer-read-only t)
  (org-mode)
  (setq-local org-hide-emphasis-markers t)
  (font-lock-flush)
  (org-fold-show-all)
  (set-buffer-modified-p nil)
  (view-mode 1))

(defun romacs-manual (&optional section)
  "Read the Romacs manual, from the top or from SECTION, a heading's text.
Each command is shown with the key that runs it now."
  (interactive)
  (pop-to-buffer (get-buffer-create "*Romacs manual*"))
  (romacs-manual--fill)
  (goto-char (point-min))
  (when (and section (re-search-forward (format "^\\*+ %s$" (regexp-quote section)) nil t))
    (forward-line 0)
    (recenter 0)))

(provide 'romacs-manual)
;;; romacs-manual.el ends here
