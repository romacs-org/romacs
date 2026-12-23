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
  "HOW of a recipe with its mails by those of NAMES, the mails there are,
and :gone when the one point was on is none of them.
One saved before 2026-12-22 has their Message-IDs."
  (cl-flet ((name (id) (or (car (member id names))
                           (seq-find (lambda (name) (equal (romacs-mail-message-id name) id)) names))))
    (let* ((was (plist-get how :row)) (row (name was)))
      `(:open ,(mapcar #'name (plist-get how :open)) :row ,row :gone ,(and was (null row)) ,@how))))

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

;;; A place whose mail is gone

(defun romacs-mail-desktop-say-gone (what)
  "Say that point is on another WHAT, a noun, than it was: a command would
change that one."
  (romacs-mail--notify (format "The %s at point is gone from here: point is on another" what) 'warning))

;;; Threads in a list

(defun romacs-mail-desktop-refused-p (err index new)
  "Explain why this restored or NEW list has no rows, if so.
That is ERR, or that there is no INDEX to read."
  (when-let* (((or new (romacs-desktop-view-recipe)))
              (why (cond (err (format "Mail could not be searched: %s" (or (gethash "message" err) "unknown error")))
                         ((not index) "The mail index cannot be opened: it is missing or unreadable."))))
    (romacs-desktop-view-explain why)
    t))

(defun romacs-mail-desktop-places (thread)
  "Where this list's windows are: each (WHERE NAME . SPOT), its spot
(`romacs-list-rows-spots') and the thread's name, which THREAD gives when
called on its row."
  (mapcar (pcase-lambda (`(,where . ,spot))
            `(,where ,(save-excursion (and (romacs-list-goto (car spot)) (funcall thread))) . ,spot))
          (romacs-list-rows-spots)))

(defun romacs-mail-desktop-restored-places (how)
  "Every window's place, as `romacs-mail-desktop-places', where HOW, a
restored list's, has point."
  (when-let* ((spot (plist-get how :spot)))
    (mapcar (lambda (window) `(,window ,(plist-get how :thread) . ,spot))
            (or (romacs-list-windows (current-buffer)) '(nil)))))

(defun romacs-mail-desktop--before-p (a b)
  "Whether the spot of A is above that of B, each (WHERE ID (NEWEST NUMBER) ...)."
  (pcase-let ((`(,_ ,_ (,a-newest ,a-number) . ,_) a) (`(,_ ,_ (,b-newest ,b-number) . ,_) b))
    (or (> a-newest b-newest) (and (= a-newest b-newest) (< a-number b-number)))))

(defun romacs-mail-desktop-show-rows (source places thread find)
  "Show SOURCE's threads, each window at its one of PLACES, which THREAD made.
A place has the number and key an index gave the thread before.  FIND,
called with the thread's name, gives what it has in SOURCE, (NUMBER . KEY);
nil, as it is not there, is said, and its date says where the window goes."
  (let* ((gone nil)
         (spots (mapcar (pcase-lambda (`(,where ,name ,_ ,key . ,rest))
                          (let ((now (and name (funcall find name))))
                            (unless (or now (eq where 'mark) (markerp where)) (setq gone t))
                            `(,where ,(or (car now) -1) ,(or (cdr now) key) . ,rest)))
                        places)))
    ;; The list shows from the first on: the others are below, not still to come.
    (romacs-mail-desktop-keeping-returns
     thread (lambda (name) (when-let* ((now (funcall find name))) (romacs-list-rows-grow-to (car now))))
     (lambda () (romacs-list-rows-show source nil (sort spots #'romacs-mail-desktop--before-p))))
    (when gone (romacs-mail-desktop-say-gone "thread"))))

(defun romacs-mail-desktop-keeping-returns (name find draw)
  "Call DRAW, which draws this list anew.  A window that showed the list
before comes back to the row it left: there NAME returns what FIND, called
with it once the list is drawn, moves to it by.  With no such row it comes
back to point."
  (let ((returns (cl-loop for window in (window-list-1 nil 'nomini t)
                          for marker = (nth 2 (assq (current-buffer) (window-prev-buffers window)))
                          when (markerp marker)
                          collect (cons marker (save-excursion (goto-char marker) (funcall name))))))
    (funcall draw)
    (pcase-dolist (`(,marker . ,row) returns)
      (set-marker marker (or (and row (save-excursion (funcall find row))) (point))))))

;;; Messages in a buffer that shows several

(defun romacs-mail-desktop-write (text)
  "Make TEXT this buffer's, every marker staying in its own message: windows
that come back to the buffer do so by one.  Those of messages that TEXT
has not go to the next."
  (let ((at (point-min)) (from 0))
    (while (< from (length text))
      (let* ((to (next-single-property-change from 'romacs-mail-message-id text (length text)))
             (name (get-text-property from 'romacs-mail-message-id text))
             (old (and name (romacs-mail-desktop-start name at)))
             (end (if old (next-single-property-change old 'romacs-mail-message-id nil (point-max)) at)))
        (goto-char end)
        ;; What starts here now starts after it; what is in the old text goes to its start.
        (insert-before-markers (substring text from to))
        (delete-region at end)
        (setq at (+ at (- to from)) from to)))
    (delete-region at (point-max))))

(defun romacs-mail-desktop-start (name &optional from property)
  "Where message NAME starts in this buffer, from FROM on if given, or nil.
With PROPERTY, where text starts that has a value of it `equal' to NAME."
  (let ((at (or from (point-min))) (property (or property 'romacs-mail-message-id)))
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
  "Move to PLACE, or say that its message is gone."
  (if-let* ((at (romacs-mail-desktop-find (list (plist-get place :row) (or (plist-get place :line) 0) 0))))
      (romacs-desktop-view-goto at)
    (when (plist-get place :gone) (romacs-mail-desktop-say-gone "message"))))

(provide 'romacs-mail-desktop)
;;; romacs-mail-desktop.el ends here
