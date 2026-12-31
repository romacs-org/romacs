;;; romacs-browser-show.el --- Show a page that had no browser buffer  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; A page can live in a buffer of no browser mode, out of sight, as an
;; agent's page does (lisp/agents/tools/romacs-agent-browser.el).  Showing it
;; makes that buffer a browser buffer like any other.

;;; Code:

(require 'romacs-browser-mode)
(require 'romacs-display)

(defvar romacs-pane-header)

(defun romacs-browser-show-page-in-buffer (buffer)
  "Show BUFFER's page beside the workspace without taking focus.
Return its window.  Leave a hidden page alone when no window fits."
  (when-let* ((window (or (get-buffer-window buffer 'visible)
                          (romacs-display-buffer-beside buffer t))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'romacs-browser-mode)
        (let ((page romacs-browser-page)
              (popup romacs-browser-popup-p))
          (rename-buffer (generate-new-buffer-name "*web*"))
          (romacs-browser-mode)
          (setq-local romacs-browser-popup-p popup desktop-save-buffer nil)
          (when (eq (bound-and-true-p romacs-pane-header) 'auto) (setq-local romacs-pane-header 'embed))
          (romacs-browser-view-attach page)
          (romacs-browser--on-own-event 'state (romacs-browser-page-state page)))))
    (romacs-browser--sync-views)
    window))

(provide 'romacs-browser-show)
;;; romacs-browser-show.el ends here
