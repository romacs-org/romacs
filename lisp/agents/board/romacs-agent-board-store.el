;;; romacs-agent-board-store.el --- The sessions the board lists  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The local board lists the loaded sessions and, from the index of the
;; store (`romacs-agent-index-window'), the newest roots and what waits on
;; the user.  The board never waits for the index: it paints the sessions
;; as the store was last read, or the loaded alone in an editor that just
;; started, and draws again once it is read.

;;; Code:
(require 'cl-lib)
(require 'romacs-agent-fold)
(require 'romacs-agent-index)
(require 'romacs-agent-summary)

(defvar-local romacs-agent-board--know-timer nil
  "The pending `romacs-agent-board--know' of the board.")

(defvar-local romacs-agent-board--unread nil
  "Non-nil when the store is to be read since the board was drawn.")

(defun romacs-agent-board--now-p ()
  "Whether the board paints what is held rather than wait for the store."
  (not noninteractive))

(defun romacs-agent-board--parents (words)
  "The sessions filter WORDS name as `parent:ID'."
  (cl-loop for word in words
           when (string-prefix-p "parent:" word) collect (substring word (length "parent:"))))

(defun romacs-agent-board--sessions (limit group parents)
  "This editor's sessions for the board: the loaded, the LIMIT newest of
GROUP (`romacs-agent-summary-window') and the children of PARENTS, as
\(:summaries LIST :more MORE :unread UNREAD)."
  (let* ((window (romacs-agent-summary-window limit group))
         (summaries (plist-get window :summaries)) (seen (make-hash-table :test #'equal)))
    (ignore-error romacs-agent-store-unread
      (dolist (parent parents)
        (setq summaries (append (romacs-agent-summaries-under parent) summaries))))
    ;; One the window has too is its parent's, read after it.
    (list :summaries (if (null parents) summaries
                       (seq-remove (lambda (summary)
                                     (let ((id (romacs-agent-summary-id summary)))
                                       (prog1 (gethash id seen) (puthash id t seen))))
                                   summaries))
          :more (plist-get window :more) :unread (plist-get window :unread))))

(defun romacs-agent-board--know-soon (redraw)
  "Know the sessions others recorded once the current board has painted,
then call REDRAW in it when that, or the store read meanwhile, changed it."
  (unless (or (timerp romacs-agent-board--know-timer) (not (romacs-agent-board--now-p)))
    (setq romacs-agent-board--know-timer
          (run-with-idle-timer 0 nil #'romacs-agent-board--know (current-buffer) redraw))))

(defun romacs-agent-board--know (buffer redraw)
  "Wait for the store, load the sessions recorded since the last look and
call REDRAW in the board BUFFER when it shows less than is known."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer (setq romacs-agent-board--know-timer nil))
    (let ((loaded (hash-table-count romacs-agent--sessions)))
      (ignore-error romacs-agent-store-unread (romacs-agent-index-window 0))
      (romacs-agent-know-sessions)
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (when (or romacs-agent-board--unread (/= loaded (hash-table-count romacs-agent--sessions)))
            (funcall redraw)))))))

(defun romacs-agent-board--know-stop ()
  "Cancel the board's pending timer: its buffer goes or changes mode."
  (when (timerp romacs-agent-board--know-timer) (cancel-timer romacs-agent-board--know-timer))
  (setq romacs-agent-board--know-timer nil romacs-agent-board--unread nil))

(provide 'romacs-agent-board-store)
;;; romacs-agent-board-store.el ends here
