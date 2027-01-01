;;; romacs-editing.el --- Shared editor interaction policy -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Shared editor interaction policy.

;;; Code:

(defvar romacs-clipboard-last-text nil)

(defun romacs-clipboard-selection-value ()
  "Return new desktop text, falling back to the kill ring on clipboard errors.
Empty text is no text, as in `gui-selection-value'.  Nor is text read while
a kill was published: the kill is newer."
  (condition-case nil
      (let* ((before romacs-clipboard-last-text)
             (text (romacs--clipboard-text)))
        (when (equal text "") (setq text nil))
        (unless (or (not (eq before romacs-clipboard-last-text))
                    (equal text romacs-clipboard-last-text))
          (setq romacs-clipboard-last-text text)
          text))
    (error nil)))

(defun romacs-clipboard-select-text (text)
  "Publish TEXT when available; clipboard failure must not prevent an internal kill."
  (condition-case nil
      (progn (romacs--clipboard-set text)
             (setq romacs-clipboard-last-text text))
    (error nil)))

(setq transient-mark-mode t)
(defvar delete-selection-mode t)

(defun romacs--selection-action (command)
  "What COMMAND does to an eligible selection: t, `supersede' or nil."
  (when (and (symbolp command)
             (if (fboundp 'delete-selection--eligible-p)
                 (delete-selection--eligible-p)
               (and delete-selection-mode (use-region-p))))
    (car (memq (function-get command 'delete-selection) '(t supersede)))))

(defun romacs--delete-selection ()
  "Delete the selection.  Plain deletion never adds text to the kill ring."
  (let ((beg (region-beginning)))
    (when (and (minibufferp) (get-text-property beg 'read-only))
      (signal 'text-read-only '("Minibuffer prompt is read-only")))
    (delete-region beg (region-end))
    (deactivate-mark t)))

(defun romacs-selection-policy (command)
  "How COMMAND is to delete the selection itself: (TYPE DELETE), or nil.
The fallback for `delete-selection-policy' where its hook is not in use."
  (when (eq (romacs--selection-action command) t)
    (list t #'romacs--delete-selection)))

(defun romacs-delete-selection-before-command (command)
  "Apply COMMAND's selection policy, returning non-nil when it replaces the command.
Programmatic edits are unchanged.  In a byte buffer a command with the
`replaces-selection' property deletes the selection itself."
  (let ((action (romacs--selection-action command)))
    (when (and action
               (or enable-multibyte-characters
                   (eq action 'supersede)
                   (not (function-get command 'replaces-selection))))
      (let ((empty (= (region-beginning) (region-end))))
        (romacs--delete-selection)
        (and (eq action 'supersede) (not empty))))))

(put 'self-insert-command 'delete-selection t)
(put 'delete-char 'delete-selection 'supersede)
(put 'delete-backward-char 'delete-selection 'supersede)

;; Ctrl+i, Ctrl+m and Ctrl+[ are keys of their own on the GUI, the symbol
;; events `C-i', `C-m' and `C-[' (native.rs), where a terminal could send
;; only TAB, RET and ESC (ledger/divergences/VM2-GUI-KEYS).  Bound, each is
;; its own key: (keymap-set map "C-<m>" ...).  Unbound, `function-key-map'
;; makes it, with its other modifiers, the character a terminal sent, as it
;; makes `return' RET, so a binding of RET, TAB or ESC still answers it.
(defconst romacs-gui-control-keys '(?i ?m ?\[)
  "The characters whose Ctrl chord the GUI delivers as a symbol event.")

(defun romacs-gui-control-key-events ()
  "Each GUI control key with any other modifiers, as (EVENT . LEGACY):
EVENT the symbol the GUI delivers, LEGACY the character a terminal sent."
  (let ((labels '((alt . "A-") (control . "C-") (hyper . "H-")
                  (meta . "M-") (shift . "S-") (super . "s-")))
        (sets '(nil))
        (events nil))
    (dolist (modifier '(alt hyper meta shift super))
      (setq sets (append sets (mapcar (lambda (set) (cons modifier set)) sets))))
    (dolist (char romacs-gui-control-keys)
      (dolist (set sets)
        (let ((prefix (mapconcat (lambda (label)
                                   (if (memq (car label) (cons 'control set)) (cdr label) ""))
                                 labels "")))
          (push (cons (intern (concat prefix (string char)))
                      (event-convert-list (append set (list 'control char))))
                events))))
    (nreverse events)))

;; `read-char' reads each as its character (`ascii-character').
(dolist (pair (romacs-gui-control-key-events))
  (put (car pair) 'ascii-character (cdr pair))
  (define-key function-key-map (vector (car pair)) (vector (cdr pair))))
