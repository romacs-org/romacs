;;; romacs-agent-log-foot.el --- The room a chat leaves its composer  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A floating composer covers the last rows of its chat's window.  The page
;; ends in one row as high as that: at its end, all above is clear of it.
;; The composer says how much it covers as it grows, shrinks and hides
;; (`romacs-input-session-cover-fn').  The text stays the same, only that
;; row's height does not, so a window that shows no end of it never moves.

;;; Code:

(require 'romacs-agent-log-core)

(defvar-local romacs-agent-log-foot--covered 0
  "The pixels the composer covers at the foot of this chat's window.")
;; The composer stays as a chat's mode starts anew.
(put 'romacs-agent-log-foot--covered 'permanent-local t)

(defun romacs-agent-log-foot-row ()
  "The row that ends a floating chat's page: what its composer covers, and
half a line clear of it."
  (if (zerop romacs-agent-log-foot--covered) " "
    (propertize " " 'display `(space :width (1) :height ,(+ 0.5 (/ (float romacs-agent-log-foot--covered) (frame-char-height)))))))

(defun romacs-agent-log-foot-show-end (window)
  "WINDOW at the chat's end, its composer, on its bottom line."
  (with-selected-window window
    (goto-char (point-max))
    (recenter -1)))

(defun romacs-agent-log-foot-cover (pixels)
  "The composer covers PIXELS of the current chat's window from now on.
A window at the chat's end stays there, point where it is."
  (unless (= pixels romacs-agent-log-foot--covered)
    (setq romacs-agent-log-foot--covered pixels)
    (when (and romacs-agent-log--floating romacs-agent-log--input (marker-position romacs-agent-log--input))
      (save-restriction
        (widen)
        (let ((ended (seq-filter (lambda (window) (pos-visible-in-window-p (point-max) window))
                                 (get-buffer-window-list nil nil t)))
              (row (romacs-agent-log-foot-row)))
          (romacs-agent-log--writing
            (put-text-property (1- (point-max)) (point-max) 'display (get-text-property 0 'display row)))
          (dolist (window ended)
            (let ((at (window-point window)))
              (romacs-agent-log-foot-show-end window)
              (set-window-point window at))))))))

(provide 'romacs-agent-log-foot)
;;; romacs-agent-log-foot.el ends here
