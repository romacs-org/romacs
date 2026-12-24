;;; romacs-mail-address.el --- Complete recipients in a draft -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; `completion-at-point' in To, Cc and the like asks for a person of the mail
;; index, by name or address, and writes them in place of the entry at point.
;; The daemon answers while its prompt is open, so the draft never waits.

;;; Code:

(require 'subr-x)
(require 'mailabbrev)
(require 'romacs-mail-find)

(defconst romacs-mail-address--headers
  "^\\(?:Resent-\\)?\\(?:To\\|B?Cc\\|Reply-To\\|Mail-Followup-To\\|Mail-Copies-To\\):"
  "Headers whose entries are people one writes to.")

(defun romacs-mail-address-format (name address)
  "ADDRESS as a header entry, after NAME when it has one."
  (cond ((string-empty-p (or name "")) address)
        ((string-match-p "[][()<>@,;:\\\".]" name) (format "%S <%s>" name address))
        (t (format "%s <%s>" name address))))

;; A comma in double quotes is part of a name.
(defun romacs-mail-address--skip-entry ()
  "Move to the comma or line end that ends the entry at point."
  (while (progn (skip-chars-forward "^\",\n") (eq (char-after) ?\"))
    (forward-char)
    (skip-chars-forward "^\"\n")
    (unless (eolp) (forward-char))))

(defun romacs-mail-address--bounds ()
  "The entry at point in a recipient header, as (START . END), or nil."
  (let ((mail-abbrev-mode-regexp romacs-mail-address--headers)
        (case-fold-search t)
        (origin (point)))
    (save-excursion
      (when (and (mail-abbrev-in-expansion-header-p)
                 (progn (end-of-line)
                        (re-search-backward romacs-mail-address--headers nil t))
                 (<= (goto-char (match-end 0)) origin))
        (skip-chars-forward " \t\n" origin)
        (let ((start (point)))
          (romacs-mail-address--skip-entry)
          (while (< (point) origin)
            (forward-char)
            (skip-chars-forward " \t\n" origin)
            (setq start (point))
            (romacs-mail-address--skip-entry))
          (skip-chars-backward " \t" origin)
          (cons start (point)))))))

(defun romacs-mail-address--table (names)
  "A completion table over people's addresses, for a minibuffer.
NAMES, a hash table, is given the name of each address found."
  (let ((typed ""))
    (lambda (string pred action)
      (pcase action
        ('metadata
         `(metadata (category . romacs-mail-query)
                    (display-sort-function . identity)
                    (affixation-function
                     . ,(lambda (cands) (romacs-mail-find--people-rows cands names typed)))))
        (`(boundaries . ,_) nil)
        (_
         (setq typed (string-trim string))
         (let ((all (mapcar (lambda (person)
                              (let ((address (gethash "address" person)))
                                (puthash address (gethash "name" person) names)
                                address))
                            (romacs-mail-find--people typed (current-buffer)))))
           (pcase action
             ('nil (if (member string all) t string))
             ('t (if pred (seq-filter pred all) all))
             ('lambda (and (member string all) t)))))))))

(defun romacs-mail-address-read (prompt &optional initial)
  "Read a person of the mail index with PROMPT, INITIAL the text to start.
Return them as a header entry, or the text typed when it names nobody."
  (let* ((names (make-hash-table :test #'equal))
         (chosen (string-trim (completing-read prompt (romacs-mail-address--table names)
                                               nil nil initial t))))
    (romacs-mail-address-format (gethash chosen names) chosen)))

(defun romacs-mail-address--complete (start end)
  "Replace the entry between markers START and END with a person read.
A mail alias before point expands instead.  Return t: completion was done."
  (unless (expand-abbrev)
    (let ((entry (romacs-mail-address-read "Recipient: " (buffer-substring-no-properties start end))))
      (unless (string-empty-p entry)
        (goto-char start)
        (delete-region start end)
        (insert entry))))
  (set-marker start nil)
  (set-marker end nil)
  t)

(defun romacs-mail-address-at-point ()
  "Complete a recipient, for `completion-at-point-functions'.
The answer is a function: only a command that asks to complete opens the
prompt, never one that looks for a preview."
  (when-let* ((bounds (romacs-mail-address--bounds)))
    (lambda ()
      (romacs-mail-address--complete (copy-marker (car bounds)) (copy-marker (cdr bounds) t)))))

(provide 'romacs-mail-address)
;;; romacs-mail-address.el ends here
