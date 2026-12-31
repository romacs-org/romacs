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
