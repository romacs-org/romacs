;;; secrets-view.el --- Browse the Secret Service's items  -*- lexical-binding: t -*-

;; Copyright (C) 2010-2026 Free Software Foundation, Inc.

;; Author: Michael Albinus <michael.albinus@gmx.de>
;; Keywords: comm password passphrase

;; This file is part of Romacs.

;; Romacs is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; Romacs is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with Romacs.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; `secrets-show-secrets' shows what secrets.el reads as a tree.  It is a
;; file of its own so that a password lookup loads no display code.

;;; Code:

(eval-when-compile (require 'cl-lib))
(require 'secrets)
(require 'romacs-tree)
(require 'romacs-key-hint)

(defvar-keymap secrets-mode-map
  :doc "Keymap used in `secrets-mode' buffers."
  :parent romacs-tree-mode-map
  "v" #'secrets-toggle-password
  "z" #'kill-current-buffer)

(define-derived-mode secrets-mode romacs-tree-mode "Secrets"
  "Major mode for presenting password entries retrieved by Security Service.
Collections open to their items, an item to its attributes.  Its password
is read only when asked for, and shows only while point stays in the item.

\\{secrets-mode-map}"
  (setq-local revert-buffer-function #'secrets-show-collections
              romacs-tree-open-function #'secrets--open
              header-line-format
              '((:eval (romacs-key-hints-after
                        " " '((romacs-sections-toggle . "unfold") (secrets-toggle-password . "show password")
                              (revert-buffer . "refresh") (quit-window . "quit"))
                        'shadow)))))

;; It doesn't make sense to call it interactively.
(put 'secrets-mode 'disabled t)

;; Autoloaded only on systems with D-Bus support.
;;;###autoload(when (featurep 'dbusbind)
;;;###autoload  (autoload 'secrets-show-secrets "secrets-view" nil t)
;;;###autoload  (autoload 'secrets-mode "secrets-view" nil t))

(defun secrets-show-secrets ()
  "Display a list of collections from the Secret Service API.
The collections are a tree: each opens to its secret items, and an item
to its attributes.  A password shows only when asked for."
  (interactive)

  ;; Check, whether the Secret Service API is enabled.
  (if (null secrets-enabled)
      (message "Secret Service not available")

    ;; Create the search buffer.
    (with-current-buffer (get-buffer-create "*Secrets*")
      (switch-to-buffer-other-window (current-buffer))
      ;; Initialize buffer with `secrets-mode'.
      (secrets-mode)
      (secrets-show-collections))))

(defvar secrets--shown nil
  "The section of the item whose password shows, or nil.")

(defun secrets-show-collections (&optional _ignore _noconfirm)
  "Show all available collections."
  (secrets--hide)
  (romacs-tree-draw
   (lambda ()
     ;; Labels may repeat, so a node keeps the object paths.
     (dolist (coll (secrets-get-collections))
       (romacs-tree-insert (propertize (secrets-collection-label coll) 'face 'romacs-ui-section-heading)
                           0 (list coll) #'secrets--insert-items)))))

(defun secrets--insert-items (section)
  "Insert the items of the collection SECTION is."
  (let ((coll (car (romacs-section-data section))))
    (romacs-tree-fill section
                      (lambda ()
                        (dolist (item (secrets-get-items (secrets-unlock-path coll)))
                          (romacs-tree-insert (secrets-get-item-property item "Label") 1 (list coll item)
                                              #'secrets--insert-attributes))))))

(defconst secrets--hidden (propertize "••••••••" 'face 'shadow)
  "What shows for a password not asked for.")

(defun secrets--insert-attributes (section)
  "Insert the attributes of the item SECTION is, its password hidden."
  (romacs-tree-fill
   section
   (lambda ()
     (insert (romacs-ui-kv-block
              (cl-loop with indent = (make-string 6 ?\s)
                       for (name . value) in (cons (cons :password (propertize secrets--hidden 'secrets-password t))
                                                   (secrets-get-item-attributes (cadr (romacs-section-data section))))
                       collect (cons (concat indent (substring (symbol-name name) 1)) value)))))))

(defun secrets--write-password (section text)
  "Make TEXT what shows as the password of the item SECTION is."
  (save-restriction
    (widen)
    (save-excursion
      (let* ((inhibit-read-only t)
             (start (text-property-any (romacs-section-body section) (romacs-section-end section)
                                       'secrets-password t))
             (end (next-single-property-change start 'secrets-password))
             (invisible (get-text-property start 'invisible)))
        (goto-char end)
        (insert (propertize text 'secrets-password t 'romacs-section section 'invisible invisible))
        (delete-region start end)))))

(defun secrets--hide ()
  "Take the password that shows out of its buffer, and only then forget it."
  (when (and secrets--shown (romacs-sections-live-p secrets--shown))
    (with-current-buffer (marker-buffer (romacs-section-start secrets--shown))
      (secrets--write-password secrets--shown secrets--hidden)))
  (setq secrets--shown nil)
  (remove-hook 'post-command-hook #'secrets--hide-left))

(defun secrets--shown-p ()
  "Whether the password that shows is still looked at: its buffer shows,
point there is in its item, and the item and its collection are open."
  (when-let* ((buffer (and secrets--shown (marker-buffer (romacs-section-start secrets--shown))))
              (_ (get-buffer-window buffer t)))
    (with-current-buffer buffer
      (and (eq (romacs-sections-at) secrets--shown) (romacs-sections-shown-p secrets--shown)))))

(defun secrets--hide-left ()
  "Hide the password that shows once it is no more looked at."
  (unless (secrets--shown-p) (secrets--hide)))

(defun secrets-toggle-password ()
  "Show the password of the item at point, or hide it again.
It goes back into hiding when point leaves the item, the item is folded
or no window shows the buffer."
  (interactive nil secrets-mode)
  (let* ((section (romacs-sections-at)) (data (and section (romacs-section-data section)))
         (showing (eq section secrets--shown)))
    (unless (cdr data) (user-error "No item here"))
    (secrets--hide)
    (unless showing
      (when (romacs-section-hidden section) (romacs-sections-expand section))
      (let ((secret (secrets-get-item-secret (cadr data))))
        ;; Text, always: what shows here is what gets hidden.
        (secrets--write-password section (if (or (null secret) (string-empty-p secret))
                                             (propertize (if secret "empty" "none") 'face 'shadow)
                                           (propertize secret 'romacs-secret t))))
      (setq secrets--shown section)
      (add-hook 'post-command-hook #'secrets--hide-left))))

(defun secrets--open (section)
  "On a password show or hide it, elsewhere fold or unfold SECTION."
  (if (text-property-any (pos-bol) (pos-eol) 'secrets-password t) (secrets-toggle-password)
    (if (romacs-sections-heading-p section) (romacs-sections-toggle) (user-error "Nothing to open here"))))

(provide 'secrets-view)
;;; secrets-view.el ends here
