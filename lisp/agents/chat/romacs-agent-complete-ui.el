;;; romacs-agent-complete-ui.el --- Completion above a floating draft  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Show a passive menu above the draft.  Only the composer takes input.

;;; Code:

(require 'romacs-agent-composer-slash)
(require 'romacs-agent-composer-tray)
(require 'completion-region)
(require 'romacs-agent-complete)
(declare-function romacs-agent-composer-refresh-foot "romacs-agent-composer" (chat))

(defvar-keymap romacs-agent-complete-ui-map
  :doc "User bindings over the shared card keys in a composer draft.")

(define-obsolete-function-alias 'romacs-agent-complete-ui-next #'romacs-capf-next "0.4.0")
(define-obsolete-function-alias 'romacs-agent-complete-ui-previous #'romacs-capf-previous "0.4.0")
(define-obsolete-function-alias 'romacs-agent-complete-ui-choose #'romacs-capf-accept "0.4.0")
(define-obsolete-function-alias 'romacs-agent-complete-ui-dismiss #'romacs-capf-cancel "0.4.0")
(define-obsolete-function-alias 'romacs-agent-complete-ui-press #'romacs-capf-mouse-press "0.4.0")
(define-obsolete-function-alias 'romacs-agent-complete-ui-release #'romacs-capf-mouse-choose "0.4.0")
(define-obsolete-function-alias 'romacs-agent-complete-ui-wheel #'romacs-capf-mouse-wheel "0.4.0")
(define-obsolete-variable-alias 'romacs-agent-complete-ui-mouse-map 'romacs-capf--mouse-map "0.4.0")

(defvar-local romacs-agent-complete-ui--stamp nil)
(defvar-local romacs-agent-complete-ui--dismissed nil)

(defvar-local romacs-agent-complete-ui--hint nil
  "The card binding shown in the foot, or `held' while Return waits.")

(defun romacs-agent-complete-ui--foot (hint)
  (unless (eq hint romacs-agent-complete-ui--hint)
    (setq romacs-agent-complete-ui--hint hint)
    (when (buffer-live-p romacs-agent-composer--chat)
      (romacs-agent-composer-refresh-foot romacs-agent-composer--chat))))

(defun romacs-agent-complete-ui--mode ()
  (when (and (not completion-in-region-mode) (memq this-command '(romacs-capf-cancel romacs-agent-complete-ui-dismiss)))
    (setq romacs-agent-complete-ui--dismissed t))
  (unless completion-in-region-mode (romacs-agent-complete-ui--foot nil)))

(defun romacs-agent-complete-ui--state ()
  (cons (buffer-chars-modified-tick) (point)))

(defun romacs-agent-complete-ui--submitted-p (row)
  "Whether ROW already names a complete submitted command at point."
  (let* ((name (car row)) (start (- (point) (length name))))
    (and (>= start (point-min)) (string-prefix-p "/" name)
         (or (romacs-agent-composer-slash-spec (substring name 1))
             (assoc (substring name 1) (bound-and-true-p romacs-agent-slash-commands)))
         (equal name (buffer-substring-no-properties start (point))))))

(defun romacs-agent-complete-ui-update ()
  "Refresh completion after typing or when candidates arrive asynchronously."
  (let* ((state (romacs-agent-complete-ui--state))
         (changed (not (equal state romacs-agent-complete-ui--stamp))))
    (when changed
      (setq romacs-agent-complete-ui--dismissed nil
            romacs-agent-complete-ui--stamp state))
    (let* ((token (and (not romacs-agent-complete-ui--dismissed)
                       (eq (window-buffer) (current-buffer))
                       (display-graphic-p) (not (use-region-p))
                       (romacs-agent-complete--token)))
           (rows (and token (romacs-agent-complete-candidates token))))
      (if (and token (if rows (not (romacs-agent-complete-ui--submitted-p (car rows)))
                       (completion-region-offering-p #'romacs-agent-complete-accept)))
          (completion-region-offer (car token) rows
                                   #'romacs-agent-complete-accept #'romacs-agent-composer-tray-top
                                   #'romacs-agent-complete-ui--foot romacs-agent-complete-ui-map
                                   #'romacs-agent-complete-ui-update)
        (when (completion-region-offering-p #'romacs-agent-complete-accept) (romacs-capf-cancel))))))

(defun romacs-agent-complete-ui--after-command ()
  (unless (equal romacs-agent-complete-ui--stamp (romacs-agent-complete-ui--state))
    (romacs-agent-complete-ui-update)))

(defun romacs-agent-complete-ui-setup ()
  "Offer draft choices on a trigger, before the region checks the new field."
  (add-hook 'completion-at-point-functions #'romacs-agent-complete-at-point nil t)
  (setq-local romacs-agent-complete-refresh-function #'romacs-agent-complete-ui-update)
  (add-hook 'completion-in-region-mode-hook #'romacs-agent-complete-ui--mode nil t)
  (add-hook 'post-command-hook #'romacs-agent-complete-ui--after-command -50 t))

(provide 'romacs-agent-complete-ui)
;;; romacs-agent-complete-ui.el ends here
