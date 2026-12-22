;;; romacs-buffer-switch.el --- Buffer selection -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Buffer selection for Romacs over window.el's, with a previous-buffer
;; default and per-buffer point.

;;; Code:
(declare-function window--switch-to-buffer-interactive "window" (&optional default-function))
(declare-function window--switch-to-buffer "window" (buffer-or-name norecord force-same-window))
(declare-function pop-to-buffer-same-window "window" (buffer &optional norecord))

(defvar romacs-buffer--previous nil)

(defun romacs-buffer--select (display target norecord &rest args)
  "Call DISPLAY on TARGET with NORECORD and ARGS.
NORECORD preserves the previous-buffer default.  Keep TARGET's buffer point
if it appears in the selected window."
  (let* ((old (window-buffer))
         (buffer (get-buffer target))
         (position (and buffer (with-current-buffer buffer (point-marker)))))
    (unwind-protect
        (let ((result (apply display target norecord args)))
          (when (eq result (window-buffer))
            (unless (or norecord (eq old result))
              (setq romacs-buffer--previous old))
            (when (and position (eq (marker-buffer position) result))
              (set-window-point (selected-window) position)))
          result)
      (when position
        (set-marker position nil)))))

(defun romacs-select-buffer (buffer &optional norecord)
  "Display live BUFFER, preferring the selected window and keeping its point.
NORECORD preserves the previous-buffer default and buffer list ordering."
  (unless (buffer-live-p buffer)
    (signal 'error (list "Cannot select a dead buffer" buffer)))
  (romacs-buffer--select #'pop-to-buffer-same-window buffer norecord))

(defun romacs-buffer-default ()
  "Return the last live displayed buffer, or another ordinary live buffer."
  (if (and (buffer-live-p romacs-buffer--previous)
           (not (eq romacs-buffer--previous (current-buffer))))
      romacs-buffer--previous
    (let ((buffers (buffer-list)) (found nil))
      (while (and buffers (not found))
        (let ((buffer (car buffers)))
          (when (and (not (eq buffer (current-buffer)))
                     (not (equal (substring (buffer-name buffer) 0 1) " ")))
            (setq found buffer)))
        (setq buffers (cdr buffers)))
      (or found (current-buffer)))))

(defun switch-to-buffer (buffer-or-name &optional norecord force-same-window)
  "Display BUFFER-OR-NAME, creating a named buffer if needed.
Nil selects the previous live buffer.  NORECORD preserves the previous-buffer
default.  If FORCE-SAME-WINDOW is non-nil, require the selected window unless
display actions apply.  Interactively, respect
`switch-to-buffer-in-dedicated-window'."
  (interactive (window--switch-to-buffer-interactive #'romacs-buffer-default))
  (romacs-buffer--select #'window--switch-to-buffer
                         (or buffer-or-name (romacs-buffer-default))
                         norecord force-same-window))

(provide 'romacs-buffer-switch)

;;; romacs-buffer-switch.el ends here
