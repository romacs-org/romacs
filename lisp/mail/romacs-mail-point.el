;;; romacs-mail-point.el --- The mail a command acts on  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Mail views are drawn again as mail comes, and can then have another mail
;; under point than the one the user saw there.  So each window has the name
;; of the mail that was at its point when a command last finished in it, or
;; when the view was first drawn.  With another there, `romacs-mail-point'
;; signals an error that names it, and has it seen: the next command acts.
;; How point moved does not matter, nor who drew the view.
;;
;; A command that rids a view of its mail goes to the next one itself.  Only
;; what a filter's own answer shows may take the seen mail's place unasked.
;;
;; While a menu is open, or as it closes, a command that leaves the mail at
;; point may have worked the menu alone: it has nothing seen.

;;; Code:

(defvar-local romacs-mail-point-function nil
  "Function of no argument returning the mail at point, or nil:
\(NAME WHAT ABOUT), WHAT commands act on and ABOUT to tell the user.")
(defvar-local romacs-mail-point-row-function #'identity
  "Function of a mail's name: the row it is in here, nil when in none.")
(defvar-local romacs-mail-point--seen nil
  "What each window's user saw at its point: (NAME REQUEST NEW), by window.
The answer to REQUEST may take its place; NEW while the command that asked
runs.  That of t is for windows with none.")

(defvar-local romacs-mail-point--menu nil
  "What a menu opened here has under it, until the command that closes it ends:
\(NAME . OPEN), the mail at point as the current command began.")

(defun romacs-mail-point-name (&optional window)
  "The name of the mail at point, or at WINDOW's."
  (save-excursion
    (when window (goto-char (window-point window)))
    (car (funcall romacs-mail-point-function))))

(defun romacs-mail-point--see (window &rest seen)
  "Have SEEN be what WINDOW's user saw."
  (puthash window seen romacs-mail-point--seen))

(defun romacs-mail-point--same-p (was name)
  "Whether the mails WAS and NAME are one, or in one row."
  (or (equal was name)
      (when-let* ((row (funcall romacs-mail-point-row-function was)))
        (equal row (funcall romacs-mail-point-row-function name)))))

(defun romacs-mail-point--window ()
  "The selected window when it shows this buffer, and that is guarded."
  (and romacs-mail-point--seen (eq (window-buffer) (current-buffer)) (selected-window)))

(defun romacs-mail-point ()
  "The mail at point, for a command to act on.
Signal a `user-error' when there is none, or when it is not the one that
was seen in this window: then it is from now on."
  (pcase-let* ((`(,name ,what ,about) (or (funcall romacs-mail-point-function) (user-error "No message here")))
               (window (romacs-mail-point--window))
               (was (car (and window (or (gethash window romacs-mail-point--seen) (gethash t romacs-mail-point--seen))))))
    (unless (or (null was) (romacs-mail-point--same-p was name))
      (romacs-mail-point--see window name)
      (user-error "Point is on another mail now: %s.  Repeat to act on it" (or about name)))
    what))

(defun romacs-mail-point-check ()
  "Signal the error of `romacs-mail-point' if there is mail here not seen."
  (when (romacs-mail-point-name) (romacs-mail-point)))

(defun romacs-mail-point--menu-opens ()
  "Refuse a menu for mail not seen, and note what this one is opened on."
  (romacs-mail-point-check)
  (setq romacs-mail-point--menu (cons (romacs-mail-point-name) t)))

(defun romacs-mail-point--menu-closes ()
  "Have the command that closes the menu be the last one under it."
  (when romacs-mail-point--menu (setcdr romacs-mail-point--menu nil)))

(defun romacs-mail-point--begins ()
  "Under a menu, note the mail at point as a command begins."
  (when romacs-mail-point--menu (setcar romacs-mail-point--menu (romacs-mail-point-name))))

(defun romacs-mail-point--menu-only-p ()
  "Whether the command that ends may have worked a menu alone."
  (and romacs-mail-point--menu (equal (car romacs-mail-point--menu) (romacs-mail-point-name))))

(defun romacs-mail-point-await (request)
  "Let the answer to REQUEST take the place of the mail seen here, once."
  (when-let* ((window (romacs-mail-point--window)))
    (romacs-mail-point--see window (car (gethash window romacs-mail-point--seen)) request t)))

(defun romacs-mail-point-reset (&optional name)
  "Forget what was seen here: that was NAME, or nothing yet."
  (clrhash romacs-mail-point--seen)
  (when name (romacs-mail-point--see t name)))

(defun romacs-mail-point-saved ()
  "The name of the mail a restart is to come back to: the one seen here."
  (or (car (gethash (get-buffer-window nil t) romacs-mail-point--seen))
      (car (gethash t romacs-mail-point--seen))
      (romacs-mail-point-name)))

(defun romacs-mail-point-drawn (&optional request)
  "Note what each window of this view, just drawn, has at point.
It is seen when nothing was, or when the window waited for REQUEST, whose
answer the view shows now.  No other draw changes what was seen."
  (when romacs-mail-point--seen
    (let ((before (gethash t romacs-mail-point--seen)))
      (dolist (window (get-buffer-window-list nil nil t))
        (pcase-let ((`(,was ,awaited . ,_) (or (gethash window romacs-mail-point--seen) before))
                    (name (romacs-mail-point-name window)))
          (cond ((and request (eq awaited request)) (romacs-mail-point--see window (or name was)))
                ((and name (null was)) (romacs-mail-point--see window name awaited))))))))

(defun romacs-mail-point-seen ()
  "Have the mail at point be seen, and what no window's user saw yet.
Each command ends with this; Lisp that moves point and then acts calls it."
  (romacs-mail-point-drawn)
  (let ((menu-only (romacs-mail-point--menu-only-p)))
    ;; This command closed it.
    (unless (cdr romacs-mail-point--menu) (setq romacs-mail-point--menu nil))
    (when-let* ((window (romacs-mail-point--window))
                ;; The command an argument is for is still to come.
                ((null prefix-arg))
                ;; A macro that starts runs this hook before its first key.
                ((not (and executing-kbd-macro (eql executing-kbd-macro-index 0)))))
      (pcase-let ((`(,was ,request ,new) (gethash window romacs-mail-point--seen)))
        ;; With no row there, the last one that was stays the one seen.
        (romacs-mail-point--see window (or (and (not menu-only) (romacs-mail-point-name)) was) (and new request))))))

(defun romacs-mail-point-guard (function)
  "Have commands here act on the mail seen alone.
FUNCTION is the view's `romacs-mail-point-function'."
  (setq romacs-mail-point-function function
        romacs-mail-point--seen (make-hash-table :test #'eq :weakness 'key)
        romacs-mail-point--menu nil)
  (add-hook 'pre-command-hook #'romacs-mail-point--begins nil t)
  (add-hook 'post-command-hook #'romacs-mail-point-seen nil t)
  ;; A menu is a command too, and its keys act on what it was opened on.
  (add-hook 'keymap-popup-open-hook #'romacs-mail-point--menu-opens nil t)
  (add-hook 'keymap-popup-exit-hook #'romacs-mail-point--menu-closes nil t))

(provide 'romacs-mail-point)
;;; romacs-mail-point.el ends here
