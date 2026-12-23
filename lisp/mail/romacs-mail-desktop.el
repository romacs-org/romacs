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
(require 'romacs-mail-point)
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
Point's stays when it is none of them, for commands to know.
One saved before 2026-12-22 has their Message-IDs."
  (cl-flet ((name (id) (or (car (member id names))
                           (seq-find (lambda (name) (equal (romacs-mail-message-id name) id)) names))))
    `(:open ,(mapcar #'name (plist-get how :open)) :row ,(or (name (plist-get how :row)) (plist-get how :row)) ,@how)))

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

(defun romacs-mail-desktop-show-rows (source how number)
  "Show SOURCE's threads with point where HOW, nil for a new list, has it.
HOW's :spot has the number the index gave that thread, and :thread its
name: NUMBER gives the number it has in SOURCE, or nil, and point goes
where the saved date puts it."
  (pcase-let* ((`(,_ (,date ,was) . ,rest) (plist-get how :spot)) (name (plist-get how :thread))
               (now (and name (funcall number name))))
    (romacs-list-rows-show source nil (and date `(,(or now -1) (,date ,(or now was)) . ,rest)))
    (romacs-mail-point-restore name)))

;;; Messages in a buffer that shows several

(defun romacs-mail-desktop-start (name &optional property)
  "Where message NAME starts in this buffer, or nil.
With PROPERTY, where text starts that has a value of it `equal' to NAME."
  (let ((at (point-min)) (property (or property 'romacs-mail-message-id)))
    (while (and at (not (equal (get-text-property at property) name)))
      (setq at (next-single-property-change at property)))
    at))

(defun romacs-mail-desktop-at (position)
  "Where POSITION is: (NAME LINE COLUMN), its message and where in that; nil
in none.  Past the text is in the last message, as for a command there."
  (save-excursion
    (goto-char position)
    (when-let* ((name (get-text-property (if (and (eobp) (not (bobp))) (1- (point)) (point)) 'romacs-mail-message-id)))
      (list name (count-lines (romacs-mail-desktop-start name) (pos-bol)) (- (point) (pos-bol))))))

(defun romacs-mail-desktop-find (at)
  "The position AT (`romacs-mail-desktop-at') is now, never in another
message, or nil when its own is gone."
  (pcase-let ((`(,name ,line ,column) at))
    (when-let* ((start (and name (romacs-mail-desktop-start name)))
                (end (next-single-property-change start 'romacs-mail-message-id nil (point-max))))
      (save-excursion
        (goto-char start)
        (forward-line line)
        (when (and (>= (point) end) (< end (point-max))) (goto-char (1- end)))
        (min (pos-eol) (+ (point) column))))))

(defun romacs-mail-desktop-place (messages expanded)
  "How MESSAGES show here: (:open NAMES :row NAME :line N), those
the table EXPANDED has open, then point's message and its line there."
  (pcase-let ((`(,name ,line . ,_) (romacs-mail-desktop-at (point))))
    (list :open (and expanded (seq-filter (lambda (name) (gethash name expanded)) (mapcar #'romacs-mail-name messages)))
          :row name :line line)))

(defun romacs-mail-desktop-expanded (place)
  "The table of the messages PLACE (`romacs-mail-desktop-place') has open."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (name (plist-get place :open) table) (puthash name t table))))

(defun romacs-mail-desktop-goto (place)
  "Move to PLACE while its message is there."
  (when-let* ((at (romacs-mail-desktop-find (list (plist-get place :row) (or (plist-get place :line) 0) 0))))
    (romacs-desktop-view-goto at))
  (romacs-mail-point-restore (plist-get place :row)))

(provide 'romacs-mail-desktop)
;;; romacs-mail-desktop.el ends here
