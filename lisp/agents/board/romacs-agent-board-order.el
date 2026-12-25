;;; romacs-agent-board-order.el --- Keep the agent board's rows still  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Busy threads change many times a second.  Their rows change in place:
;; a row moves only when its thread comes to another group (needs you,
;; failed, at work, done, idle), all such moves together, and none while
;; the user picks a row.  A project's section keeps its place whatever goes
;; on in it.  Opening or reverting the board, or another view, sorts it
;; anew.

;;; Code:
(require 'cl-lib)
(require 'seq)
(require 'romacs-agent-status)
(require 'romacs-agent-summary)
(require 'romacs-list)

(defcustom romacs-agent-board-still-seconds 4
  "The least seconds the agent board's rows stay put before any move.
They stay as long again after each key in the board.  0 moves them at once."
  :type 'number
  :group 'romacs-agent)

(defvar romacs-agent-board--draw-seconds 0.5
  "The least seconds between two draws that only the threads' work asks for.")

(defvar-local romacs-agent-board--order nil
  "The order drawn last, as (VIEW MOVED-AT PLACES . SECTIONS), or nil to sort
anew: PLACES each row's id and its section, SECTIONS those in order.")

(defvar-local romacs-agent-board--order-timer nil "The timer of moves held back.")
(defvar-local romacs-agent-board--draw-timer nil "The timer of a draw held back.")
(defvar-local romacs-agent-board--key-at 0 "When a command was last run in this board.")
(defvar-local romacs-agent-board--drawn-at 0 "When threads at work last had the board drawn.")

(defun romacs-agent-board--priority (key asks)
  "Count a family once, by its own request or its workers' ASKS before KEY."
  (cond ((memq key '(approval question settled)) key)
        ((assq 'approval asks) 'approval)
        (asks 'question)
        (t key)))

(defun romacs-agent-board--row-priority (row)
  (romacs-agent-board--priority (plist-get row :key) (plist-get row :worker-asks)))

(defun romacs-agent-board--rank (key)
  "The rank of KEY's group: all that asks is one, and all at work."
  (romacs-agent-ui--rank (pcase key
                           ('question 'approval)
                           ((or 'waiting 'queued 'watching) 'working)
                           ('nil 'settled)
                           (_ key))))

(defun romacs-agent-board--group (row)
  "The rank of ROW's group: a thread and its workers at work are one."
  (romacs-agent-board--rank (romacs-agent-board--row-priority row)))

(defun romacs-agent-board--grouped (rows)
  "ROWS by group, each group's in the order they have."
  (sort (copy-sequence rows)
        (lambda (a b) (< (romacs-agent-board--group a) (romacs-agent-board--group b)))))

(defun romacs-agent-board--held (rows ids)
  "ROWS in the order of IDS, one not in IDS after the row it follows in ROWS."
  (let ((known (make-hash-table :test #'equal)) (after (make-hash-table :test #'equal)) (last nil))
    (dolist (id ids) (puthash id nil known))
    (dolist (row rows)
      (let ((id (plist-get row :id)))
        (if (eq (gethash id known 'new) 'new) (push row (gethash last after))
          (puthash id row known)
          (setq last id))))
    (append (reverse (gethash nil after))
            (cl-loop for id in ids
                     for row = (gethash id known)
                     when row collect row and append (reverse (gethash id after))))))

(defun romacs-agent-board--picking-p ()
  "Whether the user pressed a key in this board just now, a prefix too."
  (or (< (- (float-time) romacs-agent-board--key-at) romacs-agent-board-still-seconds)
      (and (eq (window-buffer (selected-window)) (current-buffer))
           (when-let* ((idle (current-idle-time)))
             (< (float-time idle) romacs-agent-board-still-seconds)))))

(defun romacs-agent-board--key-pressed ()
  "Note a command run in this board: its rows stay put a while longer."
  (setq romacs-agent-board--key-at (float-time)))

(defun romacs-agent-board--may-move-p (moved-at)
  "Whether rows last moved at MOVED-AT may move again now."
  (or (<= romacs-agent-board-still-seconds 0)
      (and (>= (- (float-time) moved-at) romacs-agent-board-still-seconds)
           (not (romacs-agent-board--picking-p)))))

(defun romacs-agent-board--needs-you-p (row)
  "Whether ROW waits for the user: it asks, failed, or ended unread.
What a delegated thread ended with is its parent's to read."
  (pcase (romacs-agent-board--row-priority row)
    ((or 'approval 'question 'failed 'unstarted) t)
    ('completed (let ((summary (plist-get row :summary)))
                  (not (and summary (romacs-agent-summary-parent summary)))))))

(defun romacs-agent-board--own-section (row)
  "The section ROW belongs in: what needs the user first, else its project's."
  (if (romacs-agent-board--needs-you-p row) 'needs (plist-get row :cwd)))

(defun romacs-agent-board--sections-of (rows held)
  "The sections of ROWS, those HELD in their order, a new one after the one
it follows in ROWS; what needs the user is always first."
  (let* ((names (seq-uniq (mapcar (lambda (row) (plist-get row :section)) rows)))
         (rows (mapcar (lambda (name) (list :id name)) (remq 'needs names))))
    (append (and (memq 'needs names) '(needs))
            (mapcar (lambda (row) (plist-get row :id)) (romacs-agent-board--held rows held)))))

(defun romacs-agent-board--in-order (rows view)
  "ROWS, sorted, in the order this board's VIEW keeps, each with the
:section it shows in; moves due happen now, others in a while."
  (pcase-let* ((`(,held-view ,moved-at ,places . ,sections) romacs-agent-board--order)
               (held (and places (equal held-view view)))
               (was (make-hash-table :test #'equal))
               (still (if held (romacs-agent-board--held rows (mapcar #'car places)) rows))
               (grouped (if held (romacs-agent-board--grouped still) rows)))
    (when held (pcase-dolist (`(,id . ,section) places) (puthash id section was)))
    (cl-flet ((own (row) (romacs-agent-board--own-section row))
              (kept (row) (gethash (plist-get row :id) was (romacs-agent-board--own-section row))))
      (let* ((moves (not (and (cl-every #'eq still grouped)
                              (cl-every (lambda (row) (equal (own row) (kept row))) still))))
             (move (and moves (romacs-agent-board--may-move-p moved-at)))
             (shown (mapcar (lambda (row) (append row (list :section (if move (own row) (kept row)))))
                            (if move grouped still))))
        (when (and moves (not move)) (romacs-agent-board--move-later))
        (setq romacs-agent-board--order
              (cl-list* view (if (and held (not move)) moved-at (float-time))
                        (mapcar (lambda (row) (cons (plist-get row :id) (plist-get row :section))) shown)
                        (romacs-agent-board--sections-of shown (and held sections))))
        shown))))

(defun romacs-agent-board--sections ()
  "The sections of the rows ordered last, in their order."
  (nthcdr 3 romacs-agent-board--order))

(defun romacs-agent-board--timer (variable seconds function)
  "Keep one timer in this buffer's VARIABLE, calling FUNCTION here in SECONDS."
  (unless (symbol-value variable)
    (let ((buffer (current-buffer)))
      (set variable (run-with-timer seconds nil
                                    (lambda ()
                                      (when (buffer-live-p buffer)
                                        (with-current-buffer buffer
                                          (set variable nil)
                                          (when (romacs-list-windows buffer) (funcall function))))))))))

(defun romacs-agent-board--move-later ()
  "Draw this board again once its rows may have stayed long enough."
  (let ((draw romacs-list-redraw-function))
    (romacs-agent-board--timer 'romacs-agent-board--order-timer romacs-agent-board-still-seconds
                               (lambda () (romacs-agent-board--draw-paced draw)))))

(defun romacs-agent-board--draw-paced (draw)
  "Call DRAW now, or soon when threads at work had this board drawn just now."
  (let ((wait (- (+ romacs-agent-board--drawn-at romacs-agent-board--draw-seconds) (float-time))))
    (if (> wait 0)
        (romacs-agent-board--timer 'romacs-agent-board--draw-timer wait
                                   (lambda () (romacs-agent-board--draw-paced draw)))
      (setq romacs-agent-board--drawn-at (float-time))
      (funcall draw))))

(defun romacs-agent-board--order-stop ()
  "Cancel this board's held draws: its buffer goes or changes mode."
  (dolist (variable '(romacs-agent-board--order-timer romacs-agent-board--draw-timer))
    (when (timerp (symbol-value variable)) (cancel-timer (symbol-value variable)))
    (set variable nil)))

(provide 'romacs-agent-board-order)
;;; romacs-agent-board-order.el ends here
