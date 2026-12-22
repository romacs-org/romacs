;;; warm-restart-handler.el --- Desktop handler invocation for warm-restart  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Invokes a major mode's `desktop-buffer-mode-handlers' function under
;; the dynamic desktop bindings a handler expects, with an explicit
;; opt-out (`warm-restart-handler-skipped') so a handler can decline to
;; restore a stale buffer without triggering plain-text rescue.

;;; Code:

(require 'cl-lib)
(require 'desktop)

(defvar desktop-buffer-file-name)
(defvar desktop-buffer-name)
(defvar desktop-buffer-major-mode)
(defvar desktop-buffer-minor-modes)
(defvar desktop-buffer-point)
(defvar desktop-buffer-mark)
(defvar desktop-buffer-read-only)
(defvar desktop-buffer-misc)
(defvar desktop-buffer-locals)
(defvar desktop-dirname)
(defvar desktop-buffer-ok-count)
(defvar desktop-buffer-fail-count)

(defvar warm-restart-handler-skipped nil
  "Bound to `armed' while `warm-restart--call-desktop-handler' runs.
A desktop restore handler may set this to t (only when `eq' to `armed')
and return nil to decline restoring a buffer without error or rescue.")

(defun warm-restart--windows ()
  "Every frame's windows, each as (WINDOW BUFFER START POINT DEDICATED)."
  (cl-loop for frame in (frame-list)
           nconc (mapcar (lambda (window)
                           (list window (window-buffer window) (window-start window) (window-point window)
                                 (window-dedicated-p window)))
                         (window-list frame 'never))))

(defun warm-restart--unshow-in (window before)
  "Give WINDOW back what BEFORE, its `warm-restart--windows' entry, says it
showed.  Without one it is new: delete it if it can be."
  (pcase before
    (`(,_ ,old ,start ,point ,dedicated)
     (unless (or (eq old (window-buffer window)) (not (buffer-live-p old)))
       (set-window-dedicated-p window nil)
       (set-window-buffer-start-and-point window old start point)
       (set-window-dedicated-p window dedicated)))
    (_ (pcase (window-deletable-p window)
         ('t (delete-window window))
         ('frame (delete-frame (window-frame window)))))))

(defun warm-restart--unshow (buffer before selected)
  "Take BUFFER, which a handler returned, out of the windows it was put in.
BEFORE is `warm-restart--windows' and SELECTED the selected window, both
from before the handler.  No other window is touched: the user may have
changed it while the handler waited."
  (let ((taken (eq (window-buffer) buffer)))
    (dolist (window (get-buffer-window-list buffer 'never t))
      (with-demoted-errors "Window of a restored buffer: %S"
        (warm-restart--unshow-in window (assq window before))))
    (when (and taken (window-live-p selected)) (select-window selected 'norecord))))

(defun warm-restart--call-desktop-handler (record dirname buffers)
  "Call RECORD's desktop handler with DIRNAME's bindings, returning its buffer.
Record an explicit decline in BUFFERS with a nil value for RECORD's id.
The user may already be working in the windows: a handler that shows its
buffer has it taken out of them (`warm-restart--unshow')."
  (let* ((mode (plist-get record :mode))
         (handler (or (cdr (assq mode desktop-buffer-mode-handlers))
                      (error "No desktop handler for %s" mode)))
         (desktop-buffer-file-name (plist-get record :file))
         (desktop-buffer-name (plist-get record :name))
         (desktop-buffer-major-mode mode)
         (desktop-buffer-minor-modes (plist-get record :minor-modes))
         (desktop-buffer-point (plist-get record :point))
         (desktop-buffer-mark (list (plist-get record :mark) (plist-get record :mark-active)))
         (desktop-buffer-read-only (plist-get record :read-only))
         (desktop-buffer-misc (plist-get record :misc))
         (desktop-buffer-locals (plist-get record :locals))
         (desktop-dirname dirname)
         (desktop-buffer-ok-count 0)
         (desktop-buffer-fail-count 0)
         (default-directory (plist-get record :directory))
         (warm-restart-handler-skipped 'armed)
         (before (warm-restart--windows)) (selected (selected-window))
         ;; No window configuration is held around the call: a turn that
         ;; holds one cannot wait aside, and a slow directory would stop
         ;; the editor.
         (buffer (save-current-buffer
                   (funcall handler desktop-buffer-file-name desktop-buffer-name desktop-buffer-misc))))
    (cond ((eq warm-restart-handler-skipped t) (puthash (plist-get record :id) nil buffers))
          ((buffer-live-p buffer) (warm-restart--unshow buffer before selected) buffer)
          (t (error "%s's handler made no buffer" mode)))))

(provide 'warm-restart-handler)
;;; warm-restart-handler.el ends here
