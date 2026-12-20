;;; romacs-install-command.el --- GUI command installation -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; GUI command installation for Romacs.

;;; Code:
(defun romacs-gui-install-command (key definition)
  "Install a zero-argument interactive DEFINITION on an unoccupied KEY.
DEFINITION is a quoted defun named romacs-gui- followed by a nonempty suffix.
KEY is a nonempty vector of character codes; prefix maps must already exist.
Existing bindings are never replaced, except an identical command symbol.
This is a temporary GUI adapter, not GNU command loading."
  (let ((name (car (cdr definition)))
        (args (car (cdr (cdr definition))))
        (body (cdr (cdr (cdr definition))))
        (map (current-global-map))
        (index 0))
    (unless (and (eq (car definition) 'defun)
                 (symbolp name)
                 (> (length (symbol-name name)) 11)
                 (equal (substring (symbol-name name) 0 11) "romacs-gui-")
                 (null args))
      (error "GUI command requires a romacs-gui- named zero-argument defun"))
    (when (stringp (car body)) (setq body (cdr body)))
    (unless (equal (car body) '(interactive))
      (error "GUI command requires (interactive) without arguments"))
    (unless (and (vectorp key) (> (length key) 0))
      (error "GUI command key requires a nonempty character vector"))
    (while (< index (length key))
      (unless (and (integerp (aref key index))
                   (>= (aref key index) 0)
                   (<= (aref key index) 4194303))
        (error "GUI command key requires character codes"))
      (setq index (+ index 1))
      (when (< index (length key))
        (unless (keymapp (lookup-key map (substring key 0 index)))
          (error "GUI command key prefix must already be a keymap"))))
    (let ((old (lookup-key map key)))
      (unless (or (null old) (eq old name))
        (error "GUI command key already has a binding")))
    (eval definition)
    (put name (intern "#:interactive") '(nil))
    (define-key map key name)
    name))

(defvar romacs-gui--before-loadup nil)
(defun romacs-gui--bind-journey-keys (specs after-loadup)
  "Bind each (KEY GNU ROMACS) in SPECS in the global map.
When AFTER-LOADUP is non-nil, bind GNU if loadup redefined it compared to
`romacs-gui--before-loadup', else ROMACS.  Return a string of \"1\"/\"0\"
flags recording which entries took GNU's command."
  (let ((map (current-global-map)) (bits ""))
    (while specs
      (let* ((spec (car specs))
             (key (car spec))
             (gnu (car (cdr spec)))
             (romacs (car (cdr (cdr spec))))
             (defined (and after-loadup
                           (fboundp gnu)
                           (not (eq (symbol-function gnu)
                                    (cdr (assq gnu romacs-gui--before-loadup)))))))
        (define-key map key (if defined gnu romacs))
        (when after-loadup
          (setq bits (concat bits (if defined "1" "0")))))
      (setq specs (cdr specs)))
    bits))

(defvar romacs-gui-visit-errors nil
  "Failed visits as (FILE . ERROR) pairs, most recent first.")

(defun romacs-gui--visit-error (file err)
  "Record ERR visiting FILE in *romacs visit errors*, made current."
  (setq romacs-gui-visit-errors (cons (cons file err) romacs-gui-visit-errors))
  (set-buffer (get-buffer-create "*romacs visit errors*"))
  (goto-char (point-max))
  (insert (format "romacs could not visit %s:\n  %S\n" file err))
  (current-buffer))
