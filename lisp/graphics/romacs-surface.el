;;; romacs-surface.el --- A buffer that is one surface -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; `romacs-surface-view-mode', the mode of a buffer that is one surface: a
;; GPU texture drawn in the buffer through a (surface :id ID :width W
;; :height H) display property.  Video players and other viewers derive
;; from it; `romacs-surface-view-toggle-fullscreen' gives the surface the
;; whole frame.
;;
;; doc/external-surfaces.org describes the surfaces and the commands that
;; make them.

;;; Code:

(defvar romacs-pane-header)

(defconst romacs-surface-view--chrome
  '(header-line-format mode-line-format romacs-pane-header)
  "The buffer's chrome fullscreen hides: each nil while it lasts.")

(defvar-local romacs-surface-view--fullscreen nil
  "While fullscreen, what to restore, else nil.
A list (WINDOW-CONFIGURATION FRAME FULLSCREEN LOCALS): the frame's
windows and `fullscreen' parameter before, and LOCALS, each of
`romacs-surface-view--chrome' as (VARIABLE . VALUE) when it had a
local value, else VARIABLE alone.")

(defvar-keymap romacs-surface-view-mode-map
  :doc "Keymap for `romacs-surface-view-mode'."
  :parent special-mode-map
  "f" #'romacs-surface-view-toggle-fullscreen
  "<down-mouse-1>" #'romacs-surface-view-select-window
  "<mouse-1>" #'ignore
  "<drag-mouse-1>" #'ignore)

;;;###autoload
(define-derived-mode romacs-surface-view-mode special-mode "Surface"
  "Major mode for a buffer that shows a surface and little else.
The cursor, fringes, scroll bars and line numbers are hidden, and lines
are truncated and never scrolled sideways, so a surface (a game, a
player, a viewer) stays where it is drawn.  A press of the first button
only selects its window: no region drag tracks it, so a surface's
handler may capture the pointer on `down' (see
`romacs-surface-pointer-function').  Modes for such buffers derive from
it; `romacs-surface-view-toggle-fullscreen' gives the surface the whole
frame, and killing the buffer or changing its mode puts the frame back.

\\{romacs-surface-view-mode-map}"
  (setq-local cursor-type nil
              cursor-in-non-selected-windows nil
              truncate-lines t
              auto-hscroll-mode nil
              make-cursor-line-fully-visible nil
              scroll-margin 0
              left-fringe-width 0
              right-fringe-width 0
              vertical-scroll-bar nil
              horizontal-scroll-bar nil
              display-line-numbers nil)
  (add-hook 'kill-buffer-hook #'romacs-surface-view--unwind nil t)
  (add-hook 'change-major-mode-hook #'romacs-surface-view--unwind nil t))

(defun romacs-surface-view-select-window (event)
  "Select the window EVENT, a press, is in.
Bound to `down-mouse-1' in place of `mouse-drag-region', whose region
drag would wait for a release a captured pointer keeps from it."
  (interactive "e" romacs-surface-view-mode)
  (let ((window (posn-window (event-start event))))
    (when (window-live-p window)
      (select-window window))))

(defun romacs-surface-view--save-locals ()
  "The chrome's current local values.
As `romacs-surface-view--fullscreen' keeps them."
  (mapcar (lambda (variable)
            (if (local-variable-p variable) (cons variable (symbol-value variable)) variable))
          romacs-surface-view--chrome))

(defun romacs-surface-view--restore-locals (saved)
  "Give the current buffer back the local values SAVED.
A variable with no local value before has none again."
  (dolist (entry saved)
    (if (consp entry)
        (set (make-local-variable (car entry)) (cdr entry))
      (kill-local-variable entry))))

(defun romacs-surface-view--enter-fullscreen ()
  "Show the current buffer alone and without chrome on a fullscreen frame.
The frame's parameter `romacs-surface-view-fullscreen-owner' names the
buffer it is fullscreen for: another one gives the frame back first, so
what is saved is the frame as it was before either."
  (let ((buffer (current-buffer))
        (frame (selected-frame)))
    (let ((owner (frame-parameter frame 'romacs-surface-view-fullscreen-owner)))
      (when (and (buffer-live-p owner) (not (eq owner buffer)))
        (with-current-buffer owner (romacs-surface-view--unwind))))
    ;; Restoring the owner's windows may have made another buffer current.
    (with-current-buffer buffer
      (setq romacs-surface-view--fullscreen
            (list (current-window-configuration frame) frame (frame-parameter frame 'fullscreen)
                  (romacs-surface-view--save-locals)))
      (set-frame-parameter frame 'romacs-surface-view-fullscreen-owner buffer)
      (pop-to-buffer-same-window buffer)
      (delete-other-windows)
      (dolist (variable romacs-surface-view--chrome)
        (set (make-local-variable variable) nil))
      (when (display-graphic-p frame)
        (set-frame-parameter frame 'fullscreen 'fullboth))
      (force-mode-line-update))))

(defun romacs-surface-view--leave-fullscreen ()
  "Give back what `romacs-surface-view--enter-fullscreen' took."
  (pcase-let ((`(,configuration ,frame ,fullscreen ,locals) romacs-surface-view--fullscreen))
    (setq romacs-surface-view--fullscreen nil)
    (romacs-surface-view--restore-locals locals)
    (force-mode-line-update)
    (when (frame-live-p frame)
      (when (eq (frame-parameter frame 'romacs-surface-view-fullscreen-owner) (current-buffer))
        (set-frame-parameter frame 'romacs-surface-view-fullscreen-owner nil))
      (when (display-graphic-p frame)
        (set-frame-parameter frame 'fullscreen fullscreen))
      (set-window-configuration configuration))))

(defun romacs-surface-view--unwind ()
  "Leave fullscreen, if on, as the buffer is killed or changes mode."
  (when romacs-surface-view--fullscreen
    (romacs-surface-view--leave-fullscreen)))

;;;###autoload
(defun romacs-surface-view-toggle-fullscreen ()
  "Show the current buffer alone, edge to edge, or put things back.
Its window becomes the frame's only one, its header line, mode line and
pane header go, and the frame's `fullscreen' parameter becomes
`fullboth' (where the window manager owns fullscreen, as a tiling one
does, its own key does that).  Toggled again, the windows, the lines
and the frame's `fullscreen' are as they were: a frame already
fullscreen stays so.  A frame is fullscreen for one buffer at a time:
another buffer's toggle puts the frame back for the first one first."
  (interactive nil romacs-surface-view-mode)
  (if romacs-surface-view--fullscreen
      (romacs-surface-view--leave-fullscreen)
    (romacs-surface-view--enter-fullscreen)))

(provide 'romacs-surface)
;;; romacs-surface.el ends here
