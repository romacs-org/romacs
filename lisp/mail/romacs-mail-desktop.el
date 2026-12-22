;;; romacs-mail-desktop.el --- Mail found again by its Message-ID  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The mail views survive a restart as recipes (romacs-desktop-view.el): a
;; query, a thread or a message, never its text.  The index numbers threads
;; and messages, and may have been built again since, so trees and message
;; views save Message-IDs too: their recipes are
;;
;;   ((THREAD MESSAGE-ID . REST) . (:row MESSAGE-ID ...))
;;
;; and a reply with neither message is explained, never shown: so too in
;; an open view, which a reconnect can leave with another index's numbers
;; (`romacs-mail-view-numbered-p').  Reading a restored view changes no tag.

;;; Code:

(require 'cl-lib)
(require 'romacs-mail)
(require 'romacs-desktop-view)
(require 'romacs-list-rows)

(defun romacs-mail-desktop-name (message)
  "MESSAGE's Message-ID, or nil."
  (when-let* ((name (and message (gethash "message_id" message))) ((stringp name))) name))

(defun romacs-mail-desktop-find (messages name)
  "The index's number for the one of MESSAGES whose Message-ID is NAME, or nil."
  (when-let* ((name) (message (seq-find (lambda (m) (equal (romacs-mail-desktop-name m) name)) messages)))
    (gethash "id" message)))

(defun romacs-mail-desktop--same-p (recipe shown messages)
  "Whether MESSAGES are the mail RECIPE is of, or have one of those SHOWN."
  (pcase-let ((`((,_thread ,name . ,_) . ,how) recipe))
    (or (romacs-mail-desktop-find messages name)
        (romacs-mail-desktop-find messages (plist-get how :row))
        (let ((names (mapcar #'romacs-mail-desktop-name shown)))
          (seq-some (lambda (message) (member (romacs-mail-desktop-name message) names)) messages)))))

(defun romacs-mail-desktop-gone-p (recipe shown messages err)
  "Explain why MESSAGES, a reply that came with the error ERR, are not the
mail this view, of RECIPE and with SHOWN, is of; nil when they are, or
RECIPE is nil."
  (when-let* ((recipe)
              (why (cond (err (format "Mail could not be read: %s" (or (gethash "message" err) "unknown error")))
                         ((not (romacs-mail-desktop--same-p recipe shown messages))
                          "This mail was not found: it was deleted or moved, or the mail index has numbered it anew."))))
    (romacs-desktop-view-explain why)
    t))

(defun romacs-mail-desktop-renumbered-p (old new)
  "Whether one of the messages NEW has the number another one of OLD had."
  (let ((names (make-hash-table :test #'eql)))
    (seq-doseq (message old) (puthash (gethash "id" message) (romacs-mail-desktop-name message) names))
    (seq-some (lambda (message)
                (when-let* ((name (gethash (gethash "id" message) names)))
                  (not (equal name (romacs-mail-desktop-name message)))))
              new)))

(defun romacs-mail-desktop-enter (mode)
  "Open mail by its number in this buffer, in MODE: anew unless the buffer
is a view of this connection's already."
  (unless (and (derived-mode-p mode) (romacs-mail-view-numbered-p) (not (romacs-desktop-view-recipe)))
    (funcall mode))
  (romacs-mail-view-take-numbers))

(defun romacs-mail-desktop-thread ()
  "The number of the thread this buffer was restored for and has not yet
verified, or nil."
  (car-safe (car (romacs-desktop-view-recipe))))

;;; Threads in a list

(defun romacs-mail-desktop-refused-p (err index)
  "Explain why this restored list has no rows, if so: ERR, or no INDEX to read."
  (when-let* (((romacs-desktop-view-recipe))
              (why (cond (err (format "Mail could not be searched: %s" (or (gethash "message" err) "unknown error")))
                         ((not index) "The mail index cannot be opened: it is missing or unreadable."))))
    (romacs-desktop-view-explain why)
    t))

(defun romacs-mail-desktop-show-rows (source how subject)
  "Show SOURCE's threads with point where HOW, nil for a new list, has it.
HOW's :spot names a thread by its number, and :subject says which it was:
when SUBJECT, called on that row, says another, point goes where the
saved one's date puts it."
  (let ((spot (plist-get how :spot)))
    (romacs-list-rows-show source nil spot)
    (when (and spot (eql (get-text-property (pos-bol) 'romacs-list-id) (car spot))
               (not (equal (funcall subject) (plist-get how :subject))))
      (romacs-list-rows-show source nil (cons -1 (cdr spot))))))

;;; Messages in a buffer that shows several

(defun romacs-mail-desktop--start (id)
  "Where message ID starts in this buffer, or nil."
  (and id (text-property-any (point-min) (point-max) 'romacs-mail-message-id id)))

(defun romacs-mail-desktop-place (messages expanded)
  "How MESSAGES show here: (:open MESSAGE-IDS :row MESSAGE-ID :line N), those
the table EXPANDED has open, then point's message and its line there."
  (let* ((id (get-text-property (point) 'romacs-mail-message-id))
         (start (romacs-mail-desktop--start id)))
    (list :open (cl-loop for message in messages
                         when (gethash (gethash "id" message) expanded)
                         collect (romacs-mail-desktop-name message))
          :row (romacs-mail-desktop-name (seq-find (lambda (m) (eql (gethash "id" m) id)) messages))
          :line (and start (count-lines start (pos-bol))))))

(defun romacs-mail-desktop-expanded (messages place)
  "The table of those of MESSAGES that PLACE (`romacs-mail-desktop-place')
has open."
  (let ((table (make-hash-table :test #'eql)))
    (dolist (name (plist-get place :open) table)
      (when-let* ((id (romacs-mail-desktop-find messages name))) (puthash id t table)))))

(defun romacs-mail-desktop-goto (messages place)
  "Move to PLACE among MESSAGES: its message's start when it is shorter now."
  (when-let* ((id (romacs-mail-desktop-find messages (plist-get place :row)))
              (start (romacs-mail-desktop--start id)))
    (goto-char start)
    (forward-line (or (plist-get place :line) 0))
    (romacs-desktop-view-goto (if (eql (get-text-property (point) 'romacs-mail-message-id) id) (point) start))))

(provide 'romacs-mail-desktop)
;;; romacs-mail-desktop.el ends here
