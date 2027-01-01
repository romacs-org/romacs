;;; romacs-browser-desktop.el --- Restore web pages when shown  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A restored buffer owns its URL until a window first shows it.
;; Only then does it need a new browser page and surface.

;;; Code:

(require 'romacs-browser-view)
(require 'romacs-desktop-view)
(require 'romacs-browser-popup)
(require 'romacs-browser-zoom)

(declare-function romacs-browser-page-state "prims/browser.rs" (id))

(defcustom romacs-browser-restore-pages t
  "Whether to save and reopen regular browser pages across restarts.
Showing a restored buffer loads its HTTP or HTTPS URL again, including
the query and fragment.  URLs with user information or recognizable
credential parameters, private pages, popup pages and agent views are excluded.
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
         (not (romacs-secret-string-p url))
         (substring-no-properties url))))

(defun romacs-browser--desktop-save (_dirname)
  "Return this page's desktop data, consulting the host before queued events."
  (when (and romacs-browser-restore-pages (not romacs-browser-private-p) (not romacs-browser-popup-p))
    (when-let* ((url (romacs-browser--desktop-url
                      (if romacs-browser-page
                          (plist-get (ignore-errors (romacs-browser-page-state romacs-browser-page)) :url)
                        romacs-browser--pending-url))))
      (append (list :url url)
              (and romacs-browser--zoom-level (list :zoom romacs-browser--zoom-level))))))

(defun romacs-browser--open-pending ()
  "Open the saved page here once, shown or asked for by hand.
Leave a failed start for `romacs-browser-reload'."
  (romacs-desktop-view-claim)
  (condition-case err
      (progn
        (romacs-browser-view-open romacs-browser--pending-url
                                  (romacs-browser--view-window (current-buffer)))
        (setq romacs-browser--pending-url nil))
    (error
     (when romacs-browser-page
       (ignore-errors (romacs-browser-view-close)))
     (romacs-browser-view-gone
      (concat (error-message-string err)
              (substitute-command-keys "  \\[romacs-browser-reload] tries again."))))))

(defun romacs-browser--defer-page (buffer url zoom)
  "Prepare BUFFER to load URL at ZOOM when active and shown."
  (with-current-buffer buffer
    (setq romacs-browser--pending-url url)
    (romacs-browser--defer-zoom zoom)
    (romacs-browser-view-gone "Waiting to open this page.")
    (romacs-desktop-view-when-shown #'romacs-browser--open-pending)))

(defcustom romacs-browser-buffer-name-format "*web: %s*"
  "Format string for naming a browser buffer from its page's title.
Must contain one `%s' placeholder for the page title."
  :type 'string
  :group 'romacs-browser)

(defun romacs-browser--retitle (title)
  "Name this buffer after TITLE using `romacs-browser-buffer-name-format'.
Keep private names generic even in saved window layouts."
  (unless (or romacs-browser-private-p (null title) (string-empty-p title) (romacs-browser--credentials-p title))
    (let ((name (format romacs-browser-buffer-name-format title)))
      (unless (equal (buffer-name) name)
        (rename-buffer name t)))))

(provide 'romacs-browser-desktop)
;;; romacs-browser-desktop.el ends here
