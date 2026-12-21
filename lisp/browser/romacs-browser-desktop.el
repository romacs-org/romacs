;;; romacs-browser-desktop.el --- Restore web pages when shown  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A restored buffer owns its URL until a window first shows it.
;; Only then does it need a new browser page and surface.

;;; Code:

(require 'romacs-browser-view)
(require 'romacs-browser-popup)
(require 'romacs-browser-zoom)

(declare-function romacs-browser-page-state "prims/browser.rs" (id))

(defvar warm-restart-passive)
(defvar warm-restart-activate-functions)

(defcustom romacs-browser-restore-pages t
  "Whether to save and reopen regular browser pages across restarts.
Showing a restored buffer loads its HTTP or HTTPS URL again, including
the query and fragment.  URLs with user information or recognizable
credential parameters, popup pages and agent views are excluded.
Form contents and page history are not saved.
Set this to nil to omit pages from the desktop and warm restart."
  :group 'romacs-browser
  :type 'boolean)

(defvar-local romacs-browser--pending-url nil
  "Saved URL awaiting its first view or an explicit retry.")

(defun romacs-browser--credentials-p (text)
  "Whether TEXT contains URL user information or a common credential field.
Check page titles too, since they become saved buffer names."
  (let ((case-fold-search t))
    (string-match-p
     (rx (or (seq "http" (? "s") "://" (* (not (any "/?#" space))) "@")
             (seq (any "?#&") (or "access_token" "id_token" "refresh_token"
                                   "token" "api_key" "password") "=")))
     text)))

(defun romacs-browser--desktop-url (url)
  "Return URL without properties if it is a web URL suitable for restart."
  (let ((case-fold-search t))
    (and (stringp url)
         (string-match-p
          (rx string-start "http" (? "s") "://"
              (or (+ (any alnum "._-")) (seq "[" (+ (any xdigit ":.")) "]"))
              (? ":" (+ digit)) (or string-end (any "/?#")))
          url)
         (not (string-match-p (rx (any space cntrl "\\")) url))
         (not (romacs-browser--credentials-p url))
         (not (text-property-not-all 0 (length url) 'romacs-secret nil url))
         (substring-no-properties url))))

(defun romacs-browser--desktop-save (_dirname)
  "Return this page's desktop data, consulting the host before queued events."
  (when (and romacs-browser-restore-pages (not romacs-browser-popup-p))
    (when-let* ((url (romacs-browser--desktop-url
                      (if romacs-browser-page
                          (plist-get (ignore-errors (romacs-browser-page-state romacs-browser-page)) :url)
                        romacs-browser--pending-url))))
      (append (list :url url)
              (and romacs-browser--zoom-level (list :zoom romacs-browser--zoom-level))))))

(defun romacs-browser--open-pending ()
  "Open the saved page here once.
Leave a failed start for `romacs-browser-reload'."
  (remove-hook 'window-buffer-change-functions #'romacs-browser--open-shown t)
  (condition-case err
      (progn
        (romacs-browser-view-open romacs-browser--pending-url
                                  (romacs-browser--view-window (current-buffer)))
        (setq romacs-browser--pending-url nil))
    (error
     (when romacs-browser-page
       (remhash romacs-browser-page romacs-browser--buffers)
       (ignore-errors (romacs-browser-view-close))
       (setq romacs-browser-page nil))
     (romacs-browser-view-gone
      (concat (error-message-string err)
              (substitute-command-keys "  \\[romacs-browser-reload] tries again."))))))

(defun romacs-browser--open-shown (window)
  "Open this buffer's pending page if WINDOW now displays it."
  (when (and romacs-browser--pending-url (window-live-p window)
             (eq (window-buffer window) (current-buffer)))
    (romacs-browser--open-pending)))

(defun romacs-browser--activate (buffer)
  "Open BUFFER's page if shown, otherwise wait for its first window."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when romacs-browser--pending-url
        (if-let* ((window (get-buffer-window buffer t)))
            (romacs-browser--open-shown window)
          (add-hook 'window-buffer-change-functions #'romacs-browser--open-shown nil t))))))

(defun romacs-browser--defer-page (buffer url zoom)
  "Prepare BUFFER to load URL at ZOOM when active and shown."
  (with-current-buffer buffer
    (setq romacs-browser--pending-url url)
    (when (and (numberp zoom) (<= -5 zoom 5))
      (setq romacs-browser--zoom-level zoom)
      (add-hook 'romacs-browser-page-functions #'romacs-browser--restore-zoom nil t))
    (romacs-browser-view-gone "Waiting to open this page."))
  (if (bound-and-true-p warm-restart-passive)
      (push (lambda () (romacs-browser--activate buffer)) warm-restart-activate-functions)
    (romacs-browser--activate buffer)))

(provide 'romacs-browser-desktop)
;;; romacs-browser-desktop.el ends here
