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
;; What the user asked for may take the seen mail's place once: the row after
;; one a command tagged, if that one left, or what a filter's answer shows.

;;; Code:

(defvar-local romacs-mail-point-function nil
  "Function of no argument returning the mail at point, or nil:
\(NAME WHAT ABOUT), WHAT commands act on and ABOUT to tell the user.")
(defvar-local romacs-mail-point-row-function #'identity
  "Function of a mail's name: the row it is in here, nil when in none.")
(defvar-local romacs-mail-point--seen nil
  "What each window's user saw at its point: (NAME NEXT NEW), by window.
NEXT may take its place: a name, or a request whose answer may; NEW while
the command that says so runs.  That of t is for windows with none.")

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

(defun romacs-mail-point-next (next)
  "Let NEXT, a name or a request, take the place of the mail seen here, once."
  (when-let* ((window (romacs-mail-point--window)))
    (romacs-mail-point--see window (car (gethash window romacs-mail-point--seen)) next t)))

(defun romacs-mail-point-changed ()
  "Note that a command changed the mail at point: its row can leave the list."
  (cl-flet ((name (n) (save-excursion (and (= 0 (forward-line n)) (romacs-mail-point-name)))))
    (when (and (romacs-mail-point--window)
               (equal (car (gethash (selected-window) romacs-mail-point--seen)) (romacs-mail-point-name)))
      (romacs-mail-point-next (or (name 1) (name -1))))))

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
It is seen when nothing was, when it is what may follow a mail that left,
or when the window waited for REQUEST, whose answer this is."
  (when romacs-mail-point--seen
    (let ((before (gethash t romacs-mail-point--seen)))
      (dolist (window (get-buffer-window-list nil nil t))
        (pcase-let ((`(,was ,next . ,_) (or (gethash window romacs-mail-point--seen) before))
                    (name (romacs-mail-point-name window)))
          (cond ((and request (eq next request)) (romacs-mail-point--see window (or name was)))
                ((or (null name) (equal was name)))
                ((null was) (unless next (romacs-mail-point--see window name)))
                ((romacs-mail-point--same-p was name) (romacs-mail-point--see window name next))
                ((and (equal name next) (not (funcall romacs-mail-point-row-function was)))
                 (romacs-mail-point--see window name))))))))

(defun romacs-mail-point-seen ()
  "Have the mail at point be seen, and what no window's user saw yet.
Each command ends with this; Lisp that moves point and then acts calls it."
  (romacs-mail-point-drawn)
  (when-let* ((window (romacs-mail-point--window))
              ;; A macro that starts runs this hook before its first key.
              ((not (and executing-kbd-macro (eql executing-kbd-macro-index 0)))))
    (pcase-let ((`(,was ,next ,new) (gethash window romacs-mail-point--seen))
                (name (romacs-mail-point-name)))
      ;; With no row there, the last one that was stays the one seen.
      (romacs-mail-point--see window (or name was)
                              (and new (or (not (stringp next)) (equal name was)) next)))))

(defun romacs-mail-point-guard (function)
  "Have commands here act on the mail seen alone.
FUNCTION is the view's `romacs-mail-point-function'."
  (setq romacs-mail-point-function function
        romacs-mail-point--seen (make-hash-table :test #'eq :weakness 'key))
  (add-hook 'post-command-hook #'romacs-mail-point-seen nil t))

(provide 'romacs-mail-point)
;;; romacs-mail-point.el ends here
