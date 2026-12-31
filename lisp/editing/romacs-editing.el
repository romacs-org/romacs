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

(defun romacs-delete-selection-before-command (command)
  "Apply COMMAND's selection policy, returning non-nil when it replaces the command.
Plain deletion never adds text to the kill ring.  Programmatic edits are unchanged."
  (when (and (symbolp command)
             (if (fboundp 'delete-selection--eligible-p)
                 (delete-selection--eligible-p)
               (and delete-selection-mode (use-region-p))))
    (let ((action (get command 'delete-selection)))
      (when (memq action '(t supersede))
        (let ((beg (region-beginning)) (end (region-end)))
          (when (and (minibufferp) (get-text-property beg 'read-only))
            (signal 'text-read-only '("Minibuffer prompt is read-only")))
          (delete-region beg end)
          (deactivate-mark t)
          (and (eq action 'supersede) (/= beg end)))))))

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
