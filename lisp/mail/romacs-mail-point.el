;;; romacs-mail-point.el --- The mail a command acts on  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Mail views are drawn again as mail comes, and windows, registers and
;; window configurations come back to positions of a text that is gone.  So
;; each window has the name of the mail its user last went to, by a command
;; that moved point there from another in the same window and buffer, or by a
;; click on it from anywhere.  With another under point `romacs-mail-point'
;; signals an error that says so, and takes that one as gone to: the next
;; command acts.

;;; Code:

(defvar-local romacs-mail-point-function nil
  "Function of no argument returning the mail at point, or nil:
\(NAME WHAT ABOUT), WHAT commands act on and ABOUT to tell the user.")
(defvar-local romacs-mail-point-same-function #'equal
  "Function of a mail's name and the one at point: whether they are one row.")
(defvar-local romacs-mail-point--places nil
  "What the user went to, by window, and in any by t: (NAME . NEXT).
NEXT names the row that takes its place if it leaves, once a command
changed it.")
(defvar romacs-mail-point--from nil
  "Where the command began: (NAME WINDOW BUFFER MINIBUFFER-DEPTH).
NAME is t when that is not known any more.")

(defun romacs-mail-point-name (&optional window)
  "The name of the mail at point, or at WINDOW's."
  (save-excursion
    (when window (goto-char (window-point window)))
    (car (funcall romacs-mail-point-function))))

(defun romacs-mail-point--line (n)
  "The name of the mail N lines on from point, or nil."
  (save-excursion (and (= 0 (forward-line n)) (romacs-mail-point-name))))

(defun romacs-mail-point-go (&optional next)
  "Take the mail at point as gone to in the selected window.
NEXT names the one to take its place if it leaves."
  (when-let* ((romacs-mail-point--places) (place (cons (romacs-mail-point-name) next)))
    (dolist (where (list (selected-window) t)) (puthash where place romacs-mail-point--places))))

(defun romacs-mail-point ()
  "The mail at point, for a command to act on.
Signal a `user-error' when there is none, or when it is not the one the
user went to in this window: then it is from now on."
  (pcase-let* ((`(,name ,what ,about) (or (funcall romacs-mail-point-function) (user-error "No message here")))
               (`(,was . ,next) (and romacs-mail-point--places (eq (window-buffer) (current-buffer))
                                       (or (gethash (selected-window) romacs-mail-point--places)
                                           (gethash t romacs-mail-point--places)))))
    (when was (romacs-mail-point-go))
    (unless (or (null was) (funcall romacs-mail-point-same-function was name)
                ;; It left the list by the user's own command, and this one took its place.
                (and (equal name next) (not (member was (mapcar #'romacs-mail-point--line '(-1 1))))))
      (user-error "Point is on another mail now: %s.  Repeat to act on it" (or about name)))
    what))

(defun romacs-mail-point-changed ()
  "Note that a command changed the mail at point: its row can leave the list."
  (when (and romacs-mail-point--places (eq (window-buffer) (current-buffer))
             (equal (car (gethash (selected-window) romacs-mail-point--places)) (romacs-mail-point-name)))
    (romacs-mail-point-go (or (romacs-mail-point--line 1) (romacs-mail-point--line -1)))))

(defun romacs-mail-point-reset (&optional name)
  "Forget where the user went here: a command shows something else, at NAME."
  (clrhash romacs-mail-point--places)
  (romacs-mail-point-restore name))

(defun romacs-mail-point-restore (name)
  "Unless the user went to a mail here since, they had gone to NAME."
  (unless (or (null name) (gethash t romacs-mail-point--places))
    (puthash t (list name) romacs-mail-point--places)))

(defun romacs-mail-point--before-command ()
  "Note where the command begins, as gone to in a window with no place yet."
  (let ((name (romacs-mail-point-name)))
    (romacs-mail-point-restore name)
    (when-let* ((last (gethash t romacs-mail-point--places)))
      (dolist (window (get-buffer-window-list nil nil t))
        (unless (gethash window romacs-mail-point--places) (puthash window last romacs-mail-point--places))))
    (setq romacs-mail-point--from (list name (selected-window) (current-buffer) (minibuffer-depth)))
    (add-hook 'post-command-hook #'romacs-mail-point--after-command)))

(defun romacs-mail-point--prompted ()
  "As a prompt ends, take where point is by now as where the command began."
  (pcase romacs-mail-point--from
    (`(,_ ,window ,buffer . ,_)
     (setcar romacs-mail-point--from
             (or (not (and (window-live-p window) (eq (window-buffer window) buffer)))
                 (with-current-buffer buffer (romacs-mail-point-name window)))))))

(defun romacs-mail-point--after-command ()
  "Note the mail the command moved point to in the window it began in."
  (pcase-let ((`(,from ,window ,buffer ,depth) romacs-mail-point--from))
    (when (<= (minibuffer-depth) (or depth 0)) ; Not one in its prompt.
      (remove-hook 'post-command-hook #'romacs-mail-point--after-command)
      (setq romacs-mail-point--from nil)
      (when (and (eq window (selected-window)) (eq buffer (window-buffer)) (not (eq from t)))
        (with-current-buffer buffer
          (unless (member (romacs-mail-point-name) (list nil from)) (romacs-mail-point-go)))))))

(defun romacs-mail-point--clicked ()
  "Take the mail a click put point on as gone to, wherever the command began."
  (when-let* (((memq (event-basic-type last-command-event) '(mouse-1 mouse-2 mouse-3)))
              (at (event-end last-command-event))
              ((and (eq (posn-window at) (selected-window)) (null (posn-area at))
                    (eq (window-buffer) (current-buffer)) (eql (posn-point at) (point))))
              ((romacs-mail-point-name)))
    (romacs-mail-point-go)))

(defun romacs-mail-point-follow (function)
  "Follow where the user goes in this view.
FUNCTION is its `romacs-mail-point-function'."
  (setq romacs-mail-point-function function
        romacs-mail-point--places (make-hash-table :test #'eq :weakness 'key))
  (add-hook 'pre-command-hook #'romacs-mail-point--before-command nil t)
  (add-hook 'post-command-hook #'romacs-mail-point--clicked nil t)
  (add-hook 'minibuffer-exit-hook #'romacs-mail-point--prompted))

(provide 'romacs-mail-point)
;;; romacs-mail-point.el ends here
