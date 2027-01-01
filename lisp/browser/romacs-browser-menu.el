;;; romacs-browser-menu.el --- Context menus on web pages  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Chromium identifies the targets.  One interaction record owns a
;; pointer menu from press through choice, and the shared click menu
;; displays an ordinary context menu keymap after button up.

;;; Code:

(require 'romacs-browser)
(require 'romacs-browser-kill)
(require 'romacs-browser-menu-items)
(require 'romacs-menu)

(declare-function romacs-browser--live-p "romacs-browser-mode" ())
(declare-function romacs-browser-open-new-buffer "romacs-browser-mode" (&optional url))
(declare-function romacs-floater-keys-buffer "romacs-floater" ())
(declare-function romacs-click-menu-dismiss "romacs-click-menu" (&optional origin))

(defvar romacs-browser--click nil
  "The one active browser menu interaction, from press through choice.")

(defun romacs-browser--page-document (page)
  "Current document number of PAGE from its live state or buffer state."
  (plist-get (or (romacs-browser-page-state page) romacs-browser-state) :document))

(defun romacs-browser--revoke-click ()
  "Revoke any waiting or open browser menu and dismiss its popup."
  (let ((click romacs-browser--click))
    (setq romacs-browser--click nil)
    (remove-hook 'romacs--key-read-functions #'romacs-browser--menu-input)
    (when-let* ((buffer (plist-get click :buffer)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer (setq romacs-browser-clicked nil)))
      (when (fboundp 'romacs-click-menu-dismiss) (romacs-click-menu-dismiss buffer)))))

(defun romacs-browser-menu-revoke (buffer)
  "Revoke any browser menu owned by BUFFER."
  (when (eq buffer (plist-get romacs-browser--click :buffer))
    (romacs-browser--revoke-click)))

(defun romacs-browser--click-valid-p (click)
  "Whether CLICK still matches its original window, buffer, live page and document."
  (and click (eq click romacs-browser--click)
       (let ((window (plist-get click :window))
             (buffer (plist-get click :buffer))
             (page (plist-get click :page)))
         (and (window-live-p window) (buffer-live-p buffer)
              (eq (selected-window) window)
              (eq (window-buffer window) buffer)
              (eq buffer (romacs-browser-page-buffer page))
              (with-current-buffer buffer
                (and (eq page romacs-browser-page) (romacs-browser--live-p)
                     (equal (romacs-browser--page-document page) (plist-get click :document))))
              (not (active-minibuffer-window))
              (not (and (fboundp 'romacs-floater-keys-buffer) (romacs-floater-keys-buffer)))))))

(defun romacs-browser--release-p (event)
  "Whether EVENT ends the pending click."
  (and (consp event) (not (plist-get romacs-browser--click :released))
       (not (memq 'down (event-modifiers event)))
       (eq (event-basic-type event) (event-basic-type (plist-get romacs-browser--click :event)))))

(defun romacs-browser--menu-input (event)
  "Any EVENT but the matching release revokes a waiting menu."
  (unless (romacs-browser--release-p event) (romacs-browser--revoke-click)))

(defun romacs-browser--menu-press-p (event)
  "Whether pointer press EVENT can ask Chromium for a context menu."
  (let ((button (event-basic-type event)))
    (or (eq button 'mouse-3)
        (and (eq system-type 'darwin) (eq button 'mouse-1)
             (memq 'control (event-modifiers event))))))

(defun romacs-browser-menu-press (event xy)
  "Remember a menu-capable press EVENT at CSS pixel XY until the next input.
Any other press revokes a menu still awaited and arms none."
  ;; Replies carry no press ID, so a late reply from an earlier right press
  ;; at the same spot cannot be told apart from a new right press there.
  (romacs-browser--revoke-click)
  (when (romacs-browser--menu-press-p event)
    (setq romacs-browser--click
          (list :event event :page romacs-browser-page
                :document (romacs-browser--page-document romacs-browser-page)
                :buffer (current-buffer) :window (posn-window (event-start event))
                :xy xy))
    (add-hook 'romacs--key-read-functions #'romacs-browser--menu-input)))

(defun romacs-browser-menu-release (event)
  "After sending EVENT to Chromium, show a menu if it already replied."
  (if (and romacs-browser--click (romacs-browser--release-p event))
      (romacs-browser--join-click romacs-browser-page 'release)
    (romacs-browser--revoke-click)))

(defun romacs-browser-menu-handle (page targets)
  "Match PAGE's TARGETS to the active interaction, waiting or open."
  (when (eq page (plist-get romacs-browser--click :page))
    (if (plist-get romacs-browser--click :open)
        (romacs-browser--refresh-menu targets)
      (romacs-browser--join-click page targets))))

(defun romacs-browser--refresh-menu (targets)
  "Renew the open menu's edit token if TARGETS still describe its actions."
  (let ((click romacs-browser--click) (serial (plist-get targets :serial)))
    (when (and (equal (plist-get targets :document) (plist-get click :document))
               (buffer-live-p (plist-get click :buffer)))
      (with-current-buffer (plist-get click :buffer)
        (let ((old (plist-get romacs-browser-clicked :serial)))
          (when (and old serial (> serial old))
            (let ((clicked (copy-sequence romacs-browser-clicked)))
              (dolist (field '(:serial :x :y))
                (setq clicked (plist-put clicked field (plist-get targets field))))
              (if (equal clicked (append (list :page romacs-browser-page) targets))
                  (setq romacs-browser-clicked clicked)
                (romacs-browser--revoke-click)))))))))

(defun romacs-browser--join-click (page input)
  "Record INPUT for PAGE and open at most once, outside event dispatch."
  (let* ((old romacs-browser--click) (click (romacs-browser--menu-step old page input)))
    (setq romacs-browser--click click)
    (cond
     ((null click) (romacs-browser--revoke-click))
     ((and (not (eq old click)) (plist-get click :released) (plist-get click :targets))
      (if (eq input 'release) (romacs-browser--show-menu click)
        (run-at-time 0 nil #'romacs-browser--show-menu click))))))

(defun romacs-browser--show-menu (click)
  "Offer CLICK's commands while its interaction remains valid."
  (if (not (romacs-browser--click-valid-p click))
      (when (eq click romacs-browser--click) (romacs-browser--revoke-click))
    (remove-hook 'romacs--key-read-functions #'romacs-browser--menu-input)
    (let ((buffer (plist-get click :buffer)) (event (plist-get click :event)))
      (with-current-buffer buffer
        (plist-put click :open t)
        (setq romacs-browser-clicked (append (list :page (plist-get click :page))
                                             (plist-get click :targets)))
        (unwind-protect
            (let* ((map (context-menu-map event))
                   (choice (and (romacs-browser--click-valid-p click) (x-popup-menu event map))))
              ;; The menu reader and the command can each change buffers.
              (when (and choice (romacs-browser--click-valid-p click))
                (with-current-buffer buffer
                  (condition-case-unless-debug err
                      (let ((last-input-event event))
                        (call-interactively (lookup-key map (vconcat choice))))
                    (error (message "%s" (error-message-string err)))))))
          (when (eq click romacs-browser--click) (romacs-browser--revoke-click)))))))

(defun romacs-browser--menu-end (page type plist)
  "Revoke the waiting or open menu when PAGE ends or loads a new document."
  (when (eq page (plist-get romacs-browser--click :page))
    (when (or (memq type '(closed dead crashed))
              (and (eq type 'state) (plist-member plist :document)
                   (not (equal (plist-get plist :document) (plist-get romacs-browser--click :document)))))
      (romacs-browser--revoke-click))))

(defun romacs-browser-menu-setup ()
  "Let the page have first refusal even with `context-menu-mode' on."
  (setq-local context-menu-functions '(romacs-browser-context-menu))
  (setq-local minor-mode-overriding-map-alist (cons '(context-menu-mode) minor-mode-overriding-map-alist))
  (add-hook 'romacs-browser-page-functions #'romacs-browser--menu-end -90 t))

(defun romacs-browser-context-menu (menu _click)
  "Add this page's commands to MENU for the current pointer click."
  (when romacs-browser-clicked
    (let ((n 0))
      (dolist (group (romacs-browser--menu-items romacs-browser-clicked romacs-browser-state))
        (when (> n 0)
          (define-key-after menu (vector (intern (format "separator-%d" n))) menu-bar-separator))
        (pcase-dolist (`(,command ,label ,enabled) group)
          (setq n (1+ n))
          (let ((key (cond ((null command) (intern (format "note-%d" n)))
                           ((eq command 'romacs-browser-menu-replace) (intern (format "spelling-%d" n)))
                           (t command))))
            (define-key-after menu (vector key)
              (if command
                  `(menu-item ,label ,(if (eq command key) command
                                       (lambda () (interactive) (romacs-browser-menu-replace label)))
                             :enable ,enabled)
                `(menu-item ,label nil))))))))
  menu)

(defun romacs-browser--active-click ()
  "Return the active click targets of this buffer's live page, or error."
  (unless (and romacs-browser-clicked
               (eq (plist-get romacs-browser-clicked :page) romacs-browser-page)
               (romacs-browser--click-valid-p romacs-browser--click))
    (user-error "This page has no active menu"))
  romacs-browser-clicked)

(defun romacs-browser--clicked-permit (action &optional noerror)
  "Return the active click's allowed value for ACTION, or signal an error.
When NOERROR is non-nil, return nil instead of signaling."
  (or (romacs-browser--menu-permit (romacs-browser--active-click) action)
      (unless noerror (user-error "Action is not available for this click"))))

(defun romacs-browser-menu-edit (action value)
  "Ask Chromium to perform ACTION with VALUE in the clicked frame."
  (let ((permit (pcase action (:replace 'replace) (:paste 'paste) (:delete 'cut))))
    (when permit (romacs-browser--clicked-permit permit)))
  (let ((serial (plist-get (romacs-browser--active-click) :serial)))
    (romacs-browser-call romacs-browser-page "Romacs.page.menu" (list :serial serial action value))))

(defun romacs-browser-menu-replace (word)
  "Replace the spelling at the click with WORD."
  (unless (romacs-browser--menu-word-p word)
    (user-error "Invalid spelling replacement"))
  (romacs-browser-menu-edit :replace word))

(defun romacs-browser-menu-open-link ()
  "Open the clicked link in a new browser buffer."
  (interactive nil romacs-browser-mode)
  (romacs-browser-open-new-buffer (romacs-browser--clicked-permit 'open-link)))

(defun romacs-browser-menu-copy-link ()
  "Copy the original address of the clicked link."
  (interactive nil romacs-browser-mode)
  (romacs-browser--copy-url (romacs-browser--clicked-permit 'copy-link)))

(defun romacs-browser-menu-copy-image ()
  "Copy the address of the clicked image."
  (interactive nil romacs-browser-mode)
  (romacs-browser--copy-url (romacs-browser--clicked-permit 'copy-image)))

(defun romacs-browser-menu-save-image ()
  "Ask the clicked page to download the image."
  (interactive nil romacs-browser-mode)
  (romacs-browser-call romacs-browser-page "Romacs.page.menu"
                       (list :save (romacs-browser--clicked-permit 'save-image))))

(provide 'romacs-browser-menu)
;;; romacs-browser-menu.el ends here
