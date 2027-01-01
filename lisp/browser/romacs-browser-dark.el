;;; romacs-browser-dark.el --- Native CDP dark mode for browser buffers  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Drives Chromium's native dark mode via CDP `Emulation.setEmulatedMedia'
;; (`prefers-color-scheme') and `Emulation.setAutoDarkModeOverride'.
;; Follows the current Romacs theme by default and updates open browser
;; buffers whenever `enable-theme-functions' fires or the option changes.

;;; Code:

(require 'romacs-browser)

(declare-function romacs-browser-page-state "prims/browser.rs" (id))
(declare-function romacs-browser-status "prims/browser.rs" ())
(declare-function romacs-browser--page "romacs-browser-mode" ())

(defface romacs-browser-dark-badge
  '((t :inherit mode-line-emphasis))
  "Face of status messages announcing browser dark-mode changes."
  :group 'romacs-browser)

(defvar-local romacs-browser--dark-mode-override nil
  "Buffer-local dark-mode override: `dark', `light', or nil.
When nil, follow `romacs-browser-dark-mode'.")

(defvar-local romacs-browser-dark--applied nil
  "Cons (PAGE . DARK-P) this buffer's page last took, or nil.")

(defun romacs-browser-dark--set-option (symbol value)
  "Set dark-mode option SYMBOL to VALUE and reapply to all live browser buffers."
  (set-default symbol value)
  (when (fboundp 'romacs-browser-dark--apply-all)
    (romacs-browser-dark--apply-all)))

(defcustom romacs-browser-dark-mode 'theme
  "Whether browser pages use dark mode via Chromium's native CDP emulation.
When `theme', follows the frame's `background-mode' parameter and updates
automatically when themes change.  Set to t for always dark or nil for
always light."
  :type '(choice (const :tag "Follow Romacs theme" theme)
                 (const :tag "Always dark" t)
                 (const :tag "Always light" nil))
  :set #'romacs-browser-dark--set-option
  :group 'romacs-browser)

(defun romacs-browser-dark--global-effective-p (&optional frame)
  "Return non-nil when global `romacs-browser-dark-mode' resolves to dark on FRAME."
  (pcase romacs-browser-dark-mode
    ('theme (eq (frame-parameter frame 'background-mode) 'dark))
    (val (and val t))))

(defun romacs-browser-dark--effective-p (&optional frame)
  "Return non-nil when dark mode should be active for the current buffer.
Uses buffer-local `romacs-browser--dark-mode-override' if set; otherwise
consults `romacs-browser-dark-mode' (checking FRAME's `background-mode'
when set to `theme')."
  (pcase romacs-browser--dark-mode-override
    ('dark t)
    ('light nil)
    (_ (romacs-browser-dark--global-effective-p frame))))

(defun romacs-browser-dark--target (buffer mode page)
  "Return (PAGE . DARK-P) while BUFFER still shows PAGE in MODE."
  (when-let* (((eq buffer (current-buffer)))
              ((eq mode major-mode))
              ((eq buffer (romacs-browser-page-buffer page)))
              ((eql page romacs-browser-page))
              ((plist-get (romacs-browser-status) :running))
              ;; A page closed meanwhile has no state.
              (state (ignore-errors (romacs-browser-page-state page)))
              ((not (plist-get state :dead))))
    (cons page (romacs-browser-dark--effective-p))))

(defun romacs-browser-dark--apply-buffer (&optional force)
  "Apply dark mode to the current buffer's live page.
With FORCE non-nil, send both overrides even if already applied.
Each reply can arrive after the page or its desired scheme changed."
  (when-let* ((buffer (current-buffer))
              (mode major-mode)
              (page romacs-browser-page)
              (key (romacs-browser-dark--target buffer mode page))
              ((or force (not (equal romacs-browser-dark--applied key)))))
    (setq romacs-browser-dark--applied nil)
    (ignore-errors
      (romacs-browser-call page "Emulation.setEmulatedMedia"
                           (list :features (vector (list :name "prefers-color-scheme"
                                                         :value (if (cdr key) "dark" "light"))))
                           2)
      (when (equal key (romacs-browser-dark--target buffer mode page))
        (romacs-browser-call page "Emulation.setAutoDarkModeOverride"
                             (list :enabled (if (cdr key) t :false)) 2)
        (when (equal key (romacs-browser-dark--target buffer mode page))
          (setq romacs-browser-dark--applied key))))))

(defun romacs-browser-dark--apply-all (&optional _theme)
  "Reapply dark mode to every live `romacs-browser-mode' buffer."
  (dolist (page (romacs-browser-pages))
    (when-let* ((buffer (romacs-browser-page-buffer page)))
      (with-current-buffer buffer
        (when (and (eql page romacs-browser-page)
                   (derived-mode-p 'romacs-browser-mode))
          (romacs-browser-dark--apply-buffer))))))

(defun romacs-browser-dark--on-theme (_theme)
  "Reapply dark mode to open browser buffers after a theme change."
  (when (eq romacs-browser-dark-mode 'theme)
    (romacs-browser-dark--apply-all)))

(add-hook 'enable-theme-functions #'romacs-browser-dark--on-theme)

(defun romacs-browser-dark--on-event (page type _plist)
  "React to PAGE's event TYPE by scheduling or resetting dark mode state."
  (pcase type
    ((or 'crashed 'dead 'start-failed)
     (setq romacs-browser-dark--applied nil))
    ('state
     (when (eq page romacs-browser-page)
       (romacs-browser--after-batch #'romacs-browser-dark--apply-buffer)))
    ('load-finished
     (when (eq page romacs-browser-page)
       (romacs-browser--after-batch #'romacs-browser-dark--apply-buffer t)))))

(defun romacs-browser-toggle-dark-mode (&optional global)
  "Toggle dark mode for the current browser buffer.
With prefix argument GLOBAL, toggle `romacs-browser-dark-mode' globally
for all browser buffers based on its current global value."
  (interactive "P" romacs-browser-mode)
  (romacs-browser--page)
  (if global
      (let ((next (not (romacs-browser-dark--global-effective-p))))
        (setq romacs-browser--dark-mode-override nil
              romacs-browser-dark-mode next)
        (romacs-browser-dark--apply-all)
        (message "%s"
                 (propertize (format "Browser dark mode %s globally"
                                     (if next "enabled" "disabled"))
                             'face 'romacs-browser-dark-badge)))
    (let ((next (not (romacs-browser-dark--effective-p))))
      (setq romacs-browser--dark-mode-override (if next 'dark 'light))
      (romacs-browser-dark--apply-buffer t)
      (message "%s"
               (propertize (format "Browser dark mode %s for this buffer"
                                   (if next "enabled" "disabled"))
                           'face 'romacs-browser-dark-badge)))))

(provide 'romacs-browser-dark)
;;; romacs-browser-dark.el ends here
