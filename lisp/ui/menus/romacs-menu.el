;;; romacs-menu.el --- menu.c's popup menus and dialogs  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; menu.c's `x-popup-menu' and `x-popup-dialog': their arguments, values
;; and way of quitting.  A menu is one of `romacs-click-menu'; a dialog is
;; a question, asked in the minibuffer with its answers, each by a key.
;; An item of either may name its key (`romacs-menu-answer').
;; `menu-bar-open' (F10) and `popup-menu' reach these on Romacs's `pgtk'
;; frame.

;;; Code:

(declare-function romacs-click-menu-read "romacs-click-menu" (menu position))

(declare-function rmc-help-choice "rmc-answers" (taken when))
(declare-function rmc-read-answer "rmc" (prompt choices read))

(autoload 'romacs-icons-for-command "romacs-icons")
(autoload 'romacs-icons-command-role "romacs-icons-commands")

;; Built-in deletion commands can occur in click menus before a view loads.
;; Those of an image's or a model's draft lose what nothing else keeps.
(dolist (command '(delete-file delete-directory dired-do-delete dired-do-flagged-delete
                   bookmark-delete bookmark-delete-all bookmark-bmenu-execute-deletions
                   archive-expunge tar-expunge gnosis-image-delete-target gnosis-image-delete-region
                   gnosis-model-author-remove vc-revert vc-restore vc-revert-or-delete-revision process-menu-delete-process
                   ibuffer-do-delete ibuffer-do-kill-on-deletion-marks ibuffer-do-revert))
  (put command 'romacs-danger t))

(defvar romacs-menu-icon-column nil
  "Icons measured for the current menu, or nil when the column is hidden.")

(defun romacs-menu--danger-p (command entry)
  "Whether COMMAND or its menu ENTRY warrants a warning now."
  (let ((risk (or (plist-get entry :danger) (and (symbolp command) (get command 'romacs-danger)))))
    (or (eq risk t) (and risk (boundp risk) (symbol-value risk)))))

(defun romacs-menu--icon (command entry)
  "Show what COMMAND does, giving a warning precedence over a harmless icon."
  (let ((role (plist-get entry :icon)))
    (cond ((romacs-menu--danger-p command entry)
           (let ((action (or role (and (symbolp command) (romacs-icons-command-role command t)))))
             (romacs-icons-for-role (if (eq action 'delete) 'delete 'danger))))
          (role (romacs-icons-for-role role))
          ((and command (symbolp command)) (romacs-icons-for-command command t)))))

(defun romacs-menu-icon (command &optional entry)
  "Keep the icon of COMMAND for this layout, separately for rows with overrides."
  (let* ((key (if (or (plist-get entry :icon) (plist-get entry :danger)) entry command))
         (found (gethash key romacs-menu-icon-column 'unknown)))
    (if (eq found 'unknown)
        (puthash key (romacs-menu--icon command entry) romacs-menu-icon-column)
      found)))

(defun romacs-menu-icons (rows icon)
  "Keep the icons when they distinguish rows and cover at least half of ROWS.
ICON calls `romacs-menu-icon' for a row."
  (when (and rows (romacs-icons-show-p 'menu))
    (let* ((romacs-menu-icon-column (make-hash-table :test 'eq))
           (icons (mapcar icon rows)))
      (and (seq-some (lambda (item) (not (equal item (car icons)))) (cdr icons))
           (>= (* 2 (length (delq nil icons))) (length rows))
           romacs-menu-icon-column))))

(defun romacs-menu-row (command label &optional submenu entry)
  "Return the action part of a menu row for COMMAND with LABEL.
SUBMENU is its trailing mark or t for the usual mark.  A popup ENTRY
can supply :icon and :danger for a switch.  The `romacs-danger' property
of a command is t or the variable that makes the command destructive."
  (let* ((icon (and romacs-menu-icon-column (romacs-icons-cell (romacs-menu-icon command entry) 'menu)))
         (text (concat label (when submenu (if (stringp submenu) (concat " " submenu) " ›")))))
    (concat icon (if (romacs-menu--danger-p command entry)
                     (propertize text 'face 'romacs-menu-danger)
                   text))))

;; What the key reader gives a click bound to a keymap.
(autoload 'romacs-click-menu "romacs-click-menu" "Show the clicked keymap as a menu." t)

(defun romacs-menu--mouse-p (position)
  "Whether POSITION is a mouse button or touch screen event: an event
with a position, not ((XOFFSET YOFFSET) WINDOW)."
  (and (consp position) (symbolp (car position)) (posnp (car-safe (cdr position)))))

(defun x-popup-menu (position menu)
  "Pop up a deck-of-cards menu and return user's selection.
POSITION is a mouse button event, a list ((XOFFSET YOFFSET) WINDOW), or
t for the mouse position; nil shows nothing.  MENU is a keymap, a list
of keymaps, each a pane, or (TITLE PANE...), each PANE (TITLE ITEM...)
with each ITEM (STRING . VALUE) or a nonselectable string.  For a keymap
menu the value is the list of events leading to the chosen item, which
is not executed; for a pane menu the chosen ITEM's VALUE.  Getting rid of
the menu quits, unless a mouse event popped it, when the value is nil.
Without a display there is no menu, and the value is nil too."
  (when position
    (unless (or (eq position t) (consp position))
      (signal 'wrong-type-argument (list 'consp position)))
    (when (display-graphic-p)
      (require 'romacs-click-menu)
      (let ((chosen (romacs-click-menu-read menu position)))
        (cond (chosen (car chosen))
              ((romacs-menu--mouse-p position) nil)
              (t (signal 'quit nil)))))))

(defun romacs-menu-answer (key label value)
  "The item (LABEL . VALUE) of a pane or a dialog that the character KEY
chooses too."
  (cons (propertize label 'romacs-menu-key key) value))

(defun romacs-menu--own-key (item)
  "The character the dialog's ITEM brings (`romacs-menu-answer'), or nil."
  (let ((key (and (consp item) (get-text-property 0 'romacs-menu-key (car item)))))
    ;; It may be a function key, which the minibuffer reads none of.
    (and (characterp key) key)))

(defun romacs-menu--key (label taken)
  "A character for the dialog's item LABEL, none of TAKEN: the first that
is free of its words' first ones, then of all its letters, else a digit."
  (let ((letters (append (mapcar (lambda (word) (aref word 0)) (split-string (downcase label) "[^[:alnum:]]+" t))
                         (replace-regexp-in-string "[^[:alnum:]]" "" (downcase label))
                         "123456789" nil)))
    (while (memq (car letters) taken) (setq letters (cdr letters)))
    (car letters)))

(defun romacs-menu--ask (question items)
  "Ask QUESTION in the minibuffer, showing ITEMS, a dialog's, and the key
of each.  The value of the one whose key is typed.  An item's own key is
that item's, whichever comes first.  Its help says what has no room."
  (require 'rmc)
  (let ((taken (delq nil (mapcar #'romacs-menu--own-key items)))
        (said (string-join (cons (string-trim-right question) (seq-filter #'stringp items)) " "))
        (enable-recursive-minibuffers t)
        (answers nil))
    (pcase-dolist ((and item `(,label . ,value)) (seq-filter #'consp items))
      (let ((key (or (romacs-menu--own-key item) (romacs-menu--key label taken))))
        (push key taken)
        (push (list key (substring-no-properties label) value) answers)))
    (setq answers (nreverse answers))
    (nth 2 (assq (rmc-read-answer said `(,@(mapcar (lambda (answer) (take 2 answer)) answers)
                                         ,(rmc-help-choice (lambda (key) (assq key answers)) 'named))
                                  (lambda (asked) (read-char-from-minibuffer asked (mapcar #'car answers))))
                 answers))))

(defun x-popup-dialog (position contents &optional _header)
  "Pop up a dialog box and return user's selection.
POSITION is a mouse button event, a window or frame, or t.  CONTENTS is
\(DIALOG ITEM...), each ITEM (STRING . VALUE), a nonselectable string, or
nil.  The value is the chosen ITEM's VALUE; getting rid of the dialog
quits.  Romacs's window has no dialog boxes: the minibuffer asks.  Without
a display nobody is asked, and the value is nil."
  (let ((window (cond ((or (eq position t) (memq (car-safe position) '(menu-bar tab-bar tool-bar)))
                       (selected-window))
                      ((consp position)
                       (if (consp (car position)) (cadr position) (car (cadr position))))
                      ((or (windowp position) (framep position)) position))))
    (unless (or (framep window) (window-live-p window))
      (signal 'wrong-type-argument (list 'window-live-p window)))
    (when (display-graphic-p) (romacs-menu--ask (car contents) (cdr contents)))))

(provide 'romacs-menu)
;;; romacs-menu.el ends here
