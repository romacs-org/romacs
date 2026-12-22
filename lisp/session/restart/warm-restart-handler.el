;;; warm-restart-handler.el --- Desktop handler invocation for warm-restart  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Invokes a major mode's `desktop-buffer-mode-handlers' function under
;; the dynamic desktop bindings a handler expects, with an explicit
;; opt-out (`warm-restart-handler-skipped') so a handler can decline to
;; restore a stale buffer without triggering plain-text rescue.

;;; Code:

(require 'desktop)
(require 'seq)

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
  "Every frame as (FRAME STATE . WINDOWS): its `window-state-get', and each
window as (WINDOW BUFFER START POINT)."
  (mapcar (lambda (frame)
            (cons frame
                  (cons (window-state-get (frame-root-window frame))
                        (mapcar (lambda (window)
                                  (list window (window-buffer window) (window-start window) (window-point window)))
                                (window-list frame 'never)))))
          (frame-list)))

(defun warm-restart--unshow-in (frame made state windows)
  "Take the buffers MADE says a handler made out of FRAME, which had STATE
and WINDOWS before it, or neither if it is new."
  (when-let* ((showing (seq-filter (lambda (window) (funcall made (window-buffer window))) (window-list frame 'never))))
    (if (seq-some (lambda (entry) (not (window-live-p (car entry)))) windows)
        ;; It deleted one of them too.
        (window-state-put state (frame-root-window frame) 'safe)
      (dolist (window showing)
        (pcase (assq window windows)
          (`(,_ ,before ,start ,point)
           (when (and (buffer-live-p before) (not (eq before (window-buffer window))))
             (set-window-buffer-start-and-point window before start point)))
          (_ (pcase (window-deletable-p window)
               ('t (delete-window window))
               ('frame (delete-frame frame)))))))))

(defun warm-restart--unshow (made before selected)
  "Undo in each frame the showing of the buffers MADE says a handler made.
BEFORE is `warm-restart--windows', and SELECTED the selected window, from
before it.  A frame that shows none of them is as the user left it."
  (let ((taken (funcall made (window-buffer))) (frame (window-frame selected)))
    (dolist (each (frame-list))
      (pcase-let ((`(,state . ,windows) (alist-get each before)))
        (warm-restart--unshow-in each made state windows)))
    (cond ((not taken))
          ((window-live-p selected) (select-window selected 'norecord))
          ((frame-live-p frame) (select-window (frame-selected-window frame) 'norecord)))))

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
         (live (buffer-list)) (before (warm-restart--windows)) (selected (selected-window))
         (buffer nil))
    ;; Undone after the call, not wrapped around it: a turn holding a
    ;; window configuration cannot wait aside, and a slow directory would
    ;; stop the editor.
    (unwind-protect
        (setq buffer (save-current-buffer
                       (funcall handler desktop-buffer-file-name desktop-buffer-name desktop-buffer-misc)))
      (warm-restart--unshow (lambda (shown) (or (eq shown buffer) (not (memq shown live)))) before selected))
    (cond ((eq warm-restart-handler-skipped t) (puthash (plist-get record :id) nil buffers))
          ((buffer-live-p buffer) buffer)
          (t (error "%s's handler made no buffer" mode)))))

(provide 'warm-restart-handler)
;;; warm-restart-handler.el ends here
