;;; romacs-browser-zoom.el --- Page zoom and its mode line badge  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Remember the zoom level the browser accepted for this page.
;; Apply it again after the restored page finishes loading.

;;; Code:

(require 'romacs-browser)

(defface romacs-browser-zoom-badge
  '((t :inherit mode-line-emphasis))
  "Face of the mode line's zoom percentage badge in a browser buffer."
  :group 'romacs-browser)

(defcustom romacs-browser-zoom-step 0.5
  "CEF zoom level step for `romacs-browser-zoom-in' and `romacs-browser-zoom-out'.
CEF scales pages by 1.2^level, so 0.5 is roughly 10% per step."
  :type 'number
  :group 'romacs-browser)

(defvar-local romacs-browser--zoom-percent 100
  "Current zoom percentage of this browser buffer's page.")

(defvar-local romacs-browser--zoom-level nil
  "Zoom level awaiting restore or the last non-default level CEF applied.")

(defun romacs-browser--defer-zoom (level)
  "Restore a valid saved LEVEL when this buffer's page finishes loading."
  (when (and (numberp level) (<= -5 level 5))
    (setq romacs-browser--zoom-level level)
    (add-hook 'romacs-browser-page-functions #'romacs-browser--restore-zoom nil t)))

(defun romacs-browser--forget-page-zoom ()
  "Discard a dead page's zoom, keeping any pending restore for retry."
  (setq romacs-browser--zoom-percent 100)
  (unless (memq #'romacs-browser--restore-zoom romacs-browser-page-functions)
    (setq romacs-browser--zoom-level nil)))

(defun romacs-browser--zoom-badge ()
  "Return the mode line's zoom percentage badge when zoomed away from 100%."
  (if (= romacs-browser--zoom-percent 100)
      ""
    (propertize (format " %d%%" romacs-browser--zoom-percent)
                'face 'romacs-browser-zoom-badge)))

(defun romacs-browser--zoom (page params &optional quiet)
  "Apply zoom PARAMS to PAGE and update its mode-line badge.
Return the percentage reported by CEF and, unless QUIET, echo it."
  (let* ((owner romacs-browser-page)
         (res (romacs-browser-call page "Romacs.page.zoom" params 5))
         (level (plist-get res :level))
         (pct (or (plist-get res :percent) 100)))
    (when (eq owner romacs-browser-page)
      (remove-hook 'romacs-browser-page-functions #'romacs-browser--restore-zoom t)
      (setq romacs-browser--zoom-percent pct
            romacs-browser--zoom-level (and level (not (zerop level)) level))
      (force-mode-line-update)
      (unless quiet
        (message "%s" (propertize (format "Zoom: %d%%" pct) 'face 'romacs-browser-zoom-badge))))
    pct))

(defun romacs-browser--restore-zoom (page type _plist)
  "Apply the saved zoom once PAGE finishes loading, on its event TYPE."
  (when (and (eq page romacs-browser-page) (eq type 'load-finished))
    (remove-hook 'romacs-browser-page-functions #'romacs-browser--restore-zoom t)
    (with-demoted-errors "Browser zoom: %S"
      (romacs-browser--zoom page (list :level romacs-browser--zoom-level) t))))

(provide 'romacs-browser-zoom)
;;; romacs-browser-zoom.el ends here
