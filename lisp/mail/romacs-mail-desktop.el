;;; romacs-mail-desktop.el --- Mail views across a restart  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The mail views survive a restart as recipes (romacs-desktop-view.el): a
;; query, a thread or a message, never its text.  Mail goes by its name,
;; which an index built again since has too:
;;
;;   ((THREAD) :row NAME ...)          a thread, by one of its messages
;;   ((THREAD NAME) :row ... )         one message
;;
;; A view whose mail is gone says so.  Reading a restored view changes no tag.

;;; Code:

(require 'cl-lib)
(require 'romacs-mail)
(require 'romacs-desktop-view)
(require 'romacs-list-rows)

(defun romacs-mail-desktop-names (what)
  "WHAT of a recipe as (THREAD [NAME]).
Those saved before 2026-12-22 are (NUMBER MESSAGE-ID [NUMBER]), and the
daemon finds the mail with that Message-ID."
  (pcase what
    (`(,(pred integerp) ,id ,(pred integerp)) (list (format "<%s>" id) (format "<%s>" id)))
    (`(,(pred integerp) ,id . ,_) (list (format "<%s>" id)))
    (_ what)))

(defun romacs-mail-desktop-now (how names)
  "HOW of a recipe with its mails by those of NAMES, the mails there are.
One saved before 2026-12-22 has their Message-IDs."
  (cl-flet ((name (id) (or (car (member id names))
                           (seq-find (lambda (name) (equal (romacs-mail-message-id name) id)) names))))
    `(:open ,(mapcar #'name (plist-get how :open)) :row ,(name (plist-get how :row)) ,@how)))

(defun romacs-mail-desktop-thread ()
  "The thread this restored buffer is of, or nil once it was read."
  (car (romacs-mail-desktop-names (car (romacs-desktop-view-recipe)))))

(defun romacs-mail-desktop-failed (err shown)
  "Say that this view's mail could not be read, by ERR.
Return non-nil when that took the place of the view's text: its mail is
gone, or it has none SHOWN."
  (let ((gone (equal (gethash "kind" (gethash "data" err)) "not_found"))
        (why (or (gethash "message" err) "unknown error")))
    (if (and shown (not gone))
        (progn (romacs-mail--notify (format "Mail could not be read: %s" why) 'error) nil)
      (romacs-desktop-view-explain
       (if gone "This mail was not found: it was deleted or moved." (format "Mail could not be read: %s" why)))
      t)))

(defun romacs-mail-desktop-enter (mode)
  "Open mail in this buffer, in MODE: anew unless it is a live view already."
  (unless (and (derived-mode-p mode) (not (romacs-desktop-view-recipe)))
    (funcall mode)))

;;; Threads in a list

(defun romacs-mail-desktop-refused-p (err index new)
  "Explain why this restored or NEW list has no rows, if so.
That is ERR, or that there is no INDEX to read."
  (when-let* (((or new (romacs-desktop-view-recipe)))
              (why (cond (err (format "Mail could not be searched: %s" (or (gethash "message" err) "unknown error")))
                         ((not index) "The mail index cannot be opened: it is missing or unreadable."))))
    (romacs-desktop-view-explain why)
    t))

(defun romacs-mail-desktop-show-rows (source how thread)
  "Show SOURCE's threads with point where HOW, nil for a new list, has it.
HOW's :spot has the number the index gave that thread, and :thread its
name: when THREAD, called on the row with that number, gives another,
point goes where the saved one's date puts it."
  (let ((spot (plist-get how :spot)))
    (romacs-list-rows-show source nil spot)
    (when (and spot (eql (get-text-property (pos-bol) 'romacs-list-id) (car spot))
               (not (equal (funcall thread) (plist-get how :thread))))
      (romacs-list-rows-show source nil (cons -1 (cdr spot))))))

;;; Messages in a buffer that shows several

(defun romacs-mail-desktop-start (name)
  "Where message NAME starts in this buffer, or nil."
  (let ((at (point-min)))
    (while (and at (not (equal (get-text-property at 'romacs-mail-message-id) name)))
      (setq at (next-single-property-change at 'romacs-mail-message-id)))
    at))

(defun romacs-mail-desktop-place (messages expanded)
  "How MESSAGES show here: (:open NAMES :row NAME :line N), those
the table EXPANDED has open, then point's message and its line there."
  (let ((name (get-text-property (point) 'romacs-mail-message-id)))
    (list :open (and expanded (seq-filter (lambda (name) (gethash name expanded)) (mapcar #'romacs-mail-name messages)))
          :row name
          :line (and name (count-lines (romacs-mail-desktop-start name) (pos-bol))))))

(defun romacs-mail-desktop-expanded (place)
  "The table of the messages PLACE (`romacs-mail-desktop-place') has open."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (name (plist-get place :open) table) (puthash name t table))))

(defun romacs-mail-desktop-goto (place)
  "Move to PLACE: its message's start when it is shorter now."
  (when-let* ((name (plist-get place :row))
              (start (romacs-mail-desktop-start name)))
    (goto-char start)
    (forward-line (or (plist-get place :line) 0))
    (romacs-desktop-view-goto (if (equal (get-text-property (point) 'romacs-mail-message-id) name) (point) start))))

(provide 'romacs-mail-desktop)
;;; romacs-mail-desktop.el ends here
