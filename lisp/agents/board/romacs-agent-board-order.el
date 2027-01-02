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
                           ('unstarted 'failed)
                           ((or 'waiting 'queued 'watching) 'working)
                           ('nil 'settled)
                           (_ key))))

(defun romacs-agent-board--group-rank (key summary)
  "Group rank of KEY for SUMMARY, stable across reads and redraws."
  (romacs-agent-board--rank (or (and (memq key '(idle ended detached)) (romacs-agent-board--result summary)) key)))

(defun romacs-agent-board--group (row)
  "The group rank of ROW, independent of whether it has been read."
  (romacs-agent-board--group-rank (romacs-agent-board--row-priority row) (plist-get row :summary)))

(defun romacs-agent-board--grouped (rows)
  "ROWS by group, each group's in the order they have."
  (sort rows :key #'romacs-agent-board--group :lessp #'<))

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

(defun romacs-agent-board--picking-p (now)
  "Whether the user pressed a key in this board just before NOW, a prefix too."
  (or (< (- now romacs-agent-board--key-at) romacs-agent-board-still-seconds)
      (and (eq (window-buffer (selected-window)) (current-buffer))
           (when-let* ((idle (current-idle-time)))
             (< (float-time idle) romacs-agent-board-still-seconds)))))

(defun romacs-agent-board--key-pressed ()
  "Note a command run in this board: its rows stay put a while longer."
  (setq romacs-agent-board--key-at (float-time)))

(defun romacs-agent-board--may-move-p (moved-at now)
  "Whether rows last moved at MOVED-AT may move again at NOW."
  (or (<= romacs-agent-board-still-seconds 0)
      (and (>= (- now moved-at) romacs-agent-board-still-seconds)
           (not (romacs-agent-board--picking-p now)))))

(defun romacs-agent-board--turn-finished-p (summary)
  "Whether SUMMARY has a result for the latest prompt."
  (and summary (not (romacs-agent-summary-cancelled summary))
       (>= (or (romacs-agent-summary-done-seq summary) 0)
           (max 1 (or (romacs-agent-summary-input-seq summary) 0)))))

(defun romacs-agent-board--result (summary)
  "The result of SUMMARY's latest prompt, if it ended and belongs to the user."
  (when (and (romacs-agent-board--turn-finished-p summary) (not (romacs-agent-summary-parent summary)))
    (if (romacs-agent-summary-failed summary) 'failed 'completed)))

(defun romacs-agent-board--handoff (row)
  "Why ROW needs the user, independent of whether the reply was read.
A delegated thread hands its result to its parent."
  (let ((summary (plist-get row :summary)))
    (pcase (romacs-agent-board--row-priority row)
      ((and key (or 'approval 'question 'failed 'unstarted)) key)
      ('completed (unless (and summary (romacs-agent-summary-parent summary)) 'completed))
      ((or 'idle 'ended 'detached) (romacs-agent-board--result summary)))))

(defun romacs-agent-board--needs-you-p (row)
  "Whether ROW waits for the user's next decision."
  (and (romacs-agent-board--handoff row) t))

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

(defun romacs-agent-board--ordered (order rows view now may-move)
  "Put ROWS, sorted, in the order VIEW keeps, drawn last at ORDER.
ORDER is as `romacs-agent-board--order' has it.  Rows that changed group
move at NOW if MAY-MOVE.  Return (SHOWN NEXT RETRY): SHOWN the rows, each
with the :section it shows in, NEXT the order they make, and RETRY whether
a move was held back."
  (pcase-let* ((`(,held-view ,moved-at ,places . ,sections) order)
               (held (and places (equal held-view view)))
               (was (make-hash-table :test #'equal))
               (still (if held (romacs-agent-board--held rows (mapcar #'car places)) rows))
               (grouped (if held (romacs-agent-board--grouped still) still)))
    (when held (pcase-dolist (`(,id . ,section) places) (puthash id section was)))
    (cl-flet ((own (row) (romacs-agent-board--own-section row))
              (kept (row) (or (gethash (plist-get row :id) was) (romacs-agent-board--own-section row))))
      (let* ((moves (and held (or (not (cl-every #'eq still grouped))
                                  (cl-some (lambda (row) (not (equal (own row) (kept row)))) still))))
             (move (or (not held) (and moves may-move)))
             (shown (mapcar (lambda (row) (append row (list :section (if move (own row) (kept row)))))
                            (if move grouped still))))
        (list shown
              (cl-list* view (if (and held (not move)) moved-at now)
                        (mapcar (lambda (row) (cons (plist-get row :id) (plist-get row :section))) shown)
                        (romacs-agent-board--sections-of shown (and held sections)))
              (and moves (not move)))))))

(defun romacs-agent-board--in-order (rows view now)
  "ROWS, sorted, in the order this board's VIEW keeps, each with the
:section it shows in; moves due at NOW happen, others in a while."
  (pcase-let* ((order romacs-agent-board--order)
               (`(,shown ,next ,retry)
                (romacs-agent-board--ordered order rows view now
                                             (and order (romacs-agent-board--may-move-p (cadr order) now)))))
    (when retry (romacs-agent-board--move-later))
    (setq romacs-agent-board--order next)
    shown))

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

(defun romacs-agent-board--update ()
  "Redraw for the board's own changes, keeping the selected text if it still fits."
  (romacs-list-keep-selection romacs-list-redraw-function))

(defvar romacs-agent-board--return-seconds 2
  "Seconds an ordinary finish may resume before it returns to Needs you.")

(defvar-local romacs-agent-board--return-timer nil
  "Redraw when the first thread waiting to return is due.")

(defun romacs-agent-board--return-at (row before now)
  "When ROW, drawn as BEFORE, can return after an ordinary finish at NOW."
  (when (and (memq (plist-get before :key) '(working waiting watching queued))
             (eq (romacs-agent-board--handoff row) 'completed))
    (if (and (plist-get before :return-at)
             (eql (romacs-agent-summary-done-seq (plist-get before :summary))
                  (romacs-agent-summary-done-seq (plist-get row :summary))))
        (plist-get before :return-at)
      (+ now romacs-agent-board--return-seconds))))

(defun romacs-agent-board--hold-returns (rows previous now)
  "Show newly finished threads in ROWS as at work until they may return.
PREVIOUS indexes the last draw.  Change ROWS, made for this draw, in place.
Return when the first held is due, or nil when none is at NOW."
  (let (first)
    (dolist (row rows first)
      (when-let* ((before (gethash (plist-get row :id) previous))
                  (at (romacs-agent-board--return-at row before now))
                  ((> at now)))
        (setq first (if first (min first at) at))
        (setf (plist-get row :key) 'working
              (plist-get row :age) nil
              (plist-get row :return-at) at)))))

(defun romacs-agent-board--returns (rows previous now)
  "Keep newly finished threads in ROWS at work across short automatic wakes.
PREVIOUS indexes the last draw, NOW is the time of this one.  Only the
displayed rows carry deadlines: resuming, asking or failing clears one on
the next draw."
  (when-let* ((first (and previous (> romacs-agent-board--return-seconds 0)
                          (romacs-agent-board--hold-returns rows previous now))))
    (romacs-agent-board--timer 'romacs-agent-board--return-timer (- first now) #'romacs-agent-board--update))
  rows)

(defun romacs-agent-board--move-later ()
  "Draw this board again once its rows may have stayed long enough."
  (romacs-agent-board--timer 'romacs-agent-board--order-timer romacs-agent-board-still-seconds
                             #'romacs-agent-board--draw-paced))

(defun romacs-agent-board--draw-paced ()
  "Update now, or soon when threads at work had this board drawn just now."
  (let ((wait (- (+ romacs-agent-board--drawn-at romacs-agent-board--draw-seconds) (float-time))))
    (if (> wait 0)
        (romacs-agent-board--timer 'romacs-agent-board--draw-timer wait #'romacs-agent-board--draw-paced)
      (setq romacs-agent-board--drawn-at (float-time))
      (romacs-agent-board--update))))

(defun romacs-agent-board--order-stop ()
  "Cancel this board's held draws: its buffer goes or changes mode."
  (dolist (variable '(romacs-agent-board--order-timer romacs-agent-board--draw-timer romacs-agent-board--return-timer))
    (when (timerp (symbol-value variable)) (cancel-timer (symbol-value variable)))
    (set variable nil)))

(provide 'romacs-agent-board-order)
;;; romacs-agent-board-order.el ends here
