;;; romacs-mail-desktop.el --- Mail views across a restart  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The mail views survive a restart as recipes (romacs-desktop-view.el): a
;; query, a thread or a message, never its text.  Mail goes by its name,
;; which an index built again since has too:
;;
;;   ((THREAD) :row NAME ...)          a thread, by one of its messages, and
;;                                     the names of all as :members
;;   ((THREAD NAME) :row ... )         one message
;;
;; A view whose mail is gone says so.  Reading a restored view changes no tag.

;;; Code:

(require 'cl-lib)
(require 'romacs-mail)
(require 'romacs-mail-search-core)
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

;;; The thread a view is all of

(defvar-local romacs-mail-desktop-members nil
  "Names of the mails known to be in the thread this view is all of, or nil.
The last good reply gives them.  They outlast a view opened anew or restored,
so that any of them finds it (`romacs-mail-desktop-buffer').")

(defun romacs-mail-desktop--known ()
  "The names of the mails known to be in the thread this view is all of."
  (pcase (romacs-desktop-view-recipe)
    ('nil romacs-mail-desktop-members)
    (`(,what . ,how) (pcase (romacs-mail-desktop-names what)
                       (`(,thread) (cons thread (plist-get how :members)))))))

(defun romacs-mail-desktop-thread-names (thread mails)
  "What to ask for a view's thread by: the name THREAD and those of its MAILS.
A string when there is one, else a vector: the thread is found by any of them,
so it outlives each.  A restored view adds the mail point was on."
  (let ((names (delete-dups `(,thread
                              ,@(mapcar #'romacs-mail-name mails)
                              ,@(when-let* ((row (plist-get (cdr (romacs-desktop-view-recipe)) :row))) (list row))))))
    (if (cdr names) (vconcat names) (car names))))

(defun romacs-mail-desktop--member-p (thread names)
  "Whether the mail THREAD, a name or a Message-ID, is one of NAMES."
  (let ((of (romacs-mail-reference thread)))
    (or (member thread names) (member of names)
        (and (string-match "\\`<\\(.*\\)>\\'" of)
             (let ((id (match-string 1 of)))
               (seq-some (lambda (name) (and (string-prefix-p id name) (equal id (romacs-mail-message-id name)))) names))))))

(defun romacs-mail-desktop-buffer (mode thread)
  "The MODE buffer of all the thread that the mail THREAD is in, or nil.
Of two mails opened before either is read none is known to be in the other's
thread: each has a view, and keeps it."
  (seq-find (lambda (buffer)
              (with-current-buffer buffer
                (and (derived-mode-p mode)
                     (when-let* ((known (romacs-mail-desktop--known))) (romacs-mail-desktop--member-p thread known)))))
            (buffer-list)))

(defun romacs-mail-desktop-failed (err shown)
  "Say that this view's mail could not be read, by ERR.
Return non-nil when that took the place of the view's text: its mail is
gone, or it has none SHOWN."
  (let ((gone (equal (romacs-mail-error-kind err) "not_found"))
        (why (romacs-mail-error-text err)))
    (if (and shown (not gone))
        (progn (romacs-mail--notify (format "Mail could not be read: %s" why) 'error) nil)
      (romacs-desktop-view-explain
       (if gone "This mail was not found: it was deleted or moved." (format "Mail could not be read: %s" why)))
      t)))

(defun romacs-mail-desktop-enter (mode)
  "Open mail in this buffer, in MODE: anew unless it is a live view already."
  (unless (and (derived-mode-p mode) (not (romacs-desktop-view-recipe)))
    (let ((known (romacs-mail-desktop--known)))
      (funcall mode)
      (setq romacs-mail-desktop-members known))))

;;; Threads in a list

(defun romacs-mail-desktop-refused (err)
  "Explain why this list has no rows: by ERR, or without one that there is no
index to read.  A query the daemon cannot read is one to edit, not to ask again."
  (let ((icon (romacs-mail-icon 'error 'error)))
    (romacs-desktop-view-explain
     (concat (if (string-empty-p icon) (propertize "✗" 'face 'error) icon) " "
             (if err (format "Mail could not be searched: %s" (romacs-mail-error-text err))
               "The mail index cannot be opened: it is missing or unreadable."))
     (and (equal (romacs-mail-error-kind err) "query") "\\[romacs-mail-search-edit] edits the search."))))

(defun romacs-mail-desktop-windows (same)
  "Where each window that shows this list is, for `romacs-mail-desktop-show-rows':
the spot there and the name of its thread.  A mark that waits for its row has
no name to go by, but its number if the index is the SAME."
  (cl-flet ((name (spot at) (save-excursion
                              (goto-char at)
                              ;; One that waits for its row is not on it yet.
                              (and (eql (car spot) (get-text-property (pos-bol) 'romacs-list-id)) (romacs-mail-point-name)))))
    (list :windows (mapcar (pcase-lambda (`(,where . ,spot))
                             (list where spot (cond ((markerp where) (and same (car spot)))
                                                    ((eq where 'mark) (name spot (mark t)))
                                                    ((name spot (if where (window-point where) (point))))
                                                    ((romacs-mail-point-saved where)))))
                           (cdr (romacs-list-rows-spots))))))

(defun romacs-mail-desktop-show-rows (source how number)
  "Show SOURCE's threads with point where HOW, nil for a new list, has it.
HOW's :spot has the number the index gave that thread, and :thread its name,
or :windows both for each window (`romacs-mail-desktop-windows').  NUMBER gives
the number a name has in SOURCE, or nil, and point goes where the saved date
puts it."
  (let* ((name (plist-get how :thread)) (now (and name (funcall number name))))
    (when (romacs-desktop-view-recipe) (romacs-mail-point-reset name))
    (romacs-list-rows-show
     source nil
     (if-let* ((windows (plist-get how :windows)))
         (cons :windows (cl-loop for (where spot name) in windows
                                 for now = (romacs-mail-desktop-spot spot (if (stringp name) (funcall number name) name))
                                 when now collect (cons where now)))
       (romacs-mail-desktop-spot (plist-get how :spot) now)))))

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
in none.  Past the text is in the last message."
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

(defun romacs-mail-desktop-keep-place (window)
  "A function that has WINDOW, if it shows this buffer, show what it does now
again (`romacs-mail-point-keep-function'): the same lines of the same messages.
Where one of these is gone, it stays where it is then."
  (let ((view (current-buffer)) (scrolled (window-vscroll window t))
        (start (romacs-mail-desktop--where (window-start window))) (at (romacs-mail-desktop--where (window-point window))))
    (lambda ()
      (when (and (window-live-p window) (eq (window-buffer window) view))
        (with-current-buffer view
          (when-let* ((start (funcall start))) (set-window-start window start t))
          (when-let* ((at (funcall at))) (set-window-point window at))
          (set-window-vscroll window scrolled t))))))

(defun romacs-mail-desktop--where (position)
  "A function that says where POSITION is by then, nil once its message is gone."
  (if-let* ((at (romacs-mail-desktop-at position))) (lambda () (romacs-mail-desktop-find at)) (lambda () position)))

(defun romacs-mail-desktop-place (messages expanded)
  "How MESSAGES show here: (:open NAMES :row NAME :line N :members NAMES),
those the table EXPANDED has open, then the message seen at point and its line
there, and `romacs-mail-desktop-members'."
  (pcase-let ((`(,at ,line . ,_) (romacs-mail-desktop-at (point))) (name (romacs-mail-point-saved)))
    (list :open (and expanded (seq-filter (lambda (name) (gethash name expanded)) (mapcar #'romacs-mail-name messages)))
          :row name :line (and (equal at name) line)
          :members romacs-mail-desktop-members)))

(defun romacs-mail-desktop-expanded (place)
  "The table of the messages PLACE (`romacs-mail-desktop-place') has open."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (name (plist-get place :open) table) (puthash name t table))))

(defun romacs-mail-desktop-goto (place)
  "Move to PLACE while its message is there."
  (when-let* ((at (romacs-mail-desktop-find (list (plist-get place :row) (or (plist-get place :line) 0) 0))))
    (romacs-desktop-view-goto at)))

(provide 'romacs-mail-desktop)
;;; romacs-mail-desktop.el ends here
